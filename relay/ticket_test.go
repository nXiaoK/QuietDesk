package relay

import (
	"bytes"
	"crypto/ed25519"
	"encoding/json"
	"errors"
	"io"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

const (
	ticketHostDevice   = "5f6599e7-28c7-43e7-ac53-3694016caf79"
	ticketViewerDevice = "e4144deb-5efc-4c0e-a5c5-8c813b005098"
)

func TestTicketCircuitIdleWindowSupportsLocalConfirmation(t *testing.T) {
	vectors := loadTicketVectors(t)
	cfg := ticketConfig(t, vectors, time.Now)
	node, err := NewServer(cfg)
	if err != nil {
		t.Fatal(err)
	}
	if node.cfg.IdleTimeout != 45*time.Second || node.ticketTCPIdle != 90*time.Second {
		t.Fatal("legacy and ticket defaults do not preserve the local confirmation window")
	}
	cfg.IdleTimeout = 350 * time.Millisecond
	node, err = NewServer(cfg)
	if err != nil || node.ticketTCPIdle != cfg.IdleTimeout || node.cfg.IdleTimeout != cfg.IdleTimeout {
		t.Fatal("an explicit node timeout must remain in effect for both authentication modes")
	}
}

type ticketVectors struct {
	Issuer  string            `json:"issuer"`
	Node    string            `json:"node"`
	Now     int64             `json:"now"`
	Keys    map[string]string `json:"keys"`
	Valid   map[string]string `json:"valid"`
	Invalid map[string]string `json:"invalid"`
}

func loadTicketVectors(t *testing.T) ticketVectors {
	t.Helper()
	data, err := os.ReadFile("testdata/ticket-vectors.json")
	if err != nil {
		t.Fatal(err)
	}
	var vectors ticketVectors
	if err := json.Unmarshal(data, &vectors); err != nil {
		t.Fatal(err)
	}
	if len(vectors.Valid) != 2 || len(vectors.Invalid) == 0 {
		t.Fatal("missing shared ticket vectors")
	}
	return vectors
}

func ticketConfig(t *testing.T, vectors ticketVectors, clock func() time.Time) Config {
	t.Helper()
	keys := make(map[string]ed25519.PublicKey, len(vectors.Keys))
	for kid, encoded := range vectors.Keys {
		data, err := ticketB64.DecodeString(encoded)
		if err != nil {
			t.Fatal(err)
		}
		keys[kid] = data
	}
	return Config{AccessKey: []byte{}, TicketKeys: keys, TicketIssuer: vectors.Issuer,
		NodeID: vectors.Node, ticketNow: clock}
}

func requestRelayInfo(t *testing.T, f *fixture, message Message) Message {
	t.Helper()
	conn := f.dial(t)
	defer conn.Close()
	message.Op = "info"
	write(t, conn, message)
	return read(t, conn, "nodeInfo")
}

func requireRelayError(t *testing.T, f *fixture, message Message, expected string) {
	t.Helper()
	conn := f.dial(t)
	defer conn.Close()
	write(t, conn, message)
	reply := read(t, conn, "error")
	if reply.Error != expected || reply.DeviceOnline != nil || len(reply.Capabilities) != 0 {
		t.Errorf("expected relay error %q with no metadata, got %q", expected, reply.Error)
	}
}

func TestRelayTicketVectorsAndStatusScope(t *testing.T) {
	vectors := loadTicketVectors(t)
	cfg := ticketConfig(t, vectors, func() time.Time { return time.Unix(vectors.Now, 0) })
	f := newFixture(t, cfg)
	host, viewer := vectors.Valid["host"], vectors.Valid["viewer"]
	trusted := requestRelayInfo(t, f, Message{Ticket: &host, DeviceID: ticketHostDevice})
	assertNodeMetadata(t, trusted, []string{"tcp", "info", "mux1", "udp", "assist", "udp2", "ticket", "retain"})
	if trusted.DeviceOnline == nil || *trusted.DeviceOnline {
		t.Fatal("authorized host status did not report offline")
	}
	viewerInfo := requestRelayInfo(t, f, Message{Ticket: &viewer, DeviceID: ticketViewerDevice})
	if viewerInfo.DeviceOnline == nil || *viewerInfo.DeviceOnline {
		t.Fatal("viewer ticket cannot read its own status")
	}
	if info := requestRelayInfo(t, f, Message{Ticket: &viewer, DeviceID: deviceB}); info.DeviceOnline != nil {
		t.Fatal("viewer ticket disclosed an unrelated online status")
	}

	for name, token := range vectors.Invalid {
		t.Run(name, func(t *testing.T) {
			requireRelayError(t, f, Message{Op: "info", Ticket: &token}, "unauthorized")
		})
	}
	snapshot := f.server.Snapshot()
	if snapshot.AcceptedTickets == nil || *snapshot.AcceptedTickets != 3 ||
		snapshot.RejectedTickets == nil || *snapshot.RejectedTickets != uint64(len(vectors.Invalid)) {
		t.Fatal("ticket authentication health totals are inaccurate")
	}
}

func TestTicketRegistrationCircuitAndLeaseSurviveTicketExpiry(t *testing.T) {
	vectors := loadTicketVectors(t)
	var clock atomic.Int64
	clock.Store(vectors.Now)
	cfg := ticketConfig(t, vectors, func() time.Time { return time.Unix(clock.Load(), 0) })
	cfg.StatePath = filepath.Join(t.TempDir(), "private", "state.json")
	f := newFixture(t, cfg)
	host, viewer := vectors.Valid["host"], vectors.Valid["viewer"]
	requireRelayError(t, f, Message{Op: "info", AccessKey: randomKey(t)}, "unauthorized")
	requireRelayError(t, f, Message{Op: "register", Ticket: &viewer, DeviceID: ticketViewerDevice, OwnerKey: randomKey(t)}, "unauthorized")
	requireRelayError(t, f, Message{Op: "register", Ticket: &host, DeviceID: ticketViewerDevice, OwnerKey: randomKey(t)}, "unauthorized")
	requireRelayError(t, f, Message{Op: "register", Ticket: &host, DeviceID: ticketHostDevice}, "unauthorized")
	requireRelayError(t, f, Message{Op: "connect", Ticket: &viewer, DeviceID: ticketViewerDevice}, "unauthorized")
	requireRelayError(t, f, Message{Op: "datagram", Ticket: &viewer, DeviceID: ticketViewerDevice}, "unauthorized")

	registration := f.dial(t)
	write(t, registration, Message{Op: "register", Ticket: &host, DeviceID: ticketHostDevice, OwnerKey: randomKey(t)})
	registered := read(t, registration, "registered")
	if _, err := os.Stat(cfg.StatePath); !errors.Is(err, os.ErrNotExist) {
		t.Fatal("ticket registration accessed durable state")
	}

	info := requestRelayInfo(t, f, Message{Ticket: &viewer, DeviceID: ticketHostDevice})
	if info.DeviceOnline == nil || !*info.DeviceOnline {
		t.Fatal("viewer ticket could not read its target's registered status")
	}

	circuit := f.dial(t)
	write(t, circuit, Message{Op: "connect", Ticket: &viewer, DeviceID: ticketHostDevice})
	incoming := read(t, registration, "incoming")
	accept := Message{Op: "accept", Ticket: &host, DeviceID: ticketHostDevice, CircuitID: incoming.CircuitID}
	requireRelayError(t, f, accept, "expired")
	peer := f.dial(t)
	accept.Registration = registered.Registration
	write(t, peer, accept)
	read(t, circuit, "ready")
	read(t, peer, "ready")

	lease := f.dial(t)
	write(t, lease, Message{Op: "datagram", Ticket: &viewer, DeviceID: ticketHostDevice})
	hostRoute := read(t, registration, "incomingDatagram")
	hostUDP := dialTicketUDP(t, f)
	sendTicketDatagram(t, hostUDP, hostRoute, 1, 1, nil)
	viewerRoute := read(t, lease, "datagramReady")
	viewerUDP := dialTicketUDP(t, f)

	clock.Store(vectors.Now + 24*60*60 + 1)
	requireRelayError(t, f, Message{Op: "connect", Ticket: &viewer, DeviceID: ticketHostDevice}, "unauthorized")
	requireRelayError(t, f, Message{Op: "accept", Ticket: &host, DeviceID: ticketHostDevice}, "unauthorized")
	write(t, registration, Message{Op: "ping"})
	read(t, registration, "pong")
	write(t, lease, Message{Op: "ping"})
	read(t, lease, "pong")
	payload := []byte("opaque test bytes after ticket expiry")
	for _, direction := range [][2]net.Conn{{circuit, peer}, {peer, circuit}} {
		if _, err := direction[0].Write(payload); err != nil {
			t.Fatal(err)
		}
		received := make([]byte, len(payload))
		if _, err := io.ReadFull(direction[1], received); err != nil || !bytes.Equal(payload, received) {
			t.Fatalf("established circuit did not keep forwarding: %v", err)
		}
	}
	sendTicketDatagram(t, viewerUDP, viewerRoute, 0, 1, payload)
	packet := make([]byte, MaxDatagramPayload+DatagramOverhead)
	n, err := hostUDP.Read(packet)
	if err != nil {
		t.Fatal(err)
	}
	forwarded, err := DecodeDatagram(packet[:n], hostRoute.DatagramKey)
	if err != nil || !forwarded.Downstream || !bytes.Equal(forwarded.Payload, payload) {
		t.Fatal("established datagram lease did not keep forwarding")
	}
}

func dialTicketUDP(t *testing.T, f *fixture) *net.UDPConn {
	t.Helper()
	socket, err := net.DialUDP("udp", nil, f.udpAddress)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { socket.Close() })
	if err := socket.SetDeadline(time.Now().Add(3 * time.Second)); err != nil {
		t.Fatal(err)
	}
	return socket
}

func sendTicketDatagram(t *testing.T, socket *net.UDPConn, route Message, side byte, sequence uint64, payload []byte) {
	t.Helper()
	packet, err := EncodeDatagram(Datagram{
		Side: side, ID: [16]byte(route.DatagramID), Sequence: sequence, Payload: payload,
	}, route.DatagramKey)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := socket.Write(packet); err != nil {
		t.Fatal(err)
	}
}

func TestAccessAndTicketRegistrationsCanCoexistWithoutCrossRouting(t *testing.T) {
	vectors := loadTicketVectors(t)
	cfg := ticketConfig(t, vectors, func() time.Time { return time.Unix(vectors.Now, 0) })
	cfg.AccessKey = randomKey(t)
	cfg.StatePath = filepath.Join(t.TempDir(), "private", "state.json")
	f := newFixture(t, cfg)
	owner := randomKey(t)
	accessHost, _ := f.register(t, ticketHostDevice, owner)
	oldState, err := os.ReadFile(cfg.StatePath)
	if err != nil {
		t.Fatal(err)
	}
	host, viewer := vectors.Valid["host"], vectors.Valid["viewer"]
	requireRelayError(t, f, Message{Op: "connect", Ticket: &viewer, DeviceID: ticketHostDevice}, "offline")
	ticketRegistration := f.dial(t)
	write(t, ticketRegistration, Message{Op: "register", Ticket: &host, DeviceID: ticketHostDevice, OwnerKey: randomKey(t)})
	read(t, ticketRegistration, "registered")
	if state, err := os.ReadFile(cfg.StatePath); err != nil || !bytes.Equal(state, oldState) {
		t.Fatal("ticket registration altered legacy ownership")
	}
	invalid := ""
	requireRelayError(t, f, Message{Op: "info", DeviceID: ticketHostDevice, Ticket: &invalid, AccessKey: f.access}, "unauthorized")
	if err := accessHost.Close(); err != nil {
		t.Fatal(err)
	}
	until(t, func() bool { return f.server.Snapshot().OnlineDevices == 1 })
	accessInfo := requestRelayInfo(t, f, Message{AccessKey: f.access, DeviceID: ticketHostDevice})
	if accessInfo.DeviceOnline == nil || *accessInfo.DeviceOnline {
		t.Fatal("access-key request inspected ticket registrations")
	}
	requireRelayError(t, f, Message{Op: "connect", AccessKey: f.access, DeviceID: ticketHostDevice}, "offline")
	accessHost, _ = f.register(t, ticketHostDevice, owner)
	viewerConn := f.dial(t)
	write(t, viewerConn, Message{Op: "connect", AccessKey: f.access, DeviceID: ticketHostDevice})
	read(t, accessHost, "incoming")
}

func TestAccessOnlyFramingAndTicketFallback(t *testing.T) {
	f := newFixture(t, Config{})
	unusedTicket := "ignored by access-only node"
	reply := requestRelayInfo(t, f, Message{AccessKey: f.access, Ticket: &unusedTicket})
	assertNodeMetadata(t, reply, []string{"tcp", "info", "mux1", "udp", "assist", "udp2", "retain"})
	var frame bytes.Buffer
	write(t, &frame, Message{Op: "info", AccessKey: []byte{1, 2, 3}})
	if string(frame.Bytes()[4:]) != `{"version":1,"op":"info","accessKey":"AQID"}` {
		t.Fatal("existing access-key frame bytes changed")
	}
	snapshot := f.server.Snapshot()
	if snapshot.AcceptedTickets != nil || snapshot.RejectedTickets != nil {
		t.Fatal("legacy health payload acquired optional ticket counters")
	}
}

func TestTicketKeyFileRequiresCompleteTrustConfiguration(t *testing.T) {
	vectors := loadTicketVectors(t)
	path := filepath.Join(t.TempDir(), "public-keys.txt")
	key := vectors.Keys["t1"]
	valid := "# active account signing keys\n\nt1 " + key + "\n t2 " + key + "\n"
	if err := os.WriteFile(path, []byte(valid), 0600); err != nil {
		t.Fatal(err)
	}
	keys, err := ReadTicketKeys(path)
	if err != nil || len(keys) != 2 {
		t.Fatalf("cannot load rotating key set: %v", err)
	}
	if _, err := NewServer(Config{TicketKeys: keys, TicketIssuer: vectors.Issuer}); err == nil {
		t.Fatal("accepted incomplete ticket trust configuration")
	}
	if _, err := NewServer(Config{}); err == nil {
		t.Fatal("relay accepted missing authentication methods")
	}
	for _, content := range []string{valid + "t1 " + key + "\n", "invalid-key " + key + "\n", "t1 " + strings.Repeat("a", 42) + "\n", "# empty\n"} {
		if err := os.WriteFile(path, []byte(content), 0600); err != nil {
			t.Fatal(err)
		}
		if _, err := ReadTicketKeys(path); err == nil {
			t.Fatal("accepted invalid ticket key file")
		}
	}
}
