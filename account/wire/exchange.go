package wire

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/ecdh"
	"crypto/ed25519"
	"crypto/hkdf"
	"crypto/sha256"
	"encoding/binary"
	"encoding/json"
	"strconv"
)

const (
	ExchangePrefix        = "QDPX\x01"
	MaxExchangeFrameBytes = 8192
	exchangeHostLabel     = "QDAX1 host\n"
	exchangeViewerLabel   = "QDAX1 viewer\n"
)

type ExchangeMode byte

const (
	ExchangeAccount ExchangeMode = 1
	ExchangeSecret  ExchangeMode = 2
)

type ViewerHello struct {
	Mode      ExchangeMode
	Ephemeral [32]byte
	Nonce     [16]byte
	Target    string
}

func (hello ViewerHello) validTarget() bool {
	switch hello.Mode {
	case ExchangeAccount:
		return ValidDeviceUUID(hello.Target)
	case ExchangeSecret:
		nid, err := strconv.Atoi(hello.Target)
		return err == nil && ValidNID(nid) && hello.Target == strconv.Itoa(nid)
	default:
		return false
	}
}

func (hello ViewerHello) MarshalBinary() ([]byte, error) {
	if !hello.validTarget() {
		return nil, ErrFormat
	}
	frame := make([]byte, 53, 53+len(hello.Target))
	copy(frame, "QX\x01")
	frame[3] = byte(hello.Mode)
	copy(frame[4:36], hello.Ephemeral[:])
	copy(frame[36:52], hello.Nonce[:])
	frame[52] = byte(len(hello.Target))
	return append(frame, hello.Target...), nil
}

func ParseViewerHello(frame []byte) (ViewerHello, error) {
	if len(frame) < 54 || len(frame) > 89 || string(frame[:3]) != "QX\x01" || int(frame[52]) != len(frame)-53 {
		return ViewerHello{}, ErrFormat
	}
	hello := ViewerHello{Mode: ExchangeMode(frame[3]), Target: string(frame[53:])}
	if !hello.validTarget() {
		return ViewerHello{}, ErrFormat
	}
	copy(hello.Ephemeral[:], frame[4:36])
	copy(hello.Nonce[:], frame[36:52])
	return hello, nil
}

type HostHello struct {
	Ephemeral   [32]byte
	Nonce       [16]byte
	Certificate string
	Signature   [ed25519.SignatureSize]byte
}

func (hello HostHello) Core() ([]byte, error) {
	length := len(hello.Certificate)
	if length < 1 || length > MaxSignedTokenBytes {
		return nil, ErrFormat
	}
	core := make([]byte, 50, 50+length)
	copy(core[:32], hello.Ephemeral[:])
	copy(core[32:48], hello.Nonce[:])
	binary.BigEndian.PutUint16(core[48:50], uint16(length))
	return append(core, hello.Certificate...), nil
}

func (hello HostHello) MarshalBinary() ([]byte, error) {
	core, err := hello.Core()
	if err != nil {
		return nil, err
	}
	return append(core, hello.Signature[:]...), nil
}

// ParseHostHello also returns the original H1 core bytes for the transcript.
func ParseHostHello(frame []byte) (HostHello, []byte, error) {
	if len(frame) < 50+1+ed25519.SignatureSize || len(frame) > 50+MaxSignedTokenBytes+ed25519.SignatureSize {
		return HostHello{}, nil, ErrFormat
	}
	core := frame[:len(frame)-ed25519.SignatureSize]
	if int(binary.BigEndian.Uint16(core[48:50])) != len(core)-50 {
		return HostHello{}, nil, ErrFormat
	}
	hello := HostHello{Certificate: string(core[50:])}
	copy(hello.Ephemeral[:], core[:32])
	copy(hello.Nonce[:], core[32:48])
	copy(hello.Signature[:], frame[len(core):])
	return hello, core, nil
}

type Transcript [sha256.Size]byte

func exchangeLengthOK(length int) bool {
	return length >= 1 && length <= MaxExchangeFrameBytes
}

func Transcript1(v1, h1Core []byte) (Transcript, error) {
	if !exchangeLengthOK(len(v1)) || !exchangeLengthOK(len(h1Core)) {
		return Transcript{}, ErrFormat
	}
	input := binary.BigEndian.AppendUint16([]byte("QDAX1 transcript"), uint16(len(v1)))
	input = append(input, v1...)
	input = binary.BigEndian.AppendUint16(input, uint16(len(h1Core)))
	input = append(input, h1Core...)
	return sha256.Sum256(input), nil
}

func Transcript2(th1 Transcript, v2 []byte) (Transcript, error) {
	if !exchangeLengthOK(len(v2)) {
		return Transcript{}, ErrFormat
	}
	input := binary.BigEndian.AppendUint16(labeled("QDAX1 transcript 2", th1[:]), uint16(len(v2)))
	return sha256.Sum256(append(input, v2...)), nil
}

type ExchangeKeys struct {
	Viewer [32]byte
	Host   [32]byte
}

func DeriveExchangeKeys(privateKey *ecdh.PrivateKey, peer [32]byte, th1 Transcript) (ExchangeKeys, error) {
	if privateKey == nil || privateKey.Curve() != ecdh.X25519() {
		return ExchangeKeys{}, ErrFormat
	}
	// X25519's constructor accepts every 32-byte public key. ECDH rejects an all-zero secret.
	publicKey, err := ecdh.X25519().NewPublicKey(peer[:])
	if err != nil {
		return ExchangeKeys{}, err
	}
	secret, err := privateKey.ECDH(publicKey)
	if err != nil {
		return ExchangeKeys{}, err
	}
	defer clear(secret)
	prk, err := hkdf.Extract(sha256.New, secret, th1[:])
	if err != nil {
		return ExchangeKeys{}, err
	}
	defer clear(prk)
	viewer, err := hkdf.Expand(sha256.New, prk, "QDAX1 viewer to host", 32)
	if err != nil {
		return ExchangeKeys{}, err
	}
	defer clear(viewer)
	host, err := hkdf.Expand(sha256.New, prk, "QDAX1 host to viewer", 32)
	if err != nil {
		return ExchangeKeys{}, err
	}
	defer clear(host)
	return ExchangeKeys{Viewer: [32]byte(viewer), Host: [32]byte(host)}, nil
}

func SignHostProof(key ed25519.PrivateKey, th1 Transcript) ([ed25519.SignatureSize]byte, error) {
	if len(key) != ed25519.PrivateKeySize {
		return [ed25519.SignatureSize]byte{}, ErrFormat
	}
	return [ed25519.SignatureSize]byte(ed25519.Sign(key, labeled(exchangeHostLabel, th1[:]))), nil
}

func VerifyHostProof(key ed25519.PublicKey, th1 Transcript, signature [ed25519.SignatureSize]byte) bool {
	return verifyToken(exchangeHostLabel, th1[:], signature[:], key)
}

func SignViewerProof(key ed25519.PrivateKey, th1 Transcript) (string, error) {
	if len(key) != ed25519.PrivateKeySize {
		return "", ErrFormat
	}
	return EncodeB64U(ed25519.Sign(key, labeled(exchangeViewerLabel, th1[:]))), nil
}

func VerifyViewerProof(key ed25519.PublicKey, th1 Transcript, signature string) bool {
	decoded, err := decodeB64USize(signature, ed25519.SignatureSize)
	return err == nil && verifyToken(exchangeViewerLabel, th1[:], decoded, key)
}

type ViewerProof struct {
	Certificate   string  `json:"cert"`
	Signature     string  `json:"sig"`
	Secret        string  `json:"secret,omitempty"`
	SessionID     string  `json:"sid,omitempty"`
	UnattendedPIN *string `json:"unattendedPIN,omitempty"`
}

func SealV2(key [32]byte, th1 Transcript, proof ViewerProof) ([]byte, error) {
	if proof.Certificate == "" || proof.Signature == "" {
		return nil, ErrFormat
	}
	return sealExchange(key, th1, proof)
}

// OpenV2 authenticates and decodes the frame. The host checks the certificate
// and signature to decide whether to return the untrusted handshake result.
func OpenV2(key [32]byte, th1 Transcript, frame []byte) (ViewerProof, error) {
	return openExchange[ViewerProof](key, th1, frame)
}

type CredentialScope string

const (
	ScopeDesktop CredentialScope = "desktop"
	ScopeFull    CredentialScope = "full"
)

type Credential struct {
	ID         string          `json:"id"`
	Key        string          `json:"key"`
	Scope      CredentialScope `json:"scope"`
	ExpiresAt  int64           `json:"exp"`
	Persistent bool            `json:"persistent"`
}

func (credential Credential) KeyBytes() ([]byte, error) {
	return decodeB64USize(credential.Key, 32)
}

func (credential Credential) valid() bool {
	if !ValidUUID(credential.ID) || (credential.Scope != ScopeDesktop && credential.Scope != ScopeFull) ||
		credential.ExpiresAt < 0 || credential.ExpiresAt == 0 && !credential.Persistent {
		return false
	}
	_, err := credential.KeyBytes()
	return err == nil
}

type ExchangeReason string

const (
	ExchangeUntrusted   ExchangeReason = "untrusted"
	ExchangeUnsupported ExchangeReason = "unsupported"
	ExchangeNotAllowed  ExchangeReason = "not_allowed"
	ExchangeLocked      ExchangeReason = "locked"
	ExchangeNoSession   ExchangeReason = "no_session"
	ExchangeBadSecret   ExchangeReason = "bad_secret"
	ExchangeDenied      ExchangeReason = "denied"
	ExchangeInternal    ExchangeReason = "internal"
	ExchangePINRequired ExchangeReason = "unattended_pin_required"
	ExchangePINInvalid  ExchangeReason = "unattended_pin_invalid"
	ExchangePINLocked   ExchangeReason = "unattended_pin_locked"
)

func (reason ExchangeReason) Message() string {
	switch reason {
	case ExchangeUntrusted:
		return "本机登录状态异常，请重新登录"
	case ExchangeUnsupported:
		return "对端版本过低"
	case ExchangeNotAllowed:
		return "对方未允许此类连接"
	case ExchangeLocked:
		return "对方已暂时锁定，稍后再试"
	case ExchangeNoSession:
		return "连接已过期，请重新发起"
	case ExchangeBadSecret:
		return "验证码不正确"
	case ExchangeDenied:
		return "对方拒绝了连接"
	case ExchangeInternal:
		return "对方暂时无法处理"
	case ExchangePINRequired:
		return "请输入无人值守安全密码"
	case ExchangePINInvalid:
		return "无人值守安全密码不正确"
	case ExchangePINLocked:
		return "尝试次数过多，请稍后再试"
	default:
		return ""
	}
}

type HostResult struct {
	OK         bool           `json:"ok"`
	Credential *Credential    `json:"cred,omitempty"`
	Reason     ExchangeReason `json:"reason,omitempty"`
	RetryAfter int            `json:"retryAfter,omitempty"`
}

func (result HostResult) valid() bool {
	if result.OK {
		return result.Credential != nil && result.Credential.valid() && result.Reason == "" && result.RetryAfter == 0
	}
	return result.Credential == nil && result.Reason.Message() != "" && result.RetryAfter >= 0
}

func SealH2(key [32]byte, th2 Transcript, result HostResult) ([]byte, error) {
	if !result.valid() {
		return nil, ErrFormat
	}
	return sealExchange(key, th2, result)
}

func OpenH2(key [32]byte, th2 Transcript, frame []byte) (HostResult, error) {
	type credentialFields struct {
		Credential
		ExpiresAt  *int64 `json:"exp"`
		Persistent *bool  `json:"persistent"`
	}
	type resultFields struct {
		HostResult
		OK         *bool             `json:"ok"`
		Credential *credentialFields `json:"cred"`
	}
	decoded, err := openExchange[resultFields](key, th2, frame)
	if err != nil || decoded.OK == nil {
		return HostResult{}, ErrFormat
	}
	result := decoded.HostResult
	result.OK = *decoded.OK
	if decoded.Credential != nil {
		fields := decoded.Credential
		if fields.ExpiresAt == nil || fields.Persistent == nil {
			return HostResult{}, ErrFormat
		}
		credential := fields.Credential
		credential.ExpiresAt = *fields.ExpiresAt
		credential.Persistent = *fields.Persistent
		result.Credential = &credential
	}
	if !result.valid() {
		return HostResult{}, ErrFormat
	}
	return result, nil
}

func exchangeAEAD(key [32]byte) (cipher.AEAD, error) {
	block, err := aes.NewCipher(key[:])
	if err != nil {
		return nil, err
	}
	return cipher.NewGCM(block)
}

func sealExchange[T any](key [32]byte, transcript Transcript, message T) ([]byte, error) {
	plaintext, err := json.Marshal(message)
	if err != nil {
		return nil, err
	}
	defer clear(plaintext)
	aead, err := exchangeAEAD(key)
	if err != nil {
		return nil, err
	}
	if !exchangeLengthOK(len(plaintext) + aead.Overhead()) {
		return nil, ErrFormat
	}
	// Each direction uses its derived key for one frame in the exchange.
	var nonce [12]byte
	return aead.Seal(nil, nonce[:], plaintext, transcript[:]), nil
}

func openExchange[T any](key [32]byte, transcript Transcript, frame []byte) (T, error) {
	var message T
	if !exchangeLengthOK(len(frame)) {
		return message, ErrFormat
	}
	aead, err := exchangeAEAD(key)
	if err != nil {
		return message, err
	}
	var nonce [12]byte
	plaintext, err := aead.Open(nil, nonce[:], frame, transcript[:])
	if err != nil {
		return message, ErrFormat
	}
	defer clear(plaintext)
	return parseJSONObject[T](plaintext)
}
