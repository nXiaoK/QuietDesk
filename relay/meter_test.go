package relay

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

func testMeterTickets(t *testing.T, viewerRate int64, usage bool) (Config, string, string) {
	t.Helper()
	pub, private, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	cfg := Config{TicketIssuer: "0123456789abcdef0123456789abcdef", NodeID: "rquota", TicketKeys: map[string]ed25519.PublicKey{"fixture": pub}}
	claims := relayTicket{
		Version: 1, KID: "fixture", Issuer: cfg.TicketIssuer, Node: cfg.NodeID,
		Kind: "host", Device: ticketHostDevice, Expires: time.Now().Add(time.Hour).Unix(), Kbps: new(int64),
	}
	sign := func() string {
		value, err := json.Marshal(struct {
			relayTicket
			Target json.RawMessage `json:"tgt,omitempty"`
		}{claims, claims.Target})
		if err != nil {
			t.Fatal(err)
		}
		proof := ed25519.Sign(private, append([]byte(ticketLabel), value...))
		return "QDT1." + ticketB64.EncodeToString(value) + "." + ticketB64.EncodeToString(proof)
	}
	host := sign()
	claims.Kind, claims.Device, claims.Kbps = "viewer", ticketViewerDevice, &viewerRate
	claims.Target, _ = json.Marshal(ticketHostDevice)
	if usage {
		claims.UsageID, err = NewUsageID()
		if err != nil {
			t.Fatal(err)
		}
	}
	return cfg, host, sign()
}

func registerMeterHost(t *testing.T, f *fixture, token string) (net.Conn, string) {
	t.Helper()
	conn := f.dial(t)
	t.Cleanup(func() { conn.Close() })
	write(t, conn, Message{Op: "register", DeviceID: ticketHostDevice, Ticket: &token, OwnerKey: randomKey(t)})
	return conn, read(t, conn, "registered").Registration
}

func openMeterCircuit(t *testing.T, f *fixture, host net.Conn, registration, hostToken, viewerToken string) (net.Conn, net.Conn) {
	t.Helper()
	viewer, peer := f.dial(t), f.dial(t)
	t.Cleanup(func() { viewer.Close(); peer.Close() })
	write(t, viewer, Message{Op: "connect", DeviceID: ticketHostDevice, Ticket: &viewerToken})
	incoming := read(t, host, "incoming")
	write(t, peer, Message{Op: "accept", DeviceID: ticketHostDevice, Ticket: &hostToken, Registration: registration, CircuitID: incoming.CircuitID})
	read(t, viewer, "ready")
	read(t, peer, "ready")
	return viewer, peer
}

func TestTicketBurstCapacityAndRefill(t *testing.T) {
	for kbps, expected := range map[int64]int{1: 64 * 1024, 4096: 128000, 15000: 256 * 1024} {
		b := newBucket(kbps)
		if b.capacity != expected || b.rate != float64(kbps)*125 || b.take(expected) != 0 {
			t.Fatalf("unexpected burst or refill rate at %d kbps", kbps)
		}
		if b.take(expected) <= 0 {
			t.Fatalf("a second full burst passed without waiting at %d kbps", kbps)
		}
	}
}

func TestSharedTicketLimitsDuplexTCPOverTenSeconds(t *testing.T) {
	cfg, host, viewer := testMeterTickets(t, 1000, false)
	f := newFixture(t, cfg)
	reg, id := registerMeterHost(t, f, host)
	v1, h1 := openMeterCircuit(t, f, reg, id, host, viewer)
	v2, h2 := openMeterCircuit(t, f, reg, id, host, viewer)

	connections := []net.Conn{v1, v2, h1, h2}
	until := time.Now().Add(10 * time.Second)
	var throughput [4]int64
	var reads, writes sync.WaitGroup
	for i, conn := range connections {
		if err := conn.SetDeadline(until); err != nil {
			t.Fatal(err)
		}
		writes.Go(func() {
			chunk := make([]byte, 32*1024)
			for {
				if _, err := conn.Write(chunk); err != nil {
					break
				}
			}
		})
		reads.Go(func() {
			throughput[i], _ = io.Copy(io.Discard, conn)
		})
	}
	reads.Wait()
	for _, conn := range connections {
		conn.Close()
	}
	writes.Wait()
	for direction, count := range []int64{throughput[0] + throughput[1], throughput[2] + throughput[3]} {
		t.Logf("direction %d, 10 seconds, two tunnels: %d bytes (%d kbps)", direction, count, count*8/10000)
		if count < 1062500 || count > 1437500 {
			t.Fatalf("direction %d exceeded the allowed throughput band: %d bytes", direction, count)
		}
	}
}

func TestUDPAndTCPShareDirectionBudgetWithoutDroppingReverseTraffic(t *testing.T) {
	cfg, host, viewer := testMeterTickets(t, 1, false)
	f := newFixture(t, cfg)
	reg, id := registerMeterHost(t, f, host)
	client, peer := openMeterCircuit(t, f, reg, id, host, viewer)
	lease := f.dial(t)
	t.Cleanup(func() { lease.Close() })
	write(t, lease, Message{Op: "datagram", Ticket: &viewer, DeviceID: ticketHostDevice})
	hostRoute := read(t, reg, "incomingDatagram")
	hostSocket := dialTicketUDP(t, f)
	sendTicketDatagram(t, hostSocket, hostRoute, 1, 1, nil)
	viewerRoute := read(t, lease, "datagramReady")
	viewerSocket := dialTicketUDP(t, f)
	sendTicketDatagram(t, viewerSocket, viewerRoute, 0, 1, nil)
	until(t, func() bool {
		f.server.mu.RLock()
		defer f.server.mu.RUnlock()
		lease := f.server.datagrams[[16]byte(viewerRoute.DatagramID)]
		if lease == nil {
			return false
		}
		lease.mu.Lock()
		defer lease.mu.Unlock()
		return lease.addresses[0].IsValid()
	})
	// The reverse direction succeeds even though the forward bucket will be exhausted.
	payload := bytes.Repeat([]byte("q"), MaxDatagramPayload)
	sendTicketDatagram(t, hostSocket, hostRoute, 1, 2, payload)
	buffer := make([]byte, MaxDatagramPayload+DatagramOverhead)
	n, err := viewerSocket.Read(buffer)
	if err != nil {
		t.Fatal(err)
	}
	packet, err := DecodeDatagram(buffer[:n], viewerRoute.DatagramKey)
	if err != nil || !bytes.Equal(packet.Payload, payload) {
		t.Fatal("reverse budget did not forward a complete datagram")
	}
	burst := make([]byte, 64*1024)
	if _, err := client.Write(burst); err != nil {
		t.Fatal(err)
	}
	if _, err := io.ReadFull(peer, make([]byte, len(burst))); err != nil {
		t.Fatal(err)
	}
	sendTicketDatagram(t, viewerSocket, viewerRoute, 0, 2, payload)
	until(t, func() bool { return f.server.Snapshot().RateLimitedDatagrams == 1 })
	if err := hostSocket.SetReadDeadline(time.Now().Add(100 * time.Millisecond)); err != nil {
		t.Fatal(err)
	}
	if _, err := hostSocket.Read(buffer); err == nil {
		t.Fatal("an over-budget UDP packet passed using a separate TCP and UDP budget")
	}
}

func TestUnlimitedTicketDoesNotThrottleOrReportWithoutConfiguration(t *testing.T) {
	cfg, host, viewer := testMeterTickets(t, 0, true)
	f := newFixture(t, cfg)
	reg, id := registerMeterHost(t, f, host)
	client, peer := openMeterCircuit(t, f, reg, id, host, viewer)
	done := make(chan error, 1)
	go func() {
		_, err := client.Write(make([]byte, 512*1024))
		done <- err
	}()
	if err := peer.SetReadDeadline(time.Now().Add(2 * time.Second)); err != nil {
		t.Fatal(err)
	}
	if _, err := io.CopyN(io.Discard, peer, 512*1024); err != nil {
		t.Fatal(err)
	}
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	if f.server.reporter != nil || len(f.server.meters.snapshot(time.Now())) != 0 {
		t.Fatal("unconfigured relay collected report state")
	}
}

func TestConcurrentUsageSnapshotsAndLateAcknowledgement(t *testing.T) {
	book := meterBook{limit: 16, meters: make(map[[32]byte]*ticketMeter)}
	now := time.Now().Unix()
	var writers sync.WaitGroup
	for i := range 8 {
		id := string(rune('a' + i))
		meter, ok := book.acquire(id, relayTicket{Kbps: new(int64), UsageID: id, Expires: now + 1}, true, now)
		if !ok {
			t.Fatal("failed to reserve meter")
		}
		meter.record(true, 1)
		writers.Go(func() {
			for range 2000 {
				meter.reference(1)
				meter.record(true, 100)
				meter.record(false, 50)
				meter.reference(-1)
			}
			meter.reference(-1)
		})
	}
	early := book.snapshot(time.Now())
	for range 10 {
		_ = book.snapshot(time.Now())
	}
	writers.Wait()
	final := book.snapshot(time.Now())
	var udp, tcp int64
	for _, row := range final {
		udp += row.row.UDP
		tcp += row.row.TCP
	}
	if udp != 8*200001 || tcp != 8*100000 {
		t.Fatalf("lost usage UDP=%d TCP=%d", udp, tcp)
	}
	book.acknowledge(final, now)
	book.acknowledge(early, now)
	if len(book.snapshot(time.Now())) != 0 {
		t.Fatal("old acknowledgement rolled counters back")
	}
	book.acknowledge(nil, now+2)
	if len(book.meters) != 0 {
		t.Fatal("confirmed expired meters retained")
	}
}

func TestMeterSplitsDurationAtUTCMidnight(t *testing.T) {
	day := time.Date(2026, 12, 14, 0, 0, 0, 0, time.UTC)
	m := ticketMeter{days: make(map[int64]*meterDay), since: day.Add(-2 * time.Second)}
	m.tickLocked(day.Add(3 * time.Second))
	if len(m.days) != 2 || m.daysAt(UsageDay(day)-1).row.Seconds != 2 || m.daysAt(UsageDay(day)).row.Seconds != 3 {
		t.Fatal("duration did not split across the day boundary")
	}
}

func TestUsageReporterRetainsCumulativeDataAfterFailedPush(t *testing.T) {
	cfg, host, viewer := testMeterTickets(t, 0, true)
	cfg.UsageKey = randomKey(t)
	var attempts atomic.Int32
	var initial UsageRecord
	var firstNonce string
	var received sync.Mutex
	receiver := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		received.Lock()
		defer received.Unlock()
		data, err := io.ReadAll(req.Body)
		auth, authErr := ReadUsageAuth(req.Header)
		if req.URL.Path == HeartbeatPath {
			io.WriteString(w, `{"ok":true}`)
			return
		}
		report, reportErr := DecodeUsageReport(data, auth)
		if err != nil || authErr != nil || !auth.ValidAt(time.Now()) || !auth.Verify(cfg.UsageKey, data) || reportErr != nil || len(report.Records) != 1 {
			t.Error("unverifiable usage report")
			http.Error(w, "bad envelope", http.StatusBadRequest)
			return
		}
		row := report.Records[0]
		if attempts.Add(1) == 1 {
			initial, firstNonce = row, auth.Nonce
			http.Error(w, "unavailable", http.StatusServiceUnavailable)
			return
		}
		if row.TCP != initial.TCP || row.UID != initial.UID || auth.Nonce == firstNonce {
			t.Error("retry lost cumulative state or reused its request nonce")
		}
		io.WriteString(w, `{"ok":true}`)
	}))
	t.Cleanup(receiver.Close)
	cfg.UsageURL, cfg.usageClient = receiver.URL+UsagePath, receiver.Client()
	f := newFixture(t, cfg)
	reg, id := registerMeterHost(t, f, host)
	client, peer := openMeterCircuit(t, f, reg, id, host, viewer)
	payload := []byte("synthetic opaque byte sample")
	if _, err := client.Write(payload); err != nil {
		t.Fatal(err)
	}
	if _, err := io.ReadFull(peer, make([]byte, len(payload))); err != nil {
		t.Fatal(err)
	}
	until(t, func() bool {
		rows := f.server.meters.snapshot(time.Now())
		return len(rows) == 1 && rows[0].row.TCP == int64(len(payload))
	})
	if err := f.server.reporter.report(context.Background(), &f.server.meters); err == nil {
		t.Fatal("failed receiver was incorrectly acknowledged")
	}
	if err := f.server.reporter.report(context.Background(), &f.server.meters); err != nil {
		t.Fatal(err)
	}
	if attempts.Load() != 2 {
		t.Fatal("cumulative snapshot was not delivered exactly twice")
	}
}

func TestHeartbeatReportsLoadAndAnnouncesShutdown(t *testing.T) {
	cfg, host, _ := testMeterTickets(t, 0, true)
	cfg.UsageKey = randomKey(t)
	beats := make(chan Heartbeat, 8)
	receiver := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		data, err := io.ReadAll(req.Body)
		auth, authErr := ReadUsageAuth(req.Header)
		if req.URL.Path != HeartbeatPath {
			io.WriteString(w, `{"ok":true}`)
			return
		}
		beat, beatErr := DecodeHeartbeat(data)
		if err != nil || authErr != nil || !auth.ValidAt(time.Now()) || !auth.VerifyHeartbeat(cfg.UsageKey, data) ||
			auth.Verify(cfg.UsageKey, data) || beatErr != nil {
			t.Error("unverifiable heartbeat")
			http.Error(w, "bad envelope", http.StatusBadRequest)
			return
		}
		beats <- beat
		io.WriteString(w, `{"ok":true}`)
	}))
	t.Cleanup(receiver.Close)
	cfg.UsageURL, cfg.usageClient = receiver.URL+UsagePath, receiver.Client()
	f := newFixture(t, cfg)
	registerMeterHost(t, f, host)
	if err := f.server.reporter.heartbeat(context.Background(), f.server.Snapshot(), false); err != nil {
		t.Fatal(err)
	}
	if beat := <-beats; beat.Devices != 1 || beat.Tunnels != 0 || beat.Draining || beat.SlotsUsed != 1 || beat.SlotCapacity != 1024 || beat.UDPHealth == nil || beat.UDPHealth.Readers == 0 {
		t.Fatalf("heartbeat reported %+v for one registered host", beat)
	}
	if err := f.server.Close(); err != nil {
		t.Fatal(err)
	}
	for {
		select {
		case beat := <-beats:
			if beat.Draining {
				return
			}
		case <-time.After(5 * time.Second):
			t.Fatal("a closing node did not announce that it is draining")
		}
	}
}

// Run both forms of authorization on the very same listener and device ID.
// A local relay must remain independent even when the node also bills tickets.
func TestPrivateAccessDoesNotConsumeAccountTraffic(t *testing.T) {
	cfg, hostToken, viewerToken := testMeterTickets(t, 0, true)
	cfg.UsageKey = randomKey(t)
	cfg.AccessKey = randomKey(t)
	var reports atomic.Int32
	receiver := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == UsagePath {
			reports.Add(1)
		}
		io.WriteString(w, `{"ok":true}`)
	}))
	t.Cleanup(receiver.Close)
	cfg.UsageURL, cfg.usageClient = receiver.URL+UsagePath, receiver.Client()
	f := newFixture(t, cfg)
	accountHost, registration := registerMeterHost(t, f, hostToken)
	manualHost, record := f.register(t, ticketHostDevice, randomKey(t))
	viewer, peer := f.dial(t), f.dial(t)
	defer viewer.Close()
	defer peer.Close()
	write(t, viewer, Message{Op: "connect", DeviceID: ticketHostDevice, AccessKey: f.access})
	offer := read(t, manualHost, "incoming")
	write(t, peer, Message{Op: "accept", DeviceID: ticketHostDevice, AccessKey: f.access,
		Registration: record.Registration, CircuitID: offer.CircuitID})
	read(t, viewer, "ready")
	read(t, peer, "ready")
	send := func(from, to net.Conn, payload string) {
		t.Helper()
		if _, err := io.WriteString(from, payload); err != nil {
			t.Fatal(err)
		}
		b := make([]byte, len(payload))
		if _, err := io.ReadFull(to, b); err != nil || string(b) != payload {
			t.Fatal("relay delivery failed")
		}
	}
	send(viewer, peer, "local request")
	send(peer, viewer, "local reply")
	if err := f.server.reporter.report(t.Context(), &f.server.meters); err != nil || reports.Load() != 0 {
		t.Fatal("private access produced a usage report")
	}
	metered, remote := openMeterCircuit(t, f, accountHost, registration, hostToken, viewerToken)
	const paid = "ticket traffic"
	send(metered, remote, paid)
	send(viewer, peer, "concurrent private traffic")
	until(t, func() bool {
		rows := f.server.meters.snapshot(time.Now())
		return len(rows) == 1 && rows[0].row.TCP == int64(len(paid))
	})
	if err := f.server.reporter.report(t.Context(), &f.server.meters); err != nil || reports.Load() != 1 {
		t.Fatal("ticket usage was not independently reported")
	}
}
