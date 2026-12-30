package wire

import (
	"bytes"
	"crypto/ed25519"
	"encoding/json"
	"strings"
	"unicode"
	"unicode/utf8"
)

const MaxSignedTokenBytes = 1024

func signToken[T any](prefix, label string, claims T, key ed25519.PrivateKey) (string, error) {
	payload, err := json.Marshal(claims)
	if err != nil || len(key) != ed25519.PrivateKeySize {
		return "", ErrFormat
	}
	signature := ed25519.Sign(key, labeled(label, payload))
	token := prefix + "." + EncodeB64U(payload) + "." + EncodeB64U(signature)
	if len(token) > MaxSignedTokenBytes {
		return "", ErrFormat
	}
	return token, nil
}

func parseToken[T any](prefix, token string) (T, []byte, []byte, error) {
	var claims T
	if len(token) > MaxSignedTokenBytes {
		return claims, nil, nil, ErrFormat
	}
	token, ok := strings.CutPrefix(token, prefix+".")
	if !ok {
		return claims, nil, nil, ErrFormat
	}
	payloadText, signatureText, ok := strings.Cut(token, ".")
	if !ok {
		return claims, nil, nil, ErrFormat
	}
	signature, err := decodeB64USize(signatureText, ed25519.SignatureSize)
	if err != nil {
		return claims, nil, nil, err
	}
	payload, err := DecodeB64U(payloadText)
	if err != nil || len(payload) == 0 || payload[0] != '{' || !utf8.Valid(payload) {
		return claims, nil, nil, ErrFormat
	}
	if err := json.Unmarshal(payload, &claims); err != nil {
		return claims, nil, nil, ErrFormat
	}
	return claims, payload, signature, nil
}

func labeled(label string, value []byte) []byte {
	return append([]byte(label), value...)
}

func verifyToken(label string, payload, signature []byte, key ed25519.PublicKey) bool {
	return len(key) == ed25519.PublicKeySize && ed25519.Verify(key, labeled(label, payload), signature)
}

func ValidDeviceName(s string) bool {
	if !utf8.ValidString(s) {
		return false
	}
	length := utf8.RuneCountInString(s)
	return length >= 1 && length <= 64 && !strings.ContainsFunc(s, unicode.IsControl)
}

const PlatformLinux = "linux"

// LinuxDevicesQuery opts in to Linux records on account directory and event responses.
const LinuxDevicesQuery = "linuxDevices"

func ValidPlatform(s string) bool {
	switch s {
	case "macos", "windows", "ios", "android", PlatformLinux:
		return true
	default:
		return false
	}
}

func parseJSONObject[T any](plaintext []byte) (T, error) {
	var value T
	plaintext = bytes.TrimSpace(plaintext)
	if len(plaintext) == 0 || plaintext[0] != '{' || !utf8.Valid(plaintext) || json.Unmarshal(plaintext, &value) != nil {
		return value, ErrFormat
	}
	return value, nil
}
