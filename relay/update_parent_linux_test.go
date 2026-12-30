//go:build linux

package relay

import (
	"os"
	"os/exec"
	ossignal "os/signal"
	"path/filepath"
	"syscall"
	"testing"
	"time"
)

func TestUpdateSupervisorParentDeath(t *testing.T) {
	const fixture = "QD_RELAY_PARENT_DEATH_FIXTURE"
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	if dir := os.Getenv(fixture); dir != "" {
		if os.Getenv(UpdateWorkerEnv) == "1" {
			exit := make(chan os.Signal, 1)
			ossignal.Notify(exit, syscall.SIGTERM)
			defer ossignal.Stop(exit)
			if err := ReportUpdateWorkerReady(); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(filepath.Join(dir, "worker-ready"), nil, 0600); err != nil {
				t.Fatal(err)
			}
			select {
			case <-exit:
				if err := os.WriteFile(filepath.Join(dir, "parent-death-signal"), nil, 0600); err != nil {
					t.Fatal(err)
				}
			case <-time.After(10 * time.Second): // Always retire this fixture, even if parent monitoring regresses.
				t.Fatal("supervisor disappeared without releasing its worker")
			}
			return
		}
		u, err := OpenNodeUpdates(dir)
		if err != nil {
			t.Fatal(err)
		}
		if err := u.Supervise(t.Context(), exe, []string{"-test.run=^TestUpdateSupervisorParentDeath$"}); err != nil {
			t.Fatal(err)
		}
		return
	}
	dir := t.TempDir()
	if err := os.Chmod(dir, 0700); err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command(exe, "-test.run=^TestUpdateSupervisorParentDeath$")
	cmd.Env = append(os.Environ(), fixture+"="+dir)
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() {
		if cmd.ProcessState == nil {
			_ = cmd.Process.Kill()
			_ = cmd.Wait()
		}
	}()
	waitFor := func(name string) {
		t.Helper()
		for deadline := time.Now().Add(6 * time.Second); time.Now().Before(deadline); {
			if _, err := os.Stat(filepath.Join(dir, name)); err == nil {
				return
			}
			time.Sleep(10 * time.Millisecond)
		}
		t.Fatalf("missing fixture signal: %s", name)
	}
	waitFor("worker-ready")
	if err := cmd.Process.Kill(); err != nil {
		t.Fatal(err)
	}
	_ = cmd.Wait()
	waitFor("parent-death-signal")
}
