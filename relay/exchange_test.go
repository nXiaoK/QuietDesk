package relay

import (
	"bytes"
	"crypto/ed25519"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

func TestExchangeConcurrentBudget(t *testing.T) {
	b := NewBudget(100, time.Now().Unix()+60)
	if b.Take(120, true) != 0 || b.Take(80, false) != 80 {
		t.Fatal("packet boundary")
	}
	b.Finish(80, 30, 0, false, [16]byte{}, 0)
	var wg sync.WaitGroup
	for i := range 40 {
		wg.Go(func() {
			n := b.Take(8, i%3 == 0)
			if n > 0 {
				b.Finish(n, n, byte(i%2), i%3 == 0, [16]byte{}, uint64(i))
			}
		})
	}
	wg.Wait()
	counts, _, done := b.Snapshot()
	if !done || counts[0]+counts[1]+counts[2]+counts[3] != 100 || b.Take(1, false) != 0 {
		t.Fatal(counts)
	}
	if NewBudget(1, time.Now().Unix()).Take(1, false) != 0 {
		t.Fatal("expired")
	}
}
func TestExchangeLiveCapAndReceipt(t *testing.T) {
	testLiveReceipt(t, false)
}

func TestEnrolledExchangeWithoutManagedReports(t *testing.T) {
	testLiveReceipt(t, true)
}

func testLiveReceipt(t *testing.T, enrolled bool) {
	cfg, host, _ := testMeterTickets(t, 0, false)
	private := ExchangeKey(randomKey(t))
	cfg.TicketKeys["exchange"] = private.Public().(ed25519.PublicKey)
	cfg.ExchangeOnly = enrolled
	cfg.UsageKey = randomKey(t)
	lease, _ := NewUsageID()
	var managedCalls atomic.Int32
	polled := make(chan struct{}, 1)
	receipts := make(chan SignedReceipt, 4)
	api := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case HeartbeatPath, UsagePath:
			managedCalls.Add(1)
		case ExchangeStatusPath:
			var status ExchangeStatus
			if json.NewDecoder(r.Body).Decode(&status) == nil && status.Verify(ExchangeKey(cfg.UsageKey).Public().(ed25519.PublicKey)) && len(status.Leases) == 1 && status.Leases[0] == lease {
				select {
				case polled <- struct{}{}:
				default:
				}
			}
			_ = json.NewEncoder(w).Encode([]bool{false})
			return
		}
		if r.URL.Path != ExchangePath {
			w.WriteHeader(404)
			return
		}
		var receipt SignedReceipt
		if json.NewDecoder(r.Body).Decode(&receipt) != nil {
			w.WriteHeader(400)
			return
		}
		receipts <- receipt
		w.WriteHeader(204)
	}))
	t.Cleanup(api.Close)
	cfg.StatePath = filepath.Join(t.TempDir(), "state")
	cfg.UsageURL = api.URL + UsagePath
	cfg.usageClient = api.Client()
	f := newFixture(t, cfg)
	reg, id := registerMeterHost(t, f, host)
	claims := relayTicket{Version: 2, KID: "exchange", Issuer: cfg.TicketIssuer, Node: cfg.NodeID, Kind: "viewer", Device: ticketViewerDevice, Expires: time.Now().Unix() + 60, Kbps: new(int64), Lease: lease, Boot: f.server.reporter.boot, Generation: 1, Ceiling: 110}
	claims.Target, _ = json.Marshal(ticketHostDevice)
	data, _ := json.Marshal(claims)
	token := "QDT1." + ticketB64.EncodeToString(data) + "." + ticketB64.EncodeToString(ed25519.Sign(private, append([]byte(ticketLabel), data...)))
	v, h := openMeterCircuit(t, f, reg, id, host, token)
	if _, err := v.Write(bytes.Repeat([]byte{1}, 30)); err != nil {
		t.Fatal(err)
	}
	if _, err := io.ReadFull(h, make([]byte, 30)); err != nil {
		t.Fatal(err)
	}
	if enrolled {
		select {
		case <-polled:
		case <-time.After(4 * time.Second):
			t.Fatal("no signed lease poll")
		}
	}
	v2, h2 := openMeterCircuit(t, f, reg, id, host, token)
	if _, err := h2.Write(bytes.Repeat([]byte{2}, 100)); err != nil {
		t.Fatal(err)
	}
	v2.SetReadDeadline(time.Now().Add(3 * time.Second))
	got, _ := io.ReadAll(v2)
	if len(got) != 80 {
		t.Fatal(len(got))
	}
	select {
	case s := <-receipts:
		if !s.Verify(ExchangeKey(cfg.UsageKey).Public().(ed25519.PublicKey)) || s.Receipt.TCPUp != 30 || s.Receipt.TCPDown != 80 || !s.Receipt.Final {
			t.Fatal("receipt")
		}
	case <-time.After(5 * time.Second):
		t.Fatal("no durable receipt")
	}
	f.server.Close()
	if enrolled != (managedCalls.Load() == 0) {
		t.Fatalf("enrolled=%v managed requests=%d including shutdown", enrolled, managedCalls.Load())
	}
}

func TestExchangeStopPreservesInflight(t *testing.T) {
	seed := randomKey(t)
	boot, err := NewUsageID()
	if err != nil {
		t.Fatal(err)
	}
	lease, err := NewUsageID()
	if err != nil {
		t.Fatal(err)
	}
	api := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var status ExchangeStatus
		if r.URL.Path != ExchangeStatusPath || json.NewDecoder(r.Body).Decode(&status) != nil || !status.Verify(ExchangeKey(seed).Public().(ed25519.PublicKey)) || status.Boot != boot || len(status.Leases) != 1 || status.Leases[0] != lease {
			w.WriteHeader(403)
			return
		}
		_ = json.NewEncoder(w).Encode([]bool{true})
	}))
	defer api.Close()
	reporter := usageReporter{node: "rfixture", boot: boot, key: seed, url: api.URL + UsagePath, client: api.Client()}
	meter := &ticketMeter{ticket: relayTicket{Lease: lease}, budget: NewBudget(500, time.Now().Unix()+30)}
	if meter.budget.Take(20, false) != 20 {
		t.Fatal("initial grant")
	}
	reporter.checkBatch(t.Context(), []*ticketMeter{meter})
	if meter.budget.Take(1, false) != 0 {
		t.Fatal("accepted after revoke")
	}
	if _, _, done := meter.budget.Snapshot(); done {
		t.Fatal("lost in-flight write")
	}
	meter.budget.Finish(20, 11, 0, false, [16]byte{}, 0)
	if n, _, done := meter.budget.Snapshot(); !done || n[0] != 11 {
		t.Fatal(n, done)
	}
}
