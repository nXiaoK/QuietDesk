package wire

import (
	"net/netip"
	"strings"
)

// PublicDirectEndpoint is a public address or a domain name that the viewer resolves when it connects.
type PublicDirectEndpoint struct {
	IP   string `json:"ip"`
	Port int    `json:"port"`
}

var reservedPublicDirectPrefixes = []netip.Prefix{
	netip.MustParsePrefix("0.0.0.0/8"),
	netip.MustParsePrefix("100.64.0.0/10"),
	netip.MustParsePrefix("192.0.0.0/24"),
	netip.MustParsePrefix("192.0.2.0/24"),
	netip.MustParsePrefix("192.88.99.0/24"),
	netip.MustParsePrefix("198.18.0.0/15"),
	netip.MustParsePrefix("198.51.100.0/24"),
	netip.MustParsePrefix("203.0.113.0/24"),
	netip.MustParsePrefix("240.0.0.0/4"),
	netip.MustParsePrefix("2001::/23"),
	netip.MustParsePrefix("2001:db8::/32"),
	netip.MustParsePrefix("2002::/16"),
	netip.MustParsePrefix("3fff::/20"),
}

func (p PublicDirectEndpoint) Canonical() (PublicDirectEndpoint, bool) {
	ip, err := netip.ParseAddr(p.IP)
	if err != nil && !strings.Contains(p.IP, ":") {
		if host, valid := publicDirectDomain(p.IP); valid && p.Port >= 1 && p.Port <= 65535 {
			return PublicDirectEndpoint{IP: host, Port: p.Port}, true
		}
		return PublicDirectEndpoint{}, false
	}
	if err != nil || ip.Zone() != "" || ip.Is4In6() || !ip.IsGlobalUnicast() || ip.IsPrivate() ||
		p.Port < 1 || p.Port > 65535 || ip.Is6() && !netip.MustParsePrefix("2000::/3").Contains(ip) {
		return PublicDirectEndpoint{}, false
	}
	for _, prefix := range reservedPublicDirectPrefixes {
		if prefix.Contains(ip) {
			return PublicDirectEndpoint{}, false
		}
	}
	return PublicDirectEndpoint{IP: ip.String(), Port: p.Port}, true
}

// publicDirectDomain accepts a fully qualified ASCII name; names that only resolve locally are refused.
func publicDirectDomain(raw string) (string, bool) {
	host := strings.ToLower(raw)
	if len(host) < 4 || len(host) > 253 {
		return "", false
	}
	labels := strings.Split(host, ".")
	last := labels[len(labels)-1]
	if len(labels) < 2 || last == "local" || last == "localhost" || last == "internal" || last == "lan" || last == "home" {
		return "", false
	}
	for _, label := range labels {
		if len(label) < 1 || len(label) > 63 || label[0] == '-' || label[len(label)-1] == '-' {
			return "", false
		}
		for _, c := range []byte(label) {
			if (c < 'a' || c > 'z') && (c < '0' || c > '9') && c != '-' {
				return "", false
			}
		}
	}
	// A numeric last label is an address in another notation, not a name.
	if strings.Trim(last, "0123456789") == "" {
		return "", false
	}
	return host, true
}
