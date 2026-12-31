package kernel

import (
	"context"
	"crypto/rand"
	"slices"
	"time"

	"quietdesk/account/wire"
)

// A route never carries an exchange data credential. The short local handle
// is single-use and scoped to this login, target, boot and relay generation.
type ExchangeHint struct {
	Session      string `json:"session,omitempty"`
	Platform     bool   `json:"platform"`
	QualityFirst bool   `json:"qualityFirst"`
	Manual       bool   `json:"manual"`
	Available    int64  `json:"available,string"`
	ViewerRTT    int64  `json:"viewerRTT"`
	HostRTT      int64  `json:"hostRTT"`
	Name         string `json:"name"`
}
type exchangeStart struct {
	choice ExchangeChoice
	until  time.Time
	manual bool
}

func (k *Kernel) ExchangeRoute(ctx context.Context, uuid, selected string) (RoutePlan, error) {
	c, err := k.ChooseExchange(ctx, uuid, selected)
	if err != nil {
		return RoutePlan{}, noRoute("没有可用的共享节点，请核对双方权限、节点状态和流量余额")
	}
	return k.prepareExchangeRoute(c, selected != "")
}

func (k *Kernel) prepareExchangeRoute(c ExchangeChoice, manual bool) (RoutePlan, error) {
	backups := c.backups
	c.backups = nil
	result, err := k.prepareSingleRoute(c, manual)
	if err != nil || manual {
		return result, err
	}
	for _, other := range backups {
		next, e := k.prepareSingleRoute(other, false)
		if e == nil && next.Session == result.Session && next.Target.UUID == result.Target.UUID && next.Target.NID == result.Target.NID {
			result.Routes = append(result.Routes, next.Routes...)
		}
	}
	return result, nil
}

func (k *Kernel) prepareSingleRoute(c ExchangeChoice, manual bool) (RoutePlan, error) {
	k.mu.Lock()
	defer k.mu.Unlock()
	n := c.Candidate
	peer, ok := k.switchPeerLocked(c.target)
	if (!ok && c.active.exchangeSession == "") || !k.exchangeAllowedLocked(c.active, c.target, n.Node) || !k.exchangeReadyLocked(c.active, c.target, n.Node) || n.HostSample == nil {
		return RoutePlan{}, errRouteChanged
	}
	if n.Owned {
		r := Route{Kind: "relay", SelectedNode: n.Node, Owned: &OwnedRelay{Generation: n.Generation, Boot: n.Boot},
			RelayRoute: &wire.RelayRoute{Node: n.Node, DeviceID: c.target, Endpoint: n.Endpoint, CertSHA256: &n.Pin}}
		if c.active.exchangeSession != "" {
			offer := k.idSessions[c.active.exchangeSession]
			return RoutePlan{Mode: "code", Session: c.active.exchangeSession, Target: ExchangeTarget{NID: offer.nid}, Routes: []Route{r}}, nil
		}
		return RoutePlan{Mode: "account", Target: ExchangeTarget{UUID: peer.UUID, NID: peer.NID, Name: peer.Name, Platform: peer.Platform}, Routes: []Route{r}}, nil
	}
	now := time.Now()
	if k.exchangeStarts == nil {
		k.exchangeStarts = make(map[string]exchangeStart)
	}
	for id, s := range k.exchangeStarts {
		if !s.until.After(now) {
			delete(k.exchangeStarts, id)
		}
	}
	if len(k.exchangeStarts) >= 64 {
		return RoutePlan{}, noRoute("待建立的共享线路过多，请稍后重试")
	}
	age := int64(30)
	if n.Dispatch != nil {
		age = int64(n.Dispatch.MaxAge)
	}
	handle := rand.Text()
	k.exchangeStarts[handle] = exchangeStart{c, now.Add(time.Duration(min(30, max(1, age-n.HostSampleAge))) * time.Second), manual}
	hint := &ExchangeHint{Session: c.active.exchangeSession, Platform: n.Platform, QualityFirst: c.QualityFirst, Manual: manual, Available: c.Available, ViewerRTT: c.Viewer.RTT, HostRTT: n.HostSample.RTT, Name: n.Name}
	r := Route{Kind: "relay", RelayAttempt: handle, SelectedNode: n.Node, Exchange: hint, RelayRoute: &wire.RelayRoute{
		Node: n.Node, DeviceID: c.target, Endpoint: n.Endpoint, CertSHA256: &n.Pin,
	}}
	if c.active.exchangeSession != "" {
		offer := k.idSessions[c.active.exchangeSession]
		return RoutePlan{Mode: "code", Session: c.active.exchangeSession, Target: ExchangeTarget{NID: offer.nid}, Routes: []Route{r}}, nil
	}
	return RoutePlan{Mode: "account", Target: ExchangeTarget{UUID: peer.UUID, NID: peer.NID, Name: peer.Name, Platform: peer.Platform}, Routes: []Route{r}}, nil
}

// StartExchangeRoute consumes the handle even on failure. Recheck the current
// authorization and preference before using an earlier recommendation.
func (k *Kernel) StartExchangeRoute(ctx context.Context, target, node, handle string) (*ExchangeTunnel, error) {
	return k.StartScopedExchange(ctx, target, node, handle, "")
}
func (k *Kernel) StartScopedExchange(ctx context.Context, target, node, handle, scope string) (*ExchangeTunnel, error) {
	return k.StartApprovedExchange(ctx, target, node, handle, scope, nil)
}

func (k *Kernel) StartApprovedExchange(ctx context.Context, target, node, handle, scope string, grant *wire.TrafficGrant) (*ExchangeTunnel, error) {
	k.mu.Lock()
	start, ok := k.exchangeStarts[handle]
	delete(k.exchangeStarts, handle)
	k.mu.Unlock()
	c := start.choice
	if !ok || c.active.exchangeSession != scope || !time.Now().Before(start.until) || c.target != target || node != c.Candidate.Node {
		return nil, errRouteChanged
	}
	if (c.active.tool == nil) != (grant == nil) {
		return nil, ErrInvalid
	}
	if grant != nil {
		if scope != "" || *c.active.tool != grant.TrafficRequest {
			return nil, ErrInvalid
		}
		hub, e := k.RelayHub(ctx, wire.RelayHubRequest{Action: "read"})
		if e != nil {
			return nil, e
		}
		if !grant.Allows(target, node, c.Candidate.Platform, hub.Preferences) {
			return nil, Error{"traffic_denied", "流量授权已变化，请重新确认"}
		}
		approved := *grant
		c.active.traffic = &approved
	}
	directory, err := k.exchangeDirectory(ctx, c.active, target)
	if err != nil {
		return nil, err
	}
	if !start.manual && directory.QualityFirst != c.QualityFirst {
		return nil, errRouteChanged
	}
	if !slices.ContainsFunc(directory.Candidates, func(n wire.ExchangeCandidate) bool {
		old := c.Candidate
		return n.Node == old.Node && n.Generation == old.Generation && n.Boot == old.Boot && n.Pin == old.Pin && n.Endpoint == old.Endpoint && n.Platform == old.Platform
	}) {
		return nil, errRouteChanged
	}
	return k.StartExchangeTunnel(ctx, c)
}

// These optional fields are local helper output. Never copy the directory
// candidate itself into the UI. Its endpoint, pin, boot and owner stay private.
type relayChoice struct {
	wire.RelayNodeOption
	Billing         string `json:"billing,omitempty"`
	Available       *int64 `json:"available,omitempty,string"`
	Favorite        bool   `json:"favorite,omitempty"`
	PreferredRegion bool   `json:"preferredRegion,omitempty"`
}
type relayChoices struct {
	Nodes []relayChoice `json:"nodes"`
}

func viewerChoices(ordinary wire.RelayNodesResponse, directory wire.ExchangeResponse) (relayChoices, bool) {
	reply := relayChoices{Nodes: make([]relayChoice, 0, len(ordinary.Nodes)+len(directory.Candidates))}
	known := map[string]bool{}
	for _, n := range ordinary.Nodes {
		if n.Exchange || known[n.ID] {
			continue
		}
		known[n.ID] = true
		reply.Nodes = append(reply.Nodes, relayChoice{RelayNodeOption: n})
	}
	initial := len(reply.Nodes)
	for _, n := range directory.Candidates {
		if n.Boot == "" || known[n.Node] {
			continue
		}
		known[n.Node] = true
		// Region is optional presentation data and never a billing label.
		region := n.Region
		if !wire.ValidRelayConfigName(region) {
			region = ""
		}
		option := relayChoice{RelayNodeOption: wire.RelayNodeOption{ID: n.Node, Name: n.Name, Region: region, Exchange: true},
			Favorite: n.Favorite, PreferredRegion: n.PreferredRegion}
		switch {
		case n.Owned:
			option.Billing = "owned"
		case n.Platform:
			option.Billing = "platform"
		default:
			option.Billing = "mutual"
			option.Available = &directory.Available
		}
		reply.Nodes = append(reply.Nodes, option)
	}
	rank := func(n relayChoice) int {
		switch {
		case n.Billing == "owned":
			return 0
		case n.Favorite:
			return 1
		case n.PreferredRegion:
			return 2
		default:
			return 3
		}
	}
	slices.SortStableFunc(reply.Nodes, func(a, b relayChoice) int { return rank(a) - rank(b) })
	return reply, len(reply.Nodes) > initial
}

func (k *Kernel) RelayNodesWithExchange(ctx context.Context, uuid string) (relayChoices, error) {
	plain, ordinary := k.RelayNodes(ctx, uuid)
	active, err := k.activeSession()
	var directory wire.ExchangeResponse
	if err == nil {
		directory, _ = k.exchangeDirectory(ctx, active, uuid)
	}
	reply, added := viewerChoices(plain, directory)
	if added {
		return reply, nil
	}
	return reply, ordinary
}

// ClientRoutes is opt-in and used only by interactive account connections.
// Only callers explicitly requesting exchange routes negotiate paid ID offers.
func (k *Kernel) ClientRoutes(ctx context.Context, uuid string, nid *int, stage string, publicDirect bool) (RoutePlan, error) {
	if stage == "exchange" {
		if nid != nil {
			return RoutePlan{}, ErrInvalid
		}
		return k.ExchangeRoute(ctx, uuid, "")
	}
	var plan RoutePlan
	var original error
	if nid != nil {
		// Remember a directory match for a quota/no-route result. A failed ID
		// offer must never be retried as an account relay on another device.
		if uuid != "" {
			return RoutePlan{}, ErrInvalid
		}
		k.mu.Lock()
		for _, peer := range k.state.Directory.Devices {
			if peer.NID == *nid {
				uuid = peer.UUID
				break
			}
		}
		k.mu.Unlock()
		plan, original = k.initialByNID(ctx, *nid, true, stage, publicDirect, true)
		if original == nil && plan.Mode == "account" {
			uuid = plan.Target.UUID
		}
	} else {
		if !wire.ValidDeviceUUID(uuid) || (stage != "" && stage != "preferred" && stage != "relay" && stage != "platform") {
			return RoutePlan{}, ErrInvalid
		}
		plan, original = k.routeBatch(ctx, uuid, stage, routeOptions{ticketRelay: true, publicDirect: publicDirect, owned: stage != "platform"})
	}
	if original != nil && PublicError(original).Code != "no_route" && serviceCode(original) != wire.CodeQuotaExceeded {
		return plan, original
	}
	if original == nil && (plan.Mode != "account" || plan.Session != "" || plan.NextStage != "") {
		return plan, original
	}
	if uuid == "" || ctx.Err() != nil {
		return plan, original
	}
	active, err := k.activeSession()
	if err != nil {
		return plan, original
	}
	active.skipOwned = stage == "platform" || slices.ContainsFunc(plan.Routes, func(r Route) bool { return r.Owned != nil })
	if active.skipOwned && stage != "" && stage != "platform" {
		return plan, original
	}
	probe, stop := context.WithTimeout(ctx, 1500*time.Millisecond)
	directory, err := k.exchangeDirectory(probe, active, uuid)
	stop()
	if err != nil || len(directory.Candidates) == 0 {
		return plan, original
	}
	// Preferred batches keep useful free routes intact. Cold hosts
	// aren't asked to register until the next stage is actually reached.
	hasPreferred := slices.ContainsFunc(directory.Candidates, func(n wire.ExchangeCandidate) bool { return n.Owned || n.Favorite || n.PreferredRegion || n.Platform })
	if stage != "" && stage != "platform" && len(plan.Routes) > 0 && (!directory.QualityFirst && !hasPreferred || plan.Routes[0].Kind != "relay") {
		plan.NextStage = "exchange"
		return plan, nil
	}
	trial, cancel := context.WithTimeout(ctx, 6*time.Second)
	defer cancel()
	if len(plan.Routes) > 0 {
		quick, end := context.WithTimeout(trial, 2500*time.Millisecond)
		defer end()
		trial = quick
	}
	choice, err := k.chooseForSession(trial, active, uuid, "")
	if err != nil || choice.QualityFirst != directory.QualityFirst {
		return plan, original
	}
	next, err := k.prepareExchangeRoute(choice, false)
	if err != nil || len(next.Routes) == 0 {
		return plan, original
	}
	if nid != nil && next.Target.NID != *nid {
		return RoutePlan{}, errRouteChanged
	}
	if original != nil || len(plan.Routes) == 0 {
		if active.skipOwned {
			prioritizePrivateRoutes(next.Routes)
		}
		return next, nil
	}
	if next.Target.NID != plan.Target.NID || next.Target.UUID != plan.Target.UUID {
		return RoutePlan{}, errRouteChanged
	}
	at := len(plan.Routes)
	if choice.priority() {
		if i := slices.IndexFunc(plan.Routes, func(r Route) bool { return r.Kind == "relay" }); i >= 0 {
			at = i
		}
	}
	plan.Routes = slices.Insert(plan.Routes, at, next.Routes...)
	if active.skipOwned {
		prioritizePrivateRoutes(plan.Routes)
	}
	return plan, nil
}

// Keep manual and legacy exchange choices intact. With private registration,
// free routes take precedence over platform and then mutual traffic.
func prioritizePrivateRoutes(routes []Route) {
	rank := func(r Route) int {
		switch {
		case r.Kind != "relay":
			return 0
		case r.Owned != nil:
			return 1
		case r.Exchange == nil || r.Exchange.Platform:
			return 2
		default:
			return 3
		}
	}
	slices.SortStableFunc(routes, func(a, b Route) int { return rank(a) - rank(b) })
}
