package kernel

import (
	"net/netip"
	"net/url"
	"strings"

	"quietdesk/account/wire"
)

// OfficialOrigin is the only account trust domain for distributed clients.
// Never use URL.Hostname alone: credentials, non-standard ports, alternate
// encodings and path or query components must not become part of an origin.
const OfficialOrigin = "https://desk.xiaok.eu.org"

func accountOrigin(raw string, fixture bool) (string, bool) {
	if !fixture {
		if len(raw) != len(OfficialOrigin) && len(raw) != len(OfficialOrigin)+4 {
			return "", false
		}
		for i := range raw {
			if raw[i] >= 128 {
				return "", false
			}
		}
		return OfficialOrigin, strings.EqualFold(raw, OfficialOrigin) || strings.EqualFold(raw, OfficialOrigin+":443")
	}
	// An isolated test process must never send fixture credentials to the
	// production service, even if it loads a copied production state.
	if !wire.ValidServerURL(raw, true) {
		return "", false
	}
	u, _ := url.Parse(raw)
	ip, err := netip.ParseAddr(u.Hostname())
	return raw, err == nil && ip.IsLoopback() && ip.Zone() == ""
}

func validEnrollment(link wire.EnrollmentLink, fixture bool) bool {
	_, ok := accountOrigin(link.ServerURL, fixture)
	return ok && (fixture || link.CertSHA256 == "")
}
