package wire

import (
	"crypto/ed25519"
	"encoding/json"
	"time"
)

const (
	RelayTicketPrefix = "QDT1"
	relayTicketLabel  = "QuietDesk relay ticket v1\n"
)

type TicketKind string

const (
	TicketProbe  TicketKind = "probe"
	TicketHost   TicketKind = "host"
	TicketViewer TicketKind = "viewer"
)

type RelayTicket struct {
	Version    int        `json:"v"`
	KID        string     `json:"kid"`
	Issuer     string     `json:"iss"`
	Kind       TicketKind `json:"k"`
	Node       string     `json:"node"`
	DeviceUUID string     `json:"dev"`
	Target     string     `json:"tgt,omitempty"`
	ExpiresAt  int64      `json:"exp"`
	Kbps       int64      `json:"kbps"`
	UsageID    string     `json:"uid,omitempty"`
	Lease      string     `json:"lease,omitempty"`
	Boot       string     `json:"boot,omitempty"`
	Ceiling    int64      `json:"ceiling,omitempty"`
	Generation int64      `json:"generation,omitempty"`
}

func (t RelayTicket) valid() bool {
	if t.Version == 2 {
		if t.Kind != TicketViewer || t.UsageID != "" || !validTicketUsageID(t.Lease) || !validTicketUsageID(t.Boot) || t.Ceiling <= 0 || t.Generation <= 0 {
			return false
		}
	} else if t.Version != 1 || t.Lease != "" || t.Boot != "" || t.Ceiling != 0 || t.Generation != 0 {
		return false
	}
	if !ValidKID(t.KID) || !ValidServerID(t.Issuer) || !ValidRelayNodeID(t.Node) ||
		!ValidDeviceUUID(t.DeviceUUID) || t.ExpiresAt <= 0 || t.Kbps < 0 {
		return false
	}
	switch t.Kind {
	case TicketProbe:
		return t.Target == "" && t.UsageID == "" && t.Kbps == 0
	case TicketHost:
		return t.Target == "" && t.UsageID == ""
	case TicketViewer:
		return ValidDeviceUUID(t.Target) && (t.UsageID == "" || validTicketUsageID(t.UsageID))
	default:
		return false
	}
}

func validTicketUsageID(value string) bool {
	id, err := DecodeB64U(value)
	return err == nil && len(id) == 16
}

func SignRelayTicket(claims RelayTicket, key ed25519.PrivateKey) (string, error) {
	if !claims.valid() {
		return "", ErrFormat
	}
	return signToken(RelayTicketPrefix, relayTicketLabel, claims, key)
}

// ParseRelayTicket reads unverified claims.
func ParseRelayTicket(token string) (RelayTicket, error) {
	claims, _, _, err := parseRelayTicket(token)
	return claims, err
}

func parseRelayTicket(token string) (RelayTicket, []byte, []byte, error) {
	type signedClaims struct {
		RelayTicket
		Limit  *int64          `json:"kbps"`
		Target json.RawMessage `json:"tgt"`
	}
	decoded, payload, signature, err := parseToken[signedClaims](RelayTicketPrefix, token)
	if err != nil || decoded.Limit == nil {
		return RelayTicket{}, nil, nil, ErrFormat
	}
	claims := decoded.RelayTicket
	claims.Kbps = *decoded.Limit
	if len(decoded.Target) != 0 {
		if claims.Kind != TicketViewer || json.Unmarshal(decoded.Target, &claims.Target) != nil {
			return RelayTicket{}, nil, nil, ErrFormat
		}
	}
	if !claims.valid() {
		return RelayTicket{}, nil, nil, ErrFormat
	}
	return claims, payload, signature, nil
}

func VerifyRelayTicket(token string, keys map[string]ed25519.PublicKey, expectedIssuer, expectedNode string, now time.Time) (RelayTicket, error) {
	claims, payload, signature, err := parseRelayTicket(token)
	if err != nil || !verifyToken(relayTicketLabel, payload, signature, keys[claims.KID]) ||
		claims.Issuer != expectedIssuer || claims.Node != expectedNode || now.Unix() > claims.ExpiresAt {
		return RelayTicket{}, ErrFormat
	}
	return claims, nil
}

func (t RelayTicket) Allows(operation, deviceUUID string) bool {
	if t.Kind == TicketProbe {
		return operation == "info" && deviceUUID == ""
	}
	switch operation {
	case "register", "accept":
		return t.Kind == TicketHost && t.DeviceUUID == deviceUUID
	case "connect", "datagram":
		return t.Kind == TicketViewer && t.Target == deviceUUID
	case "info":
		return true
	default:
		return false
	}
}

func (t RelayTicket) AllowsOnlineStatus(deviceUUID string) bool {
	return t.Kind != TicketProbe && (deviceUUID == t.DeviceUUID || t.Kind == TicketViewer && deviceUUID == t.Target)
}
