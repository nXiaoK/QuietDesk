// The catalog publishes only complete, publisher-signed Linux releases. Its manifest
// is the commit point: an interrupted refresh leaves the previous release available.
package relay

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"maps"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	protocol "quietdesk/relay"
)

const officialReleases = "https://github.com/nXiaoK/QuietDesk/releases"
const catalogInterval = time.Hour

type UpdateCatalogStatus struct {
	Version   string
	CheckedAt int64
	Error     string
	Syncing   bool
}

type catalogRefresh struct {
	finished chan struct{}
	err      error
}

type UpdateCatalog struct {
	dir        string
	client     *http.Client
	verify     func([]byte) (protocol.RelayRelease, error)
	mu         sync.RWMutex
	release    protocol.RelayRelease
	envelope   json.RawMessage
	status     UpdateCatalogStatus
	refreshing *catalogRefresh
	requested  chan struct{}
}

func NewUpdateCatalog(dir string) *UpdateCatalog {
	c := &UpdateCatalog{dir: dir, requested: make(chan struct{}, 1), client: &http.Client{Timeout: 2 * time.Minute, CheckRedirect: officialReleaseRedirect}, verify: protocol.VerifyRelayRelease}
	if err := c.restore(); err != nil {
		c.status.Error = "中继更新缓存校验失败"
	}
	return c
}

func officialReleaseRedirect(req *http.Request, via []*http.Request) error {
	u := req.URL
	if len(via) >= 6 || u.Scheme != "https" || u.User != nil || u.Port() != "" {
		return errors.New("invalid release redirect")
	}
	switch strings.ToLower(u.Hostname()) {
	case "github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com":
		return nil
	}
	return errors.New("invalid release destination")
}

func (c *UpdateCatalog) blob(digest string) string { return filepath.Join(c.dir, digest+".bin") }

func releaseFiles(release protocol.RelayRelease) map[string]protocol.RelayReleaseArtifact {
	files := make(map[string]protocol.RelayReleaseArtifact, 4)
	for arch, asset := range release.Artifacts {
		files[protocol.RelayBinaryName(arch)] = asset
	}
	for arch, asset := range release.Images {
		files[protocol.RelayImageName(arch)] = asset
	}
	return files
}

func (c *UpdateCatalog) restore() error {
	f, err := os.Open(filepath.Join(c.dir, protocol.RelayReleaseFilename))
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	defer f.Close()
	raw, err := io.ReadAll(io.LimitReader(f, protocol.MaxRelayManifestBytes+1))
	if err != nil {
		return err
	}
	release, err := c.verify(raw)
	if err != nil {
		return err
	}
	// Keep the signed version floor even when a blob needs to be restored from upstream.
	c.release = release
	if err := c.verifyFiles(release); err != nil {
		return err
	}
	c.envelope, c.status.Version = raw, release.Version
	if info, err := f.Stat(); err == nil {
		c.status.CheckedAt = info.ModTime().Unix()
	}
	return nil
}

func (c *UpdateCatalog) verifyFiles(release protocol.RelayRelease) error {
	for _, asset := range releaseFiles(release) {
		data, err := os.Open(c.blob(asset.SHA256))
		if err != nil {
			return err
		}
		err = copyAsset(io.Discard, data, asset)
		data.Close()
		if err != nil {
			return err
		}
	}
	return nil
}

func copyAsset(dst io.Writer, src io.Reader, asset protocol.RelayReleaseArtifact) error {
	h := sha256.New()
	n, err := io.Copy(io.MultiWriter(dst, h), io.LimitReader(src, asset.Size+1))
	if err != nil {
		return err
	}
	if n != asset.Size || hex.EncodeToString(h.Sum(nil)) != asset.SHA256 {
		return errors.New("中继程序的大小或 SHA-256 校验失败")
	}
	return nil
}

func (c *UpdateCatalog) Snapshot() UpdateCatalogStatus {
	c.mu.RLock()
	defer c.mu.RUnlock()
	snapshot := c.status
	snapshot.Syncing = c.refreshing != nil || len(c.requested) != 0
	return snapshot
}

// RequestRefresh wakes the lifecycle-owned worker; closing the browser does not cancel the download.
func (c *UpdateCatalog) RequestRefresh() {
	c.mu.RLock()
	defer c.mu.RUnlock()
	if c.refreshing != nil {
		return
	}
	select {
	case c.requested <- struct{}{}:
	default:
	}
}

func (c *UpdateCatalog) Run(ctx context.Context) {
	ticker := time.NewTicker(catalogInterval)
	defer ticker.Stop()
	for {
		_ = c.Refresh(ctx)
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		case <-c.requested:
		}
	}
}

func (c *UpdateCatalog) Refresh(ctx context.Context) error {
	c.mu.Lock()
	if running := c.refreshing; running != nil {
		c.mu.Unlock()
		select {
		case <-running.finished:
			return running.err
		case <-ctx.Done():
			return ctx.Err()
		}
	}
	job := &catalogRefresh{finished: make(chan struct{})}
	c.refreshing = job
	c.mu.Unlock()
	err := c.sync(ctx)
	c.mu.Lock()
	c.status.CheckedAt = time.Now().Unix()
	c.status.Error = ""
	if err != nil {
		c.status.Error = err.Error()
	}
	job.err = err
	c.refreshing = nil
	close(job.finished)
	c.mu.Unlock()
	return err
}

func (c *UpdateCatalog) get(ctx context.Context, endpoint string) (*http.Response, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Accept-Encoding", "identity")
	res, err := c.client.Do(req)
	if err != nil {
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		return nil, errors.New("无法连接官方中继发布源")
	}
	if res.StatusCode != http.StatusOK {
		res.Body.Close()
		return nil, fmt.Errorf("官方中继发布源返回 HTTP %d", res.StatusCode)
	}
	return res, nil
}

func (c *UpdateCatalog) sync(ctx context.Context) error {
	res, err := c.get(ctx, officialReleases+"/latest/download/"+protocol.RelayReleaseFilename)
	if err != nil {
		return err
	}
	raw, err := io.ReadAll(io.LimitReader(res.Body, protocol.MaxRelayManifestBytes+1))
	res.Body.Close()
	if err != nil {
		return errors.New("读取中继发布清单失败")
	}
	release, err := c.verify(raw)
	if err != nil {
		return errors.New("官方中继发布清单的签名或格式无效")
	}
	c.mu.RLock()
	current := c.release
	c.mu.RUnlock()
	if current.Version == release.Version {
		if !maps.Equal(current.Artifacts, release.Artifacts) || !maps.Equal(current.Images, release.Images) {
			return errors.New("同版本中继程序的发行摘要发生变化")
		}
		if err := c.verifyFiles(current); err == nil {
			c.mu.Lock()
			c.envelope, c.status.Version = raw, release.Version
			c.mu.Unlock()
			return nil
		}
		// A verified manifest can repair the same version after disk damage.
		// Stop serving the damaged set even if the publisher is now unreachable.
		c.mu.Lock()
		c.envelope, c.status.Version = nil, ""
		c.mu.Unlock()
	} else if current.Version != "" && !protocol.IsNewerRelayVersion(release.Version, current.Version) {
		return errors.New("中继发布清单的版本早于已缓存版本")
	}
	if err := os.MkdirAll(c.dir, 0700); err != nil {
		return errors.New("无法创建中继更新缓存")
	}
	stage, err := os.MkdirTemp(c.dir, ".sync-")
	if err != nil {
		return errors.New("无法创建中继更新暂存目录")
	}
	defer os.RemoveAll(stage)
	files := releaseFiles(release)
	for name, asset := range files {
		source := officialReleases + "/download/v" + url.PathEscape(release.Version) + "/" + name
		response, err := c.get(ctx, source)
		if err != nil {
			return err
		}
		err = writeSyncedFile(filepath.Join(stage, name), func(f *os.File) error {
			return copyAsset(f, response.Body, asset)
		})
		response.Body.Close()
		if err != nil {
			return fmt.Errorf("无法缓存或校验中继发布文件 %s", name)
		}
	}
	marker := filepath.Join(stage, protocol.RelayReleaseFilename)
	if err := writeSyncedFile(marker, func(f *os.File) error {
		_, err := f.Write(raw)
		return err
	}); err != nil {
		return errors.New("无法缓存中继发布清单")
	}
	directory, err := os.Open(c.dir)
	if err != nil {
		return errors.New("无法打开中继缓存目录")
	}
	defer directory.Close()
	c.mu.Lock()
	defer c.mu.Unlock()
	live := make(map[string]bool, len(files))
	for name, asset := range files {
		live[asset.SHA256+".bin"] = true
		if err := os.Rename(filepath.Join(stage, name), c.blob(asset.SHA256)); err != nil {
			return errors.New("无法写入中继程序缓存")
		}
	}
	// Make every digest-addressed blob durable before replacing the old manifest.
	if err := directory.Sync(); err != nil {
		return errors.New("无法持久保存中继缓存文件")
	}
	if err := os.Rename(marker, filepath.Join(c.dir, protocol.RelayReleaseFilename)); err != nil {
		return errors.New("无法发布中继程序缓存")
	}
	// If this fails, keep the previous in-memory release and all of its blobs for retry.
	if err := directory.Sync(); err != nil {
		return errors.New("无法持久保存中继发布清单")
	}
	c.release, c.envelope, c.status.Version = release, raw, release.Version
	// Keep only the current signed blobs. Existing response streams hold an open descriptor.
	entries, _ := os.ReadDir(c.dir)
	for _, entry := range entries {
		name := entry.Name()
		if len(name) == 64+len(".bin") && strings.HasSuffix(name, ".bin") && !live[name] {
			_ = os.Remove(filepath.Join(c.dir, name))
		}
	}
	return nil
}

func writeSyncedFile(path string, write func(*os.File) error) error {
	f, err := os.OpenFile(path, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if err != nil {
		return err
	}
	err = write(f)
	if err == nil {
		err = f.Sync()
	}
	closeErr := f.Close()
	if err != nil {
		return err
	}
	return closeErr
}

// OpenBootstrap returns the verified standalone program and its release version.
func (c *UpdateCatalog) OpenBootstrap(arch string) (file *os.File, size int64, version string, err error) {
	c.mu.RLock()
	defer c.mu.RUnlock()
	asset, ok := c.release.Artifacts[arch]
	return c.openAsset(asset, ok, c.release.Version)
}

// OpenBootstrapImage returns the Docker archive and the digest to verify before docker load.
func (c *UpdateCatalog) OpenBootstrapImage(arch string) (file *os.File, size int64, digest string, err error) {
	c.mu.RLock()
	defer c.mu.RUnlock()
	asset, ok := c.release.Images[arch]
	return c.openAsset(asset, ok, asset.SHA256)
}

func (c *UpdateCatalog) openAsset(asset protocol.RelayReleaseArtifact, ok bool, metadata string) (*os.File, int64, string, error) {
	if !ok || len(c.envelope) == 0 {
		return nil, 0, "", os.ErrNotExist
	}
	f, err := os.Open(c.blob(asset.SHA256))
	return f, asset.Size, metadata, err
}

// eligibleArtifact must be called under c.mu. Offers and downloads enforce the same node state.
func (c *UpdateCatalog) eligibleArtifact(beat Beat) (protocol.RelayReleaseArtifact, bool) {
	arch, linux := strings.CutPrefix(beat.Platform, "linux-")
	asset, ok := c.release.Artifacts[arch]
	return asset, len(c.envelope) != 0 && linux && ok && beat.ManagedUpdate && !beat.Draining && protocol.IsNewerRelayVersion(c.release.Version, beat.RelayVersion)
}

func (c *UpdateCatalog) offer(beat Beat) json.RawMessage {
	c.mu.RLock()
	defer c.mu.RUnlock()
	if _, ok := c.eligibleArtifact(beat); !ok {
		return nil
	}
	return bytes.Clone(c.envelope)
}

func (c *UpdateCatalog) openUpdate(beat Beat, digest string) (*os.File, int64, error) {
	c.mu.RLock()
	defer c.mu.RUnlock()
	asset, ok := c.eligibleArtifact(beat)
	if !ok || asset.SHA256 != digest {
		return nil, 0, errUpdateUnavailable
	}
	f, err := os.Open(c.blob(digest))
	return f, asset.Size, err
}
