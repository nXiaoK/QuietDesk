package kernel

import (
	"context"
	"encoding/json"
	"net/http"
	"sync/atomic"
	"testing"
	"time"

	"quietdesk/account/wire"
)

func TestViewerStartScopedReuseAndRefresh(t *testing.T) {
	p := newIDPair(t)
	k := p.viewer
	viewer, target := k.Snapshot().Device.UUID, p.host.Snapshot().Device.UUID
	issue := func(seconds int64) wire.RelayTicketResponse {
		exp := p.f.clock.Now().Unix() + seconds
		ticket, err := wire.SignRelayTicket(wire.RelayTicket{Version: 1, KID: "key1", Issuer: fixtureIssuer, Node: "rfixture",
			Kind: wire.TicketViewer, DeviceUUID: viewer, Target: target, ExpiresAt: exp}, p.f.private)
		if err != nil {
			t.Fatal(err)
		}
		return wire.RelayTicketResponse{RelayRoute: wire.RelayRoute{Node: "rfixture", Endpoint: "tls://relay.example.test:7443",
			DeviceID: target, Ticket: ticket}, Exp: exp}
	}
	first, renewed := issue(60), issue(120)
	var calls atomic.Int32
	idFixtureHTTP(t, k, func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(renewed)
	})
	k.mu.Lock()
	k.state.Info.Features.PlatformRelay = true
	k.state.Info.TicketKeys = []wire.SigningKey{{KID: "key1", Pub: wire.EncodeB64U(p.f.public)}}
	k.mu.Unlock()
	active, err := k.activeSession()
	if err != nil {
		t.Fatal(err)
	}
	sid := "s_" + wire.EncodeB64U(make([]byte, 16))
	host := wire.SessionHost{NID: 987654321, Name: "Synthetic host", Platform: "macos"}
	plan, err := k.acceptIDOffer(active, wire.SessionOffer{Session: sid, ExpiresAt: renewed.Exp, Host: host,
		Routes: []wire.SessionRoute{{Kind: wire.SessionRelay, RelayRoute: &first.RelayRoute}}}, host.NID, true)
	if err != nil {
		t.Fatal(err)
	}
	id := plan.Routes[0].RelayAttempt
	get := func(ctx context.Context, purpose string) (wire.RelayTicketResponse, error) {
		return k.ViewerStartupTicket(ctx, "", sid, id, purpose)
	}
	if _, err := k.ViewerStartupTicket(t.Context(), target, "", id, "info"); err == nil {
		t.Fatal("cross-scope reuse")
	}
	cancelled, cancel := context.WithCancel(t.Context())
	cancel()
	if _, err := get(cancelled, "info"); err != context.Canceled {
		t.Fatal("cancelled lookup was not stopped")
	}
	if got, err := get(t.Context(), "info"); err != nil || got.Ticket != first.Ticket || calls.Load() != 0 {
		t.Fatalf("initial metadata request did not reuse the offer: %v", err)
	}
	k.mu.Lock()
	k.viewerStarts[id].reuseUntil = time.Now().Add(-time.Second)
	k.mu.Unlock()
	done := make(chan bool, 2)
	for _, purpose := range []string{"mux", "connect"} {
		go func() {
			got, err := get(t.Context(), purpose)
			done <- err == nil && got.Ticket == renewed.Ticket
		}()
	}
	if !<-done || !<-done || calls.Load() != 1 {
		t.Fatalf("overlapping startup refreshes made %d requests", calls.Load())
	}
	if _, err := get(t.Context(), "connect"); err != nil || calls.Load() != 2 {
		t.Fatal("control reused the startup budget")
	}
	k.mu.Lock()
	k.prepareViewerStartLocked(plan.Routes, "", sid)
	id = plan.Routes[0].RelayAttempt
	k.retireIDLocked(sid, p.f.clock.Now().Unix())
	k.mu.Unlock()
	if _, err := get(t.Context(), "mux"); err == nil || calls.Load() != 2 {
		t.Fatal("ended session retained authorization")
	}
}
