package relay

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"net"
	"time"
)

const (
	MaxExchangeEpoch    = 1<<24 - 1
	maxExchangeSequence = 1<<40 - 1
)

// Only the negotiated viewer side uses a full QDR1 sequence with an epoch.
// A late UDP packet cannot be attributed to a replacement TCP/UDP budget.
// Hosts keep their original keys, NAT bindings and sequence space.
func ExchangeSequence(epoch uint32, sequence uint64) uint64 {
	if epoch == 0 || epoch > MaxExchangeEpoch || sequence == 0 || sequence > maxExchangeSequence {
		return 0
	}
	return uint64(epoch)<<40 | sequence
}
func ExchangeSequenceValid(epoch uint32, sequence uint64) bool {
	return epoch != 0 && uint32(sequence>>40) == epoch && sequence&maxExchangeSequence != 0
}

func (l *exchangeLink) requestRoom() {
	l.rollover.Store(true)
	select {
	case l.exhausted <- struct{}{}:
	default:
	}
}

// Only the small registration and heartbeat messages use this control pipe.
// Media still travels as authenticated datagrams on the real UDP listener.
func (l *exchangeLink) serveDatagram() {
	s := l.server
	select {
	case s.slots <- struct{}{}:
		defer func() { <-s.slots }()
	default:
		s.slotRejections.Add(1)
		l.send(ExchangeFrame{Op: ExchangeUDPUnavailable})
		return
	}
	a, b := net.Pipe()
	done := make(chan struct{})
	go func() {
		defer close(done)
		defer b.Close()
		s.openDatagram(b, Message{DeviceID: l.identity.targetDevice, Assist: l.assist != nil}, s.ticketHosts, nil, l)
	}()
	stop := context.AfterFunc(l.ctx, func() { a.Close() })
	defer func() {
		stop()
		a.Close()
		<-done
		if l.ctx.Err() == nil {
			l.send(ExchangeFrame{Op: ExchangeUDPUnavailable})
		}
	}()
	ready, err := ReadMessage(a)
	if err != nil || ready.Op != "datagramReady" || len(ready.DatagramID) != 16 || len(ready.DatagramKey) != 32 || ready.UDPPort < 1 || ready.UDPPort > 65535 {
		return
	}
	data := append(ready.DatagramID[:16:16], ready.DatagramKey...)
	data = binary.BigEndian.AppendUint16(data, uint16(ready.UDPPort))
	if !l.send(ExchangeFrame{Op: ExchangeUDPReady, Data: data}) {
		return
	}
	// Candidate notifications and pongs share the control pipe. Keep a
	// reader active while writing, including during a concurrent NAT rebind.
	messages := make(chan Message)
	readCtx, stopRead := context.WithCancel(l.ctx)
	defer stopRead()
	go func() {
		defer close(messages)
		for {
			msg, e := ReadMessage(a)
			if e != nil {
				return
			}
			select {
			case messages <- msg:
			case <-readCtx.Done():
				return
			}
		}
	}()
	tick := time.NewTicker(max(time.Millisecond, min(5*time.Second, s.cfg.IdleTimeout/2)))
	defer tick.Stop()
	consented := false
	for {
		select {
		case <-l.ctx.Done():
			return
		case <-done:
			return
		case <-l.assist:
			if ready.Assist {
				if WriteMessage(a, Message{Op: "assist", DatagramID: ready.DatagramID}) != nil {
					return
				}
				consented = true
			}
		case msg, ok := <-messages:
			if !ok {
				return
			}
			if msg.Op == "pong" {
				continue
			}
			if !consented || msg.Op != "peerCandidates" {
				return
			}
			data, err := json.Marshal(msg.Candidates)
			if err != nil || !l.send(ExchangeFrame{Op: ExchangePeerCandidates, Data: data}) {
				return
			}
		case <-tick.C:
			if WriteMessage(a, Message{Op: "ping"}) != nil {
				return
			}
		}
	}
}
