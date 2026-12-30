package relay

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

type InstalledRelay struct {
	Plan   EnrollmentPlan
	Server string
}

func originOK(raw string) bool {
	u, err := url.Parse(raw)
	return err == nil && u.Scheme == "https" && u.Hostname() != "" && u.User == nil && u.Path == "" && !u.ForceQuery && u.RawQuery == "" && !strings.Contains(raw, "#")
}

func (i InstalledRelay) Endpoint() (*url.URL, error) {
	u, err := url.Parse(i.Plan.Address)
	if err != nil || !originOK(i.Server) || !i.Plan.Valid() || u.Scheme != "tls" || u.Hostname() == "" || u.User != nil || u.Path != "" || u.ForceQuery || u.RawQuery != "" || u.Fragment != "" {
		return nil, errors.New("invalid relay enrollment settings")
	}
	if port, err := strconv.ParseUint(u.Port(), 10, 16); err != nil || port == 0 {
		return nil, errors.New("invalid relay port")
	}
	return u, nil
}

func enrollCall(ctx context.Context, client *http.Client, server, token string, port uint16, proof *EnrollmentProof) (EnrollmentPlan, error) {
	var plan EnrollmentPlan
	var body []byte
	action := "prepare"
	if proof != nil {
		action = "redeem"
		body, _ = json.Marshal(proof)
		defer clear(body)
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, server+"/node-enrollment/personal/"+action, bytes.NewReader(body))
	if err != nil {
		return plan, errors.New("invalid enrollment server")
	}
	req.Header.Set("Authorization", "Bearer "+token)
	req.Header.Set("Content-Type", "application/json")
	if proof == nil && port != 0 {
		req.Header.Set(EnrollmentPortHeader, strconv.Itoa(int(port)))
	}
	safe := *client
	safe.CheckRedirect = func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }
	res, err := safe.Do(req)
	if err != nil {
		return plan, errors.New("could not reach trusted HTTPS enrollment server")
	}
	defer res.Body.Close()
	if proof != nil && res.StatusCode == 204 {
		return plan, nil
	}
	if proof != nil || res.StatusCode != 200 {
		return plan, fmt.Errorf("enrollment rejected (HTTP %d)", res.StatusCode)
	}
	data, err := io.ReadAll(io.LimitReader(res.Body, 65537))
	if err != nil || len(data) > 65536 || json.Unmarshal(data, &plan) != nil {
		return plan, errors.New("invalid enrollment server response")
	}
	return plan, nil
}

func createIdentity(host string) (cert, key []byte, pin string, err error) {
	private, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return nil, nil, "", err
	}
	now := time.Now()
	template := &x509.Certificate{NotBefore: now.Add(-5 * time.Minute), NotAfter: now.AddDate(1, 0, 0), KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}, BasicConstraintsValid: true}
	if ip := net.ParseIP(host); ip != nil {
		template.IPAddresses = []net.IP{ip}
	} else {
		template.DNSNames = []string{host}
	}
	der, err := x509.CreateCertificate(rand.Reader, template, template, &private.PublicKey, private)
	if err != nil {
		return nil, nil, "", err
	}
	raw, err := x509.MarshalPKCS8PrivateKey(private)
	if err != nil {
		return nil, nil, "", err
	}
	defer clear(raw)
	digest := sha256.Sum256(der)
	return pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}), pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: raw}), hex.EncodeToString(digest[:]), nil
}

// ConfigureRelay creates the node identity locally and redeems a one-use command over HTTPS.
func ConfigureRelay(ctx context.Context, client *http.Client, dir, server, token string) error {
	return ConfigureRelayForNode(ctx, client, dir, server, token, "")
}

// ConfigureRelayForNode binds a service install to the node named in the
// command. A mismatched plan must not consume the enrollment or install keys.
func ConfigureRelayForNode(ctx context.Context, client *http.Client, dir, server, token, expectedNode string) error {
	return ConfigureRelayWithPort(ctx, client, dir, server, token, expectedNode, 0)
}

// ConfigureRelayWithPort requests a platform port. Zero retains the original
// enrollment exchange, including support for personal and fixed-address plans.
func ConfigureRelayWithPort(ctx context.Context, client *http.Client, dir, server, token, expectedNode string, port uint16) error {
	secret, err := base64.RawURLEncoding.Strict().DecodeString(token)
	defer clear(secret)
	if !originOK(server) || err != nil || len(secret) != 32 || len(token) != 43 {
		return errors.New("an HTTPS origin and valid enrollment token are required")
	}
	if err = ensureEnrollmentDir(dir); err != nil {
		return err
	}
	final := filepath.Join(dir, "credentials")
	if _, err = os.Lstat(final); !errors.Is(err, os.ErrNotExist) {
		return errors.New("relay credentials already exist; use serve to restart")
	}
	// Stage the complete configuration before consuming the one-time command.
	stage, err := os.MkdirTemp(dir, ".registration-")
	if err != nil {
		return err
	}
	keep := false
	defer func() {
		if !keep {
			os.RemoveAll(stage)
		}
	}()
	plan, err := enrollCall(ctx, client, server, token, port, nil)
	if err != nil {
		return err
	}
	if expectedNode != "" && expectedNode != plan.Node {
		return errors.New("enrollment belongs to a different relay")
	}
	setup := InstalledRelay{Plan: plan, Server: server}
	endpoint, err := setup.Endpoint()
	if err != nil {
		return err
	}
	if port != 0 && (!plan.Platform || endpoint.Port() != strconv.Itoa(int(port))) {
		return errors.New("server did not confirm the requested platform relay port")
	}
	cert, tlsKey, pin, err := createIdentity(endpoint.Hostname())
	if err != nil {
		return err
	}
	defer clear(tlsKey)
	var seed [32]byte
	defer clear(seed[:])
	if _, err = rand.Read(seed[:]); err != nil {
		return err
	}
	signing := ExchangeKey(seed[:])
	defer clear(signing)
	proof := EnrollmentProof{Node: plan.Node, Pin: pin, Public: signing.Public().(ed25519.PublicKey)}
	// Platform nodes only accept tickets. Never create a reusable access
	// credential that bypasses the platform quota and approval checks.
	if !plan.Platform {
		var access [32]byte
		defer clear(access[:])
		if _, err = rand.Read(access[:]); err != nil {
			return err
		}
		proof.Access = hex.EncodeToString(access[:])
	}
	proof.Signature = ed25519.Sign(signing, proof.Payload(token, plan.Issuer, plan.Address))
	config, err := json.Marshal(setup)
	if err != nil {
		return err
	}
	files := map[string][]byte{"config.json": config, "tickets": []byte(plan.TicketKeys), "usage": []byte(hex.EncodeToString(seed[:])), "cert.pem": cert, "key.pem": tlsKey}
	if !plan.Platform {
		files["access"] = []byte(proof.Access)
	}
	for name, data := range files {
		if err = os.WriteFile(filepath.Join(stage, name), data, 0600); err != nil {
			return err
		}
	}
	if _, err = ReadTicketKeys(filepath.Join(stage, "tickets")); err != nil {
		return err
	}
	if _, err = enrollCall(ctx, client, server, token, 0, &proof); err != nil {
		return err
	}
	keep = true
	if err = os.Rename(stage, final); err != nil {
		return fmt.Errorf("registration completed, credentials retained at %s: %w", stage, err)
	}
	return nil
}
