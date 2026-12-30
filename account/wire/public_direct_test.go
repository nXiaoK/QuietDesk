package wire

import "testing"

func TestPublicDirectAcceptsPublicAddressesAndDomainNames(t *testing.T) {
	for raw, want := range map[string]string{
		"93.184.216.34":         "93.184.216.34",
		"2001:4860::1":          "2001:4860::1",
		"Home.Example-DDNS.net": "home.example-ddns.net",
		"a.b.example.com":       "a.b.example.com",
	} {
		got, valid := PublicDirectEndpoint{IP: raw, Port: 15908}.Canonical()
		if !valid || got.IP != want || got.Port != 15908 {
			t.Fatalf("%q = %+v, %v", raw, got, valid)
		}
	}
	for _, raw := range []string{"", "localhost", "nas", "nas.local", "router.lan", "127.0.0.1", "192.168.0.1", "127.1", "0x7f.0.0.1",
		"::1", "fe80::1%en0", "2001:db8::1", "-a.example.com", "a..example.com", "example.com.", "exa mple.com", "例子.com",
		"host/path.com", "user@example.com", "example.com:5908"} {
		if got, valid := (PublicDirectEndpoint{IP: raw, Port: 15908}).Canonical(); valid {
			t.Fatalf("%q accepted as %+v", raw, got)
		}
	}
	if _, valid := (PublicDirectEndpoint{IP: "desk.example.com"}).Canonical(); valid {
		t.Fatal("a domain without a port was accepted")
	}
}
