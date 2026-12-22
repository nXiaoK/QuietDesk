package kernel_test

import (
	"context"
	"net/netip"
	"reflect"
	"sync/atomic"
	"testing"
	"time"

	"quietdesk/account/kernel"
	"quietdesk/account/kernel/nodetest"
	"quietdesk/account/wire"
)

type countingRouteNode struct {
	*nodetest.Controller
	lookups atomic.Int32
}

func (n *countingRouteNode) PeerOnline(line string, ip netip.Addr) (bool, bool, error) {
	n.lookups.Add(1)
	return n.Controller.PeerOnline(line, ip)
}

func TestRouteBatchNetworkChangeDuringInterfaceLookup(t *testing.T) {
	for _, mode := range []string{"refresh", "repeated", "cancel", "ticket"} {
		t.Run(mode, func(t *testing.T) {
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			var calls int
			var k *kernel.Kernel
			var f *lineFixture
			k, f = lineTestKernel(t, lineFixtureOptions{relayReady: true, localPrefixes: func() []netip.Prefix {
				calls++
				if calls == 1 || mode == "repeated" && calls == 2 {
					if err := k.NetworkChanged(); err != nil {
						t.Fatal(err)
					}
					if mode == "cancel" {
						cancel()
					}
				}
				if calls == 1 && mode == "ticket" {
					return nil
				}
				if calls == 1 {
					return []netip.Prefix{netip.MustParsePrefix("192.168.3.4/31")}
				}
				return []netip.Prefix{netip.MustParsePrefix("192.168.3.6/32")}
			}})
			waitLineCheck(t, "directory and running node", func() bool {
				return len(k.Snapshot().Devices) == 2 && lineState(k) == "running"
			})
			plan, err := k.RouteBatch(ctx, routePeer, true, "preferred")
			if mode == "refresh" {
				if err != nil || len(plan.Routes) != 1 || plan.Routes[0].Host != "192.168.3.6" ||
					plan.NextStage != "lines" || calls != 2 || f.viewerTickets.Load() != 0 {
					t.Fatalf("expected a fresh on-link route, got %d routes, %d reads, %d tickets, %v",
						len(plan.Routes), calls, f.viewerTickets.Load(), err)
				}
				return
			}
			wantCalls, wantTickets := 1, int32(0)
			if mode == "repeated" {
				wantCalls = 2
			}
			if mode == "ticket" {
				wantTickets = 1
			}
			if err == nil || len(plan.Routes) != 0 || calls != wantCalls || f.viewerTickets.Load() != wantTickets ||
				mode == "cancel" && err != context.Canceled || mode != "cancel" && kernel.PublicError(err).Code != "no_route" {
				t.Fatalf("unexpected result: %d routes, %d reads, %d tickets, %v",
					len(plan.Routes), calls, f.viewerTickets.Load(), err)
			}
		})
	}
}

func TestRouteBatchesDeferNetworkWorkUntilFallback(t *testing.T) {
	var node *countingRouteNode
	k, f := lineTestKernel(t, lineFixtureOptions{relayQuota: true, nodeController: func(c *nodetest.Controller) kernel.NodeController {
		node = &countingRouteNode{Controller: c}
		return node
	}})
	waitLineCheck(t, "directory and running node", func() bool { return len(k.Snapshot().Devices) == 2 && lineState(k) == "running" })
	node.SetPeer(netip.MustParseAddr("100.64.0.51"), true)

	direct, err := k.InitialRouteBatchByNID(t.Context(), 987654321, true, "preferred")
	if err != nil || len(direct.Routes) == 0 || direct.Routes[0].Kind != "lan" || direct.NextStage != "lines" ||
		node.lookups.Load() != 0 || f.viewerTickets.Load() != 0 {
		t.Fatalf("LAN batch %+v, error %v, lookups %d, tickets %d", direct, err, node.lookups.Load(), f.viewerTickets.Load())
	}
	lines, err := k.RouteBatch(t.Context(), direct.Target.UUID, true, direct.NextStage)
	if err != nil || len(lines.Routes) != 1 || lines.Routes[0].Kind != "line" || lines.NextStage != "relay" ||
		node.lookups.Load() != 1 || f.viewerTickets.Load() != 0 {
		t.Fatalf("line batch %+v, error %v, lookups %d, tickets %d", lines, err, node.lookups.Load(), f.viewerTickets.Load())
	}
	_, err = k.RouteBatch(t.Context(), direct.Target.UUID, true, lines.NextStage)
	if kernel.PublicError(err).Code != string(wire.CodeQuotaExceeded) || node.lookups.Load() != 1 || f.viewerTickets.Load() != 1 {
		t.Fatalf("relay fallback error %v, lookups %d, tickets %d", err, node.lookups.Load(), f.viewerTickets.Load())
	}
}

func TestPublicDirectRequiresBothServerAndCallerSupport(t *testing.T) {
	for _, server := range []bool{false, true} {
		for _, client := range []bool{false, true} {
			k, _ := lineTestKernel(t, lineFixtureOptions{publicDirect: server})
			waitLineCheck(t, "directory and running node", func() bool { return len(k.Snapshot().Devices) == 2 && lineState(k) == "running" })
			plan, err := k.RouteBatchWithPublicDirect(t.Context(), routePeer, true, "preferred", client)
			if err != nil {
				t.Fatal(err)
			}
			found := 0
			for _, route := range plan.Routes {
				if route.Kind == "publicDirect" {
					found++
					if route.Host != "93.184.216.34" || route.Port != 15908 {
						t.Fatalf("wrong direct route: %+v", route)
					}
				}
			}
			if (found == 1) != (server && client) {
				t.Fatalf("server=%t client=%t gave %d public routes", server, client, found)
			}
			byID, err := k.InitialRouteBatchByNIDWithPublicDirect(t.Context(), plan.Target.NID, true, "preferred", client)
			if err != nil || !reflect.DeepEqual(byID, plan) {
				t.Fatalf("same-account numeric ID plan = %+v, error %v, want %+v", byID, err, plan)
			}
		}
	}
}

func TestSlowLineAndRelayPreparation(t *testing.T) {
	for _, usable := range []bool{true, false} {
		k, f := lineTestKernel(t, lineFixtureOptions{relayReady: usable, relayQuota: !usable})
		waitLineCheck(t, "directory and running node", func() bool { return len(k.Snapshot().Devices) == 2 && lineState(k) == "running" })
		f.nodes.SetStatus("platform", kernel.NodeStatus{State: "Running", IP: "100.64.0.92", Problem: kernel.NodeProblemDisconnected})
		waitLineCheck(t, "line reports the lost connection", func() bool { return k.Snapshot().Lines[0].Message != "" })
		want := "relay"
		if !usable {
			want = "line"
			go func() {
				time.Sleep(900 * time.Millisecond)
				f.nodes.SetPeer(netip.MustParseAddr("100.64.0.51"), true)
			}()
		}
		start := time.Now()
		plan, err := k.RouteBatch(t.Context(), routePeer, true, "lines")
		wait := time.Since(start)
		if err != nil || len(plan.Routes) != 1 || plan.Routes[0].Kind != want || f.viewerTickets.Load() != 1 || wait < 450*time.Millisecond || wait > 3*time.Second {
			t.Fatalf("expected %s, got %d routes after %s with %d requests: %v", want, len(plan.Routes), wait, f.viewerTickets.Load(), err)
		}
		t.Logf("%s selected after %s", want, wait)
	}
}

func TestLineBatchWaitsForALineThatLostItsConnection(t *testing.T) {
	k, f := lineTestKernel(t, lineFixtureOptions{})
	waitLineCheck(t, "directory and running node", func() bool { return len(k.Snapshot().Devices) == 2 && lineState(k) == "running" })
	peer := netip.MustParseAddr("100.64.0.51")

	started := time.Now()
	plan, err := k.RouteBatch(t.Context(), routePeer, false, "lines")
	if err != nil || len(plan.Routes) != 0 || time.Since(started) > time.Second {
		t.Fatalf("healthy line without the peer: plan %+v, error %v after %v", plan, err, time.Since(started))
	}

	f.nodes.SetStatus("platform", kernel.NodeStatus{State: "Running", IP: "100.64.0.92", Problem: kernel.NodeProblemDisconnected})
	waitLineCheck(t, "line reports the lost connection", func() bool { return k.Snapshot().Lines[0].Message != "" })
	go func() {
		time.Sleep(400 * time.Millisecond)
		f.nodes.SetPeer(peer, true)
	}()
	started = time.Now()
	plan, err = k.RouteBatch(t.Context(), routePeer, false, "lines")
	if err != nil || len(plan.Routes) != 1 || plan.Routes[0].Kind != "line" || plan.Routes[0].IP != peer.String() {
		t.Fatalf("recovering line: plan %+v, error %v", plan, err)
	}
	if waited := time.Since(started); waited < 300*time.Millisecond || waited > 5*time.Second {
		t.Fatalf("waited %v for the line", waited)
	}
}

// Android and Windows viewers ask for the whole plan in one request. The published public address
// must come back at once and ahead of the lines even while the line network is down.
func TestUnstagedPlanOffersPublicDirectWhileLinesAreDown(t *testing.T) {
	k, f := lineTestKernel(t, lineFixtureOptions{publicDirect: true})
	waitLineCheck(t, "directory and running node", func() bool { return len(k.Snapshot().Devices) == 2 && lineState(k) == "running" })
	f.nodes.SetStatus("platform", kernel.NodeStatus{State: "Running", IP: "100.64.0.92", Problem: kernel.NodeProblemDisconnected})
	waitLineCheck(t, "line reports the lost connection", func() bool { return k.Snapshot().Lines[0].Message != "" })

	started := time.Now()
	plan, err := k.RouteBatchWithPublicDirect(t.Context(), routePeer, false, "", true)
	if err != nil || time.Since(started) > time.Second {
		t.Fatalf("plan %+v, error %v after %v", plan, err, time.Since(started))
	}
	public := -1
	for index, route := range plan.Routes {
		switch route.Kind {
		case "publicDirect":
			public = index
		case "line", "relay":
			if public < 0 {
				t.Fatalf("%s is ahead of the public address: %+v", route.Kind, plan.Routes)
			}
		}
	}
	if public < 0 {
		t.Fatalf("no public route: %+v", plan.Routes)
	}
}
