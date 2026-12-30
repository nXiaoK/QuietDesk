package relay

import (
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"sync"
	"time"
)

// Budget covers both directions and every connection of one segment.
type Budget struct {
	mu                         sync.Mutex
	expires, remaining, flight int64
	totals                     [4]int64
	packets                    [32]byte
}

func NewBudget(limit, expires int64) *Budget { return &Budget{remaining: limit, expires: expires} }
func (b *Budget) Take(n int, udp bool) int {
	b.mu.Lock()
	defer b.mu.Unlock()
	if n <= 0 || b.remaining <= 0 || time.Now().Unix() >= b.expires || udp && int64(n) > b.remaining {
		return 0
	}
	size := min(int64(n), b.remaining)
	b.remaining -= size
	b.flight += size
	return int(size)
}
func (b *Budget) Finish(taken, n int, side byte, udp bool, id [16]byte, seq uint64) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if side > 1 || taken <= 0 || int64(taken) > b.flight || n < 0 || n > taken {
		b.expires = 0
		return
	}
	b.flight -= int64(taken)
	b.remaining += int64(taken - n)
	if n == 0 {
		return
	}
	if udp {
		side += 2
		data := append(id[:], side)
		data = binary.BigEndian.AppendUint64(data, seq)
		data = binary.BigEndian.AppendUint64(data, uint64(n))
		h := sha256.Sum256(data)
		for i, v := range h {
			b.packets[i] ^= v
		}
	}
	b.totals[side] += int64(n)
}
func (b *Budget) Snapshot() ([4]int64, string, bool) {
	b.mu.Lock()
	defer b.mu.Unlock()
	data := b.packets[:]
	for _, n := range b.totals {
		data = binary.BigEndian.AppendUint64(data, uint64(n))
	}
	hash := sha256.Sum256(data)
	return b.totals, hex.EncodeToString(hash[:]), b.flight == 0 && (b.remaining == 0 || time.Now().Unix() >= b.expires)
}
