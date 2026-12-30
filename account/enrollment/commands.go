// Package enrollment builds one-use deployment commands for personal relays.
package enrollment

import (
	"fmt"
	"net/url"
	"strconv"
	"strings"
	"unicode"

	"quietdesk/account/wire"
	protocol "quietdesk/relay"
)

type Commands struct {
	Node      string `json:"node"`
	ExpiresAt int64  `json:"expiresAt"`
	Command   string `json:"command"`
	Docker    string `json:"docker"`
	Systemd   string `json:"systemd"`
}

func quote(arg string) string { return "'" + strings.ReplaceAll(arg, "'", "'\\''") + "'" }

// Only a validated node ID and numeric ports are interpolated unquoted. The
// deployment secret travels over stdin, never in relay or Docker argv.
func Build(origin, address string, ticket wire.RelayEnrollmentTicket, now int64) (Commands, error) {
	if !wire.ValidServerURL(origin, false) || strings.ContainsFunc(origin, func(r rune) bool { return unicode.IsSpace(r) || unicode.IsControl(r) }) || !wire.ValidRelayNodeID(ticket.Node) || ticket.ExpiresAt <= now || ticket.ExpiresAt > now+960 {
		return Commands{}, wire.ErrFormat
	}
	if raw, err := wire.DecodeB64U(ticket.Token); err != nil || len(raw) != 32 {
		return Commands{}, wire.ErrFormat
	}
	normalized, err := wire.NormalizeRelayAddress(address)
	if err != nil {
		return Commands{}, err
	}
	addr, _ := url.Parse(normalized)
	port := addr.Port()
	args := " enroll --server " + quote(origin) + " --token-stdin"
	pipe := "printf '%s\\n' " + quote(ticket.Token) + " | "
	volume := "quietdesk-" + ticket.Node
	docker := "docker run --rm -i -v " + volume + ":/var/lib/quietdesk-relay ghcr.io/nxiaok/quietdesk-relay:latest" + args + " --configure-only"
	mapping := fmt.Sprintf("-p %s:%s/tcp -p %s:%s/udp", port, port, port, port)
	if number, _ := strconv.Atoi(port); number < 65535 {
		mapping += fmt.Sprintf(" -p %d:%d/udp", number+1, number+1)
	}
	if health := protocol.EnrollmentHealthAddress(port); health != "127.0.0.1:9091" {
		mapping += " --health-cmd=" + quote("wget -q -T 3 -O /dev/null http://"+health+"/healthz")
	}
	start := fmt.Sprintf("docker run -d --name %s --restart unless-stopped %s -v %s:/var/lib/quietdesk-relay ghcr.io/nxiaok/quietdesk-relay:latest serve", volume, mapping, volume)
	return Commands{Node: ticket.Node, ExpiresAt: ticket.ExpiresAt, Command: pipe + "quietdesk-relay" + args, Docker: pipe + docker + " && " + start,
		Systemd: pipe + "/usr/local/bin/quietdesk-relay" + args + " --install-systemd " + ticket.Node}, nil
}
