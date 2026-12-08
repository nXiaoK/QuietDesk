package relay

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"strings"
	"testing"
	"time"

	protocol "quietdesk/relay"
	"quietdesk/server/internal/clock"
	"quietdesk/server/internal/keys"
	"quietdesk/server/internal/secret"
	"quietdesk/server/internal/store"
)

type releaseTransport func(*http.Request) (*http.Response, error)

func (f releaseTransport) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func syntheticCatalog(t *testing.T, version string) (*UpdateCatalog, map[string][]byte, protocol.RelayRelease) {
	t.Helper()
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	c := NewUpdateCatalog(t.TempDir())
	c.verify = func(raw []byte) (protocol.RelayRelease, error) {
		return protocol.VerifyRelayReleaseWithKey(raw, "synthetic", pub)
	}
	release := protocol.RelayRelease{Version: version, Artifacts: map[string]protocol.RelayReleaseArtifact{}, Images: map[string]protocol.RelayReleaseArtifact{}}
	assets := map[string][]byte{}
	for _, arch := range []string{"amd64", "arm64"} {
		for name, inventory := range map[string]map[string]protocol.RelayReleaseArtifact{protocol.RelayBinaryName(arch): release.Artifacts, protocol.RelayImageName(arch): release.Images} {
			data := []byte("synthetic " + name)
			sum := sha256.Sum256(data)
			assets["/nXiaoK/QuietDesk/releases/download/v"+version+"/"+name] = data
			inventory[arch] = protocol.RelayReleaseArtifact{Size: int64(len(data)), SHA256: hex.EncodeToString(sum[:])}
		}
	}
	inner, _ := json.Marshal(release)
	envelope, _ := json.Marshal(protocol.RelayReleaseEnvelope{Format: 1, KeyID: "synthetic", Payload: inner, Signature: ed25519.Sign(priv, append([]byte(protocol.RelaySigningPrefix), inner...))})
	assets["/nXiaoK/QuietDesk/releases/latest/download/"+protocol.RelayReleaseFilename] = envelope
	c.client = &http.Client{Transport: releaseTransport(func(r *http.Request) (*http.Response, error) {
		if r.URL.Host != "github.com" || r.URL.Scheme != "https" || r.Method != http.MethodGet {
			t.Fatalf("unexpected catalog request: %s", r.URL)
		}
		data, ok := assets[r.URL.Path]
		code := 200
		if !ok {
			code = 404
		}
		return &http.Response{StatusCode: code, Body: io.NopCloser(bytes.NewReader(data)), Header: make(http.Header)}, nil
	})}
	return c, assets, release
}

func TestCatalogPublishesOnlyCompleteSignedReleasesAndRestoresOffline(t *testing.T) {
	c, _, initial := syntheticCatalog(t, "1.1.0")
	if err := c.Refresh(t.Context()); err != nil {
		t.Fatal(err)
	}
	next, assets, _ := syntheticCatalog(t, "1.2.0")
	c.client, c.verify = next.client, next.verify
	path := "/nXiaoK/QuietDesk/releases/download/v1.2.0/" + protocol.RelayImageName("arm64")
	original := assets[path]
	assets[path] = append([]byte{}, original...)
	assets[path][0] ^= 1
	if err := c.Refresh(t.Context()); err == nil {
		t.Fatal("accepted a corrupted bootstrap image")
	}
	if c.Snapshot().Version != initial.Version || c.Snapshot().Error == "" {
		t.Fatal(c.Snapshot())
	}
	f, _, version, err := c.OpenBootstrap("amd64")
	if err != nil || version != initial.Version {
		t.Fatal(version, err)
	}
	defer f.Close()
	assets[path] = original
	if err := c.Refresh(t.Context()); err != nil {
		t.Fatal(err)
	}
	offline := &UpdateCatalog{dir: c.dir, verify: c.verify}
	if err := offline.restore(); err != nil {
		t.Fatal(err)
	}
	image, size, digest, err := offline.OpenBootstrapImage("arm64")
	if err != nil {
		t.Fatal(err)
	}
	defer image.Close()
	data, err := io.ReadAll(image)
	if err != nil || digest != offline.release.Images["arm64"].SHA256 || size != int64(len(original)) || !bytes.Equal(data, original) {
		t.Fatalf("invalid offline image: %s, %d, %v", version, size, err)
	}
	if _, _, _, err := offline.OpenBootstrap("../../data"); err == nil {
		t.Fatal("accepted non-platform path")
	}
	if err := os.WriteFile(offline.blob(offline.release.Artifacts["amd64"].SHA256), []byte("bad"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := (&UpdateCatalog{dir: c.dir, verify: c.verify}).restore(); err == nil {
		t.Fatal("offered unverified files after restart")
	}
	if err := c.Refresh(t.Context()); err != nil {
		t.Fatal("could not repair corrupted current release:", err)
	}
	if err := c.verifyFiles(c.release); err != nil {
		t.Fatal(err)
	}
}

func TestNodeUpdateUsesSignedHeartbeatAndServesOnlyOfferedArchitecture(t *testing.T) {
	c, _, release := syntheticCatalog(t, "2.0.1")
	if err := c.Refresh(t.Context()); err != nil {
		t.Fatal(err)
	}
	db, err := store.Open(t.Context(), t.TempDir(), true)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	cipher, err := secret.New(sha256.Sum256([]byte("fixture")))
	if err != nil {
		t.Fatal(err)
	}
	now := time.Now()
	svc := Service{DB: db, Updates: c, Ring: keys.Ring{DB: db, Cipher: cipher, Clock: clock.Func(func() time.Time { return now })}}
	id, err := svc.Ring.Initialize(t.Context())
	if err != nil {
		t.Fatal(err)
	}
	svc.ServerID = id
	_, keyHex, err := svc.Register(t.Context(), Node{ID: "rtest", Name: "Synthetic", Address: "tls://relay.example:7443", Enabled: true})
	if err != nil {
		t.Fatal(err)
	}
	key, _ := hex.DecodeString(keyHex)
	sign := func(label string, data []byte) protocol.UsageAuth {
		nonce, err := protocol.NewUsageID()
		if err != nil {
			t.Fatal(err)
		}
		at := fmt.Sprint(now.Unix())
		digest := sha256.Sum256(data)
		mac := hmac.New(sha256.New, key)
		fmt.Fprintf(mac, "%s\nrtest\n%s\n%s\n%x", label, at, nonce, digest)
		h := http.Header{}
		h.Set("X-QD-Relay-Node", "rtest")
		h.Set("X-QD-Relay-Time", at)
		h.Set("X-QD-Relay-Nonce", nonce)
		h.Set("X-QD-Relay-Auth", base64.RawURLEncoding.EncodeToString(mac.Sum(nil)))
		auth, err := protocol.ReadUsageAuth(h)
		if err != nil {
			t.Fatal(err)
		}
		return auth
	}
	boot, _ := protocol.NewUsageID()
	beat := protocol.Heartbeat{Version: 1, Boot: boot}
	beatRequest := func() json.RawMessage {
		data, _ := json.Marshal(beat)
		offer, err := svc.AcceptHeartbeat(context.Background(), sign("QuietDesk relay heartbeat v1", data), data)
		if err != nil {
			t.Fatal(err)
		}
		return offer
	}
	if offer := beatRequest(); len(offer) != 0 {
		t.Fatal("legacy node received a new payload")
	}
	beat.RelayVersion, beat.Platform, beat.ManagedUpdate = "2.0.0", "linux-arm64", true
	if offer := beatRequest(); !bytes.Equal(offer, c.envelope) {
		t.Fatal("missing published manifest")
	}
	node, err := svc.Get(t.Context(), "rtest")
	if err != nil || node.Beat.RelayVersion != "2.0.0" {
		t.Fatal(node, err)
	}
	request := func(arch string) []byte {
		raw, _ := json.Marshal(map[string]string{"sha256": release.Artifacts[arch].SHA256})
		return raw
	}
	data := request("arm64")
	download := sign("QuietDesk relay update download v1", data)
	file, size, err := svc.OpenNodeUpdate(t.Context(), download, data)
	if err != nil {
		t.Fatal(err)
	}
	content, err := io.ReadAll(file)
	file.Close()
	if err != nil || int64(len(content)) != size || string(content) != "synthetic "+protocol.RelayBinaryName("arm64") {
		t.Fatal("wrong binary")
	}
	if _, _, err := svc.OpenNodeUpdate(t.Context(), download, data); err == nil {
		t.Fatal("accepted replay")
	}
	foreign := request("amd64")
	if _, _, err := svc.OpenNodeUpdate(t.Context(), sign("QuietDesk relay update download v1", foreign), foreign); err == nil {
		t.Fatal("served other architecture")
	}
	if _, _, err := svc.OpenNodeUpdate(t.Context(), sign("QuietDesk relay heartbeat v1", data), data); err == nil {
		t.Fatal("accepted heartbeat MAC on binary route")
	}
	if err := svc.SetAutoUpdate(t.Context(), "rtest", false); err != nil {
		t.Fatal(err)
	}
	if offer := beatRequest(); len(offer) != 0 {
		t.Fatal("disabled policy produced offer")
	}
	if _, _, err := svc.OpenNodeUpdate(t.Context(), sign("QuietDesk relay update download v1", data), data); err == nil {
		t.Fatal("served binary after policy disabled")
	}
	if err := svc.SetAutoUpdate(t.Context(), "rtest", true); err != nil {
		t.Fatal(err)
	}
	beat.RelayVersion = release.Version
	if offer := beatRequest(); len(offer) != 0 {
		t.Fatal("up-to-date node received its own version")
	}
}

func TestOfficialRelayAssetsNeverRedirectToAnotherOrigin(t *testing.T) {
	for _, endpoint := range []string{"https://release-assets.githubusercontent.com/signed", "http://github.com/archive", "https://github.com.example.invalid/archive", "https://user@github.com/archive"} {
		req, err := http.NewRequest(http.MethodGet, endpoint, nil)
		if err != nil {
			t.Fatal(err)
		}
		if (officialReleaseRedirect(req, nil) == nil) != strings.Contains(endpoint, "release-assets.") {
			t.Errorf("redirect policy for %s", endpoint)
		}
	}
}
