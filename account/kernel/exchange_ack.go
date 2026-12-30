package kernel

import (
	"encoding/binary"
	"time"

	protocol "quietdesk/relay"
)

type sentPacket struct {
	size     int
	at       time.Time
	released bool
}

// Holding the tunnel lock, release upload capacity on loss. Keep only a
// bounded set of packet metadata for late acknowledgements. No payloads
// are copied and an expired, unauthenticated or unknown ack cannot charge.
func (t *ExchangeTunnel) expirePackets(now time.Time, seal bool) {
	if t.udp == nil || len(t.udp.sent) == 0 {
		return
	}
	wake := false
	for seq, p := range t.udp.sent {
		age := now.Sub(p.at)
		if !p.released && (seal || age >= time.Second) {
			t.pending -= int64(p.size)
			p.released = true
			t.udp.sent[seq] = p
			wake = true
		}
		if seal || age >= 10*time.Second {
			delete(t.udp.sent, seq)
		}
	}
	if wake {
		t.signal()
	}
}

// The TLS peer supplies only sequence numbers. Each must match a successful
// local send in this epoch. Consume its independent length at most once.
func (t *ExchangeTunnel) acknowledgePackets(data []byte) error {
	t.mu.Lock()
	defer t.mu.Unlock()
	u := t.udp
	if u == nil || u.sent == nil || t.paused || t.draining || len(data) == 0 || len(data)%8 != 0 || len(data) > 8*protocol.ExchangeMaxPacketAcks {
		return protocol.ErrExchangeFrame
	}
	for len(data) > 0 {
		seq := binary.BigEndian.Uint64(data)
		data = data[8:]
		p, ok := u.sent[seq]
		if !ok || !protocol.ExchangeSequenceValid(t.epoch, seq) {
			return protocol.ErrExchangeFrame
		}
		delete(u.sent, seq)
		if !p.released {
			t.pending -= int64(p.size)
		}
		if _, err := t.segment.Transfer(p.size, false, true, u.id, seq, func(n int) (int, error) { return n, nil }); err != nil {
			return err
		}
	}
	t.signal()
	return nil
}
