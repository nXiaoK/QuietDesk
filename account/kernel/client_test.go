package kernel

import (
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"quietdesk/account/wire"
)

const testIssuer = "3c05c947af634ccb8c5ea2dae7549756"
const testAccount = "f3ad9393-b66b-49d9-8146-db541474e6e8"

func publishedInfo(t *testing.T, origin string, at time.Time, public ed25519.PublicKey) wire.ServerInfo {
	t.Helper()
	return wire.ServerInfo{ServerID: testIssuer, Name: "Fixture account service", Version: "0.1.0", Time: at.Unix(),
		Registration: "closed", WebURL: origin, CertKeys: []wire.SigningKey{{KID: "c1", Pub: wire.EncodeB64U(public)}},
		Policy: wire.ServerPolicy{CertTTL: 86400, PresenceInterval: 30}}
}

func newServerKeys(t *testing.T) (ed25519.PublicKey, ed25519.PrivateKey) {
	t.Helper()
	public, private, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	return public, private
}

func jsonReply(w http.ResponseWriter, code int, body any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(body)
}

func testCertificate(t *testing.T, serial int64, matches bool) *tls.Certificate {
	t.Helper()
	secret, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	now := time.Now()
	cert := &x509.Certificate{SerialNumber: big.NewInt(serial), NotBefore: now.Add(-time.Hour),
		NotAfter: now.Add(time.Hour), KeyUsage: x509.KeyUsageDigitalSignature,
		ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}}
	if matches {
		cert.IPAddresses = []net.IP{net.ParseIP("127.0.0.1")}
		cert.DNSNames = []string{"desk.xiaok.eu.org"}
	} else {
		cert.DNSNames = []string{"another.example.test"}
	}
	raw, err := x509.CreateCertificate(rand.Reader, cert, cert, &secret.PublicKey, secret)
	if err != nil {
		t.Fatal(err)
	}
	return &tls.Certificate{Certificate: [][]byte{raw}, PrivateKey: secret}
}

func TestPinOffersUnknownAuthorityOnlyAndRejectsRotation(t *testing.T) {
	public, _ := newServerKeys(t)
	certificate, replacement := testCertificate(t, 3, true), testCertificate(t, 4, true)
	var leaf atomic.Pointer[tls.Certificate]
	leaf.Store(certificate)
	server := httptest.NewUnstartedServer(nil)
	origin := "https://" + server.Listener.Addr().String()
	server.Config.Handler = http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		jsonReply(w, http.StatusOK, publishedInfo(t, origin, time.Now(), public))
	})
	server.TLS = &tls.Config{GetConfigForClient: func(*tls.ClientHelloInfo) (*tls.Config, error) {
		return &tls.Config{Certificates: []tls.Certificate{*leaf.Load()}, MinVersion: tls.VersionTLS12}, nil
	}}
	server.StartTLS()
	defer server.Close()
	k, err := Open(testOptions(t))
	if err != nil {
		t.Fatal(err)
	}
	defer k.Close()
	candidate, err := k.SetServer(t.Context(), origin, "")
	digest := sha256.Sum256(certificate.Certificate[0])
	if err != nil || !candidate.NeedsPin || candidate.Fingerprint != hex.EncodeToString(digest[:]) ||
		k.Snapshot().Server.URL != "" {
		t.Fatalf("unknown authority was not separated from untrusted configuration: %v", err)
	}
	if _, err := k.SetServer(t.Context(), origin, strings.Repeat("1", 64)); PublicError(err).Code != "network" {
		t.Fatal("incorrect pin was accepted")
	}
	if result, err := k.SetServer(t.Context(), origin, candidate.Fingerprint); err != nil || result.NeedsPin ||
		!k.Snapshot().Server.Pinned {
		t.Fatalf("confirmed leaf was not accepted: %v", err)
	}
	leaf.Store(replacement)
	if result, err := k.SetServer(t.Context(), origin, ""); PublicError(err).Code != "network" || result.NeedsPin ||
		!k.Snapshot().Server.Pinned {
		t.Fatal("rotated certificate triggered an automatic trust downgrade")
	}
	if err := k.ClearServer(); err != nil {
		t.Fatal(err)
	}
	leaf.Store(testCertificate(t, 5, false))
	if result, err := k.SetServer(t.Context(), origin, ""); PublicError(err).Code != "network" || result.NeedsPin {
		t.Fatal("hostname mismatch was offered as a pinnable certificate")
	}
}

func TestSignedClockSkewRetryUsesNewNonceAndExactBody(t *testing.T) {
	identity, err := newIdentity(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	private := identity.privateKey()
	defer clear(private)
	public := private.Public().(ed25519.PublicKey)
	local := time.Now()
	serverTime := local.Add(6 * time.Minute).Truncate(time.Second)
	var calls atomic.Int32
	var firstNonce string
	handler := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		payload, _ := io.ReadAll(r.Body)
		headers, err := wire.ReadRequestHeaders(r.Header)
		w.Header().Set("Date", serverTime.UTC().Format(http.TimeFormat))
		expected := wire.VerifyRequest(r.Method, r.RequestURI, payload, headers, public, serverTime)
		if err != nil || headers.Device != identity.UUID || string(payload) != `{"name":"exact"}` || r.URL.RawQuery != "x=%2F&n=1" {
			t.Error("signed request lost its original body or path")
		}
		if calls.Add(1) == 1 {
			firstNonce = headers.Nonce
			if !errors.Is(expected, wire.ErrClockSkew) {
				t.Error("initial clock was not used")
			}
			now := serverTime.Unix()
			jsonReply(w, http.StatusBadRequest, wire.ErrorResponse{ServerTime: &now, Error: wire.APIError{Code: wire.CodeClockSkew, Message: "校时"}})
			return
		}
		if expected != nil || firstNonce == headers.Nonce {
			t.Error("retry did not sign with the corrected clock and fresh nonce")
		}
		jsonReply(w, http.StatusOK, wire.OKResponse{OK: true})
	}))
	defer handler.Close()
	client := newAPIClient(handler.URL, "", nil, fixedClock{local}, entropy(nil), 0)
	var output wire.OKResponse
	status, err := client.request(t.Context(), http.MethodPatch, "/devices/test?x=%2F&n=1",
		wire.RenameDeviceRequest{Name: "exact"}, &identity, &output)
	if err != nil || status != http.StatusOK || !output.OK || calls.Load() != 2 {
		t.Fatalf("unexpected clock-skew retry result: status=%d calls=%d error=%v", status, calls.Load(), err)
	}
}

type fixedClock struct{ at time.Time }

func (c fixedClock) Now() time.Time                         { return c.at }
func (c fixedClock) After(d time.Duration) <-chan time.Time { return time.After(d) }

func TestProbeNeverFollowsAServiceRedirect(t *testing.T) {
	var calls atomic.Int32
	other := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		w.WriteHeader(http.StatusOK)
	}))
	defer other.Close()
	redirect := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, other.URL, http.StatusTemporaryRedirect)
	}))
	defer redirect.Close()
	k, err := Open(testOptions(t))
	if err != nil {
		t.Fatal(err)
	}
	defer k.Close()
	_, err = k.SetServer(t.Context(), redirect.URL, "")
	if PublicError(err).Code != "network" || calls.Load() != 0 || k.Snapshot().Server.URL != "" {
		t.Fatal("probing followed a redirect or installed an unconfirmed server")
	}
}
