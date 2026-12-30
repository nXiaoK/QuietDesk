package kernel

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"quietdesk/account/wire"
)

func TestKernelWaitsForSignedNewDeviceApproval(t *testing.T) {
	for _, outcome := range []string{"approved", "denied", "expired", "canceled"} {
		t.Run(outcome, func(t *testing.T) {
			f := newKernelFixture(t)
			k, _ := f.open(t)
			token := wire.EncodeB64U([]byte("synthetic approval poll token 11"))
			var candidate wire.DeviceRegistration
			var mu sync.Mutex
			var polls atomic.Int32
			f.mu.Lock()
			f.login = func(w http.ResponseWriter, request wire.LoginRequest) bool {
				mu.Lock()
				candidate = request.Device
				mu.Unlock()
				jsonReply(w, http.StatusAccepted, wire.DeviceApprovalPending{Status: "pending",
					Approval: &wire.DeviceApprovalChallenge{PollToken: token, ExpiresAt: f.clock.Now().Add(4 * time.Second).Unix(), Interval: 1}})
				return true
			}
			f.override = func(w http.ResponseWriter, r *http.Request, _ wire.DeviceRegistration) bool {
				if r.URL.Path != wire.APIPrefix+"/auth/device-approval/poll" {
					return false
				}
				mu.Lock()
				device := candidate
				mu.Unlock()
				body, err := io.ReadAll(r.Body)
				key, keyErr := device.PublicKey()
				headers, headerErr := wire.ReadRequestHeaders(r.Header)
				var request wire.DeviceApprovalPollRequest
				if err != nil || keyErr != nil || headerErr != nil || headers.Device != device.UUID ||
					wire.VerifyRequest(r.Method, r.RequestURI, body, headers, key, f.clock.Now()) != nil ||
					json.Unmarshal(body, &request) != nil || request.PollToken != token {
					t.Error("unbound or invalid approval poll")
					fixtureFailure(w, wire.CodeBadSignature)
					return true
				}
				if polls.Add(1) == 1 || outcome == "expired" || outcome == "canceled" {
					jsonReply(w, http.StatusAccepted, wire.DeviceApprovalPending{Status: "pending"})
					return true
				}
				if outcome == "denied" {
					fixtureFailure(w, wire.CodeDenied)
					return true
				}
				f.mu.Lock()
				f.device = device
				f.mu.Unlock()
				cert := f.certificate(device)
				jsonReply(w, http.StatusOK, wire.LoginResponse{Account: wire.AccountSummary{ID: testAccount, Username: "fixture", DisplayName: "Fixture"},
					Device: wire.DeviceSummary{UUID: device.UUID, NID: 123456789, Name: device.Name}, Cert: cert.Cert, CertExp: cert.CertExp, ServerTime: f.clock.Now().Unix()})
				return true
			}
			f.mu.Unlock()
			if err := k.LoginPassword(PasswordLogin{Username: "fixture", Password: "synthetic pass"}); err != nil {
				t.Fatal(err)
			}
			waitFor(t, func() bool { return k.Snapshot().Login.Stage == "waitingApproval" && f.clock.waiting(time.Second) })
			waiting := k.Snapshot()
			if waiting.Phase != LoggingIn || waiting.Account != nil || waiting.Login.Message != "等待已登录设备或网页批准" ||
				waiting.Login.ExpiresAt != f.clock.Now().Add(4*time.Second).Unix() {
				t.Fatal("unexpected pending state")
			}
			marshaled, err := json.Marshal(waiting)
			if err != nil || strings.Contains(string(marshaled), token) {
				t.Fatal("waiting state exposed private poll token")
			}
			if _, err := k.DeviceApprovals(context.Background()); err != ErrNotLogged {
				t.Fatalf("pending device accessed active operations: %v", err)
			}
			f.clock.advance(time.Second)
			waitFor(t, func() bool { return polls.Load() == 1 && f.clock.waiting(time.Second) })
			switch outcome {
			case "approved":
				f.clock.advance(time.Second)
				waitFor(t, func() bool { return k.Snapshot().Phase == LoggedIn })
			case "denied":
				f.clock.advance(time.Second)
				waitFor(t, func() bool { return k.Snapshot().Login.Stage == "failed" })
				if failure := k.Snapshot().Login.Error; failure == nil || failure.Code != "denied" || !strings.Contains(failure.Message, "拒绝") {
					t.Fatal("device denial lacked an actionable message")
				}
			case "expired":
				f.clock.advance(3 * time.Second)
				waitFor(t, func() bool { return k.Snapshot().Login.Stage == "failed" })
				if failure := k.Snapshot().Login.Error; failure == nil || failure.Code != "expired" || !strings.Contains(failure.Message, "过期") || polls.Load() != 1 {
					t.Fatal("device timeout lacked an actionable message or polled after expiry")
				}
			case "canceled":
				if err := k.CancelLogin(); err != nil {
					t.Fatal(err)
				}
				f.clock.advance(3 * time.Second)
				if state := k.Snapshot(); state.Phase != LoggedOut || state.Login.Stage != "idle" || state.Login.Message != "" {
					t.Fatal("device approval survived local cancellation")
				}
			}
		})
	}
}

func TestRequiredTwoFactorKernelPublishesVerifiedWebEntry(t *testing.T) {
	f := newKernelFixture(t)
	k, _ := f.open(t)
	f.mu.Lock()
	f.login = func(w http.ResponseWriter, _ wire.LoginRequest) bool {
		fixtureFailure(w, wire.CodeTOTPSetupRequired)
		return true
	}
	f.mu.Unlock()
	if err := k.LoginPassword(PasswordLogin{Username: "fixture", Password: "synthetic pass"}); err != nil {
		t.Fatal(err)
	}
	waitFor(t, func() bool { return k.Snapshot().Login.Stage == "failed" })
	state := k.Snapshot()
	if state.Phase != LoggedOut || state.Login.Error == nil || state.Login.Error.Code != string(wire.CodeTOTPSetupRequired) ||
		state.Login.WebURL != f.url+"/login" || !strings.Contains(state.Login.Error.Message, "两步验证") {
		t.Fatal("required setup did not publish the trusted account service's web entry")
	}
}
