package server

import (
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"testing"
	"time"

	"quietdesk/account/wire"
	protocol "quietdesk/relay"
	"quietdesk/server/internal/accounts"
	"quietdesk/server/internal/keys"
	"quietdesk/server/internal/relay"
)

func phaseAccount(t *testing.T, f *fixture, username, role string) wire.AccountSummary {
	t.Helper()
	account, err := f.service.Accounts.CreateAccount(t.Context(), accounts.NewAccount{Username: username, Password: syntheticPass}, role, "127.0.0.1")
	if err != nil {
		t.Fatal(err)
	}
	return account
}

func phaseBrowser(f *fixture, user wire.AccountSummary) *browserFixture {
	f.t.Helper()
	browser := newBrowser(f)
	browser.login(user.Username, syntheticPass, "")
	return browser
}

func phaseRequest(b *browserFixture, path string, values url.Values, status int) webResponse {
	b.f.t.Helper()
	values.Set("csrf", hidden(b.f.t, b.get(path, http.StatusOK).body, "csrf"))
	return b.post(path, values, status)
}

func sessionFeatures(t *testing.T, f *fixture) wire.ServerFeatures {
	t.Helper()
	response, err := f.test.Client().Get(f.test.URL + wire.APIPrefix + "/server/info")
	if err != nil {
		t.Fatal(err)
	}
	return decodeResponse[wire.ServerInfo](t, response, http.StatusOK).Features
}

func TestWebPhaseTwoRelayRolesAndKeyRotation(t *testing.T) {
	f := newFixture(t, false)
	f.now.Store(time.Now().Unix())
	root := phaseBrowser(f, phaseAccount(t, f, "relay-operator", "superadmin"))
	admin := phaseBrowser(f, phaseAccount(t, f, "relay-auditor", "admin"))
	user := phaseBrowser(f, phaseAccount(t, f, "relay-user", "user"))
	for _, path := range []string{"/admin/relays", "/admin/sessions", "/admin/settings", "/admin/networks"} {
		user.get(path, http.StatusForbidden)
	}
	for _, path := range []string{"/admin/settings", "/admin/networks"} {
		admin.get(path, http.StatusForbidden)
	}
	user.get("/me/sessions", http.StatusOK)
	user.post("/me/sessions", url.Values{"action": {"end"}}, http.StatusMethodNotAllowed)
	view := admin.get("/admin/relays", http.StatusOK)
	if strings.Contains(view.body, "保存并探测") {
		t.Fatal("admin received a relay mutation form")
	}
	admin.post("/admin/relays", url.Values{"csrf": {hidden(t, view.body, "csrf")}, "action": {"disable"}, "id": {"r1"}}, http.StatusForbidden)
	root.post("/admin/relays", url.Values{"action": {"save"}}, http.StatusForbidden)
	if sessionFeatures(t, f).PlatformRelay {
		t.Fatal("relay flag active before adding a node")
	}
	address, pin, oldKeys := startPlatformRelayFixture(t, f, "r1")
	fields := url.Values{"action": {"save"}, "id": {"r1"}, "name": {"合成中继"}, "address": {address}, "region": {"本机"}, "certSHA256": {pin}, "enabled": {"on"}}
	view = phaseRequest(root, "/admin/relays", fields, http.StatusOK)
	if !sessionFeatures(t, f).PlatformRelay || !strings.Contains(view.body, "合成中继") || !strings.Contains(view.body, "--ticket-issuer "+f.issuer) ||
		!strings.Contains(view.body, "能力") || !strings.Contains(view.body, "<code>ticket</code>") || strings.Contains(view.body, "QDT1.") {
		t.Fatal("added relay did not expose measured public configuration")
	}
	for kid := range oldKeys {
		if !strings.Contains(view.body, kid+" ") {
			t.Fatal("public key file lacks old active key")
		}
	}
	newKey, err := f.ring.Rotate(t.Context(), keys.Ticket)
	if err != nil {
		t.Fatal(err)
	}
	view = root.get("/admin/relays", http.StatusOK)
	if !strings.Contains(view.body, "尚未验证当前签名键") || !strings.Contains(view.body, newKey+" ") {
		t.Fatal("ticket rotation guidance is missing")
	}
	view = phaseRequest(root, "/admin/relays", url.Values{"action": {"check"}, "id": {"r1"}}, http.StatusOK)
	if sessionFeatures(t, f).PlatformRelay || !strings.Contains(view.body, "票据支持未确认") || strings.Contains(view.body, "未报告票据支持") {
		t.Fatal("failed authentication was incorrectly reported as a capability result")
	}
	address, pin, _ = startPlatformRelayFixture(t, f, "r1")
	fields.Set("address", address)
	fields.Set("certSHA256", pin)
	if edit := root.get("/admin/relays?id=r1", http.StatusOK).body; !strings.Contains(edit, "编辑中继") {
		t.Fatal("relay edit form missing")
	}
	view = phaseRequest(root, "/admin/relays", fields, http.StatusOK)
	if !sessionFeatures(t, f).PlatformRelay || strings.Contains(view.body, "尚未验证当前签名键") {
		t.Fatal("updated relay did not confirm the current signer")
	}
	for _, action := range []string{"disable", "enable", "delete"} {
		phaseRequest(root, "/admin/relays", url.Values{"action": {action}, "id": {"r1"}}, http.StatusOK)
		if sessionFeatures(t, f).PlatformRelay != (action == "enable") {
			t.Fatal("relay availability did not follow administration")
		}
	}
	assertScalar(t, f, `SELECT count(*) FROM audit WHERE actor_kind='admin' AND action IN ('relay.upsert','relay.enabled','relay.check','relay.delete')`, 6)
}

func TestWebRelayUpdatePolicyAndReportedVersion(t *testing.T) {
	f := newFixture(t, false)
	f.now.Store(time.Now().Unix())
	root := phaseBrowser(f, phaseAccount(t, f, "relay-update-root", "superadmin"))
	admin := phaseBrowser(f, phaseAccount(t, f, "relay-update-admin", "admin"))
	const path = "/admin/relays"
	const id = "rupdate"
	_, secret, err := f.service.Relay.Register(t.Context(), relay.Node{ID: id, Name: "Synthetic update node", Address: "tls://relay.example:7443", Enabled: true})
	if err != nil {
		t.Fatal(err)
	}
	key, err := hex.DecodeString(secret)
	if err != nil {
		t.Fatal(err)
	}
	form := url.Values{"id": {id}, "action": {"enable-auto-update"}}
	phaseRequest(admin, path, form, http.StatusForbidden)
	form.Del("csrf")
	root.post(path, form, http.StatusForbidden)
	view := phaseRequest(root, path, form, http.StatusOK).body
	if !strings.Contains(view, "自动下发：已开启") || !strings.Contains(view, "运行版本未知") || !strings.Contains(view, "等待节点首次心跳") {
		t.Fatal("saving the management policy should not claim to know the running relay version")
	}
	beat := protocol.Heartbeat{Version: 1, Boot: reportNonce(t), RelayVersion: "1.2.3", Platform: "linux-arm64", ManagedUpdate: true, UpdateStatus: "waiting_idle"}
	postHeartbeat(t, f, id, "QuietDesk relay heartbeat v1", beat, reportNonce(t), key, http.StatusOK)
	view = admin.get(path, http.StatusOK).body
	if !strings.Contains(view, "运行版本 1.2.3") || !strings.Contains(view, "等待现有连接结束") ||
		strings.Contains(view, `value="disable-auto-update"`) || strings.Contains(view, secret) {
		t.Fatal("auditor did not see actual heartbeat information or received private controls")
	}
	admin.get(path+"/program/amd64", http.StatusForbidden)
	root.get(path+"/program/amd64", http.StatusServiceUnavailable)
	form.Set("action", "disable-auto-update")
	view = phaseRequest(root, path, form, http.StatusOK).body
	if !strings.Contains(view, "自动下发：已关闭") || !strings.Contains(view, "运行版本 1.2.3") {
		t.Fatal("pausing the policy must preserve the reported running version")
	}
}

func webIDPolicy() url.Values {
	return url.Values{"action": {"id-policy"}, "idConnect": {"on"}, "sessionAccount": {"22"}, "sessionTarget": {"7"},
		"sessionConcurrent": {"3"}, "failureThreshold": {"2"}, "suspendSeconds": {"90"}}
}

func TestWebPhaseTwoSessionVisibilityFilteringAndAdministrativeWithdrawal(t *testing.T) {
	f := newFixture(t, false)
	head, _ := sessionHeadscale(t, f, 3)
	opAccount := phaseAccount(t, f, "history-auditor", "admin")
	admin := phaseBrowser(f, opAccount)
	root := phaseBrowser(f, phaseAccount(t, f, "history-operator", "superadmin"))
	vAccount := phaseAccount(t, f, "history-viewer", "user")
	hAccount := phaseAccount(t, f, "history-host", "user")
	viewer, host, elevated := f.device(), f.device(), f.device()
	vIdentity := f.logIn(viewer, vAccount.Username)
	hIdentity := f.logIn(host, hAccount.Username)
	eIdentity := f.logIn(elevated, opAccount.Username)
	verifiedNode(t, f, head, viewer, vIdentity, "100.64.0.10")
	verifiedNode(t, f, head, host, hIdentity, "100.64.0.20")
	verifiedNode(t, f, head, elevated, eIdentity, "100.64.0.30")
	publishPresence(t, host, hostReport())
	request := wire.CreateSessionRequest{Target: hIdentity.Device.NID}
	offer := signed[wire.SessionOffer](t, viewer, http.MethodPost, "/sessions", request, http.StatusOK)
	other := signed[wire.SessionOffer](t, elevated, http.MethodPost, "/sessions", request, http.StatusOK)
	signed[wire.SessionHeartbeatResponse](t, viewer, http.MethodPost, "/sessions/"+offer.Session+"/heartbeat",
		wire.SessionHeartbeatRequest{State: "active", Route: wire.SessionLine}, http.StatusOK)
	f.now.Add(18)
	targetText, _ := wire.FormatNID(hIdentity.Device.NID)
	viewerText, _ := wire.FormatNID(vIdentity.Device.NID)
	if body := phaseBrowser(f, vAccount).get("/me/sessions?account="+opAccount.ID, http.StatusOK).body; !strings.Contains(body, targetText) || !strings.Contains(body, "主控") || strings.Contains(body, opAccount.Username) || strings.Contains(body, other.Session) {
		t.Fatal("personal viewer history contains another account or is missing its own connection")
	}
	if body := phaseBrowser(f, hAccount).get("/me/sessions", http.StatusOK).body; !strings.Contains(body, viewerText) || !strings.Contains(body, "被控") {
		t.Fatal("missing owned host history")
	}
	outsider := phaseBrowser(f, phaseAccount(t, f, "history-outsider", "user"))
	if body := outsider.get("/me/sessions", http.StatusOK).body; strings.Contains(body, targetText) || strings.Contains(body, viewerText) {
		t.Fatal("unrelated account saw private history")
	}
	sessionRows := func(body string) string {
		// The page header also displays the signed-in operator's username.
		_, tableBody, _ := strings.Cut(body, "<tbody>")
		rows, _, _ := strings.Cut(tableBody, "</tbody>")
		return rows
	}
	filtered := admin.get("/admin/sessions?device="+url.QueryEscape(viewerText), http.StatusOK).body
	if rows := sessionRows(filtered); !strings.Contains(rows, offer.Session) || strings.Contains(rows, opAccount.Username) {
		t.Fatal("device filter returned the wrong sessions")
	}
	if body := admin.get("/admin/sessions?account="+url.QueryEscape(vAccount.Username), http.StatusOK).body; !strings.Contains(body, offer.Session) || strings.Contains(body, other.Session) {
		t.Fatal("account filter returned the wrong sessions")
	}
	admin.get("/admin/sessions?result=arbitrary", http.StatusBadRequest)
	admin.get("/admin/sessions?from=2026-02-30", http.StatusBadRequest)
	admin.post("/admin/sessions", url.Values{"action": {"end"}, "id": {offer.Session}}, http.StatusForbidden)
	phaseRequest(admin, "/admin/sessions", url.Values{"action": {"end"}, "id": {other.Session}}, http.StatusForbidden)
	viewCursor := signed[wire.EventsResponse](t, viewer, http.MethodGet, "/events", nil, http.StatusOK).Cursor
	hostCursor := signed[wire.EventsResponse](t, host, http.MethodGet, "/events", nil, http.StatusOK).Cursor
	before := root.get("/admin/networks", http.StatusOK).body
	if !strings.Contains(before, "有效互通授权 2 / 3") {
		t.Fatal("network inventory omitted actual live grants")
	}
	forced := phaseRequest(admin, "/admin/sessions", url.Values{"action": {"end"}, "id": {offer.Session}}, http.StatusOK)
	if !strings.Contains(forced.body, "管理员结束") || !strings.Contains(forced.body, "18 秒") || strings.Contains(head.Policy(), `"src":["100.64.0.10"]`) {
		t.Fatal("administrator end did not withdraw the grant or show the authoritative record")
	}
	for _, got := range []wire.EventsResponse{
		signed[wire.EventsResponse](t, viewer, http.MethodGet, fmt.Sprintf("/events?cursor=%d", viewCursor), nil, http.StatusOK),
		signed[wire.EventsResponse](t, host, http.MethodGet, fmt.Sprintf("/events?cursor=%d", hostCursor), nil, http.StatusOK),
	} {
		if len(got.Events) != 1 || got.Events[0].Type != wire.EventSessionEnded {
			t.Fatal("forced end did not notify both devices")
		}
		var event wire.SessionEndedEvent
		if err := json.Unmarshal(got.Events[0].Data, &event); err != nil || event.Session != offer.Session || event.Reason != wire.SessionDenied {
			t.Fatal("forced end event has wrong terminal reason")
		}
	}
	head.Unhealthy(true)
	partial := phaseRequest(root, "/admin/sessions", url.Values{"action": {"end"}, "id": {other.Session}}, http.StatusOK)
	if !strings.Contains(partial.body, "公共网络策略更新尚未确认") || !strings.Contains(partial.body, "管理员结束") {
		t.Fatal("console did not retain the terminal record or reported the policy update as confirmed")
	}
	head.Unhealthy(false)
	waitForPolicyText(t, head, `"src":["100.64.0.30"]`, false)
	phaseRequest(root, "/admin/sessions", url.Values{"action": {"end"}, "id": {offer.Session}}, http.StatusNotFound)
	assertScalar(t, f, `SELECT count(*) FROM hs_grants`, 0)
	assertScalar(t, f, `SELECT count(*) FROM audit WHERE actor_kind='admin' AND action='session.end'`, 2)
	if _, err := f.db.Exec(`DELETE FROM accounts WHERE id=?`, vAccount.ID); err != nil {
		t.Fatal(err)
	}
	path := "/admin/sessions?device=" + strconv.Itoa(vIdentity.Device.NID) + "&result=denied&from=" + f.clock().UTC().Format("2006-01-02") + "&to=" + f.clock().UTC().Format("2006-01-02")
	if rows := sessionRows(admin.get(path, http.StatusOK).body); !strings.Contains(rows, viewerText) || !strings.Contains(rows, "管理员结束") || strings.Contains(rows, opAccount.Username) {
		t.Fatal("history lost durable device ID or returned an unrelated record after deletion")
	}
}

func TestWebPhaseTwoPolicyAndSuspension(t *testing.T) {
	f := newFixture(t, false)
	f.now.Store(time.Now().Unix())
	root := phaseBrowser(f, phaseAccount(t, f, "policy-operator", "superadmin"))
	vAccount := phaseAccount(t, f, "policy-viewer", "user")
	hAccount := phaseAccount(t, f, "policy-host", "user")
	viewer, host := f.device(), f.device()
	f.logIn(viewer, vAccount.Username)
	hIdentity := f.logIn(host, hAccount.Username)
	platformRelay(t, f, "r1")
	report := hostReport()
	report.Relay = &wire.RelayPresence{Node: "r1", Online: true}
	publishPresence(t, host, report)
	policy := webIDPolicy()
	root.post("/admin/settings", policy, http.StatusForbidden)
	policy.Del("idConnect")
	if saved := phaseRequest(root, "/admin/settings", policy, http.StatusOK).body; !strings.Contains(saved, "设置已保存") {
		t.Fatal("ID policy did not save")
	}
	request := wire.CreateSessionRequest{Target: hIdentity.Device.NID}
	fail(t, viewer, http.MethodPost, "/sessions", request, wire.CodeNotAllowed)
	policy.Set("idConnect", "on")
	phaseRequest(root, "/admin/settings", policy, http.StatusOK)
	for i := 0; i < 2; i++ {
		offer := signed[wire.SessionOffer](t, viewer, http.MethodPost, "/sessions", request, http.StatusOK)
		signed[wire.OKResponse](t, host, http.MethodPost, "/sessions/"+offer.Session+"/end", wire.EndSessionRequest{Result: wire.SessionBadSecret}, http.StatusOK)
	}
	if err := fail(t, viewer, http.MethodPost, "/sessions", request, wire.CodeQuotaExceeded); err.Error.RetryAfter != 90 {
		t.Fatal("configured automatic pause duration was not used")
	}
	path := "/admin/accounts/" + vAccount.ID
	root.post(path, url.Values{"action": {"clear-id-suspension"}}, http.StatusForbidden)
	if body := root.get(path, http.StatusOK).body; !strings.Contains(body, "已自动暂停至") {
		t.Fatal("active suspension missing from account page")
	}
	phaseRequest(root, path, url.Values{"action": {"clear-id-suspension"}}, http.StatusSeeOther)
	signed[wire.SessionOffer](t, viewer, http.MethodPost, "/sessions", request, http.StatusOK)
	assertScalar(t, f, `SELECT count(*) FROM sessions WHERE bad_secret_at IS NOT NULL`, 2)
	assertScalar(t, f, `SELECT count(*) FROM audit WHERE actor_kind='admin' AND action='session.viewer_unsuspended'`, 1)
	cursor := signed[wire.EventsResponse](t, viewer, http.MethodGet, "/events", nil, http.StatusOK).Cursor
	phaseRequest(root, path, url.Values{"action": {"details"}, "role": {"user"}, "maxDevices": {"10"}, "platformNetwork": {"on"}}, http.StatusSeeOther)
	fail(t, viewer, http.MethodPost, "/sessions", request, wire.CodeNotAllowed)
	policyEvent := signed[wire.EventsResponse](t, viewer, http.MethodGet, fmt.Sprintf("/events?cursor=%d", cursor), nil, http.StatusOK)
	if len(policyEvent.Events) != 1 || policyEvent.Events[0].Type != wire.EventPolicyChanged {
		t.Fatal("account permission change did not publish its private policy event")
	}
	if body := root.get("/admin", http.StatusOK).body; !strings.Contains(body, "今日 ID 会话失败</h2><p class=\"metric\">2</p>") || !strings.Contains(body, "平台中继健康") {
		t.Fatal("dashboard did not render measured relay and session statistics")
	}
}
