package enrollment

import (
	"quietdesk/account/wire"
	"strings"
	"testing"
)

func TestBuildPersonalDeployment(t *testing.T) {
	const server = "https://account.example.test"
	token, err := wire.GenerateEnrollmentToken()
	if err != nil {
		t.Fatal(err)
	}
	ticket := wire.RelayEnrollmentTicket{Node: "rex", Token: token, ExpiresAt: 999}
	out, err := Build(server, "relay.example.test:9091", ticket, 100)
	if err != nil || out.ExpiresAt != ticket.ExpiresAt || !strings.Contains(out.Docker, "-p 9092:9092/udp") || !strings.Contains(out.Docker, "http://127.0.0.1:9092/healthz") || !strings.HasSuffix(out.Systemd, "--install-systemd rex") || !strings.Contains(out.Systemd, "| /usr/local/bin/quietdesk-relay enroll ") {
		t.Fatal("incorrect deployment details")
	}
	for _, cmd := range []string{out.Command, out.Docker, out.Systemd} {
		if strings.ContainsAny(cmd, "\r\n") || strings.Count(cmd, token) != 1 || !strings.Contains(cmd, "--server '"+server+"' --token-stdin") || strings.Contains(strings.SplitN(cmd, " | ", 2)[1], token) {
			t.Fatal("exposed token in arguments")
		}
	}
	if high, err := Build(server, "[2001:db8::2]:65535", ticket, 100); err != nil || strings.Contains(high.Docker, "65536") {
		t.Fatal("invalid auxiliary port")
	}
	for _, mutate := range []func(*wire.RelayEnrollmentTicket){
		func(v *wire.RelayEnrollmentTicket) { v.Token += "'" },
		func(v *wire.RelayEnrollmentTicket) { v.Node = "r1;exit" },
		func(v *wire.RelayEnrollmentTicket) { v.ExpiresAt = 100 },
		func(v *wire.RelayEnrollmentTicket) { v.ExpiresAt = 10000 },
	} {
		tampered := ticket
		mutate(&tampered)
		if _, err := Build(server, "relay.example.test", tampered, 100); err == nil {
			t.Fatal("accepted malformed response")
		}
	}
	if _, err := Build("http://account.example.test", "relay.example.test", ticket, 100); err == nil {
		t.Fatal("insecure origin")
	}
	if _, err := Build(server, "relay.test:443;exit", ticket, 100); err == nil {
		t.Fatal("insecure address")
	}
}
