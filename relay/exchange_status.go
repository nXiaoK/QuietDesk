package relay

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"encoding/json"
	"io"
	"net/http"
	"strings"
	"time"
)

const ExchangeStatusPath = "/api/v1/relay/exchange/status"
const MaxStatusLeases = 128

type ExchangeStatus struct {
	Node, Boot string
	Leases     []string
	Signature  []byte
}

func (s ExchangeStatus) payload() []byte {
	s.Signature = nil
	raw, _ := json.Marshal(s)
	return append([]byte("QuietDesk exchange status v1\n"), raw...)
}
func (s ExchangeStatus) Verify(key ed25519.PublicKey) bool {
	return len(key) == ed25519.PublicKeySize && ed25519.Verify(key, s.payload(), s.Signature)
}
func (s *ExchangeStatus) Sign(key ed25519.PrivateKey) { s.Signature = ed25519.Sign(key, s.payload()) }

func (r *usageReporter) checkExchange(ctx context.Context, book *meterBook) {
	book.mu.Lock()
	var active []*ticketMeter
	for _, m := range book.meters {
		if m.budget != nil && !m.spooled {
			if _, _, done := m.budget.Snapshot(); !done {
				active = append(active, m)
			}
		}
	}
	book.mu.Unlock()
	for len(active) > 0 {
		n := min(MaxStatusLeases, len(active))
		r.checkBatch(ctx, active[:n])
		active = active[n:]
		if ctx.Err() != nil {
			return
		}
	}
}

// A failed poll never extends a lease. Expiry and the byte cap are enforced
// without network access. A stop is terminal for this boot and lease.
func (r *usageReporter) checkBatch(ctx context.Context, batch []*ticketMeter) {
	status := ExchangeStatus{Node: r.node, Boot: r.boot}
	for _, m := range batch {
		status.Leases = append(status.Leases, m.ticket.Lease)
	}
	status.Sign(ExchangeKey(r.key))
	raw, _ := json.Marshal(status)
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, strings.TrimSuffix(r.url, UsagePath)+ExchangeStatusPath, bytes.NewReader(raw))
	if err != nil {
		return
	}
	req.Header.Set("Content-Type", "application/json")
	res, err := r.client.Do(req)
	if err != nil {
		return
	}
	defer res.Body.Close()
	if res.StatusCode != http.StatusOK {
		return
	}
	data, err := io.ReadAll(io.LimitReader(res.Body, 4097))
	var stop []bool
	if err != nil || len(data) > 4096 || json.Unmarshal(data, &stop) != nil || len(stop) != len(batch) {
		return
	}
	for i, v := range stop {
		if v {
			batch[i].budget.stop()
		}
	}
}
func (b *Budget) stop() { b.mu.Lock(); b.expires = 0; b.mu.Unlock() }
func (r *usageReporter) watchExchange(ctx context.Context, book *meterBook) {
	ticker := time.NewTicker(time.Second)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			r.checkExchange(ctx, book)
		}
	}
}
