package server

import (
	"crypto/ed25519"
	"crypto/sha256"
	"crypto/tls"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	protocol "quietdesk/relay"

	"quietdesk/account/wire"
	"quietdesk/server/internal/config"
	"quietdesk/server/internal/lines"
	"quietdesk/server/internal/relay"
	"quietdesk/server/internal/testclient"
	"quietdesk/server/internal/testheadscale"
)

func sessionDevice(f *fixture, username string) (*testclient.Client, wire.LoginResponse) {
	f.create(username)
	client := f.device()
	return client, f.logIn(client, username)
}

func hostReport() wire.PresenceRequest {
	return wire.PresenceRequest{Sharing: true, Port: 5908, Caps: []string{"host", "viewer", "qdax1"}, AppVersion: "0.8.0",
		IDConnect: &wire.IDConnectPresence{Accept: true}}
}

func publishPresence(t *testing.T, client *testclient.Client, report wire.PresenceRequest) {
	t.Helper()
	signed[wire.PresenceResponse](t, client, http.MethodPost, "/presence", report, http.StatusOK)
}

func platformRelay(t *testing.T, f *fixture, id string) map[string]ed25519.PublicKey {
	t.Helper()
	address, pin, keys := startPlatformRelayFixture(t, f, id)
	if _, err := f.service.Relay.Upsert(t.Context(), relay.Node{ID: id, Name: "Fixture relay", Address: address, CertSHA256: &pin, Enabled: true}); err != nil {
		t.Fatal(err)
	}
	if health, err := f.service.Relay.Check(t.Context(), id); err != nil || !health.Ticket || health.Version == "" {
		t.Fatalf("signed info probe did not measure the real relay: %v", err)
	}
	return keys
}

func startPlatformRelayFixture(t *testing.T, f *fixture, id string) (string, string, map[string]ed25519.PublicKey) {
	t.Helper()
	_, active, err := f.ring.PublicKeys(t.Context())
	if err != nil {
		t.Fatal(err)
	}
	keys := make(map[string]ed25519.PublicKey, len(active))
	for _, key := range active {
		public, err := key.PublicKey()
		if err != nil {
			t.Fatal(err)
		}
		keys[key.KID] = public
	}
	certSource := httptest.NewTLSServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) {}))
	certificate := certSource.TLS.Certificates[0]
	certSource.Close()
	listener, err := tls.Listen("tcp", "127.0.0.1:0", &tls.Config{Certificates: []tls.Certificate{certificate}})
	if err != nil {
		t.Fatal(err)
	}
	upstream, err := protocol.NewServer(protocol.Config{TicketKeys: keys, TicketIssuer: f.issuer, NodeID: id})
	if err != nil {
		listener.Close()
		t.Fatal(err)
	}
	finished := make(chan struct{})
	go func() { defer close(finished); _ = upstream.Serve(listener, nil) }()
	t.Cleanup(func() { upstream.Close(); listener.Close(); <-finished })
	fingerprint := sha256.Sum256(certificate.Certificate[0])
	return "tls://" + listener.Addr().String(), hex.EncodeToString(fingerprint[:]), keys
}

func TestSignedSessionsAndRelayTickets(t *testing.T) {
	f := newFixture(t, false)
	f.now.Store(time.Now().Unix())
	viewer, viewerIdentity := sessionDevice(f, "session-viewer")
	host, remote := sessionDevice(f, "session-host")
	other := f.device()
	f.logIn(other, "session-host")
	info := func() wire.ServerInfo {
		response, err := f.test.Client().Get(f.test.URL + wire.APIPrefix + "/server/info")
		if err != nil {
			t.Fatal(err)
		}
		return decodeResponse[wire.ServerInfo](t, response, http.StatusOK)
	}
	if flags := info().Features; flags.IDConnect || flags.PlatformRelay {
		t.Fatal("empty inventory advertised an available route")
	}
	report := hostReport()
	publishPresence(t, host, report)
	request := wire.CreateSessionRequest{Target: remote.Device.NID}
	fail(t, viewer, http.MethodPost, "/sessions", request, wire.CodeNoRoute)
	assertSessionCount(t, f, 0)
	failedProbePin := strings.Repeat("0", 64)
	if _, err := f.service.Relay.Upsert(t.Context(), relay.Node{ID: "r1", Name: "Unavailable relay", Address: "tls://127.0.0.1:1", CertSHA256: &failedProbePin, Enabled: true}); err != nil {
		t.Fatal(err)
	}
	keys := platformRelay(t, f, "r2")
	platformRelay(t, f, "r3")
	if flags := info().Features; !flags.IDConnect || !flags.PlatformRelay {
		t.Fatal("healthy relay did not activate route features")
	}
	hostTicket := signed[wire.RelayTicketResponse](t, host, http.MethodPost, "/relay/tickets", wire.RelayTicketRequest{Kind: wire.TicketHost}, http.StatusOK)
	claims, err := wire.VerifyRelayTicket(hostTicket.Ticket, keys, f.issuer, hostTicket.Node, f.clock())
	if err != nil || hostTicket.Node != "r2" && hostTicket.Node != "r3" || hostTicket.DeviceID != host.Device.UUID || claims.Kind != wire.TicketHost || hostTicket.Exp != f.clock().Add(24*time.Hour).Unix() {
		t.Fatal("host ticket claims or node selection are incorrect")
	}
	viewerOnly := f.device()
	viewerOnly.Device.Caps = []string{"viewer"}
	f.logIn(viewerOnly, "session-viewer")
	fail(t, viewerOnly, http.MethodPost, "/relay/tickets", wire.RelayTicketRequest{Kind: wire.TicketHost}, wire.CodeNotAllowed)
	report.Relay = &wire.RelayPresence{Node: "r3", Online: true}
	publishPresence(t, host, report)
	owned := signed[wire.RelayTicketResponse](t, other, http.MethodPost, "/relay/tickets", wire.RelayTicketRequest{Kind: wire.TicketViewer, Target: host.Device.UUID}, http.StatusOK)
	claims, err = wire.VerifyRelayTicket(owned.Ticket, keys, f.issuer, "r3", f.clock())
	if err != nil || claims.Target != host.Device.UUID || claims.DeviceUUID != other.Device.UUID || owned.Exp != f.clock().Add(5*time.Minute).Unix() {
		t.Fatal("same-account viewer ticket did not bind the existing registered node and devices")
	}
	fail(t, viewer, http.MethodPost, "/relay/tickets", wire.RelayTicketRequest{Kind: wire.TicketViewer, Target: host.Device.UUID}, wire.CodeNotFound)
	cursor := signed[wire.EventsResponse](t, host, http.MethodGet, "/events", nil, http.StatusOK).Cursor
	offer := signed[wire.SessionOffer](t, viewer, http.MethodPost, "/sessions", request, http.StatusOK)
	if !wire.ValidSessionID(offer.Session) || len(offer.Routes) != 1 || offer.Routes[0].Kind != wire.SessionRelay || offer.Routes[0].Node != "r3" || offer.ExpiresAt != f.clock().Add(120*time.Second).Unix() {
		t.Fatal("wrong relay offer")
	}
	offered := signed[wire.EventsResponse](t, host, http.MethodGet, fmt.Sprintf("/events?cursor=%d", cursor), nil, http.StatusOK)
	if len(offered.Events) != 1 || offered.Events[0].Type != wire.EventSessionIncoming {
		t.Fatal("wrong host incoming event")
	}
	var incoming wire.SessionIncomingEvent
	if err := json.Unmarshal(offered.Events[0].Data, &incoming); err != nil || incoming.Viewer.UUID != viewer.Device.UUID ||
		incoming.Viewer.AccountID != viewerIdentity.Account.ID || incoming.Viewer.Account != viewerIdentity.Account.DisplayName {
		t.Fatal("incoming event did not bind the viewer identity to its authenticated account")
	}
	if others := signed[wire.EventsResponse](t, other, http.MethodGet, fmt.Sprintf("/events?cursor=%d", cursor), nil, http.StatusOK); len(others.Events) != 0 {
		t.Fatal("incoming event reached a different device")
	}
	bySession := wire.RelayTicketRequest{Kind: wire.TicketViewer, Session: offer.Session}
	renewed := signed[wire.RelayTicketResponse](t, viewer, http.MethodPost, "/relay/tickets", bySession, http.StatusOK)
	fail(t, host, http.MethodPost, "/relay/tickets", bySession, wire.CodeNotFound)
	path := "/sessions/" + offer.Session
	fail(t, viewer, http.MethodPost, path+"/heartbeat", wire.SessionHeartbeatRequest{State: "active", Route: wire.SessionLine}, wire.CodeNotFound)
	heartbeat := signed[wire.SessionHeartbeatResponse](t, host, http.MethodPost, path+"/heartbeat", wire.SessionHeartbeatRequest{State: "active", Route: wire.SessionRelay}, http.StatusOK)
	if !heartbeat.OK || heartbeat.TTL != 90 {
		t.Fatal("bad heartbeat receipt")
	}
	signed[wire.OKResponse](t, viewer, http.MethodPost, path+"/end", wire.EndSessionRequest{Result: wire.SessionBadSecret}, http.StatusOK)
	ended := signed[wire.EventsResponse](t, host, http.MethodGet, fmt.Sprintf("/events?cursor=%d", offered.Cursor), nil, http.StatusOK)
	if len(ended.Events) != 1 || ended.Events[0].Type != wire.EventSessionEnded {
		t.Fatal("host did not see viewer end")
	}
	fail(t, viewer, http.MethodPost, "/relay/tickets", bySession, wire.CodeNotFound)
	assertScalar(t, f, `SELECT count(*) FROM sessions WHERE bad_secret_at IS NOT NULL`, 0)
	assertScalar(t, f, `SELECT count(*) FROM sessions WHERE result='failed'`, 1)
	signed[wire.OKResponse](t, host, http.MethodPost, path+"/end", wire.EndSessionRequest{Result: wire.SessionBadSecret}, http.StatusOK)
	fail(t, host, http.MethodPost, path+"/end", wire.EndSessionRequest{Result: wire.SessionBadSecret}, wire.CodeNotFound)
	assertScalar(t, f, `SELECT count(*) FROM sessions WHERE bad_secret_at IS NOT NULL`, 1)
	assertScalar(t, f, `SELECT count(*) FROM sessions WHERE result='failed'`, 1)
	assertScalar(t, f, `SELECT count(*) FROM audit WHERE action='session.end'`, 1)
	f.assertLogSafe(hostTicket.Ticket, owned.Ticket, renewed.Ticket, offer.Routes[0].Ticket, syntheticPass)
}

func TestUnavailableTargetsReturnIdenticalBodies(t *testing.T) {
	f := newFixture(t, false)
	viewer, _ := sessionDevice(f, "uniform-viewer")
	host, remote := sessionDevice(f, "uniform-host")
	bodyFor := func(target int) string {
		t.Helper()
		response, err := viewer.Do(t.Context(), http.MethodPost, wire.APIPrefix+"/sessions", wire.CreateSessionRequest{Target: target})
		if err != nil {
			t.Fatal(err)
		}
		defer response.Body.Close()
		payload, err := io.ReadAll(response.Body)
		if err != nil || response.StatusCode != http.StatusNotFound {
			t.Fatalf("want uniform 404, got %d", response.StatusCode)
		}
		return string(payload)
	}
	missing := 100000000
	if missing == remote.Device.NID {
		missing++
	}
	want := bodyFor(missing)
	check := func() {
		t.Helper()
		if bodyFor(remote.Device.NID) != want {
			t.Fatal("target state changed the unavailable response")
		}
	}
	check()
	report := hostReport()
	report.Sharing = false
	publishPresence(t, host, report)
	check()
	report.Sharing = true
	report.IDConnect.Accept = false
	publishPresence(t, host, report)
	check()
	report.IDConnect.Accept = true
	publishPresence(t, host, report)
	if _, err := f.db.Exec(`UPDATE accounts SET perms_json='{"idConnectIn":false}' WHERE id=?`, remote.Account.ID); err != nil {
		t.Fatal(err)
	}
	check()
	if _, err := f.db.Exec(`UPDATE devices SET status='revoked' WHERE uuid=?`, remote.Device.UUID); err != nil {
		t.Fatal(err)
	}
	check()
	own := f.logIn(viewer, "uniform-viewer")
	fail(t, viewer, http.MethodPost, "/sessions", wire.CreateSessionRequest{Target: own.Device.NID}, wire.CodeNotAllowed)
	assertSessionCount(t, f, 0)
}

func assertScalar(t *testing.T, f *fixture, query string, want int) {
	t.Helper()
	var got int
	if err := f.db.QueryRow(query).Scan(&got); err != nil || got != want {
		t.Fatalf("wanted %d, got %d (%v)", want, got, err)
	}
}

func assertSessionCount(t *testing.T, f *fixture, want int) {
	t.Helper()
	assertScalar(t, f, `SELECT count(*) FROM sessions`, want)
}

func sessionHeadscale(t *testing.T, f *fixture, maxGrants int) (*testheadscale.Fake, lines.Instance) {
	t.Helper()
	head := testheadscale.New()
	t.Cleanup(head.Close)
	instance, err := f.service.Lines.UpsertInstance(t.Context(), lines.InstanceConfig{Instance: lines.Instance{Name: "Fixture grants", ControlURL: head.URL,
		MaxAccounts: 16, MaxNodes: 64, Enabled: true, GrantsEnabled: maxGrants > 0, MaxActiveGrants: maxGrants}, APIKey: testheadscale.APIKey}, false)
	if err != nil {
		t.Fatal(err)
	}
	return head, instance
}

func verifiedNode(t *testing.T, f *fixture, head *testheadscale.Fake, client *testclient.Client, login wire.LoginResponse, ip string) {
	t.Helper()
	_ = signed[wire.LineEnrollResponse](t, client, http.MethodPost, "/lines/platform/enroll", wire.EmptyRequest{}, http.StatusOK)
	var user string
	if err := f.db.QueryRow(`SELECT hs_user_name FROM account_hs WHERE account_id=?`, login.Account.ID).Scan(&user); err != nil {
		t.Fatal(err)
	}
	name := fmt.Sprintf("qd-%d", login.Device.NID)
	head.AddNode(user, name, ip)
	result := signed[wire.LineNodeResponse](t, client, http.MethodPost, "/lines/platform/node", wire.LineNodeRequest{IP: ip, Hostname: name}, http.StatusOK)
	if !result.Verified {
		t.Fatal("fixture node was not verified")
	}
}

func TestHeadscaleGrantOrderCapacityTimeoutAndStartup(t *testing.T) {
	f := newFixture(t, false)
	f.now.Store(time.Now().Unix())
	head, _ := sessionHeadscale(t, f, 1)
	viewer, local := sessionDevice(f, "grants-viewer")
	host, remote := sessionDevice(f, "grants-host")
	verifiedNode(t, f, head, viewer, local, "100.64.0.10")
	verifiedNode(t, f, head, host, remote, "100.64.0.20")
	report := hostReport()
	publishPresence(t, host, report)
	request := wire.CreateSessionRequest{Target: remote.Device.NID}
	first := signed[wire.SessionOffer](t, viewer, http.MethodPost, "/sessions", request, http.StatusOK)
	if len(first.Routes) != 1 || first.Routes[0].IP != "100.64.0.20" || first.Routes[0].Port != 5908 || !strings.Contains(head.Policy(), `"src":["100.64.0.10"],"dst":["100.64.0.20:5908"]`) {
		t.Fatal("offer did not follow confirmed exact policy")
	}
	fail(t, viewer, http.MethodPost, "/sessions", request, wire.CodeNoRoute)
	assertSessionCount(t, f, 1)
	f.now.Add(120)
	if err := f.service.Sessions.Restore(t.Context()); err != nil {
		t.Fatal(err)
	}
	assertScalar(t, f, `SELECT count(*) FROM hs_grants`, 0)
	waitForPolicyText(t, head, `100.64.0.20:5908`, false)
	fail(t, viewer, http.MethodPost, "/sessions/"+first.Session+"/heartbeat", wire.SessionHeartbeatRequest{State: "active", Route: wire.SessionLine}, wire.CodeNotFound)
	publishPresence(t, host, report)
	platformRelay(t, f, "r1")
	report.Relay = &wire.RelayPresence{Node: "r1", Online: true}
	publishPresence(t, host, report)
	second := signed[wire.SessionOffer](t, viewer, http.MethodPost, "/sessions", request, http.StatusOK)
	if len(second.Routes) != 2 || second.Routes[0].Kind != wire.SessionLine || second.Routes[1].Kind != wire.SessionRelay {
		t.Fatal("expected line first and relay fallback")
	}
	_ = signed[wire.SessionHeartbeatResponse](t, viewer, http.MethodPost, "/sessions/"+second.Session+"/heartbeat", wire.SessionHeartbeatRequest{State: "active", Route: "line:platform"}, http.StatusOK)
	f.now.Add(90)
	if err := f.service.Sessions.Sweep(t.Context()); err != nil {
		t.Fatal(err)
	}
	assertScalar(t, f, `SELECT count(*) FROM hs_grants`, 0)
	waitForPolicyText(t, head, `100.64.0.20:5908`, false)
	publishPresence(t, host, report)
	head.Unhealthy(true)
	third := signed[wire.SessionOffer](t, viewer, http.MethodPost, "/sessions", request, http.StatusOK)
	if len(third.Routes) != 1 || third.Routes[0].Kind != wire.SessionRelay {
		t.Fatal("unacknowledged ACL affected the offer")
	}
	assertScalar(t, f, `SELECT count(*) FROM hs_grants`, 0)
	head.Unhealthy(false)
	waitForPolicyText(t, head, `100.64.0.20:5908`, false)
	var before = signed[wire.EventsResponse](t, viewer, http.MethodGet, "/events", nil, http.StatusOK).Cursor
	signed[wire.OKResponse](t, host, http.MethodPost, "/sessions/"+third.Session+"/end", wire.EndSessionRequest{Result: wire.SessionOK}, http.StatusOK)
	notice := signed[wire.EventsResponse](t, viewer, http.MethodGet, fmt.Sprintf("/events?cursor=%d", before), nil, http.StatusOK)
	if len(notice.Events) != 1 || notice.Events[0].Type != wire.EventSessionEnded {
		t.Fatal("host end did not reach viewer")
	}
}

func waitForPolicyText(t *testing.T, head *testheadscale.Fake, text string, want bool) {
	t.Helper()
	for deadline := time.Now().Add(5 * time.Second); time.Now().Before(deadline); time.Sleep(15 * time.Millisecond) {
		if strings.Contains(head.Policy(), text) == want {
			return
		}
	}
	t.Fatal("ACL policy did not converge")
}

func TestSessionAttemptQuotasDoNotDependOnTargetExistence(t *testing.T) {
	t.Run("account", func(t *testing.T) {
		f := newFixture(t, false)
		viewer, _ := sessionDevice(f, "account-limit")
		f.update(func(s *config.Settings) { s.Limits.SessionAccount.Count = 2 })
		for i := 0; i < 2; i++ {
			fail(t, viewer, http.MethodPost, "/sessions", wire.CreateSessionRequest{Target: 100000010 + i}, wire.CodeTargetUnavailable)
		}
		fail(t, viewer, http.MethodPost, "/sessions", wire.CreateSessionRequest{Target: 100000012}, wire.CodeQuotaExceeded)
	})
	t.Run("target", func(t *testing.T) {
		f := newFixture(t, false)
		viewer, _ := sessionDevice(f, "target-limit")
		f.update(func(s *config.Settings) { s.Limits.SessionTarget.Count = 2 })
		for i := 0; i < 2; i++ {
			fail(t, viewer, http.MethodPost, "/sessions", wire.CreateSessionRequest{Target: 100000010}, wire.CodeTargetUnavailable)
		}
		fail(t, viewer, http.MethodPost, "/sessions", wire.CreateSessionRequest{Target: 100000010}, wire.CodeQuotaExceeded)
		fail(t, viewer, http.MethodPost, "/sessions", wire.CreateSessionRequest{Target: 100000011}, wire.CodeTargetUnavailable)
	})
	t.Run("device and IP", func(t *testing.T) {
		f := newFixture(t, false)
		viewer, _ := sessionDevice(f, "device-limit")
		peer, _ := sessionDevice(f, "ip-limit")
		f.update(func(s *config.Settings) { s.Limits.SessionDevice.Count = 1; s.Limits.SessionIP.Count = 2 })
		fail(t, viewer, http.MethodPost, "/sessions", wire.CreateSessionRequest{Target: 100000010}, wire.CodeTargetUnavailable)
		f.logIn(viewer, "ip-limit")
		fail(t, viewer, http.MethodPost, "/sessions", wire.CreateSessionRequest{Target: 100000011}, wire.CodeQuotaExceeded)
		fail(t, peer, http.MethodPost, "/sessions", wire.CreateSessionRequest{Target: 100000012}, wire.CodeTargetUnavailable)
		other, _ := sessionDevice(f, "same-ip-limit")
		fail(t, other, http.MethodPost, "/sessions", wire.CreateSessionRequest{Target: 100000013}, wire.CodeQuotaExceeded)
	})
}

func TestConcurrentQuotaAndAuthenticatedFailureSuspension(t *testing.T) {
	f := newFixture(t, false)
	f.now.Store(time.Now().Unix())
	viewer, _ := sessionDevice(f, "blocked-viewer")
	host, remote := sessionDevice(f, "blocked-host")
	_ = platformRelay(t, f, "r1")
	report := hostReport()
	report.Relay = &wire.RelayPresence{Node: "r1", Online: true}
	publishPresence(t, host, report)
	f.update(func(s *config.Settings) { s.Limits.SessionTarget.Count = 20; s.Limits.SessionConcurrent = 1 })
	request := wire.CreateSessionRequest{Target: remote.Device.NID}
	for i := 0; i < 10; i++ {
		offer := signed[wire.SessionOffer](t, viewer, http.MethodPost, "/sessions", request, http.StatusOK)
		if i == 0 {
			fail(t, viewer, http.MethodPost, "/sessions", request, wire.CodeQuotaExceeded)
		}
		signed[wire.OKResponse](t, host, http.MethodPost, "/sessions/"+offer.Session+"/end", wire.EndSessionRequest{Result: wire.SessionBadSecret}, http.StatusOK)
	}
	assertScalar(t, f, `SELECT count(*) FROM audit WHERE action='session.viewer_suspended'`, 1)
	if failure := fail(t, viewer, http.MethodPost, "/sessions", request, wire.CodeQuotaExceeded); failure.Error.RetryAfter != 86400 {
		t.Fatal("wrong suspension deadline")
	}
	for _, username := range []string{"different-one", "different-two"} {
		peer, _ := sessionDevice(f, username)
		offer := signed[wire.SessionOffer](t, peer, http.MethodPost, "/sessions", request, http.StatusOK)
		signed[wire.OKResponse](t, host, http.MethodPost, "/sessions/"+offer.Session+"/end", wire.EndSessionRequest{Result: wire.SessionBadSecret}, http.StatusOK)
	}
	assertScalar(t, f, `SELECT count(*) FROM audit WHERE action='session.target_flagged'`, 1)
	f.now.Add(86400)
	if _, err := f.service.Relay.Check(t.Context(), "r1"); err != nil {
		t.Fatal(err)
	}
	publishPresence(t, host, report)
	signed[wire.SessionOffer](t, viewer, http.MethodPost, "/sessions", request, http.StatusOK)
}

func TestHeadscaleRequiresMatchingInstanceAndPublicNetworkPermission(t *testing.T) {
	f := newFixture(t, false)
	first, instance := sessionHeadscale(t, f, 2)
	viewer, local := sessionDevice(f, "same-instance-viewer")
	host, same := sessionDevice(f, "same-instance-host")
	verifiedNode(t, f, first, viewer, local, "100.64.0.10")
	verifiedNode(t, f, first, host, same, "100.64.0.20")
	publishPresence(t, host, hostReport())
	second, _ := sessionHeadscale(t, f, 2)
	other, different := sessionDevice(f, "different-instance-host")
	verifiedNode(t, f, second, other, different, "100.64.0.20")
	publishPresence(t, other, hostReport())
	fail(t, viewer, http.MethodPost, "/sessions", wire.CreateSessionRequest{Target: different.Device.NID}, wire.CodeNoRoute)
	assertSessionCount(t, f, 0)
	if _, err := f.db.Exec(`UPDATE accounts SET perms_json='{"platformNetwork":false}' WHERE id=?`, local.Account.ID); err != nil {
		t.Fatal(err)
	}
	fail(t, viewer, http.MethodPost, "/sessions", wire.CreateSessionRequest{Target: same.Device.NID}, wire.CodeNoRoute)
	if _, err := f.db.Exec(`UPDATE accounts SET perms_json='{}' WHERE id=?`, local.Account.ID); err != nil {
		t.Fatal(err)
	}
	instance.GrantsEnabled = false
	if _, err := f.service.Lines.UpsertInstance(t.Context(), lines.InstanceConfig{Instance: instance, APIKey: testheadscale.APIKey}, false); err != nil {
		t.Fatal(err)
	}
	fail(t, viewer, http.MethodPost, "/sessions", wire.CreateSessionRequest{Target: same.Device.NID}, wire.CodeNoRoute)
	assertScalar(t, f, `SELECT count(*) FROM hs_grants`, 0)
}

func TestReadyRelaySpreadsHostsAcrossUsableNodes(t *testing.T) {
	f := newFixture(t, false)
	f.now.Store(time.Now().Unix())
	ids := []string{"ra", "rb", "rc"}
	for _, id := range ids {
		address, pin, _ := startPlatformRelayFixture(t, f, id)
		if _, _, err := f.service.Relay.Register(t.Context(), relay.Node{ID: id, Name: id, Address: address, CertSHA256: &pin, Enabled: true}); err != nil {
			t.Fatal(err)
		}
		if _, err := f.service.Relay.Check(t.Context(), id); err != nil {
			t.Fatal(err)
		}
	}
	ready := func(preferred, host string) string {
		node, err := f.service.Relay.Ready(t.Context(), f.db, preferred, host)
		if err != nil {
			t.Fatal(err)
		}
		return node.ID
	}
	hosts := map[string]int{}
	for i := range 90 {
		host := "host-" + string(rune('a'+i%26)) + string(rune('a'+i/26))
		chosen := ready("", host)
		if chosen != ready("", host) {
			t.Fatal("a host moved between nodes while the usable set was unchanged")
		}
		hosts[chosen]++
	}
	for _, id := range ids {
		if hosts[id] < 10 {
			t.Fatalf("node %s received %d of 90 hosts", id, hosts[id])
		}
	}
	if ready("rb", "host-aa") != "rb" {
		t.Fatal("a live registration did not keep its node")
	}
	if err := f.service.Relay.SetEnabled(t.Context(), "rb", false); err != nil {
		t.Fatal(err)
	}
	if _, err := f.service.Relay.Ready(t.Context(), f.db, "rb", "host-aa"); !errors.Is(err, sql.ErrNoRows) {
		t.Fatal("a disabled node was still selected")
	}
	for i := range 26 {
		if ready("", "host-"+string(rune('a'+i))+"a") == "rb" {
			t.Fatal("a disabled node was still selected")
		}
	}
}
