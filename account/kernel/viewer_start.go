package kernel

import (
	"context"
	"crypto/rand"
	"time"

	"quietdesk/account/wire"
)

// A single route plan can fund its metadata request, mux handshake and first
// account exchange. Every subsequent circuit gets its own policy check and budget.
type viewerStart struct {
	uuid, session string
	selectedNode  string
	route         wire.RelayRoute
	reuseUntil    time.Time
	used          map[string]bool
	refresh       *viewerRefresh
}

type viewerRefresh struct {
	done chan struct{}
	err  error
}

func (k *Kernel) prepareViewerStartLocked(routes []Route, uuid, session string) {
	for i, r := range routes {
		if r.Kind != "relay" || r.Owned != nil || r.RelayRoute == nil || len(k.viewerStarts) >= 64 {
			continue
		}
		if k.viewerStarts == nil {
			k.viewerStarts = make(map[string]*viewerStart)
		}
		id := rand.Text()
		routes[i].RelayAttempt = id
		k.viewerStarts[id] = &viewerStart{uuid: uuid, session: session, selectedNode: r.SelectedNode, route: cloneRelayRoute(*r.RelayRoute),
			reuseUntil: time.Now().Add(5 * time.Second), used: make(map[string]bool)}
		// Also discard unselected plans. This handle is local to the current login.
		time.AfterFunc(30*time.Second, func() {
			k.mu.Lock()
			delete(k.viewerStarts, id)
			k.mu.Unlock()
		})
	}
}

func (k *Kernel) ViewerStartupTicket(ctx context.Context, uuid, sessionID, id, purpose string) (wire.RelayTicketResponse, error) {
	return k.ViewerSelectedTicket(ctx, uuid, sessionID, id, purpose, "")
}

func (k *Kernel) ViewerSelectedTicket(ctx context.Context, uuid, sessionID, id, purpose, node string) (wire.RelayTicketResponse, error) {
	if node != "" && (sessionID != "" && uuid != "" || !wire.ValidRelayNodeID(node)) {
		return wire.RelayTicketResponse{}, ErrInvalid
	}
	if id == "" && purpose == "" && node != "" {
		return k.viewerTicket(ctx, uuid, sessionID, node)
	}
	if len(id) < 16 || len(id) > 64 || (purpose != "info" && purpose != "mux" && purpose != "connect") {
		return wire.RelayTicketResponse{}, ErrInvalid
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	start := k.viewerStarts[id]
	if start != nil && (start.uuid != uuid || start.session != sessionID || start.selectedNode != node) {
		return wire.RelayTicketResponse{}, ErrInvalid
	}
	refreshed := false
	for {
		if err := ctx.Err(); err != nil {
			return wire.RelayTicketResponse{}, err
		}
		if start != nil && k.relayDisabledLocked(start.route.Node) {
			return wire.RelayTicketResponse{}, noRoute(k.relayReasonLocked(start.route.Node))
		}
		if start == nil || start.used[purpose] {
			// Expired plans and later circuits always go back to the account service.
			k.mu.Unlock()
			reply, err := k.viewerTicket(ctx, uuid, sessionID, node)
			k.mu.Lock()
			return reply, err
		}
		active, err := k.activeSessionLocked()
		if err != nil || k.viewerStarts[id] != start || !k.state.Info.Features.PlatformRelay {
			return wire.RelayTicketResponse{}, ErrNotFound
		}
		now := active.client.now()
		if sessionID != "" {
			offer := k.liveIDLocked(sessionID, now.Unix())
			if offer == nil || offer.incoming != nil || offer.active != (node != "") ||
				node != "" && !k.idSwitchCurrentLocked(active, sessionID, start.route.DeviceID, offer) {
				return wire.RelayTicketResponse{}, ErrNotFound
			}
		} else if target, ok := k.routeTargetLocked(uuid); !ok || peerStatus(target) != "connectable" ||
			target.Relay == nil || !target.Relay.Online || node == "" && target.Relay.Node != start.route.Node ||
			node != "" && !k.canSwitchToLocked(uuid, node) {
			delete(k.viewerStarts, id)
			return wire.RelayTicketResponse{}, noRoute("中继线路已变化，请重新申请")
		}
		if flight := start.refresh; flight != nil {
			k.mu.Unlock()
			select {
			case <-ctx.Done():
			case <-flight.done:
			}
			k.mu.Lock()
			if flight.err != nil {
				return wire.RelayTicketResponse{}, flight.err
			}
			refreshed = true
			continue
		}
		route := cloneRelayRoute(start.route)
		claims, verifyErr := k.verifyRelayLocked(&route, wire.TicketViewer, uuid, now)
		if time.Now().Before(start.reuseUntil) && verifyErr == nil && claims.ExpiresAt > now.Unix()+5 {
			start.used[purpose] = true
			if start.used["connect"] && start.used["mux"] {
				delete(k.viewerStarts, id)
			}
			return wire.RelayTicketResponse{RelayRoute: route, Exp: claims.ExpiresAt}, nil
		}
		if refreshed {
			delete(k.viewerStarts, id)
			return wire.RelayTicketResponse{}, ErrNotFound
		}
		refreshed = true
		flight := &viewerRefresh{done: make(chan struct{})}
		start.refresh = flight
		k.mu.Unlock()
		fresh, err := k.viewerTicket(ctx, uuid, sessionID, node)
		k.mu.Lock()
		if err == nil && (fresh.Node != route.Node || fresh.DeviceID != route.DeviceID || fresh.Endpoint != route.Endpoint ||
			pinValue(fresh.CertSHA256) != pinValue(route.CertSHA256) || fresh.Exp <= active.client.now().Unix()+5) {
			err = noRoute("中继线路已变化或票据即将过期，请重新申请")
		}
		flight.err, start.refresh = err, nil
		close(flight.done)
		if err != nil {
			delete(k.viewerStarts, id)
			return wire.RelayTicketResponse{}, err
		}
		start.route = cloneRelayRoute(fresh.RelayRoute)
		start.reuseUntil = time.Now().Add(5 * time.Second)
	}
}
