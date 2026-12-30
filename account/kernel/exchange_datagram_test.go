package kernel

import (
	"context"
	"encoding/binary"
	"net"
	"net/netip"
	"testing"
	"time"

	"quietdesk/account/wire"
	protocol "quietdesk/relay"
)

// Deliver a real authenticated datagram *after* the TLS boundary, including
// after the local disconnect, so this test does not depend on scheduler luck.
func TestExchangeDatagramDrain(t *testing.T) {
	k := newIDPair(t).viewer
	k.mu.Lock()
	k.state.Info.Features.ExchangeRelay = true
	k.mu.Unlock()
	active, err := k.activeSession()
	if err != nil {
		t.Fatal(err)
	}
	for _, test := range []string{"renew", "finish", "unavailable", "missing", "overtake"} {
		t.Run(test, func(t *testing.T) {
			addr := &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)}
			socket, err := net.ListenUDP("udp4", addr)
			if err != nil {
				t.Fatal(err)
			}
			defer socket.Close()
			incoming, err := net.DialUDP("udp4", nil, socket.LocalAddr().(*net.UDPAddr))
			if err != nil {
				t.Fatal(err)
			}
			local, err := net.ListenUDP("udp4", addr)
			if err != nil {
				incoming.Close()
				t.Fatal(err)
			}
			u := &exchangeUDP{local: local, remote: incoming, requested: true, key: make([]byte, 32), id: [16]byte{9}}
			ctx, cancel := context.WithCancel(t.Context())
			segment := &ExchangeSegment{kernel: k, active: active, remaining: 30, ceiling: 30, ticket: wire.RelayTicketResponse{Exp: active.client.now().Unix() + 60}}
			link := &ExchangeTunnel{ctx: ctx, segment: segment, epoch: 1, udp: u, drain: true, wake: make(chan struct{}), closed: test == "finish", paused: test == "overtake"}
			link.workers.Go(link.receiveDatagrams)
			defer func() { cancel(); local.Close(); incoming.Close(); link.workers.Wait() }()
			send := func(epoch uint32, seq uint64, payload string) {
				t.Helper()
				packet, e := protocol.EncodeDatagram(protocol.Datagram{ID: u.id, Sequence: protocol.ExchangeSequence(epoch, seq), Payload: []byte(payload), Downstream: true}, u.key)
				if e != nil {
					t.Fatal(e)
				}
				if _, e = socket.WriteToUDP(packet, incoming.LocalAddr().(*net.UDPAddr)); e != nil {
					t.Fatal(e)
				}
			}
			frame := protocol.ExchangeFrame{Op: protocol.ExchangeSeal, Data: binary.BigEndian.AppendUint32(nil, 1)}
			if test == "finish" {
				frame.Op = protocol.ExchangeDone
			}
			if test == "unavailable" && !link.datagramReady(protocol.ExchangeFrame{Op: protocol.ExchangeUDPUnavailable}) {
				t.Fatal("unavailable")
			}
			if test == "overtake" {
				send(2, 1, "early")
				link.mu.Lock()
				link.paused = false
				link.epoch++
				link.signal()
				link.mu.Unlock()
				binary.BigEndian.PutUint32(frame.Data, 2)
			}
			frame.Data = binary.BigEndian.AppendUint64(frame.Data, 5)
			result := make(chan error, 1)
			go func() { result <- link.drainDatagrams(frame) }()
			if test != "overtake" {
				waitFor(t, func() bool { link.mu.Lock(); defer link.mu.Unlock(); return link.draining })
				send(2, 2, "early")
				send(1, 1, "ab")
				send(1, 1, "ab")
				if test != "missing" {
					send(1, 2, "cde")
				}
			}
			e := <-result
			segment.mu.Lock()
			defer segment.mu.Unlock()
			got := segment.receipt.UDPDown
			if test == "missing" {
				if e == nil || got != 2 {
					t.Fatal("trusted unobserved bytes", got, e)
				}
			} else if e != nil || got != 5 {
				t.Fatal("lost final packet", got, e)
			}
		})
	}
}
func TestExchangeDatagramAcknowledgments(t *testing.T) {
	k := newIDPair(t).viewer
	k.mu.Lock()
	k.state.Info.Features.ExchangeRelay = true
	k.mu.Unlock()
	active, err := k.activeSession()
	if err != nil {
		t.Fatal(err)
	}
	upstream, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer upstream.Close()
	sender, err := net.DialUDP("udp4", nil, upstream.LocalAddr().(*net.UDPAddr))
	if err != nil {
		t.Fatal(err)
	}
	defer sender.Close()
	u := &exchangeUDP{remote: sender, requested: true, id: [16]byte{1}, key: make([]byte, 32), sent: make(map[uint64]sentPacket)}
	s := &ExchangeSegment{kernel: k, active: active, remaining: 80, ceiling: 80, ticket: wire.RelayTicketResponse{Exp: active.client.now().Unix() + 60}}
	link := &ExchangeTunnel{udp: u, ctx: t.Context(), epoch: 2, drain: true, segment: s, wake: make(chan struct{})}
	for _, data := range []string{"lost", "pass", "third", "late"} {
		if !link.writeDatagram([]byte(data)) {
			t.Fatal("write")
		}
	}
	if s.receipt.UDPUp != 0 || s.remaining != 80 || link.pending != 17 {
		t.Fatal("counted before forwarding")
	}
	ack := func(epoch uint32, seq uint64) []byte {
		return binary.BigEndian.AppendUint64(nil, protocol.ExchangeSequence(epoch, seq))
	}
	if link.acknowledgePackets(append(ack(2, 3), ack(2, 2)...)) != nil || s.receipt.UDPUp != 9 || link.pending != 8 {
		t.Fatal("wrong batch")
	}
	for _, bad := range [][]byte{nil, {1}, ack(2, 2), ack(2, 5), ack(1, 1), ack(3, 1)} {
		if link.acknowledgePackets(bad) == nil || s.receipt.UDPUp != 9 || link.pending != 8 {
			t.Fatal("replay, invalid epoch or fabricated packet accepted")
		}
	}
	link.expirePackets(time.Now().Add(2*time.Second), false)
	if link.pending != 0 || link.acknowledgePackets(ack(2, 4)) != nil || s.receipt.UDPUp != 13 || link.pending != 0 {
		t.Fatal("late ack counted incorrectly")
	}
	data := binary.BigEndian.AppendUint64(binary.BigEndian.AppendUint32(nil, 2), 0)
	if link.drainDatagrams(protocol.ExchangeFrame{Op: protocol.ExchangeSeal, Data: data}) != nil || len(u.sent) != 0 || link.acknowledgePackets(ack(2, 1)) == nil || s.receipt.UDPUp != 13 || s.remaining != 67 {
		t.Fatal("charged a missing packet")
	}
}

func TestExchangeDatagramBoundaryValidation(t *testing.T) {
	packet := func(epoch uint32, n uint64) protocol.ExchangeFrame {
		return protocol.ExchangeFrame{Op: protocol.ExchangeSeal, Data: binary.BigEndian.AppendUint64(binary.BigEndian.AppendUint32(nil, epoch), n)}
	}
	link := &ExchangeTunnel{epoch: 2, segment: &ExchangeSegment{ceiling: 100}}
	if link.drainDatagrams(protocol.ExchangeFrame{Op: protocol.ExchangeSeal}) != nil || link.drainDatagrams(packet(2, 0)) == nil {
		t.Fatal("legacy negotiation")
	}
	link.drain = true
	for _, bad := range []protocol.ExchangeFrame{{Op: protocol.ExchangeSeal}, packet(1, 0), packet(3, 0), packet(2, ^uint64(0)), packet(2, 1)} {
		if link.drainDatagrams(bad) == nil {
			t.Fatal("accepted invalid boundary")
		}
	}
	if link.drainDatagrams(packet(2, 0)) != nil || link.drainDatagrams(packet(2, 0)) == nil {
		t.Fatal("duplicate boundary")
	}
}

func TestExchangePeerRequiresNominationAndRejectsReplays(t *testing.T) {
	id := [16]byte{1}
	p := newExchangePeer(make([]byte, 32), id)
	u := &exchangeUDP{id: id, path: p, assist: true, relay: netip.MustParseAddrPort("203.0.113.4:443")}
	link := &ExchangeTunnel{udp: u}
	if !link.peerCandidates([]byte(`[{"kind":"host","address":"127.0.0.1","port":1},{"kind":"srflx","address":"10.1.1.1","port":3000},{"kind":"srflx","address":"203.0.113.23","port":51000}]`)) || len(p.candidates) != 1 {
		t.Fatal("candidate scope")
	}
	addr := p.candidates[0]
	now := time.Now()
	media := func(seq uint64) []byte { return peerFrame(p.receiveKey, id, 1, peerData, seq, []byte("payload")) }
	if u.peerPayload(media(1), addr, now) != nil {
		t.Fatal("delivered before nomination")
	}
	p.nomination = peerChallenge{addr: addr, sent: now, token: [8]byte{9}}
	wrong := peerFrame(p.receiveKey, id, 1, peerNominateAck, 2, make([]byte, 8))
	u.peerPayload(wrong, addr, now)
	if p.direct.IsValid() {
		t.Fatal("wrong transaction")
	}
	valid := peerFrame(p.receiveKey, id, 1, peerNominateAck, 3, p.nomination.token[:])
	u.peerPayload(valid, addr, now)
	forged := media(4)
	forged[32] ^= 1
	if u.peerPayload(forged, addr, now) != nil || u.peerPayload(media(4), u.relay, now) != nil || string(u.peerPayload(media(5), addr, now)) != "payload" || u.peerPayload(media(5), addr, now) != nil {
		t.Fatal("authentication or replay validation")
	}
}

// A native host stops sending directly after 800 ms without authenticated
// inbound traffic, even while the viewer is receiving video continuously.
func TestExchangeReceiveOnlyKeepsNativeHostNominated(t *testing.T) {
	socket := func() *net.UDPConn {
		conn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { conn.Close() })
		return conn
	}
	host, viewer, relay := socket(), socket(), socket()
	id := [16]byte{1}
	p := newExchangePeer(make([]byte, 32), id)
	u := &exchangeUDP{id: id, assist: true, path: p, remote: viewer, relay: relay.LocalAddr().(*net.UDPAddr).AddrPort(), key: make([]byte, 32)}
	link := &ExchangeTunnel{udp: u}
	start := time.Now()
	p.direct = host.LocalAddr().(*net.UDPAddr).AddrPort()
	p.seen, p.next = start, start.Add(time.Second)
	if err := host.SetReadDeadline(start.Add(2 * time.Second)); err != nil {
		t.Fatal(err)
	}
	var packet [128]byte
	for i := 1; i <= 12; i++ {
		now := start.Add(time.Duration(i) * 250 * time.Millisecond)
		u.peerPayload(peerFrame(p.receiveKey, id, 1, peerData, uint64(i), []byte("frame")), p.direct, now)
		link.probePeer(now)
		n, from, err := host.ReadFromUDP(packet[:])
		if err != nil || n != 72 || from.Port != viewer.LocalAddr().(*net.UDPAddr).Port {
			t.Fatalf("tick %d: missing direct keepalive: %v", i, err)
		}
		want := peerCheck
		if i%4 == 0 {
			want = peerNominate
		}
		if packet[5] != want || link.pending != 0 || len(u.sent) != 0 {
			t.Fatalf("tick %d: unexpected or billable probe", i)
		}
	}
	link.probePeer(p.seen.Add(3 * time.Second))
	if p.direct.IsValid() {
		t.Fatal("silent path retained without authenticated responses")
	}
}
