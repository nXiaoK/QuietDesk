package mobileterminal

import (
	"bytes"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/json"
	"errors"
	"io"
	"net"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	"golang.org/x/crypto/ssh"
)

func invoke(t *testing.T, id uuid.UUID, op, value string, data []byte) result {
	t.Helper()
	request, _ := json.Marshal(command{id, op, value, data})
	var state result
	response := Dispatch(request)
	if json.Unmarshal(response, &state) != nil || len(state.Frame) > 4096 || bytes.Contains(response, []byte("test-only-sample")) {
		t.Fatal("invalid or sensitive bridge result")
	}
	return state
}

func incoming(id uuid.UUID, op string, value any) []byte {
	fields := map[string]any{}
	if value != nil {
		fields["_0"] = value
	}
	data, _ := json.Marshal(map[string]any{"id": strings.ToUpper(id.String()), "operation": map[string]any{op: fields}})
	return data
}

func TestLifetime(t *testing.T) {
	for _, scenario := range []string{"denied", "closed", "revoked", "expired", "disconnected", "badLease", "badLength", "outOfOrder", "timeout", "malformed"} {
		t.Run(scenario, func(t *testing.T) {
			id := uuid.New()
			if invoke(t, id, "open", "-bad", nil).OK {
				t.Fatal("unsafe login accepted")
			}
			start := invoke(t, id, "open", "fixture", nil)
			if start.Phase != "requested" || !bytes.Contains(start.Frame, []byte(`"request":{}`)) {
				t.Fatal("missing request")
			}
			if invoke(t, id, "password", "test-only-sample", nil).OK || invoke(t, id, "input", "text\r", nil).OK {
				t.Fatal("early input accepted")
			}
			if invoke(t, id, "receive", "", incoming(uuid.New(), "approve", 5)).Phase != "requested" {
				t.Fatal("stale frame accepted")
			}
			var last result
			expected, notify := scenario, false
			switch scenario {
			case "closed":
				last = invoke(t, id, "stop", "", nil)
				notify = true
			case "badLease":
				last = invoke(t, id, "receive", "", incoming(id, "approve", 6))
				expected, notify = "failed", true
			case "badLength":
				last = invoke(t, id, "receive", "", bytes.Repeat([]byte{' '}, limit+1))
				expected, notify = "failed", true
			case "malformed":
				last = invoke(t, id, "receive", "", []byte("{"))
				expected, notify = "failed", true
			case "outOfOrder":
				last = invoke(t, id, "receive", "", incoming(id, "ack", nil))
				expected, notify = "failed", true
			case "timeout":
				raw, _ := sessions.Load(id)
				s := raw.(*session)
				s.mu.Lock()
				s.waitUntil(time.Now().Add(-time.Second), "expired")
				s.mu.Unlock()
				last = invoke(t, id, "poll", "", nil)
				expected, notify = "expired", true
			default:
				last = invoke(t, id, "receive", "", incoming(id, "end", scenario))
			}
			if last.Phase != "ended" || last.Reason != expected || (len(last.Frame) > 0) != notify || last.Screen != nil || invoke(t, id, "poll", "", nil).OK {
				t.Fatal("session outlived desktop, lease or denial")
			}
		})
	}
}

func TestPlainTextAndInputBounds(t *testing.T) {
	var text transcript
	for _, b := range []byte("x\r来\b好\r\n\x1b[35mOK\x1b[0m\x1b]52;c;drop\x07\x1bPdrop\x1b\\!") {
		text.append([]byte{b})
	}
	if text.text() != "好\nOK!" {
		t.Fatal("invalid split UTF-8 or escape handling")
	}
	text.append(bytes.Repeat([]byte{'a'}, 70000))
	if len(text.lines) > 16384 || validInput("text\nmore\r") || validInput("a\x1b\r") || validInput(strings.Repeat("x", 2049)+"\r") || !validInput("中文\r") || !validInput("\x03") {
		t.Fatal("unbounded or invalid input/output")
	}
}

// This fixture only speaks SSH and compares inert bytes. It never executes a command.
func fixture(pipe net.Conn, key ssh.Signer) error {
	defer pipe.Close()
	cfg := &ssh.ServerConfig{PasswordCallback: func(c ssh.ConnMetadata, secret []byte) (*ssh.Permissions, error) {
		if c.User() == "fixture" && string(secret) == "test-only-sample" {
			return nil, nil
		}
		return nil, errors.New("wrong test input")
	}}
	cfg.AddHostKey(key)
	server, chans, reqs, err := ssh.NewServerConn(pipe, cfg)
	if err != nil {
		return err
	}
	defer server.Close()
	go ssh.DiscardRequests(reqs)
	ch := <-chans
	if ch == nil || ch.ChannelType() != "session" {
		return errors.New("missing session")
	}
	stream, requests, err := ch.Accept()
	if err != nil {
		return err
	}
	defer stream.Close()
	for _, want := range []string{"pty-req", "shell"} {
		req := <-requests
		if req == nil || req.Type != want {
			return errors.New("unexpected request")
		}
		if err := req.Reply(true, nil); err != nil {
			return err
		}
	}
	if _, err := stream.Write([]byte("合成回显\r\n")); err != nil {
		return err
	}
	want := "移动端\r\x1b[A\x03"
	b := make([]byte, len(want))
	if _, err := io.ReadFull(stream, b); err != nil {
		return err
	}
	if string(b) != want {
		return errors.New("wrong terminal input")
	}
	_, err = stream.Write([]byte("PASS"))
	if err != nil {
		return err
	}
	_, err = stream.Read(b)
	if err == nil {
		return errors.New("expected revocation")
	}
	return nil
}

func TestDesktopSSH(t *testing.T) {
	t.Run("remoteRevoke", func(t *testing.T) { checkDesktopSSH(t, true) })
	t.Run("localClose", func(t *testing.T) { checkDesktopSSH(t, false) })
}

func checkDesktopSSH(t *testing.T, remote bool) {
	_, priv, _ := ed25519.GenerateKey(rand.Reader)
	signer, _ := ssh.NewSignerFromKey(priv)
	client, server := net.Pipe()
	defer client.Close()
	_ = server.SetDeadline(time.Now().Add(10 * time.Second))
	finished := make(chan error, 1)
	go func() { finished <- fixture(server, signer) }()
	read := make(chan []byte, 1)
	go func() {
		for {
			b := make([]byte, 8192)
			n, err := client.Read(b)
			if err != nil {
				return
			}
			read <- b[:n]
		}
	}()
	id := uuid.New()
	defer invoke(t, id, "stop", "", nil)
	invoke(t, id, "open", "fixture", nil)
	approved := invoke(t, id, "receive", "", incoming(id, "approve", 5))
	if approved.Remaining != 300 || !bytes.Contains(approved.Frame, []byte(`"connect":{}`)) {
		t.Fatal("invalid lease or connect")
	}
	pending := []result{invoke(t, id, "receive", "", incoming(id, "ready", nil))}
	waiting, verified, entered := false, false, false
	deadline := time.Now().Add(9 * time.Second)
	for time.Now().Before(deadline) {
		if len(pending) == 0 {
			if !waiting {
				select {
				case chunk := <-read:
					waiting = true
					pending = append(pending, invoke(t, id, "receive", "", incoming(id, "data", chunk)))
				default:
				}
			}
			if len(pending) == 0 {
				time.Sleep(time.Millisecond)
				pending = append(pending, invoke(t, id, "poll", "", nil))
			}
		}
		r := pending[0]
		pending = pending[1:]
		if !r.OK || r.Phase == "ended" {
			t.Fatalf("unexpected %s / %s", r.Phase, r.Reason)
		}
		if len(r.Frame) > 0 {
			var m message
			if json.Unmarshal(r.Frame, &m) != nil || m.ID != id {
				t.Fatal("wrong id")
			}
			if _, ok := m.Operation["ack"]; ok {
				if !waiting {
					t.Fatal("unexpected ack")
				}
				waiting = false
			} else {
				var d struct {
					Data []byte `json:"_0"`
				}
				if json.Unmarshal(m.Operation["data"], &d) != nil || len(d.Data) == 0 {
					t.Fatal("invalid data")
				}
				if _, err := client.Write(d.Data); err != nil {
					t.Fatal("fixture closed early")
				}
				pending = append(pending, invoke(t, id, "receive", "", incoming(id, "ack", nil)))
			}
		}
		switch r.Phase {
		case "verify":
			if verified {
				continue
			}
			if r.Fingerprint != ssh.FingerprintSHA256(signer.PublicKey()) || invoke(t, id, "verify", "invalid", nil).OK || invoke(t, id, "password", "test-only-sample", nil).OK {
				t.Fatal("host verification was bypassed")
			}
			verified = true
			pending = append(pending, invoke(t, id, "verify", r.Fingerprint, nil))
		case "password":
			if !verified {
				t.Fatal("password prompt before verification")
			}
			if !entered {
				entered = true
				pending = append(pending, invoke(t, id, "password", "test-only-sample", nil))
			}
		case "active":
			if r.Screen != nil && strings.Contains(*r.Screen, "PASS") {
				var closed result
				if remote {
					// The host closes its own socket and sends end on revocation.
					client.Close()
					closed = invoke(t, id, "receive", "", incoming(id, "end", "revoked"))
					if closed.Reason != "revoked" || len(closed.Frame) != 0 {
						t.Fatal("revocation not accepted")
					}
				} else {
					closed = invoke(t, id, "stop", "", nil)
					if closed.Reason != "closed" || !bytes.Contains(closed.Frame, []byte(`"end":{"_0":"closed"}`)) {
						t.Fatal("host did not receive end")
					}
					client.Close()
				}
				if closed.Phase != "ended" || closed.Screen != nil || closed.Fingerprint != "" || invoke(t, id, "input", "x\r", nil).OK {
					t.Fatal("retained terminal")
				}
				select {
				case err := <-finished:
					if err != nil {
						t.Fatal(err)
					}
				case <-time.After(time.Second):
					t.Fatal("SSH remained open")
				}
				return
			}
			if r.Screen != nil && strings.HasSuffix(*r.Screen, "合成回显\n") {
				for _, key := range []string{"移动端\r", "\x1b[A", "\x03"} {
					pending = append(pending, invoke(t, id, "input", key, nil))
				}
			}
		}
	}
	t.Fatal("SSH fixture timed out")
}
