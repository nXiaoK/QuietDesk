package kernel

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"quietdesk/account/wire"
)

func reportFixture(t *testing.T, upload func(http.ResponseWriter, *http.Request, wire.ConnectionReport)) (*kernelFixture, *Kernel, Options, TelemetryPreference) {
	t.Helper()
	f := newKernelFixture(t)
	f.mu.Lock()
	f.override = func(w http.ResponseWriter, r *http.Request, d wire.DeviceRegistration) bool {
		switch r.URL.Path {
		case "/api/v1/server/info":
			info := publishedInfo(t, f.url, f.clock.Now(), f.public)
			info.Features.ConnectionReports = true
			info.Features.ClientIncidents = true
			jsonReply(w, http.StatusOK, info)
		case wire.APIPrefix + wire.ConnectionReportPath:
			data, err := io.ReadAll(r.Body)
			key, keyErr := d.PublicKey()
			headers, headerErr := wire.ReadRequestHeaders(r.Header)
			var item wire.ConnectionReport
			if err != nil || keyErr != nil || headerErr != nil || wire.VerifyRequest(r.Method, r.RequestURI, data, headers, key, f.clock.Now()) != nil ||
				json.Unmarshal(data, &item) != nil || !item.Valid() || bytes.Contains(data, []byte("revision")) || bytes.Contains(data, []byte("accountID")) {
				t.Error("invalid signed submission")
				fixtureFailure(w, wire.CodeBadRequest)
			} else {
				upload(w, r, item)
			}
		default:
			return false
		}
		return true
	}
	f.mu.Unlock()
	k, options := f.open(t)
	fixtureLogin(t, f, k, 1)
	s := k.Snapshot()
	yes := true
	pref := TelemetryPreference{AccountID: s.Account.ID, Server: s.Server.URL, DeviceUUID: s.Device.UUID, Enabled: &yes}
	return f, k, options, pref
}

func exampleReport() wire.ConnectionReport {
	return wire.ConnectionReport{ReportID: strings.Repeat("a", 32), StartedAt: 1700000000, Role: "viewer", Entry: "id", Result: "ended", DurationMS: 1500,
		Media: []wire.MediaTransition{{ConnectionID: 99, Phase: 2, Path: 1, RelayedUDP: true, AtMS: 100}}}
}
func queueSize(k *Kernel) int {
	k.mu.Lock()
	defer k.mu.Unlock()
	return len(k.state.PendingReports)
}

func TestConnectionReportConsentAndCancellation(t *testing.T) {
	started := make(chan struct{}, 2)
	done := make(chan struct{}, 2)
	unblock := make(chan struct{})
	defer close(unblock)
	_, k, _, pref := reportFixture(t, func(w http.ResponseWriter, r *http.Request, _ wire.ConnectionReport) {
		started <- struct{}{}
		select {
		case <-unblock:
		case <-r.Context().Done():
			done <- struct{}{}
		}
	})
	incidents, err := k.SetTelemetry(pref)
	if err != nil || incidents.Revision == "" || k.Snapshot().ConnectionReportRevision != "" {
		t.Fatal("mixed consent", err)
	}
	item := exampleReport()
	if k.QueueConnectionReport(incidents.Revision, item) == nil {
		t.Fatal("incident consent enabled reports")
	}
	k.mu.Lock()
	k.state.Info.Features.ConnectionReports = false
	k.mu.Unlock()
	if _, err := k.SetConnectionReports(pref); err == nil {
		t.Fatal("unsupported server")
	}
	k.mu.Lock()
	k.state.Info.Features.ConnectionReports = true
	k.mu.Unlock()
	other := pref
	other.DeviceUUID = "other"
	if _, err := k.SetConnectionReports(other); err == nil {
		t.Fatal("foreign device")
	}
	on, err := k.SetConnectionReports(pref)
	if err != nil || on.Revision == "" || on.Revision == incidents.Revision || on.Revision != k.Snapshot().ConnectionReportRevision {
		t.Fatal(err)
	}
	if err := k.QueueConnectionReport(on.Revision, item); err != nil {
		t.Fatal(err)
	}
	waitFor(t, func() bool { return len(started) == 1 })
	pref.Revision = on.Revision
	*pref.Enabled = false
	if _, err := k.SetConnectionReports(pref); err != nil {
		t.Fatal(err)
	}
	waitFor(t, func() bool { return len(done) == 1 })
	if k.Snapshot().TelemetryRevision != incidents.Revision || k.Snapshot().ConnectionReportRevision != "" || queueSize(k) != 0 {
		t.Fatal("revocation did not clear only reports")
	}
	*pref.Enabled = true
	pref.Revision = ""
	again, err := k.SetConnectionReports(pref)
	if err != nil || again.Revision == on.Revision || k.QueueConnectionReport(on.Revision, item) == nil {
		t.Fatal("stale attempt after opt-in", err)
	}
	if err := k.Logout(t.Context()); err != nil || k.QueueConnectionReport(again.Revision, item) == nil || k.Snapshot().ConnectionReportRevision != "" {
		t.Fatal("logout", err)
	}
}

func TestConnectionReportEncryptedRestartAndReplacement(t *testing.T) {
	var count atomic.Int32
	received := make(chan wire.ConnectionReport, 3)
	f, k, options, pref := reportFixture(t, func(w http.ResponseWriter, r *http.Request, item wire.ConnectionReport) {
		if count.Add(1) == 1 {
			http.Error(w, "unavailable", http.StatusServiceUnavailable)
			return
		}
		received <- item
		jsonReply(w, http.StatusOK, wire.OKResponse{OK: true})
	})
	on, err := k.SetConnectionReports(pref)
	if err != nil {
		t.Fatal(err)
	}
	item := exampleReport()
	start := item
	start.Result = "connecting"
	start.DurationMS = 0
	start.Media = nil
	if err := k.QueueConnectionReport(on.Revision, start); err != nil {
		t.Fatal(err)
	}
	waitFor(t, func() bool { return count.Load() == 1 && f.clock.waiting(5*time.Second) })
	if err := k.QueueConnectionReport(on.Revision, item); err != nil {
		t.Fatal(err)
	}
	if err := k.QueueConnectionReport(on.Revision, start); err != nil || queueSize(k) != 1 {
		t.Fatal("resurrected start", err)
	}
	snapshot, _ := json.Marshal(k.Snapshot())
	k.Close()
	raw, err := os.ReadFile(k.store.path())
	if err != nil || bytes.Contains(raw, []byte(item.ReportID)) || bytes.Contains(snapshot, []byte(item.ReportID)) {
		t.Fatal("report visible in state or snapshot", err)
	}
	next, err := Open(options)
	if err != nil {
		t.Fatal(err)
	}
	defer next.Close()
	waitFor(t, func() bool { return len(received) == 1 && queueSize(next) == 0 })
	sent := <-received
	if sent.Result != "ended" || len(sent.Media) != 1 || sent.Version == "" || next.Snapshot().ConnectionReportRevision != on.Revision {
		t.Fatal("missing end report after restart")
	}
}

func TestConnectionReportBoundAndExpiry(t *testing.T) {
	var attempts atomic.Int32
	f, k, _, pref := reportFixture(t, func(w http.ResponseWriter, _ *http.Request, _ wire.ConnectionReport) {
		attempts.Add(1)
		http.Error(w, "offline", http.StatusBadGateway)
	})
	on, err := k.SetConnectionReports(pref)
	if err != nil {
		t.Fatal(err)
	}
	for i := range maxPendingReports + 2 {
		item := exampleReport()
		item.ReportID = fmt.Sprintf("%032x", i)
		if err := k.QueueConnectionReport(on.Revision, item); err != nil {
			t.Fatal(err)
		}
	}
	waitFor(t, func() bool { return attempts.Load() == 1 && f.clock.waiting(5*time.Second) })
	if queueSize(k) != maxPendingReports {
		t.Fatal("unbounded queue")
	}
	f.clock.advance(24 * time.Hour)
	waitFor(t, func() bool { return queueSize(k) == 0 })
	if attempts.Load() != 1 {
		t.Fatal("expired uploads retried")
	}
}

func TestConnectionReportReceiptDoesNotEraseNewerSnapshot(t *testing.T) {
	start := make(chan struct{}, 1)
	allow := make(chan struct{})
	defer close(allow)
	var sent atomic.Int32
	_, k, _, pref := reportFixture(t, func(w http.ResponseWriter, r *http.Request, item wire.ConnectionReport) {
		if sent.Add(1) == 1 {
			start <- struct{}{}
			select {
			case <-allow:
			case <-r.Context().Done():
				return
			}
		} else if item.Result != "ended" {
			t.Error("did not deliver final state")
		}
		jsonReply(w, http.StatusOK, wire.OKResponse{OK: true})
	})
	on, err := k.SetConnectionReports(pref)
	if err != nil {
		t.Fatal(err)
	}
	item := exampleReport()
	item.Result = "connected"
	if err := k.QueueConnectionReport(on.Revision, item); err != nil {
		t.Fatal(err)
	}
	waitFor(t, func() bool { return len(start) > 0 })
	if err := k.QueueConnectionReport(on.Revision, exampleReport()); err != nil {
		t.Fatal(err)
	}
	allow <- struct{}{}
	waitFor(t, func() bool { return sent.Load() == 2 && queueSize(k) == 0 })
}
