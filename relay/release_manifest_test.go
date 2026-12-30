package relay

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/json"
	"os"
	"strings"
	"testing"
)

func TestReleasePublisherMatchesAppleFeed(t *testing.T) {
	data, err := os.ReadFile("../Resources/update-feed.json")
	if os.IsNotExist(err) {
		t.Skip("standalone relay source archive")
	}
	if err != nil {
		t.Fatal(err)
	}
	var cfg struct{ PublicKeys []struct{ ID, Key string } }
	if err := json.Unmarshal(data, &cfg); err != nil {
		t.Fatal(err)
	}
	for _, k := range cfg.PublicKeys {
		if k.ID == RelayPublisherID && k.Key == relayPublisherKey {
			return
		}
	}
	t.Fatal("relay publisher differs from the release signing configuration")
}

func TestRelayReleaseVerification(t *testing.T) {
	pub, key, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	assets := map[string]RelayReleaseArtifact{"amd64": {Size: 7, SHA256: strings.Repeat("a", 64)}, "arm64": {Size: 9, SHA256: strings.Repeat("b", 64)}}
	r := RelayRelease{Version: "1.10.0", Artifacts: assets, Images: assets}
	seal := func(prefix string) []byte {
		p, _ := json.Marshal(r)
		raw, _ := json.Marshal(RelayReleaseEnvelope{Format: 1, KeyID: "fixture", Payload: p, Signature: ed25519.Sign(key, append([]byte(prefix), p...))})
		return raw
	}
	data := seal(RelaySigningPrefix)
	if _, err := VerifyRelayReleaseWithKey(data, "fixture", pub); err != nil {
		t.Fatal(err)
	}
	if _, err := VerifyRelayRelease(data); err == nil {
		t.Fatal("test publisher trusted in production")
	}
	if _, err := VerifyRelayReleaseWithKey(seal("QuietDesk-update-v1\n"), "fixture", pub); err == nil {
		t.Fatal("accepted desktop signature as relay publisher")
	}
	delete(assets, "arm64")
	if _, err := VerifyRelayReleaseWithKey(seal(RelaySigningPrefix), "fixture", pub); err == nil {
		t.Fatal("accepted incomplete release")
	}
	if !IsNewerRelayVersion("1.10.0", "1.9.99") || IsNewerRelayVersion("1.9.99", "1.10.0") || IsNewerRelayVersion("1.10.0", "1.10.0") || ValidRelayVersion("1.1/1.2") {
		t.Fatal("invalid update version comparison")
	}
}
