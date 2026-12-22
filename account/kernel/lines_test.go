package kernel_test

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"quietdesk/account/kernel"
	"quietdesk/account/kernel/nodetest"
	"quietdesk/account/wire"
)

const lineIssuer = "0000adab123411119999deadbeef8283"
const lineAccount = "190bdf85-4711-4999-a280-91faa909008f"
const routePeer = "a012b568-a8c4-4a5b-9444-b89975ffba76"
const firstOrigin = "https://pending.example.test"
const assignedOrigin = "https://assigned.example.test"

type lineClock struct{ offset atomic.Int64 }

func (c *lineClock) Now() time.Time { return time.Now().Add(time.Duration(c.offset.Load())) }
func (c *lineClock) After(d time.Duration) <-chan time.Time {
	if d == 15*time.Second {
		d = 12 * time.Millisecond
	}
	return time.After(d)
}
func (c *lineClock) advance(d time.Duration) { c.offset.Add(int64(d)) }

type lineFixture struct {
	inventory        func() any
	options          kernel.Options
	clock            lineClock
	nodes            *nodetest.Controller
	public           ed25519.PublicKey
	private          ed25519.PrivateKey
	legacy           bool
	relayQuota       bool
	relayReady       bool
	publicDirect     bool
	dialBack         bool
	mode             atomic.Int32
	enrolled         atomic.Int32
	viewerTickets    atomic.Int32
	reported         atomic.Int32
	mu               sync.Mutex
	device           wire.DeviceRegistration
	personal         []wire.Line
	personalReported map[string]int
	holdList         atomic.Bool
	listStarted      chan struct{}
	listCanceled     chan struct{}

	assignmentCommitted     chan struct{}
	firstEnrollmentCanceled chan struct{}
}

type lineFixtureOptions struct {
	inventory           func() any
	legacy              bool
	relayQuota          bool
	relayReady          bool
	publicDirect        bool
	dialBack            bool
	failLogin           bool
	emitAssignmentEvent bool
	hideInterfaces      bool
	localPrefixes       func() []netip.Prefix
	personal            []wire.Line
	nodeController      func(*nodetest.Controller) kernel.NodeController
}

func lineTestKernel(t *testing.T, options lineFixtureOptions) (*kernel.Kernel, *lineFixture) {
	t.Helper()
	public, private, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	f := &lineFixture{inventory: options.inventory, public: public, private: private, legacy: options.legacy, relayQuota: options.relayQuota, relayReady: options.relayReady, publicDirect: options.publicDirect, dialBack: options.dialBack, nodes: nodetest.New("100.64.0.92"),
		listStarted: make(chan struct{}, 1), listCanceled: make(chan struct{}, 1),
		personal: options.personal, personalReported: make(map[string]int)}
	if options.emitAssignmentEvent {
		f.assignmentCommitted = make(chan struct{})
		f.firstEnrollmentCanceled = make(chan struct{})
	}
	if options.failLogin {
		f.nodes.Fail("login", errors.New("fixture login failed"))
	}
	server := httptest.NewServer(http.HandlerFunc(f.serve))
	t.Cleanup(server.Close)
	var storage [32]byte
	if _, err := rand.Read(storage[:]); err != nil {
		t.Fatal(err)
	}
	addresses := func() []netip.Prefix { return []netip.Prefix{netip.MustParsePrefix("192.168.3.1/24")} }
	if options.localPrefixes != nil {
		addresses = options.localPrefixes
	} else if options.hideInterfaces {
		addresses = func() []netip.Prefix { return nil }
	}
	var controller kernel.NodeController = f.nodes
	if options.nodeController != nil {
		controller = options.nodeController(f.nodes)
	}
	f.options = kernel.Options{StateDir: filepath.Join(t.TempDir(), "state"), StorageKey: storage[:], DefaultServer: server.URL,
		AllowLoopbackHTTP: true, Foreground: true, Clock: &f.clock, Nodes: controller,
		LocalPrefixes: addresses,
		Device:        kernel.DeviceMetadata{Name: "Fixture", Platform: "android", AppVersion: "0.8.0", Caps: []string{"viewer", "qdax1"}}}
	k, err := kernel.Open(f.options)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(k.Close)
	if err := k.LoginPassword(kernel.PasswordLogin{Username: "fixture", Password: "synthetic fixture password"}); err != nil {
		t.Fatal(err)
	}
	return k, f
}

func (f *lineFixture) serve(w http.ResponseWriter, r *http.Request) {
	now := f.clock.Now().Unix()
	w.Header().Set("Date", f.clock.Now().UTC().Format(http.TimeFormat))
	w.Header().Set("Content-Type", "application/json")
	var value any
	switch r.URL.Path {
	case "/api/v1/server/info":
		value = wire.ServerInfo{ServerID: lineIssuer, Name: "Fixture", Registration: "closed", Time: now,
			WebURL: "http://" + r.Host, CertKeys: []wire.SigningKey{{KID: "key1", Pub: wire.EncodeB64U(f.public)}},
			TicketKeys: []wire.SigningKey{{KID: "key1", Pub: wire.EncodeB64U(f.public)}},
			Policy:     wire.ServerPolicy{CertTTL: 86400, PresenceInterval: 30}, Features: wire.ServerFeatures{PlatformRelayList: f.inventory != nil, PlatformRelay: f.relayQuota || f.relayReady, PublicDirect: f.publicDirect}}
	case "/api/v1/auth/login":
		var req wire.LoginRequest
		if json.NewDecoder(r.Body).Decode(&req) != nil {
			w.WriteHeader(400)
			return
		}
		f.mu.Lock()
		f.device = req.Device
		f.mu.Unlock()
		cert, err := wire.SignCertificate(wire.Certificate{Version: 1, KID: "key1", Issuer: lineIssuer, AccountID: lineAccount,
			DeviceUUID: req.Device.UUID, NID: 123456789, Name: req.Device.Name, Platform: req.Device.Platform, SignPub: req.Device.SignPub,
			IssuedAt: now, ExpiresAt: now + 86400}, f.private)
		if err != nil {
			w.WriteHeader(500)
			return
		}
		value = wire.LoginResponse{Account: wire.AccountSummary{ID: lineAccount, Username: "fixture", DisplayName: "Fixture"},
			Device: wire.DeviceSummary{UUID: req.Device.UUID, NID: 123456789, Name: req.Device.Name}, Cert: cert, CertExp: now + 86400, ServerTime: now}
	case "/api/v1/events":
		value = wire.EventsResponse{Cursor: 0, Events: []wire.Event{}}
		if f.assignmentCommitted != nil {
			switch r.URL.Query().Get("cursor") {
			case "0":
				select {
				case <-f.assignmentCommitted:
					value = wire.EventsResponse{Cursor: 1, Events: []wire.Event{
						{Seq: 1, Type: wire.EventLinesChanged, Data: json.RawMessage(`{"rev":2}`)},
					}}
				case <-r.Context().Done():
					return
				}
			case "1":
				value = wire.EventsResponse{Cursor: 1, Events: []wire.Event{}}
			}
		}
	case "/api/v1/devices":
		f.mu.Lock()
		own := f.device
		f.mu.Unlock()
		on := true
		directory := wire.DirectoryResponse{Rev: 2, Devices: []wire.DirectoryDevice{
			{UUID: own.UUID, NID: 123456789, Name: own.Name, Platform: own.Platform},
			{UUID: routePeer, NID: 987654321, Name: "Fixture host", Platform: "macos", Online: true, Sharing: &on, AccountDirect: &on, Port: 5908,
				Caps: []string{"host", "qdax1"}, LAN: []string{"fd00::14", "192.168.3.4", "192.168.3.5", "192.168.3.6"},
				Lines: []wire.DirectoryLine{{Line: "platform", IP: "100.64.0.51"}}},
		}}
		if f.relayQuota || f.relayReady {
			directory.Devices[1].Relay = &wire.RelayPresence{Node: "rquota", Online: true}
		}
		directory.Devices[1].PublicDirect = &wire.PublicDirectEndpoint{IP: "93.184.216.34", Port: 15908}
		if f.dialBack {
			directory.Devices[1].Caps = append(directory.Devices[1].Caps, wire.CapDialBack)
		}
		value = directory
	case "/api/v1/relay/tickets":
		f.viewerTickets.Add(1)
		if f.relayReady {
			f.mu.Lock()
			viewer := f.device.UUID
			f.mu.Unlock()
			ticket, err := wire.SignRelayTicket(wire.RelayTicket{Version: 1, KID: "key1", Issuer: lineIssuer, Node: "rquota",
				Kind: wire.TicketViewer, DeviceUUID: viewer, Target: routePeer, ExpiresAt: now + 120}, f.private)
			if err != nil {
				w.WriteHeader(http.StatusInternalServerError)
				return
			}
			value = wire.RelayTicketResponse{RelayRoute: wire.RelayRoute{Node: "rquota", Endpoint: "tls://relay.example.test:7443",
				DeviceID: routePeer, Ticket: ticket}, Exp: now + 120}
			break
		}
		if !f.relayQuota {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		w.WriteHeader(wire.CodeQuotaExceeded.HTTPStatus())
		value = wire.ErrorResponse{Error: wire.APIError{Code: wire.CodeQuotaExceeded, Message: "Synthetic account relay quota"}}
	case "/api/v1/lines":
		if f.holdList.Load() {
			f.listStarted <- struct{}{}
			<-r.Context().Done()
			f.listCanceled <- struct{}{}
			return
		}
		lines := []wire.Line{}
		if f.mode.Load() != 2 {
			origin := firstOrigin
			if f.enrolled.Load() > 0 {
				origin = assignedOrigin
			}
			line := wire.Line{ID: "platform", Kind: "platform", Name: "Fixture", ControlURL: origin, Enrollment: "managed", Hostname: "qd-123456789",
				Priority: 20, Available: f.mode.Load() == 0}
			if !line.Available {
				line.Reason = "capacity"
			}
			lines = append(lines, line)
		}
		f.mu.Lock()
		lines = append(lines, f.personal...)
		f.mu.Unlock()
		value = wire.LinesResponse{Rev: 2, Lines: lines}
		if f.inventory != nil {
			value = map[string]any{"rev": 2, "lines": lines, "platformRelays": f.inventory()}
		}
	case "/api/v1/lines/platform/enroll":
		if f.enrolled.Add(1) == 1 && f.assignmentCommitted != nil {
			var request wire.EmptyRequest
			if json.NewDecoder(r.Body).Decode(&request) != nil {
				w.WriteHeader(http.StatusBadRequest)
				return
			}
			close(f.assignmentCommitted)
			<-r.Context().Done()
			close(f.firstEnrollmentCanceled)
			return
		}
		reply := wire.LineEnrollResponse{Mode: "authKey", AuthKey: "synthetic fixture key", ExpiresAt: now + 600, ControlURL: assignedOrigin}
		if f.legacy {
			reply.ControlURL = ""
		}
		value = reply
	case "/api/v1/lines/platform/node":
		var request wire.LineNodeRequest
		if json.NewDecoder(r.Body).Decode(&request) != nil || request.IP != "100.64.0.92" || request.Hostname != "qd-123456789" {
			w.WriteHeader(400)
			return
		}
		f.reported.Add(1)
		value = wire.LineNodeResponse{OK: true, Verified: true}
	case "/api/v1/presence":
		value = wire.PresenceResponse{OK: true, Interval: 30}
	default:
		if id, action, found := strings.Cut(strings.TrimPrefix(r.URL.Path, "/api/v1/lines/"), "/"); strings.HasPrefix(r.URL.Path, "/api/v1/lines/") && found {
			value = f.servePersonal(w, r, id, action, now)
			if value != nil {
				break
			}
			return
		}
		w.WriteHeader(http.StatusNotFound)
		return
	}
	_ = json.NewEncoder(w).Encode(value)
}

func waitLineCheck(t *testing.T, what string, predicate func() bool) {
	t.Helper()
	for end := time.Now().Add(3 * time.Second); time.Now().Before(end); {
		if predicate() {
			return
		}
		time.Sleep(4 * time.Millisecond)
	}
	t.Fatalf("timed out waiting for %s", what)
}

func lineState(k *kernel.Kernel) string {
	items := k.Snapshot().Lines
	if len(items) == 0 {
		return ""
	}
	return items[0].State
}

func called(f *lineFixture, operation string, check func(nodetest.Call) bool) bool {
	return slices.ContainsFunc(f.nodes.Calls(), func(c nodetest.Call) bool { return c.Operation == operation && (check == nil || check(c)) })
}

func TestLineAssignmentSharingAndNodeLifecycle(t *testing.T) {
	k, f := lineTestKernel(t, lineFixtureOptions{})
	waitLineCheck(t, "enrollment and node reporting", func() bool { return lineState(k) == "running" && f.reported.Load() > 0 })
	if !called(f, "login", func(c nodetest.Call) bool { return c.Origin == assignedOrigin }) ||
		called(f, "login", func(c nodetest.Call) bool { return c.Origin == firstOrigin }) {
		t.Fatal("preauthorization key reached an unassigned origin")
	}
	if err := k.SetHost(kernel.HostStatus{Sharing: true, Port: 5908, UDP: true}); err != nil {
		t.Fatal(err)
	}
	waitLineCheck(t, "share port publication", func() bool { return called(f, "share", func(c nodetest.Call) bool { return c.Port == 5908 && c.UDP }) })
	if err := k.SetHost(kernel.HostStatus{}); err != nil {
		t.Fatal(err)
	}
	waitLineCheck(t, "port withdrawal", func() bool {
		var latest nodetest.Call
		for _, call := range f.nodes.Calls() {
			if call.Operation == "share" {
				latest = call
			}
		}
		return latest.Operation != "" && latest.Port == 0 && !latest.UDP
	})
	f.nodes.Fail("stop", errors.New("fixture stop failed"))
	if err := k.SetLineEnabled("platform", false); err != nil {
		t.Fatal(err)
	}
	waitLineCheck(t, "stop failure surfaced", func() bool { return lineState(k) == "error" })
	f.nodes.Fail("stop", nil)
	waitLineCheck(t, "single-line stop recovery", func() bool { return lineState(k) == "disabled" })
	if called(f, "stopAll", nil) {
		t.Fatal("single-line toggle stopped every line")
	}
	if err := k.SetLineEnabled("platform", true); err != nil {
		t.Fatal(err)
	}
	waitLineCheck(t, "resumed selected line", func() bool { return lineState(k) == "running" })
	if f.enrolled.Load() != 1 {
		t.Fatal("single-line stop discarded login")
	}
	f.holdList.Store(true)
	f.clock.advance(16 * time.Second)
	select {
	case <-f.listStarted:
	case <-time.After(3 * time.Second):
		t.Fatal("did not start the in-flight line refresh")
	}
	if err := k.SetForeground(false); err != nil {
		t.Fatal(err)
	}
	select {
	case <-f.listCanceled:
	case <-time.After(time.Second):
		t.Fatal("background did not cancel the line service request")
	}
	f.holdList.Store(false)
	waitLineCheck(t, "mobile background suspension", func() bool { return lineState(k) == "disabled" && called(f, "stopAll", nil) })
	if err := k.SetForeground(true); err != nil {
		t.Fatal(err)
	}
	waitLineCheck(t, "mobile foreground resume", func() bool { return lineState(k) == "running" })
	f.mode.Store(1)
	f.clock.advance(15 * time.Second)
	waitLineCheck(t, "capacity message", func() bool { return lineState(k) == "unavailable" })
	if f.enrolled.Load() != 1 {
		t.Fatal("unavailable line requested enrollment")
	}
	f.mode.Store(2)
	f.clock.advance(15 * time.Second)
	waitLineCheck(t, "removed catalog line cleanup", func() bool { return lineState(k) == "" && called(f, "remove", nil) })
}

func TestAssignmentEventRetriesCanceledEnrollmentWithoutCooldown(t *testing.T) {
	k, f := lineTestKernel(t, lineFixtureOptions{emitAssignmentEvent: true})
	select {
	case <-f.firstEnrollmentCanceled:
	case <-time.After(3 * time.Second):
		t.Fatal("assignment event did not cancel the first enrollment request")
	}
	waitLineCheck(t, "enrollment after assignment refresh without a clock advance", func() bool {
		return f.enrolled.Load() == 2 && f.reported.Load() > 0 && lineState(k) == "running"
	})
	var logins []nodetest.Call
	for _, call := range f.nodes.Calls() {
		if call.Operation == "login" {
			logins = append(logins, call)
		}
	}
	if len(logins) != 1 || logins[0].Origin != assignedOrigin {
		t.Fatal("only the refreshed enrollment should reach the assigned controller")
	}
}

func TestEnrollmentCooldownFailureBackoffAndLegacyOrigin(t *testing.T) {
	k, f := lineTestKernel(t, lineFixtureOptions{legacy: true, failLogin: true})
	waitLineCheck(t, "first failed login", func() bool { return f.enrolled.Load() == 1 && lineState(k) == "error" })
	if !called(f, "login", func(c nodetest.Call) bool { return c.Origin == assignedOrigin }) {
		t.Fatal("legacy enrollment did not refresh assigned control origin")
	}
	f.clock.advance(58 * time.Second)
	time.Sleep(40 * time.Millisecond)
	if f.enrolled.Load() != 1 {
		t.Fatal("retry bypassed 60-second cooldown")
	}
	f.clock.advance(2 * time.Second)
	waitLineCheck(t, "second failed login", func() bool {
		count := 0
		for _, call := range f.nodes.Calls() {
			if call.Operation == "login" {
				count++
			}
		}
		return count == 2 && lineState(k) == "error"
	})
	f.nodes.Fail("login", nil)
	f.clock.advance(4 * time.Minute)
	time.Sleep(40 * time.Millisecond)
	if f.enrolled.Load() != 2 {
		t.Fatal("retry bypassed failure backoff")
	}
	f.clock.advance(time.Minute)
	waitLineCheck(t, "recovered login", func() bool { return f.enrolled.Load() == 3 && lineState(k) == "running" })
	f.nodes.SetStatus("platform", kernel.NodeStatus{State: "NeedsLogin"})
	time.Sleep(50 * time.Millisecond)
	if f.enrolled.Load() != 3 {
		t.Fatal("recent successful attempt bypassed 60-second re-enrollment interval")
	}
}

func TestAccountRoutesPreferLANAndRequireOnlineVerifiedPeer(t *testing.T) {
	k, f := lineTestKernel(t, lineFixtureOptions{})
	waitLineCheck(t, "directory and running node", func() bool { return len(k.Snapshot().Devices) == 2 && lineState(k) == "running" })
	ip := netip.MustParseAddr("100.64.0.51")
	f.nodes.SetPeer(ip, false)
	plan, err := k.Routes(routePeer)
	if err != nil || len(plan.Routes) != 3 {
		t.Fatalf("LAN-only plan: %v", err)
	}
	for _, route := range plan.Routes {
		if route.Kind != "lan" || !netip.MustParseAddr(route.Host).Is4() {
			t.Fatal("LAN route order or limit was incorrect")
		}
	}
	if _, err := k.LineOpen("platform", ip.String(), 5908); err == nil {
		t.Fatal("opened a line to an offline node")
	}
	f.nodes.SetPeer(ip, true)
	plan, err = k.Routes(routePeer)
	if err != nil || len(plan.Routes) != 4 || plan.Routes[3].Kind != "line" || plan.Routes[3].IP != ip.String() {
		t.Fatalf("online line plan: %v", err)
	}
	forward, err := k.LineOpen("platform", ip.String(), 5908)
	if err != nil || forward.LocalPort == 0 {
		t.Fatalf("line bridge: %v", err)
	}
	if err := k.LineClose(int(forward.LocalPort)); err != nil {
		t.Fatal(err)
	}
	if !called(f, "close", func(c nodetest.Call) bool { return c.Port == forward.LocalPort }) {
		t.Fatal("owned loopback bridge was not closed")
	}
	if _, err := k.LineOpen("platform", ip.String(), 2222); err == nil {
		t.Fatal("accepted unadvertised destination port")
	}
}

func TestPeerSnapshotExposesTheDialBackCapabilityOnlyWhenAdvertised(t *testing.T) {
	for _, advertised := range []bool{false, true} {
		k, _ := lineTestKernel(t, lineFixtureOptions{dialBack: advertised})
		waitLineCheck(t, "authenticated directory", func() bool { return len(k.Snapshot().Devices) == 2 })
		for _, device := range k.Snapshot().Devices {
			if device.DialBack != (advertised && device.UUID == routePeer) {
				t.Fatalf("advertised=%v: device %s reported dialBack=%v", advertised, device.UUID, device.DialBack)
			}
			encoded, err := json.Marshal(device)
			if err != nil || strings.Contains(string(encoded), `"dialBack"`) != device.DialBack {
				t.Fatalf("advertised=%v: snapshot JSON does not omit an absent capability: %s, %v", advertised, encoded, err)
			}
		}
	}
}

func TestDialBackChecksTheAuthenticatedPeersPublishedEndpoint(t *testing.T) {
	k, f := lineTestKernel(t, lineFixtureOptions{dialBack: true, publicDirect: true})
	waitLineCheck(t, "authenticated directory", func() bool { return len(k.Snapshot().Devices) == 2 })
	endpoint := wire.PublicDirectEndpoint{IP: "93.184.216.34", Port: 15908}
	if k.MatchesDialBackEndpoint(routePeer, endpoint) {
		t.Fatal("accepted a callback without sharing")
	}
	if err := k.SetHost(kernel.HostStatus{Sharing: true, Port: 5908}); err != nil {
		t.Fatal(err)
	}
	if !k.MatchesDialBackEndpoint(routePeer, endpoint) || k.MatchesDialBackEndpoint(k.Snapshot().Device.UUID, endpoint) ||
		k.MatchesDialBackEndpoint(routePeer, wire.PublicDirectEndpoint{IP: endpoint.IP, Port: 15909}) ||
		k.MatchesDialBackEndpoint(routePeer, wire.PublicDirectEndpoint{IP: "different.example", Port: endpoint.Port}) ||
		k.MatchesDialBackEndpoint(routePeer, wire.PublicDirectEndpoint{IP: "127.0.0.1", Port: endpoint.Port}) ||
		f.viewerTickets.Load() != 0 {
		t.Fatal("dial-back must match the authenticated peer and exact published endpoint without acquiring a ticket")
	}
}

func TestAccountRoutesUseValidatedNativeAddressesWhenInterfacesAreHidden(t *testing.T) {
	k, _ := lineTestKernel(t, lineFixtureOptions{hideInterfaces: true})
	waitLineCheck(t, "authenticated directory", func() bool { return len(k.Snapshot().Devices) == 2 })
	if _, err := k.Routes(routePeer); kernel.PublicError(err).Code != "no_route" {
		t.Fatal("LAN route was manufactured without local addresses")
	}
	if err := k.SetHost(kernel.HostStatus{LAN: []string{"127.0.0.1"}}); err != kernel.ErrInvalid {
		t.Fatal("Loopback address was accepted as native LAN evidence")
	}
	if err := k.SetHost(kernel.HostStatus{LAN: []string{"192.168.3.1"}}); err != nil {
		t.Fatal(err)
	}
	plan, err := k.Routes(routePeer)
	if err != nil || len(plan.Routes) != 3 || plan.Routes[0].Kind != "lan" {
		t.Fatalf("Native LAN evidence did not restore the ordered LAN route: %v", err)
	}
}

func TestAccountRoutesKeepLocalCandidatesWhenRelayQuotaIsExhausted(t *testing.T) {
	k, _ := lineTestKernel(t, lineFixtureOptions{hideInterfaces: true, relayQuota: true})
	waitLineCheck(t, "authenticated directory", func() bool { return len(k.Snapshot().Devices) == 2 })
	if _, err := k.RoutesWithTicket(t.Context(), routePeer, true); kernel.PublicError(err).Code != string(wire.CodeQuotaExceeded) {
		t.Fatalf("relay-only route did not preserve quota result: %v", err)
	}
	if err := k.SetHost(kernel.HostStatus{LAN: []string{"192.168.3.1"}}); err != nil {
		t.Fatal(err)
	}
	plan, err := k.RoutesWithTicket(t.Context(), routePeer, true)
	if err != nil || len(plan.Routes) != 3 || slices.ContainsFunc(plan.Routes, func(route kernel.Route) bool { return route.Kind != "lan" }) {
		t.Fatalf("local candidates were lost with exhausted relay quota: %+v, %v", plan, err)
	}
}

func TestNetworkChangeRebindsNodesWithoutWaitingForTheInterval(t *testing.T) {
	k, f := lineTestKernel(t, lineFixtureOptions{})
	waitLineCheck(t, "line running", func() bool { return lineState(k) == "running" })
	if err := k.NetworkChanged(); err != nil {
		t.Fatal(err)
	}
	waitLineCheck(t, "network change reaches the node controller without a clock advance", func() bool {
		return slices.ContainsFunc(f.nodes.Calls(), func(call nodetest.Call) bool { return call.Operation == "networkChanged" })
	})
	if lineState(k) != "running" {
		t.Fatal("a network change must not stop a running line")
	}
}

func TestDisconnectedRunningLineRebindsAndRecoversWithoutRestart(t *testing.T) {
	k, f := lineTestKernel(t, lineFixtureOptions{})
	waitLineCheck(t, "line running", func() bool { return lineState(k) == "running" })
	restarts := func(f *lineFixture) (n int) {
		for _, call := range f.nodes.Calls() {
			if call.Operation != "share" && call.Operation != "networkChanged" {
				n++
			}
		}
		return n
	}
	before := restarts(f)
	f.nodes.SetStatus("platform", kernel.NodeStatus{State: "Running", IP: "100.64.0.92", Problem: kernel.NodeProblemDisconnected})
	waitLineCheck(t, "disconnected line asks the node to rebind", func() bool {
		line := k.Snapshot().Lines[0]
		return called(f, "networkChanged", nil) && line.State == "running" && line.Message != ""
	})
	f.nodes.SetStatus("platform", kernel.NodeStatus{State: "Running", IP: "100.64.0.92"})
	if err := k.NetworkChanged(); err != nil {
		t.Fatal(err)
	}
	waitLineCheck(t, "line reports healthy again", func() bool { return k.Snapshot().Lines[0].Message == "" })
	if restarts(f) != before {
		t.Fatal("recovery restarted the node")
	}
}

func TestPlatformRelayInventoryIsolationAndRoutes(t *testing.T) {
	var mode atomic.Int32
	k, f := lineTestKernel(t, lineFixtureOptions{relayReady: true, inventory: func() any {
		switch mode.Load() {
		case 0:
			return "bad"
		case 1:
			return []any{42, wire.PlatformRelayNode{ID: "bad", Name: "bad"}, wire.PlatformRelayNode{ID: "rquota", Name: "East", State: "ready"}, wire.PlatformRelayNode{ID: "rquota", Name: "duplicate"}}
		default:
			return []wire.PlatformRelayNode{{ID: "rquota", Name: "West", State: "future"}}
		}
	}})
	waitLineCheck(t, "malformed optional list", func() bool { return lineState(k) == "running" && len(k.Snapshot().Devices) == 2 })
	if len(k.Snapshot().PlatformRelays) != 0 {
		t.Fatal("invalid list")
	}
	for i, name := range []string{"East", "West"} {
		mode.Store(int32(i + 1))
		if err := k.NetworkChanged(); err != nil {
			t.Fatal(err)
		}
		waitLineCheck(t, name, func() bool { n := k.Snapshot().PlatformRelays; return len(n) == 1 && n[0].Name == name })
	}
	if err := k.SetPlatformRelayEnabled("rquota", false); err != nil {
		t.Fatal(err)
	}
	s := k.Snapshot()
	data, _ := json.Marshal(s.PlatformRelays)
	if !strings.Contains(string(data), `"enabled":false`) || !slices.ContainsFunc(s.Devices, func(d kernel.PeerSnapshot) bool { return d.RelayNode == "rquota" }) {
		t.Fatal("disabled node missing")
	}
	const blocked = "对方登记的平台中继节点「West」已在本机停用"
	peer := netip.MustParseAddr("100.64.0.51")
	// A disabled relay must not hide a usable line behind a failing LAN candidate.
	f.nodes.SetPeer(peer, true)
	if plan, err := k.RouteBatch(t.Context(), routePeer, true, "preferred"); err != nil || len(plan.Routes) == 0 || plan.NextStage != "lines" {
		t.Fatalf("preferred: %v %+v", err, plan)
	}
	if plan, err := k.RouteBatch(t.Context(), routePeer, true, "lines"); err != nil || len(plan.Routes) != 1 ||
		plan.Routes[0].Kind != "line" || plan.NextStage != "relay" {
		t.Fatalf("lines: %v %+v", err, plan)
	}
	f.nodes.SetPeer(peer, false)
	if plan, err := k.RouteBatch(t.Context(), routePeer, true, ""); err != nil || len(plan.Routes) == 0 || plan.NextStage != "" ||
		slices.ContainsFunc(plan.Routes, func(r kernel.Route) bool { return r.Kind == "relay" }) {
		t.Fatalf("unstaged: %v %+v", err, plan)
	}
	for _, stage := range []string{"lines", "relay"} {
		if _, err := k.RouteBatch(t.Context(), routePeer, true, stage); kernel.PublicError(err).Message != blocked {
			t.Fatal(stage, err)
		}
	}
	if f.viewerTickets.Load() != 0 {
		t.Fatal("requested disabled viewer ticket")
	}
	k.Close()
	f.options.Nodes = nodetest.New("100.64.0.92")
	again, err := kernel.Open(f.options)
	if err != nil {
		t.Fatal(err)
	}
	defer again.Close()
	waitLineCheck(t, "restored disabled inventory", func() bool { n := again.Snapshot().PlatformRelays; return len(n) == 1 && !n[0].Enabled })
}
