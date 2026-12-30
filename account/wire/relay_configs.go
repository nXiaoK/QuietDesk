package wire

import (
	"crypto/sha256"
	"net"
	"net/netip"
	"net/url"
	"strconv"
	"strings"
	"unicode"
	"unicode/utf8"
)

const MaxRelayConfigs = 8

type RelayConfig struct {
	ID         string `json:"id"`
	Name       string `json:"name"`
	Address    string `json:"address"`
	AccessKey  string `json:"accessKey"`
	CertSHA256 string `json:"certSHA256,omitempty"`
}

type RelayConfigsResponse struct {
	Rev   int64         `json:"rev"`
	Nodes []RelayConfig `json:"nodes"`
}

func ValidRelayConfigID(id string) bool {
	value, ok := strings.CutPrefix(id, "rc_")
	if !ok {
		return false
	}
	_, err := decodeB64USize(value, 16)
	return err == nil
}

func ValidRelayConfigName(name string) bool {
	return utf8.ValidString(name) && name != "" && utf8.RuneCountInString(name) <= 40 &&
		name == strings.TrimSpace(name) && !strings.ContainsFunc(name, unicode.IsControl)
}

func NormalizeRelayAddress(value string) (string, error) {
	value = strings.TrimSpace(value)
	if !strings.Contains(value, "://") {
		value = "tls://" + value
	}
	if len(value) > 272 || !utf8.ValidString(value) || strings.ContainsAny(value, "\\%?#") ||
		strings.ContainsFunc(value, func(r rune) bool { return unicode.IsSpace(r) || unicode.IsControl(r) }) {
		return "", ErrFormat
	}
	parsed, err := url.Parse(value)
	if err != nil || !strings.HasPrefix(value, "tls://") || parsed.User != nil || parsed.Path != "" ||
		strings.HasSuffix(parsed.Host, ":") {
		return "", ErrFormat
	}

	host := parsed.Hostname()
	if addr, err := netip.ParseAddr(host); err == nil {
		if strings.HasPrefix(parsed.Host, "[") != addr.Is6() {
			return "", ErrFormat
		}
		host = addr.String()
	} else if host == "" || strings.ContainsAny(parsed.Host, "[]") ||
		strings.ContainsFunc(host, func(r rune) bool {
			return r != '.' && r != '-' && r != '_' && !unicode.IsLetter(r) && !unicode.IsDigit(r)
		}) {
		return "", ErrFormat
	} else {
		host = strings.TrimSuffix(host, ".")
		for _, label := range strings.Split(host, ".") {
			if label == "" {
				return "", ErrFormat
			}
		}
		host = strings.ToLower(host)
	}

	port := "443"
	if parsed.Port() != "" {
		number, err := strconv.ParseUint(parsed.Port(), 10, 16)
		if err != nil || number == 0 {
			return "", ErrFormat
		}
		port = strconv.FormatUint(number, 10)
	}
	return "tls://" + net.JoinHostPort(host, port), nil
}

func ValidRelaySHA256(value string) bool {
	return len(value) == 2*sha256.Size && lowerHex(value)
}

func (reply RelayConfigsResponse) Valid() bool {
	if reply.Rev < 0 || reply.Nodes == nil || len(reply.Nodes) > MaxRelayConfigs {
		return false
	}
	ids, addresses := make(map[string]bool), make(map[string]bool)
	for _, item := range reply.Nodes {
		address, err := NormalizeRelayAddress(item.Address)
		// Earlier servers persisted absolute DNS names. Accept exactly that
		// legacy spelling, but use the canonical endpoint for uniqueness.
		legacyDNS := !strings.Contains(address, "[") && strings.Replace(item.Address, ".:", ":", 1) == address
		if err != nil || (address != item.Address && !legacyDNS) || !ValidRelayConfigID(item.ID) || !ValidRelayConfigName(item.Name) ||
			!ValidRelaySHA256(item.AccessKey) || item.CertSHA256 != "" && !ValidRelaySHA256(item.CertSHA256) ||
			ids[item.ID] || addresses[address] {
			return false
		}
		ids[item.ID], addresses[address] = true, true
	}
	return true
}
