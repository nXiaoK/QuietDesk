package kernel

import (
	"bytes"
	"encoding/json"
	"net/netip"
	"strings"
	"testing"

	"quietdesk/account/wire"
)

func TestPrivateRelayPlan(t *testing.T) {
	k, id := routingFixture(t)
	ref := wire.OwnedRelayRef{Config: "rc_AAAAAAAAAAAAAAAAAAAAAA", Node: "rowner", Generation: 2, Boot: "AAAAAAAAAAAAAAAAAAAAAA"}
	cfg := wire.RelayConfig{ID: ref.Config, Name: "Personal", Address: "tls://relay.example.test:7443", CertSHA256: strings.Repeat("ab", 32), AccessKey: strings.Repeat("cd", 32)}
	k.mu.Lock()
	k.state.Info.Features.PublicDirect = true
	k.state.Info.Features.RelayConfigs = true
	k.state.Info.Features.OwnedRelay = true
	k.relayConfigs = []wire.RelayConfig{cfg}
	i := len(k.state.Directory.Devices) - 1
	k.state.Directory.Devices[i].OwnedRelays = []wire.OwnedRelayRef{ref}
	k.mu.Unlock()
	if err := k.SetHost(HostStatus{LANPrefixes: []netip.Prefix{netip.MustParsePrefix("192.168.3.4/31")}}); err != nil {
		t.Fatal(err)
	}
	nid := 987654321
	for _, byNumber := range []bool{false, true} {
		target := id
		var number *int
		if byNumber {
			target = ""
			number = &nid
		}
		plan, err := k.ClientRoutes(t.Context(), target, number, "preferred", true)
		if err != nil || len(plan.Routes) != 2 || plan.Routes[0].Kind != "lan" || plan.Routes[1].Kind != "publicDirect" || plan.NextStage != "relay" {
			t.Fatalf("wrong direct batch %v", err)
		}
	}
	plan, err := k.ClientRoutes(t.Context(), id, nil, "relay", false)
	if err != nil || len(plan.Routes) != 1 || plan.Routes[0].Owned == nil || plan.Routes[0].SelectedNode != ref.Node || plan.Routes[0].RelayAttempt != "" || plan.NextStage != "platform" {
		t.Fatalf("wrong private batch %v", err)
	}
	raw, err := json.Marshal(plan)
	if err != nil || bytes.Contains(raw, []byte(cfg.AccessKey)) || bytes.Contains(raw, []byte(cfg.ID)) {
		t.Fatal("private config escaped into a route")
	}
	k.mu.Lock()
	k.state.Info.Features.PlatformRelay = false
	k.mu.Unlock()
	if next, err := k.ClientRoutes(t.Context(), id, nil, "platform", false); err != nil || len(next.Routes) != 0 || next.NextStage != "" {
		t.Fatal("unexpected retry of a failed private relay")
	}
	for _, mode := range []string{"proxy", "disabled", "untrusted", "legacy", "removed"} {
		k.mu.Lock()
		k.requireOutboundProxy = mode == "proxy"
		k.state.DisabledExchangeRelays = map[string]bool{ref.Node: mode == "disabled"}
		k.state.Info.Features.OwnedRelay = mode != "legacy"
		k.relayConfigs = []wire.RelayConfig{cfg}
		if mode == "untrusted" {
			k.relayConfigs[0].CertSHA256 = ""
		}
		if mode == "removed" {
			k.relayConfigs = nil
		}
		k.mu.Unlock()
		plan, err = k.ClientRoutes(t.Context(), id, nil, "relay", false)
		if err != nil || len(plan.Routes) != 0 {
			t.Fatalf("%s accepted a private route: %v", mode, err)
		}
	}
}

func TestPrivateRelayPriority(t *testing.T) {
	routes := []Route{{Kind: "lan"}, {Kind: "publicDirect"}, {Kind: "relay", Exchange: &ExchangeHint{}}, {Kind: "relay", Exchange: &ExchangeHint{Platform: true}}, {Kind: "relay", Owned: &OwnedRelay{}}, {Kind: "relay"}}
	prioritizePrivateRoutes(routes)
	if routes[0].Kind != "lan" || routes[1].Kind != "publicDirect" || routes[2].Owned == nil || routes[3].Exchange == nil || !routes[3].Exchange.Platform || routes[4].Exchange != nil || routes[5].Exchange == nil || routes[5].Exchange.Platform {
		t.Fatal("wrong fallback priority")
	}
}
