package wire

import (
	"crypto/rand"
	"net/netip"
	"net/url"
	"strconv"
	"strings"
)

const (
	EnrollmentLinkPrefix   = "quietdesk://enroll?"
	MaxEnrollmentLinkBytes = 512
)

type EnrollmentLink struct {
	ServerURL  string
	Token      string
	CertSHA256 string
}

func GenerateEnrollmentToken() (string, error) {
	var entropy [32]byte
	if _, err := rand.Read(entropy[:]); err != nil {
		return "", err
	}
	return EncodeB64U(entropy[:]), nil
}

func (link EnrollmentLink) valid(allowLoopbackHTTP bool) bool {
	if !ValidServerURL(link.ServerURL, allowLoopbackHTTP) {
		return false
	}
	if _, err := decodeB64USize(link.Token, 32); err != nil {
		return false
	}
	return link.CertSHA256 == "" || len(link.CertSHA256) == 64 && lowerHex(link.CertSHA256)
}

func FormatEnrollmentLink(link EnrollmentLink, allowLoopbackHTTP bool) (string, error) {
	if !link.valid(allowLoopbackHTTP) {
		return "", ErrFormat
	}
	text := EnrollmentLinkPrefix + "s=" + EncodeB64U([]byte(link.ServerURL)) + "&t=" + link.Token
	if link.CertSHA256 != "" {
		text += "&f=" + link.CertSHA256
	}
	if len(text) > MaxEnrollmentLinkBytes {
		return "", ErrFormat
	}
	return text, nil
}

func ParseEnrollmentLink(text string, allowLoopbackHTTP bool) (EnrollmentLink, error) {
	if len(text) > MaxEnrollmentLinkBytes || strings.ContainsRune(text, '#') {
		return EnrollmentLink{}, ErrFormat
	}
	query, ok := strings.CutPrefix(text, EnrollmentLinkPrefix)
	if !ok {
		return EnrollmentLink{}, ErrFormat
	}
	params, err := url.ParseQuery(query)
	if err != nil || len(params["s"]) != 1 || len(params["t"]) != 1 {
		return EnrollmentLink{}, ErrFormat
	}
	for name, values := range params {
		if len(values) != 1 || values[0] == "" || name != "s" && name != "t" && name != "f" {
			return EnrollmentLink{}, ErrFormat
		}
	}
	serverURL, err := DecodeB64U(params.Get("s"))
	if err != nil {
		return EnrollmentLink{}, err
	}
	link := EnrollmentLink{ServerURL: string(serverURL), Token: params.Get("t"), CertSHA256: params.Get("f")}
	if !link.valid(allowLoopbackHTTP) {
		return EnrollmentLink{}, ErrFormat
	}
	return link, nil
}

func ValidServerURL(value string, allowLoopbackHTTP bool) bool {
	parsed, err := url.Parse(value)
	return err == nil && parsed.Path == "" && validHTTPSEndpoint(parsed, value, allowLoopbackHTTP, false)
}

func validHTTPSEndpoint(parsed *url.URL, value string, allowLoopbackHTTP, restrictHTTPSPort bool) bool {
	if parsed.Hostname() == "" || parsed.Opaque != "" || parsed.User != nil ||
		parsed.ForceQuery || parsed.RawQuery != "" || strings.ContainsRune(value, '#') ||
		strings.HasSuffix(parsed.Host, ":") {
		return false
	}
	host := parsed.Hostname()
	address, addressErr := netip.ParseAddr(host)
	if strings.ContainsAny(host, ":%") && (addressErr != nil || address.Zone() != "") {
		return false
	}
	if strings.HasPrefix(parsed.Host, "[") && (addressErr != nil || !address.Is6()) {
		return false
	}
	if port := parsed.Port(); port != "" {
		number, err := strconv.ParseUint(port, 10, 16)
		if err != nil || number == 0 {
			return false
		}
		if restrictHTTPSPort && parsed.Scheme == "https" && number != 443 && number < 1024 {
			return false
		}
	}
	if parsed.Scheme == "https" {
		return true
	}
	return allowLoopbackHTTP && parsed.Scheme == "http" &&
		(strings.EqualFold(host, "localhost") || addressErr == nil && address.Unmap().IsLoopback())
}
