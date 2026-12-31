package main

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"strings"
	"testing"
	"time"
)

func request(mode string) message {
	return message{Kind: "start", Session: "media-session", Trial: "experiment", Mode: mode, Revision: 3, HostV1: true, ViewerV1: true, Allowed: true, ForceRelay: mode == "turn", PrivateRelay: true}
}
func TestConsentAndRoutes(t *testing.T) {
	m := request("direct")
	if !m.eligible() || !request("turn").eligible() {
		t.Fatal("valid non-billed paths rejected")
	}
	for _, change := range []func(*message){
		func(m *message) { m.HostV1 = false }, func(m *message) { m.ViewerV1 = false },
		func(m *message) { m.Allowed = false }, func(m *message) { m.ForceRelay = true },
		func(m *message) { m.NeedsBilling = true }, func(m *message) { m.Mode = "turn"; m.PrivateRelay = false },
		func(m *message) { m.Session = "" }, func(m *message) { m.Revision = 0 }, func(m *message) { m.Trial = "" },
	} {
		r := m
		change(&r)
		if r.eligible() {
			t.Fatal("ineligible session entered the trial")
		}
	}
	valid := "m=video 9 UDP/TLS/RTP/SAVPF 102\r\na=candidate:1 1 udp 100 127.0.0.1 12345 typ host\r\n"
	if !validCandidates(valid, "direct") || validCandidates(valid, "turn") || validCandidates(strings.Replace(valid, "127.0.0.1", "192.0.2.1", 1), "direct") ||
		validCandidates(valid+"m=audio 9\n", "direct") || validCandidates(strings.Repeat(valid, 100), "direct") {
		t.Fatal("unsafe ICE or media description")
	}
}

func TestPolicyRefusalKeepsScopeButDoesNotEchoSignalOrMedia(t *testing.T) {
	var input, output bytes.Buffer
	m := request("turn")
	m.NeedsBilling = true
	m.SDP, m.Frame = "invalid", []byte("invalid")
	if err := json.NewEncoder(&input).Encode(m); err != nil {
		t.Fatal(err)
	}
	if err := serve(&input, &output); err != nil {
		t.Fatal(err)
	}
	var r message
	if err := json.Unmarshal(output.Bytes(), &r); err != nil || !r.same(m) || r.Kind != "fallback" || r.Reason != "policy" ||
		r.SDP != "" || len(r.Frame) != 0 || r.TurnIngress != 0 || r.TurnEgress != 0 {
		t.Fatal("refusal was not scoped or leaked a payload")
	}
}

func TestBadSignalAndTimeout(t *testing.T) {
	binding := request("direct")
	p := &path{binding: binding, stage: "offer", stop: make(chan struct{})}
	if got := p.handle(binding); got.Reason != "invalid-signal" {
		t.Fatal("unexpected offer accepted")
	}
	p = &path{binding: binding, stage: "opening", deadline: time.Now().Add(-1 * time.Second), stop: make(chan struct{})}
	if got := p.handle(binding); got.Reason != "key-timeout" {
		t.Fatal("expired IDR committed")
	}
	p = &path{binding: binding, stage: "decoding", deadline: time.Now().Add(time.Second), stop: make(chan struct{})}
	negative := binding
	negative.Kind = "commit"
	negative.Sequence = 1
	if got := p.handle(negative); got.Kind != "fallback" {
		t.Fatal("unconfirmed IDR committed")
	}
}
func TestLoopback(t *testing.T) {
	for _, mode := range []string{"direct", "turn"} {
		t.Run(mode, func(t *testing.T) {
			p, err := start(request(mode))
			if err != nil {
				t.Fatal(err)
			}
			defer p.close()
			wrong := p.expected
			wrong.Trial = "stale"
			if p.handle(wrong).Kind != "rejected" {
				t.Fatal("trial replay")
			}
			wrong = p.expected
			wrong.Revision--
			if p.handle(wrong).Kind != "rejected" {
				t.Fatal("permission revision replay")
			}
			if p.handle(p.expected).Kind != "answer" {
				t.Fatal("no answer")
			}
			if res := p.handle(p.expected); res.Kind != "ready" {
				t.Fatal("no allowed pair", res.Reason)
			}
			// Synthetic payload tests packetization. The Swift runner encodes
			// and decodes actual H.264 on both paths before accepting cutover.
			frame := p.binding
			frame.Kind = "frame"
			frame.Sequence = 1
			expected := []byte{}
			for _, nal := range [][]byte{{0x67, 0x42, 0xe0, 0x1f}, {0x68, 0x33}, append([]byte{0x65}, bytes.Repeat([]byte{0x44}, 6400)...)} {
				frame.Frame = append(frame.Frame, 0, 0, 0, 1)
				frame.Frame = append(frame.Frame, nal...)
				expected = binary.BigEndian.AppendUint32(expected, uint32(len(nal)))
				expected = append(expected, nal...)
			}
			got := p.handle(frame)
			if got.Kind != "received" || !bytes.Equal(got.Frame, expected) {
				t.Fatal("RTP changed the access unit", got.Reason, len(got.Frame))
			}
			if (got.TurnIngress > 0 && got.TurnEgress > 0) != (mode == "turn") {
				t.Fatal("transport accounting mismatch")
			}
			commit := p.binding
			commit.Kind = "commit"
			commit.Sequence = 1
			commit.Decoded = true
			if p.handle(commit).Kind != "committed" {
				t.Fatal("could not commit")
			}
			frame.Sequence = 2
			if !bytes.Equal(p.handle(frame).Frame, expected) {
				t.Fatal("second frame diverged")
			}
			revoke := p.binding
			revoke.Kind = "revoke"
			if p.handle(revoke).Kind != "revoked" || p.handle(frame).Kind != "rejected" {
				t.Fatal("post-revocation data escaped")
			}
		})
	}
}
