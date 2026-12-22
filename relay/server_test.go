package relay

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"io"
	"math/big"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"testing"
	"testing/synctest"
	"time"
)

const deviceA = "672d6104-a890-4c4c-8862-c8f28f55953a"
const deviceB = "73cd4ae1-1f9c-47b3-bc64-4c250106c947"

type fixture struct {
	server      *Server
	address     string
	udpAddress  *net.UDPAddr
	access      []byte
	clientTLS   *tls.Config
	certificate []byte
}

func randomKey(t *testing.T) []byte {
	t.Helper()
	key := make([]byte, 32)
	if _, err := rand.Read(key); err != nil {
		t.Fatal(err)
	}
	return key
}

func newFixture(t *testing.T, cfg Config) *fixture {
	return newFixtureWithDatagrams(t, cfg, false, false, false)
}

type blockedDatagramSocket struct{ net.PacketConn }

func (socket blockedDatagramSocket) ReadFrom(data []byte) (int, net.Addr, error) {
	for {
		if _, _, err := socket.PacketConn.ReadFrom(data); err != nil {
			return 0, nil, err
		}
	}
}

type privatePortSocket struct{ net.PacketConn }

// Sockets a fixture opens on its UDP port.
var fixtureDatagramSockets = 1

func (socket privatePortSocket) LocalAddr() net.Addr {
	address := *socket.PacketConn.LocalAddr().(*net.UDPAddr)
	address.Port = 9
	return &address
}

func newFixtureWithDatagrams(t *testing.T, cfg Config, blocked, privatePort, ipv6Datagrams bool) *fixture {
	return newFixtureWithProbe(t, cfg, blocked, privatePort, ipv6Datagrams, nil)
}

func newFixtureWithProbe(t *testing.T, cfg Config, blocked, privatePort, ipv6Datagrams bool, probe net.PacketConn) *fixture {
	t.Helper()
	if cfg.AccessKey == nil {
		cfg.AccessKey = randomKey(t)
	}
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	template := &x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "QuietDesk synthetic relay"},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour), IPAddresses: []net.IP{net.ParseIP("127.0.0.1")},
		DNSNames: []string{"localhost"}, KeyUsage: x509.KeyUsageDigitalSignature | x509.KeyUsageCertSign,
		ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}, BasicConstraintsValid: true, IsCA: true}
	certificate, err := x509.CreateCertificate(rand.Reader, template, template, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	leaf, err := x509.ParseCertificate(certificate)
	if err != nil {
		t.Fatal(err)
	}
	pool := x509.NewCertPool()
	pool.AddCert(leaf)
	// The node serves TCP and UDP on one port number; retry when an unrelated local socket already holds the UDP side.
	var listener net.Listener
	var udp net.PacketConn
	var shards []net.PacketConn
	for attempt := 1; udp == nil; attempt++ {
		candidate, err := tls.Listen("tcp", "127.0.0.1:0", &tls.Config{Certificates: []tls.Certificate{{Certificate: [][]byte{certificate}, PrivateKey: key}}, MinVersion: tls.VersionTLS12})
		if err != nil {
			t.Fatal(err)
		}
		udpAddress := candidate.Addr().String()
		if ipv6Datagrams {
			_, port, _ := net.SplitHostPort(udpAddress)
			udpAddress = net.JoinHostPort("::1", port)
			// Hold the preferred IPv4 UDP port open without answering its datagrams.
			blackhole, err := net.ListenPacket("udp4", candidate.Addr().String())
			if err != nil {
				candidate.Close()
				if attempt < 20 {
					continue
				}
				t.Fatal(err)
			}
			t.Cleanup(func() { blackhole.Close() })
		}
		sockets, err := ListenDatagrams(udpAddress, fixtureDatagramSockets)
		if err != nil {
			candidate.Close()
			if attempt < 20 {
				continue
			}
			t.Fatal(err)
		}
		listener, udp, shards = candidate, sockets[0], sockets[1:]
	}
	server, err := NewServer(cfg)
	if err != nil {
		listener.Close()
		udp.Close()
		t.Fatal(err)
	}
	f := &fixture{server, listener.Addr().String(), udp.LocalAddr().(*net.UDPAddr), cfg.AccessKey, &tls.Config{RootCAs: pool, MinVersion: tls.VersionTLS12}, certificate}
	var packets net.PacketConn = udp
	if blocked {
		packets = blockedDatagramSocket{udp}
	}
	if privatePort {
		packets = privatePortSocket{packets}
	}
	go func() {
		var err error
		if len(shards) != 0 {
			err = server.ServeDatagrams(listener, append([]net.PacketConn{packets}, shards...), probe)
		} else if probe == nil {
			err = server.Serve(listener, packets)
		} else {
			err = server.ServeWithProbe(listener, packets, probe)
		}
		if err != nil {
			t.Errorf("serve: %v", err)
		}
	}()
	t.Cleanup(func() { server.Close() })
	return f
}

func (f *fixture) dial(t *testing.T) net.Conn {
	t.Helper()
	conn, err := tls.DialWithDialer(&net.Dialer{Timeout: 2 * time.Second}, "tcp", f.address, f.clientTLS)
	if err != nil {
		t.Fatal(err)
	}
	conn.SetDeadline(time.Now().Add(3 * time.Second))
	t.Cleanup(func() { conn.Close() })
	return conn
}

func write(t *testing.T, conn io.Writer, message Message) {
	t.Helper()
	if err := WriteMessage(conn, message); err != nil {
		t.Fatal(err)
	}
}
func read(t *testing.T, conn io.Reader, op string) Message {
	t.Helper()
	message, err := ReadMessage(conn)
	if err != nil {
		t.Fatal(err)
	}
	if message.Op != op {
		t.Fatalf("expected %s, got %s/%s", op, message.Op, message.Error)
	}
	return message
}
func until(t *testing.T, predicate func() bool) {
	t.Helper()
	for deadline := time.Now().Add(3 * time.Second); time.Now().Before(deadline); {
		if predicate() {
			return
		}
		time.Sleep(time.Millisecond)
	}
	t.Fatal("condition did not settle")
}
func (f *fixture) register(t *testing.T, id string, owner []byte) (net.Conn, Message) {
	t.Helper()
	conn := f.dial(t)
	write(t, conn, Message{Op: "register", AccessKey: f.access, DeviceID: id, OwnerKey: owner})
	return conn, read(t, conn, "registered")
}

func TestNodeInfoRequiresAuthenticationAndReportsRegistration(t *testing.T) {
	f := newFixture(t, Config{})
	request := func(key []byte, deviceID, op string) Message {
		conn := f.dial(t)
		defer conn.Close()
		write(t, conn, Message{Op: "info", AccessKey: key, DeviceID: deviceID})
		return read(t, conn, op)
	}
	wrongKey := bytes.Clone(f.access)
	wrongKey[0] ^= 1
	for _, info := range []Message{request(wrongKey, deviceA, "error"), request(nil, "invalid", "error")} {
		if info.Error != "unauthorized" || info.ServerVersion != "" || len(info.Capabilities) != 0 || info.DeviceOnline != nil {
			t.Fatalf("unauthenticated info disclosed node metadata: %+v", info)
		}
	}
	if info := request(f.access, "invalid", "error"); info.Error != "protocol" {
		t.Fatalf("invalid device ID did not get a protocol error: %+v", info)
	}
	expected := []string{"tcp", "info", "mux1", "udp", "assist", "udp2", "retain"}
	info := request(f.access, "", "nodeInfo")
	if info.DeviceOnline != nil {
		t.Fatal("info without a device ID included an online status")
	}
	assertNodeMetadata(t, info, expected)
	assertOnline := func(deviceID string, want bool) {
		t.Helper()
		info := request(f.access, deviceID, "nodeInfo")
		if info.DeviceOnline == nil || *info.DeviceOnline != want {
			t.Fatalf("device online status for %s: got %+v, want %t", deviceID, info, want)
		}
	}
	assertOnline(deviceA, false)
	registration, registered := f.register(t, deviceA, randomKey(t))
	assertNodeMetadata(t, registered, expected)
	assertOnline(strings.ToUpper(deviceA), true)
	assertOnline(deviceB, false)
	registration.Close()
	until(t, func() bool { return f.server.Snapshot().OnlineDevices == 0 })
	assertOnline(deviceA, false)
}

func TestNodeInfoCapabilitiesWithoutDatagramListeners(t *testing.T) {
	server, err := NewServer(Config{AccessKey: randomKey(t)})
	if err != nil {
		t.Fatal(err)
	}
	if capabilities := server.capabilities(); !slices.Equal(capabilities, []string{"tcp", "info", "mux1", "retain"}) {
		t.Fatalf("unexpected TCP-only capabilities: %v", capabilities)
	}
}

func assertNodeMetadata(t *testing.T, message Message, capabilities []string) {
	t.Helper()
	if message.ServerVersion == "" || message.ServerVersion != NormalizedServerVersion() || !slices.Equal(message.Capabilities, capabilities) {
		t.Fatalf("unexpected node metadata for %s: version=%q capabilities=%v", message.Op, message.ServerVersion, message.Capabilities)
	}
}

type shortWriter struct{ bytes.Buffer }

func (w *shortWriter) Write(data []byte) (int, error) {
	if len(data) > 2 {
		data = data[:2]
	}
	return w.Buffer.Write(data)
}

func TestFramingAndReplayBounds(t *testing.T) {
	writer := &shortWriter{}
	if err := WriteMessage(writer, Message{Op: "ping"}); err != nil {
		t.Fatal(err)
	}
	if payload := string(writer.Bytes()[4:]); payload != `{"version":1,"op":"ping"}` {
		t.Fatalf("legacy ping payload changed: %s", payload)
	}
	if _, err := ReadMessage(&writer.Buffer); err != nil {
		t.Fatal(err)
	}
	for _, size := range []uint32{0, MaxMessageBytes + 1, ^uint32(0)} {
		var prefix [4]byte
		binary.BigEndian.PutUint32(prefix[:], size)
		if _, err := ReadMessage(bytes.NewReader(prefix[:])); err == nil {
			t.Fatal("unbounded frame accepted")
		}
	}
	data, err := os.ReadFile("testdata/replay.json")
	if err != nil {
		t.Fatal(err)
	}
	var groups []struct {
		Accept    bool
		Sequences []uint64
	}
	if err := json.Unmarshal(data, &groups); err != nil || len(groups) == 0 {
		t.Fatal("invalid shared replay cases", err)
	}
	window := ReplayWindow{}
	for _, group := range groups {
		for _, value := range group.Sequences {
			if window.Accept(value) != group.Accept {
				t.Fatalf("wrong decision for sequence %d, expected accept=%t", value, group.Accept)
			}
		}
	}
}

func TestServiceAuthAndCertificateValidation(t *testing.T) {
	f := newFixture(t, Config{})
	conn := f.dial(t)
	write(t, conn, Message{Op: "connect", DeviceID: deviceA, AccessKey: randomKey(t)})
	if read(t, conn, "error").Error != "unauthorized" {
		t.Fatal("incorrect service key accepted")
	}
	conn = f.dial(t)
	write(t, conn, Message{Op: "connect", DeviceID: deviceA, AccessKey: f.access})
	if read(t, conn, "error").Error != "offline" {
		t.Fatal("offline device advertised ready")
	}
	bad := f.clientTLS.Clone()
	bad.ServerName = "different.invalid"
	if conn, err := tls.DialWithDialer(&net.Dialer{Timeout: time.Second}, "tcp", f.address, bad); err == nil {
		conn.Close()
		t.Fatal("wrong certificate identity accepted")
	}
}

func TestOwnerPersistenceAndDuplicateRegistration(t *testing.T) {
	path := filepath.Join(t.TempDir(), "private", "state.json")
	access, owner := randomKey(t), randomKey(t)
	f := newFixture(t, Config{AccessKey: access, StatePath: path})
	conn, _ := f.register(t, deviceA, owner)
	duplicate := f.dial(t)
	write(t, duplicate, Message{Op: "register", DeviceID: deviceA, AccessKey: access, OwnerKey: owner})
	if read(t, duplicate, "error").Error != "busy" {
		t.Fatal("active owner was replaced")
	}
	conn.Close()
	until(t, func() bool { return f.server.Snapshot().OnlineDevices == 0 })
	f.server.Close()
	data, err := ReadPrivateFile(path, 1024)
	if err != nil {
		t.Fatal(err)
	}
	if bytes.Contains(data, owner) || bytes.Contains(data, access) {
		t.Fatal("state persisted routing credentials")
	}
	restarted := newFixture(t, Config{AccessKey: access, StatePath: path})
	wrong := restarted.dial(t)
	write(t, wrong, Message{Op: "register", DeviceID: deviceA, AccessKey: access, OwnerKey: randomKey(t)})
	if read(t, wrong, "error").Error != "owner_mismatch" {
		t.Fatal("device identity was taken over after restart")
	}
	restarted.register(t, deviceA, owner)
}

func TestConcurrentPersistenceAndUDPForwarding(t *testing.T) {
	path := filepath.Join(t.TempDir(), "private", "state.json")
	access := randomKey(t)
	f := newFixture(t, Config{AccessKey: access, StatePath: path})
	registration, _ := f.register(t, deviceA, randomKey(t))
	lease := f.dial(t)
	write(t, lease, Message{Op: "datagram", DeviceID: deviceA, AccessKey: access})
	host := read(t, registration, "incomingDatagram")
	var id [16]byte
	copy(id[:], host.DatagramID)
	hostSocket, err := net.DialUDP("udp", nil, f.udpAddress)
	if err != nil {
		t.Fatal(err)
	}
	defer hostSocket.Close()
	viewerSocket, err := net.DialUDP("udp", nil, f.udpAddress)
	if err != nil {
		t.Fatal(err)
	}
	defer viewerSocket.Close()
	initPacket, _ := EncodeDatagram(Datagram{Side: 1, Sequence: 1, ID: id}, host.DatagramKey)
	hostSocket.Write(initPacket)
	viewer := read(t, lease, "datagramReady")
	viewerInit, _ := EncodeDatagram(Datagram{Side: 0, Sequence: 1, ID: id}, viewer.DatagramKey)
	viewerSocket.Write(viewerInit)
	until(t, func() bool {
		f.server.mu.Lock()
		defer f.server.mu.Unlock()
		entry := f.server.datagrams[id]
		if entry == nil {
			return false
		}
		entry.mu.Lock()
		defer entry.mu.Unlock()
		return entry.addresses[0].IsValid() && entry.addresses[1].IsValid()
	})
	regDone := make(chan struct{}, 6)
	for index := byte(1); index <= 6; index++ {
		deviceID := "00000000-0000-4000-8000-0000000000" + hex.EncodeToString([]byte{index})
		go func(idText string) {
			conn, _ := f.register(t, idText, randomKey(t))
			_ = f.server.Snapshot()
			conn.Close()
			regDone <- struct{}{}
		}(deviceID)
	}
	hostSocket.SetDeadline(time.Now().Add(3 * time.Second))
	buffer := make([]byte, 2048)
	for seq := uint64(2); seq <= 25; seq++ {
		packet, _ := EncodeDatagram(Datagram{Side: 0, Sequence: seq, ID: id, Payload: []byte{byte(seq), 0xaa}}, viewer.DatagramKey)
		if _, err := viewerSocket.Write(packet); err != nil {
			t.Fatal(err)
		}
		n, err := hostSocket.Read(buffer)
		if err != nil {
			t.Fatal(err)
		}
		if decoded, err := DecodeDatagram(buffer[:n], host.DatagramKey); err != nil || decoded.Payload[0] != byte(seq) {
			t.Fatal("concurrent persistence corrupted UDP forwarding")
		}
	}
	for range 6 {
		<-regDone
	}
}

func TestOpaqueDuplexAndRegistrationShutdown(t *testing.T) {
	f := newFixture(t, Config{RegistrationGrace: 50 * time.Millisecond})
	registration, registered := f.register(t, deviceA, randomKey(t))
	viewer := f.dial(t)
	write(t, viewer, Message{Op: "connect", DeviceID: deviceA, AccessKey: f.access})
	incoming := read(t, registration, "incoming")
	wrong := f.dial(t)
	write(t, wrong, Message{Op: "accept", DeviceID: deviceA, AccessKey: f.access, CircuitID: incoming.CircuitID, Registration: strings.Repeat("0", 64)})
	if read(t, wrong, "error").Error != "expired" {
		t.Fatal("wrong registration bound a tunnel")
	}
	accepted := f.dial(t)
	write(t, accepted, Message{Op: "accept", DeviceID: deviceA, AccessKey: f.access, CircuitID: incoming.CircuitID, Registration: registered.Registration})
	read(t, viewer, "ready")
	read(t, accepted, "ready")
	left, right := bytes.Repeat([]byte{1, 3, 7, 255}, 64*1024), bytes.Repeat([]byte{0, 9, 128}, 80*1024)
	errors := make(chan error, 2)
	go func() { _, err := viewer.Write(left); errors <- err }()
	go func() { _, err := accepted.Write(right); errors <- err }()
	fromViewer, fromHost := make([]byte, len(left)), make([]byte, len(right))
	if _, err := io.ReadFull(accepted, fromViewer); err != nil {
		t.Fatal(err)
	}
	if _, err := io.ReadFull(viewer, fromHost); err != nil {
		t.Fatal(err)
	}
	for range 2 {
		if err := <-errors; err != nil {
			t.Fatal(err)
		}
	}
	if !bytes.Equal(left, fromViewer) || !bytes.Equal(right, fromHost) {
		t.Fatal("tunnel changed opaque bytes")
	}
	registration.Close()
	var buffer [1]byte
	if _, err := viewer.Read(buffer[:]); err == nil {
		t.Fatal("host unregister left its tunnel active")
	}
	until(t, func() bool { return f.server.Snapshot().ActiveTunnels == 0 })
}

func TestPendingAndIdleExpiry(t *testing.T) {
	f := newFixture(t, Config{TunnelTimeout: 100 * time.Millisecond, IdleTimeout: 350 * time.Millisecond})
	registration, registered := f.register(t, deviceA, randomKey(t))
	viewer := f.dial(t)
	write(t, viewer, Message{Op: "connect", DeviceID: deviceA, AccessKey: f.access})
	incoming := read(t, registration, "incoming")
	if read(t, viewer, "error").Error != "timeout" {
		t.Fatal("pending tunnel had no deadline")
	}
	late := f.dial(t)
	write(t, late, Message{Op: "accept", DeviceID: deviceA, AccessKey: f.access, CircuitID: incoming.CircuitID, Registration: registered.Registration})
	if read(t, late, "error").Error != "expired" {
		t.Fatal("late accept revived an expired tunnel")
	}
	until(t, func() bool { return f.server.Snapshot().OnlineDevices == 0 && f.server.Snapshot().PendingTunnels == 0 })
}

func TestDatagramAuthReorderingRebindingAndClose(t *testing.T) {
	f := newFixture(t, Config{})
	registration, _ := f.register(t, deviceA, randomKey(t))
	lease := f.dial(t)
	write(t, lease, Message{Op: "datagram", DeviceID: deviceA, AccessKey: f.access})
	host := read(t, registration, "incomingDatagram")
	var id [16]byte
	copy(id[:], host.DatagramID)
	openUDP := func() *net.UDPConn {
		conn, err := net.DialUDP("udp", nil, f.udpAddress)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { conn.Close() })
		conn.SetDeadline(time.Now().Add(2 * time.Second))
		return conn
	}
	hostSocket, viewerSocket, other := openUDP(), openUDP(), openUDP()
	send := func(conn *net.UDPConn, side byte, sequence uint64, payload, key []byte) []byte {
		data, err := EncodeDatagram(Datagram{Side: side, Sequence: sequence, ID: id, Payload: payload}, key)
		if err != nil {
			t.Fatal(err)
		}
		if _, err = conn.Write(data); err != nil {
			t.Fatal(err)
		}
		return data
	}
	send(hostSocket, 1, 1, nil, host.DatagramKey)
	viewer := read(t, lease, "datagramReady")
	if !bytes.Equal(host.DatagramID, viewer.DatagramID) || bytes.Equal(host.DatagramKey, viewer.DatagramKey) {
		t.Fatal("datagram sides were not isolated")
	}
	send(viewerSocket, 0, 1, nil, viewer.DatagramKey)
	until(t, func() bool {
		f.server.mu.Lock()
		defer f.server.mu.Unlock()
		entry := f.server.datagrams[id]
		if entry == nil {
			return false
		}
		entry.mu.Lock()
		defer entry.mu.Unlock()
		return entry.addresses[0].IsValid() && entry.addresses[1].IsValid()
	})
	receive := func(conn *net.UDPConn, key []byte, expected []byte) {
		buffer := make([]byte, 2048)
		n, err := conn.Read(buffer)
		if err != nil {
			t.Fatal(err)
		}
		packet, err := DecodeDatagram(buffer[:n], key)
		if err != nil || !packet.Downstream || !bytes.Equal(packet.Payload, expected) {
			t.Fatal("forwarded datagram invalid")
		}
	}
	payload := []byte{23, 254, 253, 0, 255, 1}
	replayed := send(viewerSocket, 0, 3, payload, viewer.DatagramKey)
	receive(hostSocket, host.DatagramKey, payload)
	send(viewerSocket, 0, 2, payload, viewer.DatagramKey)
	receive(hostSocket, host.DatagramKey, payload)
	forged := append([]byte(nil), replayed...)
	forged[len(forged)-1] ^= 1
	other.Write(forged)
	other.Write(replayed)
	until(t, func() bool { return f.server.Snapshot().RejectedDatagrams >= 2 })
	send(hostSocket, 1, 2, payload, host.DatagramKey)
	receive(viewerSocket, viewer.DatagramKey, payload)
	// A later port wins even when a missing packet near the replay
	// window's lower edge arrives after the authenticated rebind.
	send(other, 1, 3+ReplayWindowSize-1, nil, host.DatagramKey)
	until(t, func() bool {
		f.server.mu.Lock()
		defer f.server.mu.Unlock()
		entry := f.server.datagrams[id]
		if entry == nil {
			return false
		}
		entry.mu.Lock()
		defer entry.mu.Unlock()
		return entry.addresses[1].String() == other.LocalAddr().String()
	})
	send(hostSocket, 1, 3, payload, host.DatagramKey)
	receive(viewerSocket, viewer.DatagramKey, payload)
	send(viewerSocket, 0, 4, payload, viewer.DatagramKey)
	receive(other, host.DatagramKey, payload)
	// A genuinely newer sequence can still move the endpoint back.
	send(hostSocket, 1, 3+ReplayWindowSize, payload, host.DatagramKey)
	receive(viewerSocket, viewer.DatagramKey, payload)
	send(viewerSocket, 0, 5, payload, viewer.DatagramKey)
	receive(hostSocket, host.DatagramKey, payload)
	lease.Close()
	read(t, registration, "datagramClosed")
	until(t, func() bool { return f.server.Snapshot().DatagramSessions == 0 })
	if snapshot := f.server.Snapshot(); snapshot.ForwardedDatagramBytes != uint64(7*len(payload)) || snapshot.LastUDPForwardUnix <= 0 || snapshot.UDPWriteErrors != 0 {
		t.Fatal("datagram byte accounting was inaccurate")
	}
}

func TestPrivateStateRejectsUnsafeAndDamagedFiles(t *testing.T) {
	root := t.TempDir()
	source := filepath.Join(root, "state.json")
	data := []byte(`{"version":2,"owners":{}}`)
	if err := os.WriteFile(source, data, 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := NewServer(Config{AccessKey: randomKey(t), StatePath: source}); err == nil {
		t.Fatal("unknown state version was replaced")
	}
	if current, _ := os.ReadFile(source); !bytes.Equal(data, current) {
		t.Fatal("damaged state changed")
	}
	for _, kind := range []string{"symlink", "hardlink"} {
		path := filepath.Join(root, kind)
		var err error
		if kind == "symlink" {
			err = os.Symlink(source, path)
		} else {
			err = os.Link(source, path)
		}
		if err != nil {
			t.Fatal(err)
		}
		if _, err = ReadPrivateFile(path, 1024); err == nil {
			t.Fatal("unsafe private file accepted")
		}
		os.Remove(path)
	}
	if err := os.Chmod(source, 0644); err != nil {
		t.Fatal(err)
	}
	if _, err := ReadPrivateFile(source, 1024); err == nil {
		t.Fatal("publicly readable credential accepted")
	}
}

func TestNativeInteropFixture(t *testing.T) {
	directory := os.Getenv("QUIETDESK_RELAY_FIXTURE_DIR")
	if directory == "" {
		t.Skip("native interoperability fixture is opt-in")
	}
	ipv6Datagrams := os.Getenv("QUIETDESK_RELAY_FIXTURE_IPV6_UDP") == "1"
	f := newFixtureWithDatagrams(t, Config{}, os.Getenv("QUIETDESK_RELAY_FIXTURE_BLOCK_UDP") == "1", os.Getenv("QUIETDESK_RELAY_FIXTURE_PRIVATE_UDP_PORT") == "1", ipv6Datagrams)
	if ipv6Datagrams {
		_, port, _ := net.SplitHostPort(f.address)
		f.address = net.JoinHostPort("localhost", port)
	}
	if err := os.MkdirAll(directory, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(directory, "certificate.der"), f.certificate, 0600); err != nil {
		t.Fatal(err)
	}
	data, err := json.Marshal(struct {
		Address   string `json:"address"`
		AccessKey []byte `json:"accessKey"`
	}{f.address, f.access})
	if err != nil {
		t.Fatal(err)
	}
	if err = os.WriteFile(filepath.Join(directory, "fixture.json"), data, 0600); err != nil {
		t.Fatal(err)
	}
	if err = os.WriteFile(filepath.Join(directory, "certificate.pem"), pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: f.certificate}), 0600); err != nil {
		t.Fatal(err)
	}
	for {
		if _, err := os.Stat(filepath.Join(directory, "finish")); err == nil {
			return
		}
		time.Sleep(20 * time.Millisecond)
	}
}

func TestSharedDatagramVector(t *testing.T) {
	key := make([]byte, 32)
	var id [16]byte
	for index := range key {
		key[index] = byte(index)
	}
	for index := range id {
		id[index] = byte(index)
	}
	data, err := EncodeDatagram(Datagram{Side: 1, Downstream: true, Sequence: 17, ID: id, Payload: []byte{0, 128, 255}}, key)
	if err != nil {
		t.Fatal(err)
	}
	if hex.EncodeToString(data) != "5144523101010000000000000011000102030405060708090a0b0c0d0e0f00030080ff237a249d00e804b083a7d4c2647df028d8d3ce3bca945417f8517a1935c6cd9e" {
		t.Fatal("Go and native authenticated datagram contracts diverged")
	}
}

func TestConnectionAndRegistryResourceBounds(t *testing.T) {
	f := newFixture(t, Config{MaxConnections: 1})
	f.register(t, deviceA, randomKey(t))
	if conn, err := tls.DialWithDialer(&net.Dialer{Timeout: time.Second}, "tcp", f.address, f.clientTLS); err == nil {
		conn.Close()
		t.Fatal("connection resource bound exceeded")
	}
	if load := f.server.Snapshot(); load.SlotsUsed != 1 || load.SlotCapacity != 1 || load.SlotRejections != 1 {
		t.Fatalf("missing slot rejection: %+v", load)
	}
	registry := newFixture(t, Config{MaxDevices: 1})
	conn, _ := registry.register(t, deviceA, randomKey(t))
	conn.Close()
	until(t, func() bool { return registry.server.Snapshot().OnlineDevices == 0 })
	other := registry.dial(t)
	write(t, other, Message{Op: "register", AccessKey: registry.access, DeviceID: deviceB, OwnerKey: randomKey(t)})
	if read(t, other, "error").Error != "capacity" {
		t.Fatal("durable registry grew past its technical bound")
	}
}

func silent(t *testing.T, conn net.Conn, wait time.Duration) {
	t.Helper()
	conn.SetReadDeadline(time.Now().Add(wait))
	if message, err := ReadMessage(conn); err == nil {
		t.Fatalf("unexpected %s during quiet interval", message.Op)
	} else if e, ok := err.(net.Error); !ok || !e.Timeout() {
		t.Fatalf("connection failed while waiting: %v", err)
	}
	conn.SetDeadline(time.Now().Add(3 * time.Second))
}

func TestHostUDPTimeoutOutlivesInitialHandshakeDeadline(t *testing.T) {
	for _, mode := range []string{"tls", "mux"} {
		t.Run(mode, func(t *testing.T) {
			f := newFixture(t, Config{HandshakeTimeout: 250 * time.Millisecond, DatagramReadyTimeout: 500 * time.Millisecond})
			host, _ := f.register(t, deviceA, randomKey(t))
			var viewer net.Conn
			if mode == "mux" {
				viewer = f.mux(t).open(t)
			} else {
				viewer = f.dial(t)
			}
			write(t, viewer, Message{Op: "datagram", DeviceID: deviceA, AccessKey: f.access})
			offered := read(t, host, "incomingDatagram")
			if code := read(t, viewer, "error").Error; code != "timeout" {
				t.Fatalf("expected UDP binding timeout, got %q", code)
			}
			if closed := read(t, host, "datagramClosed"); !bytes.Equal(closed.DatagramID, offered.DatagramID) {
				t.Fatal("timed out lease was not retired")
			}
		})
	}
}

func TestAssistedLeaseExchangesCandidatesOnlyAfterBothConsent(t *testing.T) {
	f := newFixture(t, Config{})
	owner := randomKey(t)
	registration := f.dial(t)
	write(t, registration, Message{Op: "register", AccessKey: f.access, DeviceID: deviceA, OwnerKey: owner, Assist: true})
	read(t, registration, "registered")
	lease := f.dial(t)
	write(t, lease, Message{Op: "datagram", DeviceID: deviceA, AccessKey: f.access, Assist: true})
	host := read(t, registration, "incomingDatagram")
	if !host.Assist || host.ProbeUDPPort != 0 {
		t.Fatal("legacy Serve should offer assistance without an auxiliary port")
	}
	var id [16]byte
	copy(id[:], host.DatagramID)
	dialUDP := func() *net.UDPConn {
		conn, err := net.DialUDP("udp", nil, f.udpAddress)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { conn.Close() })
		return conn
	}
	hostSocket, viewerSocket, rebound := dialUDP(), dialUDP(), dialUDP()
	sequence := [2]uint64{}
	send := func(conn *net.UDPConn, side byte, key []byte) {
		sequence[side]++
		data, err := EncodeDatagram(Datagram{Side: side, Sequence: sequence[side], ID: id}, key)
		if err != nil {
			t.Fatal(err)
		}
		if _, err = conn.Write(data); err != nil {
			t.Fatal(err)
		}
	}
	send(hostSocket, 1, host.DatagramKey)
	viewer := read(t, lease, "datagramReady")
	if !viewer.Assist || viewer.ProbeUDPPort != 0 {
		t.Fatal("legacy Serve should offer assistance without an auxiliary port")
	}
	send(viewerSocket, 0, viewer.DatagramKey)
	until(t, func() bool {
		f.server.mu.Lock()
		defer f.server.mu.Unlock()
		entry := f.server.datagrams[id]
		if entry == nil {
			return false
		}
		entry.mu.Lock()
		defer entry.mu.Unlock()
		return entry.addresses[0].IsValid()
	})
	if f.server.Snapshot().AssistedLeases != 1 {
		t.Fatal("assisted lease was not counted")
	}
	write(t, lease, Message{Op: "assist", DatagramID: id[:], Candidates: []Candidate{{Kind: "host", Address: "192.0.2.10", Port: 5000}}})
	// One consent alone must not reveal either Mac's address.
	silent(t, lease, 80*time.Millisecond)
	silent(t, registration, 40*time.Millisecond)
	consentStarted := time.Now()
	write(t, registration, Message{Op: "assist", DatagramID: id[:], Candidates: []Candidate{{Kind: "host", Address: "2001:db8::7", Port: 6000}}})
	viewerList := read(t, lease, "peerCandidates").Candidates
	hostList := read(t, registration, "peerCandidates").Candidates
	if elapsed := time.Since(consentStarted); elapsed >= 500*time.Millisecond {
		t.Fatalf("initial candidate exchange waited for rebinding throttle: %v", elapsed)
	}
	port := func(conn *net.UDPConn) int { return conn.LocalAddr().(*net.UDPAddr).Port }
	expectedViewer := []Candidate{{"srflx", "127.0.0.1", port(hostSocket)}, {"host", "2001:db8::7", 6000}}
	expectedHost := []Candidate{{"srflx", "127.0.0.1", port(viewerSocket)}, {"host", "192.0.2.10", 5000}}
	if candidateKey(viewerList) != candidateKey(expectedViewer) || candidateKey(hostList) != candidateKey(expectedHost) {
		t.Fatalf("candidate lists differ: %v %v", viewerList, hostList)
	}
	// An authenticated NAT rebinding updates only the side whose peer moved.
	send(rebound, 1, host.DatagramKey)
	updated := read(t, lease, "peerCandidates").Candidates
	if len(updated) != 2 || updated[0].Port != port(rebound) {
		t.Fatalf("rebinding was not announced: %v", updated)
	}
	silent(t, registration, 200*time.Millisecond)
	// Leases and registrations stay usable after assistance.
	write(t, lease, Message{Op: "ping"})
	read(t, lease, "pong")
	write(t, registration, Message{Op: "ping"})
	read(t, registration, "pong")

	// The viewer changes its mapping during a registration outage. No extra
	// assist request or binding change should be needed to deliver it on resume.
	registration.Close()
	until(t, func() bool { return f.server.Snapshot().OnlineDevices == 0 })
	moved := dialUDP()
	send(moved, 0, viewer.DatagramKey)
	expectedHost[0].Port = port(moved)
	until(t, func() bool {
		f.server.mu.RLock()
		defer f.server.mu.RUnlock()
		entry := f.server.datagrams[id]
		if entry == nil {
			return false
		}
		entry.mu.Lock()
		defer entry.mu.Unlock()
		return int(entry.addresses[0].Port()) == port(moved) && len(entry.notify) == 0
	})
	resumed := f.dial(t)
	write(t, resumed, Message{Op: "register", AccessKey: f.access, DeviceID: deviceA, OwnerKey: owner, Assist: true})
	read(t, resumed, "registered")
	update := read(t, resumed, "peerCandidates")
	if !bytes.Equal(update.DatagramID, id[:]) || candidateKey(update.Candidates) != candidateKey(expectedHost) {
		t.Fatalf("resumed host missed the current viewer mapping: %v", update.Candidates)
	}
	send(moved, 0, viewer.DatagramKey)
	silent(t, resumed, 100*time.Millisecond)
	silent(t, lease, 100*time.Millisecond)
	resumed.Close()
	until(t, func() bool { return f.server.Snapshot().OnlineDevices == 0 })
	disabled, _ := f.register(t, deviceA, owner)
	send(viewerSocket, 0, viewer.DatagramKey)
	silent(t, disabled, 1200*time.Millisecond)
	write(t, lease, Message{Op: "ping"})
	read(t, lease, "pong")
}

func TestInitialCandidateWait(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		lease := &datagramLease{notify: make(chan struct{}, 1), done: make(chan struct{})}
		lease.addresses = [2]netip.AddrPort{netip.MustParseAddrPort("192.0.2.1:4000"), netip.MustParseAddrPort("[2001:db8::2]:5000")}
		check := func(first bool, want time.Duration, ok bool) {
			t.Helper()
			lease.wake()
			start := time.Now()
			got := lease.waitForCandidateUpdate(first)
			if got != ok || time.Since(start) != want {
				t.Fatalf("candidate wake=%v after %s, want %v after %s", got, time.Since(start), ok, want)
			}
		}
		check(true, 0, true) // No auxiliary listener.
		lease.probePort = 7444
		check(false, 0, true) // Subsequent changes keep their existing pacing.
		lease.observeProbe(0, lease.addresses[0])
		lease.observeProbe(1, netip.MustParseAddrPort("192.0.2.2:5001"))
		// The other family is useful but cannot complete a pair. Repeated
		// notifications must not move the deadline if this port is blocked.
		time.AfterFunc(250*time.Millisecond, lease.wake)
		check(true, 300*time.Millisecond, true)
		time.AfterFunc(50*time.Millisecond, func() {
			lease.mu.Lock()
			lease.observeProbe(1, lease.addresses[1])
			lease.mu.Unlock()
			lease.wake()
		})
		check(true, 50*time.Millisecond, true)
		check(true, 0, true) // Two equal mappings are still two observations.
		lease.probeIPv4[0] = netip.AddrPort{}
		time.AfterFunc(time.Millisecond, func() { close(lease.done) })
		check(true, time.Millisecond, false)
	})
}

func TestAssistedLeaseAnnouncesTwoDistinctReflexiveMappings(t *testing.T) {
	probe, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { probe.Close() })
	f := newFixtureWithProbe(t, Config{}, false, false, false, probe)
	probeAddress := probe.LocalAddr().(*net.UDPAddr)
	capabilities := []string{"tcp", "info", "mux1", "udp", "assist", "udp2", "dualProbe", "retain"}
	nodeInfo := f.dial(t)
	write(t, nodeInfo, Message{Op: "info", AccessKey: f.access})
	assertNodeMetadata(t, read(t, nodeInfo, "nodeInfo"), capabilities)
	registration := f.dial(t)
	write(t, registration, Message{Op: "register", AccessKey: f.access, DeviceID: deviceA, OwnerKey: randomKey(t), Assist: true})
	assertNodeMetadata(t, read(t, registration, "registered"), capabilities)
	lease := f.dial(t)
	write(t, lease, Message{Op: "datagram", DeviceID: deviceA, AccessKey: f.access, Assist: true})
	host := read(t, registration, "incomingDatagram")
	if host.ProbeUDPPort != probeAddress.Port || host.UDPPort != f.udpAddress.Port {
		t.Fatalf("unexpected host UDP ports: %d %d", host.UDPPort, host.ProbeUDPPort)
	}
	var id [16]byte
	copy(id[:], host.DatagramID)
	dial := func(address *net.UDPAddr) *net.UDPConn {
		conn, err := net.DialUDP("udp4", nil, address)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { conn.Close() })
		return conn
	}
	send := func(conn *net.UDPConn, side byte, sequence uint64, payload, key []byte) {
		packet, err := EncodeDatagram(Datagram{Side: side, Sequence: sequence, ID: id, Payload: payload}, key)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := conn.Write(packet); err != nil {
			t.Fatal(err)
		}
	}
	hostProbe, hostMain, viewerMain, replayProbe := dial(probeAddress), dial(f.udpAddress), dial(f.udpAddress), dial(probeAddress)
	send(replayProbe, 1, 1, nil, randomKey(t))
	until(t, func() bool { return f.server.Snapshot().RejectedDatagrams == 1 })
	send(hostProbe, 1, 1, nil, host.DatagramKey)
	// An auxiliary probe cannot complete registration, even when authenticated.
	silent(t, lease, 75*time.Millisecond)
	send(hostMain, 1, 1, nil, host.DatagramKey)
	viewer := read(t, lease, "datagramReady")
	assertNodeMetadata(t, viewer, capabilities)
	if viewer.ProbeUDPPort != probeAddress.Port || viewer.UDPPort != f.udpAddress.Port {
		t.Fatalf("unexpected viewer UDP ports: %d %d", viewer.UDPPort, viewer.ProbeUDPPort)
	}
	send(viewerMain, 0, 1, nil, viewer.DatagramKey)
	until(t, func() bool {
		f.server.mu.Lock()
		defer f.server.mu.Unlock()
		active := f.server.datagrams[id]
		if active == nil {
			return false
		}
		active.mu.Lock()
		defer active.mu.Unlock()
		return active.addresses[0].IsValid() && active.probeIPv4[1].IsValid()
	})
	send(replayProbe, 1, 1, nil, host.DatagramKey)
	until(t, func() bool { return f.server.Snapshot().RejectedDatagrams == 2 })
	write(t, lease, Message{Op: "assist", DatagramID: id[:]})
	silent(t, lease, 40*time.Millisecond)
	write(t, registration, Message{Op: "assist", DatagramID: id[:]})
	// The viewer's auxiliary observation reaches the relay just after consent.
	// A premature list would consume the next port on both endpoint-dependent NATs.
	silent(t, lease, 40*time.Millisecond)
	viewerProbe := dial(probeAddress)
	send(viewerProbe, 0, 1, nil, viewer.DatagramKey)
	viewerCandidates := read(t, lease, "peerCandidates").Candidates
	hostCandidates := read(t, registration, "peerCandidates").Candidates
	port := func(conn *net.UDPConn) int { return conn.LocalAddr().(*net.UDPAddr).Port }
	if len(hostCandidates) != 2 || hostCandidates[0].Port != port(viewerMain) || hostCandidates[1].Port != port(viewerProbe) {
		t.Fatalf("host got a partial first list: %v", hostCandidates)
	}
	expected := []Candidate{{"srflx", "127.0.0.1", port(hostMain)}, {"srflx", "127.0.0.1", port(hostProbe)}}
	if candidateKey(viewerCandidates) != candidateKey(expected) {
		t.Fatalf("expected two mappings in observation order, got %v", viewerCandidates)
	}
	// Probe payloads, even authenticated ones, must be isolated from main forwarding and sequencing.
	send(hostProbe, 1, 20, []byte("auxiliary"), host.DatagramKey)
	send(hostMain, 1, 2, []byte("main"), host.DatagramKey)
	viewerMain.SetReadDeadline(time.Now().Add(2 * time.Second))
	buffer := make([]byte, DatagramOverhead+MaxDatagramPayload)
	n, err := viewerMain.Read(buffer)
	if err != nil {
		t.Fatal(err)
	}
	packet, err := DecodeDatagram(buffer[:n], viewer.DatagramKey)
	if err != nil || !packet.Downstream || packet.Sequence != 1 || string(packet.Payload) != "main" {
		t.Fatalf("unexpected forwarded datagram: %+v (%v)", packet, err)
	}
	viewerMain.SetReadDeadline(time.Now().Add(75 * time.Millisecond))
	if n, err := viewerMain.Read(buffer); n != 0 || err == nil {
		t.Fatal("probe payload was forwarded")
	}

	send(replayProbe, 1, 21, nil, host.DatagramKey)
	expected[1].Port = port(replayProbe)
	if updated := read(t, lease, "peerCandidates").Candidates; candidateKey(updated) != candidateKey(expected) {
		t.Fatalf("updated auxiliary mapping was not announced: %v", updated)
	}
	// The duplicate serves as a barrier for processing the late probe.
	before := f.server.Snapshot().RejectedDatagrams
	send(hostProbe, 1, 19, nil, host.DatagramKey)
	send(hostProbe, 1, 19, nil, host.DatagramKey)
	until(t, func() bool { return f.server.Snapshot().RejectedDatagrams > before })
	f.server.mu.RLock()
	active := f.server.datagrams[id]
	f.server.mu.RUnlock()
	active.mu.Lock()
	defer active.mu.Unlock()
	if int(active.probeIPv4[1].Port()) != port(replayProbe) {
		t.Fatal("an out-of-order probe rolled back the auxiliary mapping")
	}
}

func TestAssistIsCapabilityGatedAndValidated(t *testing.T) {
	probe, err := net.ListenPacket("udp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { probe.Close() })
	f := newFixtureWithProbe(t, Config{}, false, false, false, probe)
	legacy, _ := f.register(t, deviceA, randomKey(t))
	lease := f.dial(t)
	write(t, lease, Message{Op: "datagram", DeviceID: deviceA, AccessKey: f.access, Assist: true})
	offered := read(t, legacy, "incomingDatagram")
	if offered.Assist || offered.ProbeUDPPort != 0 {
		t.Fatal("assistance offered to a host that never declared it")
	}
	data, _ := json.Marshal(Message{Op: "datagramReady", DatagramID: offered.DatagramID})
	if strings.Contains(string(data), "assist") || strings.Contains(string(data), "candidates") || strings.Contains(string(data), "probeUDPPort") {
		t.Fatal("unnegotiated messages changed their wire bytes")
	}
	var id [16]byte
	copy(id[:], offered.DatagramID)
	hostSocket, err := net.DialUDP("udp", nil, f.udpAddress)
	if err != nil {
		t.Fatal(err)
	}
	defer hostSocket.Close()
	packet, _ := EncodeDatagram(Datagram{Side: 1, Sequence: 1, ID: id}, offered.DatagramKey)
	hostSocket.Write(packet)
	if ready := read(t, lease, "datagramReady"); ready.Assist || ready.ProbeUDPPort != 0 {
		t.Fatal("assistance offered to a viewer of a legacy host")
	}
	// Without negotiation an assist request is an unknown operation that ends the lease.
	write(t, lease, Message{Op: "assist", DatagramID: offered.DatagramID})
	if _, err := ReadMessage(lease); err == nil {
		t.Fatal("unnegotiated assist was accepted")
	}

	capable := f.dial(t)
	write(t, capable, Message{Op: "register", AccessKey: f.access, DeviceID: deviceB, OwnerKey: randomKey(t), Assist: true})
	read(t, capable, "registered")
	plain := f.dial(t)
	write(t, plain, Message{Op: "datagram", DeviceID: deviceB, AccessKey: f.access})
	offered = read(t, capable, "incomingDatagram")
	if offered.Assist || offered.ProbeUDPPort != 0 {
		t.Fatal("assistance offered without the viewer's request")
	}
	// A host consent for an unnegotiated or vanished lease is ignored without losing the registration.
	write(t, capable, Message{Op: "assist", DatagramID: offered.DatagramID})
	write(t, capable, Message{Op: "assist", DatagramID: make([]byte, 16)})
	write(t, capable, Message{Op: "ping"})
	read(t, capable, "pong")

	for _, candidates := range [][]Candidate{
		{{Kind: "host", Address: "127.0.0.1", Port: 5000}},
		{{Kind: "host", Address: "fe80::1", Port: 5000}},
		{{Kind: "host", Address: "2001:db8::1%en0", Port: 5000}},
		{{Kind: "host", Address: "192.0.2.1/24", Port: 5000}},
		{{Kind: "host", Address: "224.0.0.1", Port: 5000}},
		{{Kind: "host", Address: "255.255.255.255", Port: 5000}},
		{{Kind: "host", Address: "0.0.0.0", Port: 5000}},
		{{Kind: "host", Address: "relay.example.com", Port: 5000}},
		{{Kind: "srflx", Address: "192.0.2.1", Port: 5000}},
		{{Kind: "host", Address: "192.0.2.1", Port: 0}},
		{{Kind: "host", Address: "192.0.2.1", Port: 1}, {Kind: "host", Address: "192.0.2.2", Port: 1},
			{Kind: "host", Address: "192.0.2.3", Port: 1}, {Kind: "host", Address: "192.0.2.4", Port: 1}, {Kind: "host", Address: "192.0.2.5", Port: 1}},
	} {
		if _, ok := LocalCandidates(candidates); ok {
			t.Fatalf("invalid local candidates accepted: %v", candidates)
		}
	}
	if normalized, ok := LocalCandidates([]Candidate{{Kind: "host", Address: "::ffff:192.0.2.9", Port: 7}}); !ok || normalized[0].Address != "192.0.2.9" {
		t.Fatal("mapped IPv4 candidate was not normalized")
	}
}

func TestReregistrationKeepsEstablishedCircuitAndLease(t *testing.T) {
	f := newFixture(t, Config{RegistrationGrace: 5 * time.Second})
	owner := randomKey(t)
	registration, registered := f.register(t, deviceA, owner)
	viewer := f.dial(t)
	write(t, viewer, Message{Op: "connect", DeviceID: deviceA, AccessKey: f.access})
	incoming := read(t, registration, "incoming")
	accepted := f.dial(t)
	write(t, accepted, Message{Op: "accept", DeviceID: deviceA, AccessKey: f.access, CircuitID: incoming.CircuitID, Registration: registered.Registration})
	read(t, viewer, "ready")
	read(t, accepted, "ready")
	lease := f.dial(t)
	write(t, lease, Message{Op: "datagram", DeviceID: deviceA, AccessKey: f.access})
	host := read(t, registration, "incomingDatagram")
	var id [16]byte
	copy(id[:], host.DatagramID)
	hostSocket, err := net.DialUDP("udp", nil, f.udpAddress)
	if err != nil {
		t.Fatal(err)
	}
	defer hostSocket.Close()
	hello, err := EncodeDatagram(Datagram{Side: 1, Sequence: 1, ID: id}, host.DatagramKey)
	if err != nil {
		t.Fatal(err)
	}
	hostSocket.Write(hello)
	read(t, lease, "datagramReady")
	pending := f.dial(t)
	write(t, pending, Message{Op: "connect", DeviceID: deviceA, AccessKey: f.access})
	read(t, registration, "incoming")

	registration.Close()
	// Only the circuit that was still waiting for the host is dropped.
	pending.SetReadDeadline(time.Now().Add(2 * time.Second))
	if _, err := ReadMessage(pending); err == nil {
		t.Fatal("unaccepted circuit survived its registration")
	}
	until(t, func() bool { return f.server.Snapshot().OnlineDevices == 0 })
	again, _ := f.register(t, deviceA, owner)
	echo := func(from, to net.Conn, data string) {
		if _, err := from.Write([]byte(data)); err != nil {
			t.Fatal(err)
		}
		buffer := make([]byte, len(data))
		to.SetReadDeadline(time.Now().Add(2 * time.Second))
		if _, err := io.ReadFull(to, buffer); err != nil || string(buffer) != data {
			t.Fatal("retained circuit stopped forwarding", err)
		}
	}
	echo(viewer, accepted, "after")
	echo(accepted, viewer, "again")
	snapshot := f.server.Snapshot()
	if snapshot.ActiveTunnels != 1 || snapshot.DatagramSessions != 1 {
		t.Fatalf("retained state lost: %+v", snapshot)
	}
	lease.Close()
	if closed := read(t, again, "datagramClosed"); !bytes.Equal(closed.DatagramID, host.DatagramID) {
		t.Fatal("new registration did not adopt the lease")
	}
}

func BenchmarkDatagramReencode(b *testing.B) {
	key := bytes.Repeat([]byte{7}, 32)
	incoming, err := EncodeDatagram(Datagram{Side: 1, Sequence: 1, Payload: make([]byte, 1100)}, key)
	if err != nil {
		b.Fatal(err)
	}
	mac := hmac.New(sha256.New, key)
	scratch := make([]byte, 0, MaxDatagramPayload+DatagramOverhead)
	b.SetBytes(1100)
	b.ReportAllocs()
	for b.Loop() {
		packet, err := decodeDatagram(incoming, mac)
		if err != nil {
			b.Fatal(err)
		}
		packet.Side, packet.Downstream = 0, true
		if _, err = appendDatagram(scratch, packet, mac); err != nil {
			b.Fatal(err)
		}
	}
}

func TestIncomingCarriesTheViewersBulkHint(t *testing.T) {
	f := newFixture(t, Config{})
	registration, _ := f.register(t, deviceA, randomKey(t))
	for _, bulk := range []bool{false, true} {
		viewer := f.dial(t)
		write(t, viewer, Message{Op: "connect", DeviceID: deviceA, AccessKey: f.access, Bulk: bulk})
		if incoming := read(t, registration, "incoming"); incoming.Bulk != bulk {
			t.Fatalf("bulk hint %v reached the host as %v", bulk, incoming.Bulk)
		}
	}
}

func TestShortDatagramsReachOnlyTheSideThatSendsThem(t *testing.T) {
	f := newFixture(t, Config{})
	registration, _ := f.register(t, deviceA, randomKey(t))
	lease := f.dial(t)
	write(t, lease, Message{Op: "datagram", DeviceID: deviceA, AccessKey: f.access})
	host := read(t, registration, "incomingDatagram")
	var id [16]byte
	copy(id[:], host.DatagramID)
	sockets := [2]*net.UDPConn{}
	for side := range sockets {
		socket, err := net.DialUDP("udp", nil, f.udpAddress)
		if err != nil {
			t.Fatal(err)
		}
		defer socket.Close()
		socket.SetDeadline(time.Now().Add(3 * time.Second))
		sockets[side] = socket
	}
	keys := [2][]byte{nil, host.DatagramKey}
	send := func(side byte, sequence uint64, short bool, payload []byte) {
		packet, err := EncodeDatagram(Datagram{Side: side, Sequence: sequence, ID: id, Payload: payload, Short: short}, keys[side])
		if err != nil {
			t.Fatal(err)
		}
		sockets[side].Write(packet)
	}
	receive := func(side byte, short bool, payload string) {
		buffer := make([]byte, 2048)
		n, err := sockets[side].Read(buffer)
		if err != nil {
			t.Fatal(err)
		}
		overhead := DatagramOverhead
		if short {
			overhead = ShortDatagramOverhead
		}
		packet, err := DecodeDatagram(buffer[:n], keys[side])
		if err != nil || packet.Short != short || n != overhead+len(payload) || !packet.Downstream || packet.Side != side || string(packet.Payload) != payload {
			t.Fatalf("side %d received %d bytes, short %v: %v", side, n, packet.Short, err)
		}
	}
	send(1, 1, false, nil)
	keys[0] = read(t, lease, "datagramReady").DatagramKey
	// The viewer speaks the short form and the host does not: each gets what it sent.
	send(0, 1, true, nil)
	send(0, 2, true, []byte("to host"))
	receive(1, false, "to host")
	send(1, 2, false, []byte("to viewer"))
	receive(0, true, "to viewer")
	// A replayed sequence is refused whichever form carries it.
	send(0, 2, false, []byte("replayed"))
	send(1, 3, true, []byte("host upgraded"))
	receive(0, true, "host upgraded")
	send(0, 3, true, []byte("both short"))
	receive(1, true, "both short")
	send(1, 5, true, []byte("new"))
	receive(0, true, "new")
	send(1, 4, false, []byte("late long"))
	receive(0, true, "late long")
	send(0, 4, true, []byte("still short"))
	receive(1, true, "still short")

	tampered, _ := EncodeDatagram(Datagram{Side: 0, Sequence: 9, ID: id, Payload: []byte("x"), Short: true}, keys[0])
	tampered[len(tampered)-1] ^= 1
	if _, err := DecodeDatagram(tampered, keys[0]); err == nil {
		t.Fatal("a short datagram with a wrong tag was accepted")
	}
	vector, _ := EncodeDatagram(Datagram{Side: 1, Downstream: true, Sequence: 0x0102_0304_0506, ID: [16]byte{15: 7}, Payload: []byte{0, 128, 255}, Short: true}, make([]byte, 32))
	if hex.EncodeToString(vector) != "a3000000000000000000000000000000070102030405060080ff5bbfed9c70626b39d86fb7eec1bd98d1" {
		t.Fatal("Go and native short datagram contracts diverged")
	}
}

type wrappedDatagramSocket struct{ net.PacketConn }

func TestDatagramsForwardBetweenNativeAndWrappedReaders(t *testing.T) {
	// Force a different reader on each side without relying on the kernel's
	// SO_REUSEPORT distribution. The clients accept replies from either shard.
	listen := func() *net.UDPConn {
		c, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { c.Close() })
		return c
	}
	native, wrapped, host, viewer := listen(), listen(), listen(), listen()
	id := [16]byte{7}
	d := &datagramLease{hostReady: make(chan struct{})}
	for side := range d.keys {
		copy(d.keys[side][:], randomKey(t))
	}
	s := &Server{datagrams: map[[16]byte]*datagramLease{id: d}}
	go s.serveUDP(native)
	go s.serveUDP(wrappedDatagramSocket{wrapped})
	send := func(client, reader *net.UDPConn, side byte, seq uint64, data string) {
		t.Helper()
		packet, err := EncodeDatagram(Datagram{Side: side, Sequence: seq, ID: id, Payload: []byte(data)}, d.keys[side][:])
		if err != nil {
			t.Fatal(err)
		}
		if _, err := client.WriteToUDP(packet, reader.LocalAddr().(*net.UDPAddr)); err != nil {
			t.Fatal(err)
		}
	}
	receive := func(client *net.UDPConn, side byte, expected string) {
		t.Helper()
		var b [2048]byte
		client.SetReadDeadline(time.Now().Add(2 * time.Second))
		n, _, err := client.ReadFromUDP(b[:])
		if err != nil {
			t.Fatalf("%q missing: %v", expected, err)
		}
		packet, err := DecodeDatagram(b[:n], d.keys[side][:])
		if err != nil || !packet.Downstream || packet.Side != side || string(packet.Payload) != expected {
			t.Fatalf("invalid mixed-reader delivery for side %d: %v", side, err)
		}
	}
	send(host, native, 1, 1, "")
	select {
	case <-d.hostReady:
	case <-time.After(2 * time.Second):
		t.Fatal("native listener did not bind host")
	}
	send(viewer, wrapped, 0, 1, "wrapped to native")
	receive(host, 1, "wrapped to native")
	send(host, native, 1, 2, "native to wrapped")
	receive(viewer, 0, "native to wrapped")
	// Rebind via the other reader and ensure no stale cached destination survives.
	rebound := listen()
	send(rebound, wrapped, 1, 3, "new port")
	receive(viewer, 0, "new port")
	send(viewer, native, 0, 2, "after rebind")
	receive(rebound, 1, "after rebind")
}

func TestDatagramsForwardAcrossSocketsSharingThePort(t *testing.T) {
	fixtureDatagramSockets = 4
	defer func() { fixtureDatagramSockets = 1 }()
	f := newFixture(t, Config{})
	registration, _ := f.register(t, deviceA, randomKey(t))
	lease := f.dial(t)
	write(t, lease, Message{Op: "datagram", DeviceID: deviceA, AccessKey: f.access})
	host := read(t, registration, "incomingDatagram")
	var id [16]byte
	copy(id[:], host.DatagramID)
	keys := [2][]byte{nil, host.DatagramKey}
	var sequences [2]uint64
	// Every packet leaves a new source port, so the kernel may hand it to any of the node's sockets.
	exchange := func(side byte, payload string, receiver *net.UDPConn) *net.UDPConn {
		socket, err := net.DialUDP("udp", nil, f.udpAddress)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { socket.Close() })
		socket.SetDeadline(time.Now().Add(3 * time.Second))
		sequences[side]++
		packet, _ := EncodeDatagram(Datagram{Side: side, Sequence: sequences[side], ID: id, Payload: []byte(payload), Short: true}, keys[side])
		socket.Write(packet)
		if receiver != nil {
			buffer := make([]byte, 2048)
			n, err := receiver.Read(buffer)
			if err != nil {
				t.Fatalf("%q was not forwarded: %v", payload, err)
			}
			if got, err := DecodeDatagram(buffer[:n], keys[1-side]); err != nil || string(got.Payload) != payload {
				t.Fatalf("%q arrived as %q: %v", payload, got.Payload, err)
			}
		}
		return socket
	}
	hostSocket := exchange(1, "", nil)
	keys[0] = read(t, lease, "datagramReady").DatagramKey
	viewerSocket := exchange(0, "", nil)
	until(t, func() bool {
		f.server.mu.Lock()
		defer f.server.mu.Unlock()
		entry := f.server.datagrams[id]
		if entry == nil {
			return false
		}
		entry.mu.Lock()
		defer entry.mu.Unlock()
		return entry.addresses[0].IsValid()
	})
	for round := range 24 {
		viewerSocket = exchange(0, "to host "+strconv.Itoa(round), hostSocket)
		hostSocket = exchange(1, "to viewer "+strconv.Itoa(round), viewerSocket)
	}
}

func TestDualStackMappingOrderDedupAndBound(t *testing.T) {
	ipv4 := netip.MustParseAddrPort("192.0.2.1:41000")
	second := netip.MustParseAddrPort("192.0.2.1:41002")
	ipv6 := netip.MustParseAddrPort("[2001:db8::1]:45001")
	for _, order := range [][2]netip.AddrPort{{second, ipv6}, {ipv6, second}} {
		var lease datagramLease
		lease.addresses[1] = ipv4
		for _, addr := range order {
			if !lease.observeProbe(1, addr) || lease.observeProbe(1, addr) {
				t.Fatal("probe change was not deduplicated")
			}
		}
		for i := 0; i < MaxLocalCandidates; i++ {
			lease.local[1] = append(lease.local[1], Candidate{"host", "10.0.0.1", 1000 + i})
		}
		candidates := lease.peerCandidates(1)
		if len(candidates) != 3+MaxLocalCandidates || len(candidates) > MaxPeerCandidates || candidates[0].Port != 41000 ||
			candidates[1].Port != 41002 || candidates[2].Address != "2001:db8::1" || len(lease.peerCandidates(0)) != 0 {
			t.Fatalf("unexpected dual-stack candidates: %v", candidates)
		}
		lease.observeProbe(1, ipv4)
		candidates = lease.peerCandidates(1)
		if len(candidates) != 2+MaxLocalCandidates || candidates[1].Address != "2001:db8::1" || lease.addresses[1] != ipv4 {
			t.Fatal("matching auxiliary IPv4 did not clear stale port, displaced IPv6 or changed forwarding")
		}
		lease.addresses[1] = ipv6
		candidates = lease.peerCandidates(1)
		if len(candidates) != 2+MaxLocalCandidates || candidates[0].Address != "2001:db8::1" || candidates[1].Port != 41000 {
			t.Fatal("IPv6 primary was reordered or duplicated")
		}
	}
}
