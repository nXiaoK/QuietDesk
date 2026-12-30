package relay

import (
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net/http"
	"strconv"
	"time"
)

const (
	UsagePath          = "/api/v1/relay/usage"
	HeartbeatPath      = "/api/v1/relay/heartbeat"
	UpdateDownloadPath = "/api/v1/relay/update/download"
	UsageWindow        = 5 * time.Minute
	UsageMaxBody       = 128 << 10
	UsageMaxBatch      = 256
)

type UsageReport struct {
	Version int           `json:"v"`
	Boot    string        `json:"boot"`
	Records []UsageRecord `json:"records"`
}

type UsageRecord struct {
	UID     string `json:"uid"`
	Device  string `json:"dev"`
	Target  string `json:"tgt"`
	Day     int64  `json:"day"`
	TCP     int64  `json:"tcp"`
	UDP     int64  `json:"udp"`
	Seconds int64  `json:"seconds"`
}

// Heartbeat is the node's own account of its load, sent with the usage key to HeartbeatPath.
// Account servers without that route answer 404 and keep relying on their outbound probe.
type Heartbeat struct {
	SlotsUsed              int           `json:"slotsUsed,omitempty"`
	SlotCapacity           int           `json:"slotCapacity,omitempty"`
	SlotRejections         uint64        `json:"slotRejections,omitempty"`
	PendingTunnels         int           `json:"pendingTunnels,omitempty"`
	ForwardedDatagramBytes uint64        `json:"forwardedDatagramBytes,omitempty"`
	RateLimitedDatagrams   uint64        `json:"rateLimitedDatagrams,omitempty"`
	UDPHealth              *UDPHeartbeat `json:"udpHealth,omitempty"`
	Version                int           `json:"v"`
	Boot                   string        `json:"boot"`
	Devices                int           `json:"devices"`
	Tunnels                int           `json:"tunnels"`
	Draining               bool          `json:"draining,omitempty"`
	RelayVersion           string        `json:"relayVersion,omitempty"`
	Platform               string        `json:"platform,omitempty"`
	ManagedUpdate          bool          `json:"managedUpdate,omitempty"`
	UpdateStatus           string        `json:"updateStatus,omitempty"`
	// UpdateDetail is the node's reason for a failed status, shown to the administrator only.
	UpdateDetail string `json:"updateDetail,omitempty"`
	// Non-empty only on nodes supporting manager-provided proxy changes.
	ProxyRoute string `json:"proxyRoute,omitempty"`
	ProxyIssue string `json:"proxyIssue,omitempty"`
}

// ManagementProxy is omitted for older peers. An explicit empty value selects direct HTTPS.
type HeartbeatReply struct {
	OK              bool            `json:"ok"`
	Update          json.RawMessage `json:"update,omitempty"`
	ManagementProxy *string         `json:"managementProxy,omitempty"`
}

const heartbeatMaxCount = 1 << 20

const heartbeatMaxBytes = 1024

func DecodeHeartbeat(body []byte) (Heartbeat, error) {
	var beat Heartbeat
	if len(body) > heartbeatMaxBytes || json.Unmarshal(body, &beat) != nil || beat.Version != 1 || !ValidUsageID(beat.Boot) ||
		len(beat.RelayVersion) > 64 || len(beat.Platform) > 48 || len(beat.UpdateStatus) > 48 || len(beat.UpdateDetail) > 160 ||
		beat.SlotCapacity < 0 || beat.SlotCapacity > 65536 || beat.SlotsUsed < 0 || beat.SlotsUsed > beat.SlotCapacity ||
		beat.PendingTunnels < 0 || beat.PendingTunnels > heartbeatMaxCount ||
		beat.Devices < 0 || beat.Devices > heartbeatMaxCount || beat.Tunnels < 0 || beat.Tunnels > heartbeatMaxCount {
		return Heartbeat{}, ErrUsageFormat
	}
	if beat.UDPHealth != nil && !beat.UDPHealth.valid(beat) {
		return Heartbeat{}, ErrUsageFormat
	}
	if beat.ProxyRoute != "" && beat.ProxyRoute != "direct" {
		if _, err := hex.DecodeString(beat.ProxyRoute); len(beat.ProxyRoute) != 32 || err != nil {
			return Heartbeat{}, ErrUsageFormat
		}
	}
	switch beat.ProxyIssue {
	case "", "invalid", "unreachable", "storage":
	default:
		return Heartbeat{}, ErrUsageFormat
	}
	return beat, nil
}

type UsageAuth struct {
	Node  string
	Time  int64
	Nonce string
	mac   []byte
}

var ErrUsageFormat = errors.New("invalid relay usage envelope")

func ValidUsageID(value string) bool {
	if len(value) != ticketB64.EncodedLen(16) {
		return false
	}
	data, ok := decodeTicketB64(value)
	return ok && len(data) == 16
}

func NewUsageID() (string, error) {
	var nonce [16]byte
	if _, err := rand.Read(nonce[:]); err != nil {
		return "", err
	}
	return ticketB64.EncodeToString(nonce[:]), nil
}

func UsageDay(now time.Time) int64 { return now.Unix() / 86400 }

func ReadUsageAuth(headers http.Header) (UsageAuth, error) {
	single := func(name string) string {
		if values := headers.Values(name); len(values) == 1 {
			return values[0]
		}
		return ""
	}
	node, nonce := single("X-QD-Relay-Node"), single("X-QD-Relay-Nonce")
	rawTime := single("X-QD-Relay-Time")
	at, err := strconv.ParseInt(rawTime, 10, 64)
	rawMAC := single("X-QD-Relay-Auth")
	if len(rawMAC) != ticketB64.EncodedLen(sha256.Size) {
		return UsageAuth{}, ErrUsageFormat
	}
	mac, ok := decodeTicketB64(rawMAC)
	if err != nil || strconv.FormatInt(at, 10) != rawTime || !ok || len(mac) != sha256.Size ||
		!ticketNodePattern.MatchString(node) || !ValidUsageID(nonce) {
		return UsageAuth{}, ErrUsageFormat
	}
	return UsageAuth{Node: node, Time: at, Nonce: nonce, mac: mac}, nil
}

func (a UsageAuth) ValidAt(now time.Time) bool {
	return a.Time >= now.Add(-UsageWindow).Unix() && a.Time <= now.Add(UsageWindow).Unix()
}

const (
	usageMACLabel          = "QuietDesk relay usage v1"
	heartbeatMACLabel      = "QuietDesk relay heartbeat v1"
	updateDownloadMACLabel = "QuietDesk relay update download v1"
)

func (a UsageAuth) Verify(key, body []byte) bool {
	return hmac.Equal(a.mac, usageMAC(usageMACLabel, key, body, a.Node, strconv.FormatInt(a.Time, 10), a.Nonce))
}

// VerifyHeartbeat uses its own label so a usage report can never be replayed as a heartbeat.
func (a UsageAuth) VerifyHeartbeat(key, body []byte) bool {
	return hmac.Equal(a.mac, usageMAC(heartbeatMACLabel, key, body, a.Node, strconv.FormatInt(a.Time, 10), a.Nonce))
}

func (a UsageAuth) VerifyUpdateDownload(key, body []byte) bool {
	return hmac.Equal(a.mac, usageMAC(updateDownloadMACLabel, key, body, a.Node, strconv.FormatInt(a.Time, 10), a.Nonce))
}

func usageMAC(label string, key, body []byte, node, at, nonce string) []byte {
	digest := sha256.Sum256(body)
	h := hmac.New(sha256.New, key)
	h.Write([]byte(label + "\n" + node + "\n" + at + "\n" + nonce + "\n" + hex.EncodeToString(digest[:])))
	return h.Sum(nil)
}

func signUsage(headers http.Header, label string, key, body []byte, node string, now time.Time) error {
	nonce, err := NewUsageID()
	if err != nil {
		return err
	}
	at := strconv.FormatInt(now.Unix(), 10)
	headers.Set("X-QD-Relay-Node", node)
	headers.Set("X-QD-Relay-Time", at)
	headers.Set("X-QD-Relay-Nonce", nonce)
	headers.Set("X-QD-Relay-Auth", ticketB64.EncodeToString(usageMAC(label, key, body, node, at, nonce)))
	return nil
}

func DecodeUsageReport(body []byte, auth UsageAuth) (UsageReport, error) {
	var report UsageReport
	if len(body) > UsageMaxBody || json.Unmarshal(body, &report) != nil || report.Version != 1 || !ValidUsageID(report.Boot) ||
		len(report.Records) == 0 || len(report.Records) > UsageMaxBatch {
		return UsageReport{}, ErrUsageFormat
	}
	type identity struct {
		uid string
		day int64
	}
	seen := make(map[identity]bool, len(report.Records))
	for _, row := range report.Records {
		id := identity{row.UID, row.Day}
		if seen[id] || !ValidUsageID(row.UID) || !ticketDevicePattern.MatchString(row.Device) || !ticketDevicePattern.MatchString(row.Target) ||
			row.Day <= 0 || row.Day > auth.Time/86400 || row.TCP < 0 || row.UDP < 0 || row.Seconds < 0 || row.Seconds > 86400 {
			return UsageReport{}, ErrUsageFormat
		}
		seen[id] = true
	}
	return report, nil
}
