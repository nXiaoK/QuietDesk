package kernel

import (
	"encoding/json"
	"net/http"
	"strings"
	"testing"
	"time"

	"quietdesk/account/wire"
)

func TestExchangeMeasuredRanking(t *testing.T) {
	p := newIDPair(t)
	k := p.viewer
	target := p.host.Snapshot().Device.UUID
	on := true
	k.mu.Lock()
	k.state.Info.Features = wire.ServerFeatures{PlatformRelay: true, ClientRouteSwitch: true, ExchangeRelay: true}
	relay := &wire.RelayPresence{Node: "ra", Online: true, Switchable: true, Exchange: true, Additional: []string{"rb", "rc"}}
	k.state.Directory.Devices = []wire.DirectoryDevice{{UUID: target, Online: true, Sharing: &on, AccountDirect: &on, Port: 5908, Caps: []string{"host", "qdax1"}, Relay: relay}}
	k.mu.Unlock()
	now := time.Now()
	active, err := k.activeSession()
	if err != nil {
		t.Fatal(err)
	}
	fast := wire.ExchangeSample{RTT: 20000}
	slow := wire.ExchangeSample{RTT: 600000}
	near := wire.ExchangeSample{RTT: 21000}
	policy := wire.ExchangeDispatch{RTT: 100, MaxAge: 20}
	a := wire.ExchangeCandidate{Node: "rb", Generation: 1, Boot: "a", HostSample: &fast, Dispatch: &policy}
	b := wire.ExchangeCandidate{Node: "rc", Generation: 2, Boot: "b", HostSample: &near, Dispatch: &policy, Platform: true}
	probes := map[string]viewerMeasurement{"rb": {a, now, fast}, "rc": {b, now, fast}}
	previous := recentRelay{}
	pick := func(want string) {
		t.Helper()
		choice, ok := k.rankExchange(active, target, wire.ExchangeResponse{Candidates: []wire.ExchangeCandidate{a, b}}, probes, previous, now)
		if ok != (want != "") || choice.Candidate.Node != want {
			t.Fatalf("got %s want %s", choice.Candidate.Node, want)
		}
	}
	pick("rc") // close enough to conserve credit
	batch, ok := k.rankExchange(active, target, wire.ExchangeResponse{Candidates: []wire.ExchangeCandidate{a, b}}, probes, previous, now)
	if !ok || len(batch.backups) != 1 || batch.backups[0].Candidate.Node != "rb" {
		t.Fatal("missing failover path")
	}
	a.Favorite = true
	pick("rb")
	a.Degraded, a.PreferredRegion = true, true
	previous = recentRelay{"rb", "a", 1, now}
	pick("rc") // aggregate health overrides both preferences and recent-route stickiness
	a.Degraded, a.PreferredRegion = false, false
	previous = recentRelay{}
	loaded := fast
	loaded.Load = 970
	a.HostSample = &loaded
	pick("rc")
	a.HostSample = &fast
	a.Favorite = false
	b.HostSample = &slow
	pick("rb")
	previous = recentRelay{"rc", "b", 2, now}
	pick("rc")
	previous.at = now.Add(-10 * time.Second)
	pick("rb")
	a.HostSampleAge = 21
	pick("rc")
	b.Generation++
	pick("")
	a.HostSampleAge = 0
	pick("rb")
	k.mu.Lock()
	k.state.DisabledPlatformRelays = map[string]bool{"rb": true}
	k.mu.Unlock()
	pick("")
	k.mu.Lock()
	k.state.DisabledPlatformRelays = nil
	relay.Exchange = false
	k.mu.Unlock()
	pick("")
	relay.Exchange = true
	k.mu.Lock()
	k.relayEpoch++
	k.mu.Unlock()
	pick("")
	list := []wire.ExchangeCandidate{a, b, {Node: "rd", Boot: "d"}, {Node: "re", Boot: "e"}}
	if len(shortlist(list, "", previous, now)) != 3 || len(shortlist(list, "re", previous, now)) != 1 || len(shortlist(list, "runknown", previous, now)) != 0 {
		t.Fatal("unbounded host preparation")
	}
}

func TestExchangeSelection(t *testing.T) {
	now := time.Now()
	a := PathSample{At: now, RTT: .2, Loss: .4}
	b := PathSample{At: now, RTT: .8, Loss: .1}
	samples := map[string]ExchangeQuality{"ra": {a, a}, "rb": {a, b}}
	nodes := []wire.ExchangeCandidate{{Node: "ra"}, {Node: "rb"}, {Node: "rc"}}
	for i, expected := range []string{"ra", "rb"} {
		weights := [4]float64{}
		weights[i] = 1
		got, ok := SelectExchange(nodes, samples, weights, now.Add(-time.Minute), now)
		if !ok || got.Node != expected {
			t.Fatal(got)
		}
	}
	if _, ok := SelectExchange(nodes, samples, [4]float64{1}, now.Add(time.Hour), now.Add(time.Hour)); ok {
		t.Fatal("stale")
	}
}
func TestExchangeViewerMeter(t *testing.T) {
	p := newIDPair(t)
	k := p.viewer
	target := p.host.Snapshot().Device.UUID
	on := true
	k.mu.Lock()
	k.state.Info.Features = wire.ServerFeatures{PlatformRelay: true, PlatformRelayList: true, ClientRouteSwitch: true, ExchangeRelay: true}
	k.state.Info.TicketKeys = []wire.SigningKey{{KID: "key1", Pub: wire.EncodeB64U(p.f.public)}}
	k.state.Directory.Devices = []wire.DirectoryDevice{{UUID: target, Name: "host", Online: true, Sharing: &on, AccountDirect: &on, Port: 5908, Caps: []string{"host", "qdax1"}, Relay: &wire.RelayPresence{Node: "ra", Online: true, Switchable: true, Exchange: true, Additional: []string{"rb"}}}}
	viewer := k.state.Identity.UUID
	k.mu.Unlock()
	node := wire.ExchangeCandidate{Node: "rb", Generation: 1, Pin: strings.Repeat("12", 32), Endpoint: "tls://relay.example.test:443"}
	receipt := make(chan wire.ExchangeReceipt, 1)
	idFixtureHTTP(t, k, func(w http.ResponseWriter, r *http.Request) {
		if strings.HasSuffix(r.URL.Path, "/receipts/device") {
			var body wire.ExchangeReceipt
			if json.NewDecoder(r.Body).Decode(&body) != nil {
				t.Error("receipt")
			}
			receipt <- body
			jsonReply(w, 200, wire.OKResponse{OK: true})
			return
		}
		var req wire.ExchangeRequest
		if json.NewDecoder(r.Body).Decode(&req) != nil {
			t.Error("request")
		}
		if req.Operation == "list" {
			jsonReply(w, 200, wire.ExchangeResponse{Candidates: []wire.ExchangeCandidate{node}})
			return
		}
		exp := p.f.clock.Now().Unix() + 60
		token, err := wire.SignRelayTicket(wire.RelayTicket{Version: 2, KID: "key1", Issuer: fixtureIssuer, Kind: wire.TicketViewer, Node: "rb", DeviceUUID: viewer, Target: target, ExpiresAt: exp, Generation: 1, Ceiling: 110, Boot: req.Request, Lease: req.Request}, p.f.private)
		if err != nil {
			t.Error(err)
		}
		jsonReply(w, 200, wire.ExchangeResponse{Ticket: &wire.RelayTicketResponse{RelayRoute: wire.RelayRoute{Node: "rb", Endpoint: node.Endpoint, CertSHA256: &node.Pin, DeviceID: target, Ticket: token}, Exp: exp}})
	})
	nodes, err := k.ExchangeCandidates(t.Context(), target)
	if err != nil || len(nodes) != 1 {
		t.Fatal(nodes, err)
	}
	s, err := k.OpenExchange(t.Context(), target, nodes[0])
	if err != nil {
		t.Fatal(err)
	}
	full := func(n int) (int, error) { return n, nil }
	limit, finish, err := s.Reserve(40, false, false, [16]byte{}, 0)
	if err != nil || limit != 40 || s.Close() == nil {
		t.Fatal("in-flight")
	}
	if finish(30) != nil || finish(30) == nil {
		t.Fatal("duplicate completion")
	}
	if _, err = s.Transfer(81, false, true, [16]byte{}, 1, full); err == nil {
		t.Fatal("oversized datagram")
	}
	if n, err := s.Transfer(100, true, false, [16]byte{}, 0, full); err != nil || n != 80 {
		t.Fatal(n, err)
	}
	if err = s.Close(); err != nil {
		t.Fatal(err)
	}
	select {
	case r := <-receipt:
		if r.TCPUp != 30 || r.TCPDown != 80 || !r.Final {
			t.Fatal(r)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("receipt timeout")
	}
}

func TestExchangeDispatch(t *testing.T) {
	now := time.Now()
	p := wire.ExchangeDispatch{RTT: 100, MaxAge: 60}
	nodes := []wire.ExchangeCandidate{{Node: "ra", Dispatch: &p}, {Node: "rb", Dispatch: &p}}
	a := PathSample{At: now, RTT: 0, Loss: .05}
	b := PathSample{At: now, RTT: .9, Loss: .1}
	c := PathSample{At: now, RTT: .5, Loss: .6}
	samples := map[string]ExchangeQuality{"ra": {a, b}, "rb": {c, c}}
	pick := func(want string) {
		t.Helper()
		node, ok := SelectExchange(nodes, samples, [4]float64{0, 1}, now.Add(-time.Hour), now)
		if ok != (want != "") || node.Node != want {
			t.Fatalf("got %s want %s", node.Node, want)
		}
	}
	pick("rb") // the worse end is faster, even though average latency is higher
	p.RTT, p.Loss = 0, 100
	pick("ra")
	a.At = now.Add(-61 * time.Second)
	samples["ra"] = ExchangeQuality{a, b}
	pick("rb")
	p.Loss = 99
	pick("")
	p.Loss = 100
	nodes[0].Dispatch = nil
	pick("")
	nodes[1].Dispatch = nil
	pick("ra") // no extension, preserve the client window and weights
}

func TestManualChoicesSeparateCostsFromRegionsAndKeepOnlyPublicNames(t *testing.T) {
	plain := wire.RelayNodesResponse{Nodes: []wire.RelayNodeOption{{ID: "ra", Name: "Platform", Region: "Tokyo"}}}
	directory := wire.ExchangeResponse{Available: 9007199254740993, Candidates: []wire.ExchangeCandidate{
		{Node: "ra", Boot: "duplicate"}, {Node: "rb", Boot: "private", Name: "quota", Platform: true},
		{Node: "rc", Boot: "private", Name: "regional", Region: "东京", PreferredRegion: true},
		{Node: "rd", Boot: "private", Name: "saved", Region: "bad\nregion", Favorite: true, Endpoint: "not-public", Pin: "not-public"},
		{Node: "re", Boot: "private", Name: "mine", Owned: true},
		{Node: "rf", Name: "offline"},
	}}
	menu, added := viewerChoices(plain, directory)
	n := menu.Nodes
	if !added || len(n) != 5 || n[0].ID != "re" || n[0].Billing != "owned" || n[0].Available != nil ||
		!n[1].Favorite || n[1].Billing != "mutual" || n[1].Available == nil || *n[1].Available != directory.Available ||
		n[0].Region != "" || n[1].Region != "" || n[2].Region != "东京" || !n[2].PreferredRegion || n[3].Region != "Tokyo" || n[4].Billing != "platform" || n[4].Available != nil {
		t.Fatal("cost or ranking changed", menu)
	}
	raw, err := json.Marshal(menu)
	if err != nil || strings.Contains(string(raw), "private") || strings.Contains(string(raw), "not-public") ||
		!strings.Contains(string(raw), `"available":"9007199254740993"`) {
		t.Fatal("private data or invalid balance", err, string(raw))
	}
}
