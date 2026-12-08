package server

import (
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
	"time"

	"quietdesk/account/wire"
	"quietdesk/server/internal/config"
	"quietdesk/server/internal/lines"
	"quietdesk/server/internal/testheadscale"
)

func TestDockerNodeEnrollment(t *testing.T) {
	f := newFixtureWithOptions(t, false, func(_ *fixture, o *Options) { o.PublicURL = "https://fallback.example" })
	f.now.Store(time.Now().Unix())
	f.update(func(settings *config.Settings) { settings.PublicURL = "https://trusted.example:8443" })
	root := phaseBrowser(f, phaseAccount(t, f, "docker-root", "superadmin"))
	admin := phaseBrowser(f, phaseAccount(t, f, "docker-auditor", "admin"))
	anonymous := newBrowser(f)
	if strings.Contains(admin.get("/admin/relays", http.StatusOK).body, "data-node-enrollment") {
		t.Fatal("read-only operator received the relay enrollment form")
	}
	for _, page := range []string{"/admin/networks", "/admin/relays"} {
		if !strings.Contains(root.get(page, http.StatusOK).body, "data-node-enrollment") {
			t.Fatal("missing Docker enrollment form on " + page)
		}
	}
	installer := anonymous.get("/node-enrollment/install.sh", http.StatusOK)
	if !strings.HasPrefix(installer.body, "#!/bin/sh\n") || !strings.Contains(installer.body, "wait_healthy") {
		t.Fatal("Docker installer not served")
	}
	if cfg := anonymous.get("/node-enrollment/headscale-config", http.StatusOK); !strings.Contains(cfg.body, "mode: database") {
		t.Fatal("Headscale database policy config not served")
	}
	if keys := anonymous.get("/node-enrollment/relay-keys", http.StatusOK); keys.body == "" {
		t.Fatal("relay signing keys not served")
	}
	const relayMint = "/admin/node-enrollment/relay"
	const redeem = "/node-enrollment/redeem"
	const relayImage = "/node-enrollment/relay-image/amd64"
	address, pin, _ := startPlatformRelayFixture(t, f, "rdocker")
	input := url.Values{"id": {"rdocker"}, "name": {"Docker relay"}, "address": {address}}
	anonymous.post(relayMint, input, http.StatusSeeOther)
	admin.post(relayMint, input, http.StatusForbidden)
	root.post(relayMint, input, http.StatusForbidden)
	claim := func(ticket, kind, credential string, status int) {
		anonymous.post(redeem, url.Values{"ticket": {ticket}, "kind": {kind}, "credential": {credential}}, status)
	}
	ticket := func(path, page string, values url.Values) string {
		values.Set("csrf", hidden(t, root.get(page, http.StatusOK).body, "csrf"))
		reply := root.post(path, values, http.StatusOK)
		var result struct {
			Ticket, Origin, Command string
			ExpiresAt               int64
		}
		if reply.header.Get("Cache-Control") != "no-store" || json.Unmarshal([]byte(reply.body), &result) != nil ||
			result.Ticket == "" || result.Origin != "https://trusted.example:8443" || result.ExpiresAt != f.now.Load()+900 {
			t.Fatal("mint did not bind a private short-lived ticket to the trusted origin")
		}
		if strings.ContainsAny(result.Command, "\r\n") ||
			!strings.Contains(result.Command, "'https://trusted.example:8443/node-enrollment/install.sh'") ||
			!strings.Contains(result.Command, "'"+result.Ticket+"' | sh ") {
			t.Fatal("installer command is not one line or references the request origin")
		}
		return result.Ticket
	}
	expired := ticket(relayMint, "/admin/relays", input)
	f.now.Add(900)
	anonymous.post(relayImage, url.Values{"ticket": {expired}}, http.StatusForbidden)
	claim(expired, "relay", pin, http.StatusForbidden)
	failed := ticket(relayMint, "/admin/relays", input)
	claim(failed, "relay", strings.Repeat("0", 64), http.StatusBadGateway)
	if _, err := f.service.Relay.Get(t.Context(), "rdocker"); !errors.Is(err, sql.ErrNoRows) {
		t.Fatal("unhealthy node was stored")
	}
	claim(failed, "relay", pin, http.StatusForbidden)
	valid := ticket(relayMint, "/admin/relays", input)
	// An authenticated download that cannot serve an image yet leaves enrollment usable.
	anonymous.post(relayImage, url.Values{"ticket": {valid}}, http.StatusServiceUnavailable)
	claim(valid, "headscale", pin, http.StatusForbidden)
	enrolled := anonymous.post(redeem, url.Values{"ticket": {valid}, "kind": {"relay"}, "credential": {pin}}, http.StatusOK)
	if key, err := hex.DecodeString(strings.TrimSpace(enrolled.body)); err != nil || len(key) != 32 ||
		enrolled.header.Get("Cache-Control") != "no-store" {
		t.Fatal("enrolled relay did not privately receive its usage key")
	}
	claim(valid, "relay", pin, http.StatusForbidden)
	anonymous.post(relayImage, url.Values{"ticket": {valid}}, http.StatusForbidden)
	node, err := f.service.Relay.Get(t.Context(), "rdocker")
	if err != nil || node.State(f.clock()) != "ready" || !node.UsageConfigured {
		t.Fatal("healthy relay was not enabled with usage reporting")
	}
	root.post(relayMint, url.Values{"name": {"Bad host"}, "address": {"tls://Relay.Example.com:7443"},
		"csrf": {hidden(t, root.get("/admin/relays", http.StatusOK).body, "csrf")}}, http.StatusBadRequest)
	ticket(relayMint, "/admin/relays", url.Values{"name": {"Named relay"}, "address": {"tls://relay.example.com:7443"}})
	var generated string
	if err := f.db.QueryRowContext(t.Context(), "SELECT node_id FROM docker_node_enrollments WHERE name='Named relay'").Scan(&generated); err != nil ||
		!wire.ValidRelayNodeID(generated) || len(generated) != 11 {
		t.Fatal("named relay without an ID did not receive a generated one")
	}
	headscaleTicket := ticket("/admin/node-enrollment/headscale", "/admin/networks",
		url.Values{"name": {"Docker Headscale"}, "address": {"https://headscale.example"}})
	anonymous.post(relayImage, url.Values{"ticket": {headscaleTicket}}, http.StatusForbidden)
	claim(headscaleTicket, "headscale", "invalid key", http.StatusBadGateway)
	claim(headscaleTicket, "headscale", "invalid key", http.StatusForbidden)

	upstream := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Error(w, "unexpected authenticated request", http.StatusUnauthorized)
	}))
	defer upstream.Close()
	const key = "test-secret-management-key"
	tlsTicket := ticket("/admin/node-enrollment/headscale", "/admin/networks",
		url.Values{"name": {"TLS Headscale"}, "address": {upstream.URL}})
	rejected := anonymous.post(redeem, url.Values{"ticket": {tlsTicket}, "kind": {"headscale"}, "credential": {key}}, http.StatusBadGateway)
	const reason = "headscale_tls_unknown_ca"
	if rejected.header.Get("X-QuietDesk-Enrollment-Reason") != reason || !strings.Contains(rejected.body, reason) {
		t.Fatal("redeem did not report the account server's certificate trust failure")
	}
	auditPage := admin.get("/admin/audit?q=node.enrollment.result", http.StatusOK)
	if !strings.Contains(auditPage.body, reason) || !strings.Contains(f.logs.output(), reason) {
		t.Fatal("enrollment reason was not visible in admin audit and server logs")
	}
	if strings.Contains(rejected.body+auditPage.body+f.logs.output(), key) {
		t.Fatal("management key appeared in enrollment diagnostics")
	}
	claim(tlsTicket, "headscale", key, http.StatusForbidden)
	var count int
	if err := f.db.QueryRowContext(t.Context(), "SELECT count(*) FROM audit WHERE action IN ('node.enrollment.mint','node.enrollment.redeem','node.enrollment.result') AND target='rdocker'").Scan(&count); err != nil || count != 7 {
		t.Fatal("mint, consume and outcome audit entries missing")
	}
	for _, secret := range []string{expired, failed, valid, headscaleTicket} {
		if strings.Contains(f.logs.output(), secret) {
			t.Fatal("enrollment ticket appeared in logs")
		}
	}
	if strings.Contains(rejected.body+auditPage.body+f.logs.output(), tlsTicket) {
		t.Fatal("ticket appeared in enrollment diagnostics")
	}
	migration := url.Values{"csrf": {hidden(t, root.get("/admin/relays", http.StatusOK).body, "csrf")},
		"migrate": {"1"}, "id": {"rdocker"}, "name": {"Docker relay"}, "address": {"tls://other.example:7443"}}
	root.post(relayMint, migration, http.StatusBadRequest)
	migration.Set("address", address)
	moveReply := root.post(relayMint, migration, http.StatusOK)
	var move struct{ Command, Ticket string }
	if json.Unmarshal([]byte(moveReply.body), &move) != nil || !strings.HasSuffix(move.Command, " --migrate)") {
		t.Fatal("matching enrolled relay did not receive the migration command")
	}
	claim(move.Ticket, "relay", pin, http.StatusForbidden)
	demoted := ticket(relayMint, "/admin/relays", input)
	if _, err := f.db.Exec(`UPDATE accounts SET role='admin' WHERE username='docker-root'`); err != nil {
		t.Fatal(err)
	}
	anonymous.post(relayImage, url.Values{"ticket": {demoted}}, http.StatusForbidden)
	claim(demoted, "relay", pin, http.StatusForbidden)
}

func TestExistingHeadscaleSelfCheckReportsFailureAndRecovers(t *testing.T) {
	f := newFixture(t, false)
	root := phaseBrowser(f, phaseAccount(t, f, "existing-headscale-root", "superadmin"))
	head := testheadscale.New()
	t.Cleanup(head.Close)
	item, err := f.service.Lines.UpsertInstance(t.Context(), lines.InstanceConfig{Instance: lines.Instance{
		Name: "Existing Headscale", ControlURL: "https://control.example.test", ManagementURL: head.URL,
		MaxAccounts: 8, MaxNodes: 8, Enabled: true}, APIKey: testheadscale.APIKey}, false)
	if err != nil {
		t.Fatal(err)
	}
	check := func() string {
		const page = "/admin/networks"
		return root.post(page, url.Values{"id": {item.ID}, "action": {"check"},
			"csrf": {hidden(t, root.get(page, http.StatusOK).body, "csrf")}}, http.StatusOK).body
	}
	head.Unhealthy(true)
	if body := check(); !strings.Contains(body, "headscale_version_http_503") ||
		strings.Contains(body, testheadscale.APIKey) {
		t.Fatal("self-check did not show a safe failure reason for the existing instance")
	}
	head.Unhealthy(false)
	if body := check(); !strings.Contains(body, "网络操作已完成") {
		t.Fatal("self-check did not recover using the existing management URL and key")
	}
	if _, err := f.db.ExecContext(t.Context(), "UPDATE hs_instances SET api_key_expires_at=? WHERE id=?", f.now.Load()-1, item.ID); err != nil {
		t.Fatal(err)
	}
	if body := check(); !strings.Contains(body, "管理密钥已达到后台登记的到期时间") {
		t.Fatal("self-check did not report the registered expiration")
	}
}
