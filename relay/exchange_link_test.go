package relay

import (
	"bytes"
	"crypto/ed25519"
	"encoding/binary"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"testing"
	"time"
)

func TestExchangeFrameLimits(t *testing.T) {
	bad := []ExchangeFrame{{}, {Op: ExchangePacketAcks, Data: make([]byte, 7)}, {Op: ExchangePacketAcks, Data: make([]byte, 8*ExchangeMaxPacketAcks+8)}, {Op: ExchangePacketAcks, Stream: 4, Data: make([]byte, 8)}, {Op: ExchangeSeal, Data: make([]byte, 13)}, {Op: ExchangeDone, Data: make([]byte, 11)}, {Op: ExchangeDone, Stream: 1, Data: make([]byte, 12)}, {Op: ExchangeRenew, Data: make([]byte, maxTicketBytes+1)}, {Op: ExchangeUpload, Stream: 1}, {Op: ExchangeDownload, Stream: 1, Data: make([]byte, ExchangeMaxChunk+1)}, {Op: ExchangeClose}, {Op: ExchangeAck, Stream: 4, Data: []byte{1}}, {Op: ExchangeFinish, Stream: 1}}
	for _, frame := range bad {
		if WriteExchangeFrame(io.Discard, frame) == nil {
			t.Fatal("invalid header")
		}
		var h [7]byte
		h[0] = byte(frame.Op)
		binary.BigEndian.PutUint32(h[1:], frame.Stream)
		binary.BigEndian.PutUint16(h[5:], uint16(len(frame.Data)))
		if _, err := ReadExchangeFrame(bytes.NewReader(h[:])); err != ErrExchangeFrame {
			t.Fatal("read invalid length", err)
		}
	}
	good := ExchangeFrame{Op: ExchangeUpload, Stream: 3, Data: bytes.Repeat([]byte{22}, ExchangeMaxChunk)}
	var buf bytes.Buffer
	if err := WriteExchangeFrame(&buf, good); err != nil {
		t.Fatal(err)
	}
	m, err := ReadExchangeFrame(&buf)
	if err != nil || m.Op != good.Op || m.Stream != good.Stream || !bytes.Equal(m.Data, good.Data) {
		t.Fatal("round trip")
	}
}

func TestExchangeAcknowledgmentQueue(t *testing.T) {
	a := packetAcks{ackReady: make(chan struct{}, 1)}
	for range ExchangeMaxPacketAcks {
		if !a.reserveAck() {
			t.Fatal("unexpected limit")
		}
	}
	if a.reserveAck() {
		t.Fatal("unbounded queue")
	}
	a.finishAck(123, false)
	if len(a.ackData) > 0 || !a.reserveAck() {
		t.Fatal("acknowledged failed send")
	}
	for i := range ExchangeMaxPacketAcks {
		a.finishAck(uint64(i+1), true)
	}
	if a.reserveAck() || len(a.ackData) != 8*ExchangeMaxPacketAcks || len(a.ackReady) != 1 || binary.BigEndian.Uint64(a.ackData) != 1 {
		t.Fatal("invalid batch")
	}
}

type linkedFixture struct {
	*fixture
	cfg          Config
	private      ed25519.PrivateKey
	host         string
	reg          net.Conn
	registration string
	receipts     chan SignedReceipt
}

func newLinkedFixture(t *testing.T) *linkedFixture {
	t.Helper()
	cfg, host, _ := testMeterTickets(t, 0, false)
	f := &linkedFixture{private: ExchangeKey(randomKey(t)), host: host, receipts: make(chan SignedReceipt, 16)}
	cfg.TicketKeys["exchange"] = f.private.Public().(ed25519.PublicKey)
	api := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != ExchangePath {
			w.WriteHeader(404)
			return
		}
		var receipt SignedReceipt
		if json.NewDecoder(r.Body).Decode(&receipt) != nil {
			w.WriteHeader(400)
			return
		}
		f.receipts <- receipt
		w.WriteHeader(204)
	}))
	t.Cleanup(api.Close)
	cfg.StatePath = filepath.Join(t.TempDir(), "state")
	cfg.UsageURL = api.URL + UsagePath
	cfg.UsageKey = randomKey(t)
	cfg.usageClient = api.Client()
	f.cfg = cfg
	f.fixture = newFixture(t, cfg)
	f.reg, f.registration = registerMeterHost(t, f.fixture, host)
	return f
}
func (f *linkedFixture) ticket(ceiling, generation int64) string {
	id, _ := NewUsageID()
	c := relayTicket{Version: 2, KID: "exchange", Issuer: f.cfg.TicketIssuer, Node: f.cfg.NodeID, Kind: "viewer", Device: ticketViewerDevice, Expires: time.Now().Unix() + 60, Kbps: new(int64), Lease: id, Boot: f.server.reporter.boot, Generation: generation, Ceiling: ceiling}
	c.Target, _ = json.Marshal(ticketHostDevice)
	data, _ := json.Marshal(c)
	return "QDT1." + ticketB64.EncodeToString(data) + "." + ticketB64.EncodeToString(ed25519.Sign(f.private, append([]byte(ticketLabel), data...)))
}
func (f *linkedFixture) start(t *testing.T, ticket string) net.Conn {
	t.Helper()
	c := f.dial(t)
	write(t, c, Message{Op: "exchange", DeviceID: ticketHostDevice, Ticket: &ticket, Capabilities: []string{ExchangeLinkCapability}})
	read(t, c, "exchangeReady")
	return c
}
func sendExchange(t *testing.T, c net.Conn, op ExchangeOp, id uint32, data []byte) {
	t.Helper()
	if err := WriteExchangeFrame(c, ExchangeFrame{Op: op, Stream: id, Data: data}); err != nil {
		t.Fatal(err)
	}
}
func recvExchange(t *testing.T, c net.Conn, op ExchangeOp, id uint32) []byte {
	t.Helper()
	frame, err := ReadExchangeFrame(c)
	if err != nil || frame.Op != op || frame.Stream != id {
		t.Fatalf("expected %d/%d got %d/%d err=%v", op, id, frame.Op, frame.Stream, err)
	}
	return frame.Data
}
func (f *linkedFixture) connect(t *testing.T, c net.Conn, id uint32) net.Conn {
	t.Helper()
	sendExchange(t, c, ExchangeOpen, id, nil)
	peer := f.dial(t)
	incoming := read(t, f.reg, "incoming")
	write(t, peer, Message{Op: "accept", DeviceID: ticketHostDevice, Ticket: &f.host, Registration: f.registration, CircuitID: incoming.CircuitID})
	read(t, peer, "ready")
	recvExchange(t, c, ExchangeReady, id)
	return peer
}
func (f *linkedFixture) receipt(t *testing.T, up, down int64) {
	t.Helper()
	select {
	case receipt := <-f.receipts:
		r := receipt.Receipt
		if !receipt.Verify(ExchangeKey(f.cfg.UsageKey).Public().(ed25519.PublicKey)) || r.TCPUp != up || r.TCPDown != down || !r.Final {
			t.Fatal("receipt", r.TCPUp, r.TCPDown)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("no linked receipt")
	}
}

func TestExchangeLinkRenewsAcrossExistingSockets(t *testing.T) {
	f := newLinkedFixture(t)
	first := f.ticket(110, 1)
	c := f.start(t, first)
	x, y := f.connect(t, c, 1), f.connect(t, c, 2)
	replay := f.dial(t)
	write(t, replay, Message{Op: "connect", DeviceID: ticketHostDevice, Ticket: &first})
	read(t, replay, "error")
	replay.Close()
	payload := bytes.Repeat([]byte{11}, 70)
	sendExchange(t, c, ExchangeUpload, 1, payload)
	got := make([]byte, 70)
	if _, err := io.ReadFull(x, got); err != nil || !bytes.Equal(got, payload) {
		t.Fatal("upload mismatch", err)
	}
	if binary.BigEndian.Uint32(recvExchange(t, c, ExchangeAck, 1)) != 70 {
		t.Fatal("wrong ack")
	}
	if _, err := y.Write(payload); err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(recvExchange(t, c, ExchangeDownload, 2), payload[:40]) {
		t.Fatal("forwarded past cap")
	}
	recvExchange(t, c, ExchangeSeal, 0)
	f.receipt(t, 70, 40)
	sendExchange(t, c, ExchangeRenew, 0, []byte(f.ticket(62, 1)))
	recvExchange(t, c, ExchangeResumed, 0)
	if !bytes.Equal(recvExchange(t, c, ExchangeDownload, 2), payload[40:]) {
		t.Fatal("lost tail on renewal")
	}
	sendExchange(t, c, ExchangeUpload, 1, payload)
	if binary.BigEndian.Uint32(recvExchange(t, c, ExchangeAck, 1)) != 32 {
		t.Fatal("ack beyond cap")
	}
	recvExchange(t, c, ExchangeSeal, 0)
	f.receipt(t, 32, 30)
	sendExchange(t, c, ExchangeRenew, 0, []byte(f.ticket(100, 1)))
	recvExchange(t, c, ExchangeResumed, 0)
	if binary.BigEndian.Uint32(recvExchange(t, c, ExchangeAck, 1)) != 38 {
		t.Fatal("bad tail after renewal")
	}
	if _, err := io.ReadFull(x, got); err != nil || !bytes.Equal(got, payload) {
		t.Fatal("upload lost on renewal", err)
	}
	sendExchange(t, c, ExchangeClose, 1, nil)
	recvExchange(t, c, ExchangeClosed, 1)
	sendExchange(t, c, ExchangeClose, 2, nil)
	recvExchange(t, c, ExchangeClosed, 2)
	sendExchange(t, c, ExchangeFinish, 0, nil)
	recvExchange(t, c, ExchangeDone, 0)
	f.receipt(t, 38, 0)
}

func TestExchangeLinkRejectsStaleOrDifferentRenewals(t *testing.T) {
	for _, test := range []string{"replay", "generation", "invalid", "revoke"} {
		t.Run(test, func(t *testing.T) {
			f := newLinkedFixture(t)
			token := f.ticket(7, 1)
			c := f.start(t, token)
			peer := f.connect(t, c, 1)
			if test == "revoke" {
				f.server.meters.mu.Lock()
				for _, m := range f.server.meters.meters {
					m.budget.stop()
				}
				f.server.meters.mu.Unlock()
			} else {
				sendExchange(t, c, ExchangeUpload, 1, make([]byte, 13))
				recvExchange(t, c, ExchangeAck, 1)
				recvExchange(t, c, ExchangeSeal, 0)
				if test == "generation" {
					token = f.ticket(9, 2)
				}
				if test == "invalid" {
					token = "bad"
				}
				sendExchange(t, c, ExchangeRenew, 0, []byte(token))
			}
			if _, err := ReadExchangeFrame(c); err == nil {
				t.Fatal("continued without a current ticket")
			}
			data, _ := io.ReadAll(peer)
			if test == "revoke" && len(data) != 0 || test != "revoke" && len(data) != 7 {
				t.Fatal("illegal bytes", len(data))
			}
		})
	}
}
