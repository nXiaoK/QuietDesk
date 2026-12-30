package kernel

import (
	"crypto/ed25519"
	"crypto/sha256"
	"crypto/tls"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"quietdesk/account/wire"
	protocol "quietdesk/relay"
)

func testMeteredRelay(t *testing.T, p *idPair) wire.RelayRoute {
	t.Helper()
	temp := httptest.NewTLSServer(http.NotFoundHandler())
	cert := temp.TLS.Certificates[0]
	temp.Close()
	sum := sha256.Sum256(cert.Certificate[0])
	pin := hex.EncodeToString(sum[:])
	ln, err := tls.Listen("tcp", "127.0.0.1:0", &tls.Config{Certificates: []tls.Certificate{cert}})
	if err != nil {
		t.Fatal(err)
	}
	endpoint := ln.Addr().String()
	relay, err := protocol.NewServer(protocol.Config{
		TicketIssuer: fixtureIssuer, TicketKeys: map[string]ed25519.PublicKey{"key1": p.f.public}, NodeID: "rex",
		StatePath: filepath.Join(t.TempDir(), "state"), UsageKey: make([]byte, 32), UsageURL: "https://" + endpoint + protocol.UsagePath,
	})
	if err != nil {
		ln.Close()
		t.Fatal(err)
	}
	done := make(chan struct{})
	go func() { defer close(done); _ = relay.Serve(ln, nil) }()
	t.Cleanup(func() { relay.Close(); ln.Close(); <-done })
	return wire.RelayRoute{Node: "rex", Endpoint: "tls://" + endpoint, CertSHA256: &pin}
}

func TestExchangeHostMeasurements(t *testing.T) {
	p := newIDPair(t)
	k := p.host
	node := testMeteredRelay(t, p)
	// Only the isolated fixture has loopback admission.
	if _, err := (&Kernel{}).dialExchange(t.Context(), node); err == nil {
		t.Fatal("local relay accepted")
	}
	if _, err := (&Kernel{requireOutboundProxy: true, loopback: true}).dialExchange(t.Context(), node); err == nil {
		t.Fatal("proxy bypass")
	}
	bad := node
	pin := strings.Repeat("a", 64)
	bad.CertSHA256 = &pin
	if _, err := k.dialExchange(t.Context(), bad); err == nil {
		t.Fatal("wrong pin")
	}
	if _, err := k.sampleExchange(t.Context(), node, ""); err == nil {
		t.Fatal("unsigned sample")
	}
	now := p.f.clock.Now().Unix()
	device := k.Snapshot().Device.UUID
	values := make(chan wire.ExchangeSample, 4)
	idFixtureHTTP(t, k, func(w http.ResponseWriter, r *http.Request) {
		var req wire.ExchangeRequest
		if json.NewDecoder(r.Body).Decode(&req) != nil || req.Node != node.Node || req.Generation != 7 {
			t.Error("wrong sample request")
			w.WriteHeader(400)
			return
		}
		switch req.Operation {
		case "host":
			exp := now + 60
			ticket, err := wire.SignRelayTicket(wire.RelayTicket{Version: 1, KID: "key1", Issuer: fixtureIssuer, Kind: wire.TicketHost, Node: node.Node, DeviceUUID: device, ExpiresAt: exp}, p.f.private)
			if err != nil {
				t.Error(err)
			}
			route := node
			route.Ticket = ticket
			route.DeviceID = device
			jsonReply(w, 200, wire.ExchangeResponse{Ticket: &wire.RelayTicketResponse{RelayRoute: route, Exp: exp}})
		case "quality":
			if req.Sample == nil {
				t.Error("no measurement")
				w.WriteHeader(400)
				return
			}
			values <- *req.Sample
			jsonReply(w, 200, wire.ExchangeResponse{})
		default:
			t.Error("probe may not issue a lease")
			w.WriteHeader(400)
		}
	})
	k.mu.Lock()
	k.state.Info.Features = wire.ServerFeatures{ExchangeRelay: true, PlatformRelay: true, ClientRouteSwitch: true}
	k.state.Info.TicketKeys = []wire.SigningKey{{KID: "key1", Pub: wire.EncodeB64U(p.f.public)}}
	settings := k.state.idSettings()
	settings.OwnerKey = make([]byte, 32)
	if err := k.setIDLocked(settings); err != nil {
		k.mu.Unlock()
		t.Fatal(err)
	}
	k.hostRelayTicket = &wire.RelayTicketResponse{RelayRoute: wire.RelayRoute{Node: "rprimary"}, Exp: now + 120}
	k.mu.Unlock()
	event := []wire.RelayRegistrationRequest{{Node: node.Node, ExpiresAt: now + 20, ExchangeGeneration: 7}}
	for _, advertised := range []bool{false, true} {
		if err := k.RelayHostCapabilitiesAtEpoch("rprimary", true, true, advertised, nil); err != nil {
			t.Fatal(err)
		}
		k.mu.Lock()
		k.addRelayRequestsLocked(event, now)
		k.mu.Unlock()
		if slices.Contains(k.Snapshot().RelayRequests, node.Node) != advertised {
			t.Fatal("negotiation", advertised)
		}
	}
	if err := k.ExtraHostStatus(node.Node, true); err != nil {
		t.Fatal(err)
	}
	select {
	case sample := <-values:
		if !sample.Valid() || sample.Loss != 0 {
			t.Fatal(sample)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("missing signed measurement")
	}
	if err := k.ExtraHostStatus(node.Node, false); err != nil {
		t.Fatal(err)
	}
	k.mu.Lock()
	if k.sampleWorkers[node.Node] != nil || k.exchangeGeneration[node.Node] != 0 {
		k.mu.Unlock()
		t.Fatal("leaked removed registration")
	}
	k.hostRelayTicket = &wire.RelayTicketResponse{RelayRoute: node, ExchangeGeneration: 7, Exp: now + 120}
	k.mu.Unlock()
	if err := k.RelayHostCapabilitiesAtEpoch(node.Node, true, true, true, nil); err != nil {
		t.Fatal(err)
	}
	if _, err := k.ExtraHostTicket(t.Context(), node.Node); err == nil {
		t.Fatal("duplicate registration ticket allowed on the primary node")
	}
	select {
	case sample := <-values:
		if !sample.Valid() {
			t.Fatal("invalid primary host measurement")
		}
	case <-time.After(5 * time.Second):
		t.Fatal("missing primary host measurement")
	}
	if err := k.RelayHostCapabilitiesAtEpoch(node.Node, false, false, false, nil); err != nil {
		t.Fatal(err)
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	if k.sampleWorkers[node.Node] != nil || k.exchangeGeneration[node.Node] != 0 {
		t.Fatal("leaked primary measurement worker after disconnect")
	}
}
