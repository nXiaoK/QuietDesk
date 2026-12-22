package relay

import (
	"crypto/rand"
	"net"
	"net/netip"
	"sync"
	"time"
)

// Auxiliary challenges confirm receipt over TLS. The main socket can send a
// same-size response only to a manager that obtained its own one-use challenge.
type probeChecks struct {
	mu      sync.Mutex
	pending map[[16]byte]chan struct{}
	main    map[[16]byte]mainResponse
}

const (
	HealthProbeDevice   = "00000000-0000-4000-8000-000000000000"
	MainProbeCapability = "mainProbeV1"
	MainProbeRequest    = "QDH2"
	MainProbeReply      = "QHA2"
	MainProbeAttempts   = 2
	MainProbeTokenBytes = 16
)

type mainResponse struct {
	peer    netip.Addr
	expires time.Time
	answer  [MainProbeTokenBytes]byte
}

// Each request and expected answer is independently random. A second pair lets
// the manager retry without making any individual datagram replayable.
func (p *probeChecks) prepareMain(peer net.Addr, info *Message, now time.Time) {
	tcp, ok := peer.(*net.TCPAddr)
	if !ok || tcp == nil {
		return
	}
	addr, valid := normalizeAddress(tcp.AddrPort().Addr())
	if !valid {
		return
	}
	info.Capabilities = append(info.Capabilities, MainProbeCapability)
	p.mu.Lock()
	defer p.mu.Unlock()
	for id, pending := range p.main {
		if !now.Before(pending.expires) {
			delete(p.main, id)
		}
	}
	if len(p.main)+MainProbeAttempts > 32*MainProbeAttempts {
		return
	}
	if p.main == nil {
		p.main = make(map[[16]byte]mainResponse)
	}
	for range MainProbeAttempts {
		var id [MainProbeTokenBytes]byte
		response := mainResponse{peer: addr, expires: now.Add(1500 * time.Millisecond)}
		rand.Read(id[:])
		rand.Read(response.answer[:])
		p.main[id] = response
		info.MainProbe = append(info.MainProbe, id[:]...)
		info.MainProbe = append(info.MainProbe, response.answer[:]...)
	}
}

func (p *probeChecks) mainReply(packet []byte, sender netip.AddrPort, now time.Time) []byte {
	if len(packet) != len(MainProbeRequest)+MainProbeTokenBytes || string(packet[:len(MainProbeRequest)]) != MainProbeRequest {
		return nil
	}
	id := [MainProbeTokenBytes]byte(packet[len(MainProbeRequest):])
	p.mu.Lock()
	defer p.mu.Unlock()
	response, ok := p.main[id]
	if !ok || normalizeAddrPort(sender).Addr() != response.peer {
		return nil
	}
	delete(p.main, id)
	if !now.Before(response.expires) {
		return nil
	}
	return append([]byte(MainProbeReply), response.answer[:]...)
}

func (p *probeChecks) respond(conn net.Conn, info Message, done <-chan struct{}) {
	var nonce [16]byte
	rand.Read(nonce[:])
	received := make(chan struct{})
	p.mu.Lock()
	if len(p.pending) >= 32 {
		p.mu.Unlock()
		WriteMessage(conn, info)
		return
	}
	if p.pending == nil {
		p.pending = make(map[[16]byte]chan struct{})
	}
	p.pending[nonce] = received
	p.mu.Unlock()
	defer func() {
		p.mu.Lock()
		delete(p.pending, nonce)
		p.mu.Unlock()
	}()
	info.Capabilities = append(info.Capabilities, "probeCheck1")
	info.ProbeNonce = nonce[:]
	if WriteMessage(conn, info) != nil {
		return
	}
	select {
	case <-done:
	case <-time.After(1500 * time.Millisecond):
	case <-received:
		WriteMessage(conn, Message{Op: "probeReceived", ProbeNonce: nonce[:]})
	}
}

const ProbeCheckPrefix = "QDH1"

func (p *probeChecks) accept(packet []byte) bool {
	if len(packet) != len(ProbeCheckPrefix)+16 || string(packet[:len(ProbeCheckPrefix)]) != ProbeCheckPrefix {
		return false
	}
	key := [16]byte(packet[len(ProbeCheckPrefix):])
	p.mu.Lock()
	defer p.mu.Unlock()
	if c := p.pending[key]; c != nil {
		delete(p.pending, key)
		close(c)
	}
	return true
}
