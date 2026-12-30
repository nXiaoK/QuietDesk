package relay

import (
	"bytes"
	"context"
	"crypto/sha256"
	"debug/elf"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

// NodeUpdates keeps executable payloads separate from relay certificates and registration state.
// The service user owns this private directory even when the image or installation is read-only.
type NodeUpdates struct {
	dir     string
	verify  func([]byte) (RelayRelease, error)
	arch    string
	version string

	mu         sync.Mutex
	downloads  sync.WaitGroup
	status     string
	detail     string
	staged     string
	failed     string
	retryAfter time.Time
	recheck    chan struct{}
	awaitIdle  atomic.Bool
}

type installedSlots struct {
	Current    json.RawMessage `json:"current,omitempty"`
	Previous   json.RawMessage `json:"previous,omitempty"`
	Failed     string          `json:"failed,omitempty"`
	RetryAfter time.Time       `json:"retryAfter,omitempty"`
}

func OpenNodeUpdates(directory string) (*NodeUpdates, error) {
	if runtime.GOOS != "linux" || (runtime.GOARCH != "amd64" && runtime.GOARCH != "arm64") {
		return nil, errors.New("managed relay updates require Linux amd64 or arm64")
	}
	if !filepath.IsAbs(directory) {
		return nil, errors.New("update-dir must be absolute")
	}
	if err := os.MkdirAll(directory, 0700); err != nil {
		return nil, err
	}
	info, err := os.Lstat(directory)
	if err != nil || !info.IsDir() || info.Mode().Perm()&0077 != 0 {
		return nil, errors.New("update-dir must be a private directory")
	}
	u := &NodeUpdates{dir: directory, arch: runtime.GOARCH, version: NormalizedServerVersion(), verify: VerifyRelayRelease, status: "ready", recheck: make(chan struct{}, 1)}
	slots, err := u.slots()
	if err != nil {
		// The original installation can still serve when its update journal is unavailable.
		u.status = "rolled_back"
		return u, nil
	}
	u.failed, u.retryAfter = slots.Failed, slots.RetryAfter
	if slots.Failed != "" {
		u.status = "rolled_back"
	}
	return u, nil
}

func (u *NodeUpdates) slots() (installedSlots, error) {
	var state installedSlots
	b, err := ReadPrivateFile(filepath.Join(u.dir, "installed.json"), 2*MaxRelayManifestBytes+2048)
	if os.IsNotExist(err) {
		return state, nil
	}
	if err != nil {
		return state, err
	}
	err = json.Unmarshal(b, &state)
	return state, err
}

func (u *NodeUpdates) saveSlots(slots installedSlots) error {
	data, err := json.Marshal(slots)
	if err != nil {
		return err
	}
	return atomicUpdateFile(u.dir, "installed.json", data)
}

func atomicUpdateFile(dir, name string, data []byte) error {
	f, err := os.CreateTemp(dir, ".relay-state-*")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	_, err = f.Write(data)
	if err == nil {
		err = f.Sync()
	}
	closed := f.Close()
	if err != nil {
		return err
	}
	if closed != nil {
		return closed
	}
	return installUpdateFile(dir, f.Name(), name)
}

func installUpdateFile(dir, temporary, name string) error {
	if err := os.Rename(temporary, filepath.Join(dir, name)); err != nil {
		return err
	}
	d, err := os.Open(dir)
	if err != nil {
		return err
	}
	defer d.Close()
	return d.Sync()
}

func (u *NodeUpdates) Status() string {
	u.mu.Lock()
	defer u.mu.Unlock()
	return u.status
}

// report pairs the status with the reason of its last failure, cut to fit a heartbeat.
func (u *NodeUpdates) report() (string, string) {
	u.mu.Lock()
	defer u.mu.Unlock()
	if u.status != "download_failed" && u.status != "invalid_update" {
		return u.status, ""
	}
	detail := []rune(u.detail)
	return u.status, string(detail[:min(len(detail), 40)])
}

// Wake the reporter, never install on the strength of a cached offer. A fresh
// authenticated heartbeat must still authorize the pending version.
func (u *NodeUpdates) requestRecheck() {
	select {
	case u.recheck <- struct{}{}:
	default:
	}
}

func (u *NodeUpdates) reconcile(ctx context.Context, envelope json.RawMessage, r *usageReporter, restartWhenIdle func() bool) {
	u.mu.Lock()
	defer u.mu.Unlock()
	u.awaitIdle.Store(false)
	if u.status == "downloading" {
		return
	}
	if len(envelope) == 0 || bytes.Equal(envelope, []byte("null")) {
		if u.status != "rolled_back" {
			u.status = "ready"
		}
		return
	}
	release, err := u.verify(envelope)
	artifact, found := release.Artifacts[u.arch]
	if err != nil || !found {
		u.status, u.detail = "invalid_update", "no program for linux-"+u.arch
		if err != nil {
			u.detail = err.Error()
		}
		return
	}
	if !IsNewerRelayVersion(release.Version, u.version) {
		u.status = "ready"
		return
	}
	if u.failed == artifact.SHA256 && time.Now().Before(u.retryAfter) {
		return
	}
	identity := release.Version + "/" + artifact.SHA256
	if u.staged == identity {
		u.status = "waiting_idle"
		u.awaitIdle.Store(true)
		if restartWhenIdle() {
			u.awaitIdle.Store(false)
		}
		return
	}
	u.status = "downloading"
	u.downloads.Add(1)
	go func() {
		defer u.downloads.Done()
		err := u.download(ctx, r, artifact)
		if err == nil {
			err = atomicUpdateFile(u.dir, "pending.json", envelope)
			if err == nil {
				if slots, readErr := u.slots(); readErr == nil {
					u.removeUnusedBinaries(slots, artifact.SHA256)
				}
			}
		}
		u.mu.Lock()
		defer u.mu.Unlock()
		if err != nil {
			u.status, u.detail = "download_failed", err.Error()
			u.failed, u.retryAfter = artifact.SHA256, time.Now().Add(5*time.Minute)
			return
		}
		u.staged = identity
		u.status = "waiting_idle"
		u.requestRecheck()
	}()
}

func (u *NodeUpdates) download(ctx context.Context, r *usageReporter, artifact RelayReleaseArtifact) error {
	ctx, cancel := context.WithTimeout(ctx, 5*time.Minute)
	defer cancel()
	target := strings.TrimSuffix(r.url, UsagePath) + UpdateDownloadPath
	request, err := r.signedPost(ctx, target, updateDownloadMACLabel, struct {
		SHA256 string `json:"sha256"`
	}{artifact.SHA256})
	if err != nil {
		return err
	}
	client := &http.Client{Transport: r.client.Transport, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	response, err := client.Do(request)
	if err != nil {
		return errors.New("relay update download failed")
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK || response.ContentLength >= 0 && response.ContentLength != artifact.Size {
		return errors.New("relay update download was not available")
	}
	f, err := os.CreateTemp(u.dir, ".relay-binary-*")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	defer f.Close()
	digest := sha256.New()
	n, err := io.Copy(io.MultiWriter(f, digest), io.LimitReader(response.Body, artifact.Size+1))
	if err != nil || n != artifact.Size || hex.EncodeToString(digest.Sum(nil)) != artifact.SHA256 {
		return errors.New("relay update size or digest mismatch")
	}
	if err = checkRelayELF(f, u.arch); err != nil {
		return err
	}
	if err = f.Chmod(0700); err != nil {
		return err
	}
	if err = f.Sync(); err != nil {
		return err
	}
	if err = f.Close(); err != nil {
		return err
	}
	return installUpdateFile(u.dir, f.Name(), artifact.SHA256+".bin")
}

func checkRelayELF(file *os.File, arch string) error {
	image, err := elf.NewFile(file)
	if err != nil {
		return errors.New("invalid relay ELF")
	}
	defer image.Close()
	if image.Class != elf.ELFCLASS64 || image.Data != elf.ELFDATA2LSB || image.Type != elf.ET_EXEC && image.Type != elf.ET_DYN ||
		!(arch == "amd64" && image.Machine == elf.EM_X86_64 || arch == "arm64" && image.Machine == elf.EM_AARCH64) {
		return fmt.Errorf("relay executable does not match Linux %s", arch)
	}
	return nil
}
