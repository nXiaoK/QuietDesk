package relay

import (
	"bytes"
	"crypto/ed25519"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"strings"
)

const (
	RelayReleaseFilename  = "QuietDesk-relay-update.json"
	RelaySigningPrefix    = "QuietDesk-relay-update-v1\n"
	MaxRelayBinaryBytes   = 64 << 20
	MaxRelayImageBytes    = 128 << 20
	MaxRelayManifestBytes = 16 << 10
	// The same release publisher configured in Resources/update-feed.json.
	RelayPublisherID  = "2026-10"
	relayPublisherKey = "ueDroPJcWmJL/PsEUaPEuesYwELXupcR96O7E2wgq/A="
)

type RelayReleaseArtifact struct {
	Size   int64  `json:"size"`
	SHA256 string `json:"sha256"`
}

type RelayRelease struct {
	Version   string                          `json:"version"`
	Artifacts map[string]RelayReleaseArtifact `json:"artifacts"`
	Images    map[string]RelayReleaseArtifact `json:"images"`
}

type RelayReleaseEnvelope struct {
	Format    int    `json:"format"`
	KeyID     string `json:"keyID"`
	Payload   []byte `json:"payload"`
	Signature []byte `json:"signature"`
}

func RelayBinaryName(arch string) string { return "quietdesk-relay-linux-" + arch }
func RelayImageName(arch string) string  { return "quietdesk-relay-image-linux-" + arch + ".tar.gz" }

func ValidRelayVersion(value string) bool {
	if len(value) > 64 {
		return false
	}
	parts := strings.Split(value, ".")
	if len(parts) != 3 {
		return false
	}
	for _, part := range parts {
		if part == "" || (len(part) > 1 && part[0] == '0') {
			return false
		}
		for _, c := range part {
			if c < '0' || c > '9' {
				return false
			}
		}
	}
	return true
}

func IsNewerRelayVersion(candidate, current string) bool {
	if !ValidRelayVersion(candidate) || !ValidRelayVersion(current) {
		return false
	}
	left, right := strings.Split(candidate, "."), strings.Split(current, ".")
	for i, part := range left {
		if len(part) != len(right[i]) {
			return len(part) > len(right[i])
		}
		if part != right[i] {
			return part > right[i]
		}
	}
	return false
}

func VerifyRelayRelease(data []byte) (RelayRelease, error) {
	public, err := base64.StdEncoding.DecodeString(relayPublisherKey)
	if err != nil {
		return RelayRelease{}, err
	}
	return VerifyRelayReleaseWithKey(data, RelayPublisherID, public)
}

// VerifyRelayReleaseWithKey allows a release fixture to use its own publisher.
func VerifyRelayReleaseWithKey(data []byte, keyID string, public ed25519.PublicKey) (RelayRelease, error) {
	var envelope RelayReleaseEnvelope
	var release RelayRelease
	if len(data) > MaxRelayManifestBytes || json.Unmarshal(data, &envelope) != nil || envelope.Format != 1 ||
		envelope.KeyID != keyID || len(public) != ed25519.PublicKeySize || !ed25519.Verify(public, append([]byte(RelaySigningPrefix), envelope.Payload...), envelope.Signature) {
		return release, errors.New("invalid relay release signature")
	}
	decoder := json.NewDecoder(bytes.NewReader(envelope.Payload))
	decoder.DisallowUnknownFields()
	if !json.Valid(envelope.Payload) || decoder.Decode(&release) != nil || !ValidRelayVersion(release.Version) ||
		!validReleaseArtifacts(release.Artifacts, MaxRelayBinaryBytes) || !validReleaseArtifacts(release.Images, MaxRelayImageBytes) {
		return RelayRelease{}, errors.New("invalid relay release manifest")
	}
	return release, nil
}

func validReleaseArtifacts(assets map[string]RelayReleaseArtifact, maximum int64) bool {
	if len(assets) != 2 {
		return false
	}
	for _, arch := range []string{"amd64", "arm64"} {
		a := assets[arch]
		if a.Size <= 0 || a.Size > maximum || len(a.SHA256) != 64 || strings.ToLower(a.SHA256) != a.SHA256 {
			return false
		}
		if _, err := hex.DecodeString(a.SHA256); err != nil {
			return false
		}
	}
	return true
}
