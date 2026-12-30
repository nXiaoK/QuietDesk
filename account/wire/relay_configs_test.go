package wire

import (
	"strings"
	"testing"
)

func TestRelayAddressMatchesSharedEndpointSyntax(t *testing.T) {
	if address, err := NormalizeRelayAddress(" [2001:0DB8:0:0::1] "); err != nil || address != "tls://[2001:db8::1]:443" {
		t.Fatal("the address did not preserve IPv6 brackets and the default TLS port")
	}
	for raw, expected := range map[string]string{
		"TLS.Example.TEST.:0443": "tls://tls.example.test:443",
		"[::ffff:1.2.3.4]":       "tls://[::ffff:1.2.3.4]:443",
	} {
		if address, err := NormalizeRelayAddress(raw); err != nil || address != expected {
			t.Fatalf("wrong endpoint for %q: %q, %v", raw, address, err)
		}
	}
	for _, address := range []string{
		"host..", ".host", "a..b", ".", "a b", "host:+443", "[::1]:+443",
		"https://relay.example.test:443",
		"tls://user:pass@relay.example.test",
		"tls://relay.example.test:7443/extra",
		"tls://relay.example.test:0",
		"tls://2001:db8::1:7443",
	} {
		if _, err := NormalizeRelayAddress(address); err == nil {
			t.Fatal("address outside the client relay endpoint syntax was accepted")
		}
	}
}

func TestRelayConfigResponseRequiresValidTrustAndDistinctNodeIDs(t *testing.T) {
	node := RelayConfig{
		ID: "rc_AAAAAAAAAAAAAAAAAAAAAA", Name: "Synthetic relay",
		Address: "tls://relay.example.test:443", AccessKey: strings.Repeat("ab", 32),
	}
	response := RelayConfigsResponse{Nodes: []RelayConfig{node}}
	if !response.Valid() {
		t.Fatal("a missing pin did not allow system trust")
	}
	legacy := node
	legacy.ID = "rc_AAAAAAAAAAAAAAAAAAAAAQ"
	legacy.Address = "tls://relay.example.test.:443"
	if !(RelayConfigsResponse{Nodes: []RelayConfig{legacy}}).Valid() {
		t.Fatal("older server's absolute DNS address was rejected")
	}
	if (RelayConfigsResponse{Nodes: []RelayConfig{legacy, node}}).Valid() {
		t.Fatal("absolute DNS address bypassed duplicate check")
	}
	response.Nodes[0].CertSHA256 = "bad pin"
	if response.Valid() {
		t.Fatal("a malformed explicit pin was accepted")
	}
	other := node
	other.Address = "tls://other.example.test:443"
	response.Nodes = append([]RelayConfig{node}, other)
	if response.Valid() {
		t.Fatal("a duplicate node identity was accepted")
	}
}
