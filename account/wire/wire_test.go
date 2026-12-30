package wire

import (
	"bytes"
	"context"
	"crypto/ecdh"
	"crypto/ed25519"
	"encoding/json"
	"errors"
	"net/http"
	"strings"
	"testing"
	"time"
)

func TestIdentifiers(t *testing.T) {
	if got := requireValue(NormalizeUUID(strings.ToUpper(fixtureHost)))(t); got != fixtureHost || !ValidDeviceUUID(got) {
		t.Fatal("UUID normalization failed")
	}
	if ValidDeviceUUID("5f6599e7-28c7-43e7-1c53-3694016caf79") {
		t.Fatal("accepted a device UUID outside the RFC variant")
	}
	nid := requireValue(ParseAccountAddress("QD:123-456 789"))(t)
	if requireValue(FormatAccountAddress(nid))(t) != "qd:123456789" ||
		requireValue(FormatNID(nid))(t) != "123 456 789" {
		t.Fatal("device ID did not normalize and display canonically")
	}
	if _, err := ParseNID("023 456 789"); err == nil {
		t.Fatal("accepted an out-of-range device ID")
	}
	if _, err := DecodeB64U("AQ\n"); err == nil {
		t.Fatal("accepted a line break inside b64u")
	}
	if _, err := DecodeB64U("AR"); err == nil {
		t.Fatal("accepted nonzero padding bits in b64u")
	}
	if !ValidServerID(fixtureIssuer) || !ValidKID("t1") || !ValidRelayNodeID("r1") ||
		!ValidSessionID("s_"+EncodeB64U(testSeed("session")[:16])) {
		t.Fatal("rejected a defined identifier")
	}
}

func TestCertificateChecksSignatureOverTransmittedJSON(t *testing.T) {
	signer, device := testKey("cert signer"), testKey("viewer device")
	claims := certClaims(fixtureViewer, "ios", testPublicKey(device))
	payload := requireValue(json.Marshal(claims))(t)
	var fields map[string]json.RawMessage
	if err := json.Unmarshal(payload, &fields); err != nil {
		t.Fatal(err)
	}
	transmitted := requireValue(json.Marshal(fields))(t)
	if bytes.Equal(payload, transmitted) {
		t.Fatal("test requires a differently ordered payload")
	}
	token := CertificatePrefix + "." + EncodeB64U(transmitted) + "." +
		EncodeB64U(ed25519.Sign(signer, labeled(certificateLabel, transmitted)))
	keys := map[string]ed25519.PublicKey{claims.KID: testPublicKey(signer)}
	if requireValue(ParseCertificate(token))(t) != claims ||
		requireValue(VerifyCertificate(token, keys, fixtureIssuer, fixtureNow))(t) != claims {
		t.Fatal("certificate claims changed")
	}
	for _, invalid := range []string{
		changeSignature(token),
		"QDT1" + token[len(CertificatePrefix):],
		token + strings.Repeat("A", MaxSignedTokenBytes),
	} {
		if _, err := VerifyCertificate(invalid, keys, fixtureIssuer, fixtureNow); err == nil {
			t.Fatal("accepted an invalid certificate envelope")
		}
	}
	if _, err := VerifyCertificate(token, keys, strings.Repeat("a", 32), fixtureNow); err == nil {
		t.Fatal("accepted a foreign issuer")
	}
	if _, err := VerifyCertificate(token, nil, fixtureIssuer, fixtureNow); err == nil {
		t.Fatal("accepted an unknown signing key")
	}
}

func TestCertificateClockTolerance(t *testing.T) {
	signer := testKey("cert signer")
	claims := certClaims(fixtureViewer, "ios", testPublicKey(testKey("viewer device")))
	token := requireValue(SignCertificate(claims, signer))(t)
	keys := map[string]ed25519.PublicKey{claims.KID: testPublicKey(signer)}
	for _, check := range []struct {
		unix  int64
		valid bool
	}{
		{claims.IssuedAt - 301, false},
		{claims.IssuedAt - 300, true},
		{claims.ExpiresAt + 300, true},
		{claims.ExpiresAt + 301, false},
	} {
		_, err := VerifyCertificate(token, keys, fixtureIssuer, time.Unix(check.unix, 0))
		if (err == nil) != check.valid {
			t.Errorf("certificate validity incorrect at %d", check.unix)
		}
	}
}

func TestRequestSignatureBindsRequestBytes(t *testing.T) {
	key := testKey("viewer device")
	body := []byte(fixtureBody)
	headers := requireValue(SignRequest("post", fixtureURI, fixtureViewer, body, key, fixtureNow))(t)
	publicKey := testPublicKey(key)
	transport := make(http.Header)
	headers.Set(transport)
	if requireValue(ReadRequestHeaders(transport))(t) != headers {
		t.Fatal("signed HTTP headers changed")
	}
	if err := VerifyRequest("POST", fixtureURI, body, headers, publicKey, fixtureNow); err != nil {
		t.Fatal(err)
	}
	if err := VerifyRequest("POST", strings.Replace(fixtureURI, "%2f", "%2F", 1), body, headers, publicKey, fixtureNow); !errors.Is(err, ErrBadSignature) {
		t.Fatal("signature did not bind the exact query bytes")
	}
	if err := VerifyRequest("POST", fixtureURI, nil, headers, publicKey, fixtureNow); !errors.Is(err, ErrBadSignature) {
		t.Fatal("signature did not bind the exact body bytes")
	}
	if err := VerifyRequest("POST", fixtureURI, body, headers, publicKey, fixtureNow.Add(RequestClockTolerance+time.Second)); !errors.Is(err, ErrClockSkew) {
		t.Fatal("failed to report a stale signed request")
	}
	transport.Add(HeaderNonce, headers.Nonce)
	if _, err := ReadRequestHeaders(transport); !errors.Is(err, ErrBadSignature) {
		t.Fatal("accepted repeated nonce headers")
	}
}

func TestEnrollmentLinkRequiresServerOriginAndTrustedTransport(t *testing.T) {
	token := requireValue(GenerateEnrollmentToken())(t)
	link := EnrollmentLink{ServerURL: "https://desk.example.test:8443", Token: token, CertSHA256: strings.Repeat("a", 64)}
	formatted := requireValue(FormatEnrollmentLink(link, false))(t)
	if requireValue(ParseEnrollmentLink(formatted, false))(t) != link {
		t.Fatal("enrollment link changed")
	}
	for _, malformed := range []string{
		formatted + "#fragment",
		formatted + "&t=" + token,
		EnrollmentLinkPrefix + "s=" + EncodeB64U([]byte(link.ServerURL+"/")) + "&t=" + token,
		EnrollmentLinkPrefix + "s=" + EncodeB64U([]byte("http://desk.example.test")) + "&t=" + token,
	} {
		if _, err := ParseEnrollmentLink(malformed, true); err == nil {
			t.Fatal("accepted an invalid enrollment link")
		}
	}
	link.ServerURL = "http://[::1]:8080"
	loopback := requireValue(FormatEnrollmentLink(link, true))(t)
	if _, err := ParseEnrollmentLink(loopback, false); err == nil {
		t.Fatal("accepted cleartext outside loopback test mode")
	}
	if requireValue(ParseEnrollmentLink(loopback, true))(t) != link {
		t.Fatal("loopback enrollment round trip changed")
	}
}

func TestCodesNormalizeAndCompare(t *testing.T) {
	display := requireValue(GenerateDeviceCode())(t)
	canonical := requireValue(NormalizeDeviceCode(display))(t)
	if len(display) != 9 || display[4] != '-' || canonical != strings.ReplaceAll(display, "-", "") {
		t.Fatal("device code was not grouped or normalized correctly")
	}
	if !EqualSecret(SecretDigits6, "12 34-56", "123456") ||
		!EqualSecret(SecretAlnum6, "ab-c 234", "ABC234") ||
		!EqualSecret(SecretAlnum8, display, strings.ToLower(canonical)) ||
		EqualSecret(SecretAlnum6, "abc234", "ABC235") {
		t.Fatal("verification code comparison gave the wrong result")
	}
	for _, kind := range []SecretKind{SecretDigits6, SecretAlnum6, SecretAlnum8} {
		generated := requireValue(GenerateSecret(kind))(t)
		if requireValue(NormalizeSecret(kind, generated))(t) != generated {
			t.Fatal("generator produced a noncanonical code")
		}
	}
	if _, err := NormalizeDeviceCode("ABC0-DEFG"); err == nil {
		t.Fatal("accepted a character outside the device code alphabet")
	}
	if requireValue(NormalizePassword("  安全测试密码示例 \n"))(t) != "安全测试密码示例" {
		t.Fatal("password normalization changed its UTF-8 content")
	}
	if _, err := NormalizePassword(" seven "); err == nil {
		t.Fatal("accepted a short fixed password")
	}
}

func TestProofOfWorkIsBoundToChallengeAndExpiry(t *testing.T) {
	challenge := POWChallenge{ID: "first", Salt: EncodeB64U(testSeed("pow salt")[:16]),
		Bits: MinPOWBits, ExpiresAt: fixtureNow.Add(POWLifetime).Unix()}
	solution := requireValue(challenge.Solve(context.Background()))(t)
	if !challenge.Verify(solution, fixtureNow) || challenge.Verify(solution, time.Unix(challenge.ExpiresAt, 0)) {
		t.Fatal("proof was not bound to its expiration time")
	}
	changed := solution
	changed.ID = "second"
	if challenge.Verify(changed, fixtureNow) {
		t.Fatal("proof was accepted for another challenge ID")
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err := challenge.Solve(ctx); !errors.Is(err, context.Canceled) {
		t.Fatalf("expected solve cancellation, got %v", err)
	}
}

func TestRelayProbeTicket(t *testing.T) {
	key := testKey("relay signer")
	probe := RelayTicket{Version: 1, KID: "t1", Issuer: fixtureIssuer, Kind: TicketProbe, Node: "r1", DeviceUUID: fixtureViewer, ExpiresAt: fixtureNow.Unix() + 15}
	token := requireValue(SignRelayTicket(probe, key))(t)
	got := requireValue(VerifyRelayTicket(token, map[string]ed25519.PublicKey{"t1": testPublicKey(key)}, fixtureIssuer, "r1", fixtureNow))(t)
	if got != probe || !got.Allows("info", "") || got.AllowsOnlineStatus(fixtureViewer) {
		t.Fatal("bad probe scope")
	}
	for _, op := range []string{"connect", "datagram", "register", "accept", "mux", "info"} {
		if got.Allows(op, fixtureHost) {
			t.Fatal(op)
		}
	}
	probe.Target = fixtureHost
	if _, err := SignRelayTicket(probe, key); err == nil {
		t.Fatal("probe contains a target")
	}
}

func TestRelayTicketAuthorizesOnlyItsRoleAndTarget(t *testing.T) {
	fixtures := makeTicketFixtures(t)
	keys := map[string]ed25519.PublicKey{"t1": testPublicKey(testKey("relay signer"))}
	viewer := requireValue(VerifyRelayTicket(fixtures.Valid["viewer"], keys, fixtureIssuer, "r1", fixtureNow))(t)
	if requireValue(ParseRelayTicket(fixtures.Valid["viewer"]))(t) != viewer ||
		!viewer.Allows("connect", fixtureHost) || !viewer.Allows("datagram", fixtureHost) ||
		viewer.Allows("register", fixtureViewer) || viewer.Allows("accept", fixtureViewer) ||
		viewer.Allows("connect", fixtureViewer) || !viewer.Allows("info", "") ||
		!viewer.AllowsOnlineStatus(fixtureHost) || viewer.AllowsOnlineStatus(fixtureCredential) {
		t.Fatal("viewer ticket did not constrain role or target")
	}
	host := requireValue(VerifyRelayTicket(fixtures.Valid["host"], keys, fixtureIssuer, "r1", fixtureNow))(t)
	if !host.Allows("register", fixtureHost) || !host.Allows("accept", fixtureHost) ||
		host.Allows("register", fixtureViewer) || host.Allows("connect", fixtureViewer) {
		t.Fatal("host ticket did not constrain role or target")
	}
	for name, token := range fixtures.Invalid {
		if _, err := VerifyRelayTicket(token, keys, fixtureIssuer, "r1", fixtureNow); err == nil {
			t.Errorf("accepted %s ticket", name)
		}
	}
}

func TestExchangeRejectsAnyChangeToAuthenticatedHelloBytes(t *testing.T) {
	fixture := makeExchangeFixture(t)
	hello, core, err := ParseHostHello(fixture.H1)
	if err != nil {
		t.Fatal(err)
	}
	host := requireValue(ecdh.X25519().NewPrivateKey(testSeed("host ephemeral")))(t)
	viewer := requireValue(ParseViewerHello(fixture.V1))(t)
	for which, original := range [][]byte{fixture.V1, core} {
		for index := range len(original) {
			changed := bytes.Clone(original)
			changed[index] ^= 1
			v1, h1 := fixture.V1, core
			if which == 0 {
				v1 = changed
			} else {
				h1 = changed
			}
			th1 := requireValue(Transcript1(v1, h1))(t)
			keys := requireValue(DeriveExchangeKeys(host, viewer.Ephemeral, th1))(t)
			if _, err := OpenV2(keys.Viewer, th1, fixture.V2); err == nil {
				t.Fatalf("accepted a ciphertext after transcript input %d changed at byte %d", which, index)
			}
		}
	}
	th1 := requireValue(Transcript1(fixture.V1, core))(t)
	hostKey := testPublicKey(testKey("host device"))
	for index := range len(hello.Signature) {
		changed := hello.Signature
		changed[index] ^= 1
		if VerifyHostProof(hostKey, th1, changed) {
			t.Fatalf("accepted a host signature changed at byte %d", index)
		}
	}
	if _, err := ParseViewerHello(append(fixture.V1, 0)); err == nil {
		t.Fatal("accepted an overlong V1")
	}
	if _, _, err := ParseHostHello(fixture.H1[:len(fixture.H1)-1]); err == nil {
		t.Fatal("accepted a truncated H1")
	}
	if _, err := DeriveExchangeKeys(host, [32]byte{}, th1); err == nil {
		t.Fatal("accepted an all-zero X25519 shared secret")
	}
}

func TestExchangeSecretModeAndDenial(t *testing.T) {
	v1 := ViewerHello{Mode: ExchangeSecret, Target: "123456789"}
	if requireValue(ParseViewerHello(requireValue(v1.MarshalBinary())(t)))(t) != v1 {
		t.Fatal("secret-mode V1 did not retain its numeric target")
	}
	key := [32]byte(testSeed("secret exchange key"))
	th1 := Transcript(testSeed("secret exchange transcript"))
	proof := ViewerProof{Certificate: "fixture", Signature: "fixture",
		Secret: "test fixture", SessionID: "s_" + EncodeB64U(testSeed("session")[:16])}
	v2 := requireValue(SealV2(key, th1, proof))(t)
	if requireValue(OpenV2(key, th1, v2))(t) != proof {
		t.Fatal("secret-mode V2 changed")
	}
	th2 := requireValue(Transcript2(th1, v2))(t)
	denied := HostResult{Reason: ExchangeLocked, RetryAfter: 300}
	h2 := requireValue(SealH2(key, th2, denied))(t)
	if requireValue(OpenH2(key, th2, h2))(t) != denied {
		t.Fatal("host denial result changed")
	}
	v2[0] ^= 1
	changed := requireValue(Transcript2(th1, v2))(t)
	if _, err := OpenH2(key, changed, h2); err == nil {
		t.Fatal("accepted H2 with a changed V2 transcript")
	}
	invalid := requireValue(sealExchange(key, th2, map[string]any{"reason": ExchangeLocked}))(t)
	if _, err := OpenH2(key, th2, invalid); err == nil {
		t.Fatal("accepted an H2 without the required outcome field")
	}
}

func TestAPIRetainsAbsentAndEmptyResponseFields(t *testing.T) {
	reset := requireValue(json.Marshal(EventsResponse{Cursor: 123, Reset: true}))(t)
	empty := requireValue(json.Marshal(EventsResponse{Cursor: 123, Events: []Event{}}))(t)
	if string(reset) != `{"cursor":123,"reset":true}` || string(empty) != `{"cursor":123,"events":[]}` {
		t.Fatal("events reset no longer differs from an empty event list")
	}
	directory := requireValue(json.Marshal(DirectoryDevice{UUID: fixtureHost, Online: false}))(t)
	if bytes.Contains(directory, []byte(`"sharing"`)) {
		t.Fatal("offline device reported live state")
	}
}
