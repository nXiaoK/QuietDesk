// Package mobileterminal is a viewer only. It has no TCP listener, host address,
// filesystem access or stored credentials. The desktop session carries every byte.
package mobileterminal

import (
	"encoding/json"
	"net"
	"regexp"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/google/uuid"
)

const (
	limit = 11264
	// Older Mac viewers/hosts decode control JSON with a 4096-byte cap.
	outboundChunk = 2048
)

type command struct {
	ID    uuid.UUID `json:"id"`
	Op    string    `json:"op"`
	Value string    `json:"value"`
	Frame []byte    `json:"frame"`
}

type result struct {
	OK          bool    `json:"ok"`
	Phase       string  `json:"phase"`
	Reason      string  `json:"reason,omitempty"`
	Fingerprint string  `json:"fingerprint,omitempty"`
	Remaining   int     `json:"remaining,omitempty"`
	Screen      *string `json:"screen,omitempty"`
	Frame       []byte  `json:"frame,omitempty"`
}

// Swift Codable uses an empty object for a case without associated values,
// and "_0" for the one unnamed value.
type message struct {
	ID        uuid.UUID                  `json:"id"`
	Operation map[string]json.RawMessage `json:"operation"`
}

var login = regexp.MustCompile(`^[a-zA-Z0-9_.][a-zA-Z0-9_.-]{0,63}$`)
var sessions sync.Map

type queuedFrame struct {
	operation string
	payload   []byte
}

type session struct {
	mu                         sync.Mutex
	id                         uuid.UUID
	login                      string
	phase, reason, fingerprint string
	deadline, lease            time.Time
	timer                      *time.Timer
	out                        []queuedFrame
	conn                       net.Conn
	done                       chan struct{}
	confirm                    chan struct{}
	password                   chan string
	input                      chan string
	ack                        chan struct{}
	awaitingAck, writing       bool
	screen                     transcript
}

func Dispatch(data []byte) []byte {
	var c command
	var r result
	if len(data) <= 24*1024 && json.Unmarshal(data, &c) == nil && c.ID != uuid.Nil {
		r = execute(c)
	}
	if r.Phase == "" {
		r.Phase = "ended"
		r.Reason = "unavailable"
	}
	encoded, _ := json.Marshal(r)
	return encoded
}

func execute(c command) result {
	var s *session
	if c.Op == "open" {
		if !login.MatchString(c.Value) {
			return result{}
		}
		s = &session{id: c.ID, phase: "requested", done: make(chan struct{}), confirm: make(chan struct{}, 1),
			password: make(chan string, 1), input: make(chan string, 16), ack: make(chan struct{}, 1)}
		s.mu.Lock()
		if _, exists := sessions.LoadOrStore(c.ID, s); exists {
			s.mu.Unlock()
			return result{}
		}
		s.waitUntil(time.Now().Add(65*time.Second), "denied")
		s.send("request", nil)
		s.login = c.Value
	} else {
		existing, ok := sessions.Load(c.ID)
		if !ok {
			return result{}
		}
		s = existing.(*session)
		s.mu.Lock()
	}
	defer s.mu.Unlock()
	ok := true
	if s.phase != "ended" {
		if !time.Now().Before(s.deadline) {
			s.timeout()
		}
		if s.phase != "ended" {
			switch c.Op {
			case "open", "poll":
			case "stop":
				s.end("closed", true)
			case "receive":
				s.receive(c.Frame)
			case "verify":
				if s.phase == "verify" && c.Value == s.fingerprint {
					s.phase = "authenticating"
					s.confirm <- struct{}{}
				} else {
					ok = false
				}
			case "password":
				if s.phase != "password" || len(c.Value) == 0 || len(c.Value) > 1024 {
					ok = false
					break
				}
				select {
				case s.password <- c.Value:
					s.phase = "authenticating"
				default:
					ok = false
				}
			case "input":
				if s.phase != "active" || !validInput(c.Value) {
					ok = false
					break
				}
				select {
				case s.input <- c.Value:
				default:
					ok = false
				}
			default:
				ok = false
			}
		}
	}
	r := result{OK: ok, Phase: s.phase, Fingerprint: s.fingerprint}
	if len(s.out) > 0 {
		// A frame is not in flight until the native viewer actually takes it.
		// Reject a premature ack or another data packet while ours is queued.
		next := s.out[0]
		r.Frame = next.payload
		s.out = s.out[1:]
		switch next.operation {
		case "data":
			s.awaitingAck = true
		case "ack":
			s.writing = false
		}
	}
	if s.phase == "ended" {
		r.Reason = s.reason
		sessions.CompareAndDelete(c.ID, s)
		return r
	}
	if !s.lease.IsZero() {
		r.Remaining = max(1, int((time.Until(s.lease)+time.Second-1)/time.Second))
	}
	if s.screen.dirty {
		text := s.screen.text()
		r.Screen = &text
	}
	return r
}

func validInput(v string) bool {
	switch v {
	case "\x03", "\t", "\x1b", "\x7f", "\x1b[A", "\x1b[B", "\x1b[C", "\x1b[D":
		return true
	}
	line, ok := strings.CutSuffix(v, "\r")
	return ok && len(line) <= 2048 && utf8.ValidString(line) && !strings.ContainsFunc(line, control)
}

func (s *session) waitUntil(deadline time.Time, reason string) {
	if s.timer != nil {
		s.timer.Stop()
	}
	s.deadline = deadline
	s.reason = reason
	s.timer = time.AfterFunc(time.Until(deadline), func() {
		s.mu.Lock()
		defer s.mu.Unlock()
		if s.deadline == deadline {
			s.timeout()
		}
	})
}

func (s *session) timeout() { s.end(s.reason, true) }

func (s *session) end(reason string, notify bool) {
	if s.phase == "ended" {
		return
	}
	s.timer.Stop()
	s.phase, s.reason, s.fingerprint = "ended", reason, ""
	s.login = ""
	s.out = nil
	s.screen = transcript{}
	close(s.done)
	if s.conn != nil {
		s.conn.Close()
	}
	if notify {
		if reason == "authentication" {
			reason = "failed"
		}
		s.send("end", reason)
	}
	// Also reclaim the ID if a suspended UI never polls its final result.
	time.AfterFunc(10*time.Second, func() { sessions.CompareAndDelete(s.id, s) })
}

func (s *session) send(op string, value any) {
	fields := map[string]any{}
	if value != nil {
		fields["_0"] = value
	}
	data, _ := json.Marshal(map[string]any{"id": s.id, "operation": map[string]any{op: fields}})
	s.out = append(s.out, queuedFrame{op, data})
}

func (s *session) receive(data []byte) {
	var frame message
	if len(data) > limit || json.Unmarshal(data, &frame) != nil {
		s.end("failed", true)
		return
	}
	if frame.ID != s.id {
		return
	}
	if len(frame.Operation) != 1 {
		s.end("failed", true)
		return
	}
	for op, body := range frame.Operation {
		switch op {
		case "approve":
			var approval struct {
				Minutes int `json:"_0"`
			}
			if s.phase != "requested" || json.Unmarshal(body, &approval) != nil {
				break
			}
			m := approval.Minutes
			if m != 5 && m != 15 && m != 30 {
				break
			}
			s.phase = "connecting"
			s.lease = time.Now().Add(time.Duration(m) * time.Minute)
			s.waitUntil(time.Now().Add(12*time.Second), "failed")
			s.send("connect", nil)
			return
		case "ready":
			if s.phase != "connecting" || !emptyCase(body) {
				break
			}
			s.phase = "connectingSSH"
			s.waitUntil(time.Now().Add(25*time.Second), "failed")
			local, bridge := net.Pipe()
			s.conn = bridge
			go s.forward(bridge)
			go s.run(local, s.login)
			s.login = ""
			return
		case "ack":
			if !s.awaitingAck || !emptyCase(body) {
				break
			}
			s.awaitingAck = false
			s.ack <- struct{}{}
			return
		case "data":
			var chunk struct {
				Data []byte `json:"_0"`
			}
			if s.conn == nil || s.writing || json.Unmarshal(body, &chunk) != nil || len(chunk.Data) == 0 || len(chunk.Data) > 8192 {
				break
			}
			s.writing = true
			go s.deliver(chunk.Data)
			return
		case "end":
			var e struct {
				Reason string `json:"_0"`
			}
			if json.Unmarshal(body, &e) != nil {
				break
			}
			switch e.Reason {
			case "denied", "closed", "revoked", "expired", "unavailable", "disconnected", "failed":
				s.end(e.Reason, false)
				return
			}
		}
	}
	s.end("failed", true)
}

func emptyCase(raw []byte) bool {
	var fields map[string]json.RawMessage
	return json.Unmarshal(raw, &fields) == nil && fields != nil && len(fields) == 0
}

// The peer must acknowledge each chunk. No polling call waits for pipe I/O.
func (s *session) forward(bridge net.Conn) {
	buf := make([]byte, outboundChunk)
	for {
		n, err := bridge.Read(buf)
		if err != nil {
			return
		}
		s.mu.Lock()
		if s.phase == "ended" {
			s.mu.Unlock()
			return
		}
		s.send("data", buf[:n])
		s.mu.Unlock()
		select {
		case <-s.done:
			return
		case <-s.ack:
		}
	}
}

func (s *session) deliver(chunk []byte) {
	_, err := s.conn.Write(chunk)
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.phase == "ended" {
		return
	}
	if err != nil {
		s.end("failed", true)
		return
	}
	s.send("ack", nil)
}
