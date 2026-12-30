package main

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"path/filepath"
	"sync"
	"testing"

	"quietdesk/account/kernel"
	"quietdesk/account/kernel/bridge"
)

func TestMobileAccountHandleSupportsConcurrentRequestsAndStops(t *testing.T) {
	path := filepath.Join(t.TempDir(), "account")
	foreground := true
	config := accountStartConfig{StateDir: path, StartParams: bridge.StartParams{
		StorageKey: base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{0xd4}, 32)),
		Device:     kernel.DeviceMetadata{Name: "Mobile account fixture", Platform: "ios", AppVersion: "0.8.0"}, Foreground: &foreground}}
	load := func() accountStartResult {
		t.Helper()
		var started accountStartResult
		if err := json.Unmarshal(StartAccountJSON(accountJSON(config)), &started); err != nil || !started.OK || started.Handle == 0 {
			t.Fatalf("could not start the mobile account bridge: %v", err)
		}
		t.Cleanup(func() { StopAccount(started.Handle) })
		return started
	}
	first := load()
	state := func(handle, id uint64) bridge.Response {
		t.Helper()
		payload := accountJSON(bridge.Request{ID: id, Op: "account.state", Params: json.RawMessage("{}")})
		var response bridge.Response
		if err := json.Unmarshal(RequestAccountJSON(handle, payload), &response); err != nil || response.ID != id {
			t.Errorf("mobile bridge failed to preserve correlation %d: %v", id, err)
		}
		return response
	}
	original := state(first.Handle, 1)
	device := original.Result.(map[string]any)["device"].(map[string]any)["uuid"]
	const count = 20
	var workers sync.WaitGroup
	for i := range count {
		workers.Go(func() {
			reply := state(first.Handle, uint64(i+2))
			if reply.Error != nil {
				t.Error("live mobile handle lost its bridge")
			}
		})
	}
	workers.Wait()
	StopAccount(first.Handle)
	ended := state(first.Handle, 1000)
	if ended.Error == nil || ended.Error.Code != "not_started" {
		t.Fatal("stopped mobile account handle was accepted")
	}
	second := load()
	if second.Handle == first.Handle {
		t.Fatal("stale mobile handle was reused")
	}
	restarted := state(second.Handle, 1001)
	if restarted.Result.(map[string]any)["device"].(map[string]any)["uuid"] != device {
		t.Fatal("mobile bridge restart replaced the device identity")
	}
}
