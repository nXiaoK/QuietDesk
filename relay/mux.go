package relay

import (
	"encoding/binary"
	"errors"
	"io"
	"net"
	"os"
	"sort"
	"sync"
	"time"
)

// A mux session carries many relay requests over one TLS connection and survives the loss of that
// connection: each stream keeps the bytes its peer has not acknowledged, and a new connection that
// presents the session's resume secret continues every stream where its peer stopped receiving.
//
// Frame: type u8, stream u32, length u16 (network order), then at most muxFrameBytes of payload.
const (
	muxOpen  byte = iota + 1 // client opens a stream; identifiers only grow
	muxData                  // stream bytes
	muxAck                   // u64: total bytes the receiving application has consumed
	muxClose                 // sender wrote everything and stopped; answered with the peer's own close
	muxReset                 // stream abandoned; no answer
	muxPing                  // answered with muxPong
	muxPong
	muxSync    // resume only, u64: total bytes received on a stream that is still alive
	muxSyncEnd // resume only: the list of live streams is complete
)

const (
	muxHeaderBytes  = 7
	muxFrameBytes   = 16 << 10
	muxWindow       = 256 << 10 // unacknowledged bytes a sender may hold per stream
	muxStreams      = 64
	muxControlBytes = 64 << 10
	muxLinger       = 30 * time.Second
	muxWriteTimeout = 10 * time.Second
)

var (
	errMuxProtocol = errors.New("relay mux protocol violation")
	errMuxReset    = errors.New("relay mux stream reset")
	errMuxExpired  = errors.New("relay mux session expired")
)

type muxSession struct {
	id     string
	secret []byte
	client bool
	// accept receives each stream a client opens. It runs outside the session lock.
	accept func(*muxStream)
	ended  func()

	mu         sync.Mutex
	conn       net.Conn
	attached   uint64
	attachedAt time.Time
	// ready is false between a resumed attach and the exchange of stream offsets.
	ready   bool
	syncing map[uint32]uint64
	streams map[uint32]*muxStream
	opened  uint32
	control []byte
	err     error
	kick    chan struct{}
	dead    chan struct{}
}

func newMuxSession(id string, secret []byte, client bool) *muxSession {
	return &muxSession{id: id, secret: secret, client: client, streams: make(map[uint32]*muxStream),
		kick: make(chan struct{}, 1), dead: make(chan struct{})}
}

func appendMuxFrame(buffer []byte, kind byte, stream uint32, value ...uint64) []byte {
	buffer = append(buffer, kind)
	buffer = binary.BigEndian.AppendUint32(buffer, stream)
	buffer = binary.BigEndian.AppendUint16(buffer, uint16(8*len(value)))
	for _, v := range value {
		buffer = binary.BigEndian.AppendUint64(buffer, v)
	}
	return buffer
}

func (m *muxSession) wake() {
	select {
	case m.kick <- struct{}{}:
	default:
	}
}

// queue appends a control frame; the caller holds m.mu.
func (m *muxSession) queue(kind byte, stream uint32, value ...uint64) {
	if m.conn != nil {
		m.control = appendMuxFrame(m.control, kind, stream, value...)
		m.wake()
	}
}

func (m *muxSession) newStream(id uint32) *muxStream {
	stream := &muxStream{session: m, id: id, readable: make(chan struct{}, 1), writable: make(chan struct{}, 1), dead: make(chan struct{})}
	m.streams[id] = stream
	return stream
}

// attach makes conn the session's transport. A resumed transport carries no stream data until
// both sides have exchanged how much of every stream they received.
func (m *muxSession) attach(conn net.Conn, resume bool) (generation uint64) {
	m.mu.Lock()
	if m.err != nil {
		m.mu.Unlock()
		return 0
	}
	previous := m.conn
	m.conn, m.ready, m.control, m.syncing = conn, !resume, nil, nil
	m.attached++
	m.attachedAt = time.Now()
	generation = m.attached
	if resume {
		m.syncing = make(map[uint32]uint64)
		if m.client {
			for id, stream := range m.streams {
				m.control = appendMuxFrame(m.control, muxSync, id, stream.received)
			}
			m.control = appendMuxFrame(m.control, muxSyncEnd, 0)
		}
	}
	m.mu.Unlock()
	if previous != nil {
		previous.Close()
	}
	m.wake()
	return generation
}

func (m *muxSession) detach(conn net.Conn) {
	m.mu.Lock()
	if m.conn == conn {
		m.conn, m.ready, m.control, m.syncing = nil, false, nil, nil
	}
	m.mu.Unlock()
	conn.Close()
}

func (m *muxSession) kill(err error) {
	m.mu.Lock()
	if m.err != nil {
		m.mu.Unlock()
		return
	}
	m.err = err
	close(m.dead)
	for _, stream := range m.streams {
		stream.fail(err)
	}
	conn := m.conn
	m.conn = nil
	m.mu.Unlock()
	if conn != nil {
		conn.Close()
	}
	if m.ended != nil {
		m.ended()
	}
}

// write is the session's only transport writer, so no reader ever waits behind a blocked write.
func (m *muxSession) write() {
	frame := make([]byte, muxHeaderBytes+muxFrameBytes)
	send := func(conn net.Conn, data []byte) error {
		if len(data) == 0 {
			return nil
		}
		conn.SetWriteDeadline(time.Now().Add(muxWriteTimeout))
		_, err := conn.Write(data)
		return err
	}
	for {
		select {
		case <-m.kick:
		case <-m.dead:
			return
		}
		for {
			m.mu.Lock()
			conn, control := m.conn, m.control
			m.control = nil
			var streams []*muxStream
			if m.ready {
				for _, stream := range m.streams {
					if stream.flushed < stream.acked+uint64(len(stream.unacked)) || stream.closing && !stream.closeFlushed {
						streams = append(streams, stream)
					}
				}
			}
			m.mu.Unlock()
			if conn == nil || len(control) == 0 && len(streams) == 0 {
				break
			}
			err := send(conn, control)
			for _, stream := range streams {
				for err == nil {
					m.mu.Lock()
					if m.conn != conn || !m.ready || m.streams[stream.id] != stream {
						m.mu.Unlock()
						break
					}
					n := copy(frame[muxHeaderBytes:], stream.unacked[stream.flushed-stream.acked:])
					stream.flushed += uint64(n)
					kind := muxData
					if n == 0 {
						if !stream.closing || stream.closeFlushed {
							m.mu.Unlock()
							break
						}
						stream.closeFlushed, kind = true, muxClose
						if stream.remoteClosed {
							delete(m.streams, stream.id)
						}
					}
					m.mu.Unlock()
					frame[0] = kind
					binary.BigEndian.PutUint32(frame[1:], stream.id)
					binary.BigEndian.PutUint16(frame[5:], uint16(n))
					err = send(conn, frame[:muxHeaderBytes+n])
				}
			}
			if err != nil {
				m.detach(conn)
				break
			}
		}
	}
}

// read serves one transport until it fails. The session outlives it unless the peer broke the protocol.
func (m *muxSession) read(conn net.Conn, idle time.Duration) {
	defer m.detach(conn)
	var header [muxHeaderBytes]byte
	payload := make([]byte, muxFrameBytes)
	for {
		conn.SetReadDeadline(time.Now().Add(idle))
		if _, err := io.ReadFull(conn, header[:]); err != nil {
			return
		}
		n := int(binary.BigEndian.Uint16(header[5:]))
		if n > muxFrameBytes {
			m.kill(errMuxProtocol)
			return
		}
		if _, err := io.ReadFull(conn, payload[:n]); err != nil {
			return
		}
		current, valid := m.receive(conn, header[0], binary.BigEndian.Uint32(header[1:]), payload[:n])
		if !valid {
			m.kill(errMuxProtocol)
			return
		}
		if !current {
			return
		}
	}
}

func (m *muxSession) receive(conn net.Conn, kind byte, id uint32, payload []byte) (current, valid bool) {
	var opened []*muxStream
	m.mu.Lock()
	defer func() {
		m.mu.Unlock()
		for _, stream := range opened {
			m.accept(stream)
		}
	}()
	if m.conn != conn {
		return false, true
	}
	if len(m.control) > muxControlBytes {
		return true, false
	}
	stream := m.streams[id]
	var value uint64
	switch kind {
	case muxAck, muxSync:
		if len(payload) != 8 {
			return true, false
		}
		value = binary.BigEndian.Uint64(payload)
	case muxData:
	default:
		if len(payload) != 0 {
			return true, false
		}
	}
	switch kind {
	case muxOpen:
		if m.client || id <= m.opened || !m.ready {
			return true, false
		}
		m.opened = id
		if len(m.streams) >= muxStreams {
			m.queue(muxReset, id)
			break
		}
		opened = append(opened, m.newStream(id))
	case muxData:
		if stream == nil {
			break
		}
		if !m.ready || stream.remoteClosed || len(stream.inbox)+len(payload) > muxWindow {
			return true, false
		}
		stream.inbox = append(stream.inbox, payload...)
		stream.received += uint64(len(payload))
		signal(stream.readable)
	case muxAck:
		if stream == nil {
			break
		}
		if value < stream.acked || value > stream.flushed {
			return true, false
		}
		stream.unacked = stream.unacked[value-stream.acked:]
		stream.acked = value
		signal(stream.writable)
	case muxClose:
		if stream == nil {
			break
		}
		stream.remoteClosed = true
		signal(stream.readable)
		signal(stream.writable)
		if stream.closing && stream.closeFlushed {
			delete(m.streams, id)
		}
	case muxReset:
		if stream != nil {
			stream.fail(errMuxReset)
		}
	case muxPing:
		m.queue(muxPong, 0)
	case muxPong:
	case muxSync:
		if m.syncing == nil || len(m.syncing) >= muxStreams {
			return true, false
		}
		m.syncing[id] = value
	case muxSyncEnd:
		if m.syncing == nil {
			return true, false
		}
		var ok bool
		if opened, ok = m.reconcile(); !ok {
			return true, false
		}
	default:
		return true, false
	}
	return true, true
}

// reconcile resumes every stream both sides still hold from the offset its peer reported and
// drops the rest. The caller holds m.mu.
func (m *muxSession) reconcile() (opened []*muxStream, valid bool) {
	peer := m.syncing
	m.syncing = nil
	for id, stream := range m.streams {
		received, known := peer[id]
		if !known {
			stream.fail(errMuxReset)
			continue
		}
		if received < stream.acked || received > stream.acked+uint64(len(stream.unacked)) {
			return nil, false
		}
		stream.flushed, stream.closeFlushed = received, false
	}
	if !m.client {
		ids := make([]uint32, 0, len(peer))
		for id := range peer {
			if m.streams[id] == nil {
				ids = append(ids, id)
			}
		}
		sort.Slice(ids, func(i, j int) bool { return ids[i] < ids[j] })
		for _, id := range ids {
			// An open frame lost with the previous transport is implied by the stream being listed.
			if id > m.opened && peer[id] == 0 && len(m.streams) < muxStreams {
				m.opened = id
				opened = append(opened, m.newStream(id))
			} else {
				m.control = appendMuxFrame(m.control, muxReset, id)
			}
		}
		for id, stream := range m.streams {
			m.control = appendMuxFrame(m.control, muxSync, id, stream.received)
		}
		m.control = appendMuxFrame(m.control, muxSyncEnd, 0)
	}
	// Acknowledgements lost with the previous transport would otherwise leave a sender waiting.
	for id, stream := range m.streams {
		m.control = appendMuxFrame(m.control, muxAck, id, stream.consumed)
		stream.ackSent = stream.consumed
	}
	m.ready = true
	m.wake()
	return opened, true
}

func signal(channel chan struct{}) {
	select {
	case channel <- struct{}{}:
	default:
	}
}

// muxStream is one request's connection inside a session.
type muxStream struct {
	session *muxSession
	id      uint32
	// Guarded by session.mu.
	inbox                       []byte
	received, consumed, ackSent uint64
	unacked                     []byte
	acked, flushed              uint64
	closing, closeFlushed       bool
	remoteClosed                bool
	err                         error

	readable, writable          chan struct{}
	dead                        chan struct{}
	readDeadline, writeDeadline muxDeadline
}

// fail ends the stream for its local user and forgets it; the caller holds session.mu.
func (s *muxStream) fail(err error) {
	if s.err == nil {
		s.err = err
		close(s.dead)
	}
	if s.session.streams[s.id] == s {
		delete(s.session.streams, s.id)
	}
}

// reset abandons a stream the node cannot serve.
func (s *muxStream) reset() {
	m := s.session
	m.mu.Lock()
	if m.streams[s.id] == s {
		m.queue(muxReset, s.id)
	}
	s.fail(errMuxReset)
	m.mu.Unlock()
}

// overdue reports whether a deadline has passed. A session that is without a transport, or
// has only just resumed, is not idle: its lifetime is bounded by the session's expiry instead.
func (s *muxStream) overdue(deadline *muxDeadline) (overdue bool, wait <-chan struct{}) {
	if !deadline.expired() {
		return false, deadline.wait()
	}
	m := s.session
	m.mu.Lock()
	suspended := m.err == nil && (m.conn == nil || m.attached > 1 && time.Since(m.attachedAt) < muxWriteTimeout)
	m.mu.Unlock()
	if !suspended {
		return true, nil
	}
	recheck := make(chan struct{})
	time.AfterFunc(200*time.Millisecond, func() { close(recheck) })
	return false, recheck
}

func (s *muxStream) Read(data []byte) (int, error) {
	m := s.session
	for {
		overdue, deadline := s.overdue(&s.readDeadline)
		if overdue {
			return 0, os.ErrDeadlineExceeded
		}
		m.mu.Lock()
		if s.err != nil {
			defer m.mu.Unlock()
			return 0, s.err
		}
		if len(s.inbox) > 0 || len(data) == 0 {
			n := copy(data, s.inbox)
			s.inbox = s.inbox[n:]
			s.consumed += uint64(n)
			if s.consumed-s.ackSent >= muxWindow/4 {
				s.ackSent = s.consumed
				m.queue(muxAck, s.id, s.consumed)
			}
			m.mu.Unlock()
			return n, nil
		}
		if s.remoteClosed {
			m.mu.Unlock()
			return 0, io.EOF
		}
		m.mu.Unlock()
		select {
		case <-s.readable:
		case <-s.dead:
		case <-deadline:
		}
	}
}

func (s *muxStream) Write(data []byte) (int, error) {
	m := s.session
	written := 0
	for len(data) > 0 {
		overdue, deadline := s.overdue(&s.writeDeadline)
		if overdue {
			return written, os.ErrDeadlineExceeded
		}
		m.mu.Lock()
		if s.err != nil {
			defer m.mu.Unlock()
			return written, s.err
		}
		if s.remoteClosed {
			m.mu.Unlock()
			return written, io.ErrClosedPipe
		}
		if room := muxWindow - len(s.unacked); room > 0 {
			n := min(room, len(data))
			s.unacked = append(s.unacked, data[:n]...)
			data = data[n:]
			written += n
			m.mu.Unlock()
			m.wake()
			continue
		}
		m.mu.Unlock()
		select {
		case <-s.writable:
		case <-s.dead:
		case <-deadline:
		}
	}
	return written, nil
}

// Close ends local use at once. The stream's unacknowledged bytes stay until the peer closes too.
func (s *muxStream) Close() error {
	m := s.session
	m.mu.Lock()
	defer m.mu.Unlock()
	if s.closing {
		return nil
	}
	s.closing = true
	if s.err == nil {
		s.err = net.ErrClosed
		close(s.dead)
	}
	if m.streams[s.id] != s {
		return nil
	}
	m.wake()
	if s.remoteClosed {
		return nil // the writer drops the stream once its tail and close are out
	}
	time.AfterFunc(muxLinger, func() {
		m.mu.Lock()
		if m.streams[s.id] == s {
			delete(m.streams, s.id)
			m.queue(muxReset, s.id)
		}
		m.mu.Unlock()
	})
	return nil
}

type muxAddr struct{}

func (muxAddr) Network() string { return "relay-mux" }
func (muxAddr) String() string  { return "relay-mux" }

func (s *muxStream) LocalAddr() net.Addr  { return muxAddr{} }
func (s *muxStream) RemoteAddr() net.Addr { return muxAddr{} }

func (s *muxStream) SetDeadline(t time.Time) error {
	s.readDeadline.set(t)
	s.writeDeadline.set(t)
	return nil
}
func (s *muxStream) SetReadDeadline(t time.Time) error  { s.readDeadline.set(t); return nil }
func (s *muxStream) SetWriteDeadline(t time.Time) error { s.writeDeadline.set(t); return nil }

// muxDeadline closes its channel when the deadline passes; a zero time never expires.
type muxDeadline struct {
	mu      sync.Mutex
	timer   *time.Timer
	passed  chan struct{}
	version uint64
}

func (d *muxDeadline) set(t time.Time) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.timer != nil {
		d.timer.Stop()
		d.timer = nil
	}
	d.version++
	if d.passed == nil {
		d.passed = make(chan struct{})
	} else {
		select {
		case <-d.passed:
			d.passed = make(chan struct{})
		default:
		}
	}
	if t.IsZero() {
		return
	}
	passed, version := d.passed, d.version
	if wait := time.Until(t); wait > 0 {
		d.timer = time.AfterFunc(wait, func() {
			d.mu.Lock()
			if d.version == version {
				close(passed)
			}
			d.mu.Unlock()
		})
	} else {
		close(passed)
	}
}

func (d *muxDeadline) wait() chan struct{} {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.passed == nil {
		d.passed = make(chan struct{})
	}
	return d.passed
}

func (d *muxDeadline) expired() bool {
	select {
	case <-d.wait():
		return true
	default:
		return false
	}
}
