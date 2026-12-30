package kernel

import (
	"bytes"
	"crypto/hkdf"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/binary"
	"encoding/json"
	"net/netip"
	"time"

	protocol "quietdesk/relay"
)

// QDP1 viewer for the exchange loopback adapter. Only the native DTLS
// endpoint can authorize this path. Neither the relay key nor a candidate
// announcement proves peer identity. All state is protected by t.mu.
const (
	peerData byte = iota
	peerCheck
	peerCheckAck
	peerNominate
	peerNominateAck
	peerRelease
)

type peerChallenge struct {
	addr  netip.AddrPort
	token [8]byte
	sent  time.Time
}
type exchangePeer struct {
	sendKey, receiveKey []byte
	window              protocol.ReplayWindow
	seq                 uint64
	candidates          []netip.AddrPort
	checks              []peerChallenge
	nomination          peerChallenge
	direct              netip.AddrPort
	seen, next, refresh time.Time
	maxRTT              time.Duration
}

func newExchangePeer(secret []byte, id [16]byte) *exchangePeer {
	key := func(role string) []byte {
		value, _ := hkdf.Key(sha256.New, secret, id[:], "QuietDesk peer path v1 "+role, 32)
		return value
	}
	return &exchangePeer{sendKey: key("viewer"), receiveKey: key("host")}
}

func (t *ExchangeTunnel) DisablePeerAssist() {
	t.mu.Lock()
	defer t.mu.Unlock()
	if u := t.udp; u != nil && u.path != nil {
		u.releasePeer(time.Now())
		clear(u.path.sendKey)
		clear(u.path.receiveKey)
		u.path.sendKey = nil
		u.path.receiveKey = nil
	}
}

// EnablePeerAssist is called only by the local owner of the tunnel after
// authentication. Never place these derived media keys in a relay frame.
func (t *ExchangeTunnel) EnablePeerAssist(secret []byte, automatic bool) bool {
	t.mu.Lock()
	u := t.udp
	if u == nil || !u.assist || t.closed || u.unavailable || u.remote == nil || len(secret) != 32 {
		t.mu.Unlock()
		return false
	}
	first := u.path == nil
	p := newExchangePeer(secret, u.id)
	if !first {
		if hmac.Equal(u.path.sendKey, p.sendKey) {
			t.mu.Unlock()
			return true
		}
		p.candidates = u.path.candidates
	}
	if automatic {
		rtt := t.choice.Viewer.RTT
		if h := t.choice.Candidate.HostSample; h != nil {
			rtt += h.RTT
		}
		if rtt > 0 && rtt <= 30000000 {
			p.maxRTT = time.Duration(rtt) * time.Microsecond
			p.maxRTT += max(20*time.Millisecond, p.maxRTT*3/10)
		}
	}
	u.path = p
	t.mu.Unlock()
	return !first || t.send(protocol.ExchangeFrame{Op: protocol.ExchangeAssist})
}

func (t *ExchangeTunnel) peerCandidates(data []byte) bool {
	var list []protocol.Candidate
	if json.Unmarshal(data, &list) != nil || len(list) > protocol.MaxPeerCandidates {
		return false
	}
	t.mu.Lock()
	defer t.mu.Unlock()
	u := t.udp
	if u == nil || u.path == nil || !u.assist {
		return false
	}
	p := u.path
	p.candidates = nil
	for _, c := range list {
		// Only use mappings observed on the pinned relay. Never use a
		// self-reported hostname, LAN address, link-local or multicast target.
		ip, err := netip.ParseAddr(c.Address)
		ip = ip.Unmap()
		if err != nil || ip.Zone() != "" || c.Kind != "srflx" || c.Port <= 0 || c.Port > 65535 || ip.Is4() != u.relay.Addr().Is4() {
			continue
		}
		if !(ip.IsGlobalUnicast() && !ip.IsPrivate()) && !(ip.IsLoopback() && u.relay.Addr().IsLoopback()) {
			continue
		}
		addr := netip.AddrPortFrom(ip, uint16(c.Port))
		if addr != u.relay {
			p.candidates = append(p.candidates, addr)
		}
	}
	return true
}

func peerFrame(key []byte, id [16]byte, side, kind byte, seq uint64, data []byte) []byte {
	raw := make([]byte, 0, len(data)+64)
	raw = append(raw, 'Q', 'D', 'P', '1', side, kind)
	raw = binary.BigEndian.AppendUint64(raw, seq)
	raw = append(raw, id[:]...)
	raw = binary.BigEndian.AppendUint16(raw, uint16(len(data)))
	raw = append(raw, data...)
	mac := hmac.New(sha256.New, key)
	mac.Write(raw)
	return mac.Sum(raw)
}

func (u *exchangeUDP) directWrite(to netip.AddrPort, kind byte, data []byte) bool {
	p := u.path
	p.seq++
	raw := peerFrame(p.sendKey, u.id, 0, kind, p.seq, data)
	u.remote.SetWriteDeadline(time.Now().Add(100 * time.Millisecond))
	n, err := u.remote.WriteToUDPAddrPort(raw, to)
	return err == nil && n == len(raw)
}

func (u *exchangeUDP) challenge(addr netip.AddrPort, kind byte, now time.Time) peerChallenge {
	c := peerChallenge{addr: addr, sent: now}
	rand.Read(c.token[:])
	u.directWrite(addr, kind, c.token[:])
	return c
}

func (t *ExchangeTunnel) probePeer(now time.Time) {
	t.mu.Lock()
	defer t.mu.Unlock()
	u := t.udp
	if u == nil || u.path == nil || u.path.sendKey == nil || t.closed || t.paused || t.draining || u.unavailable {
		return
	}
	p := u.path
	if p.direct.IsValid() {
		if now.Sub(p.seen) < 3*time.Second {
			// A receive-only viewer must still reach the host before its
			// 800 ms idle timeout. Check on the 250 ms watch tick between
			// nominations, without replacing a pending nomination token.
			if now.Before(p.next) {
				u.challenge(p.direct, peerCheck, now)
			} else {
				p.nomination = u.challenge(p.direct, peerNominate, now)
				p.next = now.Add(time.Second)
			}
			// Keep the authenticated fallback mapping live without transferring payload.
			if !now.Before(p.refresh) {
				u.seq++
				raw, e := protocol.EncodeDatagram(protocol.Datagram{ID: u.id, Sequence: protocol.ExchangeSequence(t.epoch, u.seq)}, u.key)
				if e == nil {
					_, _ = u.remote.WriteToUDPAddrPort(raw, u.relay)
				}
				p.refresh = now.Add(10 * time.Second)
			}
			return
		}
		u.releasePeer(now)
		return
	}
	if now.Before(p.next) || now.Sub(p.nomination.sent) < time.Second {
		return
	}
	p.checks = p.checks[:0]
	for _, addr := range p.candidates {
		p.checks = append(p.checks, u.challenge(addr, peerCheck, now))
	}
	p.next = now.Add(time.Second)
}

func (u *exchangeUDP) releasePeer(now time.Time) {
	p := u.path
	if p.direct.IsValid() {
		u.directWrite(p.direct, peerRelease, nil)
	}
	p.direct = netip.AddrPort{}
	p.nomination = peerChallenge{}
	p.checks = nil
	p.next = now.Add(5 * time.Second)
}

func (u *exchangeUDP) peerPayload(raw []byte, from netip.AddrPort, now time.Time) []byte {
	p := u.path
	if p == nil || p.receiveKey == nil || len(raw) < 64 || len(raw) > 64+protocol.MaxDatagramPayload || !bytes.Equal(raw[:5], []byte("QDP1\x01")) || !bytes.Equal(raw[14:30], u.id[:]) || int(binary.BigEndian.Uint16(raw[30:])) != len(raw)-64 {
		return nil
	}
	mac := hmac.New(sha256.New, p.receiveKey)
	mac.Write(raw[:len(raw)-32])
	if !hmac.Equal(mac.Sum(nil), raw[len(raw)-32:]) || !p.window.Accept(binary.BigEndian.Uint64(raw[6:])) {
		return nil
	}
	data := raw[32 : len(raw)-32]
	switch raw[5] {
	case peerCheck:
		if len(data) == 8 {
			u.directWrite(from, peerCheckAck, data)
		}
	case peerCheckAck:
		if !p.direct.IsValid() && now.Sub(p.nomination.sent) >= time.Second {
			for _, c := range p.checks {
				if c.addr == from && now.Sub(c.sent) < time.Second && (p.maxRTT == 0 || now.Sub(c.sent) <= p.maxRTT) && bytes.Equal(data, c.token[:]) {
					p.nomination = u.challenge(from, peerNominate, now)
					p.checks = nil
					break
				}
			}
		}
	case peerNominateAck:
		c := p.nomination
		if from == c.addr && now.Sub(c.sent) < time.Second && bytes.Equal(data, c.token[:]) {
			p.direct = from
			p.seen = now
			p.nomination = peerChallenge{}
		}
	case peerData:
		if p.direct == from {
			p.seen = now
			return data
		}
	case peerRelease:
		if p.direct == from {
			u.releasePeer(now)
		}
	}
	return nil
}
