package e2e

import (
	"bufio"
	"context"
	"encoding/json"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"

	"quietdesk/account/kernel"
	"quietdesk/account/wire"
	"quietdesk/server/internal/accounts"
	"quietdesk/server/internal/config"
)

func TestTemporaryAssistMobileViewer(t *testing.T) {
	viewerPath := os.Getenv("QUIETDESK_ASSIST_MOBILE_VIEWER")
	hostPath := os.Getenv("QUIETDESK_ASSIST_TEST_HOST")
	if viewerPath == "" || hostPath == "" {
		t.Skip("mobile assistance subprocess fixtures")
	}

	var stall atomic.Bool
	resume := make(chan struct{})
	f, pin := pinnedAccountFixture(t, func(next http.Handler) http.Handler {
		return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path == wire.APIPrefix+wire.AssistDevicePath && stall.Load() {
				select {
				case <-r.Context().Done():
				case <-resume:
					w.WriteHeader(http.StatusServiceUnavailable)
				}
				return
			}
			next.ServeHTTP(w, r)
		})
	})
	if err := config.Update(t.Context(), f.db, func(s *config.Settings) error {
		s.TemporaryAssist = true
		return nil
	}); err != nil {
		t.Fatal(err)
	}
	relay, _ := accountIDRelay(t, f)
	const user = "mobile-assist-fixture"
	if _, err := f.service.Accounts.CreateAdmin(t.Context(), accounts.NewAccount{Username: user, Password: password}); err != nil {
		t.Fatal(err)
	}
	modes := []string{"denial", "timeout", "logout", "viewing", "lease"}
	if os.Getenv("QUIETDESK_ASSIST_ANDROID_UI") == "1" {
		modes = []string{"denial", "viewing", "background"}
	}
	for _, mode := range modes {
		t.Run(mode, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(t.Context(), 150*time.Second)
			defer cancel()
			guestKernel := openKernel(t, "", "Mobile assistance guest fixture")
			if _, err := guestKernel.SetServer(ctx, f.url, pin); err != nil {
				t.Fatal(err)
			}
			guest, err := guestKernel.NewAssistGuest()
			if err != nil {
				t.Fatal(err)
			}
			defer guest.Close()
			viewer, viewerIn, viewerOut := startMobileAssistProcess(t, ctx, viewerPath, filepath.Join(t.TempDir(), "account"))
			config := map[string]string{"url": f.url, "pin": pin, "user": user, "password": password, "mode": mode, "relay": relay}
			var invite string
			createFromViewer := mode == "viewing" || mode == "lease" || mode == "background"
			if !createFromViewer {
				create, err := kernel.NewAssistInvitation()
				if err != nil {
					t.Fatal(err)
				}
				if _, err := guest.Request(ctx, create); err != nil {
					t.Fatal(err)
				}
				config["code"], invite = create.Code, create.Invite
			}
			if err := viewerIn.Encode(config); err != nil {
				t.Fatal(err)
			}
			if createFromViewer {
				created := readMobileAssistEvent(t, viewerOut)
				claim, err := guest.Request(ctx, wire.AssistRequest{Action: wire.AssistClaim, Code: created})
				if err != nil {
					t.Fatal(err)
				}
				invite = claim.Invite
			}
			assertMobileAssistEvent(t, viewerOut, "waiting")
			if mode == "timeout" {
				if _, err := f.db.ExecContext(ctx, "UPDATE assist_invites SET expires_at=? WHERE id=?", time.Now().Add(-time.Second).Unix(), invite); err != nil {
					t.Fatal(err)
				}
				assertMobileAssistEvent(t, viewerOut, "timeout")
				if err := viewer.Wait(); err != nil {
					t.Fatal(err)
				}
				return
			}
			if mode == "logout" {
				assertMobileAssistEvent(t, viewerOut, "logout")
				if err := viewer.Wait(); err != nil {
					t.Fatal(err)
				}
				return
			}
			decision := wire.AssistView
			if mode == "denial" {
				decision = wire.AssistDeny
			}
			if _, err := guest.Request(ctx, wire.AssistRequest{Action: wire.AssistDecide, Invite: invite, Decision: decision}); err != nil {
				t.Fatal(err)
			}
			if mode == "denial" {
				assertMobileAssistEvent(t, viewerOut, "denial")
				if err := viewer.Wait(); err != nil {
					t.Fatal(err)
				}
				return
			}
			route, err := guest.Request(ctx, wire.AssistRequest{Action: wire.AssistHandoff, Invite: invite})
			if err != nil || route.Handoff == nil {
				t.Fatal("native host route missing")
			}
			if mode == "background" {
				// Let the Android viewer see an offline relay target before the
				// guest registers. It must survive startup and still close on Home.
				time.Sleep(4 * time.Second)
			}
			host, hostIn, hostOut := startMobileAssistProcess(t, ctx, hostPath, "assistance-fixture")
			if err := hostIn.Encode(route.Handoff); err != nil {
				t.Fatal(err)
			}
			assertMobileAssistEvent(t, hostOut, "ready")
			assertMobileAssistEvent(t, viewerOut, "viewing")
			if mode == "background" {
				assertMobileAssistEvent(t, viewerOut, "background")
				waitIDCondition(t, "backgrounded viewer closes the invitation", func() bool {
					reply, err := guest.Request(ctx, wire.AssistRequest{Action: wire.AssistStatus, Invite: invite})
					return err == nil && !reply.State.Live() && reply.Handoff == nil
				})
				if err := viewer.Wait(); err != nil {
					t.Fatal(err)
				}
				if err := host.Wait(); err != nil {
					t.Fatal(err)
				}
				return
			}
			expectNoMobileAssistEvent(t, hostOut)
			if _, err := guest.Request(ctx, wire.AssistRequest{Action: wire.AssistConnected, Invite: invite}); err != nil {
				t.Fatal(err)
			}
			if mode == "lease" {
				if err := hostIn.Encode("extend"); err != nil {
					t.Fatal(err)
				}
				assertMobileAssistEvent(t, hostOut, "extended")
				stall.Store(true)
				defer func() {
					stall.Store(false)
					close(resume)
				}()
				assertMobileAssistEvent(t, viewerOut, "lease")
				if err := viewer.Wait(); err != nil {
					t.Fatal(err)
				}
				if err := host.Wait(); err != nil {
					t.Fatal(err)
				}
				return
			}
			if err := hostIn.Encode("control"); err != nil {
				t.Fatal(err)
			}
			assertMobileAssistEvent(t, viewerOut, "control")
			assertMobileAssistEvent(t, hostOut, "input")
			// A key down and its release are emitted independently.
			assertMobileAssistEvent(t, hostOut, "input")
			if err := hostIn.Encode("withdraw"); err != nil {
				t.Fatal(err)
			}
			assertMobileAssistEvent(t, viewerOut, "withdrawn")
			expectNoMobileAssistEvent(t, hostOut)
			if _, err := guest.Request(ctx, wire.AssistRequest{Action: wire.AssistClose, Invite: invite}); err != nil {
				t.Fatal(err)
			}
			assertMobileAssistEvent(t, viewerOut, "ended")
			if err := viewer.Wait(); err != nil {
				t.Fatal(err)
			}
			_ = hostIn.Encode("end")
			if err := host.Wait(); err != nil {
				t.Fatal(err)
			}
		})
	}
}

func startMobileAssistProcess(t *testing.T, ctx context.Context, path string, args ...string) (*exec.Cmd, *json.Encoder, <-chan string) {
	t.Helper()
	cmd := exec.CommandContext(ctx, path, args...)
	stdin, err := cmd.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	cmd.Stderr = os.Stderr
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = stdin.Close(); _ = cmd.Process.Kill() })
	events := make(chan string, 16)
	go func() {
		defer close(events)
		scanner := bufio.NewScanner(stdout)
		for scanner.Scan() {
			var event string
			if json.Unmarshal(scanner.Bytes(), &event) != nil {
				return
			}
			select {
			case events <- event:
			case <-ctx.Done():
				return
			}
		}
	}()
	return cmd, json.NewEncoder(stdin), events
}

func readMobileAssistEvent(t *testing.T, events <-chan string) string {
	t.Helper()
	select {
	case event, ok := <-events:
		if ok {
			return event
		}
		t.Fatal("native mobile assistance fixture exited")
	case <-time.After(100 * time.Second):
		t.Fatal("timed out waiting for native mobile assistance")
	}
	return ""
}

func assertMobileAssistEvent(t *testing.T, events <-chan string, expected string) {
	t.Helper()
	if readMobileAssistEvent(t, events) != expected {
		t.Fatalf("missing native event %q", expected)
	}
}

func expectNoMobileAssistEvent(t *testing.T, events <-chan string) {
	t.Helper()
	select {
	case <-events:
		t.Fatal("guest observed an unexpected event while control was unavailable")
	case <-time.After(300 * time.Millisecond):
	}
}
