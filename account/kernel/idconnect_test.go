package kernel

import (
	"encoding/binary"
	"encoding/json"
	"strings"
	"testing"
	"testing/iotest"
	"time"

	"quietdesk/account/wire"
)

type idPair struct {
	f            exchangeFixture
	host, viewer *Kernel
	serial       uint32
}

func newIDPair(t *testing.T) *idPair {
	t.Helper()
	f := newExchangeFixture(t)
	host := f.kernel(t, otherAccount, time.Hour)
	viewer := f.kernel(t, fixtureAccount, 2*time.Hour)
	host.mu.Lock()
	host.metadata.Caps = []string{"host", "qdax1"}
	host.state.Device.NID = 987654321
	host.state.Certificate = f.cert(t, host, host.state.Info.ServerID, host.state.CertExp)
	host.state.Info.Features.IDConnect = true
	host.mu.Unlock()
	if _, err := host.SetIDConnect(IDConnectPatch{}); err != nil {
		t.Fatal(err)
	}
	return &idPair{f: f, host: host, viewer: viewer}
}

func idString(value string) *string { return &value }

func (p *idPair) offer(t *testing.T, deliver bool) wire.SessionIncomingEvent {
	t.Helper()
	p.serial++
	var token [16]byte
	binary.BigEndian.PutUint32(token[12:], p.serial)
	id := "s_" + wire.EncodeB64U(token[:])
	event := wire.SessionIncomingEvent{Session: id, ExpiresAt: p.f.clock.Now().Add(2 * time.Minute).Unix(),
		Routes: []wire.SessionRouteKind{wire.SessionRelay},
		Viewer: wire.SessionViewer{SessionHost: wire.SessionHost{NID: 123456789, Name: "Synthetic viewer", Platform: "macos"},
			UUID: p.viewer.Snapshot().Device.UUID, Account: "Fixture account", AccountID: fixtureAccount}}
	p.viewer.mu.Lock()
	if p.viewer.idSessions == nil {
		p.viewer.idSessions = make(map[string]*idSession)
	}
	p.viewer.idSessions[id] = &idSession{nid: 987654321, expires: event.ExpiresAt, routes: []Route{{Kind: "relay"}}}
	p.viewer.mu.Unlock()
	if deliver {
		p.deliver(event)
	}
	return event
}

func (p *idPair) deliver(event wire.SessionIncomingEvent) {
	p.host.mu.Lock()
	defer p.host.mu.Unlock()
	p.host.addIncomingLocked(event, p.f.clock.Now().Unix())
	p.host.refreshLocked()
}

func (p *idPair) proof(t *testing.T, offer wire.SessionIncomingEvent, secret string) (ExchangeStep, string, string) {
	t.Helper()
	v, err := p.viewer.ViewerStartID(987654321, secret, offer.Session)
	if err != nil {
		t.Fatal(err)
	}
	h, err := p.host.HostStart()
	if err != nil {
		t.Fatal(err)
	}
	first, err := p.host.HostStep(t.Context(), h.Session, v.Send)
	if err != nil {
		t.Fatal(err)
	}
	second, err := p.viewer.ViewerStep(t.Context(), v.Session, first.Send)
	if err != nil {
		t.Fatal(err)
	}
	step, err := p.host.HostStep(t.Context(), h.Session, second.Send)
	if err != nil {
		t.Fatal(err)
	}
	return step, h.Session, v.Session
}

func (p *idPair) reject(t *testing.T, offer wire.SessionIncomingEvent, secret string, reason wire.ExchangeReason) ExchangeResult {
	t.Helper()
	step, _, viewer := p.proof(t, offer, secret)
	finish, err := p.viewer.ViewerStep(t.Context(), viewer, step.Send)
	if err != nil {
		t.Fatal(err)
	}
	if finish.Result == nil || finish.Result.OK || finish.Result.Reason != reason {
		t.Fatalf("expected authenticated rejection %s", reason)
	}
	return *finish.Result
}

func (p *idPair) allow(t *testing.T, offer wire.SessionIncomingEvent, secret string, persistent bool) ExchangeCredential {
	t.Helper()
	step, host, viewer := p.proof(t, offer, secret)
	if step.Decision == nil || step.Decision.Session != offer.Session ||
		step.Decision.Scope != wire.ScopeDesktop || step.Decision.Peer.AccountID != fixtureAccount {
		t.Fatal("code proof did not issue a bound desktop decision")
	}
	cred := newCredential(t, step.Decision)
	if persistent {
		cred.Persistent = true
		cred.ExpiresAt = 0
	}
	final, err := p.host.HostFinish(host, true, &cred)
	if err != nil {
		t.Fatal(err)
	}
	finish, err := p.viewer.ViewerStep(t.Context(), viewer, final.Send)
	if err != nil {
		t.Fatal(err)
	}
	if finish.Result == nil || !finish.Result.OK || finish.Result.Credential == nil ||
		finish.Result.Credential.Scope != wire.ScopeDesktop || finish.Result.Credential.Persistent != persistent {
		t.Fatal("viewer did not receive the same desktop credential")
	}
	return *finish.Result.Credential
}

func TestIDVerificationModesAndStorage(t *testing.T) {
	p := newIDPair(t)
	const password = "fixture-only fixed password"
	if err := p.host.SetIDPassword(password); err != nil {
		t.Fatal(err)
	}
	code := p.host.Snapshot().IDConnect.Code
	p.reject(t, p.offer(t, true), password, wire.ExchangeBadSecret)
	p.allow(t, p.offer(t, true), strings.ToLower(code[:3])+"-"+code[3:], false)
	if _, err := p.host.SetIDConnect(IDConnectPatch{Verify: idString("fixed")}); err != nil {
		t.Fatal(err)
	}
	p.reject(t, p.offer(t, true), code, wire.ExchangeBadSecret)
	p.allow(t, p.offer(t, true), " "+password+" ", false)
	if _, err := p.host.SetIDConnect(IDConnectPatch{Verify: idString("both")}); err != nil {
		t.Fatal(err)
	}
	p.allow(t, p.offer(t, true), code, false)
	p.allow(t, p.offer(t, true), password, false)
	view, err := json.Marshal(p.host.Snapshot())
	if err != nil {
		t.Fatal(err)
	}
	state, err := p.host.store.load()
	if err != nil {
		t.Fatal(err)
	}
	stored, err := json.Marshal(state)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(view), password) || strings.Contains(string(stored), password) ||
		len(state.idSettings().Hash) != passwordHashBytes || len(state.idSettings().Salt) != passwordSaltBytes {
		t.Fatal("fixed password escaped the salted hash storage boundary")
	}
}

func TestIDFailuresRotateAndEscalateLockThenResetOnSuccess(t *testing.T) {
	p := newIDPair(t)
	const password = "fixture-only fixed password"
	if err := p.host.SetIDPassword(password); err != nil {
		t.Fatal(err)
	}
	if _, err := p.host.SetIDConnect(IDConnectPatch{Verify: idString("both")}); err != nil {
		t.Fatal(err)
	}
	for _, want := range []int{300, 900} {
		old := p.host.Snapshot().IDConnect.Code
		for range 5 {
			p.reject(t, p.offer(t, true), "synthetic incorrect value", wire.ExchangeBadSecret)
		}
		view := p.host.Snapshot().IDConnect
		if view.Code == old || view.LockedUntil-p.f.clock.Now().Unix() != int64(want) {
			t.Fatal("failure threshold did not rotate the temporary code and lock admission")
		}
		result := p.reject(t, p.offer(t, true), password, wire.ExchangeLocked)
		if result.RetryAfter != want {
			t.Fatal("lock ignored the correct fixed password or omitted retry timing")
		}
		p.f.clock.advance(time.Duration(want+1) * time.Second)
	}
	p.allow(t, p.offer(t, true), p.host.Snapshot().IDConnect.Code, false)
	if state, err := p.host.store.load(); err != nil || state.idSettings().LockLevel != 0 || state.idSettings().Failures != 0 {
		t.Fatal("successful handshake did not reset lock history")
	}
}

func TestIDLockDetailsRequireASignedIncomingOffer(t *testing.T) {
	p := newIDPair(t)
	for range 5 {
		p.reject(t, p.offer(t, true), "synthetic incorrect value", wire.ExchangeBadSecret)
	}
	code := p.host.Snapshot().IDConnect.Code
	unbound := p.reject(t, p.offer(t, false), code, wire.ExchangeNoSession)
	if unbound.RetryAfter != 0 {
		t.Fatal("an unbound viewer learned the target's lockout duration")
	}

	bound := p.offer(t, false)
	timer := time.AfterFunc(25*time.Millisecond, func() { p.deliver(bound) })
	defer timer.Stop()
	locked := p.reject(t, bound, code, wire.ExchangeLocked)
	if locked.RetryAfter != 300 {
		t.Fatal("the signed offer lost the current lockout duration")
	}
}

func TestIDLockPersistsEvenWhenCodeRotationFails(t *testing.T) {
	p := newIDPair(t)
	now := p.f.clock.Now().Unix()
	for range 4 {
		p.reject(t, p.offer(t, true), "synthetic incorrect value", wire.ExchangeBadSecret)
	}
	p.host.mu.Lock()
	random := p.host.random
	p.host.random = iotest.ErrReader(ErrInvalid)
	err := p.host.recordIDFailureLocked(now, nil)
	p.host.random = random
	p.host.mu.Unlock()
	if err != ErrInternal {
		t.Fatal("lockout hid a failed code rotation")
	}
	disk, err := p.host.store.load()
	if err != nil {
		t.Fatal(err)
	}
	locked := disk.idSettings()
	if locked.Code != "" || locked.LockedUntil != now+300 || locked.LockLevel != 1 || locked.Failures != 0 {
		t.Fatal("rotation failure kept the previous code or lost the lockout")
	}
	p.host.mu.Lock()
	p.host.maintainIDCodeLocked(now)
	p.host.mu.Unlock()
	recovered := p.host.Snapshot().IDConnect
	if recovered.Code == "" || recovered.LockedUntil != now+300 {
		t.Fatal("code recovery did not preserve the active lockout")
	}
}

func TestIDOfferIsBoundAndConsumedOnce(t *testing.T) {
	p := newIDPair(t)
	code := p.host.Snapshot().IDConnect.Code
	for _, mutate := range []func(*wire.SessionIncomingEvent){
		func(event *wire.SessionIncomingEvent) { event.Viewer.UUID = fixturePeer },
		func(event *wire.SessionIncomingEvent) {
			event.Viewer.AccountID = "10000000-0000-4000-8000-030303030303"
		},
		func(event *wire.SessionIncomingEvent) { event.ExpiresAt = p.f.clock.Now().Unix() - 1 },
	} {
		event := p.offer(t, false)
		mutate(&event)
		p.deliver(event)
		p.reject(t, event, code, wire.ExchangeNoSession)
	}
	event := p.offer(t, false)
	timer := time.AfterFunc(25*time.Millisecond, func() { p.deliver(event) })
	defer timer.Stop()
	p.allow(t, event, code, false)
	p.reject(t, event, code, wire.ExchangeNoSession)
}

func TestIDPolicyAndConfirmedPersistentCredential(t *testing.T) {
	p := newIDPair(t)
	for _, policy := range []string{"accountOnly", "none"} {
		if _, err := p.host.SetIDConnect(IDConnectPatch{Permission: idString(policy)}); err != nil {
			t.Fatal(err)
		}
		if policy == "none" && p.host.Snapshot().Settings.AccountDirect {
			t.Fatal("none only disabled cross-account connections")
		}
		p.reject(t, p.offer(t, true), p.host.Snapshot().IDConnect.Code, wire.ExchangeNotAllowed)
	}
	if _, err := p.host.SetIDConnect(IDConnectPatch{Permission: idString("confirm")}); err != nil {
		t.Fatal(err)
	}
	event := p.offer(t, true)
	step, host, viewer := p.proof(t, event, p.host.Snapshot().IDConnect.Code)
	if step.Decision == nil || step.Decision.Action != "confirm" {
		t.Fatal("valid proof bypassed local confirmation")
	}
	denial, err := p.host.HostFinish(host, false, nil)
	if err != nil {
		t.Fatal(err)
	}
	result, err := p.viewer.ViewerStep(t.Context(), viewer, denial.Send)
	if err != nil || result.Result == nil || result.Result.Reason != wire.ExchangeDenied || denial.EndSession != event.Session {
		t.Fatal("confirmation denial did not reach the viewer before reporting the result")
	}
	if err := p.host.CompleteIDRejection(event.Session); err != nil {
		t.Fatal(err)
	}
	cred := p.allow(t, p.offer(t, true), p.host.Snapshot().IDConnect.Code, true)
	if !cred.Persistent || cred.ExpiresAt != 0 {
		t.Fatal("confirmed desktop trust did not survive as a persistent credential")
	}
}

func TestIDCancellationRetiresClaimedOffer(t *testing.T) {
	p := newIDPair(t)
	if _, err := p.host.SetIDConnect(IDConnectPatch{Permission: idString("confirm")}); err != nil {
		t.Fatal(err)
	}
	event := p.offer(t, true)
	_, host, _ := p.proof(t, event, p.host.Snapshot().IDConnect.Code)
	p.host.CancelExchange(host)
	p.host.mu.Lock()
	defer p.host.mu.Unlock()
	if p.host.idSessions[event.Session] != nil || p.host.pendingIDEnds[event.Session] == nil ||
		p.host.pendingIDEnds[event.Session].result != wire.SessionFailed {
		t.Fatal("cancellation left a consumed offer without a signed end report")
	}
}

func TestIDRejectsWrongTargetAndExpiredPersistentGrant(t *testing.T) {
	p := newIDPair(t)
	event := p.offer(t, true)
	start, err := p.viewer.ViewerStartID(987654321, p.host.Snapshot().IDConnect.Code, event.Session)
	if err != nil {
		t.Fatal(err)
	}
	p.host.mu.Lock()
	p.host.state.Device.NID = 987654322
	p.host.state.Certificate = p.f.cert(t, p.host, p.host.state.Info.ServerID, p.host.state.CertExp)
	p.host.state.Device.NID = 987654321
	p.host.mu.Unlock()
	host, err := p.host.HostStart()
	if err != nil {
		t.Fatal(err)
	}
	reply, err := p.host.HostStep(t.Context(), host.Session, start.Send)
	if err != nil {
		t.Fatal(err)
	}
	if step, err := p.viewer.ViewerStep(t.Context(), start.Session, reply.Send); err == nil || len(step.Send) != 0 {
		t.Fatal("a valid certificate for the wrong NID obtained the encrypted proof")
	}
	p.host.mu.Lock()
	p.host.state.CertExp = p.f.clock.Now().Add(10 * time.Second).Unix()
	p.host.state.Certificate = p.f.cert(t, p.host, p.host.state.Info.ServerID, p.host.state.CertExp)
	p.host.mu.Unlock()
	if _, err := p.host.SetIDConnect(IDConnectPatch{Permission: idString("confirm")}); err != nil {
		t.Fatal(err)
	}
	step, hostID, viewerID := p.proof(t, p.offer(t, true), p.host.Snapshot().IDConnect.Code)
	credential := newCredential(t, step.Decision)
	credential.Persistent, credential.ExpiresAt = true, 0
	finish, err := p.host.HostFinish(hostID, true, &credential)
	if err != nil {
		t.Fatal(err)
	}
	p.f.clock.advance(11 * time.Second)
	if result, err := p.viewer.ViewerStep(t.Context(), viewerID, finish.Send); err == nil || result.Result != nil && result.Result.OK {
		t.Fatal("a persistent grant was accepted after expiry of the verifying host certificate")
	}
}

func TestIDRotationDoesNotDisruptExistingCredentialSessions(t *testing.T) {
	p := newIDPair(t)
	code := func() string { return p.host.Snapshot().IDConnect.Code }
	for _, entry := range []struct {
		label string
		delay time.Duration
	}{
		{"hourly", time.Hour}, {"12h", 12 * time.Hour}, {"daily", 24 * time.Hour},
	} {
		if _, err := p.host.SetIDConnect(IDConnectPatch{Rotate: idString(entry.label)}); err != nil {
			t.Fatal(err)
		}
		before := code()
		event := p.offer(t, true)
		p.host.mu.Lock()
		current := p.host.state.idSettings()
		current.CodeIssuedAt = p.f.clock.Now().Add(-entry.delay).Unix()
		if err := p.host.setIDLocked(current); err != nil {
			p.host.mu.Unlock()
			t.Fatal(err)
		}
		p.host.idSessions[event.Session].authorized = true
		p.host.maintainIDCodeLocked(p.f.clock.Now().Unix())
		p.host.mu.Unlock()
		if code() != before {
			t.Fatal("scheduled renewal replaced a code while a session was active")
		}
		p.host.mu.Lock()
		delete(p.host.idSessions, event.Session)
		p.host.maintainIDCodeLocked(p.f.clock.Now().Unix())
		p.host.mu.Unlock()
		if code() == before {
			t.Fatal("scheduled code did not rotate when the active session ended")
		}
	}
	if _, err := p.host.SetIDConnect(IDConnectPatch{Rotate: idString("manual")}); err != nil {
		t.Fatal(err)
	}
	before := code()
	p.host.mu.Lock()
	p.host.maintainIDCodeLocked(p.f.clock.Now().Add(25 * time.Hour).Unix())
	p.host.mu.Unlock()
	if code() != before {
		t.Fatal("manual rotation unexpectedly ran on a timer")
	}
	if _, err := p.host.RefreshIDCode(); err != nil || code() == before {
		t.Fatal("manual refresh did not change the code")
	}
	if _, err := p.host.SetIDConnect(IDConnectPatch{Rotate: idString("afterSession")}); err != nil {
		t.Fatal(err)
	}
	event := p.offer(t, true)
	before = code()
	p.host.mu.Lock()
	p.host.idSessions[event.Session].active = true
	p.host.retireIDLocked(event.Session, p.f.clock.Now().Unix())
	p.host.mu.Unlock()
	if code() == before {
		t.Fatal("host completion did not refresh the after-session code")
	}
}
