// Release-only tool; the signing seed is supplied by the existing CI secret.
package main

import (
	"crypto/ed25519"
	"crypto/sha256"
	"debug/elf"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"

	"quietdesk/relay"
)

func artifact(path string, maximum int64) (relay.RelayReleaseArtifact, error) {
	var a relay.RelayReleaseArtifact
	f, err := os.Open(path)
	if err != nil {
		return a, err
	}
	defer f.Close()
	h := sha256.New()
	a.Size, err = io.Copy(h, io.LimitReader(f, maximum+1))
	if err != nil || a.Size < 1 || a.Size > maximum {
		return a, errors.New("invalid release artifact size")
	}
	a.SHA256 = hex.EncodeToString(h.Sum(nil))
	return a, nil
}

func sign(version, directory, output string) error {
	if !relay.ValidRelayVersion(version) {
		return errors.New("invalid relay release version")
	}
	r := relay.RelayRelease{Version: version, Artifacts: map[string]relay.RelayReleaseArtifact{}, Images: map[string]relay.RelayReleaseArtifact{}}
	for _, arch := range []string{"amd64", "arm64"} {
		path := filepath.Join(directory, relay.RelayBinaryName(arch))
		bin, err := elf.Open(path)
		if err != nil {
			return err
		}
		correct := bin.Class == elf.ELFCLASS64 && bin.Data == elf.ELFDATA2LSB && bin.Machine == map[string]elf.Machine{"amd64": elf.EM_X86_64, "arm64": elf.EM_AARCH64}[arch]
		bin.Close()
		if !correct {
			return errors.New("relay executable does not match target architecture")
		}
		if r.Artifacts[arch], err = artifact(path, relay.MaxRelayBinaryBytes); err != nil {
			return err
		}
		if r.Images[arch], err = artifact(filepath.Join(directory, relay.RelayImageName(arch)), relay.MaxRelayImageBytes); err != nil {
			return err
		}
	}
	seed, err := base64.StdEncoding.DecodeString(strings.TrimSpace(os.Getenv("QUIETDESK_UPDATE_SIGNING_KEY")))
	if err != nil || len(seed) != ed25519.SeedSize {
		return errors.New("missing or invalid relay release signing key")
	}
	payload, err := json.Marshal(r)
	if err != nil {
		return err
	}
	key := ed25519.NewKeyFromSeed(seed)
	defer clear(key)
	clear(seed)
	body, err := json.Marshal(relay.RelayReleaseEnvelope{Format: 1, KeyID: relay.RelayPublisherID, Payload: payload, Signature: ed25519.Sign(key, append([]byte(relay.RelaySigningPrefix), payload...))})
	if err != nil {
		return err
	}
	if _, err = relay.VerifyRelayRelease(body); err != nil {
		return err
	}
	return os.WriteFile(output, append(body, '\n'), 0644)
}

func run(args []string) error {
	if len(args) == 4 && args[0] == "sign" {
		return sign(args[1], args[2], args[3])
	}
	if len(args) == 2 && args[0] == "verify" {
		f, err := os.Open(args[1])
		if err != nil {
			return err
		}
		defer f.Close()
		body, err := io.ReadAll(io.LimitReader(f, relay.MaxRelayManifestBytes+1))
		if err != nil {
			return err
		}
		release, err := relay.VerifyRelayRelease(body)
		if err != nil {
			return err
		}
		// The latest desktop-only release may carry an earlier relay feed.
		// Emit the verified version so installers fetch one immutable tag.
		_, err = fmt.Println(release.Version)
		return err
	}
	return errors.New("usage: relay-release sign VERSION ARTIFACT-DIRECTORY OUTPUT | verify MANIFEST")
}

func main() {
	if err := run(os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
