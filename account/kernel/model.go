package kernel

import (
	"context"
	"errors"
	"io"
	"net/http"
	"net/netip"
	"time"

	"quietdesk/account/wire"
)

type Clock interface {
	Now() time.Time
	After(time.Duration) <-chan time.Time
}

type realClock struct{}

func (realClock) Now() time.Time                         { return time.Now() }
func (realClock) After(d time.Duration) <-chan time.Time { return time.After(d) }

type DeviceMetadata struct {
	Name           string   `json:"name"`
	NativeDeviceID string   `json:"nativeDeviceID,omitempty"`
	Platform       string   `json:"platform"`
	Model          string   `json:"model"`
	AppVersion     string   `json:"appVersion"`
	OSVersion      string   `json:"osVersion"`
	Caps           []string `json:"caps"`
}

type Options struct {
	StateDir          string
	StorageKey        []byte
	Device            DeviceMetadata
	DefaultServer     string
	Foreground        bool
	Clock             Clock
	Random            io.Reader
	Transport         *http.Transport
	OutboundProxy     *OutboundProxyConfig
	AllowLoopbackHTTP bool
	Nodes             NodeController
	LocalPrefixes     func() []netip.Prefix
	ProbeLatency      func(ctx context.Context, line wire.Line) (int, bool)
}

type PeerProbe struct {
	Reachable bool
	Direct    bool
	LatencyMs int
}

type PeerPinger interface {
	PeerPing(ctx context.Context, lineID string, ip netip.Addr) (PeerProbe, error)
}

type PublicNetworkPreference struct {
	Mode        string `json:"mode,omitempty"`
	FixedNodeID string `json:"fixedNodeID,omitempty"`
}

type PublicNetworkSnapshot struct {
	Mode                string `json:"mode"`
	FixedNodeID         string `json:"fixedNodeID,omitempty"`
	Override            bool   `json:"override"`
	ServerMode          string `json:"serverMode"`
	ServerFixedNodeID   string `json:"serverFixedNodeID,omitempty"`
	AllowClientOverride bool   `json:"allowClientOverride"`
}

type Phase string

const (
	LoggedOut Phase = "loggedOut"
	LoggingIn Phase = "loggingIn"
	LoggedIn  Phase = "loggedIn"
	Suspended Phase = "suspended"
)

type Error struct {
	Code    string `json:"code"`
	Message string `json:"message"`
}

func (e Error) Error() string { return e.Code }

var (
	ErrInvalid   = Error{"invalid", "参数无效"}
	ErrNoServer  = Error{"no_server", "请先配置账号服务器"}
	ErrNotLogged = Error{"not_logged_in", "尚未登录账号"}
	ErrInternal  = Error{"internal", "账号功能暂时不可用"}
	ErrNetwork   = Error{"network", "无法连接账号服务"}
	ErrNotFound  = Error{"not_found", "未找到指定设备"}
)

func PublicError(err error) Error {
	var typed Error
	if errors.As(err, &typed) {
		return typed
	}
	var api *serviceError
	if errors.As(err, &api) {
		return Error{string(api.reply.Error.Code), api.reply.Error.Message}
	}
	if errors.Is(err, context.DeadlineExceeded) {
		return ErrNetwork
	}
	return ErrInternal
}

type Settings struct {
	AccountDirect        bool `json:"accountDirect"`
	ConfirmAccountDirect bool `json:"confirmAccountDirect"`
}

type SettingsPatch struct {
	AccountDirect        *bool `json:"accountDirect,omitempty"`
	ConfirmAccountDirect *bool `json:"confirmAccountDirect,omitempty"`
}

type HostStatus struct {
	WindowsDesktopUnavailable bool                       `json:"windowsDesktopUnavailable,omitempty"`
	Sharing                   bool                       `json:"sharing"`
	Port                      int                        `json:"port"`
	UDP                       bool                       `json:"udp"`
	LAN                       []string                   `json:"lan"`
	LANPrefixes               []netip.Prefix             `json:"lanPrefixes,omitempty"`
	PublicDirect              *wire.PublicDirectEndpoint `json:"publicDirect,omitempty"`
}

type ServerSnapshot struct {
	URL          string              `json:"url"`
	Name         string              `json:"name"`
	Reachable    bool                `json:"reachable"`
	Pinned       bool                `json:"pinned"`
	Registration string              `json:"registration"`
	WebURL       string              `json:"webURL"`
	Features     wire.ServerFeatures `json:"features"`
}

type LoginSnapshot struct {
	Stage     string `json:"stage"`
	UserCode  string `json:"userCode"`
	ExpiresAt int64  `json:"expiresAt"`
	Error     *Error `json:"error"`
	Message   string `json:"message,omitempty"`
	WebURL    string `json:"webURL,omitempty"`
}

type AccountSnapshot struct {
	ID          string `json:"id"`
	Username    string `json:"username"`
	DisplayName string `json:"displayName"`
}

type DeviceSnapshot struct {
	UUID    string `json:"uuid"`
	NID     int    `json:"nid"`
	Name    string `json:"name"`
	CertExp int64  `json:"certExp"`
}

type PeerSnapshot struct {
	// RepresentedBy is only for picking a row in a connection list. Both
	// identities remain in the directory for authorization and explicit actions.
	RepresentedBy     string                       `json:"representedBy,omitempty"`
	WindowsUnattended bool                         `json:"windowsUnattended,omitempty"`
	RelayNode         string                       `json:"relayNode,omitempty"`
	RelaySwitchable   bool                         `json:"relaySwitchable,omitempty"`
	DialBack          bool                         `json:"dialBack,omitempty"`
	ManagedMachine    *wire.ManagedMachinePresence `json:"managedMachine,omitempty"`
	UUID              string                       `json:"uuid"`
	NativeDeviceID    string                       `json:"nativeDeviceID,omitempty"`
	NID               int                          `json:"nid"`
	Name              string                       `json:"name"`
	Platform          string                       `json:"platform"`
	Model             string                       `json:"model"`
	AppVersion        string                       `json:"appVersion"`
	Self              bool                         `json:"self"`
	Online            bool                         `json:"online"`
	LastSeen          int64                        `json:"lastSeen"`
	Status            string                       `json:"status"`
}

type LineSnapshot struct {
	ID                  string `json:"id"`
	Kind                string `json:"kind"`
	Name                string `json:"name"`
	NodeID              string `json:"nodeID,omitempty"`
	ControlURL          string `json:"controlURL,omitempty"`
	Enrollment          string `json:"enrollment"`
	CredentialExpiresAt *int64 `json:"credentialExpiresAt,omitempty"`
	Enabled             bool   `json:"enabled"`
	State               string `json:"state"`
	IP                  string `json:"ip"`
	AuthURL             string `json:"authURL"`
	Message             string `json:"message"`
	Peers               int    `json:"peers"`
	LatencyMs           int    `json:"latencyMs,omitempty"`
}

type Notice struct {
	ID   string `json:"id"`
	Type string `json:"type"`
	Text string `json:"text"`
	At   int64  `json:"at"`
	Line string `json:"line,omitempty"`
}

type Snapshot struct {
	PlatformRelays    []PlatformRelaySnapshot `json:"platformRelays,omitempty"`
	TelemetryRevision string                  `json:"telemetryRevision,omitempty"`

	ConnectionReportRevision string `json:"connectionReportRevision,omitempty"`

	DirectoryEpoch uint64                      `json:"directoryEpoch"`
	Rev            uint64                      `json:"rev"`
	Phase          Phase                       `json:"phase"`
	Server         ServerSnapshot              `json:"server"`
	Login          LoginSnapshot               `json:"login"`
	Account        *AccountSnapshot            `json:"account"`
	Device         DeviceSnapshot              `json:"device"`
	Lines          []LineSnapshot              `json:"lines"`
	PublicNetwork  *PublicNetworkSnapshot      `json:"publicNetwork,omitempty"`
	RelayConfigs   []wire.RelayConfig          `json:"relayConfigs,omitempty"`
	RelayEpoch     uint64                      `json:"relayEpoch,omitempty"`
	RelayRequests  []string                    `json:"relayRequests,omitempty"`
	Devices        []PeerSnapshot              `json:"devices"`
	Settings       Settings                    `json:"settings"`
	Revoked        []string                    `json:"revoked"`
	RevokedAt      map[string]int64            `json:"revokedAt,omitempty"`
	Notices        []Notice                    `json:"notices"`
	IDConnect      *IDConnectSnapshot          `json:"idConnect,omitempty"`
	Incoming       []wire.SessionIncomingEvent `json:"incoming,omitempty"`
	EndedSessions  []string                    `json:"endedSessions,omitempty"`
}

type ServerProbe struct {
	Name         string `json:"name,omitempty"`
	Registration string `json:"registration,omitempty"`
	NeedsPin     bool   `json:"needsPin"`
	Fingerprint  string `json:"fingerprint,omitempty"`
}

type PasswordLogin struct {
	Username string `json:"username"`
	Password string `json:"password"`
	TOTP     string `json:"totp,omitempty"`
}

type DeviceCode struct {
	UserCode  string `json:"userCode"`
	ExpiresAt int64  `json:"expiresAt"`
}
