package relay

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func mockRelayRelease(t *testing.T, version string, data []byte) (*NodeUpdates, json.RawMessage, RelayReleaseArtifact) {
	t.Helper()
	public, private, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	digest := sha256.Sum256(data)
	asset := RelayReleaseArtifact{SHA256: hex.EncodeToString(digest[:]), Size: int64(len(data))}
	assets := map[string]RelayReleaseArtifact{"amd64": asset, "arm64": asset}
	payload, err := json.Marshal(RelayRelease{Version: version, Artifacts: assets, Images: assets})
	if err != nil {
		t.Fatal(err)
	}
	envelope, err := json.Marshal(RelayReleaseEnvelope{Format: 1, KeyID: "fixture", Payload: payload, Signature: ed25519.Sign(private, append([]byte(RelaySigningPrefix), payload...))})
	if err != nil {
		t.Fatal(err)
	}
	u := &NodeUpdates{dir: t.TempDir(), version: "1.2.3", arch: "amd64", status: "ready", verify: func(data []byte) (RelayRelease, error) { return VerifyRelayReleaseWithKey(data, "fixture", public) }}
	return u, envelope, asset
}

// A minimal 64-bit executable header; no host code is executed by the download test.
func updateTestELF() []byte {
	b := make([]byte, 64)
	copy(b, []byte{0x7f, 'E', 'L', 'F', 2, 1, 1})
	binary.LittleEndian.PutUint16(b[16:], 2)
	binary.LittleEndian.PutUint16(b[18:], 62)
	binary.LittleEndian.PutUint32(b[20:], 1)
	binary.LittleEndian.PutUint16(b[52:], 64)
	return b
}

func TestManagedRelayUpdateOnlyDownloadsFromManager(t *testing.T) {
	image := updateTestELF()
	u, envelope, asset := mockRelayRelease(t, "1.2.4", image)
	u.recheck = make(chan struct{}, 1)
	r := &usageReporter{node: "ra", boot: "fixture", key: make([]byte, 32), updates: u}
	var downloads int
	var acknowledgements []string
	manager := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		body, _ := io.ReadAll(req.Body)
		auth, err := ReadUsageAuth(req.Header)
		if err != nil || auth.Node != "ra" {
			t.Error("unsigned request")
			w.WriteHeader(http.StatusForbidden)
			return
		}
		switch req.URL.Path {
		case HeartbeatPath:
			var beat Heartbeat
			if !auth.VerifyHeartbeat(r.key, body) || json.Unmarshal(body, &beat) != nil || beat.RelayVersion != NormalizedServerVersion() || !beat.ManagedUpdate || beat.Platform != runtime.GOOS+"-"+runtime.GOARCH {
				t.Error("heartbeat missing current version, capabilities or auth")
			}
			acknowledgements = append(acknowledgements, beat.UpdateStatus)
			json.NewEncoder(w).Encode(HeartbeatReply{OK: true, Update: envelope})
		case UpdateDownloadPath:
			var request struct {
				SHA256 string `json:"sha256"`
			}
			if !auth.VerifyUpdateDownload(r.key, body) || auth.VerifyHeartbeat(r.key, body) || json.Unmarshal(body, &request) != nil || request.SHA256 != asset.SHA256 {
				t.Error("wrong download or signature")
				w.WriteHeader(403)
				return
			}
			downloads++
			w.Write(image)
		default:
			t.Error("unexpected request", req.URL)
			w.WriteHeader(404)
		}
	}))
	defer manager.Close()
	r.url, r.client = manager.URL+UsagePath, manager.Client()
	offer, err := r.sendHeartbeat(t.Context(), Snapshot{}, false)
	if err != nil {
		t.Fatal(err)
	}
	f := newFixture(t, Config{Updates: u})
	registration, host := f.register(t, deviceA, randomKey(t))
	viewer := f.dial(t)
	write(t, viewer, Message{Op: "connect", DeviceID: deviceA, AccessKey: f.access})
	incoming := read(t, registration, "incoming")
	accepted := f.dial(t)
	write(t, accepted, Message{Op: "accept", DeviceID: deviceA, AccessKey: f.access, CircuitID: incoming.CircuitID, Registration: host.Registration})
	read(t, viewer, "ready")
	read(t, accepted, "ready")
	tryRestart := f.server.restartWhenIdle
	u.reconcile(t.Context(), offer, r, tryRestart)
	u.downloads.Wait()
	select {
	case <-u.recheck:
	default:
		t.Fatal("completed download did not request fresh authorization")
	}
	if u.Status() != "waiting_idle" {
		t.Fatal(u.Status())
	}
	if err = verifyInstalled(filepath.Join(u.dir, asset.SHA256+".bin"), asset); err != nil {
		t.Fatal(err)
	}
	fresh, err := r.sendHeartbeat(t.Context(), Snapshot{ActiveTunnels: 1}, false)
	if err != nil {
		t.Fatal(err)
	}
	u.reconcile(t.Context(), fresh, r, tryRestart)
	if f.server.RestartForUpdate() {
		t.Fatal("update interrupted an active tunnel")
	}
	if _, err := viewer.Write([]byte{42}); err != nil {
		t.Fatal(err)
	}
	var payload [1]byte
	if _, err := io.ReadFull(accepted, payload[:]); err != nil || payload[0] != 42 {
		t.Fatal("in-flight transfer did not survive a pending upgrade")
	}
	viewer.Close()
	accepted.Close()
	registration.Close()
	until(t, func() bool { return f.server.Snapshot().ActiveTunnels == 0 && f.server.Snapshot().PendingTunnels == 0 })
	select {
	case <-u.recheck:
	case <-time.After(2 * time.Second):
		t.Fatal("last tunnel closed without waking the update reporter")
	}
	u.reconcile(t.Context(), nil, r, tryRestart)
	if f.server.RestartForUpdate() {
		t.Fatal("withdrawing the offer still restarted the node")
	}
	u.reconcile(t.Context(), fresh, r, tryRestart)
	if downloads != 1 || !f.server.RestartForUpdate() || len(acknowledgements) != 2 || acknowledgements[1] != "waiting_idle" {
		t.Fatalf("downloads=%v restarts=%v states=%v", downloads, f.server.RestartForUpdate(), acknowledgements)
	}
}

func TestManagedUpdateRejectsRedirectCorruptionAndDowngrade(t *testing.T) {
	image := updateTestELF()
	u, envelope, asset := mockRelayRelease(t, "1.2.4", image)
	r := &usageReporter{node: "test", key: make([]byte, 32), updates: u}
	var outside atomic.Int32
	github := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) { outside.Add(1) }))
	defer github.Close()
	var redirect atomic.Bool
	redirect.Store(true)
	manager := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		if redirect.Load() {
			http.Redirect(w, req, github.URL+"/binary", 307)
			return
		}
		changed := append([]byte(nil), image...)
		changed[len(changed)-1]++
		w.Write(changed)
	}))
	defer manager.Close()
	r.client, r.url = manager.Client(), manager.URL+UsagePath
	for _, redirection := range []bool{true, false} {
		redirect.Store(redirection)
		if u.download(t.Context(), r, asset) == nil {
			t.Fatal("invalid download accepted")
		}
	}
	if outside.Load() != 0 {
		t.Fatal("relay contacted a non-manager origin")
	}
	never := func() bool { t.Fatal("unexpected restart"); return true }
	var wrong RelayReleaseEnvelope
	json.Unmarshal(envelope, &wrong)
	wrong.Signature[0] ^= 1
	raw, _ := json.Marshal(wrong)
	u.reconcile(t.Context(), raw, r, never)
	if u.Status() != "invalid_update" {
		t.Fatal("unverified offer accepted")
	}
	u.version = "1.2.5"
	u.reconcile(t.Context(), envelope, r, never)
	if u.Status() != "ready" {
		t.Fatal("downgrade was attempted")
	}
	if files, _ := os.ReadDir(u.dir); len(files) != 0 {
		t.Fatal("failed download left an executable in the slot")
	}
}

func TestUpdateWorkerFixture(t *testing.T) {
	if os.Getenv(UpdateWorkerEnv) != "1" || os.Getenv("QD_FIXTURE_UPDATE_DIR") == "" {
		return
	}
	dir := os.Getenv("QD_FIXTURE_UPDATE_DIR")
	executable, err := os.Executable()
	if err != nil {
		os.Exit(2)
	}
	loaded := strings.HasSuffix(executable, ".bin")
	version := "1.2.3"
	if loaded {
		version = "1.2.4"
		if err := os.WriteFile(filepath.Join(dir, "ran-candidate"), []byte("ok"), 0600); err != nil {
			os.Exit(2)
		}
		if os.Getenv("QD_FIXTURE_REJECT_START") == "before-ready" {
			os.Exit(2)
		}
	}
	file := os.NewFile(3, "ready")
	fmt.Fprintln(file, version)
	file.Close()
	if _, err := os.Stat(filepath.Join(dir, "cycle")); os.IsNotExist(err) {
		if err := os.WriteFile(filepath.Join(dir, "stage-now"), nil, 0600); err != nil {
			os.Exit(2)
		}
		for deadline := time.Now().Add(5 * time.Second); ; {
			if _, err := os.Stat(filepath.Join(dir, "pending.json")); err == nil {
				break
			}
			if time.Now().After(deadline) {
				os.Exit(3)
			}
			time.Sleep(5 * time.Millisecond)
		}
		os.WriteFile(filepath.Join(dir, "cycle"), []byte("once"), 0600)
		os.Exit(UpdateRestartExit)
	}
	time.Sleep(100 * time.Millisecond)
	if loaded && os.Getenv("QD_FIXTURE_REJECT_START") == "after-ready" {
		os.Exit(0)
	}
	// The supervisor is cancelled as soon as "served" appears. Publishing
	// it via O_CREATE could terminate this worker before it wrote the version.
	if err := atomicUpdateFile(dir, "served", []byte(version)); err != nil {
		os.Exit(2)
	}
	time.Sleep(10 * time.Second) // The test stops the supervisor once this release is serving.
	os.Exit(2)
}

func TestSignedSlotStartsAndRollsBackOnStartupFailure(t *testing.T) {
	if runtime.GOOS != "darwin" && runtime.GOOS != "linux" {
		t.Skip("Unix managed process fixture")
	}
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	image, err := os.ReadFile(exe)
	if err != nil {
		t.Fatal(err)
	}
	for _, mode := range []string{"healthy", "before-ready", "after-ready"} {
		t.Run(mode, func(t *testing.T) {
			u, envelope, asset := mockRelayRelease(t, "1.2.4", image)
			t.Setenv("QD_FIXTURE_UPDATE_DIR", u.dir)
			t.Setenv("QD_FIXTURE_REJECT_START", mode)
			// Simulate the running child staging the verified download after its manager offer.
			goStage := make(chan error, 1)
			go func() {
				limit := time.Now().Add(5 * time.Second)
				for time.Now().Before(limit) {
					if _, err := os.Stat(filepath.Join(u.dir, "stage-now")); err == nil {
						break
					}
					time.Sleep(time.Millisecond)
				}
				if err := os.WriteFile(filepath.Join(u.dir, asset.SHA256+".bin"), image, 0700); err != nil {
					goStage <- err
					return
				}
				goStage <- atomicUpdateFile(u.dir, "pending.json", envelope)
			}()
			ctx, cancel := context.WithTimeout(t.Context(), 8*time.Second)
			defer cancel()
			go func() {
				for ctx.Err() == nil {
					if _, err := os.Stat(filepath.Join(u.dir, "served")); err == nil {
						cancel()
						return
					}
					time.Sleep(10 * time.Millisecond)
				}
			}()
			if err := u.Supervise(ctx, exe, []string{"-test.run=^TestUpdateWorkerFixture$"}); err != nil {
				t.Fatal(err)
			}
			if err := <-goStage; err != nil {
				t.Fatal(err)
			}
			served, err := os.ReadFile(filepath.Join(u.dir, "served"))
			if err != nil {
				t.Fatal(err)
			}
			slots, err := u.slots()
			if err != nil {
				t.Fatal(err)
			}
			if _, err := os.Stat(filepath.Join(u.dir, "ran-candidate")); err != nil {
				t.Fatal("candidate process did not execute")
			}
			if mode != "healthy" {
				if string(served) != "1.2.3" || slots.Failed != asset.SHA256 || len(slots.Current) != 0 {
					t.Fatalf("failed candidate did not restore the prior version: served=%q failed slot matches=%t current bytes=%d",
						served, slots.Failed == asset.SHA256, len(slots.Current))
				}
			} else if string(served) != "1.2.4" || len(slots.Current) == 0 || slots.Failed != "" {
				t.Fatalf("healthy signed candidate was not committed: served=%q current bytes=%d failed slot set=%t",
					served, len(slots.Current), slots.Failed != "")
			}
		})
	}
}
