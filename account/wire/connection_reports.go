package wire

import (
	"regexp"
	"slices"
)

const (
	ConnectionReportPath  = "/diagnostics/connections"
	MaxReportBytes        = 48 * 1024
	MaxMediaTransitions   = 64
	MaxPeerObservations   = 32
	MaxReportMilliseconds = 366 * 24 * 60 * 60 * 1000
)

// ConnectionReport is the identified, per-device opt-in diagnostic. ReportID
// is generated locally for this attempt and is unrelated to the wire session.
// No free-form messages, addresses, user input, file names or secrets.
type ConnectionReport struct {
	ReportID     string  `json:"reportID"`
	Version      string  `json:"version,omitempty"`
	Role         string  `json:"role"`
	Entry        string  `json:"entry,omitempty"`
	Result       string  `json:"result"`
	Reason       string  `json:"reason,omitempty"`
	StartedAt    int64   `json:"startedAt"`
	DurationMS   uint64  `json:"durationMs"`
	ConnectedMS  *uint64 `json:"connectedMs,omitempty"`
	FirstFrameMS *uint64 `json:"firstFrameMs,omitempty"`
	RoundTripMS  *uint32 `json:"roundTripMs,omitempty"`
	ControlRoute string  `json:"controlRoute,omitempty"`
	MediaRoute   string  `json:"mediaRoute,omitempty"`
	PeerPlatform string  `json:"peerPlatform,omitempty"`
	ConnectionPicture
	SentBytes     *uint64           `json:"sentBytes,omitempty"`
	ReceivedBytes *uint64           `json:"receivedBytes,omitempty"`
	DroppedMedia  uint32            `json:"droppedMedia,omitempty"`
	DroppedPeer   uint32            `json:"droppedPeer,omitempty"`
	Media         []MediaTransition `json:"mediaTransitions,omitempty"`
	Peers         []PeerObservation `json:"peerObservations,omitempty"`
}

// The last configuration on a report can differ from the one in effect
// when a path change was requested. Missing values are unknown.
type ConnectionPicture struct {
	Codec     string `json:"codec,omitempty"`
	Chroma    string `json:"chroma,omitempty"`
	Width     uint32 `json:"width,omitempty"`
	Height    uint32 `json:"height,omitempty"`
	FPS       uint32 `json:"fps,omitempty"`
	VideoKbps uint32 `json:"videoKbps,omitempty"`
}

func (p ConnectionPicture) valid() bool {
	return slices.Contains([]string{"", "h264", "hevc", "av1"}, p.Codec) &&
		(p.Chroma == "" || p.Codec == "hevc" && (p.Chroma == "yuv420" || p.Chroma == "yuv444")) &&
		p.Width <= 65536 && p.Height <= 65536 && p.FPS <= 1000 && p.VideoKbps <= 10_000_000
}

// Codes follow MediaPathDiagnostic and RelayPeerProbeReason on Apple and
// their Rust counterparts. An omitted measurement is different from zero.
type MediaTransition struct {
	AtMS             uint64             `json:"atMs"`
	ConnectionID     uint32             `json:"connectionID"`
	Phase            uint8              `json:"phase"`
	Path             uint8              `json:"path"`
	Epoch            uint32             `json:"epoch,omitempty"`
	Cause            uint8              `json:"cause,omitempty"`
	Failure          uint8              `json:"failure,omitempty"`
	RetryMS          *uint32            `json:"retryMs,omitempty"`
	PongAgeMS        *uint32            `json:"pongAgeMs,omitempty"`
	VideoAgeMS       *uint32            `json:"videoAgeMs,omitempty"`
	DecodeAgeMS      *uint32            `json:"decodeAgeMs,omitempty"`
	FeedbackAgeMS    *uint32            `json:"feedbackAgeMs,omitempty"`
	RepairAgeMS      *uint32            `json:"repairAgeMs,omitempty"`
	ExpiredAgeMS     *uint32            `json:"expiredAgeMs,omitempty"`
	LossPermille     *uint32            `json:"lossPermille,omitempty"`
	RelayedUDP       bool               `json:"relayedUDP,omitempty"`
	DirectPeer       bool               `json:"directPeer,omitempty"`
	IncompleteRepair bool               `json:"incompleteRepair,omitempty"`
	Picture          *ConnectionPicture `json:"picture,omitempty"`
}

// Request and retry events measure the disruption. Commits and aborts
// repeat the same cause code with later observations.
func (m MediaTransition) Disruption() bool {
	return (m.Phase == 1 || m.Phase == 6) && m.Cause >= 14 && m.Cause <= 16
}

type PeerObservation struct {
	AtMS           uint64 `json:"atMs"`
	Reason         uint8  `json:"reason"`
	PeerTrace      uint32 `json:"peerTrace,omitempty"`
	StatusOnly     bool   `json:"statusOnly,omitempty"`
	Targets        uint32 `json:"targets,omitempty"`
	TargetsIPv6    uint32 `json:"targetsIPv6,omitempty"`
	ChecksIssued   uint32 `json:"checksIssued,omitempty"`
	ChecksSent     uint32 `json:"checksSent,omitempty"`
	ChecksReceived uint32 `json:"checksReceived,omitempty"`
	DirectReplies  uint32 `json:"directReplies,omitempty"`
	RelayReplies   uint32 `json:"relayReplies,omitempty"`
	Nomination     bool   `json:"nomination,omitempty"`
}

var reportID = regexp.MustCompile(`^[a-f0-9]{32}$`)

func (r ConnectionReport) Final() bool { return r.Result != "connecting" && r.Result != "connected" }

func (r ConnectionReport) Valid() bool {
	if !reportID.MatchString(r.ReportID) || (r.Version != "unknown" && !diagnosticVersion.MatchString(r.Version)) ||
		(r.Role != "viewer" && r.Role != "host") ||
		!slices.Contains([]string{"", "account", "id", "manual", "lan", "relay", "invite", "assist", "incoming", "unattended", "browser"}, r.Entry) ||
		!slices.Contains([]string{"connecting", "connected", "ended", "failed", "interrupted", "denied", "cancelled"}, r.Result) ||
		!slices.Contains([]string{"", "unknown", "normal", "local", "remote", "network", "timeout", "unavailable", "auth", "permission", "busy", "media", "protocol", "internal", "cancelled"}, r.Reason) ||
		!slices.Contains([]string{"", "unavailable", "direct", "relay", "tailnet"}, r.ControlRoute) ||
		!slices.Contains([]string{"", "negotiating", "reconnecting", "paused", "udpTrial", "directCompatibleTCP", "relayCompatibleTCP", "directTCP", "relayTCP", "directUDP", "relayUDP", "punchedUDP", "tailnetCompatibleTCP", "tailnetTCP", "tailnetUDP"}, r.MediaRoute) ||
		!slices.Contains([]string{"", "windows", "macos", "ios", "android", "linux", "browser"}, r.PeerPlatform) ||
		!r.ConnectionPicture.valid() ||
		r.StartedAt <= 0 || r.StartedAt > 4102444800 || r.DurationMS > MaxReportMilliseconds ||
		(r.ConnectedMS != nil && *r.ConnectedMS > r.DurationMS) || (r.FirstFrameMS != nil && *r.FirstFrameMS > r.DurationMS) ||
		!boundedAge(r.RoundTripMS) || len(r.Media) > MaxMediaTransitions || len(r.Peers) > MaxPeerObservations {
		return false
	}
	for _, m := range r.Media {
		if m.AtMS > r.DurationMS || m.ConnectionID == 0 || m.ConnectionID > 0x7fffffff || m.Phase < 1 || m.Phase > 7 ||
			m.Path < 1 || m.Path > 3 || (m.Cause > 6 && m.Cause < 10) || m.Cause > 17 || m.Failure > 7 ||
			(m.Picture != nil && (!m.Disruption() || !m.Picture.valid())) ||
			(m.LossPermille != nil && *m.LossPermille > 1000) ||
			!boundedAge(m.RetryMS) || !boundedAge(m.PongAgeMS) || !boundedAge(m.VideoAgeMS) ||
			!boundedAge(m.DecodeAgeMS) || !boundedAge(m.FeedbackAgeMS) || !boundedAge(m.RepairAgeMS) || !boundedAge(m.ExpiredAgeMS) {
			return false
		}
	}
	for _, p := range r.Peers {
		if p.AtMS > r.DurationMS || p.Reason < 1 || p.Reason > 16 || p.PeerTrace > 0x7fffffff || p.TargetsIPv6 > p.Targets || p.Targets > 1024 {
			return false
		}
		// Only the viewer checks the relay reply window during video recovery.
		if p.Reason == 16 && (!p.StatusOnly || r.Role != "viewer") {
			return false
		}
	}
	return true
}

func boundedAge(age *uint32) bool { return age == nil || *age <= 86400000 }
