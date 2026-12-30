package relay

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"
)

// TestSwiftTicketInteropFixture runs production relay handlers against a logical ticket clock.
func TestSwiftTicketInteropFixture(t *testing.T) {
	dir := os.Getenv("QUIETDESK_SWIFT_RELAY_FIXTURE_DIR")
	if dir == "" {
		t.Skip("Swift relay ticket fixture is opt-in")
	}

	const start = int64(1764460800)
	const issuer = "c0d429060d9642c3a11d9e715beb09b8"
	const kid = "t1"
	const node = "r1"
	public, private, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	write := func(name string, contents []byte) {
		t.Helper()
		if err := os.WriteFile(filepath.Join(dir, name), contents, 0600); err != nil {
			t.Fatal(err)
		}
	}
	write("signing.seed", private.Seed())
	clear(private)
	t.Cleanup(func() { os.Remove(filepath.Join(dir, "signing.seed")) })

	clock := filepath.Join(dir, "ticket-clock")
	ticket := newFixture(t, Config{
		AccessKey: []byte{}, TicketKeys: map[string]ed25519.PublicKey{kid: public}, TicketIssuer: issuer, NodeID: node,
		ticketNow: func() time.Time {
			data, err := os.ReadFile(clock)
			if errors.Is(err, os.ErrNotExist) {
				return time.Unix(start, 0)
			}
			now, err := strconv.ParseInt(strings.TrimSpace(string(data)), 10, 64)
			if err != nil || now < start {
				return time.Unix(start+86400, 0)
			}
			return time.Unix(now, 0)
		},
	})
	legacy := newFixture(t, Config{})
	data, err := json.Marshal(struct {
		Address           string `json:"address"`
		Certificate       []byte `json:"certificate"`
		LegacyAddress     string `json:"legacyAddress"`
		LegacyCertificate []byte `json:"legacyCertificate"`
		Issuer            string `json:"issuer"`
		KID               string `json:"kid"`
		Node              string `json:"node"`
		Start             int64  `json:"start"`
	}{ticket.address, ticket.certificate, legacy.address, legacy.certificate, issuer, kid, node, start})
	if err != nil {
		t.Fatal(err)
	}
	write("ticket-fixture.tmp", data)
	if err := os.Rename(filepath.Join(dir, "ticket-fixture.tmp"), filepath.Join(dir, "ticket-fixture.json")); err != nil {
		t.Fatal(err)
	}
	for {
		if _, err := os.Stat(filepath.Join(dir, "finish")); err == nil {
			return
		}
		time.Sleep(20 * time.Millisecond)
	}
}
