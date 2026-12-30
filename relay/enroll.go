package relay

import (
	"crypto/sha256"
	"encoding/hex"
	"strings"
)

// EnrollmentPortHeader is optional and only sent when preparing a platform
// enrollment. The server includes the chosen port in the address we sign.
const EnrollmentPortHeader = "X-QuietDesk-Relay-Port"

// EnrollmentHealthAddress keeps the container health check off the public
// TCP port, including when the relay operator explicitly selects 9091.
func EnrollmentHealthAddress(port string) string {
	if port == "9091" {
		return "127.0.0.1:9092"
	}
	return "127.0.0.1:9091"
}

// EnrollmentPlan contains public material only. Access credentials and signing
// keys are generated on the relay, never placed in the installation command.
type EnrollmentPlan struct {
	Node       string `json:"node"`
	Address    string `json:"address"`
	Issuer     string `json:"issuer"`
	TicketKeys string `json:"ticketKeys"`
	Platform   bool   `json:"platform,omitempty"`
}

// ValidEnrollmentNode is also the complete allowlist for generated systemd unit names.
func ValidEnrollmentNode(node string) bool { return ticketNodePattern.MatchString(node) }

func (p EnrollmentPlan) Valid() bool {
	return ValidEnrollmentNode(p.Node) && ticketIssuerPattern.MatchString(p.Issuer) && len(p.TicketKeys) > 0 && len(p.TicketKeys) <= 32768
}

type EnrollmentProof struct {
	Node      string `json:"node"`
	Pin       string `json:"pin"`
	Access    string `json:"access,omitempty"`
	Public    []byte `json:"public"`
	Signature []byte `json:"signature"`
}

func (p EnrollmentProof) Payload(token, issuer, address string) []byte {
	hash := sha256.Sum256([]byte(token))
	return []byte(strings.Join([]string{"quietdesk-relay-enroll-v1", hex.EncodeToString(hash[:]), issuer, p.Node, address, p.Pin, p.Access, hex.EncodeToString(p.Public)}, "\n"))
}
