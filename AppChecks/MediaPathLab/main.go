// Command media-path is an isolated video transport experiment. It runs two
// independent ICE/DTLS-SRTP endpoints on loopback. Every offer and answer must
// make the trip through the fixture's authenticated QuietDesk control peers.
package main

import (
	"bufio"
	"bytes"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/pion/ice/v4"
	"github.com/pion/interceptor"
	"github.com/pion/rtp/codecs"
	"github.com/pion/turn/v5"
	"github.com/pion/webrtc/v4"
	"github.com/pion/webrtc/v4/pkg/media"
)

const maxFrame = 4 << 20
const keyTimeout = 2 * time.Second
const establishment = 6 * time.Second

type message struct {
	Kind         string `json:"kind"`
	Session      string `json:"session"`
	Trial        string `json:"trial"`
	Mode         string `json:"mode"`
	Revision     uint64 `json:"revision"`
	HostV1       bool   `json:"hostV1,omitempty"`
	ViewerV1     bool   `json:"viewerV1,omitempty"`
	Allowed      bool   `json:"allowed,omitempty"`
	ForceRelay   bool   `json:"forceRelay,omitempty"`
	PrivateRelay bool   `json:"privateRelay,omitempty"`
	NeedsBilling bool   `json:"needsBilling,omitempty"`
	SDP          string `json:"sdp,omitempty"`
	Frame        []byte `json:"frame,omitempty"`
	Sequence     uint32 `json:"sequence,omitempty"`
	Decoded      bool   `json:"decoded,omitempty"`
	DeliveryUS   int64  `json:"deliveryUS,omitempty"`
	TurnIngress  uint64 `json:"turnIngress,omitempty"`
	TurnEgress   uint64 `json:"turnEgress,omitempty"`
	Reason       string `json:"reason,omitempty"`
}

func (m message) eligible() bool {
	if m.Session == "" || m.Trial == "" || len(m.Session) > 64 || len(m.Trial) > 64 || m.Revision == 0 ||
		!m.Allowed || !m.HostV1 || !m.ViewerV1 || m.NeedsBilling {
		return false
	}
	return (m.Mode == "direct" && !m.ForceRelay) || (m.Mode == "turn" && m.PrivateRelay)
}

func (m message) same(n message) bool {
	return m.Session == n.Session && m.Trial == n.Trial && m.Mode == n.Mode && m.Revision == n.Revision
}

func (m message) scope() message {
	return message{Session: m.Session, Trial: m.Trial, Mode: m.Mode, Revision: m.Revision}
}

// Count the listener's UDP payloads in each direction, including TURN
// control. This is diagnostic traffic only and cannot serve as a receipt.
type meter struct {
	net.PacketConn
	ingress, egress atomic.Uint64
}

func (m *meter) ReadFrom(b []byte) (int, net.Addr, error) {
	n, from, err := m.PacketConn.ReadFrom(b)
	m.ingress.Add(uint64(n))
	return n, from, err
}
func (m *meter) WriteTo(b []byte, dst net.Addr) (int, error) {
	n, err := m.PacketConn.WriteTo(b, dst)
	m.egress.Add(uint64(n))
	return n, err
}

type delivered struct {
	data []byte
	when time.Time
}
type path struct {
	binding  message
	tx, rx   *webrtc.PeerConnection
	video    *webrtc.TrackLocalStaticSample
	received chan delivered
	server   *turn.Server
	usage    *meter
	expected message
	stage    string
	next     uint32
	deadline time.Time
	stop     chan struct{}
	once     sync.Once
}

func (p *path) reply(kind string) message {
	response := p.binding
	response.Kind = kind
	if p.usage != nil {
		response.TurnIngress = p.usage.ingress.Load()
		response.TurnEgress = p.usage.egress.Load()
	}
	return response
}
func (p *path) close() {
	p.once.Do(func() {
		close(p.stop)
		if p.tx != nil {
			_ = p.tx.Close()
		}
		if p.rx != nil {
			_ = p.rx.Close()
		}
		if p.server != nil {
			_ = p.server.Close()
		}
		p.stage = "closed"
		p.expected = message{}
	})
}
func (p *path) config() (webrtc.Configuration, error) {
	var cfg webrtc.Configuration
	if p.binding.Mode != "turn" {
		return cfg, nil
	}
	conn, err := net.ListenPacket("udp4", "127.0.0.1:0")
	if err != nil {
		return cfg, err
	}
	p.usage = &meter{PacketConn: conn}
	const realm = "quietdesk.invalid"
	username, password := rand.Text(), rand.Text()
	key := turn.GenerateAuthKey(username, realm, password)
	p.server, err = turn.NewServer(turn.ServerConfig{
		Realm: realm,
		AuthHandler: func(req *turn.RequestAttributes) (string, []byte, bool) {
			if req.Username != username {
				return "", nil, false
			}
			return username, key, true
		},
		PacketConnConfigs: []turn.PacketConnConfig{{
			PacketConn:            p.usage,
			PermissionHandler:     func(_ net.Addr, peer net.IP) bool { return peer.Equal(net.IPv4(127, 0, 0, 1)) },
			RelayAddressGenerator: &turn.RelayAddressGeneratorStatic{RelayAddress: net.IPv4(127, 0, 0, 1), Address: "127.0.0.1"},
		}},
	})
	if err != nil {
		_ = conn.Close()
		return cfg, err
	}
	cfg.ICETransportPolicy = webrtc.ICETransportPolicyRelay
	cfg.ICEServers = []webrtc.ICEServer{{URLs: []string{"turn:" + conn.LocalAddr().String() + "?transport=udp"}, Username: username, Credential: password}}
	return cfg, nil
}

var capability = webrtc.RTPCodecCapability{
	MimeType: webrtc.MimeTypeH264, ClockRate: 90000,
	SDPFmtpLine:  "level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=42e01f",
	RTCPFeedback: []webrtc.RTCPFeedback{{Type: "nack"}, {Type: "nack", Parameter: "pli"}},
}

func endpoint(cfg webrtc.Configuration) (*webrtc.PeerConnection, error) {
	var settings webrtc.SettingEngine
	settings.SetNetworkTypes([]webrtc.NetworkType{webrtc.NetworkTypeUDP4})
	settings.SetIncludeLoopbackCandidate(true)
	settings.SetIPFilter(func(ip net.IP) bool { return ip.Equal(net.IPv4(127, 0, 0, 1)) })
	settings.SetICEMulticastDNSMode(ice.MulticastDNSModeDisabled)
	settings.SetICETimeouts(2*time.Second, 4*time.Second, 500*time.Millisecond)
	var engine webrtc.MediaEngine
	if err := engine.RegisterCodec(webrtc.RTPCodecParameters{RTPCodecCapability: capability, PayloadType: 102}, webrtc.RTPCodecTypeVideo); err != nil {
		return nil, err
	}
	registry := &interceptor.Registry{}
	if err := webrtc.RegisterDefaultInterceptors(&engine, registry); err != nil {
		return nil, err
	}
	api := webrtc.NewAPI(webrtc.WithSettingEngine(settings), webrtc.WithMediaEngine(&engine), webrtc.WithInterceptorRegistry(registry))
	return api.NewPeerConnection(cfg)
}

func (p *path) read(track *webrtc.TrackRemote) {
	if !strings.EqualFold(track.Codec().MimeType, webrtc.MimeTypeH264) {
		return
	}
	packet := codecs.H264Packet{IsAVC: true}
	var frame []byte
	var expected uint16
	var first = true
	for {
		rtp, _, err := track.ReadRTP()
		if err != nil {
			return
		}
		// Do not commit a partial access unit. This experiment falls back
		// conservatively on a gap instead of requesting a second encoder.
		if !first && rtp.SequenceNumber != expected {
			return
		}
		first = false
		expected = rtp.SequenceNumber + 1
		part, err := packet.Unmarshal(rtp.Payload)
		if err != nil || len(part)+len(frame) > maxFrame {
			return
		}
		frame = append(frame, part...)
		if rtp.Marker {
			select {
			case p.received <- delivered{frame, time.Now()}:
			case <-p.stop:
				return
			}
			frame = nil
		}
	}
}

func (p *path) gather(pc *webrtc.PeerConnection, desc webrtc.SessionDescription) error {
	done := webrtc.GatheringCompletePromise(pc)
	if err := pc.SetLocalDescription(desc); err != nil {
		return err
	}
	select {
	case <-done:
	case <-time.After(establishment):
		return errors.New("gather timeout")
	}
	local := pc.LocalDescription()
	if local == nil || !validCandidates(local.SDP, p.binding.Mode) {
		return errors.New("no allowed candidate")
	}
	p.expected = p.reply(desc.Type.String())
	p.expected.SDP = local.SDP
	p.stage = p.expected.Kind
	return nil
}
func validCandidates(sdp, mode string) bool {
	if (mode != "direct" && mode != "turn") || len(sdp) > 3600 || !strings.Contains(sdp, "m=video ") || strings.Contains(sdp, "m=audio ") || strings.Contains(sdp, "m=application ") {
		return false
	}
	found := false
	for _, line := range strings.Split(sdp, "\n") {
		if !strings.HasPrefix(line, "a=candidate:") {
			continue
		}
		parts := strings.Fields(line)
		if len(parts) < 8 || !strings.EqualFold(parts[2], "udp") || parts[4] != "127.0.0.1" || parts[6] != "typ" ||
			(mode == "turn" && parts[7] != "relay") || (mode == "direct" && parts[7] != "host") {
			return false
		}
		found = true
	}
	return found
}

func start(request message) (*path, error) {
	if !request.eligible() {
		return nil, errors.New("ineligible")
	}
	p := &path{binding: request.scope(),
		received: make(chan delivered, 1), stop: make(chan struct{}), next: 1}
	ok := false
	defer func() {
		if !ok {
			p.close()
		}
	}()
	cfg, err := p.config()
	if err != nil {
		return nil, err
	}
	p.tx, err = endpoint(cfg)
	if err != nil {
		return nil, err
	}
	p.rx, err = endpoint(cfg)
	if err != nil {
		return nil, err
	}
	p.rx.OnTrack(func(t *webrtc.TrackRemote, _ *webrtc.RTPReceiver) { p.read(t) })
	p.video, err = webrtc.NewTrackLocalStaticSample(capability, "desktop", "trial")
	if err != nil {
		return nil, err
	}
	sender, err := p.tx.AddTrack(p.video)
	if err != nil {
		return nil, err
	}
	go func() {
		for {
			if _, _, err := sender.ReadRTCP(); err != nil {
				return
			}
		}
	}()
	offer, err := p.tx.CreateOffer(nil)
	if err != nil {
		return nil, err
	}
	if err = p.gather(p.tx, offer); err != nil {
		return nil, err
	}
	ok = true
	return p, nil
}

func (p *path) selected() bool {
	if p.tx.ConnectionState() != webrtc.PeerConnectionStateConnected || p.rx.ConnectionState() != webrtc.PeerConnectionStateConnected {
		return false
	}
	senders := p.tx.GetSenders()
	if len(senders) != 1 {
		return false
	}
	transport := senders[0].Transport()
	if transport == nil || transport.ICETransport() == nil {
		return false
	}
	pair, err := transport.ICETransport().GetSelectedCandidatePair()
	if err != nil || pair == nil || pair.Local == nil || pair.Remote == nil {
		return false
	}
	expected := webrtc.ICECandidateTypeHost
	if p.binding.Mode == "turn" {
		expected = webrtc.ICECandidateTypeRelay
	}
	return pair.Local.Typ == expected && pair.Remote.Typ == expected && pair.Local.Address == "127.0.0.1" && pair.Remote.Address == "127.0.0.1"
}

func (p *path) fallback(reason string) message {
	p.close()
	m := p.reply("fallback")
	m.Reason = reason
	return m
}

func (p *path) handle(m message) message {
	if !m.same(p.binding) || p.stage == "closed" {
		return p.reply("rejected")
	}
	if m.Kind == "revoke" {
		p.close()
		return p.reply("revoked")
	}
	if m.Kind == "stop" {
		p.close()
		return p.reply("stopped")
	}
	if m.Kind == "cut" && p.stage == "active" {
		_ = p.tx.Close()
		// The next frame must notice this in the normal send path.
		return p.reply("cut")
	}
	if p.stage == "offer" || p.stage == "answer" {
		if m.Kind != p.stage || m.SDP != p.expected.SDP || !validCandidates(m.SDP, m.Mode) {
			return p.fallback("invalid-signal")
		}
		if p.stage == "offer" {
			if err := p.rx.SetRemoteDescription(webrtc.SessionDescription{Type: webrtc.SDPTypeOffer, SDP: m.SDP}); err != nil {
				return p.fallback("bad-offer")
			}
			answer, err := p.rx.CreateAnswer(nil)
			if err != nil || p.gather(p.rx, answer) != nil {
				return p.fallback("bad-answer")
			}
			return p.expected
		}
		if err := p.tx.SetRemoteDescription(webrtc.SessionDescription{Type: webrtc.SDPTypeAnswer, SDP: m.SDP}); err != nil {
			return p.fallback("bad-remote")
		}
		until := time.Now().Add(establishment)
		for !p.selected() && time.Now().Before(until) {
			time.Sleep(5 * time.Millisecond)
		}
		if !p.selected() {
			return p.fallback("no-selected-pair")
		}
		p.expected = message{}
		p.stage = "opening"
		p.deadline = time.Now().Add(keyTimeout)
		return p.reply("ready")
	}
	if p.stage != "active" && time.Now().After(p.deadline) {
		return p.fallback("key-timeout")
	}
	if m.Kind == "commit" && p.stage == "decoding" && m.Decoded && m.Sequence == 1 {
		p.stage = "active"
		return p.reply("committed")
	}
	if m.Kind != "frame" || (p.stage != "opening" && p.stage != "active") || len(m.Frame) == 0 || len(m.Frame) > maxFrame || m.Sequence != p.next {
		return p.fallback("not-ready")
	}
	if !p.selected() {
		return p.fallback("ice-lost")
	}
	if p.stage == "opening" && !keyFrame(m.Frame) {
		return p.fallback("no-key")
	}
	before := time.Now()
	if err := p.video.WriteSample(media.Sample{Data: m.Frame, Duration: time.Second / 30}); err != nil {
		return p.fallback("write")
	}
	select {
	case f := <-p.received:
		p.next++
		if p.stage == "opening" {
			p.stage = "decoding"
		}
		response := p.reply("received")
		response.Sequence = m.Sequence
		response.Frame = f.data
		response.DeliveryUS = f.when.Sub(before).Microseconds()
		return response
	case <-time.After(1250 * time.Millisecond):
		return p.fallback("media-timeout")
	}
}

func keyFrame(data []byte) bool {
	var sps, pps, idr bool
	for _, n := range bytes.Split(data, []byte{0, 0, 0, 1}) {
		if len(n) < 2 {
			continue
		}
		switch n[0] & 31 {
		case 7:
			sps = true
		case 8:
			pps = true
		case 5:
			idr = true
		}
	}
	return sps && pps && idr
}

func serve(input io.Reader, output io.Writer) error {
	scanner := bufio.NewScanner(input)
	scanner.Buffer(make([]byte, 8192), maxFrame*2)
	encoder := json.NewEncoder(output)
	var p *path
	defer func() {
		if p != nil {
			p.close()
		}
	}()
	for scanner.Scan() {
		var m message
		if json.Unmarshal(scanner.Bytes(), &m) != nil {
			return errors.New("invalid fixture command")
		}
		reply := m.scope()
		if p == nil {
			if m.Kind != "start" || !m.eligible() {
				reply.Kind, reply.Reason = "fallback", "policy"
			} else {
				var err error
				p, err = start(m)
				if err != nil {
					reply.Kind, reply.Reason = "fallback", "unavailable"
				} else {
					reply = p.expected
				}
			}
		} else {
			reply = p.handle(m)
		}
		if err := encoder.Encode(reply); err != nil {
			return err
		}
	}
	return scanner.Err()
}

func main() {
	if serve(os.Stdin, os.Stdout) != nil {
		fmt.Fprintln(os.Stderr, "video transport experiment stopped")
		os.Exit(1)
	}
}
