package kernel

import (
	"context"
	"errors"
	"net/netip"
	"testing"

	"quietdesk/account/wire"
)

func routingFixture(t *testing.T) (*Kernel, string) {
	t.Helper()
	p := newIDPair(t)
	k, id := p.viewer, p.host.Snapshot().Device.UUID
	on := true
	k.mu.Lock()
	defer k.mu.Unlock()
	k.state.Info.Features.PlatformRelay = true
	k.state.Directory.Devices = append(k.state.Directory.Devices, wire.DirectoryDevice{
		UUID: id, NID: 987654321, Name: "LAN fixture", Platform: "macos", Online: true, Sharing: &on, AccountDirect: &on, Port: 5908, Caps: []string{"host", "qdax1"},
		LAN:          []string{"192.168.3.4", "192.168.3.6"},
		PublicDirect: &wire.PublicDirectEndpoint{IP: "93.184.216.34", Port: 15908},
		Relay:        &wire.RelayPresence{Node: "r1", Online: true},
	})
	return k, id
}

func TestRouteBatchNetworkChangeDuringInterfaceLookup(t *testing.T) {
	for _, mode := range []string{"refresh", "repeated", "cancel"} {
		t.Run(mode, func(t *testing.T) {
			k, id := routingFixture(t)
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			calls := 0
			k.mu.Lock()
			k.localPrefixes = func() []netip.Prefix {
				calls++
				if calls == 1 || mode == "repeated" {
					if err := k.NetworkChanged(); err != nil {
						t.Fatal(err)
					}
					if mode == "cancel" {
						cancel()
					}
					return []netip.Prefix{netip.MustParsePrefix("192.168.3.4/31")}
				}
				return []netip.Prefix{netip.MustParsePrefix("192.168.3.6/31")}
			}
			k.mu.Unlock()
			plan, err := k.RouteBatch(ctx, id, true, "preferred")
			switch mode {
			case "refresh":
				if err != nil || calls != 2 || len(plan.Routes) != 1 || plan.Routes[0].Host != "192.168.3.6" || plan.NextStage != "relay" {
					t.Fatalf("refreshed plan %+v, %v (%d lookups)", plan, err, calls)
				}
			case "repeated":
				if err == nil || PublicError(err).Code != "no_route" || calls != 2 || len(plan.Routes) != 0 {
					t.Fatalf("stale route escaped: %+v, %v", plan, err)
				}
			case "cancel":
				if !errors.Is(err, context.Canceled) || calls != 1 {
					t.Fatalf("cancellation ignored: %v", err)
				}
			}
		})
	}
}

func TestPublicDirectRequiresBothServerAndCallerSupport(t *testing.T) {
	k, id := routingFixture(t)
	if err := k.SetHost(HostStatus{LANPrefixes: []netip.Prefix{netip.MustParsePrefix("192.168.3.4/31")}}); err != nil {
		t.Fatal(err)
	}
	for _, server := range []bool{false, true} {
		k.mu.Lock()
		k.state.Info.Features.PublicDirect = server
		k.mu.Unlock()
		for _, client := range []bool{false, true} {
			plan, err := k.RouteBatchWithPublicDirect(t.Context(), id, true, "preferred", client)
			if err != nil || len(plan.Routes) == 0 || plan.Routes[0].Kind != "lan" || plan.NextStage != "relay" {
				t.Fatalf("wrong preferred batch: %+v %v", plan, err)
			}
			if (len(plan.Routes) == 2) != (client && server) || len(plan.Routes) > 1 && (plan.Routes[1].Kind != "publicDirect" || plan.Routes[1].Host != "93.184.216.34" || plan.Routes[1].Port != 15908) {
				t.Fatalf("unexpected direct route: %+v", plan)
			}
		}
	}
}
