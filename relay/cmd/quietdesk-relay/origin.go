//go:build !quietdesk_fixture

package main

func enrollmentOrigin(raw string) bool {
	return raw == officialAccount || raw == officialAccount+":443"
}
