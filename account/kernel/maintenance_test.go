package kernel

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"slices"
	"strconv"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"quietdesk/account/wire"
)

type manualClock struct {
	mu      sync.Mutex
	current time.Time
	timers  []scheduledTimer
}

type scheduledTimer struct {
	at      time.Time
	initial time.Duration
	channel chan time.Time
}

func (c *manualClock) Now() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.current
}

func (c *manualClock) After(d time.Duration) <-chan time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	ch := make(chan time.Time, 1)
	if d <= 0 {
		ch <- c.current
	} else {
		c.timers = append(c.timers, scheduledTimer{at: c.current.Add(d), initial: d, channel: ch})
	}
	return ch
}

func (c *manualClock) advance(duration time.Duration) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.current = c.current.Add(duration)
	c.timers = slices.DeleteFunc(c.timers, func(timer scheduledTimer) bool {
		if !timer.at.After(c.current) {
			timer.channel <- c.current
			return true
		}
		return false
	})
}

func (c *manualClock) waiting(duration time.Duration) bool {
	return c.waitCount(duration) > 0
}

func (c *manualClock) waitCount(duration time.Duration) int {
	c.mu.Lock()
	defer c.mu.Unlock()
	result := 0
	for _, timer := range c.timers {
		if timer.initial == duration {
			result++
		}
	}
	return result
}

const fixturePeer = "a690a73d-fad0-4909-813d-f1cf8cb5397e"

type kernelFixture struct {
	t       *testing.T
	clock   *manualClock
	public  ed25519.PublicKey
	private ed25519.PrivateKey
	url     string
	server  *httptest.Server

	mu            sync.Mutex
	device        wire.DeviceRegistration
	override      func(http.ResponseWriter, *http.Request, wire.DeviceRegistration) bool
	login         func(w http.ResponseWriter, req wire.LoginRequest) bool
	blockLogin    chan struct{}
	loginStarted  chan struct{}
	blockLogout   chan struct{}
	logoutStarted chan struct{}

	offline       atomic.Bool
	suspended     atomic.Bool
	peer          atomic.Bool
	reset         atomic.Bool
	failRenewal   atomic.Bool
	renewalCalls  atomic.Int32
	dirCalls      atomic.Int32
	infoCalls     atomic.Int32
	presenceCalls atomic.Int32
}

func newKernelFixture(t *testing.T) *kernelFixture {
	t.Helper()
	public, private := newServerKeys(t)
	c := &manualClock{current: time.Now().Truncate(time.Second)}
	f := &kernelFixture{t: t, clock: c, public: public, private: private}
	test := httptest.NewUnstartedServer(http.HandlerFunc(f.handle))
	f.server, f.url = test, "http://"+test.Listener.Addr().String()
	test.Start()
	t.Cleanup(test.Close)
	return f
}

func (f *kernelFixture) open(t *testing.T) (*Kernel, Options) {
	t.Helper()
	options := testOptions(t)
	options.DefaultServer, options.Clock = f.url, f.clock
	k, err := Open(options)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(k.Close)
	return k, options
}

func (f *kernelFixture) certificate(device wire.DeviceRegistration) wire.CertificateResponse {
	f.t.Helper()
	at := f.clock.Now().Unix()
	expires := at + 86400
	cert, err := wire.SignCertificate(wire.Certificate{Version: 1, KID: "c1", Issuer: testIssuer,
		AccountID: testAccount, DeviceUUID: device.UUID, Name: device.Name, Platform: device.Platform,
		NID: 123456789, SignPub: device.SignPub, IssuedAt: at, ExpiresAt: expires}, f.private)
	if err != nil {
		f.t.Error("fixture could not sign its device")
	}
	return wire.CertificateResponse{Cert: cert, CertExp: expires}
}

func fixtureFailure(w http.ResponseWriter, code wire.ErrorCode) {
	jsonReply(w, code.HTTPStatus(), wire.ErrorResponse{Error: wire.APIError{Code: code, Message: "测试服务响应"}})
}

func (f *kernelFixture) handle(w http.ResponseWriter, r *http.Request) {
	at := f.clock.Now()
	w.Header().Set("Date", at.UTC().Format(http.TimeFormat))
	if f.offline.Load() {
		http.Error(w, "synthetic network outage", http.StatusBadGateway)
		return
	}
	f.mu.Lock()
	override, registered := f.override, f.device
	f.mu.Unlock()
	if override != nil && override(w, r, registered) {
		return
	}
	if r.URL.Path == "/api/v1/server/info" {
		f.infoCalls.Add(1)
		jsonReply(w, http.StatusOK, publishedInfo(f.t, f.url, at, f.public))
		return
	}
	body, err := io.ReadAll(r.Body)
	if err != nil {
		return
	}
	f.mu.Lock()
	device, login := f.device, f.login
	blockLogin, loginStarted := f.blockLogin, f.loginStarted
	blockLogout, logoutStarted := f.blockLogout, f.logoutStarted
	f.mu.Unlock()
	if r.URL.Path == "/api/v1/auth/login" {
		var input wire.LoginRequest
		if json.Unmarshal(body, &input) != nil {
			fixtureFailure(w, wire.CodeBadRequest)
			return
		}
		device = input.Device
		public, _ := device.PublicKey()
		headers, _ := wire.ReadRequestHeaders(r.Header)
		if public == nil || headers.Device != device.UUID ||
			wire.VerifyRequest(r.Method, r.RequestURI, body, headers, public, at) != nil {
			f.t.Error("login was not signed by its registered key")
			fixtureFailure(w, wire.CodeBadSignature)
			return
		}
		if blockLogin != nil {
			close(loginStarted)
			select {
			case <-r.Context().Done():
				return
			case <-blockLogin:
			}
		}
		if login != nil && login(w, input) {
			return
		}
		f.mu.Lock()
		f.device = device
		f.mu.Unlock()
		issued := f.certificate(device)
		jsonReply(w, http.StatusOK, wire.LoginResponse{
			Account: wire.AccountSummary{ID: testAccount, Username: "fixture", DisplayName: "Fixture", Role: "user"},
			Device:  wire.DeviceSummary{UUID: device.UUID, NID: 123456789, Name: device.Name},
			Cert:    issued.Cert, CertExp: issued.CertExp, ServerTime: at.Unix(),
		})
		return
	}
	if f.suspended.Load() {
		fixtureFailure(w, wire.CodeAccountDisabled)
		return
	}
	switch r.URL.Path {
	case "/api/v1/events":
		if r.URL.Query().Has("cursor") && f.reset.Swap(false) {
			jsonReply(w, http.StatusOK, wire.EventsResponse{Cursor: 2, Reset: true})
			return
		}
		cursor, _ := strconv.ParseInt(r.URL.Query().Get("cursor"), 10, 64)
		jsonReply(w, http.StatusOK, wire.EventsResponse{Cursor: max(1, cursor), Events: []wire.Event{}})
	case "/api/v1/devices":
		f.dirCalls.Add(1)
		directory := wire.DirectoryResponse{Rev: 1, Devices: []wire.DirectoryDevice{
			{UUID: device.UUID, NID: 123456789, Name: device.Name, Platform: device.Platform, Caps: device.Caps},
		}}
		if f.peer.Load() {
			directory.Devices = append(directory.Devices, wire.DirectoryDevice{
				UUID: fixturePeer, NID: 234567891, Name: "Fixture peer", Platform: "windows"})
		} else {
			directory.Rev = 2
		}
		jsonReply(w, http.StatusOK, directory)
	case "/api/v1/presence":
		f.presenceCalls.Add(1)
		jsonReply(w, http.StatusOK, wire.PresenceResponse{OK: true, Interval: 30, Rev: 1})
	case "/api/v1/device/cert":
		f.renewalCalls.Add(1)
		if f.failRenewal.Swap(false) {
			fixtureFailure(w, wire.CodeUnavailable)
			return
		}
		jsonReply(w, http.StatusOK, f.certificate(device))
	default:
		if r.Method == http.MethodDelete && blockLogout != nil {
			close(logoutStarted)
			select {
			case <-r.Context().Done():
				return
			case <-blockLogout:
			}
		}
		jsonReply(w, http.StatusOK, wire.OKResponse{OK: true})
	}
}

func waitFor(t *testing.T, check func() bool) {
	t.Helper()
	for stop := time.Now().Add(3 * time.Second); time.Now().Before(stop); {
		if check() {
			return
		}
		time.Sleep(time.Millisecond)
	}
	t.Fatal("state did not advance")
}

func fixtureLogin(t *testing.T, f *kernelFixture, k *Kernel, count int) {
	t.Helper()
	if err := k.LoginPassword(PasswordLogin{Username: "fixture", Password: "synthetic fixture password"}); err != nil {
		t.Fatal(err)
	}
	waitFor(t, func() bool {
		s := k.Snapshot()
		if s.Login.Error != nil {
			t.Fatalf("fixture login failed: %s", s.Login.Error.Code)
		}
		return s.Phase == LoggedIn && len(s.Devices) == count
	})
}

func TestPasswordProofAndIdentityRotationHaveSeparateBoundedRetries(t *testing.T) {
	f := newKernelFixture(t)
	k, _ := f.open(t)
	original := k.Snapshot().Device.UUID
	var requests []wire.LoginRequest
	var requestsMu sync.Mutex
	var challenge wire.POWChallenge
	f.mu.Lock()
	f.login = func(w http.ResponseWriter, input wire.LoginRequest) bool {
		requests = append(requests, input)
		sequence := len(requests)
		if sequence == 2 {
			fixtureFailure(w, wire.CodeDeviceConflict)
			return true
		}
		if sequence == 1 || sequence == 3 {
			salt := make([]byte, 16)
			if _, err := rand.Read(salt); err != nil {
				t.Error(err)
			}
			challenge = wire.POWChallenge{ID: input.Device.UUID, Salt: wire.EncodeB64U(salt),
				Bits: wire.MinPOWBits, ExpiresAt: f.clock.Now().Add(wire.POWLifetime).Unix()}
			jsonReply(w, http.StatusPreconditionRequired, wire.ErrorResponse{Challenge: &challenge,
				Error: wire.APIError{Code: wire.CodePOWRequired, Message: "请完成安全验证"}})
			return true
		}
		if input.POW == nil || !challenge.Verify(*input.POW, f.clock.Now()) {
			t.Error("login omitted the proof tied to the current identity")
			fixtureFailure(w, wire.CodePOWInvalid)
			return true
		}
		return false
	}
	// Both submitted proofs must correspond to the issued challenge. Check the first
	// proof just before its transaction reports the device conflict.
	withProof := f.login
	f.login = func(w http.ResponseWriter, input wire.LoginRequest) bool {
		requestsMu.Lock()
		defer requestsMu.Unlock()
		if len(requests) == 1 && (input.POW == nil || !challenge.Verify(*input.POW, f.clock.Now())) {
			t.Error("initial work proof was invalid")
		}
		return withProof(w, input)
	}
	f.mu.Unlock()
	fixtureLogin(t, f, k, 1)
	requestsMu.Lock()
	defer requestsMu.Unlock()
	if len(requests) != 4 || requests[0].Device.UUID != original ||
		requests[0].Device.UUID != requests[1].Device.UUID ||
		requests[2].Device.UUID != requests[3].Device.UUID ||
		requests[0].Device.UUID == requests[2].Device.UUID ||
		requests[0].Device.SignPub == requests[2].Device.SignPub ||
		k.Snapshot().Device.UUID != requests[3].Device.UUID {
		t.Fatal("login retries did not rotate exactly one paired UUID and key")
	}
}

func TestOfflineRecoveryRefreshesRosterAndCursorResetKeepsRevocation(t *testing.T) {
	f := newKernelFixture(t)
	f.peer.Store(true)
	k, _ := f.open(t)
	fixtureLogin(t, f, k, 2)
	baseline := f.infoCalls.Load()
	waitFor(t, func() bool { return f.clock.waiting(time.Second) })
	f.offline.Store(true)
	f.clock.advance(time.Second)
	waitFor(t, func() bool { return !k.Snapshot().Server.Reachable && f.clock.waiting(time.Second) })
	s := k.Snapshot()
	if s.Phase != LoggedIn || len(s.Devices) != 2 {
		t.Fatal("network loss discarded authenticated local state")
	}
	f.peer.Store(false)
	f.reset.Store(true)
	f.offline.Store(false)
	f.clock.advance(time.Second)
	waitFor(t, func() bool {
		s := k.Snapshot()
		k.mu.Lock()
		resetCursor := k.state.Cursor != nil && *k.state.Cursor == 2
		k.mu.Unlock()
		return s.Server.Reachable && s.Phase == LoggedIn && f.infoCalls.Load() > baseline &&
			len(s.Devices) == 1 && slices.Contains(s.Revoked, fixturePeer) && resetCursor
	})
	f.clock.advance(25 * time.Hour)
	s = k.Snapshot()
	k.mu.Lock()
	_, trustTombstoneRetained := k.state.Revocations[fixturePeer]
	k.mu.Unlock()
	if slices.Contains(s.Revoked, fixturePeer) || !trustTombstoneRetained {
		t.Fatal("UI retention must not erase the certificate revocation ledger")
	}
}

func TestEnrollmentCanBeRevokedAgainAfterTheFirstNoticeAgesOut(t *testing.T) {
	f := newExchangeFixture(t)
	k := f.kernel(t, fixtureAccount, 7*24*time.Hour)
	k.mu.Lock()
	active := k.sessionLocked(k.work)
	k.mu.Unlock()
	list := func() {
		t.Helper()
		k.mu.Lock()
		defer k.mu.Unlock()
		next := k.state
		dir := wire.DirectoryResponse{Rev: next.Directory.Rev + 1, Devices: []wire.DirectoryDevice{{UUID: fixturePeer}}}
		k.updateDirectoryLocked(&next, dir, f.clock.Now().Unix())
		if err := k.storeLocked(next); err != nil {
			t.Fatal(err)
		}
		k.directoryCheckedAt = f.clock.Now()
	}
	revoke := func(mark revocation) {
		t.Helper()
		if err := k.markRevocations(active, []revocation{mark}); err != nil {
			t.Fatal(err)
		}
	}
	list()
	first := f.clock.Now().Unix()
	revoke(revocation{device: fixturePeer, at: first, seq: 1})
	f.clock.advance(2 * time.Second)
	intermediate := wire.Certificate{DeviceUUID: fixturePeer, IssuedAt: f.clock.Now().Unix()}
	list()
	f.clock.advance(25 * time.Hour)
	if slices.Contains(k.Snapshot().Revoked, fixturePeer) {
		t.Fatal("the first visible notice should have aged out")
	}
	second := f.clock.Now().Unix()
	revoke(revocation{device: fixturePeer, seq: 4})
	if view := k.Snapshot(); view.RevokedAt[fixturePeer] != second || !slices.Contains(view.Revoked, fixturePeer) || len(view.Devices) != 0 {
		t.Fatal("the second removal did not publish a replacement marker")
	}

	f.clock.advance(time.Second)
	list()
	revoke(revocation{device: fixturePeer, seq: 4})
	revoke(revocation{device: fixturePeer, at: first, seq: 1})
	if view := k.Snapshot(); view.RevokedAt[fixturePeer] != second || len(view.Devices) != 1 {
		t.Fatal("replaying an old event changed the cutoff or erased new membership")
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	if !k.explicitlyRevokedLocked(intermediate) || k.explicitlyRevokedLocked(wire.Certificate{
		DeviceUUID: fixturePeer, IssuedAt: f.clock.Now().Unix(),
	}) {
		t.Fatal("the second cutoff did not distinguish the two certificates")
	}
}

func TestSuspendedAccountRetainsIdentityAndRechecksAfterFiveMinutes(t *testing.T) {
	f := newKernelFixture(t)
	k, options := f.open(t)
	fixtureLogin(t, f, k, 1)
	before := k.Snapshot()
	f.suspended.Store(true)
	if err := k.SetHost(HostStatus{Sharing: true, Port: 5908}); err != nil {
		t.Fatal(err)
	}
	waitFor(t, func() bool { return k.Snapshot().Phase == Suspended && f.clock.waiting(5*time.Minute) })
	if s := k.Snapshot(); s.Account == nil || s.Device.UUID != before.Device.UUID || !s.Server.Reachable {
		t.Fatal("suspension looked like logout or network loss")
	}
	k.Close()
	reopened, err := Open(options)
	if err != nil {
		t.Fatal(err)
	}
	defer reopened.Close()
	if reopened.Snapshot().Phase != Suspended {
		t.Fatal("restart forgot a confirmed suspension")
	}
	waitFor(t, func() bool { return f.clock.waitCount(5*time.Minute) >= 2 })
	f.suspended.Store(false)
	f.clock.advance(5 * time.Minute)
	waitFor(t, func() bool { return reopened.Snapshot().Phase == LoggedIn })
}

func TestCertificateRenewalAtHalfLifeUsesFailureBackoff(t *testing.T) {
	f := newKernelFixture(t)
	k, _ := f.open(t)
	fixtureLogin(t, f, k, 1)
	before := k.Snapshot().Device.CertExp
	waitFor(t, func() bool { return f.clock.waiting(12 * time.Hour) })
	f.failRenewal.Store(true)
	f.clock.advance(12 * time.Hour)
	waitFor(t, func() bool { return f.renewalCalls.Load() == 1 && f.clock.waiting(time.Minute) })
	f.clock.advance(59 * time.Second)
	if f.renewalCalls.Load() != 1 || k.Snapshot().Device.CertExp != before {
		t.Fatal("failed renewal replaced the certificate or retried early")
	}
	f.clock.advance(time.Second)
	waitFor(t, func() bool { return f.renewalCalls.Load() == 2 && k.Snapshot().Device.CertExp > before })
}

func TestCancelAndCloseFenceInFlightAuthentication(t *testing.T) {
	f := newKernelFixture(t)
	k, options := f.open(t)
	loginStarted := make(chan struct{})
	f.mu.Lock()
	f.blockLogin, f.loginStarted = make(chan struct{}), loginStarted
	f.mu.Unlock()
	if err := k.LoginPassword(PasswordLogin{Username: "fixture", Password: "synthetic fixture password"}); err != nil {
		t.Fatal(err)
	}
	select {
	case <-loginStarted:
	case <-time.After(2 * time.Second):
		t.Fatal("login did not start")
	}
	if err := k.CancelLogin(); err != nil {
		t.Fatal(err)
	}
	f.mu.Lock()
	close(f.blockLogin)
	f.blockLogin, f.loginStarted = nil, nil
	f.mu.Unlock()
	if s := k.Snapshot(); s.Phase != LoggedOut || s.Login.Error != nil {
		t.Fatal("cancelled login was left in progress")
	}
	fixtureLogin(t, f, k, 1)
	f.mu.Lock()
	logoutStarted := make(chan struct{})
	f.blockLogout, f.logoutStarted = make(chan struct{}), logoutStarted
	f.mu.Unlock()
	result := make(chan error, 1)
	go func() { result <- k.Logout(context.Background()) }()
	select {
	case <-logoutStarted:
	case <-time.After(2 * time.Second):
		t.Fatal("logout did not contact the server")
	}
	if _, err := k.CreateEnrollmentLink(t.Context()); !errors.Is(err, ErrNotLogged) {
		t.Fatal("logout allowed a new account token issuance")
	}
	k.Close()
	if err := <-result; err != nil {
		t.Fatalf("local logout failed when the server was interrupted: %v", err)
	}
	reopened, err := Open(options)
	if err != nil {
		t.Fatal(err)
	}
	defer reopened.Close()
	if reopened.Snapshot().Account != nil {
		t.Fatal("closing during logout left credentials on disk")
	}
}

func TestBackgroundStopsMobilePollingAndPresenceUntilForeground(t *testing.T) {
	f := newKernelFixture(t)
	options := testOptions(t)
	options.Device.Platform = "ios"
	options.DefaultServer, options.Clock = f.url, f.clock
	k, err := Open(options)
	if err != nil {
		t.Fatal(err)
	}
	defer k.Close()
	fixtureLogin(t, f, k, 1)
	waitFor(t, func() bool { return f.presenceCalls.Load() > 0 && f.clock.waiting(time.Second) })
	if err := k.SetForeground(false); err != nil {
		t.Fatal(err)
	}
	presence, directory := f.presenceCalls.Load(), f.dirCalls.Load()
	if err := k.SetHost(HostStatus{Sharing: true, Port: 5908}); err != nil {
		t.Fatal(err)
	}
	f.clock.advance(3 * time.Minute)
	if f.presenceCalls.Load() != presence || f.dirCalls.Load() != directory || k.Snapshot().Phase != LoggedIn {
		t.Fatal("background introduced network traffic or discarded local authentication")
	}
	if err := k.SetForeground(true); err != nil {
		t.Fatal(err)
	}
	waitFor(t, func() bool { return f.presenceCalls.Load() > presence && f.dirCalls.Load() > directory })
}

func TestRelayUnavailableRechecksWithoutPolicyEvent(t *testing.T) {
	f := newKernelFixture(t)
	k, _ := f.open(t)
	fixtureLogin(t, f, k, 1)
	waitFor(t, func() bool { return f.clock.waiting(time.Second) })
	var checks atomic.Int32
	f.mu.Lock()
	f.override = func(w http.ResponseWriter, r *http.Request, _ wire.DeviceRegistration) bool {
		if r.URL.Path != wire.APIPrefix+"/server/info" {
			return false
		}
		checks.Add(1)
		info := publishedInfo(t, f.url, f.clock.Now(), f.public)
		info.Features.PlatformRelay, info.Features.IDConnect = true, true
		jsonReply(w, http.StatusOK, info)
		return true
	}
	f.mu.Unlock()
	f.clock.advance(59 * time.Second)
	waitFor(t, func() bool { return f.clock.waiting(time.Second) })
	if checks.Load() != 0 {
		t.Fatal("queried availability on every poll")
	}
	f.clock.advance(time.Second)
	waitFor(t, func() bool {
		flags := k.Snapshot().Server.Features
		return flags.PlatformRelay && flags.IDConnect && f.clock.waiting(time.Second)
	})
	f.clock.advance(2 * time.Minute)
	waitFor(t, func() bool { return f.clock.waiting(time.Second) })
	if checks.Load() != 1 {
		t.Fatal("kept probing after recovery")
	}
}

func TestRelayResetSurvivesCoalescedPolicyEvents(t *testing.T) {
	f := newKernelFixture(t)
	var reset atomic.Bool
	f.override = func(w http.ResponseWriter, r *http.Request, _ wire.DeviceRegistration) bool {
		switch r.URL.Path {
		case wire.APIPrefix + "/server/info":
			info := publishedInfo(t, f.url, f.clock.Now(), f.public)
			info.Features.PlatformRelay = true
			jsonReply(w, http.StatusOK, info)
			return true
		case wire.APIPrefix + "/events":
			if reset.Swap(false) {
				jsonReply(w, http.StatusOK, wire.EventsResponse{Cursor: 3, Events: []wire.Event{
					{Seq: 2, Type: wire.EventPolicyChanged, Data: json.RawMessage(`{"relayReset":true}`)},
					{Seq: 3, Type: wire.EventPolicyChanged, Data: json.RawMessage(`{}`)},
				}})
				return true
			}
		}
		return false
	}
	k, _ := f.open(t)
	fixtureLogin(t, f, k, 1)
	waitFor(t, func() bool { return f.clock.waiting(time.Second) })
	old := k.Snapshot().RelayEpoch
	k.mu.Lock()
	k.hostRelayTicket = &wire.RelayTicketResponse{RelayRoute: wire.RelayRoute{Node: "rfixture"}}
	k.platformRelay = &wire.RelayPresence{Node: "rfixture", Online: true}
	k.viewerStarts = map[string]*viewerStart{"old": {}}
	k.hostRetryAt, k.hostRetryDelay = k.clock.Now().Add(5*time.Minute), 5*time.Minute
	k.mu.Unlock()
	reset.Store(true)
	f.clock.advance(time.Second)
	waitFor(t, func() bool { return k.Snapshot().RelayEpoch == old+1 })
	k.mu.Lock()
	defer k.mu.Unlock()
	if !k.state.Info.Features.PlatformRelay || k.hostRelayTicket != nil || k.platformRelay != nil ||
		len(k.viewerStarts) != 0 || !k.hostRetryAt.IsZero() || k.hostRetryDelay != 0 {
		t.Fatal("coalesced reinstall retained stale relay state")
	}
}

func TestPlatformRelayVisibilityResetsDisabledRegistration(t *testing.T) {
	f := newKernelFixture(t)
	var reset, visible atomic.Bool
	f.override = func(w http.ResponseWriter, r *http.Request, _ wire.DeviceRegistration) bool {
		switch r.URL.Path {
		case wire.APIPrefix + "/server/info":
			info := publishedInfo(t, f.url, f.clock.Now(), f.public)
			info.Features.PlatformRelay = true
			info.Features.PlatformRelayList = visible.Load()
			jsonReply(w, http.StatusOK, info)
			return true
		case wire.APIPrefix + "/events":
			if reset.Swap(false) {
				jsonReply(w, http.StatusOK, wire.EventsResponse{Cursor: 3, Events: []wire.Event{
					{Seq: 2, Type: wire.EventPolicyChanged, Data: json.RawMessage(`{}`)},
					{Seq: 3, Type: wire.EventPolicyChanged, Data: json.RawMessage(`{}`)},
				}})
				return true
			}
		}
		return false
	}
	k, _ := f.open(t)
	fixtureLogin(t, f, k, 1)
	waitFor(t, func() bool { return f.clock.waiting(time.Second) })
	old := k.Snapshot().RelayEpoch
	k.mu.Lock()
	k.state.DisabledPlatformRelays = map[string]bool{"rfixture": true}
	k.hostRelayTicket = &wire.RelayTicketResponse{RelayRoute: wire.RelayRoute{Node: "rfixture"}}
	k.platformRelay = &wire.RelayPresence{Node: "rfixture", Online: true}
	k.viewerStarts = map[string]*viewerStart{"old": {}}
	k.hostRetryAt, k.hostRetryDelay = k.clock.Now().Add(5*time.Minute), 5*time.Minute
	k.mu.Unlock()
	visible.Store(true)
	reset.Store(true)
	f.clock.advance(time.Second)
	waitFor(t, func() bool { return k.Snapshot().RelayEpoch == old+1 })
	k.mu.Lock()
	defer k.mu.Unlock()
	if !k.state.Info.Features.PlatformRelay || k.hostRelayTicket != nil || k.platformRelay != nil ||
		len(k.viewerStarts) != 0 || !k.hostRetryAt.IsZero() || k.hostRetryDelay != 0 {
		t.Fatal("coalesced reinstall retained stale relay state")
	}
}
