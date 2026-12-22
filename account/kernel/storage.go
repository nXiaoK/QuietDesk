package kernel

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"time"

	"quietdesk/account/wire"
)

const (
	stateName    = "kernel.state"
	stateVersion = 1
	stateAAD     = "QuietDesk kernel state v1"
	maxStateSize = 8 * 1024 * 1024
)

var errCorruptState = errors.New("invalid encrypted account state")

type lockedEntropy struct {
	mu sync.Mutex
	r  io.Reader
}

func (r *lockedEntropy) Read(buffer []byte) (int, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	return io.ReadFull(r.r, buffer)
}

type identity struct {
	UUID string `json:"uuid"`
	Seed []byte `json:"seed"`
}

func newIdentity(random io.Reader) (identity, error) {
	var entropy [16 + ed25519.SeedSize]byte
	if _, err := io.ReadFull(random, entropy[:]); err != nil {
		return identity{}, err
	}
	defer clear(entropy[:])
	entropy[6] = (entropy[6] & 0x0f) | 0x40
	entropy[8] = (entropy[8] & 0x3f) | 0x80
	id := hex.EncodeToString(entropy[:16])
	return identity{UUID: strings.Join([]string{id[:8], id[8:12], id[12:16], id[16:20], id[20:]}, "-"),
		Seed: append([]byte(nil), entropy[16:]...)}, nil
}

func (id identity) privateKey() ed25519.PrivateKey {
	return ed25519.NewKeyFromSeed(id.Seed)
}

func (id identity) register(metadata DeviceMetadata) wire.DeviceRegistration {
	key := id.privateKey()
	defer clear(key)
	return wire.DeviceRegistration{UUID: id.UUID, Name: metadata.Name, Platform: metadata.Platform,
		Model: metadata.Model, AppVersion: metadata.AppVersion, OSVersion: metadata.OSVersion,
		SignPub: wire.EncodeB64U(key.Public().(ed25519.PublicKey)), Caps: metadata.Caps}
}

type diskState struct {
	// Kept out of Settings, which is retained across logout and account changes.
	TelemetryRevision string `json:"telemetryRevision,omitempty"`

	ConnectionReportRevision string                    `json:"connectionReportRevision,omitempty"`
	PendingReports           []pendingConnectionReport `json:"pendingConnectionReports,omitempty"`

	Identity               identity                  `json:"identity"`
	ServerURL              string                    `json:"serverURL"`
	Fingerprint            string                    `json:"fingerprint,omitempty"`
	Info                   wire.ServerInfo           `json:"serverInfo"`
	ClockOffset            time.Duration             `json:"clockOffset"`
	Account                *wire.AccountSummary      `json:"account,omitempty"`
	Device                 wire.DeviceSummary        `json:"device"`
	Certificate            string                    `json:"certificate,omitempty"`
	CertIssuedAt           int64                     `json:"certIssuedAt,omitempty"`
	Suspended              bool                      `json:"suspended,omitempty"`
	CertExp                int64                     `json:"certExp,omitempty"`
	Directory              wire.DirectoryResponse    `json:"directory"`
	Cursor                 *int64                    `json:"cursor,omitempty"`
	Settings               Settings                  `json:"settings"`
	IDConnect              *idState                  `json:"idConnect,omitempty"`
	Revocations            map[string]int64          `json:"revocations,omitempty"`
	LastRevocationSeq      int64                     `json:"lastRevocationSeq,omitempty"`
	Lines                  []wire.Line               `json:"lines,omitempty"`
	PublicNetworkPolicy    *wire.PublicNetworkPolicy `json:"publicNetworkPolicy,omitempty"`
	PublicNetwork          PublicNetworkPreference   `json:"publicNetwork,omitempty"`
	DisabledPlatformRelays map[string]bool           `json:"disabledPlatformRelays,omitempty"`
	DisabledLines          map[string]bool           `json:"disabledLines,omitempty"`
	LineExpiryNotified     map[string]int64          `json:"lineExpiryNotified,omitempty"`
	PublicUsage            *publicUsage              `json:"publicUsage,omitempty"`
	LinesCleanupPending    bool                      `json:"linesCleanupPending,omitempty"`
	Notices                []Notice                  `json:"notices,omitempty"`
}

func (s diskState) signedOut() diskState {
	return diskState{Identity: s.Identity, ServerURL: s.ServerURL, Fingerprint: s.Fingerprint,
		Info: s.Info, ClockOffset: s.ClockOffset, Settings: s.Settings, LinesCleanupPending: s.LinesCleanupPending}
}

type stateStore struct {
	dir    string
	cipher cipher.AEAD
	random io.Reader
}

func newStore(options Options, random io.Reader) (*stateStore, error) {
	if !filepath.IsAbs(options.StateDir) || len(options.StorageKey) != 32 {
		return nil, ErrInvalid
	}
	if err := os.MkdirAll(options.StateDir, 0700); err != nil {
		return nil, err
	}
	directory, err := os.Lstat(options.StateDir)
	if err != nil {
		return nil, err
	}
	if !directory.IsDir() || runtime.GOOS != "windows" && directory.Mode().Perm() != 0700 {
		return nil, Error{"invalid", "账号状态目录须为私有目录"}
	}
	key, err := aes.NewCipher(options.StorageKey)
	if err != nil {
		return nil, err
	}
	gcm, err := cipher.NewGCM(key)
	if err != nil {
		return nil, err
	}
	return &stateStore{dir: options.StateDir, cipher: gcm, random: random}, nil
}

func (s *stateStore) path() string { return filepath.Join(s.dir, stateName) }

func (s *stateStore) load() (diskState, error) {
	info, err := os.Lstat(s.path())
	if err != nil {
		return diskState{}, err
	}
	if !info.Mode().IsRegular() {
		return diskState{}, errCorruptState
	}
	file, err := os.Open(s.path())
	if err != nil {
		return diskState{}, err
	}
	defer file.Close()
	data, err := io.ReadAll(io.LimitReader(file, maxStateSize+1))
	if err != nil {
		return diskState{}, err
	}
	nonceEnd := 1 + s.cipher.NonceSize()
	if len(data) > maxStateSize || len(data) < nonceEnd+s.cipher.Overhead() || data[0] != stateVersion {
		return diskState{}, errCorruptState
	}
	plaintext, err := s.cipher.Open(nil, data[1:nonceEnd], data[nonceEnd:], []byte(stateAAD))
	if err != nil {
		return diskState{}, errCorruptState
	}
	defer clear(plaintext)
	var state diskState
	if json.Unmarshal(plaintext, &state) != nil || len(state.Identity.Seed) != ed25519.SeedSize ||
		!wire.ValidDeviceUUID(state.Identity.UUID) || !validStoredIDSecurity(state) {
		return diskState{}, errCorruptState
	}
	return state, nil
}

func (s *stateStore) save(state diskState) error {
	plaintext, err := json.Marshal(state)
	if err != nil {
		return err
	}
	defer clear(plaintext)
	var nonce [12]byte
	if _, err := io.ReadFull(s.random, nonce[:]); err != nil {
		return err
	}
	data := s.cipher.Seal(append([]byte{stateVersion}, nonce[:]...), nonce[:], plaintext, []byte(stateAAD))
	if len(data) > maxStateSize {
		return errors.New("account state exceeds its size limit")
	}
	file, err := os.CreateTemp(s.dir, ".kernel-state-*")
	if err != nil {
		return err
	}
	name := file.Name()
	defer os.Remove(name)
	_, writeErr := file.Write(data)
	if writeErr == nil {
		writeErr = file.Sync()
	}
	closeErr := file.Close()
	if writeErr != nil {
		return writeErr
	}
	if closeErr != nil {
		return closeErr
	}
	return replaceFile(name, s.path())
}

func (s *stateStore) preserveCorruption(now time.Time) error {
	target := s.path() + ".corrupt-" + now.UTC().Format("20060102T150405.000000000Z")
	for number := 1; ; number++ {
		_, err := os.Lstat(target)
		if errors.Is(err, os.ErrNotExist) {
			return os.Rename(s.path(), target)
		}
		if err != nil {
			return err
		}
		target = fmt.Sprintf("%s.corrupt-%s-%d", s.path(), now.UTC().Format("20060102T150405.000000000Z"), number)
	}
}

func entropy(reader io.Reader) *lockedEntropy {
	if reader == nil {
		reader = rand.Reader
	}
	return &lockedEntropy{r: reader}
}
