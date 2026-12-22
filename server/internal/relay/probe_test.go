package relay

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"crypto/x509/pkix"
	"fmt"
	"math/big"
	"net"
	"sync/atomic"
	"testing"
	"time"

	protocol "quietdesk/relay"
)

func TestMainUDPRequiresNegotiationAndAnIndependentReply(t *testing.T) {
	sock, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer sock.Close()
	peer := &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1), Port: sock.LocalAddr().(*net.UDPAddr).Port}
	info := protocol.Message{Capabilities: []string{"udp"}}
	if _, state := checkMainUDP(t.Context(), peer, info); state != "unsupported" {
		t.Fatal("legacy relay measured as reachable")
	}
	info.Capabilities = append(info.Capabilities, protocol.MainProbeCapability)
	info.MainProbe = make([]byte, 65)
	if _, state := checkMainUDP(t.Context(), peer, info); state != "unverified" {
		t.Fatal("invalid challenge was used")
	}
	info.MainProbe = info.MainProbe[:64]
	rand.Read(info.MainProbe)
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if _, state := checkMainUDP(ctx, peer, info); state != "unverified" {
		t.Fatal("cancelled probe was measured")
	}
	done := make(chan error, 1)
	go func() {
		buf := make([]byte, 100)
		sock.SetDeadline(time.Now().Add(3 * time.Second))
		for range protocol.MainProbeAttempts {
			n, src, err := sock.ReadFromUDP(buf)
			if err != nil {
				done <- err
				return
			}
			// Merely echoing a request with the expected prefix cannot confirm a round trip.
			copy(buf, protocol.MainProbeReply)
			if _, err := sock.WriteToUDP(buf[:n], src); err != nil {
				done <- err
				return
			}
		}
		done <- nil
	}()
	if _, state := checkMainUDP(t.Context(), peer, info); state != "unconfirmed" {
		t.Fatalf("unexpected echo result: %s", state)
	}
	if err := <-done; err != nil {
		t.Fatal(err)
	}
}

func TestSlowRelayProbesDoNotBlockHealthySibling(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 2*time.Second)
	defer cancel()
	nodes := make([]Node, 14)
	for i := range nodes {
		nodes[i] = Node{ID: fmt.Sprintf("r%02d", i+1), Enabled: true}
	}
	started, ready, release, done := make(chan struct{}), make(chan struct{}), make(chan struct{}), make(chan struct{})
	var active atomic.Int32
	var overLimit atomic.Bool
	go func() {
		defer close(done)
		checkNodes(ctx, nodes, func(ctx context.Context, id string) {
			if active.Add(1) > 8 {
				overLimit.Store(true)
			}
			defer active.Add(-1)
			if id == "r01" {
				close(started)
			}
			if id == "r02" {
				close(ready)
				return
			}
			select {
			case <-release:
			case <-ctx.Done():
			}
		})
	}()
	defer func() {
		close(release)
		<-done
		if overLimit.Load() {
			t.Error("probe concurrency exceeded the bound")
		}
	}()
	select {
	case <-started:
	case <-ctx.Done():
		t.Fatal("slow sibling did not start")
	}
	select {
	case <-ready:
	case <-ctx.Done():
		t.Fatal("healthy sibling did not finish while a slow probe was waiting")
	}
}

func TestPinnedRelayLeafRequiresTLSAuthenticationUsage(t *testing.T) {
	public, private, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	now := time.Now()
	ca := &x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "Synthetic authority"},
		NotBefore: now.Add(-time.Hour), NotAfter: now.Add(time.Hour), BasicConstraintsValid: true, IsCA: true, KeyUsage: x509.KeyUsageCertSign}
	for _, usage := range []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth, x509.ExtKeyUsageClientAuth} {
		leafTemplate := &x509.Certificate{SerialNumber: big.NewInt(2), DNSNames: []string{"relay.example.test"},
			NotBefore: now.Add(-time.Hour), NotAfter: now.Add(time.Hour), KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{usage}}
		encoded, err := x509.CreateCertificate(rand.Reader, leafTemplate, ca, public, private)
		if err != nil {
			t.Fatal(err)
		}
		leaf, err := x509.ParseCertificate(encoded)
		if err != nil {
			t.Fatal(err)
		}
		pin := sha256.Sum256(leaf.Raw)
		err = verifyPinnedLeaf(leaf, pin[:], "relay.example.test", now)
		if usage == x509.ExtKeyUsageServerAuth && err != nil {
			t.Fatal("a correctly pinned CA-issued server leaf was rejected")
		}
		if usage == x509.ExtKeyUsageClientAuth && err == nil {
			t.Fatal("a matching pin authorized a client-only leaf for TLS serving")
		}
	}
}
