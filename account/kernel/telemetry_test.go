package kernel

import (
	"context"
	"errors"
	"net/http"
	"testing"
	"time"

	"quietdesk/account/wire"
)

func TestTelemetryFixedFieldsOnly(t *testing.T) {
	for _, e := range []error{nil, context.Canceled, ErrInvalid, ErrNotLogged, Error{"denied", "private"}} {
		if _, ok := connectionIncident("account.routes", e, "0.1.0"); ok {
			t.Fatalf("unrelated error %v", e)
		}
	}
	if _, ok := connectionIncident("account.login.password", ErrNetwork, "0.1.0"); ok {
		t.Fatal("collected a sign-in operation")
	}
	v, ok := connectionIncident("relay.hostTicket", Error{Code: "network", Message: "private"}, "not-a-version")
	if !ok || v.Role != "host" || v.Version != "unknown" || v.Reason != "network" || v.Stage != "transport" {
		t.Fatal(v)
	}
	v, ok = connectionIncident("account.routes", context.DeadlineExceeded, "v1.2.3")
	if !ok || v.Role != "viewer" || v.Version != "1.2.3" || v.Reason != "timeout" {
		t.Fatal(v)
	}
}

func TestTelemetryLegacyAndCancel(t *testing.T) {
	f := newKernelFixture(t)
	started := make(chan struct{}, 1)
	release := make(chan struct{})
	defer close(release)
	f.mu.Lock()
	f.override = func(w http.ResponseWriter, r *http.Request, _ wire.DeviceRegistration) bool {
		if r.URL.Path != wire.APIPrefix+wire.ClientIncidentPath {
			return false
		}
		started <- struct{}{}
		select {
		case <-release:
		case <-r.Context().Done():
		}
		return true
	}
	f.mu.Unlock()
	k, _ := f.open(t)
	fixtureLogin(t, f, k, 1)
	s := k.Snapshot()
	enabled := true
	p := TelemetryPreference{AccountID: s.Account.ID, DeviceUUID: s.Device.UUID, Server: s.Server.URL, Enabled: &enabled}
	if _, err := k.SetTelemetry(p); err == nil {
		t.Fatal("old server accepted")
	}
	k.mu.Lock()
	k.state.Info.Features.ClientIncidents = true
	k.mu.Unlock()
	on, err := k.SetTelemetry(p)
	if err != nil || on.Revision == "" {
		t.Fatal(err)
	}
	done := make(chan error, 1)
	item, _ := connectionIncident("account.routes", ErrNetwork, "1.2.3")
	go func() { done <- k.SendIncident(t.Context(), on.Revision, item) }()
	select {
	case <-started:
	case <-time.After(2 * time.Second):
		t.Fatal("upload did not start")
	}
	enabled = false
	p.Revision = on.Revision
	if _, err := k.SetTelemetry(p); err != nil {
		t.Fatal(err)
	}
	select {
	case err := <-done:
		if !errors.Is(err, context.Canceled) {
			t.Fatal(err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("upload not cancelled")
	}
	if k.Snapshot().TelemetryRevision != "" {
		t.Fatal("opt-out not reflected")
	}
}
