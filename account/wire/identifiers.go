package wire

import (
	"encoding/base64"
	"errors"
	"strconv"
	"strings"
)

var ErrFormat = errors.New("invalid account wire format")

var b64u = base64.RawURLEncoding.Strict()

func EncodeB64U(data []byte) string {
	return b64u.EncodeToString(data)
}

func DecodeB64U(value string) ([]byte, error) {
	// Encoding.DecodeString ignores line breaks even in strict mode.
	if strings.ContainsAny(value, "\r\n") {
		return nil, ErrFormat
	}
	decoded, err := b64u.DecodeString(value)
	if err != nil {
		return nil, ErrFormat
	}
	return decoded, nil
}

func decodeB64USize(value string, size int) ([]byte, error) {
	if len(value) != b64u.EncodedLen(size) {
		return nil, ErrFormat
	}
	return DecodeB64U(value)
}

func lowerHex(s string) bool {
	for i := range len(s) {
		c := s[i]
		if (c < '0' || c > '9') && (c < 'a' || c > 'f') {
			return false
		}
	}
	return true
}

func lowerAlnum(s string) bool {
	for i := range len(s) {
		c := s[i]
		if (c < '0' || c > '9') && (c < 'a' || c > 'z') {
			return false
		}
	}
	return true
}

func ValidUUID(s string) bool {
	if len(s) != 36 || s[8] != '-' || s[13] != '-' || s[18] != '-' || s[23] != '-' {
		return false
	}
	return lowerHex(s[:8]) && lowerHex(s[9:13]) && lowerHex(s[14:18]) && lowerHex(s[19:23]) && lowerHex(s[24:])
}

func NormalizeUUID(s string) (string, error) {
	if len(s) != 36 {
		return "", ErrFormat
	}
	s = strings.ToLower(s)
	if !ValidUUID(s) {
		return "", ErrFormat
	}
	return s, nil
}

func ValidDeviceUUID(s string) bool {
	return ValidUUID(s) && s[14] == '4' && strings.ContainsRune("89ab", rune(s[19]))
}

func ValidServerID(s string) bool {
	return len(s) == 32 && lowerHex(s)
}

func ValidKID(s string) bool {
	return len(s) >= 1 && len(s) <= 16 && lowerAlnum(s)
}

// CapDialBack marks a host that, asked over an authenticated same-account route, dials the
// viewer's published public endpoint. Viewers do not ask devices without it.
const CapDialBack = "dial-back1"

func ValidRelayNodeID(s string) bool {
	return len(s) >= 2 && len(s) <= 16 && s[0] == 'r' && lowerAlnum(s[1:])
}

func ValidSessionID(s string) bool {
	encoded, ok := strings.CutPrefix(s, "s_")
	if !ok {
		return false
	}
	_, err := decodeB64USize(encoded, 16)
	return err == nil
}

func ValidNID(nid int) bool {
	return nid >= 100000000 && nid <= 999999999
}

func ParseNID(value string) (int, error) {
	value = stripSeparators(value)
	if len(value) != 9 {
		return 0, ErrFormat
	}
	for i := range len(value) {
		if value[i] < '0' || value[i] > '9' {
			return 0, ErrFormat
		}
	}
	nid, _ := strconv.Atoi(value)
	if !ValidNID(nid) {
		return 0, ErrFormat
	}
	return nid, nil
}

func FormatNID(nid int) (string, error) {
	if !ValidNID(nid) {
		return "", ErrFormat
	}
	id := strconv.Itoa(nid)
	return id[:3] + " " + id[3:6] + " " + id[6:], nil
}

func ParseAccountAddress(value string) (int, error) {
	if len(value) < 3 || !strings.EqualFold(value[:3], "qd:") {
		return 0, ErrFormat
	}
	return ParseNID(value[3:])
}

func FormatAccountAddress(nid int) (string, error) {
	if !ValidNID(nid) {
		return "", ErrFormat
	}
	return "qd:" + strconv.Itoa(nid), nil
}

func stripSeparators(s string) string {
	return strings.Map(func(r rune) rune {
		if r == ' ' || r == '-' {
			return -1
		}
		return r
	}, s)
}
