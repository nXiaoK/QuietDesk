package wire

import (
	"crypto/ed25519"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
)

// TestIssueSwiftRelayFixtureTickets signs disposable interoperability claims with the production format.
func TestIssueSwiftRelayFixtureTickets(t *testing.T) {
	dir := os.Getenv("QUIETDESK_SWIFT_RELAY_FIXTURE_DIR")
	if dir == "" {
		t.Skip("Swift relay ticket signing fixture is opt-in")
	}
	read := func(name string) []byte {
		t.Helper()
		data, err := os.ReadFile(filepath.Join(dir, name))
		if err != nil {
			t.Fatal(err)
		}
		return data
	}
	var cfg struct {
		Issuer string `json:"issuer"`
		KID    string `json:"kid"`
		Node   string `json:"node"`
		Start  int64  `json:"start"`
	}
	if err := json.Unmarshal(read("ticket-fixture.json"), &cfg); err != nil {
		t.Fatal(err)
	}
	seed := read("signing.seed")
	if len(seed) != ed25519.SeedSize {
		t.Fatal("invalid synthetic signing key")
	}
	key := ed25519.NewKeyFromSeed(seed)
	clear(seed)
	defer clear(key)

	host := os.Getenv("QUIETDESK_SWIFT_RELAY_HOST_ID")
	viewer := os.Getenv("QUIETDESK_SWIFT_RELAY_VIEWER_ID")
	other := os.Getenv("QUIETDESK_SWIFT_RELAY_OTHER_ID")
	var kbps int64
	switch os.Getenv("QUIETDESK_RELAY_QUOTA_INTEROP") {
	case "250":
		kbps = 250
	case "500":
		kbps = 500
	case "1", "1000": // Keep the original opt-in used by account interop.
		kbps = 1000
	}
	signed := func(kind TicketKind, device, target string, lifetime, rate int64) string {
		t.Helper()
		value, err := SignRelayTicket(RelayTicket{
			Version: 1, KID: cfg.KID, Issuer: cfg.Issuer, Kind: kind, Node: cfg.Node,
			DeviceUUID: device, Target: target, ExpiresAt: cfg.Start + lifetime, Kbps: rate,
		}, key)
		if err != nil {
			t.Fatal(err)
		}
		return value
	}
	data, err := json.Marshal(map[string]string{
		"host":        signed(TicketHost, host, "", 300, 0),
		"viewer":      signed(TicketViewer, viewer, host, 15, kbps),
		"fresh":       signed(TicketViewer, viewer, host, 300, kbps),
		"wrongTarget": signed(TicketViewer, viewer, other, 300, kbps),
	})
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "tickets.json"), data, 0600); err != nil {
		t.Fatal(err)
	}
}
