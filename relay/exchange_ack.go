package relay

import (
	"encoding/binary"
	"sync"
)

// Each acknowledgment identifies a datagram the relay actually forwarded.
// It carries no claimed length. A viewer must match it to its own sends.
// The forwarding socket never waits on a TLS write.
type packetAcks struct {
	ackMu    sync.Mutex
	ackReady chan struct{}
	flight   int
	ackData  []byte
}

func (a *packetAcks) reserveAck() bool {
	a.ackMu.Lock()
	defer a.ackMu.Unlock()
	if a.flight+len(a.ackData)/8 >= ExchangeMaxPacketAcks {
		return false
	}
	a.flight++
	return true
}

func (a *packetAcks) finishAck(seq uint64, success bool) {
	a.ackMu.Lock()
	defer a.ackMu.Unlock()
	a.flight--
	if !success {
		return
	}
	a.ackData = binary.BigEndian.AppendUint64(a.ackData, seq)
	select {
	case a.ackReady <- struct{}{}:
	default:
	}
}

// Caller holds the gate. The last batch is ordered before the seal, even
// when a client finishes before the background writer has been scheduled.
func (l *exchangeLink) flushAcks() bool {
	if l.ackReady == nil {
		return true
	}
	l.ackMu.Lock()
	data := l.ackData
	l.ackData = nil
	l.ackMu.Unlock()
	return len(data) == 0 || l.send(ExchangeFrame{Op: ExchangePacketAcks, Data: data})
}
