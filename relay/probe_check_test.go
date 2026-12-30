package relay

import (
	"bytes"
	"net"
	"net/netip"
	"slices"
	"testing"
	"time"
)

func TestMainProbeScopedToHealthCheck(t *testing.T) {
	vectors := loadTicketVectors(t)
	f := newFixture(t, ticketConfig(t, vectors, func() time.Time { return time.Unix(vectors.Now, 0) }))
	for _, ticket := range vectors.Valid {
		info := requestRelayInfo(t, f, Message{Ticket: &ticket, Capabilities: []string{MainProbeCapability}})
		if len(info.MainProbe) != 0 || slices.Contains(info.Capabilities, MainProbeCapability) {
			t.Fatal("normal ticket obtained a management challenge")
		}
	}
}

func TestMainProbeRejectsReplayWrongSourceExpiredOrExtraData(t *testing.T) {
	peer := &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 80}
	sender := netip.MustParseAddrPort("127.0.0.1:8111")
	now := time.Now()
	var p probeChecks
	var info Message
	p.prepareMain(peer, &info, now)
	if len(info.MainProbe) != 64 {
		t.Fatal("missing independent probes")
	}
	request := append([]byte(MainProbeRequest), info.MainProbe[:16]...)
	if p.mainReply(request, netip.MustParseAddrPort("127.0.0.2:8111"), now) != nil ||
		p.mainReply(request[:19], sender, now) != nil || p.mainReply(append(request, 0), sender, now) != nil {
		t.Fatal("accepted a malformed or misdirected request")
	}
	if reply := p.mainReply(request, sender, now); len(reply) != len(request) || !bytes.Equal(reply, append([]byte(MainProbeReply), info.MainProbe[16:32]...)) {
		t.Fatal("invalid reply")
	}
	if p.mainReply(request, sender, now) != nil {
		t.Fatal("replayed request")
	}
	retry := append([]byte(MainProbeRequest), info.MainProbe[32:48]...)
	if p.mainReply(retry, sender, now.Add(2*time.Second)) != nil {
		t.Fatal("expired response")
	}
	for range 33 {
		p.prepareMain(peer, &Message{}, now)
	}
	if len(p.main) != 64 {
		t.Fatal("unbounded challenges")
	}
	p.prepareMain(peer, &Message{}, now.Add(2*time.Second))
	if len(p.main) != 2 {
		t.Fatal("stale slots were not reclaimed")
	}
}

func TestProbeConfirmationIsSingleUseAndBoundToChallenge(t *testing.T) {
	server, client := net.Pipe()
	defer server.Close()
	defer client.Close()
	client.SetDeadline(time.Now().Add(2 * time.Second))
	var p probeChecks
	finished := make(chan struct{})
	go func() { defer close(finished); p.respond(server, Message{Op: "nodeInfo"}, t.Context().Done()) }()
	info, err := ReadMessage(client)
	if err != nil || len(info.ProbeNonce) != 16 {
		t.Fatalf("invalid challenge %v", err)
	}
	packet := append([]byte(ProbeCheckPrefix), info.ProbeNonce...)
	if p.accept(packet[:19]) {
		t.Fatal("accepted short request")
	}
	packet[4] ^= 1
	p.accept(packet)
	p.mu.Lock()
	size := len(p.pending)
	p.mu.Unlock()
	if size != 1 {
		t.Fatal("unrelated packet confirmed challenge")
	}
	packet[4] ^= 1
	p.accept(packet)
	p.accept(packet)
	if ack, err := ReadMessage(client); err != nil || ack.Op != "probeReceived" {
		t.Fatal("no TLS ack")
	}
	<-finished
	if len(p.pending) != 0 {
		t.Fatal("challenge leaked")
	}
}
