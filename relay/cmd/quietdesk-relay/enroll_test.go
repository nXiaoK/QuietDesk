package main

import (
	"crypto/ed25519"
	"encoding/base64"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"

	"quietdesk/relay"
)

func TestEnrollmentPortAndNodeFlags(t *testing.T) {
	for _, args := range [][]string{
		{"enroll", "--server", officialAccount + ".invalid"}, {"enroll", "--server", "http://127.0.0.1"},
		{"enroll", "--port=0"}, {"enroll", "--port=65536"}, {"enroll", "--port=-1"},
		{"enroll", "--port=0x10"}, {"enroll", "--port="}, {"enroll", "--port=1", "--port=2"},
		{"enroll", "--expect-node=../r1"}, {"enroll", "--expect-node="},
		{"enroll", "--expect-node=r1", "--install-systemd=r2"},
	} {
		input := strings.NewReader("unused")
		if err := enrollmentCommand(append(args, "--token-stdin"), input); err == nil || input.Len() != len("unused") {
			t.Errorf("did not reject %q before reading token", args)
		}
	}
	for _, flag := range []string{"--port=7443", "--expect-node=r1"} {
		err := enrollmentCommand([]string{"serve", flag, "--dir", t.TempDir()}, nil)
		if err == nil || !strings.Contains(err.Error(), "existing enrollment") {
			t.Errorf("serve accepted %s", flag)
		}
	}
}

func TestPlatformEnrollmentPort(t *testing.T) {
	for _, test := range []struct {
		name, port, serverPort, node string
		platform, ok                 bool
	}{
		{"legacy", "", "7443", "r1", true, true},
		{"custom", "65535", "65535", "r1", true, true},
		{"port mismatch", "1", "7443", "r1", true, false},
		{"node mismatch", "1", "1", "r2", true, false},
		{"personal", "1", "1", "r1", false, false},
	} {
		t.Run(test.name, func(t *testing.T) {
			dir := filepath.Join(t.TempDir(), "node")
			token := base64.RawURLEncoding.EncodeToString([]byte(strings.Repeat("t", 32)))
			plan := relay.EnrollmentPlan{
				Node: test.node, Address: "tls://[2001:db8::1]:" + test.serverPort,
				Platform: test.platform, Issuer: strings.Repeat("a", 32), TicketKeys: "k1 " + base64.RawURLEncoding.EncodeToString(make([]byte, 32)),
			}
			var prepared, redeemed atomic.Int32
			server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.Method != "POST" || r.Header.Get("Authorization") != "Bearer "+token {
					t.Error("expected authenticated POST")
				}
				switch r.URL.Path {
				case "/node-enrollment/personal/prepare":
					prepared.Add(1)
					if r.Header.Get(relay.EnrollmentPortHeader) != test.port || (test.port == "" && r.Header.Values(relay.EnrollmentPortHeader) != nil) {
						t.Error("unexpected prepare port header")
					}
					json.NewEncoder(w).Encode(plan)
				case "/node-enrollment/personal/redeem":
					redeemed.Add(1)
					var proof relay.EnrollmentProof
					if r.Header.Values(relay.EnrollmentPortHeader) != nil || json.NewDecoder(r.Body).Decode(&proof) != nil ||
						proof.Node != plan.Node || proof.Access != "" || len(proof.Public) != ed25519.PublicKeySize ||
						!ed25519.Verify(proof.Public, proof.Payload(token, plan.Issuer, plan.Address), proof.Signature) {
						t.Error("unexpected platform redemption")
					}
					w.WriteHeader(http.StatusNoContent)
				default:
					t.Error("unexpected enrollment URL")
					http.NotFound(w, r)
				}
			}))
			defer server.Close()
			old := http.DefaultClient
			http.DefaultClient = &http.Client{Transport: fixtureTransport{server}}
			defer func() { http.DefaultClient = old }()
			args := []string{"enroll", "--server", officialAccount, "--dir", dir, "--token-stdin", "--expect-node", "r1", "--configure-only"}
			if test.port != "" {
				args = append(args, "--port", test.port)
			}
			err := enrollmentCommand(args, strings.NewReader(token+"\r\n"))
			if (err == nil) != test.ok || prepared.Load() != 1 {
				t.Fatal("unexpected enrollment result", err)
			}
			if !test.ok {
				if redeemed.Load() != 0 {
					t.Fatal("mismatched plan consumed an enrollment")
				}
				return
			}
			if _, err := os.Lstat(filepath.Join(dir, "credentials", "access")); !errors.Is(err, os.ErrNotExist) || redeemed.Load() != 1 {
				t.Fatal("platform enrollment must redeem once and never save an access key")
			}
			if err := enrollmentCommand([]string{"serve", "--check-config", "--dir", dir}, nil); err != nil {
				t.Fatal("cannot reopen the installed credentials", err)
			}
		})
	}
}

type fixtureTransport struct{ server *httptest.Server }

func (f fixtureTransport) RoundTrip(r *http.Request) (*http.Response, error) {
	if r.URL.Scheme+"://"+r.URL.Host != officialAccount {
		return nil, errors.New("unexpected origin")
	}
	request := r.Clone(r.Context())
	request.URL.Host = f.server.Listener.Addr().String()
	return f.server.Client().Transport.RoundTrip(request)
}
