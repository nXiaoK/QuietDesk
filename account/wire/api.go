package wire

import (
	"crypto/ed25519"
	"encoding/json"
	"net/http"
	"slices"
	"strings"
)

const (
	APIPrefix       = "/api/v1"
	MaxAPIBodyBytes = 64 * 1024

	RegistrationClosed = "closed"
	RegistrationInvite = "invite"
	RegistrationOpen   = "open"
)

type ServerInfo struct {
	ServerID     string         `json:"serverID"`
	Name         string         `json:"name"`
	Version      string         `json:"version"`
	Time         int64          `json:"time"`
	Registration string         `json:"registration"`
	WebURL       string         `json:"webURL"`
	Features     ServerFeatures `json:"features"`
	CertKeys     []SigningKey   `json:"certKeys"`
	TicketKeys   []SigningKey   `json:"ticketKeys"`
	Policy       ServerPolicy   `json:"policy"`
}

type ServerFeatures struct {
	PlatformRelayList bool `json:"platformRelayList,omitempty"`

	Organizations       bool  `json:"organizations,omitempty"`
	PlatformNetwork     bool  `json:"platformNetwork"`
	PlatformRelay       bool  `json:"platformRelay"`
	ClientRouteSwitch   bool  `json:"clientRouteSwitch,omitempty"`
	RelayReselect       bool  `json:"relayReselect,omitempty"`
	IDConnect           bool  `json:"idConnect"`
	WakeRelay           bool  `json:"wakeRelay,omitempty"`
	WakeTestDevices     bool  `json:"wakeTestDevices,omitempty"`
	BrowserHost         bool  `json:"browserHost,omitempty"`
	SessionNotes        bool  `json:"sessionNotes,omitempty"`
	AddressBook         bool  `json:"addressBook,omitempty"`
	ManagedMachines     bool  `json:"managedMachines,omitempty"`
	WindowsBootCheck    bool  `json:"windowsBootCheck,omitempty"`
	ScopedAssist        bool  `json:"scopedAssist,omitempty"`
	TemporaryAssist     bool  `json:"temporaryAssist,omitempty"`
	PersonalLines       bool  `json:"personalLines"`
	PublicNodeSelection bool  `json:"publicNodeSelection,omitempty"`
	PublicDERPUsage     bool  `json:"publicDERPUsage,omitempty"`
	DeviceRecordID      bool  `json:"deviceRecordID,omitempty"`
	PublicDirect        bool  `json:"publicDirect,omitempty"`
	RelayConfigs        bool  `json:"relayConfigs,omitempty"`
	Reports             bool  `json:"reports,omitempty"`
	ClientIncidents     bool  `json:"clientIncidents,omitempty"`
	ConnectionReports   bool  `json:"connectionReports,omitempty"`
	MailConfigured      *bool `json:"mailConfigured,omitempty"`

	OrganizationIdleLock bool `json:"organizationIdleLock,omitempty"`
}

const (
	PublicNetworkModeAuto  = "auto"
	PublicNetworkModeFixed = "fixed"
)

type PublicNetworkPolicy struct {
	Mode                string `json:"mode,omitempty"`
	FixedNodeID         string `json:"fixedNodeID,omitempty"`
	AllowClientOverride *bool  `json:"allowClientOverride,omitempty"`
}

func (p *PublicNetworkPolicy) Valid() bool {
	if p == nil {
		return true
	}
	switch p.Mode {
	case "", PublicNetworkModeAuto:
		return p.FixedNodeID == ""
	case PublicNetworkModeFixed:
		return ValidPublicNodeID(p.FixedNodeID)
	default:
		return false
	}
}

func (p *PublicNetworkPolicy) Effective() (mode, fixedNodeID string, allowClientOverride bool) {
	mode = PublicNetworkModeAuto
	allowClientOverride = true
	if p == nil {
		return mode, "", allowClientOverride
	}
	if p.Mode == PublicNetworkModeFixed && ValidPublicNodeID(p.FixedNodeID) {
		mode = PublicNetworkModeFixed
		fixedNodeID = p.FixedNodeID
	}
	if p.AllowClientOverride != nil {
		allowClientOverride = *p.AllowClientOverride
	}
	return mode, fixedNodeID, allowClientOverride
}

type SigningKey struct {
	KID string `json:"kid"`
	Pub string `json:"pub"`
}

func (key SigningKey) PublicKey() (ed25519.PublicKey, error) {
	return decodeB64USize(key.Pub, ed25519.PublicKeySize)
}

type ServerPolicy struct {
	CertTTL          int64             `json:"certTTL"`
	PresenceInterval int               `json:"presenceInterval"`
	MinClient        map[string]string `json:"minClient"`
	IDConnect        *IDSecurityPolicy `json:"idConnect,omitempty"`
}

type POWPurpose string

const (
	POWRegister   POWPurpose = "register"
	POWLogin      POWPurpose = "login"
	POWForgot     POWPurpose = "forgot"
	POWDeviceCode POWPurpose = "deviceCode"
)

type POWChallengeRequest struct {
	Purpose POWPurpose `json:"purpose"`
}

type DeviceRegistration struct {
	UUID       string   `json:"uuid"`
	Name       string   `json:"name"`
	Platform   string   `json:"platform"`
	Model      string   `json:"model"`
	AppVersion string   `json:"appVersion"`
	OSVersion  string   `json:"osVersion"`
	SignPub    string   `json:"signPub"`
	Caps       []string `json:"caps"`
}

func (device DeviceRegistration) PublicKey() (ed25519.PublicKey, error) {
	return decodeB64USize(device.SignPub, ed25519.PublicKeySize)
}

type LoginRequest struct {
	Username string             `json:"username"`
	Password string             `json:"password"`
	TOTP     string             `json:"totp,omitempty"`
	POW      *POWSolution       `json:"pow,omitempty"`
	Device   DeviceRegistration `json:"device"`
}

type EnrollRequest struct {
	Token  string             `json:"token"`
	Device DeviceRegistration `json:"device"`
}

type DeviceCodeRequest struct {
	Device DeviceRegistration `json:"device"`
	POW    *POWSolution       `json:"pow,omitempty"`
}

type DeviceCodeResponse struct {
	UserCode  string `json:"userCode"`
	PollToken string `json:"pollToken"`
	ExpiresAt int64  `json:"expiresAt"`
	Interval  int    `json:"interval"`
}

type DeviceCodePollRequest struct {
	PollToken string `json:"pollToken"`
}

type DeviceCodePendingResponse struct {
	Status string `json:"status"`
}

type AccountSummary struct {
	ID          string `json:"id"`
	Username    string `json:"username"`
	DisplayName string `json:"displayName"`
	Role        string `json:"role"`
}

type DeviceSummary struct {
	UUID string `json:"uuid"`
	NID  int    `json:"nid"`
	Name string `json:"name"`
}

type LoginResponse struct {
	Account    AccountSummary           `json:"account"`
	Device     DeviceSummary            `json:"device"`
	Cert       string                   `json:"cert"`
	CertExp    int64                    `json:"certExp"`
	ServerTime int64                    `json:"serverTime"`
	Approval   *DeviceApprovalChallenge `json:"approval,omitempty"`
}

type CertificateResponse struct {
	Cert    string `json:"cert"`
	CertExp int64  `json:"certExp"`
}

type DirectoryResponse struct {
	Rev         int64                 `json:"rev"`
	Devices     []DirectoryDevice     `json:"devices"`
	Permissions *IDConnectPermissions `json:"permissions,omitempty"`
}

type IDConnectPermissions struct {
	In  bool `json:"idConnectIn"`
	Out bool `json:"idConnectOut"`
}

type DirectoryDevice struct {
	ManagedMachine *ManagedMachinePresence `json:"managedMachine,omitempty"`
	UUID           string                  `json:"uuid"`
	NativeDeviceID string                  `json:"nativeDeviceID,omitempty"`
	NID            int                     `json:"nid"`
	Name           string                  `json:"name"`
	Platform       string                  `json:"platform"`
	Model          string                  `json:"model"`
	AppVersion     string                  `json:"appVersion"`
	Caps           []string                `json:"caps"`
	Online         bool                    `json:"online"`
	LastSeen       int64                   `json:"lastSeen"`
	Sharing        *bool                   `json:"sharing,omitempty"`
	Port           int                     `json:"port,omitempty"`
	UDP            *bool                   `json:"udp,omitempty"`
	AccountDirect  *bool                   `json:"accountDirect,omitempty"`
	PublicDirect   *PublicDirectEndpoint   `json:"publicDirect,omitempty"`
	LAN            []string                `json:"lan,omitzero"`
	Lines          []DirectoryLine         `json:"lines,omitzero"`
	Relay          *RelayPresence          `json:"relay,omitempty"`
	IDConnect      *DirectoryIDConnect     `json:"idConnect,omitempty"`
}

type DirectoryLine struct {
	Line      string `json:"line"`
	IP        string `json:"ip"`
	LatencyMs int    `json:"latencyMs,omitempty"`
}

type DirectoryIDConnect struct {
	Accept bool `json:"accept"`
}

type RenameDeviceRequest struct {
	Name string `json:"name"`
}

type PresenceRequest struct {
	NativeDeviceID string                `json:"nativeDeviceID,omitempty"`
	Sharing        bool                  `json:"sharing"`
	Port           int                   `json:"port"`
	UDP            bool                  `json:"udp"`
	AccountDirect  bool                  `json:"accountDirect"`
	PublicDirect   *PublicDirectEndpoint `json:"publicDirect,omitempty"`
	LAN            []string              `json:"lan"`
	Lines          []PresenceLine        `json:"lines"`
	Relay          *RelayPresence        `json:"relay,omitempty"`
	IDConnect      *IDConnectPresence    `json:"idConnect,omitempty"`
	AppVersion     string                `json:"appVersion"`
	Caps           []string              `json:"caps"`
}

type PresenceLine struct {
	Line      string `json:"line"`
	IP        string `json:"ip"`
	State     string `json:"state"`
	LatencyMs int    `json:"latencyMs,omitempty"`
}

// PublicDERPUsageDays is the reporting and deduplication window in UTC days, including today.
const PublicDERPUsageDays = 30

// PublicDERPUsageRequest reports cumulative DERP egress for one tsnet boot and UTC day.
// Direct is the cumulative peer-to-peer egress of the same boot and day; older clients omit it
// and older servers ignore it.
type PublicDERPUsageRequest struct {
	Boot       string `json:"boot"`
	Day        int64  `json:"day"`
	Bytes      int64  `json:"bytes"`
	Direct     int64  `json:"direct,omitempty"`
	ControlURL string `json:"controlURL"`
}

type RelayPresence struct {
	Node       string   `json:"node"`
	Online     bool     `json:"online"`
	Switchable bool     `json:"switchable,omitempty"`
	Additional []string `json:"additional,omitempty"`
}

const MaxAdditionalRelays = 8

func (r RelayPresence) Valid() bool {
	if !ValidRelayNodeID(r.Node) || len(r.Additional) > MaxAdditionalRelays ||
		len(r.Additional) != 0 && (!r.Online || !r.Switchable) {
		return false
	}
	for i, node := range r.Additional {
		if !ValidRelayNodeID(node) || node == r.Node || slices.Contains(r.Additional[:i], node) {
			return false
		}
	}
	return true
}

type RelayNodesRequest struct {
	Target string `json:"target"`
	Node   string `json:"node,omitempty"`
}

type RelayNodeOption struct {
	ID     string `json:"id"`
	Name   string `json:"name"`
	Region string `json:"region,omitempty"`
}

type RelayNodesResponse struct {
	Nodes []RelayNodeOption `json:"nodes"`
}

type RelayRegistrationRequest struct {
	Node      string `json:"node"`
	ExpiresAt int64  `json:"expiresAt"`
}

type IDConnectPresence struct {
	Accept  bool `json:"accept"`
	Confirm bool `json:"confirm"`
}

type PresenceResponse struct {
	OK       bool  `json:"ok"`
	Interval int   `json:"interval"`
	Rev      int64 `json:"rev"`
}

// SessionTraffic counts bytes on the reporting device across all session channels.
type SessionTraffic struct {
	Sent     int64 `json:"sent"`
	Received int64 `json:"received"`
	// LAN, public direct and hole-punched UDP, excluding relays and tailnets.
	DirectSent     *int64 `json:"directSent,omitempty"`
	DirectReceived *int64 `json:"directReceived,omitempty"`
}

func (t *SessionTraffic) Normalize() bool {
	valid := func(n int64) bool { return n >= 0 && n <= 1<<50 }
	if !valid(t.Sent) || !valid(t.Received) || (t.DirectSent == nil) != (t.DirectReceived == nil) {
		return false
	}
	if t.DirectSent != nil {
		if !valid(*t.DirectSent) || !valid(*t.DirectReceived) {
			return false
		}
		sent, received := min(*t.DirectSent, t.Sent), min(*t.DirectReceived, t.Received)
		t.DirectSent, t.DirectReceived = &sent, &received
	}
	return true
}

type SessionAuditRequest struct {
	Peer      string          `json:"peer"`
	Role      string          `json:"role"`
	Mode      string          `json:"mode"`
	Route     string          `json:"route"`
	StartedAt int64           `json:"startedAt"`
	EndedAt   int64           `json:"endedAt"`
	Result    string          `json:"result"`
	Reason    string          `json:"reason"`
	Traffic   *SessionTraffic `json:"traffic,omitempty"`
}

func (r SessionAuditRequest) ValidRoute() bool {
	switch r.Route {
	case "lan", "relay":
		return true
	case "line":
		return r.Role == "host"
	case "publicDirect":
		return r.Role == "viewer"
	default:
		line, labeled := strings.CutPrefix(r.Route, "line:")
		return labeled && ValidLineID(line)
	}
}

type EventType string

const (
	EventDirectoryChanged EventType = "directory.changed"
	EventDeviceRevoked    EventType = "device.revoked"
	EventAccountSignedOut EventType = "account.signedOut"
	EventLinesChanged     EventType = "lines.changed"
	EventPolicyChanged    EventType = "policy.changed"
	EventRelayRequested   EventType = "relay.requested"
	EventNewDevice        EventType = "notice.newDevice"
	EventDeviceApproval   EventType = "notice.deviceApproval"
)

type EventsResponse struct {
	Cursor int64   `json:"cursor"`
	Events []Event `json:"events,omitzero"`
	Reset  bool    `json:"reset,omitempty"`
}

type Event struct {
	Seq  int64           `json:"seq"`
	Type EventType       `json:"type"`
	Data json.RawMessage `json:"data"`
}

// RelayReset invalidates registrations even if removal and replacement arrive
// in one poll and the latest server info already advertises a healthy relay.
type PolicyChangedEvent struct {
	RelayReset bool `json:"relayReset,omitempty"`
}

type RevisionEvent struct {
	Rev int64 `json:"rev"`
}

type DeviceRevokedEvent struct {
	UUID string `json:"uuid"`
	At   int64  `json:"at,omitempty"`
}

type DeviceRemoveResponse struct {
	OK        bool  `json:"ok"`
	RevokedAt int64 `json:"revokedAt,omitempty"`
}

type AccountSignedOutEvent struct {
	Reason string `json:"reason"`
}

type NewDeviceEvent struct {
	UUID     string `json:"uuid"`
	Name     string `json:"name"`
	Platform string `json:"platform"`
	At       int64  `json:"at"`
}

const MaxPlatformRelays = 32

type PlatformRelayNode struct {
	ID     string `json:"id"`
	Name   string `json:"name"`
	Region string `json:"region,omitempty"`
	State  string `json:"state"`
}

type LinesResponse struct {
	PlatformRelays []PlatformRelayNode  `json:"platformRelays,omitempty"`
	Rev            int64                `json:"rev"`
	Lines          []Line               `json:"lines"`
	PublicNetwork  *PublicNetworkPolicy `json:"publicNetwork,omitempty"`
}

type Line struct {
	ID                  string `json:"id"`
	Kind                string `json:"kind"`
	Name                string `json:"name"`
	ControlURL          string `json:"controlURL"`
	Enrollment          string `json:"enrollment"`
	Priority            int    `json:"priority"`
	Hostname            string `json:"hostname,omitempty"`
	NodeID              string `json:"nodeID,omitempty"`
	CredentialExpiresAt *int64 `json:"credentialExpiresAt,omitempty"`
	Available           bool   `json:"available"`
	Reason              string `json:"reason"`
}

type LineEnrollResponse struct {
	Mode       string `json:"mode"`
	AuthKey    string `json:"authKey,omitempty"`
	ExpiresAt  int64  `json:"expiresAt,omitempty"`
	ControlURL string `json:"controlURL,omitempty"`
}

type LineNodeRequest struct {
	IP       string `json:"ip"`
	Hostname string `json:"hostname"`
}

type LineNodeResponse struct {
	OK       bool `json:"ok"`
	Verified bool `json:"verified"`
}

type EnrollmentTokenResponse struct {
	Token     string `json:"token"`
	Link      string `json:"link"`
	ExpiresAt int64  `json:"expiresAt"`
}

type DeviceCodeInfoResponse struct {
	Device PendingDevice `json:"device"`
}

type PendingDevice struct {
	Name      string `json:"name"`
	Platform  string `json:"platform"`
	Model     string `json:"model"`
	IP        string `json:"ip"`
	CreatedAt int64  `json:"createdAt"`
}

type DeviceCodeApprovalRequest struct {
	Approve bool `json:"approve"`
}

type WebLinkResponse struct {
	URL       string `json:"url"`
	ExpiresAt int64  `json:"expiresAt"`
}

type EmptyRequest struct{}

type OKResponse struct {
	OK bool `json:"ok"`
}

type ErrorCode string

const (
	CodeBadRequest                    ErrorCode = "bad_request"
	CodeClockSkew                     ErrorCode = "clock_skew"
	CodeBadSignature                  ErrorCode = "bad_signature"
	CodeDeviceRevoked                 ErrorCode = "device_revoked"
	CodeInvalidCredentials            ErrorCode = "invalid_credentials"
	CodeTOTPRequired                  ErrorCode = "totp_required"
	CodeTOTPSetupRequired             ErrorCode = "totp_setup_required"
	CodeTOTPInvalid                   ErrorCode = "totp_invalid"
	CodeAccountDisabled               ErrorCode = "account_disabled"
	CodeEmailUnverified               ErrorCode = "email_unverified"
	CodeNotAllowed                    ErrorCode = "not_allowed"
	CodeDenied                        ErrorCode = "denied"
	CodeNotFound                      ErrorCode = "not_found"
	CodeTargetUnavailable             ErrorCode = "target_unavailable"
	CodeOrganizationPolicyUnsupported ErrorCode = "organization_policy_unsupported"
	CodeOrganizationConflict          ErrorCode = "organization_conflict"
	CodeDeviceConflict                ErrorCode = "device_conflict"
	CodeDeviceLimit                   ErrorCode = "device_limit"
	CodeNoRoute                       ErrorCode = "no_route"
	CodeLineUnavailable               ErrorCode = "line_unavailable"
	CodeCapacity                      ErrorCode = "capacity"
	CodeExpired                       ErrorCode = "expired"
	CodeTokenInvalid                  ErrorCode = "token_invalid"
	CodeClientTooOld                  ErrorCode = "client_too_old"
	CodePOWRequired                   ErrorCode = "pow_required"
	CodePOWInvalid                    ErrorCode = "pow_invalid"
	CodeRateLimited                   ErrorCode = "rate_limited"
	CodeQuotaExceeded                 ErrorCode = "quota_exceeded"
	CodeReplay                        ErrorCode = "replay"
	CodeUpstreamError                 ErrorCode = "upstream_error"
	CodeRelayUnavailable              ErrorCode = "relay_unavailable"
	CodeUnavailable                   ErrorCode = "unavailable"
)

func (code ErrorCode) HTTPStatus() int {
	switch code {
	case CodeBadRequest, CodeClockSkew:
		return http.StatusBadRequest
	case CodeBadSignature, CodeDeviceRevoked, CodeInvalidCredentials, CodeTOTPRequired, CodeTOTPInvalid:
		return http.StatusUnauthorized
	case CodeAccountDisabled, CodeEmailUnverified, CodeNotAllowed, CodeDenied, CodeOrganizationPolicyUnsupported, CodeTOTPSetupRequired:
		return http.StatusForbidden
	case CodeNotFound, CodeTargetUnavailable:
		return http.StatusNotFound
	case CodeOrganizationConflict, CodeDeviceConflict, CodeDeviceLimit, CodeNoRoute, CodeLineUnavailable, CodeCapacity, CodeReplay:
		return http.StatusConflict
	case CodeExpired, CodeTokenInvalid:
		return http.StatusGone
	case CodeClientTooOld:
		return http.StatusUpgradeRequired
	case CodePOWRequired, CodePOWInvalid:
		return http.StatusPreconditionRequired
	case CodeRateLimited, CodeQuotaExceeded:
		return http.StatusTooManyRequests
	case CodeUpstreamError:
		return http.StatusBadGateway
	case CodeRelayUnavailable, CodeUnavailable:
		return http.StatusServiceUnavailable
	default:
		return http.StatusInternalServerError
	}
}

type APIError struct {
	Code       ErrorCode `json:"code"`
	Message    string    `json:"message"`
	RetryAfter int       `json:"retryAfter,omitempty"`
}

func (err APIError) Error() string {
	return string(err.Code) + ": " + err.Message
}

type ErrorResponse struct {
	Error      APIError      `json:"error"`
	ServerTime *int64        `json:"serverTime,omitempty"`
	Challenge  *POWChallenge `json:"challenge,omitempty"`
}
