package kernel

import (
	"context"
	"net/http"
	"slices"
	"time"

	"quietdesk/account/wire"
)

// Only the signed account service chooses endpoints. A switch is scoped to the
// requesting viewer, leaving the primary host registration and other sessions alone.
func (k *Kernel) switchPeerLocked(uuid string) (wire.DirectoryDevice, bool) {
	peer, found := k.routeTargetLocked(uuid)
	return peer, found && k.state.Info.Features.ClientRouteSwitch && k.state.Info.Features.PlatformRelay &&
		uuid != k.state.Identity.UUID && peerStatus(peer) == "connectable" && peer.Relay != nil && peer.Relay.Online && peer.Relay.Switchable
}

func (k *Kernel) canSwitchToLocked(uuid, node string) bool {
	peer, ok := k.switchPeerLocked(uuid)
	return ok && (peer.Relay.Node == node || slices.Contains(peer.Relay.Additional, node))
}

func (k *Kernel) RelayNodes(ctx context.Context, uuid string) (wire.RelayNodesResponse, error) {
	var response wire.RelayNodesResponse
	active, err := k.activeSession()
	if err != nil {
		return response, err
	}
	k.mu.Lock()
	_, allowed := k.switchPeerLocked(uuid)
	k.mu.Unlock()
	if !allowed {
		return response, noRoute("被控端尚未支持平台中继节点切换")
	}
	if err := k.deviceRequest(ctx, active, http.MethodPost, "/relay/nodes", wire.RelayNodesRequest{Target: uuid}, &response); err != nil {
		return response, err
	}
	seen := make(map[string]bool)
	for _, option := range response.Nodes {
		if !wire.ValidRelayNodeID(option.ID) || seen[option.ID] || len(option.Name) > 512 || len(option.Region) > 512 {
			return wire.RelayNodesResponse{}, ErrInternal
		}
		seen[option.ID] = true
	}
	k.mu.Lock()
	response.Nodes = slices.DeleteFunc(response.Nodes, func(n wire.RelayNodeOption) bool { return k.relayDisabledLocked(n.ID) })
	k.mu.Unlock()
	return response, nil
}

func (k *Kernel) SwitchRelay(ctx context.Context, uuid, node string) (RoutePlan, error) {
	if !wire.ValidDeviceUUID(uuid) || !wire.ValidRelayNodeID(node) {
		return RoutePlan{}, ErrInvalid
	}
	active, err := k.activeSession()
	if err != nil {
		return RoutePlan{}, err
	}
	k.mu.Lock()
	if reason := k.relayReasonLocked(node); reason != "" {
		k.mu.Unlock()
		return RoutePlan{}, noRoute(reason)
	}
	target, allowed := k.switchPeerLocked(uuid)
	k.mu.Unlock()
	if !allowed {
		return RoutePlan{}, ErrNotFound
	}
	ctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	var response wire.RelayNodesResponse
	if err := k.deviceRequest(ctx, active, http.MethodPost, "/relay/nodes", wire.RelayNodesRequest{Target: uuid, Node: node}, &response); err != nil {
		return RoutePlan{}, err
	}
	for {
		k.mu.Lock()
		if reason := k.relayReasonLocked(node); reason != "" {
			k.mu.Unlock()
			return RoutePlan{}, noRoute(reason)
		}
		peer, ok := k.switchPeerLocked(uuid)
		current := ok && k.sessionCurrentLocked(active) && target.NID == peer.NID
		ready, changed := k.canSwitchToLocked(uuid, node), k.changed
		k.mu.Unlock()
		if !current {
			return RoutePlan{}, ErrNotFound
		}
		if ready {
			break
		}
		select {
		case <-ctx.Done():
			return RoutePlan{}, noRoute("被控端未能及时登记所选中继节点")
		case <-active.ctx.Done():
			return RoutePlan{}, ErrNotLogged
		case <-changed:
		}
	}
	ticket, err := k.viewerTicket(ctx, uuid, "", node)
	if err != nil {
		return RoutePlan{}, err
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	if !k.sessionCurrentLocked(active) || active.relayEpoch != k.relayEpoch || !k.canSwitchToLocked(uuid, node) {
		return RoutePlan{}, ErrNotFound
	}
	if reason := k.relayReasonLocked(node); reason != "" {
		return RoutePlan{}, noRoute(reason)
	}
	plan := RoutePlan{Mode: "account", Target: ExchangeTarget{UUID: uuid, NID: target.NID, Name: target.Name, Platform: target.Platform},
		Routes: []Route{{Kind: "relay", RelayRoute: &ticket.RelayRoute, UDP: ticket.UDP, SelectedNode: node}}}
	k.prepareViewerStartLocked(plan.Routes, uuid, "")
	return plan, nil
}

func (k *Kernel) canRegisterExtraLocked() bool {
	return k.switchHost && k.host.Sharing && k.directAllowedLocked() && k.platformRelay != nil &&
		k.state.Info.Features.ClientRouteSwitch && k.state.Info.Features.PlatformRelay
}

func (k *Kernel) addRelayRequestsLocked(requests []wire.RelayRegistrationRequest, now int64) {
	if !k.canRegisterExtraLocked() {
		return
	}
	if k.relayRequests == nil {
		k.relayRequests = map[string]int64{}
	}
	k.refreshLocked()
	for _, request := range requests {
		if request.ExchangeSession != "" && (!wire.ValidSessionID(request.ExchangeSession) || request.ExchangeGeneration < 1) {
			continue
		}
		if request.ExchangeGeneration < 0 || request.ExchangeGeneration > 0 && (!k.meteredHostLocked() || k.exchangeDisabledLocked(request.Node)) {
			continue
		}
		if !k.relayDisabledLocked(request.Node) && request.ExpiresAt > now && request.ExpiresAt <= now+30 && request.Node != k.platformRelay.Node &&
			!slices.Contains(k.extraRelays, request.Node) && len(k.relayRequests)+len(k.extraRelays) < wire.MaxAdditionalRelays {
			k.relayRequests[request.Node] = request.ExpiresAt
			if k.exchangeGeneration == nil {
				k.exchangeGeneration = make(map[string]int64)
			}
			k.exchangeGeneration[request.Node] = request.ExchangeGeneration
			if k.exchangeSession == nil {
				k.exchangeSession = make(map[string]string)
			}
			k.exchangeSession[request.Node] = request.ExchangeSession
		}
	}
	k.refreshLocked()
}

func (k *Kernel) ExtraHostTicket(ctx context.Context, node string) (HostRelayTicket, error) {
	return k.hostRegistrationTicket(ctx, node, false)
}

func (k *Kernel) hostRegistrationTicket(ctx context.Context, node string, sampling bool) (HostRelayTicket, error) {
	active, err := k.activeSession()
	if err != nil {
		return HostRelayTicket{}, err
	}
	k.mu.Lock()
	generation := k.exchangeGeneration[node]
	scope := k.exchangeSession[node]
	primary := sampling && k.primaryExchangeLocked(node, generation)
	allowed := (generation == 0 || k.meteredHostLocked() && !k.exchangeDisabledLocked(node)) && !k.relayDisabledLocked(node) && k.canRegisterExtraLocked() && wire.ValidRelayNodeID(node) &&
		(primary || node != k.platformRelay.Node && (k.relayRequests[node] > active.client.now().Unix() || slices.Contains(k.extraRelays, node)))
	k.mu.Unlock()
	if !allowed {
		return HostRelayTicket{}, ErrNotFound
	}
	var reply wire.RelayTicketResponse
	var maxAge int
	var boot string
	if generation > 0 {
		var result wire.ExchangeResponse
		if err := k.deviceRequest(ctx, active, http.MethodPost, "/relay/exchange", wire.ExchangeRequest{Session: scope, Operation: "host", Node: node, Generation: generation}, &result); err != nil {
			return HostRelayTicket{}, err
		}
		if result.Ticket == nil || result.Ticket.CertSHA256 == nil {
			return HostRelayTicket{}, ErrInternal
		}
		reply = *result.Ticket
		boot = result.Boot
		if result.Dispatch != nil && result.Dispatch.Valid() {
			maxAge = result.Dispatch.MaxAge
		}
	} else if err := k.deviceRequest(ctx, active, http.MethodPost, "/relay/tickets", wire.RelayTicketRequest{Kind: wire.TicketHost, Node: node}, &reply); err != nil {
		return HostRelayTicket{}, err
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	if !k.sessionCurrentLocked(active) || active.relayEpoch != k.relayEpoch || k.exchangeGeneration[node] != generation || k.exchangeSession[node] != scope || generation > 0 && k.exchangeDisabledLocked(node) || k.relayDisabledLocked(node) || !k.canRegisterExtraLocked() || reply.Node != node || (node == k.platformRelay.Node) != primary {
		return HostRelayTicket{}, ErrNotFound
	}
	claims, err := k.verifyRelayLocked(&reply.RelayRoute, wire.TicketHost, "", active.client.now())
	owner := k.state.idSettings().OwnerKey
	if err != nil || reply.Exp != claims.ExpiresAt || len(owner) != 32 {
		return HostRelayTicket{}, ErrInternal
	}
	return HostRelayTicket{RelayTicketResponse: reply, OwnerKey: slices.Clone(owner), maxAge: maxAge, boot: boot}, nil
}

func (k *Kernel) ExtraHostStatus(node string, online bool) error {
	return k.ExtraHostStatusAtEpoch(node, online, nil)
}

func (k *Kernel) ExtraHostStatusAtEpoch(node string, online bool, epoch *uint64) error {
	k.mu.Lock()
	defer k.mu.Unlock()
	if !wire.ValidRelayNodeID(node) {
		return ErrInvalid
	}
	if epoch != nil && *epoch != k.relayEpoch {
		return ErrNotFound
	}
	if online {
		if k.exchangeGeneration[node] > 0 && k.exchangeDisabledLocked(node) || k.relayDisabledLocked(node) || !k.canRegisterExtraLocked() || node == k.platformRelay.Node {
			return ErrNotFound
		}
		if !slices.Contains(k.extraRelays, node) {
			if k.relayRequests[node] <= k.client.now().Unix() || len(k.extraRelays) >= wire.MaxAdditionalRelays {
				return ErrNotFound
			}
			k.extraRelays = append(k.extraRelays, node)
			slices.Sort(k.extraRelays)
		}
		k.startHostSamplesLocked(node)
	} else {
		if !slices.Contains(k.extraRelays, node) && k.platformRelay != nil && node == k.platformRelay.Node {
			return ErrNotFound
		}
		k.stopNodeSamplesLocked(node)
		k.extraRelays = slices.DeleteFunc(k.extraRelays, func(id string) bool { return id == node })
	}
	delete(k.relayRequests, node)
	k.refreshLocked()
	k.signalPresence()
	return nil
}
