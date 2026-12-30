package kernel

import (
	"context"
	"time"

	"quietdesk/account/wire"
	protocol "quietdesk/relay"
)

type assistCircuit struct {
	generation   uint64
	target, node string
	until        time.Time
	link         *ExchangeTunnel
}

func (k *Kernel) stopAssistCircuit(active session, invite string) {
	k.mu.Lock()
	c := k.assistCircuits[invite]
	if c == nil || c.generation != active.generation {
		k.mu.Unlock()
		return
	}
	delete(k.assistCircuits, invite)
	link := c.link
	k.mu.Unlock()
	if link != nil {
		_ = link.Close()
	}
}

func (k *Kernel) applyAssistRoute(ctx context.Context, active session, req wire.AssistRequest, out *wire.AssistStatusResponse, sent time.Time) error {
	// Consumption, like LocalPort, may only come from a live local circuit.
	out.Consumption = nil
	if !wire.ValidSessionID(out.Invite) || req.Invite != "" && req.Invite != out.Invite {
		return ErrInternal
	}
	if out.Handoff != nil {
		// A remote server must never select an arbitrary local service.
		out.Handoff.LocalPort = 0
		if out.Handoff.Owned && out.Handoff.Exchange != nil {
			return ErrInvalid
		}
		if req.Action != wire.AssistHandoff || out.State != wire.AssistApproved || out.Handoff.Session != out.Handoff.Relay.DeviceID {
			return ErrInternal
		}
	}
	if out.State != wire.AssistApproved && out.State != wire.AssistActive {
		if !out.State.Live() {
			k.stopAssistCircuit(active, out.Invite)
		}
		return nil
	}
	if out.Lease <= 0 || out.Lease > 10 {
		return ErrNotFound
	}
	until := sent.Add(time.Duration(out.Lease) * time.Second)
	k.mu.Lock()
	if !k.sessionCurrentLocked(active) || !time.Now().Before(until) {
		k.mu.Unlock()
		return ErrNotFound
	}
	c := k.assistCircuits[out.Invite]
	if c != nil {
		if c.generation != active.generation || !time.Now().Before(c.until) {
			k.mu.Unlock()
			return ErrNotFound
		}
		if c.until.Before(until) {
			c.until = until
		}
	}
	h := out.Handoff
	if h == nil || h.Exchange == nil {
		k.mu.Unlock()
		return nil
	}
	n := *h.Exchange
	h.Exchange = nil
	if !wire.ValidDeviceUUID(h.Session) || !wire.ValidRelayNodeID(n.Node) || n.Node != h.Relay.Node ||
		n.Endpoint != h.Relay.Endpoint || h.Relay.CertSHA256 == nil || *h.Relay.CertSHA256 != n.Pin ||
		!protocol.ValidUsageID(n.Boot) || n.Generation <= 0 || h.Relay.Ticket != "" {
		k.mu.Unlock()
		return ErrInvalid
	}
	if c != nil {
		if c.link == nil || c.node != n.Node || c.target != h.Session || c.link.ctx.Err() != nil {
			k.mu.Unlock()
			return ErrNotFound
		}
		h.LocalPort = c.link.Port()
		k.mu.Unlock()
		return nil
	}
	if k.assistCircuits == nil {
		k.assistCircuits = make(map[string]*assistCircuit)
	}
	c = &assistCircuit{generation: active.generation, until: until, node: n.Node, target: h.Session}
	k.assistCircuits[out.Invite] = c
	k.mu.Unlock()
	active.assistInvite = out.Invite
	link, err := k.StartExchangeTunnel(ctx, ExchangeChoice{target: h.Session, Candidate: n, active: active})
	k.mu.Lock()
	if err != nil || k.assistCircuits[out.Invite] != c || !k.sessionCurrentLocked(active) {
		if k.assistCircuits[out.Invite] == c {
			delete(k.assistCircuits, out.Invite)
		}
		k.mu.Unlock()
		if link != nil {
			_ = link.Close()
		}
		if err != nil {
			return err
		}
		return ErrNotFound
	}
	c.link = link
	h.LocalPort = link.Port()
	k.startLocked(func() {
		<-link.Done()
		k.mu.Lock()
		if k.assistCircuits[out.Invite] == c {
			delete(k.assistCircuits, out.Invite)
		}
		k.mu.Unlock()
	})
	k.mu.Unlock()
	return nil
}

// The guest and technician receive approval independently. Check only the
// signed viewer ticket's target, over the pinned endpoint, before exposing
// the local listener. Waiting neither opens a stream nor sends peer data.
func (k *Kernel) waitAssistHost(ctx context.Context, t wire.RelayTicketResponse) error {
	for {
		conn, err := k.dialExchange(ctx, t.RelayRoute)
		if err != nil {
			return err
		}
		stop := context.AfterFunc(ctx, func() { conn.Close() })
		conn.SetDeadline(time.Now().Add(2 * time.Second))
		err = protocol.WriteMessage(conn, protocol.Message{Op: "info", Ticket: &t.Ticket, DeviceID: t.DeviceID})
		var reply protocol.Message
		if err == nil {
			reply, err = protocol.ReadMessage(conn)
		}
		stop()
		conn.Close()
		if err != nil || reply.Op != "nodeInfo" || reply.DeviceOnline == nil {
			return ErrNotFound
		}
		if *reply.DeviceOnline {
			return nil
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(300 * time.Millisecond):
		}
	}
}

func (k *Kernel) assistConsumption(active session, invite string) *wire.AssistConsumption {
	k.mu.Lock()
	c := k.assistCircuits[invite]
	if !k.sessionCurrentLocked(active) || c == nil || c.generation != active.generation || !time.Now().Before(c.until) || c.link == nil {
		k.mu.Unlock()
		return nil
	}
	link := c.link
	k.mu.Unlock()
	// Do not acquire the tunnel and kernel locks together.
	usage, err := link.Usage()
	if err != nil {
		return nil
	}
	name := link.choice.Candidate.Name
	if !wire.ValidRelayConfigName(name) {
		name = ""
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	if !k.sessionCurrentLocked(active) || k.assistCircuits[invite] != c || c.link != link || !time.Now().Before(c.until) {
		return nil
	}
	return &wire.AssistConsumption{Session: c.target, Name: name, Usage: usage}
}
