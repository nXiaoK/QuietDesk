package wire

import (
	"crypto/rand"
	"crypto/subtle"
	"io"
	"strings"
	"unicode/utf8"
)

const deviceCodeAlphabet = "23456789ABCDEFGHJKLMNPQRSTUVWXYZ"

type SecretKind string

const (
	SecretDigits6 SecretKind = "digits6"
	SecretAlnum6  SecretKind = "alnum6"
	SecretAlnum8  SecretKind = "alnum8"
	SecretAssist  SecretKind = "assist16"
)

func (kind SecretKind) alphabetAndLength() (string, int) {
	switch kind {
	case SecretDigits6:
		return "0123456789", 6
	case SecretAlnum6:
		return deviceCodeAlphabet, 6
	case SecretAlnum8:
		return deviceCodeAlphabet, 8
	case SecretAssist:
		return deviceCodeAlphabet, 16
	default:
		return "", 0
	}
}

func GenerateDeviceCode() (string, error) {
	code, err := GenerateSecret(SecretAlnum8)
	if err != nil {
		return "", err
	}
	return code[:4] + "-" + code[4:], nil
}

func NormalizeDeviceCode(value string) (string, error) {
	return NormalizeSecret(SecretAlnum8, value)
}

func GenerateSecret(kind SecretKind) (string, error) {
	return generateSecret(kind, rand.Reader)
}

func generateSecret(kind SecretKind, entropy io.Reader) (string, error) {
	alphabet, length := kind.alphabetAndLength()
	if length == 0 {
		return "", ErrFormat
	}
	result := make([]byte, length)
	limit := 256 - 256%len(alphabet)
	var sample [1]byte
	for i := 0; i < length; {
		if _, err := io.ReadFull(entropy, sample[:]); err != nil {
			return "", err
		}
		if int(sample[0]) < limit {
			result[i] = alphabet[int(sample[0])%len(alphabet)]
			i++
		}
	}
	return string(result), nil
}

func NormalizeSecret(kind SecretKind, value string) (string, error) {
	alphabet, length := kind.alphabetAndLength()
	value = stripSeparators(value)
	if length == 0 || len(value) != length {
		return "", ErrFormat
	}
	normalized := []byte(value)
	for i, c := range normalized {
		if c >= 'a' && c <= 'z' {
			c -= 'a' - 'A'
		}
		if strings.IndexByte(alphabet, c) < 0 {
			return "", ErrFormat
		}
		normalized[i] = c
	}
	return string(normalized), nil
}

func EqualSecret(kind SecretKind, value, expected string) bool {
	candidate, err := NormalizeSecret(kind, value)
	if err != nil {
		return false
	}
	expected, err = NormalizeSecret(kind, expected)
	return err == nil && subtle.ConstantTimeCompare([]byte(candidate), []byte(expected)) == 1
}

func NormalizePassword(value string) (string, error) {
	value = strings.TrimSpace(value)
	length := utf8.RuneCountInString(value)
	if length < 8 || length > 64 || !utf8.ValidString(value) {
		return "", ErrFormat
	}
	return value, nil
}
