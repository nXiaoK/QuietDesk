package kernel

import (
	"context"
	"net/netip"
	"slices"
	"strings"
	"time"

	"quietdesk/account/wire"
)

type RoutePlan struct {
	Mode      string         `json:"mode"`
	Session   string         `json:"session,omitempty"`
	Target    ExchangeTarget `json:"target"`
	Routes    []Route        `json:"routes"`
	NextStage string         `json:"nextStage,omitempty"`
}

type Route struct {
	Kind string `json:"kind"`
	Host string `json:"host,omitempty"`
	Line string `json:"line,omitempty"`
	IP   string `json:"ip,omitempty"`
	Port int    `json:"port,omitempty"`
	*wire.RelayRoute
	RelayAttempt string `json:"relayAttempt,omitempty"`
	SelectedNode string `json:"selectedNode,omitempty"`
	UDP          *bool  `json:"udp,omitempty"`
}

type OpenedLine struct {
	LocalPort uint16 `json:"localPort"`
}

func noRoute(message string) error { return Error{"no_route", message} }

func (k *Kernel) Routes(uuid string) (RoutePlan, error) {
	return k.RoutesWithTicket(context.Background(), uuid, false)
}

func (k *Kernel) RoutesWithTicket(ctx context.Context, uuid string, ticketRelay bool) (RoutePlan, error) {
	return k.RouteBatch(ctx, uuid, ticketRelay, "")
}

// An empty stage preserves the full plan for callers that do not request batches.
func (k *Kernel) RouteBatch(ctx context.Context, uuid string, ticketRelay bool, stage string) (RoutePlan, error) {
	return k.RouteBatchWithPublicDirect(ctx, uuid, ticketRelay, stage, false)
}

// lineReconnectWait bounds how long a connection waits for account lines that are still coming up.
var lineReconnectWait = 10 * time.Second

type pendingRelay struct {
	done       chan struct{}
	generation uint64
	relayEpoch uint64
	ticket     wire.RelayTicketResponse
	err        error
}

type routeOptions struct {
	ticketRelay  bool
	publicDirect bool
	prepared     *pendingRelay
	retryOf      *session
}

var errRouteChanged = noRoute("线路状态已变化，请重试")

func (k *Kernel) RouteBatchWithPublicDirect(ctx context.Context, uuid string, ticketRelay bool, stage string, publicDirect bool) (RoutePlan, error) {
	if !wire.ValidDeviceUUID(uuid) || (stage != "" && stage != "preferred" && stage != "lines" && stage != "relay") {
		return RoutePlan{}, ErrInvalid
	}
	options := routeOptions{ticketRelay: ticketRelay, publicDirect: publicDirect}
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	switch stage {
	case "lines":
		options.prepared = k.awaitPendingLines(ctx, uuid, ticketRelay)
	case "":
		// A caller that takes every route at once waits only when nothing direct or already connected can carry it.
		if plan, err := k.routeBatch(ctx, uuid, "preferred", routeOptions{publicDirect: publicDirect}); err != nil || len(plan.Routes) == 0 {
			options.prepared = k.awaitPendingLines(ctx, uuid, ticketRelay)
		}
	}
	if err := ctx.Err(); err != nil {
		return RoutePlan{}, err
	}
	return k.routeBatch(ctx, uuid, stage, options)
}

// awaitPendingLines gives the lines shared with the target a moment to connect. The target is online
// according to the server, so a line that is still starting or has lost its connection is rechecked at
// once and waited for, instead of being left out of the route plan.
func (k *Kernel) awaitPendingLines(ctx context.Context, uuid string, ticketRelay bool) (prepared *pendingRelay) {
	type endpoint struct {
		line string
		ip   netip.Addr
	}
	deadline := time.Now().Add(lineReconnectWait)
	prepareAt := time.Now().Add(500 * time.Millisecond)
	var available <-chan struct{}
	kicked := false
	for {
		k.mu.Lock()
		target, ok := k.routeTargetLocked(uuid)
		if !ok || peerStatus(target) != "connectable" || k.nodes == nil || k.closed || k.phase != LoggedIn || k.loggingOut || !k.maintenanceAllowed() {
			k.mu.Unlock()
			return
		}
		var ready []endpoint
		pending, broken := false, false
		for _, line := range k.state.Lines {
			if k.state.DisabledLines[line.ID] {
				continue
			}
			for _, peer := range target.Lines {
				if peer.Line != line.ID {
					continue
				}
				state, message := "", ""
				for _, view := range k.lineViews {
					if view.ID == line.ID {
						state, message = view.State, view.Message
					}
				}
				switch state {
				case "running":
					if ip, err := netip.ParseAddr(peer.IP); err == nil {
						ready = append(ready, endpoint{line.ID, ip})
					}
					if message == lineDisconnectedMessage {
						pending, broken = true, true
					}
				case "error":
					pending, broken = true, true
				case "", "starting", "needsLogin":
					pending = true
				}
				break
			}
		}
		if broken && !kicked {
			kicked = true
			k.lineNetworkChanged, k.lineRefresh = true, true
			k.invalidateLinesLocked()
			k.notifyLocked()
		}
		eligible, _ := k.relayCandidateLocked(target, ticketRelay)
		eligible = eligible &&
			uuid != k.state.Identity.UUID && target.Port > 0
		generation, relayEpoch := k.generation, k.relayEpoch
		k.mu.Unlock()
		if !pending {
			return
		}
		for _, candidate := range ready {
			if k.linePeerOnline(candidate.line, candidate.ip) {
				return
			}
		}
		wait := time.Until(deadline)
		if wait <= 0 {
			return
		}
		// Only a pending line with no usable peer merits speculative work. The
		// account request never opens a desktop circuit or submits a user secret.
		if eligible && prepared == nil && !time.Now().Before(prepareAt) {
			prepared = &pendingRelay{done: make(chan struct{}), generation: generation, relayEpoch: relayEpoch}
			available = prepared.done
			go func(p *pendingRelay) {
				p.ticket, p.err = k.ViewerTicket(ctx, uuid, "")
				close(p.done)
			}(prepared)
		}
		select {
		case <-ctx.Done():
			return
		case <-available:
			available = nil
			if eligible && prepared.err == nil && prepared.ticket.Node == target.Relay.Node {
				return
			}
		case <-time.After(min(wait, 250*time.Millisecond)):
		}
	}
}

func (k *Kernel) routeBatch(ctx context.Context, uuid, stage string, options routeOptions) (RoutePlan, error) {
	if err := ctx.Err(); err != nil {
		return RoutePlan{}, err
	}
	k.mu.Lock()
	if previous := options.retryOf; previous != nil && (!k.sessionCurrentLocked(*previous) || previous.relayEpoch != k.relayEpoch || !k.maintenanceAllowed()) {
		k.mu.Unlock()
		return RoutePlan{}, errRouteChanged
	}
	active, err := k.lineSessionLocked()
	if err != nil {
		k.mu.Unlock()
		return RoutePlan{}, err
	}
	generation := k.lineEpoch
	target, ok := k.routeTargetLocked(uuid)
	useRelay, blocked := k.relayCandidateLocked(target, options.ticketRelay)
	publicDirect := options.publicDirect && k.state.Info.Features.PublicDirect && (stage == "" || stage == "preferred")
	hostStatus := k.host
	pubNet, hasPubNet := k.effectivePublicNetworkLocked()
	localLatency := make(map[string]int, len(k.lineLatencies))
	for id, st := range k.lineLatencies {
		if st.ms > 0 {
			localLatency[id] = st.ms
		}
	}
	var local []wire.Line
	for _, line := range k.lineRoutes {
		if !k.state.DisabledLines[line.ID] {
			local = append(local, line)
		}
	}
	k.mu.Unlock()
	if uuid == active.identity.UUID {
		return RoutePlan{}, ErrInvalid
	}
	if !ok {
		return RoutePlan{}, noRoute("在我的设备中找不到对方")
	}
	switch peerStatus(target) {
	case "offline":
		return RoutePlan{}, noRoute("对方设备已离线")
	case "viewerOnly":
		return RoutePlan{}, noRoute("对方设备不支持被控")
	case "needsUpgrade":
		return RoutePlan{}, noRoute("对端需升级，可改用配对码连接。")
	case "notSharing":
		return RoutePlan{}, noRoute("对方未共享或未允许本账号设备连接")
	}
	if target.Port < 1 {
		return RoutePlan{}, noRoute("对方尚未发布共享端口")
	}
	result := RoutePlan{Mode: "account", Target: ExchangeTarget{UUID: target.UUID, NID: target.NID, Name: target.Name, Platform: target.Platform}}
	if stage == "" || stage == "preferred" {
		prefixes := hostStatus.LANPrefixes
		if prefixes == nil {
			prefixes = k.localPrefixes()
		}
		// Older mobile helpers may expose only addresses when OS interface enumeration is restricted.
		legacy := prefixes == nil && len(hostStatus.LAN) > 0
		result.Routes = lanRoutes(target.LAN, target.Port, prefixes, legacy)
		if publicDirect && target.PublicDirect != nil {
			if endpoint, valid := target.PublicDirect.Canonical(); valid {
				result.Routes = append(result.Routes, Route{Kind: "publicDirect", Host: endpoint.IP, Port: endpoint.Port})
			}
		}
	}
	tryLines := k.nodes != nil && len(local) > 0 && len(target.Lines) > 0 && stage != "relay"
	if tryLines && stage == "preferred" && len(result.Routes) > 0 {
		result.NextStage = "lines"
	} else if tryLines {
		var platformCandidates []platformCandidate
		for _, line := range local {
			if line.Kind == "platform" && hasPubNet && pubNet.Mode == wire.PublicNetworkModeFixed &&
				pubNet.FixedNodeID != "" && line.NodeID != "" && line.NodeID != pubNet.FixedNodeID {
				continue
			}
			for _, peer := range target.Lines {
				if peer.Line != line.ID {
					continue
				}
				ip, err := netip.ParseAddr(peer.IP)
				if err != nil {
					continue
				}
				if k.linePeerOnline(line.ID, ip) {
					if line.Kind == "platform" {
						platformCandidates = append(platformCandidates, platformCandidate{
							lineID:   line.ID,
							ip:       ip,
							viewerMs: localLatency[line.ID],
							hostMs:   peer.LatencyMs,
						})
					} else {
						result.Routes = append(result.Routes, Route{Kind: "line", Line: line.ID, IP: ip.String(), Port: target.Port})
					}
					break
				}
			}
		}
		if len(platformCandidates) > 1 && (!hasPubNet || pubNet.Mode != wire.PublicNetworkModeFixed) {
			pinger, _ := k.nodes.controller.(PeerPinger)
			platformCandidates = rankPlatformCandidates(ctx, pinger, platformCandidates)
		}
		for _, cand := range platformCandidates {
			result.Routes = append(result.Routes, Route{Kind: "line", Line: cand.lineID, IP: cand.ip.String(), Port: target.Port})
		}
	}
	var relayQuota error
	requestedTicket := options.prepared != nil
	// A locally disabled relay keeps its place in the stage order: lines are
	// still tried first, and the relay stage then reports why it was skipped.
	if (useRelay || blocked != "") && stage != "" && len(result.Routes) > 0 {
		if result.NextStage == "" {
			result.NextStage = "relay"
		}
	} else if useRelay {
		if err := ctx.Err(); err != nil {
			return RoutePlan{}, err
		}
		requestedTicket = true
		var ticket wire.RelayTicketResponse
		if prepared := options.prepared; prepared == nil || prepared.relayEpoch != active.relayEpoch {
			ticket, err = k.ViewerTicket(ctx, uuid, "")
		} else {
			select {
			case <-ctx.Done():
				return RoutePlan{}, ctx.Err()
			case <-prepared.done:
				if prepared.generation != active.generation {
					return RoutePlan{}, ErrNotLogged
				}
				ticket, err = prepared.ticket, prepared.err
			}
		}
		if err == nil && ticket.Node == target.Relay.Node {
			// The host may only bind DTLS after this plan has been used. Only the
			// selected node can advertise relay UDP. Older services leave it unknown.
			result.Routes = append(result.Routes, Route{Kind: "relay", RelayRoute: &ticket.RelayRoute, UDP: ticket.UDP})
		} else if serviceCode(err) == wire.CodeQuotaExceeded {
			relayQuota = err
		}
	}
	k.mu.Lock()
	current, stillListed := k.routeTargetLocked(uuid)
	if !k.sessionCurrentLocked(active) || !k.maintenanceAllowed() || k.loggingOut || k.phase != LoggedIn ||
		!stillListed || peerStatus(current) != "connectable" || current.Port != target.Port || !slices.Equal(current.LAN, target.LAN) ||
		publicDirect && (current.PublicDirect == nil) != (target.PublicDirect == nil) ||
		publicDirect && current.PublicDirect != nil && target.PublicDirect != nil && *current.PublicDirect != *target.PublicDirect ||
		useRelay && (active.relayEpoch != k.relayEpoch || current.Relay == nil || !current.Relay.Online || current.Relay.Node != target.Relay.Node) {
		k.mu.Unlock()
		return RoutePlan{}, errRouteChanged
	}
	if err := ctx.Err(); err != nil {
		k.mu.Unlock()
		return RoutePlan{}, err
	}
	if generation != k.lineEpoch || !sameDirectoryLineEndpoints(current.Lines, target.Lines) {
		k.mu.Unlock()
		// A line can finish starting while we enumerate interfaces or check peers.
		// Rebuild a read-only plan once, without repeating a ticket request or wait.
		if options.retryOf == nil && !requestedTicket {
			options.retryOf = &active
			return k.routeBatch(ctx, uuid, stage, options)
		}
		return RoutePlan{}, errRouteChanged
	}
	defer k.mu.Unlock()
	if useRelay && k.relayDisabledLocked(target.Relay.Node) {
		blocked = k.relayReasonLocked(target.Relay.Node)
		result.Routes = slices.DeleteFunc(result.Routes, func(r Route) bool { return r.Kind == "relay" })
	}
	if len(result.Routes) == 0 {
		if blocked != "" {
			if stage != "lines" && stage != "relay" {
				if detail := k.lineProblemsLocked(current); detail != "双方没有共同的可用线路" {
					blocked += "；" + detail
				}
			}
			return RoutePlan{}, noRoute(blocked)
		}
		if relayQuota != nil {
			return RoutePlan{}, relayQuota
		}
		if stage != "lines" && stage != "relay" {
			return RoutePlan{}, noRoute(k.lineProblemsLocked(current))
		}
		result.Routes = []Route{}
	}
	k.prepareViewerStartLocked(result.Routes, uuid, "")
	return result, nil
}

func lanRoutes(addresses []string, port int, prefixes []netip.Prefix, allowUnverified bool) []Route {
	var v4, v6 []Route
	for _, raw := range addresses {
		ip, err := netip.ParseAddr(raw)
		if err != nil || (!allowUnverified && !slices.ContainsFunc(prefixes, func(prefix netip.Prefix) bool { return prefix.Contains(ip) })) {
			continue
		}
		route := Route{Kind: "lan", Host: ip.String(), Port: port}
		if ip.Is4() {
			v4 = append(v4, route)
		} else {
			v6 = append(v6, route)
		}
	}
	routes := append(v4, v6...)
	return routes[:min(3, len(routes))]
}

// lineProblemsLocked says why each line shared with the target could not carry the connection.
func (k *Kernel) lineProblemsLocked(target wire.DirectoryDevice) string {
	var problems []string
	for _, line := range k.state.Lines {
		if k.state.DisabledLines[line.ID] || !slices.ContainsFunc(target.Lines, func(peer wire.DirectoryLine) bool { return peer.Line == line.ID }) {
			continue
		}
		problem := "正在启动账号线路"
		for _, view := range k.lineViews {
			if view.ID != line.ID {
				continue
			}
			if view.State == "running" && view.Message == "" {
				problem = "线路已连接，但在线路中找不到对方"
			} else if view.Message != "" {
				problem = view.Message
			}
		}
		problems = append(problems, line.Name+"："+problem)
	}
	if len(problems) == 0 {
		return "双方没有共同的可用线路"
	}
	return "没有可用线路（" + strings.Join(problems, "；") + "）"
}

func (k *Kernel) routeTargetLocked(uuid string) (wire.DirectoryDevice, bool) {
	for _, device := range k.state.Directory.Devices {
		if device.UUID == uuid {
			return device, true
		}
	}
	return wire.DirectoryDevice{}, false
}

// MatchesDialBackEndpoint checks the local account directory without opening a route or requesting a ticket.
// The caller takes uuid from the authenticated session, never from the proposed endpoint.
func (k *Kernel) MatchesDialBackEndpoint(uuid string, proposed wire.PublicDirectEndpoint) bool {
	endpoint, valid := proposed.Canonical()
	if !valid {
		return false
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	if k.closed || k.loggingOut || k.phase != LoggedIn || !k.host.Sharing || !k.directAllowedLocked() ||
		!k.state.Info.Features.PublicDirect || uuid == k.state.Identity.UUID {
		return false
	}
	peer, found := k.routeTargetLocked(uuid)
	if !found || peerStatus(peer) != "connectable" || peer.PublicDirect == nil || !slices.Contains(peer.Caps, wire.CapDialBack) {
		return false
	}
	published, valid := peer.PublicDirect.Canonical()
	return valid && published == endpoint
}

func (k *Kernel) linePeerOnline(line string, ip netip.Addr) bool {
	var online bool
	err := k.nodes.call(func(c NodeController) error {
		found, live, err := c.PeerOnline(line, ip)
		online = found && live
		return err
	})
	return err == nil && online
}

func (k *Kernel) LineOpen(line, address string, port int) (OpenedLine, error) {
	return k.LineOpenForSession(line, address, port, "")
}

func (k *Kernel) LineOpenForSession(line, address string, port int, sessionID string) (OpenedLine, error) {
	ip, err := netip.ParseAddr(address)
	if !wire.ValidLineID(line) || err != nil || ip.Zone() != "" || !ip.IsGlobalUnicast() || port < 1 || port > 65535 ||
		sessionID != "" && !wire.ValidSessionID(sessionID) {
		return OpenedLine{}, ErrInvalid
	}
	k.mu.Lock()
	active, err := k.lineSessionLocked()
	if err != nil {
		k.mu.Unlock()
		return OpenedLine{}, err
	}
	epoch := k.lineEpoch
	allowed := k.lineEndpointAllowedLocked(line, ip, port, sessionID)
	k.mu.Unlock()
	if !allowed || !k.linePeerOnline(line, ip) {
		return OpenedLine{}, noRoute("对方不在线路的可连接设备中")
	}
	var local uint16
	lease := &lineForward{line: line, session: sessionID}
	err = k.nodes.call(func(c NodeController) error {
		var err error
		local, err = c.Open(line, ip, uint16(port))
		if err != nil {
			return err
		}
		if local == 0 || k.nodes.ports[local] != nil {
			return errLine
		}
		k.nodes.ports[local] = lease
		return nil
	})
	if err != nil {
		return OpenedLine{}, errLine
	}
	k.mu.Lock()
	current := k.sessionCurrentLocked(active) && epoch == k.lineEpoch && k.lineEndpointAllowedLocked(line, ip, port, sessionID)
	k.mu.Unlock()
	if !current {
		_ = k.closeForward(local, lease)
		return OpenedLine{}, errLine
	}
	return OpenedLine{LocalPort: local}, nil
}

func (k *Kernel) lineConfiguredLocked(line string) bool {
	if k.nodes == nil || k.phase != LoggedIn || k.loggingOut || !k.maintenanceAllowed() || k.state.DisabledLines[line] {
		return false
	}
	if pubNet, ok := k.effectivePublicNetworkLocked(); ok && pubNet.Mode == wire.PublicNetworkModeFixed && pubNet.FixedNodeID != "" {
		if nodeID, isMulti := wire.PlatformInstanceID(line); isMulti && nodeID != pubNet.FixedNodeID {
			return false
		}
	}
	return slices.ContainsFunc(k.lineRoutes, func(r wire.Line) bool { return r.ID == line })
}

func (k *Kernel) lineEndpointAllowedLocked(line string, ip netip.Addr, port int, sessionID string) bool {
	if !k.lineConfiguredLocked(line) {
		return false
	}
	if sessionID != "" {
		x := k.liveIDLocked(sessionID, k.client.now().Unix())
		return x != nil && x.incoming == nil && slices.ContainsFunc(x.routes, func(route Route) bool {
			return route.Kind == "line" && route.Line == line && route.IP == ip.String() && route.Port == port
		})
	}
	for _, peer := range k.state.Directory.Devices {
		if peer.UUID != k.state.Identity.UUID && peer.Port == port && peerStatus(peer) == "connectable" {
			for _, route := range peer.Lines {
				if route.Line == line && route.IP == ip.String() {
					return true
				}
			}
		}
	}
	return false
}

func (k *Kernel) closeIDForwardsLocked(sessionID string) {
	nodes := k.nodes
	if nodes == nil {
		return
	}
	k.startLocked(func() {
		_ = nodes.call(func(c NodeController) error {
			for port, lease := range nodes.ports {
				if lease.session == sessionID {
					if err := c.Close(port); err == nil {
						delete(nodes.ports, port)
					}
				}
			}
			return nil
		})
	})
}

type ForwardPath struct {
	Path string `json:"path,omitempty"`
}

// LinePath returns only the observed path of a live forward owned by this kernel.
func (k *Kernel) LinePath(port int) (ForwardPath, error) {
	if port < 1 || port > 65535 || k.nodes == nil {
		return ForwardPath{}, ErrInvalid
	}
	k.mu.Lock()
	active, err := k.lineSessionLocked()
	k.mu.Unlock()
	if err != nil {
		return ForwardPath{}, err
	}
	local := uint16(port)
	var result ForwardPath
	err = k.nodes.call(func(controller NodeController) error {
		if k.nodes.ports[local] == nil {
			return ErrNotFound
		}
		if observer, ok := controller.(interface{ ForwardPath(uint16) (string, error) }); ok {
			var err error
			result.Path, err = observer.ForwardPath(local)
			return err
		}
		return nil
	})
	if err != nil {
		return ForwardPath{}, err
	}
	k.mu.Lock()
	current := k.sessionCurrentLocked(active) && k.phase == LoggedIn && !k.loggingOut
	k.mu.Unlock()
	if !current {
		return ForwardPath{}, ErrNotLogged
	}
	return result, nil
}

func (k *Kernel) LineClose(port int) error {
	if port < 1 || port > 65535 {
		return ErrInvalid
	}
	if k.nodes == nil {
		return nil
	}
	if err := k.closeForward(uint16(port), nil); err != nil {
		return errLine
	}
	return nil
}

func (k *Kernel) closeForward(port uint16, expected *lineForward) error {
	return k.nodes.call(func(c NodeController) error {
		current := k.nodes.ports[port]
		if current == nil || expected != nil && current != expected {
			return nil
		}
		if err := c.Close(port); err != nil {
			return err
		}
		delete(k.nodes.ports, port)
		return nil
	})
}
