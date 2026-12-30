package kernel

import (
	"maps"
	"net/http"
	"slices"
	"strings"
	"time"
	"unicode"

	"quietdesk/account/wire"
)

func copyInventory(src *wire.ExchangeInventory) *wire.ExchangeInventory {
	if src == nil {
		return nil
	}
	out := *src
	out.Nodes = slices.Clone(src.Nodes)
	return &out
}

func validInventory(d *wire.ExchangeInventory) bool {
	// Native snapshots decode nodes as a non-null array. Do not let one
	// incomplete optional response invalidate the entire login and directory.
	if d == nil || d.Nodes == nil || d.Available < 0 || d.Held < 0 || d.Updated <= 0 || len(d.Group) > 128 || strings.ContainsFunc(d.Group, unicode.IsControl) || len(d.Nodes) > wire.MaxPlatformRelays {
		return false
	}
	seen := make(map[string]bool)
	for _, n := range d.Nodes {
		if !wire.ValidRelayNodeID(n.ID) || !wire.ValidRelayConfigName(n.Name) || seen[n.ID] || n.Disabled {
			return false
		}
		seen[n.ID] = true
	}
	return true
}

// Display only. Never consult a cached inventory to authorize an opening,
// a fallback or a renewal. Clear it on refresh failure or loss of capability.
func (k *Kernel) watchExchangeInventory(active session) {
	for active.ctx.Err() == nil {
		k.mu.Lock()
		if !k.sessionCurrentLocked(active) {
			k.mu.Unlock()
			return
		}
		if k.inventoryChanged == nil {
			k.inventoryChanged = make(chan struct{})
		}
		changed := k.inventoryChanged
		enabled := k.state.Info.Features.ExchangeRelay
		k.mu.Unlock()

		// Unsupported servers have no polling timer. A capability change wakes
		// this worker immediately and invalidates even an in-flight reply.
		var refresh <-chan time.Time
		if enabled {
			var reply wire.ExchangeResponse
			if err := k.deviceRequest(active.ctx, active, http.MethodPost, "/relay/exchange", wire.ExchangeRequest{Operation: "inventory"}, &reply); err != nil || !validInventory(reply.Inventory) {
				reply.Inventory = nil
			}
			k.mu.Lock()
			if !k.sessionCurrentLocked(active) {
				k.mu.Unlock()
				return
			}
			if changed == k.inventoryChanged && k.state.Info.Features.ExchangeRelay {
				if k.exchangeInventory != nil || reply.Inventory != nil {
					k.exchangeInventory = reply.Inventory
					k.refreshLocked()
				}
				refresh = k.clock.After(time.Minute)
			}
			k.mu.Unlock()
		}
		select {
		case <-active.ctx.Done():
			return
		case <-changed:
		case <-refresh:
		}
	}
}

func (k *Kernel) exchangeDisabledLocked(id string) bool {
	return k.state.DisabledExchangeRelays[id] || k.state.DisabledPlatformRelays[id]
}

func (k *Kernel) SetExchangeRelayEnabled(node string, enabled bool) error {
	return k.SetExchangeRelayEnabledForLogin(node, enabled, nil)
}

func (k *Kernel) SetExchangeRelayEnabledForLogin(node string, enabled bool, scope *LoginScope) error {
	if !wire.ValidRelayNodeID(node) {
		return ErrInvalid
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	if _, err := k.scopedSessionLocked(scope); err != nil {
		return err
	}
	if !k.state.Info.Features.ExchangeRelay || k.exchangeInventory == nil ||
		!slices.ContainsFunc(k.exchangeInventory.Nodes, func(n wire.ExchangeInventoryNode) bool { return n.ID == node }) {
		return ErrNotFound
	}
	if enabled == !k.state.DisabledExchangeRelays[node] {
		return nil
	}
	next := k.state
	next.DisabledExchangeRelays = maps.Clone(next.DisabledExchangeRelays)
	if next.DisabledExchangeRelays == nil {
		next.DisabledExchangeRelays = map[string]bool{}
	}
	if enabled {
		delete(next.DisabledExchangeRelays, node)
	} else {
		next.DisabledExchangeRelays[node] = true
	}
	if err := k.storeLocked(next); err != nil {
		return err
	}
	if !enabled {
		for id, item := range k.exchangeStarts {
			if item.choice.Candidate.Node == node {
				delete(k.exchangeStarts, id)
			}
		}
		if k.exchangeGeneration[node] > 0 {
			delete(k.relayRequests, node)
			if k.usingRelayLocked(node) {
				k.relayEpoch++
				k.clearPlatformRelayLocked()
				k.signalPresence()
			}
		}
	}
	k.refreshLocked()
	return nil
}
