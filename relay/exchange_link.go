package relay

import (
	"context"
	"encoding/binary"
	"io"
	"net"
	"slices"
	"sync"
	"sync/atomic"
	"time"
)

// Only the viewer side is framed. A host receives normal incoming circuits
// and continues to authenticate the desktop peer inside each opaque stream.
type exchangeLink struct {
	drain   bool
	assist  chan struct{}
	consent atomic.Bool
	packetAcks
	datagram  atomic.Bool
	epoch     atomic.Uint32
	rollover  atomic.Bool
	server    *Server
	conn      net.Conn
	identity  relayTicket
	ctx       context.Context
	cancel    context.CancelFunc
	workers   sync.WaitGroup
	writeMu   sync.Mutex
	streamsMu sync.Mutex
	streams   map[uint32]*exchangeStream
	high      uint32

	// A writer takes a shared lock only across a bounded, actual transfer
	// and its acknowledgement. A seal is ordered after all prior payloads.
	gate      sync.RWMutex
	meter     *ticketMeter
	resumed   chan struct{}
	exhausted chan struct{}
	deadline  time.Time
}
type exchangeStream struct {
	id      uint32
	queue   chan []byte
	pending atomic.Int64
	closing bool
}

func (s *Server) exchangeLink(conn net.Conn, raw string, ticket relayTicket, capabilities []string) {
	drain := slices.Contains(capabilities, ExchangeDrainCapability)
	m, ok := s.meters.claim(raw, ticket, false, s.cfg.ticketNow().Unix(), true)
	if !ok {
		WriteMessage(conn, Message{Op: "error", Error: "capacity"})
		return
	}
	ctx, cancel := context.WithCancel(s.lifetime)
	link := &exchangeLink{drain: drain, server: s, conn: conn, identity: ticket, ctx: ctx, cancel: cancel,
		streams: make(map[uint32]*exchangeStream), meter: m, resumed: make(chan struct{}), exhausted: make(chan struct{}, 1)}
	link.epoch.Store(1)
	defer func() {
		cancel()
		conn.Close()
		link.workers.Wait()
		link.release()
	}()
	caps := []string{ExchangeLinkCapability}
	if slices.Contains(capabilities, ExchangeAssistCapability) {
		caps = append(caps, ExchangeAssistCapability)
		link.assist = make(chan struct{}, 1)
	}
	if drain {
		caps = append(caps, ExchangeDrainCapability)
		if slices.Contains(capabilities, ExchangePacketAckCapability) {
			link.ackReady = make(chan struct{}, 1)
			caps = append(caps, ExchangePacketAckCapability)
		}
	}
	if WriteMessage(conn, Message{Op: "exchangeReady", Capabilities: caps}) != nil {
		return
	}
	conn.SetDeadline(time.Time{})
	link.workers.Go(link.watch)
	for ctx.Err() == nil {
		conn.SetReadDeadline(time.Now().Add(s.ticketTCPIdle))
		frame, err := ReadExchangeFrame(conn)
		if err != nil {
			return
		}
		switch frame.Op {
		case ExchangeUDP:
			if !link.datagram.CompareAndSwap(false, true) {
				return
			}
			link.workers.Go(link.serveDatagram)
		case ExchangeAssist:
			if link.assist == nil || !link.datagram.Load() || !link.consent.CompareAndSwap(false, true) {
				return
			}
			link.assist <- struct{}{}
		case ExchangeRollover:
			if !link.datagram.Load() {
				return
			}
			link.requestRoom()
		case ExchangeRenew:
			if !link.renew(string(frame.Data)) {
				return
			}
		case ExchangeFinish:
			cancel()
			link.workers.Wait()
			link.gate.Lock()
			link.boundaryLocked(ExchangeDone)
			link.gate.Unlock()
			return
		case ExchangeOpen:
			if !link.open(frame.Stream) {
				return
			}
		case ExchangeUpload, ExchangeClose:
			if !link.enqueue(frame) {
				return
			}
		default:
			return
		}
	}
}
func (l *exchangeLink) send(frame ExchangeFrame) bool {
	l.writeMu.Lock()
	defer l.writeMu.Unlock()
	l.conn.SetWriteDeadline(time.Now().Add(l.server.cfg.HandshakeTimeout))
	if WriteExchangeFrame(l.conn, frame) != nil {
		l.cancel()
		l.conn.Close()
		return false
	}
	return true
}

func (l *exchangeLink) release() {
	l.gate.Lock()
	defer l.gate.Unlock()
	l.releaseLocked()
}

// All successful datagram writes precede this boundary, but UDP may reach
// the viewer after this TLS record. Supply a wait condition, never a charge.
func (l *exchangeLink) boundaryLocked(op ExchangeOp) bool {
	if !l.flushAcks() {
		return false
	}
	var data []byte
	if m := l.meter; l.drain && m != nil {
		m.budget.mu.Lock()
		down := m.budget.totals[3]
		m.budget.mu.Unlock()
		data = binary.BigEndian.AppendUint32(data, l.epoch.Load())
		data = binary.BigEndian.AppendUint64(data, uint64(down))
	}
	l.releaseLocked()
	return l.send(ExchangeFrame{Op: op, Data: data})
}

func (l *exchangeLink) releaseLocked() {
	if m := l.meter; m != nil {
		m.budget.stop()
		m.reference(-1)
		l.meter = nil
		select {
		case l.server.reporter.wakeExchange <- struct{}{}:
		default:
		}
	}
}
func (l *exchangeLink) watch() {
	tick := time.NewTicker(100 * time.Millisecond)
	defer tick.Stop()
	for {
		select {
		case <-l.ctx.Done():
			return
		case <-l.ackReady:
			l.gate.RLock()
			ok := l.flushAcks()
			l.gate.RUnlock()
			if !ok {
				return
			}
			continue
		case <-l.exhausted:
		case <-tick.C:
		}
		if !l.check() {
			l.cancel()
			l.conn.Close()
			return
		}
	}
}
func (l *exchangeLink) check() bool {
	// An ordinary timer tick must not prevent a concurrent UDP read. Request
	// the exclusive gate only when a boundary really needs to be written.
	l.gate.RLock()
	m := l.meter
	if m == nil {
		waiting := time.Now().Before(l.deadline)
		l.gate.RUnlock()
		return waiting
	}
	m.budget.mu.Lock()
	ready := m.budget.remaining > 0 && time.Now().Unix() < m.budget.expires && !l.rollover.Load()
	m.budget.mu.Unlock()
	l.gate.RUnlock()
	if ready {
		return true
	}
	l.gate.Lock()
	defer l.gate.Unlock()
	if l.meter == nil {
		return time.Now().Before(l.deadline)
	}
	b := l.meter.budget
	b.mu.Lock()
	revoked := b.expires == 0
	roll := l.rollover.Swap(false)
	seal := b.remaining == 0 || time.Now().Unix() >= b.expires || roll && b.remaining < MaxDatagramPayload && b.remaining < l.meter.ticket.Ceiling
	b.mu.Unlock()
	if revoked {
		return false
	}
	if seal {
		l.deadline = time.Now().Add(12 * time.Second)
		return l.boundaryLocked(ExchangeSeal)
	}
	return true
}

func (l *exchangeLink) renew(raw string) bool {
	s := l.server
	now := s.cfg.ticketNow().Unix()
	next, ok := verifyRelayTicket(raw, s.cfg.TicketKeys, s.cfg.TicketIssuer, s.cfg.NodeID, now)
	t := l.identity
	if !ok || next.Version != 2 || next.Device != t.Device || next.targetDevice != t.targetDevice ||
		next.Generation != t.Generation || next.Boot != t.Boot {
		return false
	}
	l.gate.Lock()
	defer l.gate.Unlock()
	if l.meter != nil || !time.Now().Before(l.deadline) {
		return false
	}
	m, ok := s.meters.claim(raw, next, false, now, true)
	if !ok {
		return false
	}
	l.meter = m
	if l.epoch.Add(1) > MaxExchangeEpoch {
		return false
	}
	if !l.send(ExchangeFrame{Op: ExchangeResumed}) {
		return false
	}
	close(l.resumed)
	l.resumed = make(chan struct{})
	return true
}

func (l *exchangeLink) open(id uint32) bool {
	l.streamsMu.Lock()
	defer l.streamsMu.Unlock()
	if id <= l.high || len(l.streams) >= ExchangeMaxStreams {
		return false
	}
	l.high = id
	s := l.server
	select {
	case s.slots <- struct{}{}:
	default:
		s.slotRejections.Add(1)
		return l.send(ExchangeFrame{Op: ExchangeClosed, Stream: id})
	}
	stream := &exchangeStream{id: id, queue: make(chan []byte, 256)}
	l.streams[id] = stream
	l.workers.Go(func() {
		defer func() { <-s.slots }()
		s.circuit(l.ctx, l.conn, Message{DeviceID: l.identity.targetDevice}, s.ticketHosts, func() bool { return l.ctx.Err() == nil }, func(peer net.Conn) {
			if l.send(ExchangeFrame{Op: ExchangeReady, Stream: id}) {
				l.pump(stream, peer)
			}
		})
		l.streamsMu.Lock()
		delete(l.streams, id)
		l.streamsMu.Unlock()
		l.send(ExchangeFrame{Op: ExchangeClosed, Stream: id})
	})
	return true
}

func (l *exchangeLink) enqueue(frame ExchangeFrame) bool {
	l.streamsMu.Lock()
	defer l.streamsMu.Unlock()
	stream := l.streams[frame.Stream]
	if stream == nil {
		return frame.Stream <= l.high
	} // racing a remote close
	if stream.closing {
		return false
	}
	if frame.Op == ExchangeClose {
		stream.closing = true
	}
	if stream.pending.Add(int64(len(frame.Data))) > ExchangeWindow {
		return false
	}
	select {
	case stream.queue <- frame.Data:
		return true
	default:
		return false
	}
}

func (l *exchangeLink) pump(stream *exchangeStream, peer net.Conn) {
	ctx, cancel := context.WithCancel(l.ctx)
	defer cancel()
	stop := context.AfterFunc(ctx, func() { peer.Close() })
	defer stop()
	done := make(chan struct{})
	go func() {
		defer close(done)
		defer cancel()
		for ctx.Err() == nil {
			select {
			case <-ctx.Done():
				return
			case data := <-stream.queue:
				if len(data) == 0 || !l.transfer(ctx, stream, peer, data, 0) {
					return
				}
			}
		}
	}()
	buffer := make([]byte, ExchangeMaxChunk)
	for ctx.Err() == nil {
		peer.SetReadDeadline(time.Now().Add(l.server.ticketTCPIdle))
		n, err := peer.Read(buffer)
		if n > 0 && !l.transfer(ctx, stream, peer, buffer[:n], 1) {
			break
		}
		if err != nil {
			break
		}
	}
	cancel()
	<-done
}

// Rate waits happen outside the gate. Recheck the current meter before
// reserving so a blocked socket cannot write under a superseded lease.
func (l *exchangeLink) transfer(ctx context.Context, stream *exchangeStream, peer net.Conn, data []byte, side byte) bool {
	for len(data) > 0 {
		if ctx.Err() != nil {
			return false
		}
		l.gate.RLock()
		m, resume := l.meter, l.resumed
		l.gate.RUnlock()
		if m == nil {
			select {
			case <-resume:
				continue
			case <-ctx.Done():
				return false
			}
		}
		if rate := m.dirs[side]; rate != nil && rate.wait(ctx, len(data)) != nil {
			return false
		}
		l.gate.RLock()
		if l.meter != m {
			l.gate.RUnlock()
			continue
		}
		size := m.budget.Take(len(data), false)
		if size == 0 {
			l.gate.RUnlock()
			select {
			case l.exhausted <- struct{}{}:
			default:
			}
			select {
			case <-ctx.Done():
				return false
			case <-resume:
			case <-time.After(50 * time.Millisecond):
			}
			continue
		}
		n, err := l.writePayload(stream, peer, data[:size], side)
		m.budget.Finish(size, n, side, false, [16]byte{}, 0)
		l.gate.RUnlock()
		if err != nil || n != size {
			return false
		}
		data = data[n:]
	}
	return true
}

func (l *exchangeLink) writePayload(stream *exchangeStream, peer net.Conn, data []byte, side byte) (int, error) {
	if side == 1 {
		if !l.send(ExchangeFrame{Op: ExchangeDownload, Stream: stream.id, Data: data}) {
			return 0, io.ErrClosedPipe
		}
		return len(data), nil
	}
	peer.SetWriteDeadline(time.Now().Add(l.server.cfg.HandshakeTimeout))
	n, err := peer.Write(data)
	if n > 0 {
		stream.pending.Add(-int64(n))
		if !l.send(ExchangeFrame{Op: ExchangeAck, Stream: stream.id, Data: binary.BigEndian.AppendUint32(nil, uint32(n))}) {
			return n, io.ErrClosedPipe
		}
	}
	return n, err
}
