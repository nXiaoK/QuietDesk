package kernel

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"math"
	"net/http"
	"slices"
	"sync"
	"time"

	"quietdesk/account/wire"
)

// PathSample contains normalized costs in [0,1]. Missing measurements are
// never treated as zero latency. Callers only request a paid fallback after
// direct and preferred free paths have been considered.
type PathSample struct {
	At                      time.Time
	RTT, Loss, Jitter, Load float64
}
type ExchangeQuality struct{ Viewer, Host PathSample }

func SelectExchange(nodes []wire.ExchangeCandidate, samples map[string]ExchangeQuality, weights [4]float64, since, now time.Time) (wire.ExchangeCandidate, bool) {
	var choice wire.ExchangeCandidate
	// A rule applies to the whole eligible set. Reject mixed snapshots and
	// invalid weights instead of silently scoring a subset on another scale.
	var policy *wire.ExchangeDispatch
	if len(nodes) > 0 {
		policy = nodes[0].Dispatch
	}
	for _, n := range nodes {
		if (n.Dispatch == nil) != (policy == nil) || policy != nil && *n.Dispatch != *policy {
			return choice, false
		}
	}
	if policy != nil {
		if !policy.Valid() {
			return choice, false
		}
		weights = [4]float64{float64(policy.RTT), float64(policy.Loss), float64(policy.Jitter), float64(policy.Load)}
		if cutoff := now.Add(-time.Duration(policy.MaxAge) * time.Second); since.Before(cutoff) {
			since = cutoff
		}
	}
	best := math.Inf(1)
	var sum float64
	for _, w := range weights {
		if w < 0 || math.IsInf(w, 0) || math.IsNaN(w) {
			return choice, false
		}
		sum += w
	}
	if sum <= 0 || math.IsInf(sum, 0) {
		return choice, false
	}
	for _, node := range nodes {
		pair, ok := samples[node.Node]
		if !ok {
			continue
		}
		score := 0.0
		var worst [4]float64
		for _, s := range []PathSample{pair.Viewer, pair.Host} {
			if s.At.IsZero() || s.At.Before(since) || s.At.After(now) {
				ok = false
				break
			}
			for i, v := range []float64{s.RTT, s.Loss, s.Jitter, s.Load} {
				if v < 0 || v > 1 || math.IsNaN(v) {
					ok = false
					break
				}
				if policy == nil {
					score += v * (weights[i] / sum)
				} else {
					worst[i] = max(worst[i], v)
				}
			}
		}
		if policy != nil {
			for i, v := range worst {
				score += v * (weights[i] / sum)
			}
		}
		// Compare the mean for legacy weights and the worse path for a rule.
		// Prefer a platform allocation within 2.5 percentage points.
		if policy == nil {
			score /= 2
		}
		if !node.Platform {
			score += 0.025
		}
		// A preference only breaks close calls. It cannot admit an unmeasured
		// node or outweigh severe congestion or loss on either leg.
		if node.Degraded || pair.Host.Load >= .9 || pair.Viewer.Load >= .9 || pair.Host.Loss >= .25 || pair.Viewer.Loss >= .25 ||
			pair.Host.RTT >= .91 || pair.Viewer.RTT >= .91 || pair.Host.Jitter >= .91 || pair.Viewer.Jitter >= .91 {
			score += .18
		} else {
			if node.Favorite {
				score -= .07
			}
			if node.PreferredRegion {
				score -= .035
			}
		}
		if node.Owned {
			// A healthy private route always precedes any chargeable hop.
			score -= 2
		}
		if ok && (score < best || score == best && (node.Platform && !choice.Platform || node.Platform == choice.Platform && node.Node < choice.Node)) {
			choice = node
			best = score
		}
	}
	return choice, choice.Node != ""
}
func (k *Kernel) ExchangeCandidates(ctx context.Context, target string) ([]wire.ExchangeCandidate, error) {
	active, err := k.activeSession()
	if err != nil {
		return nil, err
	}
	d, err := k.exchangeDirectory(ctx, active, target)
	return d.Candidates, err
}

// ExchangeSegment owns the one shared meter for all auxiliary connections.
// A failed or interrupted segment must be replaced, never reconstructed from
// a cached ticket. An older account session cannot submit a new observation.
type ExchangeSegment struct {
	mu                         sync.Mutex
	kernel                     *Kernel
	active                     session
	ticket                     wire.RelayTicketResponse
	receipt                    wire.ExchangeReceipt
	remaining, flight, ceiling int64
	unreserved                 *int64
	packets                    [32]byte
	closed, lastBudget         bool
}

func (k *Kernel) OpenExchange(ctx context.Context, target string, node wire.ExchangeCandidate) (*ExchangeSegment, error) {
	active, err := k.activeSession()
	if err != nil {
		return nil, err
	}
	return k.openExchange(ctx, active, target, node)
}

func (k *Kernel) openExchange(ctx context.Context, active session, target string, node wire.ExchangeCandidate) (*ExchangeSegment, error) {
	var err error
	ctx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	req := wire.ExchangeRequest{Invite: active.assistInvite, Session: active.exchangeSession, Operation: "prepare", Node: node.Node, Target: target, Generation: node.Generation, Boot: node.Boot}
	var result wire.ExchangeResponse
	for {
		k.mu.Lock()
		allowed := k.exchangeAllowedLocked(active, target, node.Node)
		ready, changed := k.exchangeReadyLocked(active, target, node.Node), k.changed
		k.mu.Unlock()
		if !allowed {
			return nil, ErrNotFound
		}
		if ready {
			break
		}
		if req.Operation == "prepare" {
			if err = k.deviceRequest(ctx, active, http.MethodPost, "/relay/exchange", req, &result); err != nil {
				return nil, err
			}
			req.Operation = ""
			continue
		}
		select {
		case <-changed:
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-active.ctx.Done():
			return nil, ErrNotLogged
		}
	}
	var id [16]byte
	rand.Read(id[:])
	req.Request = wire.EncodeB64U(id[:])
	req.Operation = "viewer"
	req.Traffic = active.traffic
	if err = k.deviceRequest(ctx, active, http.MethodPost, "/relay/exchange", req, &result); err != nil {
		return nil, err
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	t := result.Ticket
	if !k.exchangeAllowedLocked(active, target, node.Node) || !k.exchangeReadyLocked(active, target, node.Node) || t == nil || t.Node != node.Node || t.Endpoint != node.Endpoint || !validRelayEndpoint(t.Endpoint) || t.CertSHA256 == nil || *t.CertSHA256 != node.Pin || !wire.ValidRelaySHA256(node.Pin) || t.DeviceID != target {
		return nil, ErrNotFound
	}
	keys, err := signingKeys(k.state.Info.TicketKeys)
	if err != nil {
		return nil, err
	}
	claims, err := wire.VerifyRelayTicket(t.Ticket, keys, k.state.Info.ServerID, node.Node, active.client.now())
	if err != nil || claims.Version != 2 || claims.Kind != wire.TicketViewer || node.Boot != "" && claims.Boot != node.Boot || claims.Target != target || claims.DeviceUUID != active.identity.UUID || claims.ExpiresAt != t.Exp || claims.Generation != node.Generation {
		return nil, ErrInternal
	}
	if len(k.exchangeChoices) >= 64 || k.exchangeChoices == nil {
		k.exchangeChoices = make(map[string]recentRelay)
	}
	k.exchangeChoices[target] = recentRelay{node.Node, node.Boot, node.Generation, time.Now()}
	return &ExchangeSegment{kernel: k, active: active, ticket: *t, unreserved: result.Unreserved, lastBudget: result.LastBudget, remaining: claims.Ceiling, ceiling: claims.Ceiling, receipt: wire.ExchangeReceipt{Lease: claims.Lease, Sequence: 1, Boot: req.Request, Final: true}}, nil
}
func (s *ExchangeSegment) Ticket() wire.RelayTicketResponse { return s.ticket }

// Transfer calls ioFn with the maximum TCP prefix or one whole datagram.
// Successful payload alone counts, with packet numbering at the viewer edge.
func (s *ExchangeSegment) Transfer(size int, down, udp bool, id [16]byte, seq uint64, ioFn func(int) (int, error)) (int, error) {
	limit, finish, err := s.Reserve(size, down, udp, id, seq)
	if err != nil {
		return 0, err
	}
	n, err := ioFn(limit)
	if e := finish(n); e != nil {
		return 0, e
	}
	return n, err
}

// Reserve lets an asynchronous native writer report the actual short write.
func (s *ExchangeSegment) Reserve(size int, down, udp bool, id [16]byte, seq uint64) (int, func(int) error, error) {
	s.kernel.mu.Lock()
	allowed := s.kernel.sessionCurrentLocked(s.active) && s.active.relayEpoch == s.kernel.relayEpoch && !s.kernel.exchangeDisabledLocked(s.ticket.Node) && s.kernel.state.Info.Features.ExchangeRelay
	s.kernel.mu.Unlock()
	if !allowed {
		return 0, nil, ErrNotFound
	}
	s.mu.Lock()
	if s.closed || size <= 0 || s.remaining <= 0 || udp && int64(size) > s.remaining || s.active.ctx.Err() != nil || s.active.client.now().Unix() >= s.ticket.Exp {
		s.mu.Unlock()
		return 0, nil, ErrNotFound
	}
	reserved := min(int64(size), s.remaining)
	s.remaining -= reserved
	s.flight += reserved
	s.mu.Unlock()
	var used bool
	return int(reserved), func(n int) error {
		s.mu.Lock()
		defer s.mu.Unlock()
		if used {
			return ErrInvalid
		}
		used = true
		s.flight -= reserved
		if n < 0 || int64(n) > reserved || udp && n != 0 && n != size {
			s.closed = true
			return ErrInvalid
		}
		s.remaining += reserved - int64(n)
		side := byte(0)
		if down {
			side++
		}
		if udp && n > 0 {
			side += 2
			packet := append(id[:], side)
			packet = binary.BigEndian.AppendUint64(packet, seq)
			packet = binary.BigEndian.AppendUint64(packet, uint64(n))
			h := sha256.Sum256(packet)
			for i, v := range h {
				s.packets[i] ^= v
			}
		}
		totals := []*int64{&s.receipt.TCPUp, &s.receipt.TCPDown, &s.receipt.UDPUp, &s.receipt.UDPDown}
		*totals[side] += int64(n)
		return nil
	}, nil
}
func (s *ExchangeSegment) Close() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return nil
	}
	if s.flight != 0 {
		return ErrInvalid
	}
	r := s.receipt
	data := s.packets[:]
	for _, v := range []int64{r.TCPUp, r.TCPDown, r.UDPUp, r.UDPDown} {
		data = binary.BigEndian.AppendUint64(data, uint64(v))
	}
	digest := sha256.Sum256(data)
	r.Digest = hex.EncodeToString(digest[:])
	k := s.kernel
	k.mu.Lock()
	defer k.mu.Unlock()
	if !k.sessionCurrentLocked(s.active) || len(k.state.PendingExchange) >= 1024 {
		return ErrNotFound
	}
	next := k.state
	next.PendingExchange = append(slices.Clone(next.PendingExchange), r)
	if err := k.store.save(next); err != nil {
		return err
	}
	start := len(k.state.PendingExchange) == 0
	k.state = next
	s.closed = true
	if start {
		k.startLocked(func() { k.flushExchange(s.active) })
	}
	return nil
}
func (k *Kernel) flushExchange(active session) {
	for active.ctx.Err() == nil {
		k.mu.Lock()
		if !k.sessionCurrentLocked(active) || len(k.state.PendingExchange) == 0 {
			k.mu.Unlock()
			return
		}
		pending := k.state.PendingExchange[0]
		k.mu.Unlock()
		var response wire.OKResponse
		if err := k.deviceRequest(active.ctx, active, http.MethodPost, "/relay/receipts/device", pending, &response); err != nil || !response.OK {
			if !k.sleep(active.ctx, 15*time.Second) {
				return
			}
			continue
		}
		k.mu.Lock()
		if !k.sessionCurrentLocked(active) || len(k.state.PendingExchange) == 0 || k.state.PendingExchange[0] != pending {
			k.mu.Unlock()
			return
		}
		next := k.state
		next.PendingExchange = slices.Clone(next.PendingExchange[1:])
		err := k.store.save(next)
		if err == nil {
			k.state = next
		}
		k.mu.Unlock()
		if err != nil && !k.sleep(active.ctx, 15*time.Second) {
			return
		}
	}
}
