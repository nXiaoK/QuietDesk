package kernel

import (
	"context"
	"net/http"
	"slices"
	"strings"
	"time"

	"quietdesk/account/wire"
)

func (k *Kernel) idSwitchCurrentLocked(active session, id, uuid string, x *idSession) bool {
	f := k.state.Info.Features
	return x != nil && x.incoming == nil && x.active && x.route == wire.SessionRelay && x.switchTarget.UUID == uuid &&
		uuid != "" && k.sessionCurrentLocked(active) && k.relayEpoch == active.relayEpoch && k.phase == LoggedIn && !k.loggingOut &&
		f.IDConnect && f.PlatformRelay && f.ClientRouteSwitch && f.IDRelaySwitch && k.liveIDLocked(id, active.client.now().Unix()) == x
}

func (k *Kernel) idSwitchSession(id, uuid string) (session, *idSession, error) {
	if !wire.ValidSessionID(id) || !wire.ValidDeviceUUID(uuid) {
		return session{}, nil, ErrInvalid
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	active, err := k.activeSessionLocked()
	if err != nil {
		return session{}, nil, err
	}
	x := k.idSessions[id]
	if !k.idSwitchCurrentLocked(active, id, uuid, x) {
		return session{}, nil, ErrNotFound
	}
	active.exchangeSession = id
	return active, x, nil
}

// Never request another account's directory. Both catalogs are scoped to the
// authenticated host, and only opaque display metadata reaches the picker.
func (k *Kernel) IDRelayNodes(ctx context.Context, id, uuid string, withExchange bool) (relayChoices, error) {
	active, x, err := k.idSwitchSession(id, uuid)
	if err != nil {
		return relayChoices{}, err
	}
	var plain wire.RelayNodesResponse
	if err := k.deviceRequest(ctx, active, http.MethodPost, "/relay/nodes", wire.RelayNodesRequest{Session: id, Target: uuid}, &plain); err != nil {
		return relayChoices{}, err
	}
	var shared wire.ExchangeResponse
	if withExchange && x.exchangeTarget == uuid {
		shared, err = k.exchangeDirectory(ctx, active, uuid)
		if err != nil && (len(plain.Nodes) == 0 || ctx.Err() != nil) {
			return relayChoices{}, err
		}
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	if !k.idSwitchCurrentLocked(active, id, uuid, x) {
		return relayChoices{}, ErrNotFound
	}
	plain.Nodes = slices.DeleteFunc(plain.Nodes, func(n wire.RelayNodeOption) bool {
		return !wire.ValidRelayNodeID(n.ID) || k.relayDisabledLocked(n.ID)
	})
	if len(plain.Nodes) > wire.MaxPlatformRelays {
		plain.Nodes = plain.Nodes[:wire.MaxPlatformRelays]
	}
	out, _ := viewerChoices(plain, shared)
	for i, option := range out.Nodes {
		out.Nodes[i].Name, out.Nodes[i].Region = "Relay "+strings.ToUpper(option.ID), ""
	}
	return out, nil
}

func (k *Kernel) SwitchIDRelay(ctx context.Context, id, uuid, node string, shared bool) (RoutePlan, error) {
	if !wire.ValidRelayNodeID(node) {
		return RoutePlan{}, ErrInvalid
	}
	active, x, err := k.idSwitchSession(id, uuid)
	if err != nil {
		return RoutePlan{}, err
	}
	ctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	request := wire.RelayHandoffRequest{Session: id, Node: node}
	var plan RoutePlan
	if shared {
		choice, err := k.chooseForSession(ctx, active, uuid, node)
		if err != nil {
			return RoutePlan{}, err
		}
		if choice.Candidate.Node != node {
			return RoutePlan{}, errRouteChanged
		}
		request.Generation, request.Boot = choice.Candidate.Generation, choice.Candidate.Boot
		choice.Candidate.Name = "Relay " + strings.ToUpper(node)
		plan, err = k.prepareExchangeRoute(choice, true)
		if err != nil {
			return RoutePlan{}, err
		}
	} else {
		ticket, err := k.prepareIDManaged(ctx, active, x, id, uuid, node)
		if err != nil {
			return RoutePlan{}, err
		}
		plan = RoutePlan{Mode: "code", Session: id, Routes: []Route{{Kind: "relay", SelectedNode: node, RelayRoute: &ticket.RelayRoute, UDP: ticket.UDP}}}
	}
	var result wire.RelayHandoffResponse
	err = k.deviceRequest(ctx, active, http.MethodPost, "/relay/handoff", request, &result)
	k.mu.Lock()
	defer k.mu.Unlock()
	if err != nil || !result.OK || result.Node != node || ctx.Err() != nil || !k.idSwitchCurrentLocked(active, id, uuid, x) ||
		k.relayDisabledLocked(node) || shared && !k.exchangeAllowedLocked(active, uuid, node) {
		if shared {
			delete(k.exchangeStarts, plan.Routes[0].RelayAttempt)
		}
		if err != nil {
			return RoutePlan{}, err
		}
		return RoutePlan{}, errRouteChanged
	}
	plan.Target, plan.IDSwitch = x.switchTarget, true
	if !shared {
		// Preserve the initial route and verify the endpoint on every
		// subsequent circuit or ticket renewal for this selection.
		stored := plan.Routes[0]
		route := cloneRelayRoute(*stored.RelayRoute)
		route.Ticket = ""
		stored.RelayRoute = &route
		x.routes = slices.DeleteFunc(x.routes, func(r Route) bool { return r.SelectedNode == node })
		if len(x.routes) > wire.MaxPlatformRelays {
			x.routes = slices.Delete(x.routes, 1, 2)
		}
		x.routes = append(x.routes, stored)
		k.prepareViewerStartLocked(plan.Routes, "", id)
	}
	return plan, nil
}

// ID sessions have no remote directory subscription. Request registration
// once, then poll the single requested ID without sending duplicate events.
func (k *Kernel) prepareIDManaged(ctx context.Context, active session, x *idSession, id, uuid, node string) (wire.RelayTicketResponse, error) {
	var ticket wire.RelayTicketResponse
	req := wire.RelayNodesRequest{Session: id, Target: uuid, Node: node}
	for delay := 150 * time.Millisecond; ; delay = min(time.Second, delay*2) {
		k.mu.Lock()
		ok := k.idSwitchCurrentLocked(active, id, uuid, x) && !k.relayDisabledLocked(node)
		k.mu.Unlock()
		if !ok {
			return ticket, ErrNotFound
		}
		var reply wire.RelayNodesResponse
		if err := k.deviceRequest(ctx, active, http.MethodPost, "/relay/nodes", req, &reply); err != nil {
			return ticket, err
		}
		if reply.Registered {
			break
		}
		req.Check = true
		select {
		case <-ctx.Done():
			return ticket, ctx.Err()
		case <-active.ctx.Done():
			return ticket, ErrNotLogged
		case <-time.After(delay):
		}
	}
	if err := k.deviceRequest(ctx, active, http.MethodPost, "/relay/tickets", wire.RelayTicketRequest{
		Kind: wire.TicketViewer, Session: id, Node: node, Switch: true,
	}, &ticket); err != nil {
		return ticket, err
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	claims, err := k.verifyRelayLocked(&ticket.RelayRoute, wire.TicketViewer, uuid, active.client.now())
	if err != nil || claims.ExpiresAt != ticket.Exp || ticket.Node != node || !k.idSwitchCurrentLocked(active, id, uuid, x) {
		return wire.RelayTicketResponse{}, errRouteChanged
	}
	return ticket, nil
}

// Called only by a host losing the transport of an authenticated desktop.
// The service binds the one-use result to the original viewer and both epochs.
func (k *Kernel) ClaimIDHandoff(ctx context.Context, id, viewer string) (wire.RelayHandoffResponse, error) {
	var none wire.RelayHandoffResponse
	if !wire.ValidSessionID(id) || viewer != "" && !wire.ValidDeviceUUID(viewer) {
		return none, ErrInvalid
	}
	active, err := k.activeSession()
	if err != nil {
		return none, err
	}
	k.mu.Lock()
	x := k.idSessions[id]
	valid := func() bool {
		return x != nil && x.incoming != nil && x.authorized && x.active && x.route == wire.SessionRelay &&
			(viewer == "" || x.incoming.Viewer.UUID == viewer) && k.sessionCurrentLocked(active) && k.relayEpoch == active.relayEpoch &&
			k.liveIDLocked(id, active.client.now().Unix()) == x && k.canRegisterExtraLocked() && k.platformRelay.IDSwitch && k.state.Info.Features.IDRelaySwitch &&
			k.codeConnectionAllowedLocked(k.state.idSettings())
	}
	if !valid() {
		k.mu.Unlock()
		return none, nil
	}
	req := wire.RelayHandoffRequest{Session: id, Viewer: x.incoming.Viewer.UUID}
	k.mu.Unlock()
	var out wire.RelayHandoffResponse
	if err = k.deviceRequest(ctx, active, http.MethodPost, "/relay/handoff", req, &out); err != nil {
		return none, err
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	if !valid() || !out.OK || !wire.ValidRelayNodeID(out.Node) || !k.usingRelayLocked(out.Node) || k.exchangeDisabledLocked(out.Node) {
		return none, nil
	}
	return out, nil
}
