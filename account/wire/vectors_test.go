package wire

import (
	"bytes"
	"context"
	"crypto/ecdh"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"flag"
	"os"
	"strings"
	"testing"
	"time"
)

var updateVectors = flag.Bool("update", false, "regenerate deterministic wire fixtures")

const (
	fixtureIssuer     = "c0d429060d9642c3a11d9e715beb09b8"
	fixtureAccount    = "81fec81b-6a90-484a-aaaa-47ef768b70ed"
	fixtureViewer     = "e4144deb-5efc-4c0e-a5c5-8c813b005098"
	fixtureHost       = "5f6599e7-28c7-43e7-ac53-3694016caf79"
	fixtureCredential = "a2b6d97a-9354-4bac-ac41-da4b099568fd"
	fixtureBody       = `{"ping":true}`
	fixtureURI        = "/api/v1/device/cert?alpha=%2f&beta=one+two"
)

var fixtureNow = time.Unix(1764460800, 0).UTC()

func testSeed(label string) []byte {
	digest := sha256.Sum256([]byte("QuietDesk public test fixture: " + label))
	return digest[:]
}

func testKey(label string) ed25519.PrivateKey {
	return ed25519.NewKeyFromSeed(testSeed(label))
}

func testPublicKey(key ed25519.PrivateKey) ed25519.PublicKey {
	return key.Public().(ed25519.PublicKey)
}

func must[T any](t *testing.T, value T, err error) T {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
	return value
}

func requireValue[T any](value T, err error) func(*testing.T) T {
	return func(t *testing.T) T {
		t.Helper()
		return must(t, value, err)
	}
}

func certClaims(device, platform string, publicKey ed25519.PublicKey) Certificate {
	return Certificate{
		Version: 1, KID: "c1", Issuer: fixtureIssuer, AccountID: fixtureAccount, DeviceUUID: device,
		NID: 123456789, Name: "测试设备", Platform: platform, SignPub: EncodeB64U(publicKey),
		IssuedAt: fixtureNow.Unix(), ExpiresAt: fixtureNow.Add(7 * 24 * time.Hour).Unix(),
	}
}

type ticketFixtures struct {
	Issuer  string            `json:"issuer"`
	Node    string            `json:"node"`
	Now     int64             `json:"now"`
	Keys    map[string]string `json:"keys"`
	Valid   map[string]string `json:"valid"`
	Invalid map[string]string `json:"invalid"`
}

func makeTicketFixtures(t *testing.T) ticketFixtures {
	t.Helper()
	ticketKey := testKey("relay signer")
	host := RelayTicket{Version: 1, KID: "t1", Issuer: fixtureIssuer, Kind: TicketHost, Node: "r1",
		DeviceUUID: fixtureHost, ExpiresAt: fixtureNow.Add(24 * time.Hour).Unix()}
	viewer := host
	viewer.Kind, viewer.DeviceUUID, viewer.Target, viewer.ExpiresAt = TicketViewer, fixtureViewer, fixtureHost, fixtureNow.Add(5*time.Minute).Unix()
	first := requireValue(SignRelayTicket(viewer, ticketKey))(t)
	makeSigned := func(update func(*RelayTicket)) string {
		claims := viewer
		update(&claims)
		return requireValue(signToken(RelayTicketPrefix, relayTicketLabel, claims, ticketKey))(t)
	}
	return ticketFixtures{
		Issuer: fixtureIssuer, Node: "r1", Now: fixtureNow.Unix(),
		Keys:  map[string]string{"t1": EncodeB64U(testPublicKey(ticketKey))},
		Valid: map[string]string{"host": requireValue(SignRelayTicket(host, ticketKey))(t), "viewer": first},
		Invalid: map[string]string{
			"badSignature":        changeSignature(first),
			"expired":             makeSigned(func(claims *RelayTicket) { claims.ExpiresAt = fixtureNow.Unix() - 1 }),
			"hostWithTarget":      makeSigned(func(claims *RelayTicket) { claims.Kind = TicketHost }),
			"unknownKID":          makeSigned(func(claims *RelayTicket) { claims.KID = "t2" }),
			"viewerWithoutTarget": makeSigned(func(claims *RelayTicket) { claims.Target = "" }),
			"wrongIssuer":         makeSigned(func(claims *RelayTicket) { claims.Issuer = strings.Repeat("0", 32) }),
			"wrongKind":           makeSigned(func(claims *RelayTicket) { claims.Kind = "other" }),
			"wrongNode":           makeSigned(func(claims *RelayTicket) { claims.Node = "r2" }),
		},
	}
}

func changeSignature(token string) string {
	index := strings.LastIndexByte(token, '.') + 1
	replacement := "A"
	if token[index] == 'A' {
		replacement = "B"
	}
	return token[:index] + replacement + token[index+1:]
}

type exchangeFixture struct {
	V1  []byte `json:"v1"`
	H1  []byte `json:"h1"`
	V2  []byte `json:"v2"`
	H2  []byte `json:"h2"`
	TH1 string `json:"th1"`
	TH2 string `json:"th2"`
	KV  string `json:"kV"`
	KH  string `json:"kH"`
}

func makeExchangeFixture(t *testing.T) exchangeFixture {
	t.Helper()
	certKey, hostKey, viewerKey := testKey("cert signer"), testKey("host device"), testKey("viewer device")
	hostCert := requireValue(SignCertificate(certClaims(fixtureHost, "macos", testPublicKey(hostKey)), certKey))(t)
	viewerCert := requireValue(SignCertificate(certClaims(fixtureViewer, "ios", testPublicKey(viewerKey)), certKey))(t)

	curve := ecdh.X25519()
	viewer := requireValue(curve.NewPrivateKey(testSeed("viewer ephemeral")))(t)
	host := requireValue(curve.NewPrivateKey(testSeed("host ephemeral")))(t)
	viewerHello := ViewerHello{
		Mode: ExchangeAccount, Target: fixtureHost,
		Ephemeral: [32]byte(viewer.PublicKey().Bytes()), Nonce: [16]byte(testSeed("viewer nonce")[:16]),
	}
	hostHello := HostHello{
		Certificate: hostCert,
		Ephemeral:   [32]byte(host.PublicKey().Bytes()), Nonce: [16]byte(testSeed("host nonce")[:16]),
	}

	v1 := requireValue(viewerHello.MarshalBinary())(t)
	if parsed := requireValue(ParseViewerHello(v1))(t); parsed != viewerHello {
		t.Fatal("V1 round trip changed")
	}
	core := requireValue(hostHello.Core())(t)
	th1 := requireValue(Transcript1(v1, core))(t)
	hostHello.Signature = requireValue(SignHostProof(hostKey, th1))(t)
	h1 := requireValue(hostHello.MarshalBinary())(t)
	parsed, receivedCore, err := ParseHostHello(h1)
	if err != nil || parsed != hostHello || !bytes.Equal(receivedCore, core) {
		t.Fatal("H1 round trip changed")
	}
	certKeys := map[string]ed25519.PublicKey{"c1": testPublicKey(certKey)}
	peerCert := requireValue(VerifyCertificate(parsed.Certificate, certKeys, fixtureIssuer, fixtureNow))(t)
	peerPublic := requireValue(peerCert.PublicKey())(t)
	if peerCert.DeviceUUID != viewerHello.Target || !VerifyHostProof(peerPublic, th1, parsed.Signature) {
		t.Fatal("host proof does not identify the targeted device")
	}

	viewerKeys := requireValue(DeriveExchangeKeys(viewer, hostHello.Ephemeral, th1))(t)
	hostKeys := requireValue(DeriveExchangeKeys(host, viewerHello.Ephemeral, th1))(t)
	if viewerKeys != hostKeys || viewerKeys.Viewer == viewerKeys.Host {
		t.Fatal("peers did not derive the same distinct directional keys")
	}
	viewerSignature := requireValue(SignViewerProof(viewerKey, th1))(t)
	proof := ViewerProof{Certificate: viewerCert, Signature: viewerSignature}
	v2 := requireValue(SealV2(viewerKeys.Viewer, th1, proof))(t)
	receivedProof := requireValue(OpenV2(hostKeys.Viewer, th1, v2))(t)
	peerCert = requireValue(VerifyCertificate(receivedProof.Certificate, certKeys, fixtureIssuer, fixtureNow))(t)
	peerPublic = requireValue(peerCert.PublicKey())(t)
	if receivedProof != proof || peerCert.DeviceUUID != fixtureViewer || !VerifyViewerProof(peerPublic, th1, receivedProof.Signature) {
		t.Fatal("viewer proof did not survive V2")
	}

	th2 := requireValue(Transcript2(th1, v2))(t)
	credential := Credential{ID: fixtureCredential, Key: EncodeB64U(testSeed("credential")), Scope: ScopeFull,
		ExpiresAt: fixtureNow.Add(12 * time.Hour).Unix()}
	result := HostResult{OK: true, Credential: &credential}
	h2 := requireValue(SealH2(hostKeys.Host, th2, result))(t)
	receivedResult := requireValue(OpenH2(viewerKeys.Host, th2, h2))(t)
	if !receivedResult.OK || receivedResult.Credential == nil || *receivedResult.Credential != credential {
		t.Fatal("credential did not survive H2")
	}
	return exchangeFixture{
		V1: v1, H1: h1, V2: v2, H2: h2, TH1: hex.EncodeToString(th1[:]), TH2: hex.EncodeToString(th2[:]),
		KV: hex.EncodeToString(viewerKeys.Viewer[:]), KH: hex.EncodeToString(viewerKeys.Host[:]),
	}
}

func TestVectors(t *testing.T) {
	certKey := testKey("cert signer")
	device := testKey("viewer device")
	claims := certClaims(fixtureViewer, "ios", testPublicKey(device))
	cert := requireValue(SignCertificate(claims, certKey))(t)
	req := requireValue(SignRequestWithEntropy("POST", fixtureURI, fixtureViewer, []byte(fixtureBody), device, fixtureNow,
		bytes.NewReader(testSeed("request nonce"))))(t)
	link := requireValue(FormatEnrollmentLink(EnrollmentLink{
		ServerURL: "https://desk.example.test", Token: EncodeB64U(testSeed("enrollment token")),
		CertSHA256: hex.EncodeToString(testSeed("leaf fingerprint")),
	}, false))(t)
	challenge := POWChallenge{
		ID: "fixture", Salt: EncodeB64U(testSeed("pow salt")[:16]), Bits: MinPOWBits, ExpiresAt: fixtureNow.Add(POWLifetime).Unix(),
	}
	solution := requireValue(challenge.Solve(context.Background()))(t)
	values := map[string]any{
		"certificate": map[string]any{
			"token": cert, "publicKey": EncodeB64U(testPublicKey(certKey)), "claims": claims, "now": fixtureNow.Unix(),
		},
		"request": map[string]any{
			"method": "POST", "uri": fixtureURI, "body": fixtureBody, "device": req.Device,
			"time": req.Time, "nonce": req.Nonce, "signature": req.Signature, "publicKey": claims.SignPub,
		},
		"enrollmentLink": link,
		"proofOfWork":    map[string]any{"challenge": challenge, "solution": solution},
		"tickets":        makeTicketFixtures(t),
		"qdax1":          makeExchangeFixture(t),
	}
	current := requireValue(json.MarshalIndent(values, "", "  "))(t)
	current = append(current, '\n')
	path := "testdata/vectors.json"
	if *updateVectors {
		if err := os.WriteFile(path, current, 0644); err != nil {
			t.Fatal(err)
		}
		return
	}
	saved := requireValue(os.ReadFile(path))(t)
	if !bytes.Equal(saved, current) {
		t.Fatal("wire fixtures changed; regenerate them only for an intentional format update")
	}
}
