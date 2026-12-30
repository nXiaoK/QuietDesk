package relay

import (
	"bufio"
	"crypto/ed25519"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"regexp"
	"strings"
	"unicode/utf8"
)

const (
	maxTicketBytes = 1024
	ticketLabel    = "QuietDesk relay ticket v1\n"
)

var (
	ticketKIDPattern    = regexp.MustCompile(`^[a-z0-9]{1,16}$`)
	ticketIssuerPattern = regexp.MustCompile(`^[0-9a-f]{32}$`)
	ticketNodePattern   = regexp.MustCompile(`^r[a-z0-9]{1,15}$`)
	ticketDevicePattern = regexp.MustCompile(`^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$`)
	ticketB64           = base64.RawURLEncoding.Strict()
)

type relayTicket struct {
	Version    int             `json:"v"`
	KID        string          `json:"kid"`
	Issuer     string          `json:"iss"`
	Kind       string          `json:"k"`
	Node       string          `json:"node"`
	Device     string          `json:"dev"`
	Target     json.RawMessage `json:"tgt"`
	Expires    int64           `json:"exp"`
	Kbps       *int64          `json:"kbps"`
	UsageID    string          `json:"uid,omitempty"`
	Lease      string          `json:"lease,omitempty"`
	Boot       string          `json:"boot,omitempty"`
	Ceiling    int64           `json:"ceiling,omitempty"`
	Generation int64           `json:"generation,omitempty"`

	targetDevice string
}

func decodeTicketB64(text string) ([]byte, bool) {
	if strings.ContainsAny(text, "\r\n") {
		return nil, false
	}
	value, err := ticketB64.DecodeString(text)
	return value, err == nil
}

func verifyRelayTicket(text string, keys map[string]ed25519.PublicKey, issuer, node string, now int64) (relayTicket, bool) {
	if len(text) > maxTicketBytes {
		return relayTicket{}, false
	}
	text, ok := strings.CutPrefix(text, "QDT1.")
	if !ok {
		return relayTicket{}, false
	}
	body, signature, ok := strings.Cut(text, ".")
	if !ok || len(signature) != ticketB64.EncodedLen(ed25519.SignatureSize) {
		return relayTicket{}, false
	}
	sig, ok := decodeTicketB64(signature)
	if !ok {
		return relayTicket{}, false
	}
	payload, ok := decodeTicketB64(body)
	if !ok || len(payload) == 0 || payload[0] != '{' || !utf8.Valid(payload) {
		return relayTicket{}, false
	}
	var ticket relayTicket
	if json.Unmarshal(payload, &ticket) != nil {
		return relayTicket{}, false
	}
	key := keys[ticket.KID]
	if key == nil || !ed25519.Verify(key, append([]byte(ticketLabel), payload...), sig) {
		return relayTicket{}, false
	}
	if ticket.Version == 2 {
		if ticket.Kind != "viewer" || ticket.UsageID != "" || !ValidUsageID(ticket.Lease) || !ValidUsageID(ticket.Boot) || ticket.Ceiling <= 0 || ticket.Generation <= 0 {
			return relayTicket{}, false
		}
	} else if ticket.Version != 1 || ticket.Lease != "" || ticket.Boot != "" || ticket.Ceiling != 0 || ticket.Generation != 0 {
		return relayTicket{}, false
	}
	if ticket.Issuer != issuer || ticket.Node != node || ticket.Expires <= 0 ||
		now > ticket.Expires || ticket.Kbps == nil || *ticket.Kbps < 0 || !ticketDevicePattern.MatchString(ticket.Device) {
		return relayTicket{}, false
	}
	switch ticket.Kind {
	case "probe":
		if ticket.Target != nil || ticket.UsageID != "" || *ticket.Kbps != 0 {
			return relayTicket{}, false
		}
	case "host":
		if ticket.Target != nil || ticket.UsageID != "" {
			return relayTicket{}, false
		}
	case "viewer":
		if json.Unmarshal(ticket.Target, &ticket.targetDevice) != nil || !ticketDevicePattern.MatchString(ticket.targetDevice) ||
			ticket.UsageID != "" && !ValidUsageID(ticket.UsageID) {
			return relayTicket{}, false
		}
	default:
		return relayTicket{}, false
	}
	return ticket, true
}

func (ticket relayTicket) allows(message Message) bool {
	if ticket.Kind == "probe" {
		return message.Op == "info" && message.DeviceID == ""
	}
	switch message.Op {
	case "register":
		return ticket.Kind == "host" && ticket.Device == message.DeviceID && len(message.OwnerKey) == 32
	case "accept":
		return ticket.Kind == "host" && ticket.Device == message.DeviceID
	case "exchange":
		return ticket.Version == 2 && ticket.Kind == "viewer" && ticket.targetDevice == message.DeviceID
	case "connect", "datagram":
		return ticket.Kind == "viewer" && ticket.targetDevice == message.DeviceID
	case "mux":
		return true
	case "info":
		return message.DeviceID == "" || devicePattern.MatchString(message.DeviceID)
	default:
		return false
	}
}

func (ticket relayTicket) allowsOnlineStatus(deviceID string) bool {
	return ticket.Kind != "probe" && (deviceID == ticket.Device || ticket.Kind == "viewer" && deviceID == ticket.targetDevice)
}

// ReadTicketKeys reads the public verification keys for one or more active signing keys.
func ReadTicketKeys(path string) (map[string]ed25519.PublicKey, error) {
	file, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer file.Close()
	keys := make(map[string]ed25519.PublicKey)
	scanner := bufio.NewScanner(file)
	for line := 1; scanner.Scan(); line++ {
		text := strings.TrimSpace(scanner.Text())
		if text == "" || strings.HasPrefix(text, "#") {
			continue
		}
		fields := strings.Fields(text)
		if len(fields) != 2 || !ticketKIDPattern.MatchString(fields[0]) ||
			len(fields[1]) != ticketB64.EncodedLen(ed25519.PublicKeySize) {
			return nil, fmt.Errorf("invalid ticket public key at line %d", line)
		}
		kid := fields[0]
		key, valid := decodeTicketB64(fields[1])
		if !valid || keys[kid] != nil {
			return nil, fmt.Errorf("invalid or duplicate ticket public key at line %d", line)
		}
		keys[kid] = key
	}
	if err := scanner.Err(); err != nil {
		return nil, err
	}
	if len(keys) == 0 {
		return nil, errors.New("ticket public key file has no keys")
	}
	return keys, nil
}
