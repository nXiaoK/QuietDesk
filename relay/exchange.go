package relay

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/json"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"
)

const ExchangePath = "/api/v1/relay/receipts/node"

type ExchangeReceipt struct {
	Lease                          string
	Sequence                       int64
	Boot                           string
	TCPUp, TCPDown, UDPUp, UDPDown int64
	Digest                         string
	Final                          bool
}
type SignedReceipt struct {
	Node       string
	Generation int64
	Receipt    ExchangeReceipt
	Signature  []byte
}

func (s SignedReceipt) payload() []byte {
	s.Signature = nil
	data, _ := json.Marshal(s)
	return append([]byte("QuietDesk exchange receipt v1\n"), data...)
}
func (s SignedReceipt) Verify(key ed25519.PublicKey) bool {
	return len(key) == ed25519.PublicKeySize && ed25519.Verify(key, s.payload(), s.Signature)
}
func ExchangeKey(seed []byte) ed25519.PrivateKey {
	h := sha256.Sum256(append([]byte("QuietDesk exchange signing v1\n"), seed...))
	return ed25519.NewKeyFromSeed(h[:])
}
func ExchangeChallenge(node, boot, nonce string) []byte {
	return []byte("QuietDesk exchange challenge v1\n" + node + "\n" + boot + "\n" + nonce)
}

// The server only accepts a ticket for this process's random boot. A crash
// cannot reset a budget. A missing final record leaves the reservation in review.
func (r *usageReporter) spool(book *meterBook, dir string) {
	book.mu.Lock()
	var meters []*ticketMeter
	for _, m := range book.meters {
		if m.budget != nil && !m.spooled {
			meters = append(meters, m)
		}
	}
	book.mu.Unlock()
	for _, m := range meters {
		totals, digest, done := m.budget.Snapshot()
		if !done {
			continue
		}
		t := m.ticket
		signed := SignedReceipt{Node: r.node, Generation: t.Generation, Receipt: ExchangeReceipt{t.Lease, 1, t.Boot, totals[0], totals[1], totals[2], totals[3], digest, true}}
		signed.Signature = ed25519.Sign(ExchangeKey(r.key), signed.payload())
		data, _ := json.Marshal(signed)
		if os.MkdirAll(dir, 0700) != nil {
			return
		}
		f, err := os.CreateTemp(dir, "pending-")
		if err != nil {
			return
		}
		_, err = f.Write(data)
		if err == nil {
			err = f.Sync()
		}
		closeErr := f.Close()
		if err != nil || closeErr != nil || os.Rename(f.Name(), filepath.Join(dir, t.Lease+".json")) != nil {
			os.Remove(f.Name())
			return
		}
		book.mu.Lock()
		m.spooled = true
		book.mu.Unlock()
	}
}
func (r *usageReporter) flush(ctx context.Context, dir string) {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return
	}
	for _, entry := range entries {
		name := entry.Name()
		if !strings.HasSuffix(name, ".json") || !ValidUsageID(strings.TrimSuffix(name, ".json")) {
			continue
		}
		path := filepath.Join(dir, name)
		data, err := ReadPrivateFile(path, 4096)
		if err != nil {
			continue
		}
		req, err := http.NewRequestWithContext(ctx, http.MethodPost, strings.TrimSuffix(r.url, UsagePath)+ExchangePath, bytes.NewReader(data))
		if err != nil {
			return
		}
		req.Header.Set("Content-Type", "application/json")
		res, err := r.client.Do(req)
		if err != nil {
			return
		}
		res.Body.Close()
		if res.StatusCode == http.StatusNoContent {
			os.Remove(path)
		}
	}
}
func (r *usageReporter) exchangeLoop(ctx context.Context, book *meterBook, dir string) {
	tick := time.NewTicker(time.Second)
	defer tick.Stop()
	for {
		r.spool(book, dir)
		r.flush(ctx, dir)
		select {
		case <-ctx.Done():
			return
		case <-tick.C:
		case <-r.wakeExchange:
		}
	}
}
