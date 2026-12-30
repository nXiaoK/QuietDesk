package kernel

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"quietdesk/account/wire"
)

func TestRelayConfigsRefreshAndLogoutClearMemory(t *testing.T) {
	f := newKernelFixture(t)
	const nodeID = "rc_AAAAAAAAAAAAAAAAAAAAAA"
	const address = "tls://relay.example.test:7443"
	key := strings.Repeat("18", 32)
	const firstName = "Synthetic relay"
	const renamed = "Renamed synthetic relay"

	var revision atomic.Int64
	revision.Store(1)
	var readCount atomic.Int32
	var fail atomic.Bool
	var hold atomic.Bool
	requestStarted := make(chan struct{})
	requestCanceled := make(chan struct{})
	f.mu.Lock()
	f.override = func(w http.ResponseWriter, r *http.Request, device wire.DeviceRegistration) bool {
		switch r.URL.Path {
		case "/api/v1/server/info":
			info := publishedInfo(t, f.url, f.clock.Now(), f.public)
			info.Features.RelayConfigs = true
			jsonReply(w, http.StatusOK, info)
			return true
		case "/api/v1/events":
			cursor, _ := strconv.ParseInt(r.URL.Query().Get("cursor"), 10, 64)
			latest := revision.Load()
			result := wire.EventsResponse{Cursor: latest, Events: []wire.Event{}}
			if cursor > 0 && cursor < latest {
				result.Events = append(result.Events, wire.Event{Seq: latest, Type: wire.EventLinesChanged})
			}
			jsonReply(w, http.StatusOK, result)
			return true
		case "/api/v1/relay-configs":
			pub, _ := device.PublicKey()
			headers, _ := wire.ReadRequestHeaders(r.Header)
			if headers.Device != device.UUID || wire.VerifyRequest(r.Method, r.RequestURI, nil, headers, pub, f.clock.Now()) != nil {
				t.Error("relay configs request did not use the registered device signature")
				fixtureFailure(w, wire.CodeBadSignature)
				return true
			}
			if r.Method != http.MethodGet || r.ContentLength > 0 {
				t.Error("the account client must only read synced relay configurations")
			}
			readCount.Add(1)
			if revision.Load() == 5 {
				http.Error(w, "not permitted", http.StatusForbidden)
				return true
			}
			if hold.Swap(false) {
				close(requestStarted)
				<-r.Context().Done()
				close(requestCanceled)
				return true
			}
			if fail.Load() {
				fixtureFailure(w, wire.CodeUnavailable)
				return true
			}
			result := wire.RelayConfigsResponse{Rev: revision.Load(), Nodes: []wire.RelayConfig{}}
			name := firstName
			if result.Rev >= 2 {
				name = renamed
			}
			if result.Rev != 3 {
				result.Nodes = append(result.Nodes, wire.RelayConfig{ID: nodeID, Name: name, Address: address, AccessKey: key})
			}
			jsonReply(w, http.StatusOK, result)
			return true
		}
		return false
	}
	f.mu.Unlock()
	k, _ := f.open(t)
	fixtureLogin(t, f, k, 1)
	waitFor(t, func() bool {
		nodes := k.Snapshot().RelayConfigs
		return len(nodes) == 1 && nodes[0].Name == firstName && nodes[0].AccessKey == key
	})
	snapshot := k.Snapshot()
	snapshot.RelayConfigs[0].AccessKey = "changed by caller"
	if k.Snapshot().RelayConfigs[0].AccessKey != key {
		t.Fatal("snapshot caller mutated the in-memory relay config")
	}

	advance := func(next int64) {
		t.Helper()
		waitFor(t, func() bool { return f.clock.waiting(time.Second) })
		revision.Store(next)
		f.clock.advance(time.Second)
	}
	// An unavailable relay config route cannot prevent the event cursor from advancing.
	fail.Store(true)
	advance(2)
	waitFor(t, func() bool {
		k.mu.Lock()
		defer k.mu.Unlock()
		return k.state.Cursor != nil && *k.state.Cursor == 2 && readCount.Load() >= 2
	})
	fail.Store(false)
	waitFor(t, func() bool { return f.clock.waitCount(time.Second) >= 2 })
	f.clock.advance(time.Second)
	waitFor(t, func() bool {
		nodes := k.Snapshot().RelayConfigs
		return len(nodes) == 1 && nodes[0].Name == renamed
	})

	disk, err := k.store.load()
	if err != nil {
		t.Fatal(err)
	}
	raw, err := json.Marshal(disk)
	if err != nil {
		t.Fatal(err)
	}
	if bytes.Contains(raw, []byte(key)) || bytes.Contains(raw, []byte(address)) || bytes.Contains(raw, []byte(nodeID)) {
		t.Fatal("the decrypted kernel state file contains relay config data")
	}

	initialChange := k.Snapshot().Rev
	advance(3)
	waitFor(t, func() bool {
		state := k.Snapshot()
		return state.Rev > initialChange && len(state.RelayConfigs) == 0
	})
	advance(4)
	waitFor(t, func() bool { return len(k.Snapshot().RelayConfigs) == 1 })
	advance(5)
	waitFor(t, func() bool { return len(k.Snapshot().RelayConfigs) == 0 })
	advance(6)
	waitFor(t, func() bool { return len(k.Snapshot().RelayConfigs) == 1 })
	hold.Store(true)
	advance(7)
	select {
	case <-requestStarted:
	case <-time.After(3 * time.Second):
		t.Fatal("relay refresh did not start after the change event")
	}

	f.mu.Lock()
	f.blockLogout, f.logoutStarted = make(chan struct{}), make(chan struct{})
	unblock, logoutStarted := f.blockLogout, f.logoutStarted
	f.mu.Unlock()
	logout := make(chan error, 1)
	go func() { logout <- k.Logout(context.Background()) }()
	select {
	case <-logoutStarted:
	case <-time.After(3 * time.Second):
		t.Fatal("test device revoke request did not start")
	}
	if len(k.Snapshot().RelayConfigs) != 0 {
		t.Fatal("relay secrets remain while best-effort remote logout is pending")
	}
	select {
	case <-requestCanceled:
	case <-time.After(3 * time.Second):
		t.Fatal("logout did not cancel the old relay fetch")
	}
	close(unblock)
	if err := <-logout; err != nil {
		t.Fatal(err)
	}
	if state := k.Snapshot(); state.Phase != LoggedOut || len(state.RelayConfigs) != 0 {
		t.Fatal("signed-out state exposed relay configs")
	}
}

func TestOldAccountServiceSkipsRelayConfigRoute(t *testing.T) {
	f := newKernelFixture(t)
	var attempts atomic.Int32
	f.mu.Lock()
	f.override = func(w http.ResponseWriter, r *http.Request, _ wire.DeviceRegistration) bool {
		if r.URL.Path != "/api/v1/relay-configs" {
			return false
		}
		attempts.Add(1)
		http.NotFound(w, r)
		return true
	}
	f.mu.Unlock()
	k, _ := f.open(t)
	fixtureLogin(t, f, k, 1)
	waitFor(t, func() bool { return f.clock.waiting(time.Second) })
	if state := k.Snapshot(); len(state.RelayConfigs) != 0 || !state.Server.Reachable || attempts.Load() != 0 {
		t.Fatal("legacy account service was probed for an unsupported relay route")
	}
}
