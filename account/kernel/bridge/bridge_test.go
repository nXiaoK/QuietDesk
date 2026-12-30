package bridge

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"path/filepath"
	"sync"
	"testing"

	"quietdesk/account/kernel"
)

func exchange(t *testing.T, b *Bridge, id uint64, op, params string) Response {
	t.Helper()
	data := b.DispatchJSON(t.Context(), []byte(fmt.Sprintf(`{"id":%d,"op":%q,"params":%s}`, id, op, params)))
	var response Response
	if err := json.Unmarshal(data, &response); err != nil || response.ID != id {
		t.Fatalf("bridge sent an invalid reply for %s, id=%d", op, id)
	}
	return response
}

func startFixture(t *testing.T) (*Bridge, uint64) {
	t.Helper()
	b := New(kernel.Options{StateDir: filepath.Join(t.TempDir(), "account")})
	t.Cleanup(b.Close)
	if response := exchange(t, b, 1, "account.state", "{}"); response.Error == nil || response.Error.Code != "not_started" {
		t.Fatal("bridge accepted an operation before start")
	}
	params := StartParams{
		StorageKey: base64.RawURLEncoding.EncodeToString(bytes.Repeat([]byte{0xd7}, 32)),
		Device:     kernel.DeviceMetadata{Name: "Synthetic bridge", Platform: "ios", AppVersion: "0.8.0"},
	}
	active := true
	params.Foreground = &active
	if _, err := b.Start(params); err == nil {
		t.Fatal("bridge accepted an unpadded base64url key")
	}
	params.StorageKey = base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{0xd7}, 32))
	raw, err := json.Marshal(params)
	if err != nil {
		t.Fatal(err)
	}
	started := exchange(t, b, 2, "account.start", string(raw))
	if started.Error != nil {
		t.Fatalf("bridge start failed: %s", started.Error.Code)
	}
	result, ok := started.Result.(map[string]any)
	if !ok || result["rev"] == nil {
		t.Fatal("bridge startup omitted its revision")
	}
	if _, err := b.Start(params); err == nil {
		t.Fatal("second start replaced the running kernel")
	}
	return b, uint64(result["rev"].(float64))
}

func TestBridgeConcurrentResponsesAndUnchangedRevision(t *testing.T) {
	b, rev := startFixture(t)
	const count = 50
	outputs := make(chan Response, count)
	var wait sync.WaitGroup
	for i := range count {
		wait.Add(1)
		go func(i int) {
			defer wait.Done()
			outputs <- exchange(t, b, uint64(3+i), "account.state", fmt.Sprintf(`{"since":%d}`, rev))
		}(i)
	}
	wait.Wait()
	close(outputs)
	seen := map[uint64]bool{}
	for result := range outputs {
		view, ok := result.Result.(map[string]any)
		if !ok || result.Error != nil || view["unchanged"] != true || uint64(view["rev"].(float64)) != rev ||
			seen[result.ID] {
			t.Fatal("parallel bridge calls did not preserve ID and revision")
		}
		seen[result.ID] = true
	}
	if len(seen) != count {
		t.Fatal("parallel bridge replies were lost")
	}
	if result := exchange(t, b, 1000, "account.settings.set", `{"accountDirect":false}`); result.Error != nil {
		t.Fatal("bridge could not modify settings")
	}
	newState := exchange(t, b, 1001, "account.state", fmt.Sprintf(`{"since":%d}`, rev))
	view, ok := newState.Result.(map[string]any)
	if !ok || view["phase"] != "loggedOut" || uint64(view["rev"].(float64)) <= rev || view["unchanged"] != nil {
		t.Fatal("changed snapshot did not replace the unchanged response")
	}
}

func TestBridgeRejectsMalformedParametersAndReportsScope(t *testing.T) {
	b, _ := startFixture(t)
	for index, item := range []struct{ op, params, code string }{
		{"account.state", `{"since":"1"}`, "invalid"},
		{"account.setForeground", `{}`, "invalid"},
		{"account.server.set", `{"url":"http://desk.example.test"}`, "invalid"},
		{"account.server.clear", `[]`, "invalid"},
		{"account.login.password", `{"username":"fixture","password":""}`, "invalid"},
		{"account.login.deviceCode", `[]`, "invalid"},
		{"account.server.clear", `{}`, "invalid"},
		{"account.server.set", `{"url":"https://other.invalid"}`, "invalid"},
		{"account.server.set", `{"url":"https://desk.xiaok.eu.org","fingerprint":"bad"}`, "invalid"},
		{"account.login.link", `{"link":"bad"}`, "invalid"},
		{"account.login.cancel", `null`, "invalid"},
		{"account.logout", `null`, "invalid"},
		{"account.devices.rename", `{"uuid":"bad","name":"test"}`, "invalid"},
		{"account.devices.remove", `{"uuid":"bad"}`, "invalid"},
		{"account.enroll.createLink", `{}`, "not_logged_in"},
		{"account.enroll.lookup", `{"userCode":"bad"}`, "invalid"},
		{"account.enroll.approve", `{"userCode":"2345-67AB"}`, "invalid"},
		{"account.enrollRelay", `{}`, "not_logged_in"},
		{"account.checkIn", `{}`, "invalid"},
		{"account.checkIn", `{"scope":{}}`, "not_logged_in"},
		{"account.webLink", `{"section":"checkin"}`, "not_logged_in"},
		{"account.webLink", `{}`, "not_logged_in"},
		{"account.webLink", `{"section":"nodes"}`, "not_logged_in"},
		{"account.webLink", `{"section":"//other.invalid"}`, "invalid"},
		{"account.settings.set", `{"confirmAccountDirect":"true"}`, "invalid"},
		{"account.notices.dismiss", `{"id":""}`, "invalid"},
		{"account.host.set", `{"sharing":true,"port":70000,"udp":true,"lan":[]}`, "invalid"},
		{"relay.nodes", `{"session":"invalid","uuid":"9272ef7c-4137-4d49-9439-8dabe8e3bdfa"}`, "invalid"},
		{"relay.switch", `{"session":"s_AAAAAAAAAAAAAAAAAAAAAA","node":"ra","uuid":"bad"}`, "invalid"},
		{"relay.extraHostTicket", `{"session":"s_AAAAAAAAAAAAAAAAAAAAAA","node":"ra"}`, "invalid"},
		{"session.handoff", `{"session":"s_AAAAAAAAAAAAAAAAAAAAAA","uuid":"bad"}`, "invalid"},
		{"account.session.report", `{"peer":"bad","role":"viewer"}`, "invalid"},
		{"account.session.report", `{"peer":"9272ef7c-4137-4d49-9439-8dabe8e3bdfa","role":"viewer","mode":"account","route":"lan","startedAt":1,"endedAt":2,"result":"ok","traffic":{"sent":-1,"received":1}}`, "invalid"},
		{"account.session.report", `{"peer":"9272ef7c-4137-4d49-9439-8dabe8e3bdfa","role":"viewer","mode":"account","route":"lan","startedAt":1,"endedAt":2,"result":"ok","traffic":{"sent":3,"received":1}}`, "not_logged_in"},
		{"account.unknown", `{}`, "invalid"},
	} {
		reply := exchange(t, b, uint64(index+10), item.op, item.params)
		if reply.Error == nil || reply.Error.Code != item.code || reply.Result != nil || reply.Error.Message == "" {
			t.Errorf("%s returned an unexpected error envelope", item.op)
		}
	}
}

func TestAssistBridgeRejectsDisposedGuestHandle(t *testing.T) {
	b := New(kernel.Options{StateDir: filepath.Join(t.TempDir(), "account"), AllowLoopbackHTTP: true})
	t.Cleanup(b.Close)
	active := true
	if _, err := b.Start(StartParams{
		StorageKey: base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{0xd7}, 32)), Foreground: &active,
		Device: kernel.DeviceMetadata{Name: "Synthetic assistance", Platform: "macos"}, DefaultServer: "http://127.0.0.1:9191",
	}); err != nil {
		t.Fatal(err)
	}
	open := func(id uint64) uint64 {
		t.Helper()
		r := exchange(t, b, id, "assist.guest.open", "{}")
		if r.Error != nil {
			t.Fatalf("could not open guest handle: %v", r.Error)
		}
		return uint64(r.Result.(map[string]any)["handle"].(float64))
	}
	first := open(1)
	if r := exchange(t, b, 2, "assist.guest.close", fmt.Sprintf("{\"handle\":%d}", first)); r.Error != nil {
		t.Fatal("guest handle did not close")
	}
	second := open(3)
	if first == second {
		t.Fatal("a new guest lifetime reused the disposed handle")
	}
	r := exchange(t, b, 4, "assist.guest.request", fmt.Sprintf("{\"handle\":%d,\"request\":{\"action\":\"claim\"}}", first))
	if r.Error == nil || r.Error.Code != "not_found" {
		t.Fatal("stale work was allowed to use the new guest token")
	}
}

func TestPlatformRelayCommandValidation(t *testing.T) {
	b, _ := startFixture(t)
	for _, params := range []string{`{}`, `{"node":"ra"}`, `{"node":"bad","enabled":false}`, `{"node":"ra","enabled":1}`} {
		r := exchange(t, b, 8, "account.platformRelay.setEnabled", params)
		if r.Error == nil || r.Error.Code != "invalid" {
			t.Fatal(params)
		}
	}
}

func TestExchangeBridgeRejectsMissingSessionAndForgedHandles(t *testing.T) {
	b, _ := startFixture(t)
	for i, op := range []string{"list", "open", "reserve", "finish", "close", "start", "status", "stop"} {
		if result := exchange(t, b, uint64(i+10), "relay.exchange."+op, `{"handle":"unknown","size":1}`); result.Error == nil {
			t.Fatal(op)
		}
	}
}
