package wire

import (
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"io"
	"net/http"
	"strconv"
	"strings"
	"time"
)

const (
	HeaderDevice    = "X-QD-Device"
	HeaderTime      = "X-QD-Time"
	HeaderNonce     = "X-QD-Nonce"
	HeaderSignature = "X-QD-Signature"

	RequestClockTolerance = 2 * time.Minute
	RequestNonceLifetime  = 5 * time.Minute
)

var (
	ErrClockSkew    = errors.New("account request clock skew")
	ErrBadSignature = errors.New("invalid account request signature")
)

type RequestHeaders struct {
	Device    string
	Time      string
	Nonce     string
	Signature string
}

func (h RequestHeaders) Set(headers http.Header) {
	headers.Set(HeaderDevice, h.Device)
	headers.Set(HeaderTime, h.Time)
	headers.Set(HeaderNonce, h.Nonce)
	headers.Set(HeaderSignature, h.Signature)
}

func ReadRequestHeaders(headers http.Header) (RequestHeaders, error) {
	var h RequestHeaders
	names := []string{HeaderDevice, HeaderTime, HeaderNonce, HeaderSignature}
	values := []*string{&h.Device, &h.Time, &h.Nonce, &h.Signature}
	for i, name := range names {
		value := headers.Values(name)
		if len(value) != 1 {
			return RequestHeaders{}, ErrBadSignature
		}
		*values[i] = value[0]
	}
	return h, nil
}

func RequestSigningBytes(method, requestURI, timeValue, nonce string, body []byte) []byte {
	digest := sha256.Sum256(body)
	return []byte(strings.Join([]string{
		"QuietDesk request v1", strings.ToUpper(method), requestURI, timeValue, nonce, hex.EncodeToString(digest[:]),
	}, "\n"))
}

func SignRequest(method, requestURI, deviceUUID string, body []byte, key ed25519.PrivateKey, now time.Time) (RequestHeaders, error) {
	return SignRequestWithEntropy(method, requestURI, deviceUUID, body, key, now, rand.Reader)
}

// SignRequestWithEntropy uses the supplied source to generate the request nonce.
func SignRequestWithEntropy(method, requestURI, deviceUUID string, body []byte, key ed25519.PrivateKey, now time.Time, entropy io.Reader) (RequestHeaders, error) {
	if !ValidDeviceUUID(deviceUUID) || len(key) != ed25519.PrivateKeySize || now.Unix() < 0 || entropy == nil {
		return RequestHeaders{}, ErrFormat
	}
	var nonce [12]byte
	if _, err := io.ReadFull(entropy, nonce[:]); err != nil {
		return RequestHeaders{}, err
	}
	h := RequestHeaders{
		Device: deviceUUID,
		Time:   strconv.FormatInt(now.Unix(), 10),
		Nonce:  EncodeB64U(nonce[:]),
	}
	signature := ed25519.Sign(key, RequestSigningBytes(method, requestURI, h.Time, h.Nonce, body))
	h.Signature = EncodeB64U(signature)
	return h, nil
}

// VerifyRequest checks the signed headers; the caller associates the key with
// the device and records successful nonces for the replay window. Pass the
// incoming request's RequestURI to retain the exact path and query bytes.
func VerifyRequest(method, requestURI string, body []byte, h RequestHeaders, key ed25519.PublicKey, now time.Time) error {
	timestamp, err := strconv.ParseInt(h.Time, 10, 64)
	if err != nil || timestamp < 0 || h.Time != strconv.FormatInt(timestamp, 10) ||
		!ValidDeviceUUID(h.Device) || len(key) != ed25519.PublicKeySize {
		return ErrBadSignature
	}
	if _, err := decodeB64USize(h.Nonce, 12); err != nil {
		return ErrBadSignature
	}
	signature, err := decodeB64USize(h.Signature, ed25519.SignatureSize)
	if err != nil {
		return ErrBadSignature
	}
	if timestamp < now.Add(-RequestClockTolerance).Unix() || timestamp > now.Add(RequestClockTolerance).Unix() {
		return ErrClockSkew
	}
	if !ed25519.Verify(key, RequestSigningBytes(method, requestURI, h.Time, h.Nonce, body), signature) {
		return ErrBadSignature
	}
	return nil
}
