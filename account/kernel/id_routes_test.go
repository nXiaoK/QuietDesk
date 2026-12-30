package kernel

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"quietdesk/account/wire"
)

func idFixtureHTTP(t *testing.T, k *Kernel, handler http.HandlerFunc) {
	t.Helper()
	server := httptest.NewServer(handler)
	t.Cleanup(server.Close)
	k.mu.Lock()
	defer k.mu.Unlock()
	k.client = k.configuredClient(server.URL, "", 0)
}

func TestIDHostTicketRefreshDoesNotRotateTheOwnerKey(t *testing.T) {
	p := newIDPair(t)
	device := p.host.Snapshot().Device.UUID
	var requests atomic.Int64
	idFixtureHTTP(t, p.host, func(response http.ResponseWriter, request *http.Request) {
		if request.URL.Path != wire.APIPrefix+"/relay/tickets" || request.Method != http.MethodPost {
			http.NotFound(response, request)
			return
		}
		var req wire.RelayTicketRequest
		if json.NewDecoder(request.Body).Decode(&req) != nil {
			response.WriteHeader(http.StatusBadRequest)
			return
		}
		node := "rfixture"
		if requests.Add(1) == 3 {
			if req.AvoidNode != node {
				t.Error("missing failed node")
			}
			node = "rbackup"
		}
		exp := p.f.clock.Now().Add(24 * time.Hour).Unix()
		ticket, err := wire.SignRelayTicket(wire.RelayTicket{Version: 1, KID: "key1", Issuer: fixtureIssuer,
			Kind: wire.TicketHost, Node: node, DeviceUUID: device, ExpiresAt: exp}, p.f.private)
		if err != nil {
			response.WriteHeader(http.StatusInternalServerError)
			return
		}
		pin := strings.Repeat("a", 64)
		response.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(response).Encode(wire.RelayTicketResponse{RelayRoute: wire.RelayRoute{
			Node: node, Endpoint: "tls://relay.example.test:7443", CertSHA256: &pin, DeviceID: device, Ticket: ticket,
		}, Exp: exp})
	})
	p.host.mu.Lock()
	p.host.state.Info.Features.PlatformRelay = true
	p.host.state.Info.Features.RelayReselect = true
	p.host.state.Info.TicketKeys = []wire.SigningKey{{KID: "key1", Pub: wire.EncodeB64U(p.f.public)}}
	p.host.mu.Unlock()
	first, err := p.host.HostTicket(t.Context())
	if err != nil {
		t.Fatal(err)
	}
	*first.CertSHA256 = strings.Repeat("b", 64)
	cached, err := p.host.HostTicket(t.Context())
	if err != nil || requests.Load() != 1 || first.Ticket != cached.Ticket || *cached.CertSHA256 != strings.Repeat("a", 64) {
		t.Fatal("read-only caller copy changed the cached TLS pin or caused an unnecessary new ticket")
	}
	p.f.clock.advance(12*time.Hour + time.Second)
	fresh, err := p.host.HostTicket(t.Context())
	if err != nil || requests.Load() != 2 || fresh.Exp <= cached.Exp || !slices.Equal(first.OwnerKey, fresh.OwnerKey) {
		t.Fatal("fresh ticket did not preserve the stable owner key")
	}
	report := func(node string, online bool) {
		if err := p.host.RelayHostStatus(node, online); err != nil {
			t.Fatal(err)
		}
	}
	report(fresh.Node, true)
	report(fresh.Node, false)
	p.f.clock.advance(30 * time.Second)
	if _, err := p.host.HostTicket(t.Context()); err != nil || requests.Load() != 2 {
		t.Fatal("short outage bypassed resume grace")
	}
	report(fresh.Node, false)
	p.f.clock.advance(6 * time.Second)
	next, err := p.host.HostTicket(t.Context())
	if err != nil || requests.Load() != 3 || next.Node != "rbackup" || !slices.Equal(first.OwnerKey, next.OwnerKey) {
		t.Fatal("sustained outage did not reselect a node")
	}
	report(next.Node, true)
	report(fresh.Node, false)
	p.f.clock.advance(5 * time.Minute)
	if _, err := p.host.HostTicket(t.Context()); err != nil || requests.Load() != 3 {
		t.Fatal("stale offline callback displaced the replacement")
	}
}

func TestHostChoiceIsBoundToTheOriginalPlan(t *testing.T) {
	p := newIDPair(t)
	k := p.host
	device := k.Snapshot().Device.UUID
	k.mu.Lock()
	k.state.Info.Features.PlatformRelay = true
	k.state.Info.Features.RelayReselect = true
	k.state.Info.TicketKeys = []wire.SigningKey{{KID: "key1", Pub: wire.EncodeB64U(p.f.public)}}
	k.mu.Unlock()
	var calls atomic.Int64
	idFixtureHTTP(t, k, func(w http.ResponseWriter, r *http.Request) {
		var req wire.RelayTicketRequest
		if json.NewDecoder(r.Body).Decode(&req) != nil {
			w.WriteHeader(400)
			return
		}
		calls.Add(1)
		node := "rprimary"
		if req.AvoidNode == node {
			node = "rnear"
		}
		exp := p.f.clock.Now().Add(24 * time.Hour).Unix()
		ticket, err := wire.SignRelayTicket(wire.RelayTicket{Version: 1, KID: "key1", Issuer: fixtureIssuer, Kind: wire.TicketHost, DeviceUUID: device, Node: node, ExpiresAt: exp}, p.f.private)
		if err != nil {
			w.WriteHeader(500)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(wire.RelayTicketResponse{RelayRoute: wire.RelayRoute{Node: node, Endpoint: "tls://" + node + ".example.test:7443", DeviceID: device, Ticket: ticket}, Exp: exp,
			Alternative: &wire.RelayCandidate{Node: "rnear", Endpoint: "tls://rnear.example.test:7443"}})
	})
	first, err := k.HostTicket(t.Context())
	if err != nil || first.Alternative == nil {
		t.Fatal("missing candidate")
	}
	if _, err := k.PreferHostRelay(t.Context(), first.Node, "rother"); err == nil || calls.Load() != 1 {
		t.Fatal("unoffered selection")
	}
	chosen, err := k.PreferHostRelay(t.Context(), first.Node, "rnear")
	if err != nil || chosen.Node != "rnear" || !slices.Equal(chosen.OwnerKey, first.OwnerKey) {
		t.Fatal("could not select the measured node")
	}
	cached, err := k.HostTicket(t.Context())
	if err != nil || cached.Node != "rnear" || cached.Alternative != nil || calls.Load() != 2 {
		t.Fatal("selection did not stick")
	}
}

func TestIDEndRetriesTheOriginalSignedResult(t *testing.T) {
	p := newIDPair(t)
	event := p.offer(t, true)
	var attempts atomic.Int64
	received := make(chan wire.EndSessionRequest, 2)
	idFixtureHTTP(t, p.host, func(response http.ResponseWriter, request *http.Request) {
		if request.URL.Path != wire.APIPrefix+"/sessions/"+event.Session+"/end" || request.Method != http.MethodPost {
			http.NotFound(response, request)
			return
		}
		var report wire.EndSessionRequest
		if err := json.NewDecoder(request.Body).Decode(&report); err != nil {
			response.WriteHeader(http.StatusBadRequest)
			return
		}
		received <- report
		response.Header().Set("Content-Type", "application/json")
		if attempts.Add(1) == 1 {
			response.WriteHeader(http.StatusServiceUnavailable)
			_ = json.NewEncoder(response).Encode(wire.ErrorResponse{Error: wire.APIError{Code: wire.CodeUnavailable, Message: "Synthetic outage"}})
			return
		}
		_ = json.NewEncoder(response).Encode(wire.OKResponse{OK: true})
	})
	if err := p.host.EndIDSession(t.Context(), event.Session, wire.SessionBadSecret, 0); err == nil {
		t.Fatal("initial report falsely claimed acknowledgement during an outage")
	}
	if !slices.Contains(p.host.Snapshot().EndedSessions, event.Session) {
		t.Fatal("outage kept the local authorization open")
	}
	p.f.clock.advance(3 * time.Second)
	if err := p.host.EndIDSession(t.Context(), event.Session, wire.SessionFailed, 0); err != nil {
		t.Fatal(err)
	}
	if attempts.Load() != 2 || (<-received).Result != wire.SessionBadSecret || (<-received).Result != wire.SessionBadSecret {
		t.Fatal("retry lost or replaced the authoritative host report")
	}
}
