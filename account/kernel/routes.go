package kernel

import (
	"context"
	"net"
	"net/netip"
	"reflect"
	"slices"

	"quietdesk/account/wire"
)

type RoutePlan struct {
	IDSwitch  bool           `json:"idSwitch,omitempty"`
	Mode      string         `json:"mode"`
	Session   string         `json:"session,omitempty"`
	Target    ExchangeTarget `json:"target"`
	Routes    []Route        `json:"routes"`
	NextStage string         `json:"nextStage,omitempty"`
}

type Route struct {
	Traffic  *wire.TrafficQuote `json:"traffic,omitempty"`
	Owned    *OwnedRelay        `json:"owned,omitempty"`
	Exchange *ExchangeHint      `json:"exchange,omitempty"`
	Kind     string             `json:"kind"`
	Host     string             `json:"host,omitempty"`
	IP       string             `json:"ip,omitempty"`
	Port     int                `json:"port,omitempty"`
	*wire.RelayRoute
	RelayAttempt string `json:"relayAttempt,omitempty"`
	SelectedNode string `json:"selectedNode,omitempty"`
	UDP          *bool  `json:"udp,omitempty"`
}

func noRoute(message string) error { return Error{"no_route", message} }

func defaultLocalPrefixes() []netip.Prefix {
	interfaces, _ := net.Interfaces()
	var prefixes []netip.Prefix
	for _, iface := range interfaces {
		if iface.Flags&net.FlagUp == 0 || iface.Flags&(net.FlagPointToPoint|net.FlagLoopback) != 0 {
			continue
		}
		addresses, _ := iface.Addrs()
		for _, address := range addresses {
			prefix, err := netip.ParsePrefix(address.String())
			if err == nil && prefix.Bits() > 0 && prefix.Addr().IsGlobalUnicast() {
				prefixes = append(prefixes, prefix)
			}
		}
	}
	return prefixes
}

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

type routeOptions struct {
	owned        bool
	retryOf      *session
	ticketRelay  bool
	publicDirect bool
}

var errRouteChanged = noRoute("线路状态已变化，请重试")

func (k *Kernel) RouteBatchWithPublicDirect(ctx context.Context, uuid string, ticketRelay bool, stage string, publicDirect bool) (RoutePlan, error) {
	if !wire.ValidDeviceUUID(uuid) || (stage != "" && stage != "preferred" && stage != "relay") {
		return RoutePlan{}, ErrInvalid
	}
	return k.routeBatch(ctx, uuid, stage, routeOptions{ticketRelay: ticketRelay, publicDirect: publicDirect})
}

func (k *Kernel) routeBatch(ctx context.Context, uuid, stage string, options routeOptions) (RoutePlan, error) {
	if err := ctx.Err(); err != nil {
		return RoutePlan{}, err
	}
	k.mu.Lock()
	active, err := k.activeSessionLocked()
	if err != nil {
		k.mu.Unlock()
		return RoutePlan{}, err
	}
	if !k.maintenanceAllowed() {
		k.mu.Unlock()
		return RoutePlan{}, ErrNotLogged
	}
	if original := options.retryOf; original != nil && (!k.sessionCurrentLocked(*original) || original.relayEpoch != k.relayEpoch) {
		k.mu.Unlock()
		return RoutePlan{}, errRouteChanged
	}
	networkEpoch := k.networkEpoch
	target, ok := k.routeTargetLocked(uuid)
	var owned []Route
	if options.owned {
		owned = k.privateRoutesLocked(target)
	}
	useRelay, blocked := k.relayCandidateLocked(target, options.ticketRelay)
	hasExchange := len(owned) > 0 && k.exchangeAllowedLocked(active, uuid, "")
	publicDirect := options.publicDirect && k.state.Info.Features.PublicDirect && (stage == "" || stage == "preferred")
	hostStatus := k.host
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
	requestedTicket := false
	var relayQuota error
	deferRelays := stage != "" && len(result.Routes) > 0
	if !deferRelays {
		result.Routes = append(result.Routes, owned...)
	}
	if (len(owned) > 0 || useRelay || blocked != "") && deferRelays {
		result.NextStage = "relay"
	} else if stage != "" && len(owned) > 0 {
		// Do not allocate platform tickets or probe paid relays while a free
		// registration is available. A later batch rechecks the current directory.
		if useRelay || hasExchange {
			result.NextStage = "platform"
		}
	} else if useRelay {
		if err := ctx.Err(); err != nil {
			return RoutePlan{}, err
		}
		requestedTicket = true
		ticket, err := k.ViewerTicket(ctx, uuid, "")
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
		options.owned && (active.relayEpoch != k.relayEpoch || !reflect.DeepEqual(owned, k.privateRoutesLocked(current))) ||
		useRelay && (active.relayEpoch != k.relayEpoch || current.Relay == nil || !current.Relay.Online || current.Relay.Node != target.Relay.Node) {
		k.mu.Unlock()
		return RoutePlan{}, errRouteChanged
	}
	if err := ctx.Err(); err != nil {
		k.mu.Unlock()
		return RoutePlan{}, err
	}
	// A network change during interface discovery invalidates on-link checks.
	// Retry once within the same account and never reissue a ticket on a retry.
	if networkEpoch != k.networkEpoch {
		k.mu.Unlock()
		if options.retryOf != nil || requestedTicket {
			return RoutePlan{}, errRouteChanged
		}
		options.retryOf = &active
		return k.routeBatch(ctx, uuid, stage, options)
	}
	defer k.mu.Unlock()
	if useRelay && k.relayDisabledLocked(target.Relay.Node) {
		blocked = k.relayReasonLocked(target.Relay.Node)
		result.Routes = slices.DeleteFunc(result.Routes, func(r Route) bool { return r.Kind == "relay" && r.Owned == nil })
	}
	if len(result.Routes) == 0 {
		if blocked != "" {
			return RoutePlan{}, noRoute(blocked)
		}
		if relayQuota != nil {
			return RoutePlan{}, relayQuota
		}
		if stage != "relay" && stage != "platform" {
			return RoutePlan{}, noRoute("没有可用的连接线路")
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
		if err != nil || !validLAN(raw) || (!allowUnverified && !slices.ContainsFunc(prefixes, func(prefix netip.Prefix) bool { return prefix.Contains(ip) })) {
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
