package kernel

import (
	"encoding/json"
	"fmt"
	"net/http"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"quietdesk/account/wire"
)

func TestDeniedPlatformInventoryRefresh(t *testing.T) {
	for _, status := range []int{http.StatusUnauthorized, http.StatusForbidden, http.StatusServiceUnavailable} {
		t.Run(http.StatusText(status), func(t *testing.T) {
			pair := newIDPair(t)
			k := pair.host
			idFixtureHTTP(t, k, func(w http.ResponseWriter, r *http.Request) {
				if r.URL.Path != wire.APIPrefix+"/lines" {
					t.Errorf("unexpected refresh: %s", r.URL.Path)
				}
				http.Error(w, "gateway", status)
			})
			k.mu.Lock()
			k.state.Info.Features.PlatformRelayList = true
			k.platformRelays = []wire.PlatformRelayNode{{ID: "rfixture"}}
			k.refreshLocked()
			active := k.sessionLocked(t.Context())
			active.platformRelayWake = make(chan struct{}, 1)
			active.platformRelayWake <- struct{}{}
			k.mu.Unlock()
			done := make(chan struct{})
			go func() {
				defer close(done)
				k.watchPlatformRelays(active)
			}()
			t.Cleanup(func() { <-done })
			waitFor(t, func() bool { return pair.f.clock.waiting(time.Second) })
			if kept := len(k.Snapshot().PlatformRelays) != 0; kept != (status == http.StatusServiceUnavailable) {
				t.Fatalf("platform list retained=%v on status %d", kept, status)
			}
		})
	}
}

func TestPlatformRelayParsingBounds(t *testing.T) {
	list := []any{map[string]any{"id": "ra", "name": "A", "state": 2}, wire.PlatformRelayNode{ID: "rb", Name: "B", State: "ok", Region: "\n"}, wire.PlatformRelayNode{ID: "rc", Name: "C", State: strings.Repeat("x", 33)}}
	for i := range 40 {
		list = append(list, wire.PlatformRelayNode{ID: fmt.Sprintf("r%d", i), Name: "Fixture", State: "future"})
	}
	raw, _ := json.Marshal(list)
	if nodes := parsePlatformRelays(raw); len(nodes) != 29 || nodes[0].State != "future" || nodes[28].ID != "r28" {
		t.Fatal(nodes)
	}
}

func TestLocalPlatformRelayHost(t *testing.T) {
	p := newIDPair(t)
	k := p.host
	device := k.Snapshot().Device.UUID
	var calls atomic.Int32
	idFixtureHTTP(t, k, func(w http.ResponseWriter, r *http.Request) {
		var req wire.RelayTicketRequest
		if json.NewDecoder(r.Body).Decode(&req) != nil {
			t.Error("request")
			return
		}
		n := calls.Add(1)
		if n <= 3 && !slices.Equal(req.AvoidNodes, []string{"rb", "rc"}) || n > 3 && req.AvoidNodes != nil {
			t.Error(n, req.AvoidNodes)
		}
		if n == 1 {
			jsonReply(w, wire.CodeRelayUnavailable.HTTPStatus(), wire.ErrorResponse{Error: wire.APIError{Code: wire.CodeRelayUnavailable, Message: "unavailable"}})
			return
		}
		node := "ra"
		if n == 2 {
			node = "rb"
		}
		if req.Node != "" {
			node = req.Node
		}
		exp := p.f.clock.Now().Add(24 * time.Hour).Unix()
		ticket, err := wire.SignRelayTicket(wire.RelayTicket{Version: 1, KID: "key1", Issuer: fixtureIssuer, Kind: wire.TicketHost, Node: node, DeviceUUID: device, ExpiresAt: exp}, p.f.private)
		if err != nil {
			t.Error(err)
		}
		jsonReply(w, http.StatusOK, wire.RelayTicketResponse{RelayRoute: wire.RelayRoute{Node: node, Endpoint: "tls://127.0.0.1:7443", DeviceID: device, Ticket: ticket}, Exp: exp, Alternative: &wire.RelayCandidate{Node: "rb", Endpoint: "tls://127.0.0.1:8443"}})
	})
	k.mu.Lock()
	k.state.Info.Features = wire.ServerFeatures{PlatformRelay: true, PlatformRelayList: true, RelayReselect: true, ClientRouteSwitch: true}
	k.state.Info.TicketKeys = []wire.SigningKey{{KID: "key1", Pub: wire.EncodeB64U(p.f.public)}}
	k.platformRelays = []wire.PlatformRelayNode{{ID: "ra"}, {ID: "rb"}, {ID: "rc"}}
	k.relayRequests = map[string]int64{"rc": p.f.clock.Now().Unix() + 20}
	k.mu.Unlock()
	if k.SetPlatformRelayEnabled("bad", false) != ErrInvalid || k.SetPlatformRelayEnabled("rd", false) != ErrNotFound {
		t.Fatal("validation")
	}
	set := func(id string, on bool) {
		t.Helper()
		if err := k.SetPlatformRelayEnabled(id, on); err != nil {
			t.Fatal(err)
		}
	}
	old := k.Snapshot().RelayEpoch
	set("rc", false)
	set("rb", false)
	set("ra", false)
	if k.Snapshot().RelayEpoch != old || len(k.relayRequests) != 0 {
		t.Fatal("pending request reset")
	}
	reject := func() {
		t.Helper()
		if _, err := k.HostTicket(t.Context()); err != noEnabledRelay {
			t.Fatal(err)
		}
	}
	reject()
	if calls.Load() != 0 {
		t.Fatal("all disabled")
	}
	set("ra", true)
	reject()
	reject()
	ticket, err := k.HostTicket(t.Context())
	if err != nil || ticket.Alternative != nil || ticket.Node != "ra" {
		t.Fatal("filtered ticket", err)
	}
	if err := k.RelayHostRegistrationStatus("ra", true, true); err != nil || !k.Snapshot().PlatformRelays[0].Registered {
		t.Fatal("primary", err)
	}
	set("rb", true)
	k.mu.Lock()
	k.addRelayRequestsLocked([]wire.RelayRegistrationRequest{{Node: "rb", ExpiresAt: k.client.now().Unix() + 20}}, k.client.now().Unix())
	k.mu.Unlock()
	if _, err := k.ExtraHostTicket(t.Context(), "rb"); err != nil {
		t.Fatal("extra", err)
	}
	if err := k.ExtraHostStatus("rb", true); err != nil || !k.Snapshot().PlatformRelays[1].Registered {
		t.Fatal("registration", err)
	}
	set("rb", false)
	if k.Snapshot().RelayEpoch != old+1 || k.hostRelayTicket != nil {
		t.Fatal("extra reset")
	}
	k.mu.Lock()
	k.state.Info.Features.PlatformRelayList = false
	k.refreshLocked()
	k.mu.Unlock()
	if len(k.Snapshot().PlatformRelays) != 0 || k.SetPlatformRelayEnabled("rb", true) != ErrNotFound {
		t.Fatal("flag off")
	}
	if _, err := k.HostTicket(t.Context()); err != nil {
		t.Fatal(err)
	}
	if len(k.state.signedOut().DisabledPlatformRelays) != 0 {
		t.Fatal("logout retained preferences")
	}
}

func TestDisabledViewerStages(t *testing.T) {
	p := newIDPair(t)
	k := p.viewer
	id := p.host.Snapshot().Device.UUID
	on := true
	k.mu.Lock()
	k.state.Info.Features = wire.ServerFeatures{PlatformRelay: true, PlatformRelayList: true}
	k.state.DisabledPlatformRelays = map[string]bool{"ra": true}
	k.state.Directory.Devices = []wire.DirectoryDevice{{UUID: id, Name: "Remote", Online: true, Sharing: &on, AccountDirect: &on, Port: 5908, Caps: []string{"host", "qdax1"}, Relay: &wire.RelayPresence{Node: "ra", Online: true}}}
	k.mu.Unlock()
	const reason = "对方登记的平台中继节点「ra」已在本机停用"
	for _, stage := range []string{"", "preferred", "relay"} {
		if _, err := k.RouteBatch(t.Context(), id, true, stage); err != noRoute(reason) {
			t.Fatalf("%s: %s", stage, PublicError(err).Message)
		}
	}
	if _, err := k.ViewerTicket(t.Context(), id, ""); err != noRoute(reason) {
		t.Fatal(err)
	}
	if _, err := k.SwitchRelay(t.Context(), id, "ra"); err != noRoute(reason) {
		t.Fatal(err)
	}
	k.mu.Lock()
	k.state.Info.Features.PlatformRelayList = false
	k.state.Info.TicketKeys = []wire.SigningKey{{KID: "key1", Pub: wire.EncodeB64U(p.f.public)}}
	device := k.state.Identity.UUID
	k.mu.Unlock()
	idFixtureHTTP(t, k, func(w http.ResponseWriter, r *http.Request) {
		exp := p.f.clock.Now().Add(120 * time.Second).Unix()
		ticket, err := wire.SignRelayTicket(wire.RelayTicket{Version: 1, KID: "key1", Issuer: fixtureIssuer, Kind: wire.TicketViewer, Node: "ra", DeviceUUID: device, Target: id, ExpiresAt: exp}, p.f.private)
		if err != nil {
			t.Error(err)
		}
		jsonReply(w, http.StatusOK, wire.RelayTicketResponse{RelayRoute: wire.RelayRoute{Node: "ra", Endpoint: "tls://127.0.0.1:7443", DeviceID: id, Ticket: ticket}, Exp: exp})
	})
	if plan, err := k.RouteBatch(t.Context(), id, true, "relay"); err != nil || len(plan.Routes) != 1 {
		t.Fatal("flag off", err)
	}
}
