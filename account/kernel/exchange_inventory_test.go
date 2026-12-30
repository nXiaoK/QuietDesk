package kernel

import (
	"encoding/json"
	"net/http"
	"sync/atomic"
	"testing"
	"time"

	"quietdesk/account/wire"
)

func TestExchangeDeviceExclusions(t *testing.T) {
	p := newIDPair(t)
	k := p.viewer
	k.mu.Lock()
	k.state.Info.Features = wire.ServerFeatures{PlatformRelayList: true, ExchangeRelay: true}
	k.platformRelays = []wire.PlatformRelayNode{{ID: "ra"}}
	k.exchangeInventory = &wire.ExchangeInventory{Updated: 1, Nodes: []wire.ExchangeInventoryNode{{ID: "rb", Name: "Shared"}}}
	k.exchangeStarts = map[string]exchangeStart{"temporary": {choice: ExchangeChoice{Candidate: wire.ExchangeCandidate{Node: "rb"}}}}
	k.mu.Unlock()
	if k.SetExchangeRelayEnabled("ra", false) == nil || k.SetExchangeRelayEnabled("rb", false) != nil {
		t.Fatal("wrong local inventory")
	}
	if err := k.SetPlatformRelayEnabled("ra", false); err != nil {
		t.Fatal(err)
	}
	v := k.Snapshot()
	if v.ExchangeInventory == nil || !v.ExchangeInventory.Nodes[0].Disabled || v.PlatformRelays[0].Enabled {
		t.Fatal("lost independent exclusion")
	}
	v.ExchangeInventory.Nodes[0].Disabled = false
	if !k.Snapshot().ExchangeInventory.Nodes[0].Disabled {
		t.Fatal("caller mutated inventory")
	}
	k.mu.Lock()
	noHandle := len(k.exchangeStarts) == 0
	cleared := k.state.signedOut()
	k.mu.Unlock()
	if !noHandle || cleared.DisabledExchangeRelays != nil {
		t.Fatal("handle or settings survived an identity change")
	}
	if k.SetExchangeRelayEnabled("rb", true) != nil || k.Snapshot().ExchangeInventory.Nodes[0].Disabled || k.Snapshot().PlatformRelays[0].Enabled {
		t.Fatal("changed ordinary platform relay")
	}
}

func TestExchangeInventoryFollowsCapabilityChanges(t *testing.T) {
	f := newKernelFixture(t)
	var calls atomic.Int32
	slow, fresh := make(chan struct{}), make(chan struct{})
	f.mu.Lock()
	f.override = func(w http.ResponseWriter, r *http.Request, _ wire.DeviceRegistration) bool {
		if r.URL.Path != wire.APIPrefix+"/relay/exchange" {
			return false
		}
		var request wire.ExchangeRequest
		if json.NewDecoder(r.Body).Decode(&request) != nil || request.Operation != "inventory" {
			t.Error("unexpected inventory operation")
			w.WriteHeader(http.StatusBadRequest)
			return true
		}
		call := calls.Add(1)
		var gate chan struct{}
		switch call {
		case 2:
			gate = slow
		case 3:
			gate = fresh
		case 4:
			fixtureFailure(w, wire.CodeUnavailable)
			return true
		}
		if gate != nil {
			select {
			case <-r.Context().Done():
				return true
			case <-gate:
			}
		}
		jsonReply(w, http.StatusOK, wire.ExchangeResponse{Inventory: &wire.ExchangeInventory{
			Updated: f.clock.Now().Unix(), Available: int64(call), Nodes: []wire.ExchangeInventoryNode{},
		}})
		return true
	}
	f.mu.Unlock()
	k, _ := f.open(t)
	fixtureLogin(t, f, k, 1)
	set := func(enabled bool) {
		t.Helper()
		k.mu.Lock()
		defer k.mu.Unlock()
		next := k.state
		next.Info.Features.PlatformRelay = true
		next.Info.Features.ClientRouteSwitch = true
		next.Info.Features.ExchangeRelay = enabled
		if err := k.storeLocked(next); err != nil {
			t.Fatal(err)
		}
	}
	waitFor(t, func() bool { return f.clock.waiting(12*time.Hour) && f.clock.waiting(time.Second) })
	if calls.Load() != 0 || f.clock.waiting(time.Minute) {
		t.Fatal("scheduled inventory polling on a service without sharing")
	}
	set(true)
	waitFor(t, func() bool {
		list := k.Snapshot().ExchangeInventory
		return list != nil && list.Available == 1 && f.clock.waiting(time.Minute)
	})
	f.clock.advance(time.Minute)
	waitFor(t, func() bool { return calls.Load() == 2 })
	set(false)
	set(true)
	if k.Snapshot().ExchangeInventory != nil {
		t.Fatal("cached inventory visible after authorization changed")
	}
	close(slow)
	waitFor(t, func() bool { return calls.Load() == 3 })
	if k.Snapshot().ExchangeInventory != nil {
		t.Fatal("accepted response from an obsolete capability window")
	}
	close(fresh)
	waitFor(t, func() bool {
		list := k.Snapshot().ExchangeInventory
		return list != nil && list.Available == 3
	})
	f.clock.advance(time.Minute)
	waitFor(t, func() bool {
		state := k.Snapshot()
		return calls.Load() == 4 && state.Phase == LoggedIn && state.ExchangeInventory == nil
	})
	f.clock.advance(time.Minute)
	waitFor(t, func() bool {
		list := k.Snapshot().ExchangeInventory
		return list != nil && list.Available == 5
	})
}

func TestExchangeInventoryBounds(t *testing.T) {
	empty := &wire.ExchangeInventory{Updated: 1, Nodes: []wire.ExchangeInventoryNode{}}
	if !validInventory(empty) || copyInventory(empty).Nodes == nil {
		t.Fatal("an empty list must remain a JSON array")
	}
	if validInventory(&wire.ExchangeInventory{Updated: 1}) {
		t.Fatal("a missing or null list breaks native account state decoding")
	}
	value := &wire.ExchangeInventory{Updated: 1, Nodes: []wire.ExchangeInventoryNode{{ID: "ra", Name: "A"}}}
	if !validInventory(value) {
		t.Fatal("good inventory")
	}
	value.Nodes[0].Disabled = true
	if validInventory(value) {
		t.Fatal("remote exclusion")
	}
	value.Nodes[0].Disabled = false
	value.Nodes = append(value.Nodes, value.Nodes[0])
	if validInventory(value) {
		t.Fatal("duplicate node")
	}
}
