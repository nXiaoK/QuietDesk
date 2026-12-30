package relay

import (
	"bytes"
	"net"
	"slices"
	"testing"
	"time"
)

func TestExchangeLinkIgnoresLateDatagrams(t *testing.T) {
	f := newLinkedFixture(t)
	c := f.start(t, f.ticket(10, 1))
	sendExchange(t, c, ExchangeUDP, 0, nil)
	host := read(t, f.reg, "incomingDatagram")
	id := [16]byte(host.DatagramID)
	socket := func() *net.UDPConn {
		u, e := net.DialUDP("udp", nil, f.udpAddress)
		if e != nil {
			t.Fatal(e)
		}
		t.Cleanup(func() { u.Close() })
		u.SetDeadline(time.Now().Add(3 * time.Second))
		return u
	}
	a, b := socket(), socket()
	send := func(u *net.UDPConn, side byte, seq uint64, pay, key []byte) {
		data, err := EncodeDatagram(Datagram{Side: side, Sequence: seq, ID: id, Payload: pay}, key)
		if err != nil {
			t.Fatal(err)
		}
		if _, err = u.Write(data); err != nil {
			t.Fatal(err)
		}
	}
	receive := func(want string) {
		data := make([]byte, 2048)
		n, e := b.Read(data)
		if e != nil {
			t.Fatal(e)
		}
		p, e := DecodeDatagram(data[:n], host.DatagramKey)
		if e != nil || string(p.Payload) != want {
			t.Fatal("stale packet reached host", e)
		}
	}
	send(b, 1, 1, nil, host.DatagramKey)
	ready := recvExchange(t, c, ExchangeUDPReady, 0)
	if !bytes.Equal(ready[:16], id[:]) {
		t.Fatal("wrong lease")
	}
	key := ready[16:48]
	send(a, 0, ExchangeSequence(1, 1), []byte("first-ten!"), key)
	receive("first-ten!")
	recvExchange(t, c, ExchangeSeal, 0)
	sendExchange(t, c, ExchangeRenew, 0, []byte(f.ticket(5, 1)))
	recvExchange(t, c, ExchangeResumed, 0)
	for _, seq := range []uint64{ExchangeSequence(1, 2), ExchangeSequence(3, 1), ExchangeSequence(1, 1)} {
		send(a, 0, seq, []byte("old"), key)
	}
	send(a, 0, ExchangeSequence(2, 2), []byte("fresh"), key)
	receive("fresh")
	recvExchange(t, c, ExchangeSeal, 0)
	sendExchange(t, c, ExchangeFinish, 0, nil)
	recvExchange(t, c, ExchangeDone, 0)
	if f.server.Snapshot().ForwardedDatagramBytes != 15 {
		t.Fatal("wrong byte total")
	}
}

func TestExchangeDatagramEpoch(t *testing.T) {
	var w ReplayWindow
	for _, epoch := range []uint32{1, 2, MaxExchangeEpoch} {
		seq := ExchangeSequence(epoch, 8)
		if !ExchangeSequenceValid(epoch, seq) || ExchangeSequenceValid(epoch+1, seq) || ExchangeSequenceValid(epoch-1, seq) || !w.Accept(seq) || w.Accept(seq) || !w.Accept(ExchangeSequence(epoch, 6)) {
			t.Fatal("ambiguous epoch", epoch)
		}
	}
	if ExchangeSequence(1, maxExchangeSequence+1) != 0 || ExchangeSequence(0, 1) != 0 || ExchangeSequence(MaxExchangeEpoch+1, 1) != 0 || ExchangeSequence(1, 0) != 0 || ExchangeSequenceValid(1, 1<<40) {
		t.Fatal("accepted overflow")
	}
}

func TestExchangeAssistNegotiation(t *testing.T) {
	f := newLinkedFixture(t)
	ticket := f.ticket(100, 1)
	c := f.dial(t)
	write(t, c, Message{Op: "exchange", DeviceID: ticketHostDevice, Ticket: &ticket, Capabilities: []string{ExchangeLinkCapability, ExchangeAssistCapability}})
	if !slices.Contains(read(t, c, "exchangeReady").Capabilities, ExchangeAssistCapability) {
		t.Fatal("assist not negotiated")
	}
	sendExchange(t, c, ExchangeUDP, 0, nil)
	host := read(t, f.reg, "incomingDatagram")
	if host.Assist {
		t.Fatal("viewer overrode legacy host consent")
	}
	b, err := net.DialUDP("udp", nil, f.udpAddress)
	if err != nil {
		t.Fatal(err)
	}
	defer b.Close()
	binding, err := EncodeDatagram(Datagram{Side: 1, Sequence: 1, ID: [16]byte(host.DatagramID)}, host.DatagramKey)
	if err != nil {
		t.Fatal(err)
	}
	if _, err = b.Write(binding); err != nil {
		t.Fatal(err)
	}
	recvExchange(t, c, ExchangeUDPReady, 0)
	sendExchange(t, c, ExchangeAssist, 0, nil)
	sendExchange(t, c, ExchangeFinish, 0, nil)
	recvExchange(t, c, ExchangeDone, 0)
	select {
	case receipt := <-f.receipts:
		if receipt.Receipt.UDPUp != 0 || receipt.Receipt.UDPDown != 0 || f.server.Snapshot().ForwardedDatagramBytes != 0 {
			t.Fatal("control traffic entered meter")
		}
	case <-time.After(3 * time.Second):
		t.Fatal("receipt timeout")
	}
}
