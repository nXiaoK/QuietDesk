package kernel

import (
	"context"
	"io"
	"net/http"
	"net/url"
	"slices"
	"strconv"
	"time"

	"quietdesk/account/wire"
)

func (k *Kernel) RoutesByNID(ctx context.Context, nid int, ticketRelay bool) (RoutePlan, error) {
	return k.InitialRouteBatchByNID(ctx, nid, ticketRelay, "")
}

func (k *Kernel) InitialRouteBatchByNID(ctx context.Context, nid int, ticketRelay bool, stage string) (RoutePlan, error) {
	return k.InitialRouteBatchByNIDWithPublicDirect(ctx, nid, ticketRelay, stage, false)
}

func (k *Kernel) InitialRouteBatchByNIDWithPublicDirect(ctx context.Context, nid int, ticketRelay bool, stage string, publicDirect bool) (RoutePlan, error) {
	return k.initialByNID(ctx, nid, ticketRelay, stage, publicDirect, false)
}
func (k *Kernel) initialByNID(ctx context.Context, nid int, ticketRelay bool, stage string, publicDirect, exchange bool) (RoutePlan, error) {
	if !wire.ValidNID(nid) || (stage != "" && stage != "preferred") {
		return RoutePlan{}, ErrInvalid
	}
	active, err := k.activeSession()
	if err != nil {
		return RoutePlan{}, err
	}
	k.mu.Lock()
	if !k.sessionCurrentLocked(active) || !k.maintenanceAllowed() {
		k.mu.Unlock()
		return RoutePlan{}, ErrNotLogged
	}
	for _, peer := range k.state.Directory.Devices {
		if peer.NID == nid {
			k.mu.Unlock()
			return k.RouteBatchWithPublicDirect(ctx, peer.UUID, ticketRelay, stage, publicDirect)
		}
	}
	k.mu.Unlock()

	k.mu.Lock()
	exchange = exchange && ticketRelay && k.state.Info.Features.ExchangeRelay && !k.requireOutboundProxy
	k.mu.Unlock()
	var offer wire.SessionOffer
	if err := k.deviceRequest(ctx, active, http.MethodPost, "/sessions", wire.CreateSessionRequest{Target: nid, Exchange: exchange}, &offer); err != nil {
		k.discardIDOffer(ctx, active, offer.Session)
		return RoutePlan{}, err
	}
	if !exchange {
		offer.ExchangeTarget = ""
	}
	result, err := k.acceptIDOffer(active, offer, nid, ticketRelay)
	if err == nil && offer.ExchangeTarget != "" {
		active.exchangeSession = offer.Session
		choice, e := k.chooseForSession(ctx, active, offer.ExchangeTarget, "")
		if e == nil {
			var extra RoutePlan
			extra, e = k.prepareExchangeRoute(choice, false)
			if e == nil {
				if choice.priority() || len(result.Routes) == 0 {
					result.Routes = append(extra.Routes, result.Routes...)
				} else {
					result.Routes = append(result.Routes, extra.Routes...)
				}
			}
		}
		if ctx.Err() != nil || len(result.Routes) == 0 {
			err = noRoute("没有可用的设备 ID 中继线路")
			if ctx.Err() != nil {
				err = ctx.Err()
			}
			k.mu.Lock()
			k.retireIDLocked(offer.Session, active.client.now().Unix())
			k.mu.Unlock()
			result = RoutePlan{}
		}
	}
	if err != nil {
		k.discardIDOffer(ctx, active, offer.Session)
	}
	return result, err
}

func (k *Kernel) discardIDOffer(ctx context.Context, active session, id string) {
	if !wire.ValidSessionID(id) {
		return
	}
	cleanup, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
	defer cancel()
	_ = k.reportIDEnd(cleanup, active, id, wire.SessionFailed, 0)
}

func (k *Kernel) acceptIDOffer(active session, offer wire.SessionOffer, nid int, ticketRelay bool) (RoutePlan, error) {
	k.mu.Lock()
	defer k.mu.Unlock()
	now := active.client.now()
	if !k.sessionCurrentLocked(active) || !k.maintenanceAllowed() {
		return RoutePlan{}, ErrNotLogged
	}
	if !wire.ValidSessionID(offer.Session) || offer.Host.NID != nid || !wire.ValidDeviceName(offer.Host.Name) ||
		!wire.ValidPlatform(offer.Host.Platform) || offer.ExpiresAt <= now.Unix() || offer.ExpiresAt > now.Unix()+240 ||
		k.endedID[offer.Session] > now.Unix() || len(k.idSessions) >= maxIDSessions || k.idSessions[offer.Session] != nil {
		return RoutePlan{}, ErrInternal
	}
	if offer.ExchangeTarget != "" && (!wire.ValidDeviceUUID(offer.ExchangeTarget) || offer.ExchangeTarget == active.identity.UUID || !ticketRelay) {
		return RoutePlan{}, ErrInternal
	}
	var kinds []wire.SessionRouteKind
	var routes []Route
	for _, offered := range offer.Routes {
		kinds = append(kinds, offered.Kind)
		switch offered.Kind {
		case wire.SessionRelay:
			if offered.RelayRoute == nil {
				return RoutePlan{}, ErrInternal
			}
			route := *offered.RelayRoute
			if _, err := k.verifyRelayLocked(&route, wire.TicketViewer, offer.ExchangeTarget, now); err != nil {
				return RoutePlan{}, err
			}
			if ticketRelay && !k.relayDisabledLocked(route.Node) && active.relayEpoch == k.relayEpoch {
				routes = append(routes, Route{Kind: "relay", RelayRoute: &route, UDP: offered.UDP})
			}
		}
	}
	if !validIDRoutes(kinds) && !(len(kinds) == 0 && offer.ExchangeTarget != "") {
		return RoutePlan{}, ErrInternal
	}
	if len(routes) == 0 && offer.ExchangeTarget == "" {
		return RoutePlan{}, noRoute("本机没有可用的会话线路")
	}
	if k.idSessions == nil {
		k.idSessions = make(map[string]*idSession)
	}
	stored := slices.Clone(routes)
	for i := range stored {
		if route := stored[i].RelayRoute; route != nil {
			copy := cloneRelayRoute(*route)
			copy.Ticket = ""
			stored[i].RelayRoute = &copy
		}
	}
	id := &idSession{exchangeTarget: offer.ExchangeTarget, routes: stored, nid: nid, expires: offer.ExpiresAt}
	if offer.IDSwitch && k.state.Info.Features.ClientRouteSwitch && k.state.Info.Features.IDRelaySwitch {
		target := offer.ExchangeTarget
		if target == "" && len(stored) > 0 {
			target = stored[0].DeviceID
		}
		if !wire.ValidDeviceUUID(target) || target == active.identity.UUID {
			return RoutePlan{}, ErrInternal
		}
		id.switchTarget = ExchangeTarget{UUID: target, NID: nid, Name: "QuietDesk", Platform: offer.Host.Platform}
	}
	k.idSessions[offer.Session] = id
	k.prepareViewerStartLocked(routes, "", offer.Session)
	return RoutePlan{Mode: "code", Session: offer.Session, IDSwitch: id.switchTarget.UUID != "",
		Target: ExchangeTarget{NID: nid, Name: offer.Host.Name, Platform: offer.Host.Platform}, Routes: routes}, nil
}

func validRelayEndpoint(raw string) bool {
	if len(raw) > 512 {
		return false
	}
	u, err := url.Parse(raw)
	if err != nil || u.Scheme != "tls" || u.Hostname() == "" || u.User != nil || u.Path != "" ||
		u.RawQuery != "" || u.ForceQuery || u.Fragment != "" || u.Opaque != "" {
		return false
	}
	port, err := strconv.ParseUint(u.Port(), 10, 16)
	return err == nil && port > 0
}

func (k *Kernel) verifyRelayLocked(route *wire.RelayRoute, kind wire.TicketKind, target string, now time.Time) (wire.RelayTicket, error) {
	if !wire.ValidRelayNodeID(route.Node) || !wire.ValidDeviceUUID(route.DeviceID) ||
		!validRelayEndpoint(route.Endpoint) || len(route.Ticket) == 0 || len(route.Ticket) > 1024 {
		return wire.RelayTicket{}, ErrInternal
	}
	if route.CertSHA256 != nil {
		pin, err := normalizeFingerprint(*route.CertSHA256)
		if err != nil || pin == "" {
			return wire.RelayTicket{}, ErrInternal
		}
		route.CertSHA256 = &pin
	}
	keys, err := signingKeys(k.state.Info.TicketKeys)
	if err != nil {
		return wire.RelayTicket{}, ErrInternal
	}
	claims, err := wire.VerifyRelayTicket(route.Ticket, keys, k.state.Info.ServerID, route.Node, now)
	if err != nil || claims.Version != 1 || claims.Kind != kind || claims.DeviceUUID != k.state.Identity.UUID || claims.ExpiresAt <= now.Unix() {
		return wire.RelayTicket{}, ErrInternal
	}
	switch kind {
	case wire.TicketViewer:
		if claims.Target != route.DeviceID || target != "" && target != route.DeviceID {
			return wire.RelayTicket{}, ErrInternal
		}
	case wire.TicketHost:
		if route.DeviceID != claims.DeviceUUID {
			return wire.RelayTicket{}, ErrInternal
		}
	}
	return claims, nil
}

type HostRelayTicket struct {
	wire.RelayTicketResponse
	OwnerKey []byte `json:"ownerKey"`
	maxAge   int
	boot     string
}

func (k *Kernel) HostTicket(ctx context.Context) (HostRelayTicket, error) {
	return k.hostTicket(ctx, "", "")
}

func (k *Kernel) PreferHostRelay(ctx context.Context, current, preferred string) (HostRelayTicket, error) {
	if !wire.ValidRelayNodeID(current) || !wire.ValidRelayNodeID(preferred) || current == preferred {
		return HostRelayTicket{}, ErrInvalid
	}
	return k.hostTicket(ctx, current, preferred)
}

func (k *Kernel) hostTicket(ctx context.Context, current, preferred string) (HostRelayTicket, error) {
	active, err := k.activeSession()
	if err != nil {
		return HostRelayTicket{}, err
	}
	k.mu.Lock()
	if !k.sessionCurrentLocked(active) || !k.canSetIDLocked() || !k.host.Sharing || !k.state.Info.Features.PlatformRelay {
		k.mu.Unlock()
		return HostRelayTicket{}, ErrNotFound
	}
	if preferred != "" && k.relayDisabledLocked(preferred) {
		k.mu.Unlock()
		return HostRelayTicket{}, ErrNotFound
	}
	var avoid []string
	var hasMetered bool
	if k.state.Info.Features.ExchangeRelay && k.exchangeInventory != nil {
		for _, n := range k.exchangeInventory.Nodes {
			if n.Platform && !k.exchangeDisabledLocked(n.ID) {
				hasMetered = true
			}
		}
	}
	if k.state.Info.Features.PlatformRelayList && len(k.state.DisabledPlatformRelays) > 0 {
		if !hasMetered && len(k.platformRelays) > 0 && !slices.ContainsFunc(k.platformRelays, func(n wire.PlatformRelayNode) bool { return !k.relayDisabledLocked(n.ID) }) {
			k.mu.Unlock()
			return HostRelayTicket{}, noEnabledRelay
		}
		for id, disabled := range k.state.DisabledPlatformRelays {
			if disabled {
				avoid = append(avoid, id)
			}
		}
	}
	if k.state.Info.Features.ExchangeRelay && k.exchangeInventory != nil {
		for _, n := range k.exchangeInventory.Nodes {
			if n.Platform && k.state.DisabledExchangeRelays[n.ID] && !slices.Contains(avoid, n.ID) && len(avoid) < wire.MaxPlatformRelays {
				avoid = append(avoid, n.ID)
			}
		}
	}
	slices.Sort(avoid)
	next := k.state.idSettings()
	if len(next.OwnerKey) != 32 {
		next.OwnerKey = make([]byte, 32)
		if _, err := io.ReadFull(k.random, next.OwnerKey); err != nil {
			k.mu.Unlock()
			return HostRelayTicket{}, ErrInternal
		}
		if err := k.setIDLocked(next); err != nil {
			k.mu.Unlock()
			return HostRelayTicket{}, err
		}
	}
	old := k.hostRelayTicket
	now := active.client.wallClock.Now()
	reselect := old != nil && k.platformRelay == nil && !k.hostRetryAt.IsZero() && !now.Before(k.hostRetryAt)
	if preferred != "" {
		if old == nil || old.Node != current || old.Alternative == nil || old.Alternative.Node != preferred ||
			!now.Before(k.hostChoiceUntil) || !k.state.Info.Features.RelayReselect || k.platformRelay != nil || !k.hostRetryAt.IsZero() {
			k.mu.Unlock()
			return HostRelayTicket{}, ErrNotFound
		}
		k.hostChoiceUntil = time.Time{}
	} else if old != nil && !k.relayDisabledLocked(old.Node) && (old.ExchangeGeneration == 0 || !k.exchangeDisabledLocked(old.Node)) && !reselect && old.Exp-active.client.now().Unix() >= int64((12*time.Hour)/time.Second) {
		copy := *old
		copy.Alternative = nil
		copy.RelayRoute = cloneRelayRoute(copy.RelayRoute)
		result := HostRelayTicket{RelayTicketResponse: copy, OwnerKey: slices.Clone(next.OwnerKey)}
		k.mu.Unlock()
		return result, nil
	}
	request := wire.RelayTicketRequest{Kind: wire.TicketHost, AvoidNode: current, AvoidNodes: avoid}
	if reselect {
		// Reserve the next retry before releasing the lock. Both the native
		// registration and the route watcher may ask for a ticket concurrently.
		k.hostRetryDelay = min(5*time.Minute, max(time.Minute, k.hostRetryDelay*2))
		k.hostRetryAt = now.Add(k.hostRetryDelay)
		if k.state.Info.Features.RelayReselect {
			request.AvoidNode = old.Node
		}
	}
	k.mu.Unlock()
	var reply wire.RelayTicketResponse
	if err := k.deviceRequest(ctx, active, http.MethodPost, "/relay/tickets", request, &reply); err != nil {
		if len(avoid) > 0 && serviceCode(err) == wire.CodeRelayUnavailable {
			return HostRelayTicket{}, noEnabledRelay
		}
		return HostRelayTicket{}, err
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	if reply.ExchangeGeneration < 0 {
		return HostRelayTicket{}, ErrInternal
	}
	if k.relayDisabledLocked(reply.Node) || reply.ExchangeGeneration > 0 && k.exchangeDisabledLocked(reply.Node) {
		return HostRelayTicket{}, noEnabledRelay
	}
	if !k.sessionCurrentLocked(active) || !k.host.Sharing || !k.state.Info.Features.PlatformRelay ||
		k.relayEpoch != active.relayEpoch || k.hostRelayTicket != old || reselect && (k.platformRelay != nil || k.hostRetryAt.IsZero()) {
		return HostRelayTicket{}, ErrNotFound
	}
	claims, err := k.verifyRelayLocked(&reply.RelayRoute, wire.TicketHost, "", active.client.now())
	if err != nil || reply.Exp != claims.ExpiresAt {
		return HostRelayTicket{}, ErrInternal
	}
	if preferred != "" && (reply.Node != preferred || reply.Endpoint != old.Alternative.Endpoint || k.platformRelay != nil || !k.hostRetryAt.IsZero()) {
		return HostRelayTicket{}, ErrNotFound
	}
	if k.platformRelay != nil && k.platformRelay.Node != reply.Node {
		k.stopNodeSamplesLocked(k.platformRelay.Node)
		k.platformRelay = nil
		k.refreshLocked()
		k.signalPresence()
	}
	stored := reply
	stored.RelayRoute = cloneRelayRoute(reply.RelayRoute)
	if alt := reply.Alternative; old == nil && k.state.Info.Features.RelayReselect && alt != nil && !k.relayDisabledLocked(alt.Node) && wire.ValidRelayNodeID(alt.Node) &&
		alt.Node != reply.Node && alt.Endpoint != reply.Endpoint && validRelayEndpoint(alt.Endpoint) {
		copy := *alt
		stored.Alternative = &copy
		k.hostChoiceUntil = active.client.wallClock.Now().Add(5 * time.Second)
	} else {
		stored.Alternative = nil
		reply.Alternative = nil
	}
	k.hostRelayTicket = &stored
	return HostRelayTicket{RelayTicketResponse: reply, OwnerKey: slices.Clone(next.OwnerKey)}, nil
}

func (k *Kernel) ViewerTicket(ctx context.Context, uuid, sessionID string) (wire.RelayTicketResponse, error) {
	return k.viewerTicket(ctx, uuid, sessionID, "")
}

func (k *Kernel) viewerTicket(ctx context.Context, uuid, sessionID, node string) (wire.RelayTicketResponse, error) {
	return k.requestViewerTicket(ctx, uuid, sessionID, node, nil)
}

func (k *Kernel) requestViewerTicket(ctx context.Context, uuid, sessionID, node string, traffic *wire.TrafficGrant) (wire.RelayTicketResponse, error) {
	if (uuid == "") == (sessionID == "") || uuid != "" && !wire.ValidDeviceUUID(uuid) ||
		sessionID != "" && !wire.ValidSessionID(sessionID) {
		return wire.RelayTicketResponse{}, ErrInvalid
	}
	active, err := k.activeSession()
	if err != nil {
		return wire.RelayTicketResponse{}, err
	}
	var expected *wire.RelayRoute
	var sessionOffer *idSession
	k.mu.Lock()
	checkNode := node
	if checkNode == "" && uuid != "" && k.state.Info.Features.PlatformRelayList && len(k.state.DisabledPlatformRelays) > 0 {
		if target, ok := k.routeTargetLocked(uuid); ok && target.Relay != nil && target.Relay.Online {
			checkNode = target.Relay.Node
		}
	}
	if reason := k.relayReasonLocked(checkNode); reason != "" {
		k.mu.Unlock()
		return wire.RelayTicketResponse{}, noRoute(reason)
	}
	if !k.sessionCurrentLocked(active) || !k.state.Info.Features.PlatformRelay ||
		node != "" && (!wire.ValidRelayNodeID(node) || sessionID == "" && !k.canSwitchToLocked(uuid, node)) {
		k.mu.Unlock()
		return wire.RelayTicketResponse{}, ErrNotFound
	}
	if sessionID != "" {
		sessionOffer = k.liveIDLocked(sessionID, active.client.now().Unix())
		if sessionOffer != nil && sessionOffer.incoming == nil {
			for _, route := range sessionOffer.routes {
				if route.Kind == "relay" && route.SelectedNode == node {
					expected = route.RelayRoute
					break
				}
			}
		}
		if expected != nil && k.relayDisabledLocked(expected.Node) {
			reason := k.relayReasonLocked(expected.Node)
			k.mu.Unlock()
			return wire.RelayTicketResponse{}, noRoute(reason)
		}
		if expected == nil || node != "" && !k.idSwitchCurrentLocked(active, sessionID, expected.DeviceID, sessionOffer) {
			k.mu.Unlock()
			return wire.RelayTicketResponse{}, ErrNotFound
		}
	}
	k.mu.Unlock()
	var reply wire.RelayTicketResponse
	if err := k.deviceRequest(ctx, active, http.MethodPost, "/relay/tickets", wire.RelayTicketRequest{
		Kind: wire.TicketViewer, Target: uuid, Session: sessionID, Node: node, Traffic: traffic, Switch: sessionID != "" && node != "",
	}, &reply); err != nil {
		return wire.RelayTicketResponse{}, err
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	if !k.sessionCurrentLocked(active) || k.relayEpoch != active.relayEpoch || sessionID != "" && k.liveIDLocked(sessionID, active.client.now().Unix()) != sessionOffer {
		return wire.RelayTicketResponse{}, ErrNotFound
	}
	if reason := k.relayReasonLocked(reply.Node); reason != "" {
		return wire.RelayTicketResponse{}, noRoute(reason)
	}
	claims, err := k.verifyRelayLocked(&reply.RelayRoute, wire.TicketViewer, uuid, active.client.now())
	if err != nil || reply.Exp != claims.ExpiresAt {
		return wire.RelayTicketResponse{}, ErrInternal
	}
	if node != "" && (reply.Node != node || sessionID == "" && !k.canSwitchToLocked(uuid, node) ||
		sessionID != "" && !k.idSwitchCurrentLocked(active, sessionID, reply.DeviceID, sessionOffer)) {
		return wire.RelayTicketResponse{}, ErrNotFound
	}
	if expected != nil && (reply.Node != expected.Node || reply.DeviceID != expected.DeviceID ||
		reply.Endpoint != expected.Endpoint || pinValue(reply.CertSHA256) != pinValue(expected.CertSHA256)) {
		return wire.RelayTicketResponse{}, noRoute("中继线路已变化，请重新申请")
	}
	return reply, nil
}

func pinValue(pin *string) string {
	if pin == nil {
		return ""
	}
	return *pin
}

func cloneRelayRoute(route wire.RelayRoute) wire.RelayRoute {
	if route.CertSHA256 != nil {
		pin := *route.CertSHA256
		route.CertSHA256 = &pin
	}
	return route
}

func (k *Kernel) RelayHostStatus(node string, online bool) error {
	return k.RelayHostRegistrationStatus(node, online, false)
}

func (k *Kernel) RelayHostRegistrationStatus(node string, online, switchable bool) error {
	return k.RelayHostStatusAtEpoch(node, online, switchable, nil)
}

func (k *Kernel) RelayHostStatusAtEpoch(node string, online, switchable bool, epoch *uint64) error {
	return k.RelayHostCapabilitiesAtEpoch(node, online, switchable, false, epoch)
}

func (k *Kernel) RelayHostCapabilitiesAtEpoch(node string, online, switchable, exchange bool, epoch *uint64) error {
	return k.RelayHostHandoffAtEpoch(node, online, switchable, exchange, false, epoch)
}

func (k *Kernel) RelayHostHandoffAtEpoch(node string, online, switchable, exchange, idSwitch bool, epoch *uint64) error {
	if !wire.ValidRelayNodeID(node) {
		return ErrInvalid
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	if !k.canSetIDLocked() {
		return ErrNotLogged
	}
	if epoch != nil && *epoch != k.relayEpoch {
		return ErrNotFound
	}
	if online {
		if k.relayDisabledLocked(node) || !k.state.Info.Features.PlatformRelay || !k.host.Sharing || k.hostRelayTicket == nil || k.hostRelayTicket.Node != node ||
			k.hostRelayTicket.ExchangeGeneration > 0 && k.exchangeDisabledLocked(node) ||
			k.hostRelayTicket.Exp <= k.client.now().Unix() {
			return ErrNotFound
		}
		k.platformRelay = &wire.RelayPresence{Node: node, Online: true, Exchange: exchange && switchable, IDSwitch: idSwitch && switchable}
		k.switchHost = switchable
		// A metered primary already has a native registration. Refresh its
		// measurements without requesting a second socket on the same node.
		gen := k.hostRelayTicket.ExchangeGeneration
		if gen != k.exchangeGeneration[node] || !k.meteredHostLocked() {
			k.stopNodeSamplesLocked(node)
		}
		if gen > 0 && k.meteredHostLocked() && !k.exchangeDisabledLocked(node) {
			if k.exchangeGeneration == nil {
				k.exchangeGeneration = make(map[string]int64)
			}
			k.exchangeGeneration[node] = gen
			k.startHostSamplesLocked(node)
		}
		k.hostChoiceUntil = time.Time{}
		k.hostRetryAt, k.hostRetryDelay = time.Time{}, 0
	} else if k.host.Sharing && k.hostRelayTicket != nil && k.hostRelayTicket.Node == node {
		k.stopNodeSamplesLocked(node)
		k.platformRelay = nil
		// Give transport resume and the node's 30-second retention window priority.
		if k.hostRetryAt.IsZero() {
			k.hostRetryAt = k.client.wallClock.Now().Add(35 * time.Second)
		}
	} else {
		return nil
	}
	k.refreshLocked()
	k.signalPresence()
	return nil
}
