package relay

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"syscall"
	"time"
)

const UpdateWorkerEnv = "QUIETDESK_RELAY_UPDATE_WORKER"
const UpdateRestartExit = 75

// Supervise keeps the installed executable as a recovery image. Only the child opens the relay ports.
func (u *NodeUpdates) Supervise(ctx context.Context, executable string, args []string) error {
	lock, err := lockUpdateDirectory(u.dir)
	if err != nil {
		return err
	}
	defer lock.Close()
	state, err := u.slots()
	if err != nil {
		fmt.Fprintln(os.Stderr, "Relay update journal unavailable; starting the installed relay")
		state = installedSlots{}
	} else {
		u.removeUnusedBinaries(state, "")
	}
	var trial json.RawMessage
	floor := u.version
	for ctx.Err() == nil {
		selected := state.Current
		if trial != nil {
			selected = trial
		}
		image, err := u.launchImage(executable, selected, floor)
		if err == nil && len(selected) > 0 && image.path == executable {
			if trial != nil {
				// Only a version newer than the currently running child may replace it.
				trial, floor = nil, u.version
				continue
			}
			// An administrator upgraded the base image past the saved slot.
			state.Current, state.Previous = nil, nil
			if err := u.saveSlots(state); err != nil {
				return err
			}
			selected = nil
		}
		if err == nil {
			var restart bool
			restart, err = runRelayWorker(ctx, image.path, args, image.version, func() error {
				if trial == nil {
					return nil
				}
				updated := state
				updated.Previous, updated.Current = state.Current, trial
				updated.Failed, updated.RetryAfter = "", time.Time{}
				if saveErr := u.saveSlots(updated); saveErr != nil {
					return saveErr
				}
				state = updated
				trial = nil
				u.removeUnusedBinaries(state, "")
				return nil
			})
			if ctx.Err() != nil {
				return nil
			}
			if err == nil && !restart {
				// Only stopping the supervisor itself is a deliberate shutdown.
				err = errors.New("relay worker stopped without an update request")
			}
			if restart {
				pending, readErr := ReadPrivateFile(filepath.Join(u.dir, "pending.json"), MaxRelayManifestBytes)
				if readErr == nil {
					trial, floor = pending, image.version
					continue
				}
				// A lost or damaged pending file leaves the previous slot in service.
				trial, floor = nil, u.version
				continue
			}
		}
		if len(selected) == 0 {
			return err
		}
		fmt.Fprintln(os.Stderr, "Relay update failed; restoring previous executable:", err)
		state.Failed, state.RetryAfter = image.digest, time.Now().Add(time.Hour)
		if trial == nil {
			state.Current, state.Previous = state.Previous, nil
		}
		trial, floor = nil, u.version
		if err = u.saveSlots(state); err != nil {
			fmt.Fprintln(os.Stderr, "Relay update rollback could not be recorded:", err)
		}
	}
	return nil
}

type relayExecutable struct{ path, version, digest string }

func (u *NodeUpdates) launchImage(base string, envelope json.RawMessage, floor string) (relayExecutable, error) {
	image := relayExecutable{path: base, version: u.version}
	if len(envelope) == 0 {
		return image, nil
	}
	release, err := u.verify(envelope)
	if err != nil {
		return image, err
	}
	if !IsNewerRelayVersion(release.Version, floor) {
		return image, nil
	}
	asset := release.Artifacts[u.arch]
	image = relayExecutable{path: filepath.Join(u.dir, asset.SHA256+".bin"), version: release.Version, digest: asset.SHA256}
	return image, verifyInstalled(image.path, asset)
}

func verifyInstalled(path string, artifact RelayReleaseArtifact) error {
	info, err := os.Lstat(path)
	if err != nil || !info.Mode().IsRegular() || info.Mode().Perm() != 0700 || info.Size() != artifact.Size {
		return errors.New("installed relay binary is missing or has changed")
	}
	file, err := os.Open(path)
	if err != nil {
		return err
	}
	defer file.Close()
	digest := sha256.New()
	count, err := io.Copy(digest, io.LimitReader(file, artifact.Size+1))
	if err != nil || count != artifact.Size || hex.EncodeToString(digest.Sum(nil)) != artifact.SHA256 {
		return errors.New("installed relay binary failed its release checksum")
	}
	return nil
}

func (u *NodeUpdates) removeUnusedBinaries(state installedSlots, pending string) {
	keep := make(map[string]bool)
	if pending != "" {
		keep[pending+".bin"] = true
	}
	for _, slot := range []json.RawMessage{state.Current, state.Previous} {
		if release, err := u.verify(slot); err == nil {
			keep[release.Artifacts[u.arch].SHA256+".bin"] = true
		}
	}
	entries, _ := os.ReadDir(u.dir)
	for _, entry := range entries {
		name := entry.Name()
		if strings.HasPrefix(name, ".relay-binary-") || strings.HasPrefix(name, ".relay-state-") {
			_ = os.Remove(filepath.Join(u.dir, name))
			continue
		}
		if !keep[name] && len(name) == 68 && strings.HasSuffix(name, ".bin") {
			if _, err := hex.DecodeString(name[:64]); err == nil {
				_ = os.Remove(filepath.Join(u.dir, name))
			}
		}
	}
}

func runRelayWorker(ctx context.Context, executable string, args []string, version string, accept func() error) (bool, error) {
	read, write, err := os.Pipe()
	if err != nil {
		return false, err
	}
	defer read.Close()
	cmd := exec.Command(executable, args...)
	cmd.Stdin, cmd.Stdout, cmd.Stderr = os.Stdin, os.Stdout, os.Stderr
	cmd.Env = append(os.Environ(), UpdateWorkerEnv+"=1")
	cmd.ExtraFiles = []*os.File{write}
	if runtime.GOOS == "linux" {
		// Linux delivers PDEATHSIG when the creating thread exits. Keep that thread
		// alive until this child is reaped, including while waiting for readiness.
		runtime.LockOSThread()
		defer runtime.UnlockOSThread()
	}
	configureUpdateWorker(cmd)
	err = cmd.Start()
	write.Close()
	if err != nil {
		return false, err
	}
	wait := make(chan error, 1)
	go func() { wait <- cmd.Wait() }()
	ready := make(chan string, 1)
	go func() {
		message, _ := io.ReadAll(io.LimitReader(read, 96))
		ready <- string(message)
	}()
	stop := func() {
		_ = cmd.Process.Signal(syscall.SIGTERM)
		select {
		case <-wait:
		case <-time.After(10 * time.Second):
			_ = cmd.Process.Kill()
			<-wait
		}
	}
	timeout := time.NewTimer(30 * time.Second)
	defer timeout.Stop()
	for {
		select {
		case <-ctx.Done():
			stop()
			return false, nil
		case <-timeout.C:
			stop()
			return false, errors.New("relay startup timed out")
		case got := <-ready:
			if got != version+"\n" {
				stop()
				return false, errors.New("relay did not report the signed release version on startup")
			}
			if err := accept(); err != nil {
				stop()
				return false, err
			}
			ready = nil
			timeout.Stop()
		case err := <-wait:
			if ready != nil {
				return false, errors.New("relay exited before its listeners were ready")
			}
			var exit *exec.ExitError
			if errors.As(err, &exit) && exit.ExitCode() == UpdateRestartExit {
				return true, nil
			}
			return false, err
		}
	}
}

func ReportUpdateWorkerReady() error {
	file := os.NewFile(3, "relay-readiness")
	if file == nil {
		return errors.New("missing relay supervisor pipe")
	}
	defer file.Close()
	_, err := fmt.Fprintln(file, NormalizedServerVersion())
	return err
}
