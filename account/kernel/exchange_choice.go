package kernel

import (
	"context"
	"net/http"
	"slices"
	"time"

	"quietdesk/account/wire"
	protocol "quietdesk/relay"
)

func (k *Kernel) exchangeAllowedLocked(s session, target, node string) bool {
	if !k.sessionCurrentLocked(s) || k.phase != LoggedIn || k.loggingOut || k.relayEpoch != s.relayEpoch || k.requireOutboundProxy ||
		!k.state.Info.Features.ExchangeRelay || k.exchangeDisabledLocked(node) {
		return false
	}
	if s.assistInvite != "" {
		c := k.assistCircuits[s.assistInvite]
		return c != nil && c.generation == s.generation && c.node == node && c.target == target && time.Now().Before(c.until)
	}
	if s.exchangeSession != "" {
		offer := k.liveIDLocked(s.exchangeSession, s.client.now().Unix())
		return offer != nil && offer.incoming == nil && offer.exchangeTarget == target && wire.ValidDeviceUUID(target)
	}
	peer, ok := k.switchPeerLocked(target)
	return ok && peer.Relay.Exchange
}

// Signed ID offers do not expose the remote account directory. The service
// validates the host registration again before each viewer ticket.
func (k *Kernel) exchangeReadyLocked(s session, target, node string) bool {
	if s.exchangeSession != "" || s.assistInvite != "" {
		return k.exchangeAllowedLocked(s, target, node)
	}
	return k.canSwitchToLocked(target, node)
}

func (k *Kernel) exchangeDirectory(ctx context.Context, s session, target string) (wire.ExchangeResponse, error) {
	var none, out wire.ExchangeResponse
	k.mu.Lock()
	allowed := k.exchangeAllowedLocked(s, target, "")
	k.mu.Unlock()
	if !allowed {
		return none, ErrNotFound
	}
	if err := k.deviceRequest(ctx, s, http.MethodPost, "/relay/exchange", wire.ExchangeRequest{Owned: !s.skipOwned, Session: s.exchangeSession, Operation: "list", Target: target}, &out); err != nil {
		return none, err
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	if !k.exchangeAllowedLocked(s, target, "") || len(out.Candidates) > wire.MaxPlatformRelays || out.Available < 0 {
		return none, ErrNotFound
	}
	seen := map[string]bool{}
	var candidates []wire.ExchangeCandidate
	for _, n := range out.Candidates {
		if seen[n.Node] {
			return none, ErrInternal
		}
		seen[n.Node] = true
		if !wire.ValidRelayNodeID(n.Node) || !wire.ValidRelaySHA256(n.Pin) || !validRelayEndpoint(n.Endpoint) ||
			n.Generation < 1 || k.exchangeDisabledLocked(n.Node) || n.Name != "" && !wire.ValidRelayConfigName(n.Name) ||
			n.Boot != "" && !protocol.ValidUsageID(n.Boot) || n.Dispatch != nil && !n.Dispatch.Valid() {
			continue
		}
		if s.skipOwned && n.Owned {
			continue
		}
		if n.Degraded {
			n.Favorite, n.PreferredRegion = false, false
		}
		candidates = append(candidates, n)
	}
	out.Candidates = candidates
	return out, nil
}

// Half cost at 100 ms of round-trip time or 20 ms of inter-probe jitter.
// Missing samples never enter ranking. Duration values are in microseconds.
func normalizedSample(value wire.ExchangeSample, at time.Time) PathSample {
	cost := func(n, half int64) float64 { return float64(n) / float64(n+half) }
	return PathSample{At: at, RTT: cost(value.RTT, 100000), Jitter: cost(value.Jitter, 20000), Loss: float64(value.Loss) / 1000, Load: float64(value.Load) / 1000}
}

type recentRelay struct {
	node, boot string
	gen        int64
	at         time.Time
}

func (r recentRelay) matches(n wire.ExchangeCandidate, now time.Time) bool {
	return n.Node == r.node && n.Generation == r.gen && n.Boot == r.boot && !now.Before(r.at) && now.Sub(r.at) < 10*time.Second
}

// Keep probes bounded even for a large directory. Include the current choice,
// an uncharged candidate if available and an alternative, preferring fresh
// registrations over requests that would wake the host.
func shortlist(available []wire.ExchangeCandidate, selected string, previous recentRelay, now time.Time) []wire.ExchangeCandidate {
	list := slices.Clone(available)
	list = slices.DeleteFunc(list, func(n wire.ExchangeCandidate) bool { return selected != "" && n.Node != selected || n.Boot == "" })
	rank := func(n wire.ExchangeCandidate) int {
		if n.Owned {
			return -1
		}
		if n.Degraded {
			return 7
		}
		if previous.matches(n, now) {
			return 0
		}
		if n.Favorite {
			return 1
		}
		if n.PreferredRegion {
			return 2
		}
		if n.Platform && n.HostSample != nil {
			return 3
		}
		if n.Platform {
			return 4
		}
		if n.HostSample != nil {
			return 5
		}
		return 6
	}
	slices.SortStableFunc(list, func(a, b wire.ExchangeCandidate) int { return rank(a) - rank(b) })
	// Keep a fallback outside the preferred set when several favorites
	// occupy all probe slots. A manual selection is still explicit.
	if len(list) > 3 {
		for i, n := range list[3:] {
			if n.Degraded {
				continue
			}
			if n.Platform && !slices.ContainsFunc(list[:3], func(c wire.ExchangeCandidate) bool { return c.Platform }) ||
				!n.Favorite && !n.PreferredRegion && !slices.ContainsFunc(list[:3], func(c wire.ExchangeCandidate) bool { return !c.Favorite && !c.PreferredRegion }) {
				list[2] = list[i+3]
				break
			}
		}
	}
	return list[:min(len(list), 3)]
}

func (k *Kernel) probeExchange(ctx context.Context, active session, target string, n wire.ExchangeCandidate) (wire.ExchangeSample, error) {
	k.mu.Lock()
	allowed := k.exchangeAllowedLocked(active, target, n.Node)
	ready := active.exchangeSession == "" && k.canSwitchToLocked(target, n.Node)
	k.mu.Unlock()
	if !allowed {
		return wire.ExchangeSample{}, ErrNotFound
	}
	req := wire.ExchangeRequest{Owned: n.Owned, Session: active.exchangeSession, Node: n.Node, Target: target, Generation: n.Generation, Boot: n.Boot}
	if !ready {
		req.Operation = "prepare"
		var prepared wire.ExchangeResponse
		if err := k.deviceRequest(ctx, active, http.MethodPost, "/relay/exchange", req, &prepared); err != nil {
			return wire.ExchangeSample{}, err
		}
	}
	req.Operation = "probe"
	var out wire.ExchangeResponse
	if err := k.deviceRequest(ctx, active, http.MethodPost, "/relay/exchange", req, &out); err != nil {
		return wire.ExchangeSample{}, err
	}
	t := out.Ticket
	if t == nil || t.CertSHA256 == nil || *t.CertSHA256 != n.Pin || t.Endpoint != n.Endpoint || t.Node != n.Node || t.DeviceID != active.identity.UUID {
		return wire.ExchangeSample{}, ErrInternal
	}
	k.mu.Lock()
	claims, err := k.verifyRelayLocked(&t.RelayRoute, wire.TicketProbe, "", active.client.now())
	allowed = k.exchangeAllowedLocked(active, target, n.Node)
	k.mu.Unlock()
	if err != nil || !allowed || claims.ExpiresAt != t.Exp {
		return wire.ExchangeSample{}, ErrNotFound
	}
	return k.sampleExchange(ctx, t.RelayRoute, n.Boot)
}

type ExchangeChoice struct {
	backups      []ExchangeChoice
	target       string
	Candidate    wire.ExchangeCandidate
	Viewer       wire.ExchangeSample
	Available    int64
	QualityFirst bool
	active       session
}

func (c ExchangeChoice) priority() bool {
	n := c.Candidate
	return n.Owned || c.QualityFirst || n.Platform || !n.Degraded && (n.Favorite || n.PreferredRegion) && n.HostSample != nil &&
		!congested(c.Viewer) && !congested(*n.HostSample)
}

func congested(sample wire.ExchangeSample) bool {
	return sample.Load >= 900 || sample.Loss >= 250 || sample.RTT >= 1000000 || sample.Jitter >= 200000
}

type viewerMeasurement struct {
	candidate wire.ExchangeCandidate
	at        time.Time
	value     wire.ExchangeSample
}

func (k *Kernel) rankExchange(active session, target string, directory wire.ExchangeResponse, probes map[string]viewerMeasurement, previous recentRelay, now time.Time) (ExchangeChoice, bool) {
	k.mu.Lock()
	defer k.mu.Unlock()
	samples := make(map[string]ExchangeQuality)
	var eligible []wire.ExchangeCandidate
	var current wire.ExchangeCandidate
	for _, n := range directory.Candidates {
		m, ok := probes[n.Node]
		c := m.candidate
		if !ok || !m.value.Valid() || c.Boot != n.Boot || c.Generation != n.Generation || c.Pin != n.Pin || c.Endpoint != n.Endpoint || c.Platform != n.Platform || c.Owned != n.Owned ||
			n.HostSample == nil || !n.HostSample.Valid() || n.HostSampleAge < 0 || !k.exchangeAllowedLocked(active, target, n.Node) || !k.exchangeReadyLocked(active, target, n.Node) {
			continue
		}
		age := int64(30)
		if n.Dispatch != nil {
			age = int64(n.Dispatch.MaxAge)
		}
		if n.HostSampleAge > age || now.Sub(m.at) > time.Duration(age)*time.Second {
			continue
		}
		if !n.Degraded && previous.matches(n, now) && !congested(m.value) && !congested(*n.HostSample) {
			current = n
		}
		eligible = append(eligible, n)
		samples[n.Node] = ExchangeQuality{Viewer: normalizedSample(m.value, m.at), Host: normalizedSample(*n.HostSample, now.Add(-time.Duration(n.HostSampleAge)*time.Second))}
	}
	n, ok := SelectExchange(eligible, samples, [4]float64{45, 25, 15, 15}, now.Add(-30*time.Second), now)
	if !ok {
		return ExchangeChoice{}, false
	}
	// Suppress rapid oscillation, but never keep an ineligible or paid path
	// when a comparable free path is ready.
	if current.Node != "" && current.Owned == n.Owned && (current.Platform || !n.Platform) {
		n = current
	}
	build := func(node wire.ExchangeCandidate) ExchangeChoice {
		return ExchangeChoice{target: target, Candidate: node, Viewer: probes[node.Node].value, Available: directory.Available, QualityFirst: directory.QualityFirst, active: active}
	}
	choice := build(n)
	// Preserve other measured, authorized paths. Their handles reserve
	// nothing and expire unused if the first socket succeeds.
	for len(samples) > 1 && len(choice.backups) < 2 {
		delete(samples, n.Node)
		n, ok = SelectExchange(eligible, samples, [4]float64{45, 25, 15, 15}, now.Add(-30*time.Second), now)
		if !ok {
			break
		}
		choice.backups = append(choice.backups, build(n))
	}
	return choice, true
}

// ChooseExchange can prepare the target and measure the path. It cannot issue a
// transfer ticket. Only an actual, current route opening may reserve credit.
func (k *Kernel) ChooseExchange(parent context.Context, target, selected string) (ExchangeChoice, error) {
	var none ExchangeChoice
	if !wire.ValidDeviceUUID(target) || selected != "" && !wire.ValidRelayNodeID(selected) {
		return none, ErrInvalid
	}
	active, err := k.activeSession()
	if err != nil {
		return none, err
	}
	return k.chooseForSession(parent, active, target, selected)
}
func (k *Kernel) chooseForSession(parent context.Context, active session, target, selected string) (ExchangeChoice, error) {
	var none ExchangeChoice
	ctx, cancel := context.WithTimeout(parent, 6*time.Second)
	defer cancel()
	stop := context.AfterFunc(active.ctx, cancel)
	defer stop()
	first, err := k.exchangeDirectory(ctx, active, target)
	if err != nil {
		return none, err
	}
	k.mu.Lock()
	recent := k.exchangeChoices[target]
	k.mu.Unlock()
	list := shortlist(first.Candidates, selected, recent, time.Now())
	if len(list) == 0 {
		return none, ErrNotFound
	}
	// Reserve time for the final eligibility read even when a preferred
	// endpoint silently drops SYNs. Other successful probes remain usable.
	deadline, _ := ctx.Deadline()
	sampling, stopSampling := context.WithTimeout(ctx, time.Until(deadline)*4/5)
	defer stopSampling()
	results := make(chan viewerMeasurement, len(list))
	for _, c := range list {
		go func() {
			value, _ := k.probeExchange(sampling, active, target, c)
			results <- viewerMeasurement{c, time.Now(), value}
		}()
	}
	probes := make(map[string]viewerMeasurement)
collect:
	for range list {
		select {
		case m := <-results:
			if m.value.Valid() {
				probes[m.candidate.Node] = m
			}
		case <-sampling.Done():
			if ctx.Err() != nil {
				return none, ctx.Err()
			}
			break collect
		}
	}
	// Presence and measured data have independent delivery order. Re-read
	// eligibility after registration and stop promptly on cancellation.
	delay := 100 * time.Millisecond
	for len(probes) > 0 {
		directory, err := k.exchangeDirectory(ctx, active, target)
		if err != nil {
			return none, err
		}
		if choice, ok := k.rankExchange(active, target, directory, probes, recent, time.Now()); ok {
			if selected == "" && first.QualityFirst != directory.QualityFirst {
				return none, errRouteChanged
			}
			return choice, nil
		}
		if len(directory.Candidates) == 0 {
			return none, ErrNotFound
		}
		k.mu.Lock()
		changed := k.changed
		k.mu.Unlock()
		select {
		case <-ctx.Done():
			return none, ctx.Err()
		case <-changed:
		case <-time.After(delay):
		}
		delay = min(750*time.Millisecond, delay*2)
	}
	return none, ErrNotFound
}
