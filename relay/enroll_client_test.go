package relay

import (
	"bytes"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"
)

func TestEnrollmentPreservesInstalledIdentity(t *testing.T) {
	dir := t.TempDir()
	if err := os.Chmod(dir, 0700); err != nil {
		t.Fatal(err)
	}
	cert, key, pin, err := createIdentity("relay.example.org")
	if err != nil {
		t.Fatal(err)
	}
	defer clear(key)
	identity, err := tls.X509KeyPair(cert, key)
	if err != nil {
		t.Fatal(err)
	}
	leaf, err := x509.ParseCertificate(identity.Certificate[0])
	if err != nil || leaf.VerifyHostname("relay.example.org") != nil {
		t.Fatal("invalid enrollment certificate")
	}
	digest := sha256.Sum256(leaf.Raw)
	if pin != hex.EncodeToString(digest[:]) || !leaf.NotBefore.Local().Add(5*time.Minute).AddDate(1, 0, 0).Equal(leaf.NotAfter) {
		t.Fatal("unexpected enrollment pin or lifetime")
	}
	installed := filepath.Join(dir, "credentials")
	if err := os.Mkdir(installed, 0700); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(installed, "cert.pem")
	if err := os.WriteFile(path, cert, 0600); err != nil {
		t.Fatal(err)
	}
	var contacted atomic.Bool
	server := httptest.NewTLSServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) { contacted.Store(true) }))
	defer server.Close()
	token := base64.RawURLEncoding.EncodeToString(bytes.Repeat([]byte{7}, 32))
	if err := ConfigureRelay(t.Context(), server.Client(), dir, server.URL, token); err == nil || contacted.Load() {
		t.Fatal("attempted to re-enroll an installed node")
	}
	if saved, err := os.ReadFile(path); err != nil || !bytes.Equal(saved, cert) {
		t.Fatal("re-enrollment altered installed certificate")
	}
}

func TestEnrollmentRefusesRedirectAndPlaintext(t *testing.T) {
	var leaked atomic.Bool
	destination := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { leaked.Store(true) }))
	defer destination.Close()
	source := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { http.Redirect(w, r, destination.URL, 307) }))
	defer source.Close()
	token := base64.RawURLEncoding.EncodeToString(bytes.Repeat([]byte{7}, 32))
	for _, server := range []string{source.URL, "http://localhost", "https://example.org/path", "https://user@example.org", "https://example.org?query"} {
		if err := ConfigureRelay(t.Context(), source.Client(), filepath.Join(t.TempDir(), "test"), server, token); err == nil || leaked.Load() {
			t.Fatal("enrollment accepted untrusted origin")
		}
	}
}
