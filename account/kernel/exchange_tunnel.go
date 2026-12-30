package kernel

import (
	"context"
	"encoding/binary"
	"net"
	"slices"
	"sync"
	"time"

	"quietdesk/account/wire"
	protocol "quietdesk/relay"
)

// ExchangeTunnel keeps credentials, probing, the byte meter and renewals in
// the account process. Native clients connect only to a temporary loopback
// listener and still authenticate the desktop inside each connection.
type ExchangeTunnel struct {
	udp             *exchangeUDP
	epoch           uint32
	k               *Kernel
	choice          ExchangeChoice
	local           *net.TCPListener
	remote          net.Conn
	ctx             context.Context
	cancel          context.CancelFunc
	done            chan struct{}
	stopOnce        sync.Once
	writeMu         sync.Mutex
	finishSent      bool // protected by writeMu
	workers         sync.WaitGroup
	mu              sync.Mutex
	closed, paused  bool
	drain, draining bool
	segment         *ExchangeSegment
	previousUsage   int64
	streams         map[uint32]*exchangeSocket
	pending         int64
	wake            chan struct{}
	err             error
}
type exchangeSocket struct {
	id      uint32
	conn    net.Conn
	ready   bool
	pending int
	chunks  []int
}

func (k *Kernel) StartExchangeTunnel(parent context.Context, c ExchangeChoice) (*ExchangeTunnel, error) {
	if c.active.ctx == nil || c.target == "" || c.Candidate.Boot == "" {
		return nil, ErrInvalid
	}
	ctx, cancel := context.WithTimeout(parent, 8*time.Second)
	defer cancel()
	stop := context.AfterFunc(c.active.ctx, cancel)
	defer stop()
	k.mu.Lock()
	valid := k.exchangeAllowedLocked(c.active, c.target, c.Candidate.Node) && k.exchangeReadyLocked(c.active, c.target, c.Candidate.Node)
	k.mu.Unlock()
	if !valid {
		return nil, errRouteChanged
	}
	local, udp, err := exchangeListeners()
	if err != nil {
		return nil, err
	}
	var t *ExchangeTunnel
	defer func() {
		if t == nil {
			local.Close()
			if udp != nil {
				udp.local.Close()
			}
		}
	}()
	node := c.Candidate
	// Verify the endpoint before making a financial reservation.
	conn, err := k.dialExchange(ctx, wire.RelayRoute{Endpoint: node.Endpoint, CertSHA256: &node.Pin})
	if err != nil {
		return nil, err
	}
	interrupt := context.AfterFunc(ctx, func() { conn.Close() })
	defer func() {
		interrupt()
		if t == nil {
			conn.Close()
		}
	}()
	segment, err := k.openExchange(ctx, c.active, c.target, node)
	if err != nil {
		return nil, err
	}
	defer func() {
		if t == nil {
			_ = segment.Close()
		}
	}()
	ticket := segment.Ticket()
	if c.active.assistInvite != "" {
		if err := k.waitAssistHost(ctx, ticket); err != nil {
			return nil, err
		}
	}
	if protocol.WriteMessage(conn, protocol.Message{Op: "exchange", Ticket: &ticket.Ticket, DeviceID: c.target, Capabilities: []string{protocol.ExchangeLinkCapability, protocol.ExchangeDrainCapability, protocol.ExchangePacketAckCapability, protocol.ExchangeAssistCapability}}) != nil {
		return nil, ErrNotFound
	}
	result, err := protocol.ReadMessage(conn)
	if err != nil || result.Op != "exchangeReady" || !slices.Contains(result.Capabilities, protocol.ExchangeLinkCapability) || !interrupt() || ctx.Err() != nil {
		return nil, noRoute("中继未能建立互助通道")
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	if !k.exchangeAllowedLocked(c.active, c.target, node.Node) || !k.exchangeReadyLocked(c.active, c.target, node.Node) {
		return nil, errRouteChanged
	}
	run, end := context.WithCancel(c.active.ctx)
	drain := slices.Contains(result.Capabilities, protocol.ExchangeDrainCapability)
	if udp != nil {
		udp.assist = slices.Contains(result.Capabilities, protocol.ExchangeAssistCapability)
	}
	if udp != nil && drain && slices.Contains(result.Capabilities, protocol.ExchangePacketAckCapability) {
		udp.sent = make(map[uint64]sentPacket)
	}
	t = &ExchangeTunnel{
		drain: drain,
		udp:   udp, epoch: 1, k: k, choice: c, local: local, remote: conn, segment: segment,
		ctx: run, cancel: end, streams: make(map[uint32]*exchangeSocket),
		wake: make(chan struct{}), done: make(chan struct{}),
	}
	k.startLocked(t.run)
	return t, nil
}

// LastBudget exposes only a warning for this open local circuit. It follows
// successful renewals without issuing a new ticket or contacting the service.
func (t *ExchangeTunnel) LastBudget() (bool, error) {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.closed || t.ctx.Err() != nil {
		return false, ErrNotFound
	}
	return t.segment.lastBudget, nil
}

type ExchangeUsage = wire.ExchangeUsage

func (t *ExchangeTunnel) Usage() (ExchangeUsage, error) {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.closed || t.ctx.Err() != nil {
		return ExchangeUsage{}, ErrNotFound
	}
	s := t.segment
	s.mu.Lock()
	defer s.mu.Unlock()
	r := s.receipt
	charged := r.TCPUp + r.TCPDown + r.UDPUp + r.UDPDown
	reserved := s.ceiling - charged
	result := ExchangeUsage{LastBudget: s.lastBudget, Platform: t.choice.Candidate.Platform, Used: t.previousUsage + charged, Reserved: reserved}
	if available := s.unreserved; available != nil && *available >= 0 && *available <= 1<<63-1-reserved {
		remaining := *available + reserved
		result.Remaining = &remaining
	}
	return result, nil
}

func (t *ExchangeTunnel) SupportsUDP() bool     { return t.udp != nil }
func (t *ExchangeTunnel) Port() uint16          { return uint16(t.local.Addr().(*net.TCPAddr).Port) }
func (t *ExchangeTunnel) Done() <-chan struct{} { return t.done }
func (t *ExchangeTunnel) Close() error {
	t.stopOnce.Do(func() {
		t.mu.Lock()
		t.closed = true
		t.signal()
		t.mu.Unlock()
		t.local.Close()
		if t.ctx.Err() == nil {
			t.send(protocol.ExchangeFrame{Op: protocol.ExchangeFinish})
		}
	})
	select {
	case <-t.done:
	case <-time.After(3 * time.Second):
		t.cancel()
		t.remote.Close()
		<-t.done
	}
	return t.err
}

func (t *ExchangeTunnel) signal() { close(t.wake); t.wake = make(chan struct{}) }
func (t *ExchangeTunnel) send(f protocol.ExchangeFrame) bool {
	t.writeMu.Lock()
	defer t.writeMu.Unlock()
	// A relay stops reading at Finish but still sends stream closures and
	// the final receipt boundary. A late upload cleanup must not write to
	// that half-closed connection and cancel the reader before Done.
	if t.ctx.Err() != nil || t.finishSent {
		return false
	}
	t.remote.SetWriteDeadline(time.Now().Add(5 * time.Second))
	if protocol.WriteExchangeFrame(t.remote, f) != nil {
		t.cancel()
		t.remote.Close()
		return false
	}
	if f.Op == protocol.ExchangeFinish {
		t.finishSent = true
	}
	return true
}
func (t *ExchangeTunnel) run() {
	defer close(t.done)
	stop := context.AfterFunc(t.ctx, func() { t.local.Close(); t.remote.Close() })
	defer stop()
	if t.udp != nil {
		t.workers.Go(t.sendDatagrams)
	}
	t.workers.Go(t.accept)
	t.workers.Go(t.watch)
	t.err = t.receive()
	t.cancel()
	t.local.Close()
	t.remote.Close()
	t.mu.Lock()
	t.closed = true
	if t.udp != nil {
		t.udp.shutdown()
	}
	for _, s := range t.streams {
		s.conn.Close()
	}
	t.signal()
	t.mu.Unlock()
	t.workers.Wait()
	if err := t.segment.Close(); err != nil && t.err == nil {
		t.err = err
	}
}

// The session epoch and local exclusions are enforced even on an idle link.
func (t *ExchangeTunnel) watch() {
	tick := time.NewTicker(250 * time.Millisecond)
	defer tick.Stop()
	for {
		select {
		case <-t.ctx.Done():
			return
		case <-tick.C:
		}
		k := t.k
		k.mu.Lock()
		valid := k.sessionCurrentLocked(t.choice.active) && k.phase == LoggedIn && !k.loggingOut && k.relayEpoch == t.choice.active.relayEpoch &&
			k.state.Info.Features.ExchangeRelay && !k.exchangeDisabledLocked(t.choice.Candidate.Node) && (t.choice.active.exchangeSession == "" && t.choice.active.assistInvite == "" || k.exchangeAllowedLocked(t.choice.active, t.choice.target, t.choice.Candidate.Node))
		k.mu.Unlock()
		if !valid {
			t.cancel()
			return
		}
		t.mu.Lock()
		exp := t.segment.ticket.Exp
		t.expirePackets(time.Now(), false)
		t.mu.Unlock()
		if t.choice.active.client.now().Unix() < exp {
			t.probePeer(time.Now())
		}
		if t.choice.active.client.now().Unix() > exp+10 {
			t.cancel()
			return
		}
	}
}
func (t *ExchangeTunnel) accept() {
	var id uint32
	for {
		conn, err := t.local.AcceptTCP()
		if err != nil {
			return
		}
		t.mu.Lock()
		if t.closed || t.ctx.Err() != nil || len(t.streams) >= protocol.ExchangeMaxStreams || id == ^uint32(0) {
			t.mu.Unlock()
			conn.Close()
			continue
		}
		id++
		client := &exchangeSocket{id: id, conn: conn}
		t.streams[id] = client
		t.mu.Unlock()
		if !t.send(protocol.ExchangeFrame{Op: protocol.ExchangeOpen, Stream: id}) {
			return
		}
	}
}

func (t *ExchangeTunnel) upload(s *exchangeSocket) {
	defer func() { t.send(protocol.ExchangeFrame{Op: protocol.ExchangeClose, Stream: s.id}) }()
	data := make([]byte, protocol.ExchangeMaxChunk)
	for {
		n, err := s.conn.Read(data)
		left := data[:n]
		for len(left) > 0 {
			t.mu.Lock()
			if t.closed || t.streams[s.id] != s {
				t.mu.Unlock()
				return
			}
			segment := t.segment
			segment.mu.Lock()
			available := segment.remaining - t.pending
			segment.mu.Unlock()
			size := min(int64(len(left)), available, int64(protocol.ExchangeWindow-s.pending))
			if t.paused || t.draining || size <= 0 || len(s.chunks) >= 128 || segment.active.client.now().Unix() >= segment.ticket.Exp {
				wake := t.wake
				t.mu.Unlock()
				select {
				case <-wake:
					continue
				case <-t.ctx.Done():
					return
				}
			}
			s.pending += int(size)
			s.chunks = append(s.chunks, int(size))
			t.pending += size
			t.mu.Unlock()
			if !t.send(protocol.ExchangeFrame{Op: protocol.ExchangeUpload, Stream: s.id, Data: left[:size]}) {
				return
			}
			left = left[size:]
		}
		if err != nil {
			return
		}
	}
}

func (t *ExchangeTunnel) receive() error {
	for {
		frame, err := protocol.ReadExchangeFrame(t.remote)
		if err != nil {
			return noRoute("互助中继连接已中断")
		}
		switch frame.Op {
		case protocol.ExchangePeerCandidates:
			if !t.peerCandidates(frame.Data) {
				return protocol.ErrExchangeFrame
			}
		case protocol.ExchangePacketAcks:
			if err = t.acknowledgePackets(frame.Data); err != nil {
				return err
			}
		case protocol.ExchangeUDPReady, protocol.ExchangeUDPUnavailable:
			if !t.datagramReady(frame) {
				return protocol.ErrExchangeFrame
			}
		case protocol.ExchangeDone:
			t.mu.Lock()
			closed := t.closed
			t.mu.Unlock()
			if !closed {
				return protocol.ErrExchangeFrame
			}
			return t.drainDatagrams(frame)
		case protocol.ExchangeSeal:
			if err = t.drainDatagrams(frame); err != nil {
				return err
			}
			if err = t.renew(); err != nil {
				return err
			}
		case protocol.ExchangeResumed:
			t.mu.Lock()
			if !t.paused {
				t.mu.Unlock()
				return protocol.ErrExchangeFrame
			}
			t.paused = false
			t.draining = false
			t.epoch++
			t.signal()
			t.mu.Unlock()
		default:
			if err = t.handleStream(frame); err != nil {
				return err
			}
		}
	}
}

func (t *ExchangeTunnel) handleStream(frame protocol.ExchangeFrame) error {
	t.mu.Lock()
	s := t.streams[frame.Stream]
	if s == nil {
		t.mu.Unlock()
		return protocol.ErrExchangeFrame
	}
	switch frame.Op {
	case protocol.ExchangeReady:
		if s.ready {
			t.mu.Unlock()
			return protocol.ErrExchangeFrame
		}
		s.ready = true
		t.workers.Go(func() { t.upload(s) })
		t.mu.Unlock()
		return nil
	case protocol.ExchangeClosed:
		delete(t.streams, s.id)
		t.pending -= int64(s.pending)
		t.signal()
		t.mu.Unlock()
		s.conn.Close()
		return nil
	}
	if !s.ready || t.paused {
		t.mu.Unlock()
		return protocol.ErrExchangeFrame
	}
	var n int
	switch frame.Op {
	case protocol.ExchangeAck:
		n = int(binary.BigEndian.Uint32(frame.Data))
		// Only bytes sent on this stream and not already acknowledged can count.
		if n <= 0 || n > s.pending || n > protocol.ExchangeMaxChunk {
			t.mu.Unlock()
			return protocol.ErrExchangeFrame
		}
		s.pending -= n
		t.pending -= int64(n)
		for left := n; left > 0; {
			used := min(s.chunks[0], left)
			left -= used
			s.chunks[0] -= used
			if s.chunks[0] == 0 {
				s.chunks = s.chunks[1:]
			}
		}
	case protocol.ExchangeDownload:
		n = len(frame.Data)
	default:
		t.mu.Unlock()
		return protocol.ErrExchangeFrame
	}
	// The measurement boundary is the viewer's authenticated TLS connection.
	// Local forwarding errors close that socket, not the other media channels.
	_, err := t.segment.Transfer(n, frame.Op == protocol.ExchangeDownload, false, [16]byte{}, 0, func(limit int) (int, error) {
		if limit != n {
			return 0, protocol.ErrExchangeFrame
		}
		return n, nil
	})
	t.signal()
	t.mu.Unlock()
	if err != nil {
		return err
	}
	if frame.Op == protocol.ExchangeDownload {
		s.conn.SetWriteDeadline(time.Now().Add(5 * time.Second))
		if wrote, e := s.conn.Write(frame.Data); e != nil || wrote != n {
			s.conn.Close()
		}
	}
	return nil
}

func (t *ExchangeTunnel) renew() error {
	t.mu.Lock()
	if t.paused {
		t.mu.Unlock()
		return protocol.ErrExchangeFrame
	}
	t.paused = true
	closed := t.closed
	prev := t.segment
	media := t.udp != nil && t.udp.requested
	t.mu.Unlock()
	prev.mu.Lock()
	remaining := prev.remaining
	prev.mu.Unlock()
	if remaining > 0 && prev.active.client.now().Unix()+1 < prev.ticket.Exp && !(media && remaining < protocol.MaxDatagramPayload && remaining < prev.ceiling) {
		return protocol.ErrExchangeFrame
	}
	if err := prev.Close(); err != nil {
		return err
	}
	if closed {
		return nil
	}
	// A one-seat relay or a fully reserved balance can be temporarily busy
	// while the two final receipts reach the service in different orders.
	ctx, cancel := context.WithTimeout(t.ctx, 7*time.Second)
	defer cancel()
	var next *ExchangeSegment
	var err error
	for attempt := 0; attempt < 6; attempt++ {
		t.mu.Lock()
		closed = t.closed
		t.mu.Unlock()
		if closed {
			return nil
		}
		next, err = t.k.openExchange(ctx, t.choice.active, t.choice.target, t.choice.Candidate)
		if err == nil {
			break
		}
		if serviceCode(err) != wire.CodeNotAllowed || attempt == 5 {
			break
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(time.Duration(1<<attempt) * 80 * time.Millisecond):
		}
	}
	if err != nil {
		return noRoute("互助额度已用尽、授权已变化或节点暂不可用")
	}
	t.mu.Lock()
	// The old receipt has been sealed. Publish the rollover and the new
	// allowance together so readers can never see a backwards jump.
	t.previousUsage += prev.ceiling - prev.remaining
	t.segment = next
	closed = t.closed
	t.mu.Unlock()
	if !closed && !t.send(protocol.ExchangeFrame{Op: protocol.ExchangeRenew, Data: []byte(next.ticket.Ticket)}) {
		// Finish can win the write lock after the closed check. In that
		// case keep reading Done and let run seal the unused reservation.
		if t.ctx.Err() != nil {
			return ErrNotFound
		}
	}
	return nil
}
