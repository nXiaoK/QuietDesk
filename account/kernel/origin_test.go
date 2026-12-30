package kernel

import (
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"quietdesk/account/wire"
)

func productionOptions(t *testing.T) Options {
	o := testOptions(t)
	o.AllowLoopbackHTTP = false
	o.Transport = &http.Transport{DialContext: func(context.Context, string, string) (net.Conn, error) {
		t.Error("unexpected network access")
		return nil, errors.New("offline")
	}}
	return o
}

func TestRejectAccountOverridesBeforeNetwork(t *testing.T) {
	o := productionOptions(t)
	k, err := Open(o)
	if err != nil {
		t.Fatal(err)
	}
	defer k.Close()
	if k.Snapshot().Server.URL != OfficialOrigin || k.ClearServer() == nil {
		t.Fatal("missing fixed origin")
	}
	token, err := wire.GenerateEnrollmentToken()
	if err != nil {
		t.Fatal(err)
	}
	for _, origin := range []string{"http://desk.xiaok.eu.org", OfficialOrigin + ":4430", OfficialOrigin + ".invalid", OfficialOrigin + ".", OfficialOrigin + "@other.invalid", "https://user@desk.xiaok.eu.org", OfficialOrigin + "/login", OfficialOrigin + "?", OfficialOrigin + "#", "https://127.0.0.1", "http://127.0.0.1:2345", "https://desK.xiaok.eu.org"} {
		o.DefaultServer = origin
		if next, err := Open(o); err == nil {
			next.Close()
			t.Errorf("accepted default %q", origin)
		}
		if _, err := k.SetServer(t.Context(), origin, ""); err == nil {
			t.Errorf("accepted probe %q", origin)
		}
		if _, err := OpenPortableAssistGuest(t.Context(), origin, false); err == nil {
			t.Errorf("accepted assist origin %q", origin)
		}
		link, err := wire.FormatEnrollmentLink(wire.EnrollmentLink{ServerURL: origin, Token: token}, true)
		if err == nil && k.LoginLink(link) == nil {
			t.Errorf("accepted cross-origin enrollment %q", origin)
		}
	}
	pin := strings.Repeat("a", 64)
	link, err := wire.FormatEnrollmentLink(wire.EnrollmentLink{ServerURL: OfficialOrigin, Token: token, CertSHA256: pin}, false)
	if err != nil || k.LoginLink(link) == nil {
		t.Fatal("accepted pin from link")
	}
	if _, err := k.SetServer(t.Context(), OfficialOrigin, pin); err == nil {
		t.Fatal("accepted pin from IPC")
	}
	if _, ok := accountOrigin(OfficialOrigin, true); ok {
		t.Fatal("test mode accepted production")
	}
}

func TestBeforeWorkersIsolateOldEncryptedState(t *testing.T) {
	for _, old := range []struct{ origin, web, pin string }{
		{"https://old.invalid", "https://old.invalid", ""}, {"", "", ""},
		{OfficialOrigin, "https://other.invalid", ""}, {OfficialOrigin, OfficialOrigin, strings.Repeat("a", 64)},
	} {
		o := productionOptions(t)
		source := entropy(nil)
		store, err := newStore(o, source)
		if err != nil {
			t.Fatal(err)
		}
		id, err := newIdentity(source)
		if err != nil {
			t.Fatal(err)
		}
		state := diskState{Identity: id, ServerURL: old.origin, Fingerprint: old.pin, Info: wire.ServerInfo{WebURL: old.web, ServerID: testIssuer},
			Account: &wire.AccountSummary{ID: testAccount}, Certificate: "fixture", CertExp: time.Now().Add(time.Hour).Unix(),
			TelemetryRevision: "t", ConnectionReportRevision: "r", PendingReports: []pendingConnectionReport{{ID: "report"}},
			Revocations: map[string]int64{"other": 1}, Directory: wire.DirectoryResponse{Rev: 4}}
		if err := store.save(state); err != nil {
			t.Fatal(err)
		}
		raw, err := os.ReadFile(store.path())
		if err != nil {
			t.Fatal(err)
		}
		var uuid string
		for i := 0; i < 2; i++ {
			k, err := Open(o)
			if err != nil {
				t.Fatal(err)
			}
			view := k.Snapshot()
			k.Close()
			if view.Server.URL != OfficialOrigin || view.Phase != LoggedOut || len(view.Notices) != 1 || view.Notices[0].Type != "officialAccountRequired" ||
				view.Device.UUID == id.UUID || i > 0 && view.Device.UUID != uuid || view.Account != nil || k.state.Certificate != "" ||
				len(k.state.PendingReports) > 0 || k.state.TelemetryRevision != "" || k.state.ConnectionReportRevision != "" ||
				len(k.state.Revocations) > 0 || k.state.Directory.Rev != 0 || bytes.Equal(k.state.Identity.Seed, id.Seed) {
				t.Fatal("foreign account or authorization retained")
			}
			uuid = view.Device.UUID
		}
		files, err := filepath.Glob(store.path() + ".previous-origin-*")
		if err != nil || len(files) != 1 {
			t.Fatal("missing previous origin")
		}
		backup, err := os.ReadFile(files[0])
		if err != nil || !bytes.Equal(backup, raw) {
			t.Fatal("changed previous encrypted file")
		}
	}
}

// Keep normal origin, hostname verification and request signing. Route only
// the socket to an isolated TLS fixture with its own short-lived test root.
func TestOfficialTLSLoginRestoreAndRejectForeignWeb(t *testing.T) {
	f := newKernelFixture(t)
	f.url = OfficialOrigin
	cert := testCertificate(t, 17, true)
	server := httptest.NewUnstartedServer(http.HandlerFunc(f.handle))
	server.TLS = &tls.Config{Certificates: []tls.Certificate{*cert}}
	server.StartTLS()
	defer server.Close()
	root := x509.NewCertPool()
	root.AddCert(server.Certificate())
	o := productionOptions(t)
	o.Clock = f.clock
	o.DefaultServer = "https://DESK.XIAOK.EU.ORG:443"
	o.Transport.TLSClientConfig = &tls.Config{RootCAs: root}
	var calls atomic.Int32
	o.Transport.DialContext = func(ctx context.Context, network, address string) (net.Conn, error) {
		if address != "desk.xiaok.eu.org:443" {
			t.Error("wrong destination")
		}
		calls.Add(1)
		return (&net.Dialer{}).DialContext(ctx, "tcp", server.Listener.Addr().String())
	}
	k, err := Open(o)
	if err != nil {
		t.Fatal(err)
	}
	defer k.Close()
	f.mu.Lock()
	f.override = func(w http.ResponseWriter, r *http.Request, _ wire.DeviceRegistration) bool {
		jsonReply(w, 200, publishedInfo(t, "https://other.invalid", f.clock.Now(), f.public))
		return true
	}
	f.mu.Unlock()
	if _, err := k.SetServer(t.Context(), OfficialOrigin, ""); err == nil || k.Snapshot().Server.WebURL != "" {
		t.Fatal("foreign web page accepted")
	}
	f.mu.Lock()
	f.override = nil
	f.mu.Unlock()
	epoch := k.Snapshot().DirectoryEpoch
	for range 2 {
		if _, err := k.SetServer(t.Context(), OfficialOrigin, ""); err != nil {
			t.Fatal(err)
		}
		if k.Snapshot().DirectoryEpoch != epoch {
			t.Fatal("capability probe changed login form ownership")
		}
	}
	fixtureLogin(t, f, k, 1)
	id := k.Snapshot().Device.UUID
	k.Close()
	k2, err := Open(o)
	if err != nil {
		t.Fatal(err)
	}
	defer k2.Close()
	v := k2.Snapshot()
	if v.Device.UUID != id || v.Server.URL != OfficialOrigin || v.Phase != LoggedIn || v.Account == nil || calls.Load() == 0 {
		t.Fatal("official session was not restored")
	}
}
