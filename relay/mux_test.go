package relay

import (
	"bytes"
	"crypto/rand"
	"encoding/binary"
	"encoding/hex"
	"io"
	"net"
	"sync/atomic"
	"testing"
	"time"
)

// muxClient is the client half of a session, driving the same frame code as the node.
type muxClient struct {
	f       *fixture
	session *muxSession
}

func (f *fixture) mux(t *testing.T) *muxClient {
	t.Helper()
	return f.muxAs(t, Message{Op: "mux", AccessKey: f.access})
}

func (f *fixture) muxAs(t *testing.T, credential Message) *muxClient {
	t.Helper()
	conn := f.dial(t)
	write(t, conn, credential)
	reply := read(t, conn, "muxReady")
	if len(reply.Session) != 64 || len(reply.Resume) != 32 {
		t.Fatal("node did not issue a session and resume secret")
	}
	conn.SetDeadline(time.Time{})
	client := &muxClient{f, newMuxSession(reply.Session, reply.Resume, true)}
	go client.session.write()
	t.Cleanup(func() { client.session.kill(net.ErrClosed) })
	client.session.attach(conn, false)
	go client.session.read(conn, time.Minute)
	return client
}

// open starts a stream. A client waits for the offset exchange of a resume before opening one.
func (c *muxClient) open(t *testing.T) net.Conn {
	t.Helper()
	var stream *muxStream
	until(t, func() bool {
		m := c.session
		m.mu.Lock()
		defer m.mu.Unlock()
		if !m.ready {
			return false
		}
		m.opened++
		stream = m.newStream(m.opened)
		m.queue(muxOpen, stream.id)
		return true
	})
	stream.SetDeadline(time.Now().Add(5 * time.Second))
	return stream
}

func (c *muxClient) drop() {
	c.session.mu.Lock()
	conn := c.session.conn
	c.session.mu.Unlock()
	if conn != nil {
		conn.Close()
	}
}

func (c *muxClient) resume(t *testing.T) {
	t.Helper()
	conn := c.f.dial(t)
	write(t, conn, Message{Op: "mux", Session: c.session.id, Resume: c.session.secret})
	if reply := read(t, conn, "muxReady"); reply.Resume != nil {
		t.Fatal("resume repeated the session secret")
	}
	conn.SetDeadline(time.Time{})
	c.session.attach(conn, true)
	go c.session.read(conn, time.Minute)
}

// muxCircuit registers deviceA and connects a viewer to it, every request on a stream of two sessions.
func muxCircuit(t *testing.T, f *fixture) (host, viewer *muxClient, registration, hostSide, viewerSide net.Conn) {
	t.Helper()
	host, viewer = f.mux(t), f.mux(t)
	registration = host.open(t)
	write(t, registration, Message{Op: "register", AccessKey: f.access, DeviceID: deviceA, OwnerKey: randomKey(t)})
	registered := read(t, registration, "registered")
	viewerSide = viewer.open(t)
	write(t, viewerSide, Message{Op: "connect", AccessKey: f.access, DeviceID: deviceA})
	incoming := read(t, registration, "incoming")
	hostSide = host.open(t)
	write(t, hostSide, Message{Op: "accept", AccessKey: f.access, DeviceID: deviceA, CircuitID: incoming.CircuitID, Registration: registered.Registration})
	read(t, viewerSide, "ready")
	read(t, hostSide, "ready")
	return
}

func TestMuxSharesOneConnectionAmongRequests(t *testing.T) {
	f := newFixture(t, Config{})
	_, viewer, registration, hostSide, viewerSide := muxCircuit(t, f)
	if connections := f.server.Snapshot().Connections; connections != 2 {
		t.Fatalf("a registration and a circuit used %d node connections instead of one per client", connections)
	}
	if load := f.server.Snapshot(); load.SlotsUsed != 5 || load.SlotCapacity != 1024 {
		t.Fatalf("expected two transports and three streams in the same slot pool: %+v", load)
	}
	// More than one window in each direction proves acknowledgements keep both senders moving.
	left, right := make([]byte, 3*muxWindow+17), make([]byte, 2*muxWindow+5)
	rand.Read(left)
	rand.Read(right)
	failures := make(chan error, 2)
	go func() { _, err := viewerSide.Write(left); failures <- err }()
	go func() { _, err := hostSide.Write(right); failures <- err }()
	fromViewer, fromHost := make([]byte, len(left)), make([]byte, len(right))
	if _, err := io.ReadFull(hostSide, fromViewer); err != nil {
		t.Fatal(err)
	}
	if _, err := io.ReadFull(viewerSide, fromHost); err != nil {
		t.Fatal(err)
	}
	for range 2 {
		if err := <-failures; err != nil {
			t.Fatal(err)
		}
	}
	if !bytes.Equal(left, fromViewer) || !bytes.Equal(right, fromHost) {
		t.Fatal("multiplexed circuit changed opaque bytes")
	}

	info := viewer.open(t)
	write(t, info, Message{Op: "info", AccessKey: f.access, DeviceID: deviceA})
	if reply := read(t, info, "nodeInfo"); reply.DeviceOnline == nil || !*reply.DeviceOnline {
		t.Fatal("a host registered on a stream is not online")
	}
	nested := viewer.open(t)
	write(t, nested, Message{Op: "mux", AccessKey: f.access})
	if read(t, nested, "error").Error != "unsupported" {
		t.Fatal("a stream opened a nested session")
	}
	unauthorized := viewer.open(t)
	write(t, unauthorized, Message{Op: "connect", AccessKey: make([]byte, 32), DeviceID: deviceA})
	if read(t, unauthorized, "error").Error != "unauthorized" {
		t.Fatal("a stream skipped its own authorization")
	}

	// Closing the viewer's stream ends the circuit for the host after the bytes already written.
	viewerSide.Write([]byte("last"))
	viewerSide.Close()
	tail, err := io.ReadAll(hostSide)
	if err != nil || string(tail) != "last" {
		t.Fatalf("host read %q, %v at the end of the circuit", tail, err)
	}
	until(t, func() bool { return f.server.Snapshot().ActiveTunnels == 0 })
	write(t, registration, Message{Op: "ping"})
	read(t, registration, "pong")
}

func TestMuxResumeContinuesStreamsAcrossTransportLoss(t *testing.T) {
	f := newFixture(t, Config{})
	host, viewer, registration, hostSide, viewerSide := muxCircuit(t, f)
	for _, stream := range []net.Conn{hostSide, viewerSide} {
		stream.SetDeadline(time.Now().Add(20 * time.Second))
	}
	left, right := make([]byte, 6*muxWindow+3), make([]byte, 5*muxWindow+11)
	rand.Read(left)
	rand.Read(right)
	failures := make(chan error, 2)
	go func() { _, err := viewerSide.Write(left); failures <- err }()
	go func() { _, err := hostSide.Write(right); failures <- err }()
	fromViewer, fromHost := make([]byte, len(left)), make([]byte, len(right))
	done := make(chan error, 1)
	go func() { _, err := io.ReadFull(viewerSide, fromHost); done <- err }()
	// Each client loses its connection several times while both windows are full of unacknowledged bytes.
	for read, round := 0, 0; read < len(fromViewer); round++ {
		n, err := io.ReadFull(hostSide, fromViewer[read:min(read+muxWindow, len(fromViewer))])
		if err != nil {
			t.Fatal(err)
		}
		read += n
		viewer.drop()
		if round%2 == 0 {
			host.drop()
			host.resume(t)
		}
		viewer.resume(t)
	}
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	for range 2 {
		if err := <-failures; err != nil {
			t.Fatal(err)
		}
	}
	if !bytes.Equal(left, fromViewer) || !bytes.Equal(right, fromHost) {
		t.Fatal("a resumed circuit lost, repeated or reordered bytes")
	}
	if snapshot := f.server.Snapshot(); snapshot.ActiveTunnels != 1 || snapshot.OnlineDevices != 1 {
		t.Fatalf("transport loss changed node state: %+v", snapshot)
	}

	// While a client has no transport its registration stays online and requests wait for it.
	host.drop()
	until(t, func() bool { host.session.mu.Lock(); defer host.session.mu.Unlock(); return host.session.conn == nil })
	second := viewer.open(t)
	write(t, second, Message{Op: "connect", AccessKey: f.access, DeviceID: deviceA})
	// A stream opened while detached has its open frame implied by the resume.
	host.resume(t)
	if incoming := read(t, registration, "incoming"); len(incoming.CircuitID) != 64 {
		t.Fatal("a request made while the host was detached did not reach it after resume")
	}
}

func TestMuxSessionExpiresWithoutResume(t *testing.T) {
	f := newFixture(t, Config{RegistrationGrace: 300 * time.Millisecond})
	host, _, _, _, viewerSide := muxCircuit(t, f)
	// A transport replaced while alive does not start the clock for the one that replaced it.
	host.resume(t)
	time.Sleep(200 * time.Millisecond)
	host.drop()
	time.Sleep(200 * time.Millisecond)
	if f.server.Snapshot().OnlineDevices != 1 {
		t.Fatal("a session expired before its last transport had been gone for the grace")
	}
	host.resume(t)
	stranger := f.dial(t)
	write(t, stranger, Message{Op: "mux", Session: host.session.id, Resume: make([]byte, 32)})
	if read(t, stranger, "error").Error != "expired" {
		t.Fatal("a wrong resume secret took over a session")
	}
	host.drop()
	until(t, func() bool { return f.server.Snapshot().OnlineDevices == 0 })
	var buffer [1]byte
	if _, err := viewerSide.Read(buffer[:]); err == nil {
		t.Fatal("a circuit outlived its expired host session")
	}
	late := f.dial(t)
	write(t, late, Message{Op: "mux", Session: host.session.id, Resume: host.session.secret})
	if read(t, late, "error").Error != "expired" {
		t.Fatal("an expired session was resumed")
	}
	f.server.mu.RLock()
	sessions := len(f.server.muxes)
	f.server.mu.RUnlock()
	if sessions != 1 {
		t.Fatalf("node kept %d sessions after one expired", sessions)
	}
}

func TestMuxFrameVectorAndBounds(t *testing.T) {
	frame := appendMuxFrame(nil, muxAck, 0x01020304, 0x1122334455667788)
	if hex.EncodeToString(frame) != "03"+"01020304"+"0008"+"1122334455667788" {
		t.Fatalf("frame layout changed: %x", frame)
	}
	if hex.EncodeToString(appendMuxFrame(nil, muxOpen, 1)) != "01"+"00000001"+"0000" {
		t.Fatal("empty frame layout changed")
	}

	f := newFixture(t, Config{})
	raw := func() (net.Conn, string) {
		conn := f.dial(t)
		write(t, conn, Message{Op: "mux", AccessKey: f.access})
		return conn, read(t, conn, "muxReady").Session
	}
	alive := func(session string) bool {
		f.server.mu.RLock()
		defer f.server.mu.RUnlock()
		return f.server.muxes[session] != nil
	}
	data := func(stream uint32, n int) []byte {
		frame := append(appendMuxFrame(nil, muxData, stream), make([]byte, n)...)
		binary.BigEndian.PutUint16(frame[5:], uint16(n))
		return frame
	}
	// A sender that ignores the window is cut off instead of growing node memory.
	flood, session := raw()
	flood.Write(appendMuxFrame(nil, muxOpen, 1))
	go func() {
		for range muxWindow/muxFrameBytes + 1 {
			if _, err := flood.Write(data(1, muxFrameBytes)); err != nil {
				return
			}
		}
	}()
	until(t, func() bool { return !alive(session) })

	for name, bad := range map[string][]byte{
		"acknowledging unsent bytes": append(appendMuxFrame(nil, muxOpen, 1), appendMuxFrame(nil, muxAck, 1, 1<<40)...),
		"reusing a stream":           append(appendMuxFrame(nil, muxOpen, 3), appendMuxFrame(nil, muxOpen, 3)...),
		"syncing outside a resume":   appendMuxFrame(nil, muxSyncEnd, 0),
		"an unknown frame type":      appendMuxFrame(nil, 200, 0),
		"an oversized frame":         {muxData, 0, 0, 0, 1, 0xff, 0xff},
	} {
		conn, session := raw()
		conn.Write(bad)
		until(t, func() bool { return !alive(session) })
		if _, err := ReadMessage(conn); err == nil {
			t.Fatalf("%s kept the transport open", name)
		}
	}

	// A session without streams has nothing to resume and does not outlive its transport.
	empty, session := raw()
	empty.Close()
	until(t, func() bool { return !alive(session) })

	// The node answers pings and refuses streams beyond the per-session bound.
	conn, _ := raw()
	var opens []byte
	for id := uint32(1); id <= muxStreams+1; id++ {
		opens = appendMuxFrame(opens, muxOpen, id)
	}
	conn.Write(append(opens, appendMuxFrame(nil, muxPing, 0)...))
	var replies [2 * muxHeaderBytes]byte
	if _, err := io.ReadFull(conn, replies[:]); err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(replies[:], append(appendMuxFrame(nil, muxReset, muxStreams+1), appendMuxFrame(nil, muxPong, 0)...)) {
		t.Fatalf("unexpected replies %x", replies)
	}
}

func TestMuxAcceptsTicketsAndResumesAfterTheirExpiry(t *testing.T) {
	vectors := loadTicketVectors(t)
	var clock atomic.Int64
	clock.Store(vectors.Now)
	f := newFixture(t, ticketConfig(t, vectors, func() time.Time { return time.Unix(clock.Load(), 0) }))
	hostTicket, viewerTicket, forged := vectors.Valid["host"], vectors.Valid["viewer"], "QDT1.forged"
	requireRelayError(t, f, Message{Op: "mux", Ticket: &forged}, "unauthorized")
	host := f.muxAs(t, Message{Op: "mux", Ticket: &hostTicket})
	registration := host.open(t)
	write(t, registration, Message{Op: "register", Ticket: &hostTicket, DeviceID: ticketHostDevice, OwnerKey: randomKey(t)})
	read(t, registration, "registered")
	// The session's credential does not widen what a stream may do.
	misused := host.open(t)
	write(t, misused, Message{Op: "connect", Ticket: &hostTicket, DeviceID: ticketHostDevice})
	if read(t, misused, "error").Error != "unauthorized" {
		t.Fatal("a host ticket opened a circuit on a stream")
	}
	viewer := f.muxAs(t, Message{Op: "mux", Ticket: &viewerTicket})
	circuit := viewer.open(t)
	write(t, circuit, Message{Op: "connect", Ticket: &viewerTicket, DeviceID: ticketHostDevice})
	read(t, registration, "incoming")

	clock.Store(vectors.Now + 24*60*60 + 1)
	requireRelayError(t, f, Message{Op: "mux", Ticket: &hostTicket}, "unauthorized")
	host.drop()
	host.resume(t)
	write(t, registration, Message{Op: "ping"})
	read(t, registration, "pong")
}

func TestMuxOutageIsNotIdlenessAndCrossedClosesKeepTheTail(t *testing.T) {
	f := newFixture(t, Config{IdleTimeout: 150 * time.Millisecond, RegistrationGrace: 5 * time.Second})
	host, _, registration, hostSide, viewerSide := muxCircuit(t, f)
	// The host is without a transport for longer than a circuit may stay silent.
	host.drop()
	for range 10 {
		time.Sleep(50 * time.Millisecond)
		if _, err := viewerSide.Write([]byte("v")); err != nil {
			t.Fatal(err)
		}
	}
	host.resume(t)
	got := make([]byte, 10)
	hostSide.SetReadDeadline(time.Now().Add(5 * time.Second))
	if _, err := io.ReadFull(hostSide, got); err != nil || string(got) != "vvvvvvvvvv" {
		t.Fatalf("circuit did not outlive the outage: %q %v", got, err)
	}
	write(t, registration, Message{Op: "ping"})
	read(t, registration, "pong")

	// The peer's close crosses a close that still has a tail queued: the tail and close follow.
	session := newMuxSession("", nil, false)
	defer session.kill(net.ErrClosed)
	go session.write()
	session.mu.Lock()
	stream := session.newStream(1)
	session.mu.Unlock()
	tail := bytes.Repeat([]byte("t"), 3*muxFrameBytes)
	if _, err := stream.Write(tail); err != nil {
		t.Fatal(err)
	}
	stream.Close()
	left, right := net.Pipe()
	defer left.Close()
	session.mu.Lock()
	session.conn = right
	session.mu.Unlock()
	if current, valid := session.receive(right, muxClose, 1, nil); !current || !valid {
		t.Fatal("close refused")
	}
	session.mu.Lock()
	session.ready = true
	session.mu.Unlock()
	session.wake()
	left.SetDeadline(time.Now().Add(5 * time.Second))
	var received []byte
	for header := make([]byte, muxHeaderBytes); ; {
		if _, err := io.ReadFull(left, header); err != nil {
			t.Fatalf("after %d bytes: %v", len(received), err)
		}
		payload := make([]byte, binary.BigEndian.Uint16(header[5:]))
		io.ReadFull(left, payload)
		if header[0] == muxClose {
			break
		}
		received = append(received, payload...)
	}
	if !bytes.Equal(received, tail) {
		t.Fatalf("tail lost: %d bytes", len(received))
	}
	until(t, func() bool { session.mu.Lock(); defer session.mu.Unlock(); return len(session.streams) == 0 })
}
