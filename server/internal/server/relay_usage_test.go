package server

import (
	"bytes"
	"crypto/hmac"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"testing"
	"time"

	"quietdesk/account/wire"
	protocol "quietdesk/relay"
	"quietdesk/server/internal/config"
	"quietdesk/server/internal/relay"
	"quietdesk/server/internal/secret"
	"quietdesk/server/internal/store"
)

func postUsage(t *testing.T, f *fixture, report protocol.UsageReport, nonce string, key []byte, expected int) wire.ErrorCode {
	t.Helper()
	body, err := json.Marshal(report)
	if err != nil {
		t.Fatal(err)
	}
	req, err := http.NewRequest(http.MethodPost, f.test.URL+protocol.UsagePath, bytes.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	at := strconv.FormatInt(f.clock().Unix(), 10)
	digest := sha256.Sum256(body)
	mac := hmac.New(sha256.New, key)
	io.WriteString(mac, "QuietDesk relay usage v1\nrquota\n"+at+"\n"+nonce+"\n"+hex.EncodeToString(digest[:]))
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("X-QD-Relay-Node", "rquota")
	req.Header.Set("X-QD-Relay-Time", at)
	req.Header.Set("X-QD-Relay-Nonce", nonce)
	req.Header.Set("X-QD-Relay-Auth", wire.EncodeB64U(mac.Sum(nil)))
	response, err := f.test.Client().Do(req)
	if err != nil {
		t.Fatal(err)
	}
	if expected == http.StatusOK {
		if !decodeResponse[wire.OKResponse](t, response, expected).OK {
			t.Fatal("missing usage acknowledgment")
		}
		return ""
	}
	return decodeResponse[wire.ErrorResponse](t, response, expected).Error.Code
}

func reportNonce(t *testing.T) string {
	t.Helper()
	id, err := protocol.NewUsageID()
	if err != nil {
		t.Fatal(err)
	}
	return id
}

func TestRelayUsageSignatureReplayIdempotenceAndNextDayQuota(t *testing.T) {
	f := newFixture(t, false)
	f.now.Store(time.Date(2026, 9, 1, 23, 59, 30, 0, time.UTC).Unix())
	viewer, identity := sessionDevice(f, "quota-viewer")
	host, remote := sessionDevice(f, "quota-host")
	const node = "rquota"
	registered := relay.Node{ID: node, Name: "Synthetic report node", Address: "tls://relay.example:7443", Enabled: true}
	_, text, err := f.service.Relay.Register(t.Context(), registered)
	if err != nil {
		t.Fatal(err)
	}
	key, err := hex.DecodeString(text)
	if err != nil || len(key) != 32 {
		t.Fatal("new relay did not acquire a valid key")
	}
	var ciphertext []byte
	if err := f.db.QueryRow("SELECT usage_key_ciphertext FROM relay_nodes WHERE id=?", node).Scan(&ciphertext); err != nil || bytes.Contains(ciphertext, key) {
		t.Fatal("relay usage key was not encrypted")
	}
	plain, err := f.ring.Cipher.Open(ciphertext, secret.RelayUsageKeyAAD(node))
	if err != nil || !bytes.Equal(plain, key) {
		t.Fatal("stored key is not bound to the node identity")
	}
	if _, again, err := f.service.Relay.Register(t.Context(), registered); err != nil || again != "" {
		t.Fatal("node edit returned the key again")
	}
	refresh := func(caps []string) {
		t.Helper()
		health, _ := json.Marshal(relay.Health{CheckedAt: f.clock().Unix(), Ticket: true, Info: true, Capabilities: caps})
		if _, err := f.db.Exec("UPDATE relay_nodes SET health_json=? WHERE id=?", string(health), node); err != nil {
			t.Fatal(err)
		}
		presence := hostReport()
		presence.Relay = &wire.RelayPresence{Node: node, Online: true}
		publishPresence(t, host, presence)
	}
	request := wire.CreateSessionRequest{Target: remote.Device.NID}
	refresh([]string{"ticket"})
	old := signed[wire.SessionOffer](t, viewer, http.MethodPost, "/sessions", request, http.StatusOK)
	oldTicket, err := wire.ParseRelayTicket(old.Routes[0].Ticket)
	if err != nil || oldTicket.Kbps != 0 || oldTicket.UsageID != "" {
		t.Fatal("unlimited viewer could not use a legacy ticket node")
	}
	signed[wire.OKResponse](t, viewer, http.MethodPost, "/sessions/"+old.Session+"/end",
		wire.EndSessionRequest{Result: wire.SessionOK}, http.StatusOK)
	if err := config.Update(t.Context(), f.db, func(settings *config.Settings) error {
		settings.Relay = config.RelayPolicy{Kbps: 1000, DailyBytes: 100}
		return nil
	}); err != nil {
		t.Fatal(err)
	}
	fail(t, viewer, http.MethodPost, "/sessions", request, wire.CodeNoRoute)
	refresh([]string{"ticket", "rate1", "usage1"})
	if _, err := f.db.Exec("UPDATE accounts SET relay_rate_kbps=250 WHERE id=?", identity.Account.ID); err != nil {
		t.Fatal(err)
	}
	offer := signed[wire.SessionOffer](t, viewer, http.MethodPost, "/sessions", request, http.StatusOK)
	claims, err := wire.ParseRelayTicket(offer.Routes[0].Ticket)
	if err != nil || !protocol.ValidUsageID(claims.UsageID) || claims.Kbps != 250 {
		t.Fatal("viewer claims missed usage identity or rate override")
	}
	day := protocol.UsageDay(f.clock())
	report := protocol.UsageReport{Version: 1, Boot: reportNonce(t), Records: []protocol.UsageRecord{{
		UID: claims.UsageID, Device: viewer.Device.UUID, Target: host.Device.UUID, Day: day, TCP: 80, UDP: 20, Seconds: 3,
	}}}
	nonce := reportNonce(t)
	if code := postUsage(t, f, report, nonce, make([]byte, 32), http.StatusUnauthorized); code != wire.CodeBadSignature {
		t.Fatal("wrong usage signature outcome")
	}
	postUsage(t, f, report, nonce, key, http.StatusOK)
	if code := postUsage(t, f, report, nonce, key, http.StatusConflict); code != wire.CodeReplay {
		t.Fatal("signed nonce replay was not rejected")
	}
	postUsage(t, f, report, reportNonce(t), key, http.StatusOK)
	usage, err := relay.AccountUsage(t.Context(), f.db, identity.Account.ID, day, day)
	if err != nil || len(usage) != 1 || usage[0].TCP != 80 || usage[0].UDP != 20 || usage[0].Seconds != 3 {
		t.Fatalf("usage retry not idempotent: %+v, %v", usage, err)
	}
	renewal := wire.RelayTicketRequest{Kind: wire.TicketViewer, Session: offer.Session}
	exceeded := fail(t, viewer, http.MethodPost, "/relay/tickets", renewal, wire.CodeQuotaExceeded)
	if exceeded.Error.RetryAfter != 30 {
		t.Fatalf("midnight retry time = %d", exceeded.Error.RetryAfter)
	}
	fail(t, viewer, http.MethodPost, "/sessions", request, wire.CodeQuotaExceeded)
	signed[wire.RelayTicketResponse](t, host, http.MethodPost, "/relay/tickets", wire.RelayTicketRequest{Kind: wire.TicketHost}, http.StatusOK)
	if _, err := f.db.Exec("UPDATE accounts SET relay_daily_bytes=0 WHERE id=?", identity.Account.ID); err != nil {
		t.Fatal(err)
	}
	signed[wire.RelayTicketResponse](t, viewer, http.MethodPost, "/relay/tickets", renewal, http.StatusOK)
	if _, err := f.db.Exec("UPDATE accounts SET relay_daily_bytes=NULL WHERE id=?", identity.Account.ID); err != nil {
		t.Fatal(err)
	}
	f.now.Add(40)
	refresh([]string{"ticket", "rate1", "usage1"})
	report.Records[0].TCP = 90
	postUsage(t, f, report, reportNonce(t), key, http.StatusOK)
	signed[wire.RelayTicketResponse](t, viewer, http.MethodPost, "/relay/tickets", renewal, http.StatusOK)
	usage, err = relay.AccountUsage(t.Context(), f.db, identity.Account.ID, day, day+1)
	if err != nil || len(usage) != 1 || usage[0].Day != day || usage[0].Bytes() != 110 {
		t.Fatalf("delayed report charged the wrong UTC day: %+v, %v", usage, err)
	}
	hostUsage, err := relay.AccountUsage(t.Context(), f.db, remote.Account.ID, day, day+1)
	if err != nil || len(hostUsage) != 0 {
		t.Fatal("viewer usage was charged to the host account")
	}
	deleteUsage := func(account string) {
		t.Helper()
		if err := store.Transaction(t.Context(), f.db, func(tx *sql.Tx) error {
			return relay.DeleteAccountUsage(t.Context(), tx, account)
		}); err != nil {
			t.Fatal(err)
		}
	}
	deleteUsage(remote.Account.ID)
	report.Records[0].TCP = 99
	postUsage(t, f, report, reportNonce(t), key, http.StatusOK)
	usage, err = relay.AccountUsage(t.Context(), f.db, identity.Account.ID, day, day+1)
	if err != nil || len(usage) != 1 || usage[0].Bytes() != 119 {
		t.Fatalf("target deletion lost cumulative viewer accounting: %+v, %v", usage, err)
	}
	deleteUsage(identity.Account.ID)
	postUsage(t, f, report, reportNonce(t), key, http.StatusOK)
	usage, err = relay.AccountUsage(t.Context(), f.db, identity.Account.ID, day, day+1)
	if err != nil || len(usage) != 0 {
		t.Fatalf("delayed usage after viewer deletion recreated private records: %+v, %v", usage, err)
	}
	nodeUsage, err := f.service.Relay.NodeUsage(t.Context(), node, day)
	if err != nil || nodeUsage.Bytes() != 119 {
		t.Fatalf("anonymizing the account changed historical node traffic: %+v, %v", nodeUsage, err)
	}
}

func TestRelayUsageWebShowsSecretOnceAndAccountOverrides(t *testing.T) {
	f := newFixture(t, false)
	root := phaseBrowser(f, phaseAccount(t, f, "quota-operator", "superadmin"))
	member := phaseAccount(t, f, "quota-member", "user")
	user := phaseBrowser(f, member)
	view := phaseRequest(root, "/admin/relays", url.Values{
		"action": {"save"}, "id": {"rquota"}, "name": {"Synthetic quota node"}, "address": {"tls://relay.example:7443"},
	}, http.StatusOK)
	var sealed []byte
	if err := f.db.QueryRow("SELECT usage_key_ciphertext FROM relay_nodes WHERE id='rquota'").Scan(&sealed); err != nil {
		t.Fatal(err)
	}
	raw, err := f.ring.Cipher.Open(sealed, secret.RelayUsageKeyAAD("rquota"))
	if err != nil || len(raw) != 32 {
		t.Fatal("registered web node has no usage key")
	}
	disclose := hex.EncodeToString(raw)
	clear(raw)
	if strings.Count(view.body, disclose) != 1 || view.header.Get("Cache-Control") != "no-store" {
		t.Fatal("first registration did not return exactly one noncacheable usage key")
	}
	follow := root.get("/admin/relays", http.StatusOK)
	if strings.Contains(follow.body, disclose) {
		t.Fatal("usage key was disclosed again")
	}
	phaseRequest(root, "/admin/settings", url.Values{
		"action": {"relay-usage"}, "relayKbps": {"1000"}, "relayDailyBytes": {"200"},
	}, http.StatusOK)
	account := "/admin/accounts/" + member.ID
	phaseRequest(root, account, url.Values{"action": {"relay-usage"}, "relayKbps": {""}, "relayDailyBytes": {"77"}}, http.StatusSeeOther)
	day := protocol.UsageDay(f.clock())
	if _, err := f.db.Exec(`INSERT INTO relay_usage_daily(node,account,day,tcp,udp,seconds) VALUES
        ('rquota',?,?,11,12,3),('rquota',?,?,345,0,3)`, member.ID, day, member.ID, day-30); err != nil {
		t.Fatal(err)
	}
	history := root.get(account, http.StatusOK)
	if !strings.Contains(history.body, "<td>11</td><td>12</td><td>3</td>") ||
		strings.Contains(history.body, "<td>345</td>") || !strings.Contains(history.body, "1000 kbps") {
		t.Fatal("account usage view did not show the configured policy and recent history")
	}
	personal := user.get("/me", http.StatusOK)
	if !strings.Contains(personal.body, "23 字节已上报") || !strings.Contains(personal.body, "每日上限 77 字节") {
		t.Fatal("personal usage view did not show today's bytes and effective limit")
	}
}

func postHeartbeat(t *testing.T, f *fixture, node, label string, beat protocol.Heartbeat, nonce string, key []byte, expected int) protocol.HeartbeatReply {
	t.Helper()
	body, err := json.Marshal(beat)
	if err != nil {
		t.Fatal(err)
	}
	req, err := http.NewRequest(http.MethodPost, f.test.URL+protocol.HeartbeatPath, bytes.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	at := strconv.FormatInt(f.clock().Unix(), 10)
	digest := sha256.Sum256(body)
	mac := hmac.New(sha256.New, key)
	io.WriteString(mac, label+"\n"+node+"\n"+at+"\n"+nonce+"\n"+hex.EncodeToString(digest[:]))
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("X-QD-Relay-Node", node)
	req.Header.Set("X-QD-Relay-Time", at)
	req.Header.Set("X-QD-Relay-Nonce", nonce)
	req.Header.Set("X-QD-Relay-Auth", wire.EncodeB64U(mac.Sum(nil)))
	response, err := f.test.Client().Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	if response.StatusCode != expected {
		t.Fatalf("heartbeat returned %d, expected %d", response.StatusCode, expected)
	}
	var reply protocol.HeartbeatReply
	if expected == http.StatusOK {
		if err := json.NewDecoder(response.Body).Decode(&reply); err != nil || !reply.OK {
			t.Fatal("expected a valid heartbeat acknowledgment")
		}
	}
	return reply
}

func TestRelayHeartbeatSteersNewHostsByLoadAndShutdown(t *testing.T) {
	f := newFixture(t, false)
	f.now.Store(time.Date(2026, 9, 1, 12, 0, 0, 0, time.UTC).Unix())
	const label = "QuietDesk relay heartbeat v1"
	keys := map[string][]byte{}
	for _, id := range []string{"ra", "rb"} {
		_, text, err := f.service.Relay.Register(t.Context(), relay.Node{ID: id, Name: id, Address: "tls://relay.example:7443", Enabled: true})
		if err != nil {
			t.Fatal(err)
		}
		keys[id], _ = hex.DecodeString(text)
		health, _ := json.Marshal(relay.Health{CheckedAt: f.clock().Unix(), Ticket: true, Info: true})
		if _, err := f.db.Exec("UPDATE relay_nodes SET health_json=? WHERE id=?", string(health), id); err != nil {
			t.Fatal(err)
		}
	}
	boot := reportNonce(t)
	share := func() (first, second int) {
		t.Helper()
		for i := range 400 {
			node, err := f.service.Relay.Ready(t.Context(), f.db, "", "host-"+strconv.Itoa(i))
			if err != nil {
				t.Fatal(err)
			}
			if node.ID == "ra" {
				first++
			} else {
				second++
			}
		}
		return
	}
	if first, second := share(); first < 150 || second < 150 {
		t.Fatalf("idle nodes split 400 hosts %d to %d", first, second)
	}

	postHeartbeat(t, f, "ra", label, protocol.Heartbeat{Version: 1, Boot: boot, SlotsUsed: 101, SlotCapacity: 100}, reportNonce(t), keys["ra"], http.StatusBadRequest)
	postHeartbeat(t, f, "ra", label, protocol.Heartbeat{Version: 1, Boot: boot, SlotsUsed: 99, SlotCapacity: 100, SlotRejections: 12, PendingTunnels: 4, RateLimitedDatagrams: 5, ForwardedDatagramBytes: 900,
		UDPHealth: &protocol.UDPHeartbeat{Readers: 2, ProbeReader: true, ReadErrors: 4, LastForward: f.clock().Unix(),
			Recent: &protocol.UDPInterval{Seconds: 30, Bytes: 600, Limited: 2, ReadErrors: 1}}}, reportNonce(t), keys["ra"], http.StatusOK)
	if first, _ := share(); first >= 50 {
		t.Fatalf("near-capacity node received %d new hosts", first)
	}
	if n, err := f.service.Relay.Ready(t.Context(), f.db, "ra", ""); err != nil || n.ID != "ra" || n.Beat.SlotRejections != 12 ||
		n.Beat.PendingTunnels != 4 || n.Beat.RateLimitedDatagrams != 5 || n.Beat.ForwardedDatagramBytes != 900 {
		t.Fatal("registered route or usage metrics lost")
	}
	operator := phaseBrowser(f, phaseAccount(t, f, "metrics-operator", "superadmin"))
	page := operator.get("/admin/relays", http.StatusOK).body
	if !strings.Contains(page, "主 UDP 接收循环 2 个") || !strings.Contains(page, "最近 30 秒内，UDP 转发 600 字节，限速丢弃 2 包") {
		t.Fatal("fresh UDP health absent from relay management")
	}
	postHeartbeat(t, f, "ra", label, protocol.Heartbeat{Version: 1, Boot: boot, UDPHealth: &protocol.UDPHeartbeat{
		Recent: &protocol.UDPInterval{Seconds: 1, Limited: 1}}}, reportNonce(t), keys["ra"], http.StatusBadRequest)
	postHeartbeat(t, f, "ra", label, protocol.Heartbeat{Version: 1, Boot: boot}, reportNonce(t), keys["ra"], http.StatusOK)
	if strings.Contains(operator.get("/admin/relays", http.StatusOK).body, "主 UDP 接收循环 2 个") {
		t.Fatal("legacy heartbeat retained stale UDP metrics")
	}

	busy := protocol.Heartbeat{Version: 1, Boot: boot, Devices: 400, Tunnels: 240}
	postHeartbeat(t, f, "ra", label, busy, reportNonce(t), keys["rb"], http.StatusUnauthorized)
	postHeartbeat(t, f, "ra", "QuietDesk relay usage v1", busy, reportNonce(t), keys["ra"], http.StatusUnauthorized)
	postHeartbeat(t, f, "ra", label, protocol.Heartbeat{Version: 1, Boot: boot, Devices: -1}, reportNonce(t), keys["ra"], http.StatusBadRequest)
	if first, second := share(); first < 150 || second < 150 {
		t.Fatal("a rejected heartbeat changed node selection")
	}
	nonce := reportNonce(t)
	postHeartbeat(t, f, "ra", label, busy, nonce, keys["ra"], http.StatusOK)
	postHeartbeat(t, f, "ra", label, busy, nonce, keys["ra"], http.StatusConflict)
	postHeartbeat(t, f, "rb", label, protocol.Heartbeat{Version: 1, Boot: boot}, reportNonce(t), keys["rb"], http.StatusOK)
	// 640 reported devices and tunnels leave ra a 1/11 share against an idle rb.
	if first, _ := share(); first < 10 || first > 80 {
		t.Fatalf("a node reporting heavy load received %d of 400 new hosts", first)
	}

	postHeartbeat(t, f, "rb", label, protocol.Heartbeat{Version: 1, Boot: boot, Draining: true}, reportNonce(t), keys["rb"], http.StatusOK)
	if first, second := share(); first != 400 || second != 0 {
		t.Fatal("a node that announced its shutdown still received new hosts")
	}
	if _, err := f.service.Relay.Ready(t.Context(), f.db, "rb", "host"); err != sql.ErrNoRows {
		t.Fatal("a draining node was offered for a new session")
	}
	if node, err := f.service.Relay.Get(t.Context(), "rb"); err != nil || node.State(f.clock()) != "draining" {
		t.Fatal("a draining node is not shown as draining")
	}

	// Heartbeats that stop are forgotten; the outbound probe alone decides again.
	f.now.Add(91)
	health, _ := json.Marshal(relay.Health{CheckedAt: f.clock().Unix(), Ticket: true, Info: true})
	if _, err := f.db.Exec("UPDATE relay_nodes SET health_json=?", string(health)); err != nil {
		t.Fatal(err)
	}
	if first, second := share(); first < 150 || second < 150 {
		t.Fatalf("stale heartbeats still steer selection: %d to %d", first, second)
	}
}

func TestRelayUpdateDownloadRequiresAuthenticatedNodeAtHTTPBoundary(t *testing.T) {
	f := newFixture(t, false)
	data := []byte(`{"sha256":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"}`)
	request := func(method, path string, want int) {
		t.Helper()
		req, err := http.NewRequest(method, f.test.URL+path, bytes.NewReader(data))
		if err != nil {
			t.Fatal(err)
		}
		req.Header.Set("Content-Type", "application/json")
		rsp, err := f.test.Client().Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer rsp.Body.Close()
		if rsp.StatusCode != want || rsp.Header.Get("Content-Type") == "application/octet-stream" {
			t.Fatalf("unexpected %s response: %d", method, rsp.StatusCode)
		}
	}
	request(http.MethodPost, protocol.UpdateDownloadPath, http.StatusUnauthorized)
	request(http.MethodPost, protocol.UpdateDownloadPath+"?url=https://elsewhere.invalid", http.StatusBadRequest)
}
