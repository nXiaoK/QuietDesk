package main

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/hex"
	"os"
	"path/filepath"
	"testing"
	"time"

	relay "quietdesk/relay"
)

func TestCertificateHealthCountdown(t *testing.T) {
	const day = 24 * time.Hour
	for _, tc := range []struct {
		remaining time.Duration
		days      int
		warn      bool
	}{
		{365 * day, 365, false},
		{30*day + time.Second, 31, false},
		{30 * day, 30, true},
		{time.Second, 1, true},
		{0, 0, true},
		{-day, 0, true},
	} {
		status := healthSnapshot(relay.Snapshot{Connections: 2}, tc.remaining)
		if status.Connections != 2 || status.TLSDaysRemaining != tc.days || status.TLSExpiryWarning != tc.warn {
			t.Errorf("incorrect health response with %v remaining", tc.remaining)
		}
	}
}

func TestExchangePublicOnly(t *testing.T) {
	path := filepath.Join(t.TempDir(), "fixture")
	seed := make([]byte, 32)
	rand.Read(seed)
	if err := os.WriteFile(path, []byte(hex.EncodeToString(seed)+"\n"), 0600); err != nil {
		t.Fatal(err)
	}
	public, err := exchangePublicKey(path)
	if err != nil || public != hex.EncodeToString(relay.ExchangeKey(seed).Public().(ed25519.PublicKey)) || public == hex.EncodeToString(seed) {
		t.Fatal("unexpected public key")
	}
	if err = os.WriteFile(path, []byte("bad"), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err = exchangePublicKey(path); err == nil {
		t.Fatal("invalid seed accepted")
	}
}
