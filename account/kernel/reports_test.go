package kernel

import (
	"encoding/json"
	"io"
	"net/http"
	"sync/atomic"
	"testing"

	"quietdesk/account/wire"
)

func TestSubmitReportUsesCurrentDeviceSignatureAndServerCapability(t *testing.T) {
	f := newKernelFixture(t)
	const reportID = "b12d82bf-110a-4aab-a93c-65c3f7f4b550"
	target := 123456789
	input := wire.ReportRequest{TargetNID: &target, Reason: "spam", Note: "fixture report description"}
	var supported atomic.Bool
	var posted atomic.Int32
	f.mu.Lock()
	f.override = func(w http.ResponseWriter, r *http.Request, device wire.DeviceRegistration) bool {
		switch r.URL.Path {
		case "/api/v1/server/info":
			info := publishedInfo(t, f.url, f.clock.Now(), f.public)
			info.Features.Reports = supported.Load()
			jsonReply(w, http.StatusOK, info)
		case "/api/v1/reports":
			posted.Add(1)
			data, err := io.ReadAll(r.Body)
			key, keyErr := device.PublicKey()
			headers, signatureErr := wire.ReadRequestHeaders(r.Header)
			var request wire.ReportRequest
			if err != nil || keyErr != nil || signatureErr != nil || r.Method != http.MethodPost ||
				wire.VerifyRequest(r.Method, r.RequestURI, data, headers, key, f.clock.Now()) != nil ||
				json.Unmarshal(data, &request) != nil || request.TargetNID == nil ||
				*request.TargetNID != target || request.Reason != input.Reason || request.Note != input.Note {
				t.Error("report did not use the active signed device or preserve request fields")
				fixtureFailure(w, wire.CodeBadSignature)
				return true
			}
			jsonReply(w, http.StatusOK, wire.ReportResponse{ID: reportID})
		default:
			return false
		}
		return true
	}
	f.mu.Unlock()
	k, _ := f.open(t)
	fixtureLogin(t, f, k, 1)
	if _, err := k.SubmitReport(t.Context(), input); err == nil || posted.Load() != 0 {
		t.Fatal("old server was probed for an unsupported report request")
	}

	if err := k.Logout(t.Context()); err != nil {
		t.Fatal(err)
	}
	supported.Store(true)
	fixtureLogin(t, f, k, 1)
	result, err := k.SubmitReport(t.Context(), input)
	if err != nil || result.ID != reportID || posted.Load() != 1 {
		t.Fatal("report did not return the signed server response", err)
	}
	if err := k.Logout(t.Context()); err != nil {
		t.Fatal(err)
	}
	if _, err := k.SubmitReport(t.Context(), input); err == nil || posted.Load() != 1 {
		t.Fatal("signed-out kernel posted another report")
	}
}
