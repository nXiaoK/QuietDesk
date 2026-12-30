package kernel

import (
	"bytes"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"quietdesk/account/wire"
)

func activeIDPolicy(t *testing.T, k *Kernel, policy *wire.IDSecurityPolicy) {
	t.Helper()
	k.mu.Lock()
	defer k.mu.Unlock()
	next := k.state
	next.Info.Policy.IDConnect = policy
	if err := k.applyIDPolicyLocked(&next, k.client.now().Unix()); err != nil {
		t.Fatal(err)
	}
	if err := k.storeLocked(next); err != nil {
		t.Fatal(err)
	}
}

func recentIDVisit(t *testing.T, k *Kernel, sid string) IDVisitor {
	t.Helper()
	state := k.Snapshot().IDConnect
	for _, visit := range state.RecentVisitors {
		if visit.ID == sid {
			return visit
		}
	}
	t.Fatal("missing verified visitor")
	return IDVisitor{}
}

func TestIDListModesRejectBeforeLockAndDoNotAffectSameAccount(t *testing.T) {
	p := newIDPair(t)
	black := IDListUpdate{List: "blacklist", IDListTarget: IDListTarget{Kind: "account", AccountID: fixtureAccount}}
	white := IDListUpdate{List: "whitelist", IDListTarget: IDListTarget{Kind: "device", DeviceID: p.viewer.Snapshot().Device.NID}}
	for _, target := range []IDListUpdate{black, white} {
		if _, err := p.host.AddIDListEntry(target); err != nil {
			t.Fatal(err)
		}
	}
	code := p.host.Snapshot().IDConnect.Code
	p.allow(t, p.offer(t, true), code, false)
	if _, err := p.host.SetIDListMode("blacklist"); err != nil {
		t.Fatal(err)
	}
	p.host.mu.Lock()
	state := p.host.state.idSettings()
	state.Failures = 2
	state.LockedUntil = p.f.clock.Now().Add(time.Minute).Unix()
	err := p.host.setIDLocked(state)
	p.host.mu.Unlock()
	if err != nil {
		t.Fatal(err)
	}
	known := p.offer(t, true)
	blocked := p.reject(t, known, "wrong code", wire.ExchangeNotAllowed)
	if blocked.RetryAfter != 0 || recentIDVisit(t, p.host, known.Session).Result != visitBlocked {
		t.Fatal("list rejection revealed a lock or omitted the authenticated blocked visit")
	}
	disk, err := p.host.store.load()
	if err != nil || disk.idSettings().Failures != 2 || disk.idSettings().LockedUntil != state.LockedUntil {
		t.Fatal("blacklist hit changed the failure counter or lock")
	}

	p.host.mu.Lock()
	state = p.host.state.idSettings()
	state.LockedUntil = 0
	err = p.host.setIDLocked(state)
	p.host.mu.Unlock()
	if err != nil {
		t.Fatal(err)
	}
	if _, err := p.host.SetIDListMode("whitelist"); err != nil {
		t.Fatal(err)
	}
	p.allow(t, p.offer(t, true), code, false)
	if _, err := p.host.RemoveIDListEntry(white); err != nil {
		t.Fatal(err)
	}
	p.reject(t, p.offer(t, true), code, wire.ExchangeNotAllowed)
	forged := p.offer(t, false)
	forged.Viewer.NID++
	p.deliver(forged)
	p.reject(t, forged, code, wire.ExchangeNoSession)
	if slices.ContainsFunc(p.host.Snapshot().IDConnect.RecentVisitors, func(visit IDVisitor) bool {
		return visit.ID == forged.Session
	}) {
		t.Fatal("a mismatched signed offer generated an attested history entry")
	}

	sameAccount := p.f.kernel(t, otherAccount, time.Hour)
	viewer, host, first := startExchange(t, sameAccount, p.host)
	second, err := sameAccount.ViewerStep(t.Context(), viewer.Session, first)
	if err != nil {
		t.Fatal(err)
	}
	decision, err := p.host.HostStep(t.Context(), host.Session, second.Send)
	if err != nil || decision.Decision == nil || decision.Decision.Scope != wire.ScopeFull {
		t.Fatal("the empty code whitelist affected same-account approval", err)
	}
}

func TestIDListBoundsAndEncryptedState(t *testing.T) {
	p := newIDPair(t)
	for _, list := range []string{"blacklist", "whitelist"} {
		for i := range maxIDListEntries {
			input := IDListUpdate{List: list, Label: "disposable private label",
				IDListTarget: IDListTarget{Kind: "device", DeviceID: 100000000 + i}}
			if _, err := p.host.AddIDListEntry(input); err != nil {
				t.Fatal(err)
			}
		}
		overflow := IDListUpdate{List: list, IDListTarget: IDListTarget{Kind: "device", DeviceID: 100000000 + maxIDListEntries}}
		if _, err := p.host.AddIDListEntry(overflow); PublicError(err).Code != string(wire.CodeQuotaExceeded) {
			t.Fatal("list exceeded its independent size limit")
		}
	}
	found, err := p.host.IDConnectLists()
	if err != nil || len(found.Blacklist) != maxIDListEntries || len(found.Whitelist) != maxIDListEntries {
		t.Fatal("list state did not preserve both configured bounds")
	}
	found.Blacklist[0].Label = "mutated only in caller"
	disk, err := p.host.store.load()
	if err != nil || disk.IDConnect.Lists.Blacklist[0].Label != "disposable private label" {
		t.Fatal("loaded list was not durably persisted")
	}
	raw, err := os.ReadFile(p.host.store.path())
	if err != nil || bytes.Contains(raw, []byte("disposable private label")) {
		t.Fatal("list labels were not encrypted in account state")
	}
	readCopy, err := p.host.IDConnectLists()
	if err != nil || readCopy.Blacklist[0].Label != "disposable private label" {
		t.Fatal("returned list shared mutable storage with kernel")
	}
}

func TestIDPendingVisitCanBeBlockedAndReportedBeforeNativeConsent(t *testing.T) {
	p := newIDPair(t)
	if _, err := p.host.SetIDConnect(IDConnectPatch{Permission: idString("confirm")}); err != nil {
		t.Fatal(err)
	}
	if _, err := p.host.SetIDListMode("blacklist"); err != nil {
		t.Fatal(err)
	}
	offer := p.offer(t, true)
	code := p.host.Snapshot().IDConnect.Code
	ready, host, viewer := p.proof(t, offer, code)
	if ready.Decision == nil || ready.Decision.Action != "confirm" || ready.Decision.Session != offer.Session {
		t.Fatal("verified code did not hold for native consent")
	}
	visit := recentIDVisit(t, p.host, offer.Session)
	saved, err := p.host.store.load()
	if err != nil || visit.Result != visitPending || saved.IDConnect.RecentVisitors[0] != visit {
		t.Fatal("native confirmation appeared before durable attestation")
	}
	if _, err := p.host.BlockIDVisitor(p.offer(t, false).Session); err != ErrNotFound {
		t.Fatal("unbound code could supply a blacklist identity")
	}

	var reports atomic.Int32
	p.host.mu.Lock()
	p.host.state.Info.Features.Reports = true
	device := p.host.state.Identity.register(p.host.metadata)
	p.host.mu.Unlock()
	key, _ := device.PublicKey()
	const reportID = "a210dfb7-08e0-453f-a43b-18d05e566892"
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		data, err := io.ReadAll(r.Body)
		signed, signatureErr := wire.ReadRequestHeaders(r.Header)
		var report wire.ReportRequest
		if r.URL.Path != "/api/v1/reports" || err != nil || signatureErr != nil ||
			wire.VerifyRequest(r.Method, r.RequestURI, data, signed, key, p.f.clock.Now()) != nil ||
			json.Unmarshal(data, &report) != nil || report.Session != visit.ID {
			t.Error("report was not signed against the verified visit session")
			fixtureFailure(w, wire.CodeBadSignature)
			return
		}
		reports.Add(1)
		jsonReply(w, http.StatusOK, wire.ReportResponse{ID: reportID})
	}))
	t.Cleanup(server.Close)
	p.host.mu.Lock()
	p.host.client = p.host.configuredClient(server.URL, "", 0)
	p.host.mu.Unlock()
	if result, err := p.host.SubmitReport(t.Context(), wire.ReportRequest{Session: visit.ID, Reason: "other"}); err != nil || result.ID != reportID || reports.Load() != 1 {
		t.Fatal("verified visitor could not be reported during pending consent", err)
	}

	list, err := p.host.BlockIDVisitor(offer.Session)
	if err != nil || len(list.Blacklist) != 1 || list.Blacklist[0].DeviceID != visit.DeviceID || list.Mode != "blacklist" {
		t.Fatal("action did not bind the verified visitor to its numeric device ID", err)
	}
	credential := newCredential(t, ready.Decision)
	finish, err := p.host.HostFinish(host, true, &credential)
	if err != nil || finish.Rejected == nil || finish.EndSession != offer.Session {
		t.Fatal("stale native approval did not receive an authoritative rejection", err)
	}
	view, err := p.viewer.ViewerStep(t.Context(), viewer, finish.Send)
	if err != nil || view.Result == nil || view.Result.OK || view.Result.Reason != wire.ExchangeNotAllowed ||
		recentIDVisit(t, p.host, offer.Session).Result != visitBlocked {
		t.Fatal("block at confirmation did not stop the signed exchange")
	}
}

func TestIDPolicyTighteningRepairsLegacySecretAndDoesNotRevertOnRelaxation(t *testing.T) {
	p := newIDPair(t)
	if err := p.host.SetIDPassword("合成密碼甲乙丙丁"); err != nil {
		t.Fatal(err)
	}
	if _, err := p.host.SetIDConnect(IDConnectPatch{Verify: idString("both"), CodeStyle: idString("digits6"),
		Rotate: idString("manual"), Permission: idString("confirm")}); err != nil {
		t.Fatal(err)
	}
	p.host.mu.Lock()
	legacy := p.host.state.idSettings()
	legacy.PasswordLength = 0
	err := p.host.setIDLocked(legacy)
	p.host.mu.Unlock()
	if err != nil {
		t.Fatal(err)
	}
	candidate := p.offer(t, true)
	decision, host, viewer := p.proof(t, candidate, legacy.Code)
	if decision.Decision == nil {
		t.Fatal("legacy proof could not reach consent")
	}
	strict := &wire.IDSecurityPolicy{MinCodeStyle: "alnum8", AllowFixedPassword: true, MinFixedPassword: 12}
	activeIDPolicy(t, p.host, strict)
	read := p.host.Snapshot()
	state := read.IDConnect
	if state.Verify != "temp" || state.Rotate != "afterSession" || state.CodeStyle != "alnum8" ||
		len(state.Code) != 8 || state.Code == legacy.Code || state.HasPassword || !state.AllowsFixedPassword ||
		state.MinFixedPassword != 12 {
		t.Fatal("policy did not atomically apply stronger code, rotation, and legacy password restrictions")
	}
	for _, option := range []struct{ field, value string }{{"codeStyle", "digits6"}, {"codeStyle", "alnum6"},
		{"rotate", "manual"}, {"verify", "fixed"}, {"verify", "both"}} {
		if !slices.ContainsFunc(state.Restrictions, func(r IDRestriction) bool {
			return r.Field == option.field && r.Value == option.value && r.Reason != ""
		}) {
			t.Fatal("restricted option missing its reason")
		}
	}
	newKey := newCredential(t, decision.Decision)
	finished, err := p.host.HostFinish(host, true, &newKey)
	if err != nil || finished.Rejected == nil || finished.EndSession != candidate.Session {
		t.Fatal("native consent accepted a superseded proof", err)
	}
	outcome, err := p.viewer.ViewerStep(t.Context(), viewer, finished.Send)
	if err != nil || outcome.Result == nil || outcome.Result.OK || outcome.Result.Reason != wire.ExchangeNotAllowed {
		t.Fatal("viewer was not rejected after stricter server policy", err)
	}
	if err := p.host.SetIDPassword("合成密碼甲乙丙丁"); PublicError(err).Code != string(wire.CodeNotAllowed) {
		t.Fatal("new short secret bypassed the current policy")
	}
	if err := p.host.SetIDPassword("合成密碼甲乙丙丁戊己庚辛"); err != nil {
		t.Fatal("compliant Unicode replacement was rejected", err)
	}
	activeIDPolicy(t, p.host, strict)
	activeIDPolicy(t, p.host, nil)
	read = p.host.Snapshot()
	if read.IDConnect.Verify != "temp" || read.IDConnect.Rotate != "afterSession" ||
		read.IDConnect.CodeStyle != "alnum8" || len(read.IDConnect.Restrictions) != 0 || !read.IDConnect.HasPassword {
		t.Fatal("policy relaxation silently rewrote the active settings")
	}
	if len(read.Notices) != 1 || read.Notices[0].Type != "idPolicy" {
		t.Fatal("policy emitted repeated or missing adjustment notices")
	}
	disk, err := p.host.store.load()
	if err != nil || disk.IDConnect.PasswordLength != 12 || disk.IDConnect.Verify != "temp" {
		t.Fatal("effective policy adjustment and measured length were not persisted")
	}
}

func TestIDTrustedHeartbeatRechecksListAfterRemoteAdmission(t *testing.T) {
	p := newIDPair(t)
	offer := p.offer(t, true)
	started, resume := make(chan struct{}), make(chan struct{})
	ended := make(chan wire.SessionResult, 1)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case strings.HasSuffix(r.URL.Path, "/heartbeat"):
			close(started)
			select {
			case <-resume:
			case <-r.Context().Done():
				return
			}
			jsonReply(w, http.StatusOK, wire.SessionHeartbeatResponse{OK: true, TTL: 90})
		case strings.HasSuffix(r.URL.Path, "/end"):
			var input wire.EndSessionRequest
			if json.NewDecoder(r.Body).Decode(&input) != nil {
				t.Error("invalid remote end request")
			}
			ended <- input.Result
			jsonReply(w, http.StatusOK, wire.OKResponse{OK: true})
		default:
			http.NotFound(w, r)
		}
	}))
	t.Cleanup(server.Close)
	release := sync.OnceFunc(func() { close(resume) })
	defer release()
	p.host.mu.Lock()
	p.host.client = p.host.configuredClient(server.URL, "", 0)
	p.host.mu.Unlock()
	sid, err := p.host.ClaimTrustedID(t.Context(), offer.Viewer.UUID, offer.Viewer.AccountID)
	if err != nil || sid != offer.Session {
		t.Fatal("valid trusted offer was unavailable", err)
	}
	result := make(chan error, 1)
	go func() { result <- p.host.BeginIDSession(t.Context(), sid, "host", "relay") }()
	select {
	case <-started:
	case <-time.After(3 * time.Second):
		t.Fatal("trusted first heartbeat did not reach the server")
	}
	if _, err := p.host.BlockIDVisitor(sid); err != nil {
		t.Fatal(err)
	}
	if _, err := p.host.SetIDListMode("blacklist"); err != nil {
		t.Fatal(err)
	}
	release()
	select {
	case err := <-result:
		if err != ErrNotFound {
			t.Fatal("remote heartbeat made stale trusted consent active", err)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("trusted begin did not settle")
	}
	select {
	case result := <-ended:
		if result != wire.SessionDenied {
			t.Fatal("remote side did not receive the policy denial")
		}
	case <-time.After(3 * time.Second):
		t.Fatal("remote heartbeat was not rolled back by the end report")
	}
	if visit := recentIDVisit(t, p.host, sid); visit.Result != visitBlocked {
		t.Fatal("trusted denial was not reflected in history")
	}
}

func TestNewestVerifiedVisitsAreBoundedAndRetirementExpiresPending(t *testing.T) {
	p := newIDPair(t)
	if _, err := p.host.SetIDConnect(IDConnectPatch{Permission: idString("confirm")}); err != nil {
		t.Fatal(err)
	}
	code := p.host.Snapshot().IDConnect.Code
	for range maxIDVisitors {
		offer := p.offer(t, true)
		step, host, viewer := p.proof(t, offer, code)
		if step.Decision == nil {
			t.Fatal("valid code did not reach consent")
		}
		finished, err := p.host.HostFinish(host, false, nil)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := p.viewer.ViewerStep(t.Context(), viewer, finished.Send); err != nil {
			t.Fatal(err)
		}
	}
	authenticated := p.offer(t, true)
	step, _, _ := p.proof(t, authenticated, code)
	if step.Decision == nil {
		t.Fatal("last authenticated visit did not reach consent")
	}
	before := p.host.Snapshot().IDConnect.RecentVisitors
	if len(before) != maxIDVisitors || before[0].ID != authenticated.Session || before[0].Result != visitPending {
		t.Fatal("rolling visit history omitted its newest pending decision")
	}
	before[0].Result = visitApproved
	p.f.clock.advance(3 * time.Minute)
	p.host.mu.Lock()
	p.host.maintainIDSessionsLocked(p.f.clock.Now().Unix())
	p.host.mu.Unlock()
	if visit := recentIDVisit(t, p.host, authenticated.Session); visit.Result != visitExpired {
		t.Fatal("expired pending consent remained visible after its live offer retired")
	}
	next, err := p.host.store.load()
	if err != nil || len(next.IDConnect.RecentVisitors) != maxIDVisitors ||
		next.IDConnect.RecentVisitors[0].Result != visitExpired {
		t.Fatal("expiry or positive visit cap was not durable")
	}
}

func TestInitialIDPolicyAppliesBeforeBackgroundAccountSynchronization(t *testing.T) {
	f := newKernelFixture(t)
	f.mu.Lock()
	f.override = func(w http.ResponseWriter, r *http.Request, _ wire.DeviceRegistration) bool {
		switch r.URL.Path {
		case "/api/v1/server/info":
			info := publishedInfo(t, f.url, f.clock.Now(), f.public)
			info.Features.IDConnect = true
			info.Policy.IDConnect = &wire.IDSecurityPolicy{MinCodeStyle: "alnum8", MinFixedPassword: 15}
			jsonReply(w, http.StatusOK, info)
		case "/api/v1/events":
			// Keep the initial event sync from supplying policy a second time.
			<-r.Context().Done()
		default:
			return false
		}
		return true
	}
	f.mu.Unlock()
	k, _ := f.open(t)
	if err := k.LoginPassword(PasswordLogin{Username: "fixture", Password: "synthetic fixture password"}); err != nil {
		t.Fatal(err)
	}
	waitFor(t, func() bool { return k.Snapshot().Phase == LoggedIn })
	result := k.Snapshot().IDConnect
	if result == nil || result.CodeStyle != "alnum8" || len(result.Code) != 8 ||
		result.AllowsFixedPassword || result.MinFixedPassword != 15 {
		t.Fatal("first login temporarily exposed weaker ID host policy")
	}
	if err := k.SetIDPassword("合成密碼甲乙丙丁戊己庚辛壬癸一"); PublicError(err).Code != string(wire.CodeNotAllowed) {
		t.Fatal("prohibited fixed password could be installed")
	}
}
