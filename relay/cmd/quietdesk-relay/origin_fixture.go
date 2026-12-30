//go:build quietdesk_fixture

package main

import (
	"net/netip"
	"net/url"
)

func enrollmentOrigin(raw string) bool {
	u, err := url.Parse(raw)
	if err != nil || u.Scheme != "https" || u.User != nil || raw != "https://"+u.Host {
		return false
	}
	ip, err := netip.ParseAddr(u.Hostname())
	return err == nil && ip.IsLoopback() && ip.Zone() == ""
}
