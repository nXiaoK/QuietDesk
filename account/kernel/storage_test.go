package kernel

import (
	"bytes"
	"crypto/rand"
	"errors"
	"os"
	"path/filepath"
	"testing"
	"time"

	"quietdesk/account/wire"
)

func testMetadata() DeviceMetadata {
	return DeviceMetadata{Name: "Fixture", Platform: "macos", Model: "Test", AppVersion: "0.8.0",
		OSVersion: "14", Caps: []string{"host", "viewer", "qdax1"}}
}

func testOptions(t *testing.T) Options {
	t.Helper()
	key := make([]byte, 32)
	if _, err := rand.Read(key); err != nil {
		t.Fatal(err)
	}
	return Options{StateDir: filepath.Join(t.TempDir(), "account"), StorageKey: key, Device: testMetadata(),
		AllowLoopbackHTTP: true, Foreground: true}
}

type failingEntropy struct{}

func (failingEntropy) Read([]byte) (int, error) { return 0, errors.New("synthetic entropy error") }

func TestStateEncryptionAtomicReplacementAndCorruptRecovery(t *testing.T) {
	options := testOptions(t)
	source := entropy(nil)
	store, err := newStore(options, source)
	if err != nil {
		t.Fatal(err)
	}
	id, err := newIdentity(source)
	if err != nil {
		t.Fatal(err)
	}
	original := diskState{Identity: id, ServerURL: "https://fixture.example.test",
		Settings: Settings{AccountDirect: true}, Directory: wire.DirectoryResponse{Rev: 3}}
	if err := store.save(original); err != nil {
		t.Fatal(err)
	}
	raw, err := os.ReadFile(store.path())
	if err != nil {
		t.Fatal(err)
	}
	if raw[0] != stateVersion || bytes.Contains(raw, []byte(original.ServerURL)) || bytes.Contains(raw, id.Seed) {
		t.Fatal("state was not stored with the encrypted layout")
	}
	info, err := os.Stat(store.path())
	if err != nil || info.Mode().Perm() != 0600 {
		t.Fatal("state file is not private")
	}
	directory, err := os.Stat(options.StateDir)
	if err != nil || directory.Mode().Perm() != 0700 {
		t.Fatal("state directory is not private")
	}
	loaded, err := store.load()
	if err != nil || loaded.Identity.UUID != id.UUID || !bytes.Equal(loaded.Identity.Seed, id.Seed) ||
		loaded.ServerURL != original.ServerURL || !loaded.Settings.AccountDirect {
		t.Fatal("state did not round trip")
	}
	store.random = failingEntropy{}
	updated := original
	updated.Settings.AccountDirect = false
	if err := store.save(updated); err == nil {
		t.Fatal("synthetic write failure returned success")
	}
	after, err := os.ReadFile(store.path())
	if err != nil || !bytes.Equal(raw, after) {
		t.Fatal("failed replacement damaged prior state")
	}
	store.random = source
	if err := store.save(updated); err != nil {
		t.Fatal(err)
	}
	after, err = os.ReadFile(store.path())
	if err != nil || bytes.Equal(raw, after) || bytes.Equal(raw[1:13], after[1:13]) {
		t.Fatal("replacement did not use a fresh nonce")
	}
	readback, err := store.load()
	if err != nil || readback.Settings.AccountDirect {
		t.Fatal("replacement did not persist changed settings")
	}
	after[len(after)-1] ^= 1
	if err := os.WriteFile(store.path(), after, 0600); err != nil {
		t.Fatal(err)
	}
	k, err := Open(options)
	if err != nil {
		t.Fatal(err)
	}
	defer k.Close()
	if view := k.Snapshot(); view.Phase != LoggedOut || view.Device.UUID == id.UUID ||
		len(view.Notices) != 1 || view.Notices[0].Type != "stateReset" {
		t.Fatal("corrupt state did not start with a fresh signed-out identity and visible notice")
	}
	copies, err := filepath.Glob(store.path() + ".corrupt-*")
	if err != nil || len(copies) != 1 {
		t.Fatal("corrupt state was not retained")
	}
	preserved, err := os.ReadFile(copies[0])
	if err != nil || !bytes.Equal(preserved, after) {
		t.Fatal("preserved file did not match its original bytes")
	}
}

func TestLogoutWithoutNetworkCleansOnlyAccountState(t *testing.T) {
	options := testOptions(t)
	options.Foreground = false
	options.Device.Platform = "ios"
	options.DefaultServer = "http://127.0.0.1:1"
	k, err := Open(options)
	if err != nil {
		t.Fatal(err)
	}
	k.mu.Lock()
	id := k.state.Identity
	state := k.state
	state.Device = wire.DeviceSummary{NID: 123456789, Name: options.Device.Name, UUID: id.UUID}
	state.Account = &wire.AccountSummary{ID: "5675beaa-f144-49c8-8ae8-f1c86efa7e72"}
	state.CertExp = time.Now().Add(24 * time.Hour).Unix()
	state.Certificate = "synthetic cached certificate"
	if err := k.storeLocked(state); err != nil {
		k.mu.Unlock()
		t.Fatal(err)
	}
	k.phase = LoggedIn
	k.mu.Unlock()
	manual := filepath.Join(filepath.Dir(options.StateDir), "manual-node")
	if err := os.WriteFile(manual, []byte("manual fixture"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := k.Logout(t.Context()); err != nil {
		t.Fatal(err)
	}
	k.Close()
	if _, err := os.Stat(manual); err != nil {
		t.Fatal("logout changed an unrelated local folder")
	}
	reopened, err := Open(options)
	if err != nil {
		t.Fatal(err)
	}
	defer reopened.Close()
	view := reopened.Snapshot()
	if view.Phase != LoggedOut || view.Account != nil || view.Server.URL != options.DefaultServer ||
		view.Device.UUID != id.UUID || !bytes.Equal(reopened.state.Identity.Seed, id.Seed) || reopened.state.Certificate != "" {
		t.Fatal("offline sign-out cleared or retained the wrong state")
	}
}
