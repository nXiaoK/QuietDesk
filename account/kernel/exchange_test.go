package kernel

import (
	"bytes"
	"context"
	"crypto/ecdh"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/binary"
	"fmt"
	"io"
	"net"
	"slices"
	"testing"
	"time"

	"quietdesk/account/wire"
)

const fixtureIssuer = "12345678123456781876543218765432"
const fixtureAccount = "10000000-0000-4000-8000-010101010101"
const otherAccount = "10000000-0000-4000-8000-020202020202"

type exchangeFixture struct {
	clock   *manualClock
	public  ed25519.PublicKey
	private ed25519.PrivateKey
}

func newExchangeFixture(t *testing.T) exchangeFixture {
	t.Helper()
	pub, private := newServerKeys(t)
	return exchangeFixture{clock: &manualClock{current: time.Now().Truncate(time.Second)}, public: pub, private: private}
}

func (f exchangeFixture) kernel(t *testing.T, account string, lifetime time.Duration) *Kernel {
	t.Helper()
	options := testOptions(t)
	options.Clock = f.clock
	options.Foreground = true
	k, err := Open(options)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(k.Close)
	k.mu.Lock()
	defer k.mu.Unlock()
	k.client = k.configuredClient("http://127.0.0.1:1", "", 0)
	k.phase = LoggedIn
	k.state.Info = wire.ServerInfo{ServerID: fixtureIssuer, CertKeys: []wire.SigningKey{{KID: "key1", Pub: wire.EncodeB64U(f.public)}}}
	k.state.Account = &wire.AccountSummary{ID: account, Username: "fixture", DisplayName: "Fixture account"}
	k.state.Device = wire.DeviceSummary{UUID: k.state.Identity.UUID, NID: 123456789, Name: "Fixture"}
	k.host = HostStatus{Sharing: true, Port: 5908}
	exp := f.clock.Now().Add(lifetime).Unix()
	k.state.Certificate = f.cert(t, k, fixtureIssuer, exp)
	k.state.CertExp = exp
	k.refreshLocked()
	return k
}

func (f exchangeFixture) cert(t *testing.T, k *Kernel, issuer string, expires int64) string {
	t.Helper()
	return f.signCert(t, k, issuer, expires, f.private)
}

func (f exchangeFixture) signCert(t *testing.T, k *Kernel, issuer string, expires int64, issuerKey ed25519.PrivateKey) string {
	t.Helper()
	cert, err := wire.SignCertificate(wire.Certificate{Version: 1, KID: "key1", Issuer: issuer, AccountID: k.state.Account.ID,
		DeviceUUID: k.state.Identity.UUID, NID: k.state.Device.NID, Name: k.state.Device.Name, Platform: "macos",
		SignPub: k.state.Identity.register(DeviceMetadata{}).SignPub, IssuedAt: f.clock.Now().Add(-time.Hour).Unix(), ExpiresAt: expires}, issuerKey)
	if err != nil {
		t.Fatal(err)
	}
	return cert
}

func startExchange(t *testing.T, viewer, host *Kernel) (ExchangeStart, ExchangeStart, []byte) {
	t.Helper()
	viewerStart, err := viewer.ViewerStart("account", host.Snapshot().Device.UUID)
	if err != nil {
		t.Fatal(err)
	}
	hostStart, err := host.HostStart()
	if err != nil {
		t.Fatal(err)
	}
	h1, err := host.HostStep(t.Context(), hostStart.Session, viewerStart.Send)
	if err != nil {
		t.Fatal(err)
	}
	return viewerStart, hostStart, h1.Send
}

func newCredential(t *testing.T, decision *ExchangeDecision) ExchangeCredential {
	t.Helper()
	key := make([]byte, 32)
	if _, err := rand.Read(key); err != nil {
		t.Fatal(err)
	}
	return ExchangeCredential{ID: "a210dfb7-08e0-453f-a43b-18d05e566892", Key: key, Scope: decision.Scope, ExpiresAt: decision.ExpiresAt}
}

func TestAccountExchangeAcrossMemoryPipe(t *testing.T) {
	f := newExchangeFixture(t)
	viewer, host := f.kernel(t, fixtureAccount, time.Hour), f.kernel(t, fixtureAccount, 2*time.Hour)
	left, right := net.Pipe()
	defer left.Close()
	defer right.Close()
	deadline := time.Now().Add(4 * time.Second)
	_ = left.SetDeadline(deadline)
	_ = right.SetDeadline(deadline)
	read := func(conn net.Conn) ([]byte, error) {
		var n uint16
		if err := binary.Read(conn, binary.BigEndian, &n); err != nil {
			return nil, err
		}
		data := make([]byte, n)
		_, err := io.ReadFull(conn, data)
		return data, err
	}
	write := func(conn net.Conn, frame []byte) error {
		if err := binary.Write(conn, binary.BigEndian, uint16(len(frame))); err != nil {
			return err
		}
		_, err := conn.Write(frame)
		return err
	}
	type grant struct {
		credential ExchangeCredential
		err        error
	}
	done := make(chan grant, 1)
	go func() {
		var own ExchangeCredential
		err := func() error {
			s, err := host.HostStart()
			if err != nil {
				return err
			}
			v1, err := read(right)
			if err != nil {
				return err
			}
			h1, err := host.HostStep(context.Background(), s.Session, v1)
			if err != nil {
				return err
			}
			if err = write(right, h1.Send); err != nil {
				return err
			}
			v2, err := read(right)
			if err != nil {
				return err
			}
			decision, err := host.HostStep(context.Background(), s.Session, v2)
			if err != nil {
				return err
			}
			key := make([]byte, 32)
			if _, err = rand.Read(key); err != nil {
				return err
			}
			own = ExchangeCredential{ID: "efe25900-25ed-4fff-a135-9908a5ba6080", Key: key, Scope: decision.Decision.Scope, ExpiresAt: decision.Decision.ExpiresAt}
			h2, err := host.HostFinish(s.Session, true, &own)
			if err != nil {
				return err
			}
			return write(right, h2.Send)
		}()
		done <- grant{own, err}
	}()
	s, err := viewer.ViewerStart("account", host.Snapshot().Device.UUID)
	if err != nil {
		t.Fatal(err)
	}
	if err = write(left, s.Send); err != nil {
		t.Fatal(err)
	}
	h1, err := read(left)
	if err != nil {
		t.Fatal(err)
	}
	v2, err := viewer.ViewerStep(t.Context(), s.Session, h1)
	if err != nil {
		t.Fatal(err)
	}
	if err = write(left, v2.Send); err != nil {
		t.Fatal(err)
	}
	h2, err := read(left)
	if err != nil {
		t.Fatal(err)
	}
	result, err := viewer.ViewerStep(t.Context(), s.Session, h2)
	if err != nil || !result.Done || result.Result == nil || !result.Result.OK {
		t.Fatalf("exchange result %v", err)
	}
	expected := <-done
	cred := result.Result.Credential
	if expected.err != nil || cred == nil || cred.ID != expected.credential.ID || !bytes.Equal(cred.Key, expected.credential.Key) ||
		cred.Scope != wire.ScopeFull || cred.ExpiresAt != f.clock.Now().Add(time.Hour).Unix() {
		t.Fatalf("credential or lifetime differs across exchange: %v", expected.err)
	}
}

func TestUnattendedPINExchange(t *testing.T) {
	for _, scenario := range []string{"legacy", "required", "invalid", "locked", "approved"} {
		t.Run(scenario, func(t *testing.T) {
			f := newExchangeFixture(t)
			viewer, host := f.kernel(t, fixtureAccount, time.Hour), f.kernel(t, fixtureAccount, time.Hour)
			var pin *string
			if scenario != "legacy" {
				value := ""
				if scenario != "required" {
					value = fmt.Sprintf("%06d", 42)
				}
				pin = &value
			}
			start, err := viewer.ViewerStartWithPIN("account", host.Snapshot().Device.UUID, pin)
			if err != nil {
				t.Fatal(err)
			}
			listen, err := host.HostStart()
			if err != nil {
				t.Fatal(err)
			}
			h1, err := host.HostStep(t.Context(), listen.Session, start.Send)
			if err != nil {
				t.Fatal(err)
			}
			v2, err := viewer.ViewerStep(t.Context(), start.Session, h1.Send)
			if err != nil {
				t.Fatal(err)
			}
			decision, err := host.HostStep(t.Context(), listen.Session, v2.Send)
			if err != nil || decision.Decision == nil || !decision.Decision.Peer.SameAccount ||
				(pin == nil) != (decision.Decision.UnattendedPIN == nil) ||
				pin != nil && *decision.Decision.UnattendedPIN != *pin {
				t.Fatal("Invalid same-account PIN decision")
			}
			reason := map[string]wire.ExchangeReason{
				"required": wire.ExchangePINRequired,
				"invalid":  wire.ExchangePINInvalid,
				"locked":   wire.ExchangePINLocked,
			}[scenario]
			var h2 ExchangeStep
			switch scenario {
			case "legacy":
				h2, err = host.HostFinish(listen.Session, false, nil)
				reason = wire.ExchangeDenied
			case "approved":
				credential := newCredential(t, decision.Decision)
				h2, err = host.HostFinish(listen.Session, true, &credential)
			default:
				h2, err = host.HostFinishWithRejection(t.Context(), listen.Session, false, nil, reason)
			}
			if err != nil {
				t.Fatal(err)
			}
			result, err := viewer.ViewerStep(t.Context(), start.Session, h2.Send)
			if err != nil || !result.Done || result.Result == nil ||
				result.Result.OK != (scenario == "approved") || result.Result.Reason != reason ||
				scenario == "approved" && (result.Result.Credential == nil || result.Result.Credential.Scope != wire.ScopeFull) {
				t.Fatal("Invalid authenticated PIN outcome")
			}
		})
	}
}

func TestViewerWithholdsProofWhenHostHelloFails(t *testing.T) {
	for _, scenario := range []string{"format", "certificate", "issuer", "expiry", "target", "account", "proof", "revoked"} {
		t.Run(scenario, func(t *testing.T) {
			f := newExchangeFixture(t)
			account := fixtureAccount
			if scenario == "account" {
				account = otherAccount
			}
			viewer, host := f.kernel(t, fixtureAccount, time.Hour), f.kernel(t, account, time.Hour)
			start, _, h1 := startExchange(t, viewer, host)
			switch scenario {
			case "format":
				h1 = h1[:10]
			case "proof":
				h1[len(h1)-1] ^= 1
			case "revoked":
				viewer.mu.Lock()
				viewer.state.Revocations = map[string]int64{host.Snapshot().Device.UUID: f.clock.Now().Unix()}
				viewer.mu.Unlock()
			case "certificate", "issuer", "expiry", "target":
				edited, _, err := wire.ParseHostHello(h1)
				if err != nil {
					t.Fatal(err)
				}
				switch scenario {
				case "certificate":
					_, other := newServerKeys(t)
					edited.Certificate = f.signCert(t, host, fixtureIssuer, host.state.CertExp, other)
				case "issuer":
					edited.Certificate = f.cert(t, host, "98765432987654329876543298765432", host.state.CertExp)
				case "expiry":
					edited.Certificate = f.cert(t, host, fixtureIssuer, f.clock.Now().Add(-time.Second).Unix())
				case "target":
					wrong := f.kernel(t, fixtureAccount, time.Hour)
					edited.Certificate = wrong.state.Certificate
				}
				core, err := edited.Core()
				if err != nil {
					t.Fatal(err)
				}
				th1, err := wire.Transcript1(start.Send, core)
				if err != nil {
					t.Fatal(err)
				}
				edited.Signature, err = wire.SignHostProof(host.state.Identity.privateKey(), th1)
				if err != nil {
					t.Fatal(err)
				}
				h1, err = edited.MarshalBinary()
				if err != nil {
					t.Fatal(err)
				}
			}
			result, err := viewer.ViewerStep(t.Context(), start.Session, h1)
			if err != errHandshake || len(result.Send) != 0 {
				t.Fatal("viewer disclosed a proof on an invalid host hello")
			}
		})
	}
}

func rawViewer(t *testing.T, viewer, host *Kernel, mode wire.ExchangeMode, damageProof bool) (ExchangeStart, wire.ExchangeKeys, wire.Transcript, ExchangeStep) {
	t.Helper()
	target := host.Snapshot().Device.UUID
	if mode == wire.ExchangeSecret {
		target = "123456789"
	}
	e, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	v1, err := (wire.ViewerHello{Mode: mode, Target: target, Ephemeral: [32]byte(e.PublicKey().Bytes())}).MarshalBinary()
	if err != nil {
		t.Fatal(err)
	}
	hs, err := host.HostStart()
	if err != nil {
		t.Fatal(err)
	}
	step, err := host.HostStep(t.Context(), hs.Session, v1)
	if err != nil {
		t.Fatal(err)
	}
	h1, core, err := wire.ParseHostHello(step.Send)
	if err != nil {
		t.Fatal(err)
	}
	th1, err := wire.Transcript1(v1, core)
	if err != nil {
		t.Fatal(err)
	}
	keys, err := wire.DeriveExchangeKeys(e, h1.Ephemeral, th1)
	if err != nil {
		t.Fatal(err)
	}
	key := viewer.state.Identity.privateKey()
	defer clear(key)
	proof, err := wire.SignViewerProof(key, th1)
	if err != nil {
		t.Fatal(err)
	}
	if damageProof {
		proof = proof[1:]
	}
	v2, err := wire.SealV2(keys.Viewer, th1, wire.ViewerProof{Certificate: viewer.state.Certificate, Signature: proof})
	if err != nil {
		t.Fatal(err)
	}
	th2, err := wire.Transcript2(th1, v2)
	if err != nil {
		t.Fatal(err)
	}
	step, err = host.HostStep(t.Context(), hs.Session, v2)
	if err != nil {
		t.Fatal(err)
	}
	return hs, keys, th2, step
}

func TestHostRejectsAuthenticatedFailuresAndDenial(t *testing.T) {
	for _, reason := range []wire.ExchangeReason{wire.ExchangeUntrusted, wire.ExchangeUnsupported, wire.ExchangeNotAllowed, wire.ExchangeDenied} {
		t.Run(string(reason), func(t *testing.T) {
			f := newExchangeFixture(t)
			account := fixtureAccount
			if reason == wire.ExchangeNotAllowed {
				account = otherAccount
			}
			viewer, host := f.kernel(t, account, time.Hour), f.kernel(t, fixtureAccount, time.Hour)
			mode := wire.ExchangeAccount
			if reason == wire.ExchangeUnsupported {
				mode = wire.ExchangeSecret
				if _, err := viewer.ViewerStart("code", host.Snapshot().Device.UUID); err != ErrInvalid {
					t.Fatal("viewer accepted unsupported code mode")
				}
			}
			if reason == wire.ExchangeDenied {
				yes := true
				if _, err := host.SetSettings(SettingsPatch{ConfirmAccountDirect: &yes}); err != nil {
					t.Fatal(err)
				}
			}
			s, keys, th2, step := rawViewer(t, viewer, host, mode, reason == wire.ExchangeUntrusted)
			if reason == wire.ExchangeDenied {
				if step.Decision == nil || step.Decision.Action != "confirm" {
					t.Fatal("host skipped requested local approval")
				}
				var err error
				step, err = host.HostFinish(s.Session, false, nil)
				if err != nil {
					t.Fatal(err)
				}
				if step.Rejected != nil {
					t.Fatal("host finish did not match its transport contract")
				}
			} else if step.Rejected == nil || step.Rejected.Reason != reason {
				t.Fatalf("bridge omitted reason %q", reason)
			}
			result, err := wire.OpenH2(keys.Host, th2, step.Send)
			if err != nil || !step.Done || result.OK || result.Reason != reason {
				t.Fatalf("wrong encrypted outcome for %q: %v", reason, err)
			}
		})
	}
}

func TestHostDecisionLifetimeUsesCorrectedClock(t *testing.T) {
	f := newExchangeFixture(t)
	const viewerCertificateLifetime = 37 * time.Minute
	viewer := f.kernel(t, fixtureAccount, viewerCertificateLifetime)
	host := f.kernel(t, fixtureAccount, 2*time.Hour)
	const clockCorrection = 6*time.Minute + 237*time.Millisecond + 500*time.Microsecond
	host.client.offset.Store(int64(clockCorrection))

	session, keys, transcript, step := rawViewer(t, viewer, host, wire.ExchangeAccount, false)
	decision := step.Decision
	if decision == nil {
		t.Fatalf("host omitted the decision: %+v", step.Rejected)
	}
	if want := (viewerCertificateLifetime - clockCorrection).Milliseconds(); decision.ExpiresInMS != want {
		t.Fatalf("host decision lifetime = %d ms, want %d ms", decision.ExpiresInMS, want)
	}
	if want := f.clock.Now().Add(viewerCertificateLifetime).Unix(); decision.ExpiresAt != want {
		t.Fatalf("host decision expiry = %d, want viewer certificate expiry %d", decision.ExpiresAt, want)
	}

	credential := newCredential(t, decision)
	finished, err := host.HostFinish(session.Session, true, &credential)
	if err != nil {
		t.Fatal(err)
	}
	result, err := wire.OpenH2(keys.Host, transcript, finished.Send)
	if err != nil || !result.OK || result.Credential == nil || result.Credential.ExpiresAt != decision.ExpiresAt {
		t.Fatal("H2 did not preserve the absolute credential expiry")
	}
}

func TestExchangeFrameTamperingAndExpiry(t *testing.T) {
	f := newExchangeFixture(t)
	viewer, host := f.kernel(t, fixtureAccount, time.Hour), f.kernel(t, fixtureAccount, time.Hour)
	for i := 1; i <= 4; i++ {
		start, err := viewer.ViewerStart("account", host.Snapshot().Device.UUID)
		if err != nil {
			t.Fatal(err)
		}
		target, err := host.HostStart()
		if err != nil {
			t.Fatal(err)
		}
		v1 := slices.Clone(start.Send)
		if i == 1 {
			v1[36] ^= 1
		}
		h1, err := host.HostStep(t.Context(), target.Session, v1)
		if err != nil {
			t.Fatal(err)
		}
		if i == 2 {
			h1.Send[len(h1.Send)-1] ^= 1
		}
		v2, err := viewer.ViewerStep(t.Context(), start.Session, h1.Send)
		if i <= 2 {
			if err != errHandshake || len(v2.Send) != 0 {
				t.Fatal("tampered hello reached the proof stage")
			}
			continue
		}
		if err != nil {
			t.Fatal(err)
		}
		if i == 3 {
			v2.Send[len(v2.Send)-1] ^= 1
		}
		decision, err := host.HostStep(t.Context(), target.Session, v2.Send)
		if i == 3 {
			if err != errHandshake || decision.Decision != nil {
				t.Fatal("tampered viewer proof reached approval")
			}
			continue
		}
		if err != nil {
			t.Fatal(err)
		}
		credential := newCredential(t, decision.Decision)
		h2, err := host.HostFinish(target.Session, true, &credential)
		if err != nil {
			t.Fatal(err)
		}
		h2.Send[len(h2.Send)-1] ^= 1
		if output, err := viewer.ViewerStep(t.Context(), start.Session, h2.Send); err != errHandshake || output.Result != nil {
			t.Fatal("tampered result exposed a credential")
		}
	}
	v, _, h1 := startExchange(t, viewer, host)
	waitFor(t, func() bool { return f.clock.waitCount(exchangeLifetime) > 1 })
	f.clock.advance(exchangeLifetime)
	waitFor(t, func() bool {
		viewer.mu.Lock()
		defer viewer.mu.Unlock()
		return len(viewer.exchanges) == 0
	})
	if _, err := viewer.ViewerStep(t.Context(), v.Session, h1); err != ErrNotFound {
		t.Fatal("expired exchange stayed available")
	}
}

func TestFreshRosterRejectsAValidCertificateForAnAbsentPeer(t *testing.T) {
	f := newExchangeFixture(t)
	viewer, host := f.kernel(t, fixtureAccount, time.Hour), f.kernel(t, fixtureAccount, time.Hour)
	host.mu.Lock()
	host.directoryCheckedAt = f.clock.Now()
	host.client.reachable.Store(true)
	host.mu.Unlock()
	_, keys, th2, outcome := rawViewer(t, viewer, host, wire.ExchangeAccount, false)
	reply, err := wire.OpenH2(keys.Host, th2, outcome.Send)
	if err != nil || reply.OK || reply.Reason != wire.ExchangeNotAllowed {
		t.Fatal("fresh roster did not block absent peer")
	}
}

func TestHostFinishFencesSettingChangeDuringApproval(t *testing.T) {
	for _, requireConfirmation := range []bool{false, true} {
		f := newExchangeFixture(t)
		viewer, host := f.kernel(t, fixtureAccount, time.Hour), f.kernel(t, fixtureAccount, time.Hour)
		s, _, _, step := rawViewer(t, viewer, host, wire.ExchangeAccount, false)
		cred := newCredential(t, step.Decision)
		direct := requireConfirmation
		if _, err := host.SetSettings(SettingsPatch{AccountDirect: &direct, ConfirmAccountDirect: &requireConfirmation}); err != nil {
			t.Fatal(err)
		}
		if final, err := host.HostFinish(s.Session, true, &cred); err != errHandshake || len(final.Send) != 0 {
			t.Fatal("host issued a credential from a superseded decision")
		}
	}
}
