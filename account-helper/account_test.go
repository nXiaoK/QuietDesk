package main

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os/exec"
	"path/filepath"
	"runtime"
	"testing"
	"time"

	"quietdesk/account-helper/internal/fixture"
	"quietdesk/account/kernel"
	accountbridge "quietdesk/account/kernel/bridge"
)

func TestAccountProcessMatchesConcurrentIDsAndStopsOnEOF(t *testing.T) {
	dir := t.TempDir()
	binary := filepath.Join(dir, "QuietDeskAccountHelper")
	if runtime.GOOS == "windows" {
		binary += ".exe"
	}
	build := exec.CommandContext(t.Context(), "go", "build", "-tags=quietdesk_fixture", "-mod=readonly", "-o", binary, ".")
	if log, err := build.CombinedOutput(); err != nil {
		t.Fatalf("build isolated account helper: %v\n%s", err, log)
	}
	process := exec.CommandContext(t.Context(), binary, "--account", "--state-dir", filepath.Join(dir, "account"), "--test-loopback")
	stdin, err := process.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	defer stdin.Close()
	stdout, err := process.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	process.Stderr = io.Discard
	if err := process.Start(); err != nil {
		t.Fatal(err)
	}
	defer process.Process.Kill()
	send, receive := json.NewEncoder(stdin), json.NewDecoder(stdout)
	read := func(id uint64) accountbridge.Response {
		t.Helper()
		var response accountbridge.Response
		if err := receive.Decode(&response); err != nil || response.ID != id {
			t.Fatalf("unexpected account reply for %d: %v", id, err)
		}
		return response
	}
	if err := send.Encode(accountbridge.Request{ID: 1, Op: "account.state", Params: json.RawMessage("{}")}); err != nil {
		t.Fatal(err)
	}
	if response := read(1); response.Error == nil || response.Error.Code != "not_started" {
		t.Fatal("account process accepted a request before start")
	}
	foreground := true
	request, err := json.Marshal(accountbridge.StartParams{StorageKey: base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{0xc1}, 32)),
		Device: kernel.DeviceMetadata{Name: "Process fixture", Platform: "macos", AppVersion: "0.8.0"}, Foreground: &foreground})
	if err != nil {
		t.Fatal(err)
	}
	if err := send.Encode(accountbridge.Request{ID: 2, Op: "account.start", Params: request}); err != nil {
		t.Fatal(err)
	}
	if response := read(2); response.Error != nil || response.Result == nil {
		t.Fatal("account process failed to start")
	}
	const jobs = 50
	for index := range jobs {
		if err := send.Encode(accountbridge.Request{ID: uint64(index + 3), Op: "account.state", Params: json.RawMessage("{}")}); err != nil {
			t.Fatal(err)
		}
	}
	seen := make(map[uint64]bool)
	for range jobs {
		var response accountbridge.Response
		if err := receive.Decode(&response); err != nil || response.Error != nil || response.ID < 3 ||
			response.ID > 2+jobs || seen[response.ID] || response.Result == nil {
			t.Fatal("concurrent account response did not preserve its request ID")
		}
		seen[response.ID] = true
	}
	requestStarted := make(chan struct{})
	cancelled := make(chan struct{})
	stalled := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		close(requestStarted)
		<-r.Context().Done()
		close(cancelled)
	}))
	defer stalled.Close()
	payload, err := json.Marshal(map[string]string{"url": stalled.URL})
	if err != nil {
		t.Fatal(err)
	}
	if err := send.Encode(accountbridge.Request{ID: 1000, Op: "account.server.set", Params: payload}); err != nil {
		t.Fatal(err)
	}
	select {
	case <-requestStarted:
	case <-time.After(3 * time.Second):
		t.Fatal("account helper did not start the test network call")
	}
	if err := stdin.Close(); err != nil {
		t.Fatal(err)
	}
	done := make(chan error, 1)
	go func() { done <- process.Wait() }()
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("account process failed at EOF: %v", err)
		}
	case <-time.After(3 * time.Second):
		_ = process.Process.Kill()
		<-done
		t.Fatal("account process did not stop after stdin closed")
	}
	select {
	case <-cancelled:
	case <-time.After(time.Second):
		t.Fatal("stdio shutdown did not cancel an outstanding HTTP call")
	}
}

func TestDistributedHelperRejectsLoopbackFlag(t *testing.T) {
	if fixture.Enabled {
		t.Skip("fixture-only helper")
	}
	err := runAccount([]string{"--state-dir", t.TempDir(), "--test-loopback"}, bytes.NewReader(nil), io.Discard, io.Discard)
	if err == nil {
		t.Fatal("distributed helper accepted a test-only override")
	}
}
