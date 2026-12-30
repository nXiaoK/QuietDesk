package bridge

import (
	"context"
	"crypto/rand"
	"sync"
	"time"

	"quietdesk/account/kernel"
	"quietdesk/account/wire"
)

type exchangeBridge struct {
	mu       sync.Mutex
	closed   bool
	segments map[string]*nativeSegment
	tunnels  map[string]*kernel.ExchangeTunnel
}
type nativeSegment struct {
	segment *kernel.ExchangeSegment
	writes  map[string]func(int) error
}

func (b *exchangeBridge) closeAll() {
	b.mu.Lock()
	b.closed = true
	tunnels := b.tunnels
	b.tunnels = nil
	for _, s := range b.segments {
		_ = s.segment.Close()
	}
	b.segments = nil
	b.mu.Unlock()
	var pending sync.WaitGroup
	for _, link := range tunnels {
		pending.Go(func() { _ = link.Close() })
	}
	pending.Wait()
}
func (b *exchangeBridge) dispatch(ctx context.Context, k *kernel.Kernel, r Request) (any, error) {
	var p struct {
		Scope                                       *kernel.LoginScope `json:"scope,omitempty"`
		Traffic                                     *wire.TrafficGrant
		UUID, Handle, Write, Node, Attempt, Session string
		Enabled                                     *bool
		Automatic                                   bool
		Samples                                     map[string]kernel.ExchangeQuality
		Weights                                     [4]float64
		Since                                       time.Time
		Size                                        int
		Down, UDP                                   bool
		Datagram                                    []byte
		Sequence                                    uint64
	}
	if err := read(r.Params, &p); err != nil {
		return nil, err
	}
	switch r.Op {
	case "relay.exchange.setEnabled":
		if p.Enabled == nil {
			return nil, kernel.ErrInvalid
		}
		return ok{true}, k.SetExchangeRelayEnabledForLogin(p.Node, *p.Enabled, p.Scope)
	case "relay.exchange.start":
		b.mu.Lock()
		allowed := !b.closed && len(b.tunnels) < 32
		b.mu.Unlock()
		if !allowed {
			return nil, kernel.ErrInvalid
		}
		link, err := k.StartApprovedExchange(ctx, p.UUID, p.Node, p.Attempt, p.Session, p.Traffic)
		if err != nil {
			return nil, err
		}
		last, err := link.LastBudget()
		if err != nil {
			_ = link.Close()
			return nil, err
		}
		b.mu.Lock()
		if b.closed || len(b.tunnels) >= 32 || ctx.Err() != nil {
			b.mu.Unlock()
			_ = link.Close()
			return nil, kernel.ErrInvalid
		}
		if b.tunnels == nil {
			b.tunnels = make(map[string]*kernel.ExchangeTunnel)
		}
		handle := rand.Text()
		b.tunnels[handle] = link
		b.mu.Unlock()
		return struct {
			LastBudget bool   `json:"lastBudget"`
			Handle     string `json:"handle"`
			LocalPort  uint16 `json:"localPort"`
			UDP        bool   `json:"udp"`
		}{last, handle, link.Port(), link.SupportsUDP()}, nil
	case "relay.exchange.assist":
		b.mu.Lock()
		link := b.tunnels[p.Handle]
		b.mu.Unlock()
		if link == nil || p.Enabled == nil || (*p.Enabled && len(p.Datagram) != 32) {
			return nil, kernel.ErrInvalid
		}
		defer clear(p.Datagram)
		if !*p.Enabled {
			link.DisablePeerAssist()
			return ok{true}, nil
		}
		return ok{link.EnablePeerAssist(p.Datagram, p.Automatic)}, nil
	case "relay.exchange.status":
		b.mu.Lock()
		link := b.tunnels[p.Handle]
		b.mu.Unlock()
		if link == nil {
			return nil, kernel.ErrNotFound
		}
		return link.Usage()
	case "relay.exchange.stop":
		b.mu.Lock()
		link := b.tunnels[p.Handle]
		delete(b.tunnels, p.Handle)
		b.mu.Unlock()
		if link == nil {
			return nil, kernel.ErrNotFound
		}
		return ok{true}, link.Close()
	case "relay.exchange.list":
		return k.ExchangeCandidates(ctx, p.UUID)
	case "relay.exchange.open":
		nodes, err := k.ExchangeCandidates(ctx, p.UUID)
		if err != nil {
			return nil, err
		}
		node, found := kernel.SelectExchange(nodes, p.Samples, p.Weights, p.Since, time.Now())
		if !found || p.Since.IsZero() {
			return nil, kernel.ErrNotFound
		}
		b.mu.Lock()
		if b.closed || len(b.segments) >= 64 {
			b.mu.Unlock()
			return nil, kernel.ErrInvalid
		}
		b.mu.Unlock()
		s, err := k.OpenExchange(ctx, p.UUID, node)
		if err != nil {
			return nil, err
		}
		b.mu.Lock()
		defer b.mu.Unlock()
		if b.closed || len(b.segments) >= 64 {
			_ = s.Close()
			return nil, kernel.ErrInvalid
		}
		if b.segments == nil {
			b.segments = map[string]*nativeSegment{}
		}
		handle := rand.Text()
		b.segments[handle] = &nativeSegment{segment: s, writes: map[string]func(int) error{}}
		return struct {
			Handle string                   `json:"handle"`
			Ticket wire.RelayTicketResponse `json:"ticket"`
		}{handle, s.Ticket()}, nil
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	s := b.segments[p.Handle]
	if s == nil {
		return nil, kernel.ErrNotFound
	}
	switch r.Op {
	case "relay.exchange.reserve":
		if len(s.writes) >= 256 || p.Size <= 0 || p.Size > 1<<20 || p.UDP && (len(p.Datagram) != 16 || p.Sequence == 0) {
			return nil, kernel.ErrInvalid
		}
		var id [16]byte
		copy(id[:], p.Datagram)
		n, finish, err := s.segment.Reserve(p.Size, p.Down, p.UDP, id, p.Sequence)
		if err != nil {
			return nil, err
		}
		token := rand.Text()
		s.writes[token] = finish
		return struct {
			Write string `json:"write"`
			Limit int    `json:"limit"`
		}{token, n}, nil
	case "relay.exchange.finish":
		finish := s.writes[p.Write]
		if finish == nil {
			return nil, kernel.ErrInvalid
		}
		delete(s.writes, p.Write)
		return ok{true}, finish(p.Size)
	case "relay.exchange.close":
		if len(s.writes) > 0 {
			return nil, kernel.ErrInvalid
		}
		err := s.segment.Close()
		if err == nil || err == kernel.ErrNotFound {
			delete(b.segments, p.Handle)
		}
		return ok{true}, err
	}
	return nil, kernel.ErrInvalid
}
