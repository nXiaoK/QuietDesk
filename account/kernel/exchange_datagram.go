package kernel

import (
	"encoding/binary"
	"net"
	"net/netip"
	"time"

	protocol "quietdesk/relay"
)

type exchangeUDP struct {
	local, remote *net.UDPConn
	peer          netip.AddrPort
	relay         netip.AddrPort
	assist        bool
	path          *exchangePeer
	key           []byte
	id            [16]byte
	seq           uint64
	sent          map[uint64]sentPacket
	requested     bool
	unavailable   bool
	ready         chan struct{}
}

func exchangeListeners() (*net.TCPListener, *exchangeUDP, error) {
	ip := net.IPv4(127, 0, 0, 1)
	for attempt := 0; ; attempt++ {
		tcp, err := net.ListenTCP("tcp4", &net.TCPAddr{IP: ip})
		if err != nil {
			return nil, nil, err
		}
		udp, err := net.ListenUDP("udp4", &net.UDPAddr{IP: ip, Port: tcp.Addr().(*net.TCPAddr).Port})
		if err == nil {
			return tcp, &exchangeUDP{local: udp, ready: make(chan struct{})}, nil
		}
		if attempt == 7 {
			return tcp, nil, nil
		}
		tcp.Close()
	}
}

func (u *exchangeUDP) shutdown() {
	u.local.Close()
	if u.remote != nil {
		u.remote.Close()
	}
	u.unavailable = true
}

func (t *ExchangeTunnel) datagramReady(frame protocol.ExchangeFrame) bool {
	t.mu.Lock()
	defer t.mu.Unlock()
	u := t.udp
	if u == nil || !u.requested {
		return false
	}
	if frame.Op == protocol.ExchangeUDPUnavailable {
		// Stop uploads. Keep the receive socket until the last boundary.
		u.unavailable = true
		u.local.Close()
		if u.ready != nil {
			close(u.ready)
			u.ready = nil
		}
		return true
	}
	if u.unavailable || u.remote != nil || len(frame.Data) != 50 {
		return false
	}
	port := int(binary.BigEndian.Uint16(frame.Data[48:]))
	address, ok := t.remote.RemoteAddr().(*net.TCPAddr)
	if port == 0 || !ok {
		return false
	}
	// Never perform a second DNS lookup or accept a different host for media.
	remote := &net.UDPAddr{IP: address.IP, Port: port}
	var udp *net.UDPConn
	var err error
	if u.assist {
		u.relay = netip.AddrPortFrom(remote.AddrPort().Addr().Unmap(), uint16(port))
		network := "udp6"
		if u.relay.Addr().Is4() {
			network = "udp4"
		}
		udp, err = net.ListenUDP(network, nil)
	} else {
		udp, err = net.DialUDP("udp", nil, remote)
	}
	if err != nil {
		u.shutdown()
	} else {
		u.remote = udp
		u.id = [16]byte(frame.Data[:16])
		u.key = frame.Data[16:48]
		t.workers.Go(t.receiveDatagrams)
	}
	close(u.ready)
	u.ready = nil
	return true
}

func (t *ExchangeTunnel) sendDatagrams() {
	u := t.udp
	var buf [protocol.MaxDatagramPayload + 1]byte
	for {
		n, from, err := u.local.ReadFromUDPAddrPort(buf[:])
		if err != nil {
			return
		}
		if n == 0 || n > protocol.MaxDatagramPayload || !from.Addr().IsLoopback() {
			continue
		}
		t.mu.Lock()
		if t.closed || u.unavailable {
			t.mu.Unlock()
			return
		}
		u.peer = from
		first := !u.requested
		u.requested = true
		ready := u.ready
		t.mu.Unlock()
		if first {
			if !t.send(protocol.ExchangeFrame{Op: protocol.ExchangeUDP}) {
				return
			}
			select {
			case <-ready:
			case <-t.ctx.Done():
				return
			case <-time.After(12 * time.Second):
				return
			}
		}
		if !t.writeDatagram(buf[:n]) {
			return
		}
	}
}

func (t *ExchangeTunnel) writeDatagram(data []byte) bool {
	u := t.udp
	var requested uint32
	for {
		t.mu.Lock()
		if t.closed || u.unavailable || u.remote == nil {
			t.mu.Unlock()
			return false
		}
		s := t.segment
		s.mu.Lock()
		remaining := s.remaining
		s.mu.Unlock()
		// Only a mutually authenticated nomination bypasses the segment.
		if p := u.path; p != nil && p.direct.IsValid() && !t.paused && !t.draining && s.active.client.now().Unix() < s.ticket.Exp {
			if time.Since(p.seen) < 3*time.Second && u.directWrite(p.direct, peerData, data) {
				t.mu.Unlock()
				return true
			}
			u.releasePeer(time.Now())
		}
		size := int64(len(data))
		// Never split a native datagram. A segment smaller than the payload can
		// still carry control traffic, and the native transport can fall back to TCP.
		if !t.paused && size > s.ceiling {
			t.mu.Unlock()
			return true
		}
		if t.paused || t.draining || len(u.sent) >= protocol.ExchangeMaxPacketAcks || remaining-t.pending < size || s.active.client.now().Unix() >= s.ticket.Exp {
			wake := t.wake
			rollover := !t.paused && !t.draining && size > remaining && remaining > 0 && requested != t.epoch
			if rollover {
				requested = t.epoch
			}
			t.mu.Unlock()
			if rollover && !t.send(protocol.ExchangeFrame{Op: protocol.ExchangeRollover}) {
				return false
			}
			select {
			case <-t.ctx.Done():
				return false
			case <-wake:
				continue
			case <-time.After(500 * time.Millisecond):
				return true
			}
		}
		u.seq++
		seq := protocol.ExchangeSequence(t.epoch, u.seq)
		raw, err := protocol.EncodeDatagram(protocol.Datagram{ID: u.id, Sequence: seq, Payload: data}, u.key)
		if err == nil {
			_, err = s.Transfer(len(data), false, true, u.id, seq, func(limit int) (int, error) {
				u.remote.SetWriteDeadline(time.Now().Add(250 * time.Millisecond))
				var n int
				var e error
				if u.assist {
					n, e = u.remote.WriteToUDPAddrPort(raw, u.relay)
				} else {
					n, e = u.remote.Write(raw)
				}
				if e != nil || n != len(raw) {
					return 0, e
				}
				if u.sent != nil {
					// The kernel accepted our UDP write, but the relay may
					// drop it (loss, rate limit or a concurrent rollover).
					u.sent[seq] = sentPacket{size: limit, at: time.Now()}
					t.pending += int64(limit)
					return 0, nil
				}
				return limit, nil
			})
		}
		t.mu.Unlock()
		return err == nil
	}
}

// A TLS seal may overtake already forwarded UDP payload. Keep measuring
// independently until we observe the last payload or the bounded wait ends.
// A missing packet never becomes a receipt based on the relay's word.
func (t *ExchangeTunnel) drainDatagrams(f protocol.ExchangeFrame) error {
	t.mu.Lock()
	defer t.mu.Unlock()
	if !t.drain || t.paused && f.Op == protocol.ExchangeDone {
		if len(f.Data) != 0 {
			return protocol.ErrExchangeFrame
		}
		return nil
	}
	if t.draining || len(f.Data) != 12 || binary.BigEndian.Uint32(f.Data) != t.epoch {
		return protocol.ErrExchangeFrame
	}
	want := binary.BigEndian.Uint64(f.Data[4:])
	s := t.segment
	if want > uint64(s.ceiling) || want > 0 && (t.udp == nil || t.udp.remote == nil) {
		return protocol.ErrExchangeFrame
	}
	t.draining = true
	t.expirePackets(time.Now(), true)
	timer := time.NewTimer(350 * time.Millisecond)
	defer timer.Stop()
	for {
		s.mu.Lock()
		got := uint64(s.receipt.UDPDown)
		s.mu.Unlock()
		if got == want {
			return nil
		}
		if got > want {
			return protocol.ErrExchangeFrame
		}
		wake := t.wake
		t.mu.Unlock()
		var err error
		select {
		case <-t.ctx.Done():
			err = t.ctx.Err()
		case <-timer.C:
			err = noRoute("中继下行数据包未完整到达，等待账单复核")
		case <-wake:
		}
		t.mu.Lock()
		if err != nil {
			return err
		}
	}
}

func (t *ExchangeTunnel) receiveDatagrams() {
	u := t.udp
	var replay protocol.ReplayWindow
	var data [protocol.MaxDatagramPayload + protocol.DatagramOverhead + 1]byte
	for {
		n, from, err := u.remote.ReadFromUDPAddrPort(data[:])
		if err != nil {
			return
		}
		if u.assist && from != u.relay {
			t.mu.Lock()
			var payload []byte
			if !t.closed && !u.unavailable && !t.paused && !t.draining && t.segment.active.client.now().Unix() < t.segment.ticket.Exp {
				payload = u.peerPayload(data[:n], from, time.Now())
			}
			peer := u.peer
			t.mu.Unlock()
			if len(payload) > 0 && peer.IsValid() {
				_, _ = u.local.WriteToUDPAddrPort(payload, peer)
			}
			continue
		}
		packet, err := protocol.DecodeDatagram(data[:n], u.key)
		if err != nil || packet.Side != 0 || !packet.Downstream || packet.ID != u.id || packet.Short || len(packet.Payload) == 0 {
			continue
		}
		t.mu.Lock()
		// A datagram for the next epoch can beat Resumed on the TLS socket.
		// Keep it in the bounded receive buffer until that epoch is active.
		for t.paused && protocol.ExchangeSequenceValid(t.epoch+1, packet.Sequence) {
			wake := t.wake
			t.mu.Unlock()
			select {
			case <-wake:
			case <-t.ctx.Done():
				return
			}
			t.mu.Lock()
		}
		if t.paused || !protocol.ExchangeSequenceValid(t.epoch, packet.Sequence) || !replay.Accept(packet.Sequence) {
			t.mu.Unlock()
			continue
		}
		peer := u.peer
		_, err = t.segment.Transfer(len(packet.Payload), true, true, u.id, packet.Sequence, func(n int) (int, error) { return n, nil })
		if t.draining {
			t.signal()
		}
		forward := !t.closed && !u.unavailable
		t.mu.Unlock()
		if forward && err == nil && peer.IsValid() {
			_, _ = u.local.WriteToUDPAddrPort(packet.Payload, peer)
		}
	}
}
