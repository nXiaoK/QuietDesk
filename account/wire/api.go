package wire

import (
	"crypto/ed25519"
	"encoding/json"
	"net/http"
	"slices"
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
	OwnedRelay        bool  `json:"ownedRelay,omitempty"`
	CheckIn           bool  `json:"checkIn,omitempty"`
	IDRelaySwitch     bool  `json:"idRelaySwitch,omitempty"`
	ExchangeRelay     bool  `json:"exchangeRelay,omitempty"`
	PlatformRelayList bool  `json:"platformRelayList,omitempty"`
	PlatformRelay     bool  `json:"platformRelay"`
	ClientRouteSwitch bool  `json:"clientRouteSwitch,omitempty"`
	RelayReselect     bool  `json:"relayReselect,omitempty"`
	IDConnect         bool  `json:"idConnect"`
	SessionNotes      bool  `json:"sessionNotes,omitempty"`
	AddressBook       bool  `json:"addressBook,omitempty"`
	TemporaryAssist   bool  `json:"temporaryAssist,omitempty"`
	DeviceRecordID    bool  `json:"deviceRecordID,omitempty"`
	PublicDirect      bool  `json:"publicDirect,omitempty"`
	RelayConfigs      bool  `json:"relayConfigs,omitempty"`
	Reports           bool  `json:"reports,omitempty"`
	ClientIncidents   bool  `json:"clientIncidents,omitempty"`
	ConnectionReports bool  `json:"connectionReports,omitempty"`
	MailConfigured    *bool `json:"mailConfigured,omitempty"`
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
	OwnedRelays    []OwnedRelayRef       `json:"ownedRelays,omitempty"`
	UUID           string                `json:"uuid"`
	NativeDeviceID string                `json:"nativeDeviceID,omitempty"`
	NID            int                   `json:"nid"`
	Name           string                `json:"name"`
	Platform       string                `json:"platform"`
	Model          string                `json:"model"`
	AppVersion     string                `json:"appVersion"`
	Caps           []string              `json:"caps"`
	Online         bool                  `json:"online"`
	LastSeen       int64                 `json:"lastSeen"`
	Sharing        *bool                 `json:"sharing,omitempty"`
	Port           int                   `json:"port,omitempty"`
	UDP            *bool                 `json:"udp,omitempty"`
	AccountDirect  *bool                 `json:"accountDirect,omitempty"`
	PublicDirect   *PublicDirectEndpoint `json:"publicDirect,omitempty"`
	LAN            []string              `json:"lan,omitzero"`
	Relay          *RelayPresence        `json:"relay,omitempty"`
	IDConnect      *DirectoryIDConnect   `json:"idConnect,omitempty"`
}

type DirectoryIDConnect struct {
	Accept bool `json:"accept"`
}

type RenameDeviceRequest struct {
	Name string `json:"name"`
}

// OwnedRelayRef is an account-local binding, never a credential or an
// endpoint reported by the peer. Both devices resolve Config independently.
type OwnedRelayRef struct {
	Config     string `json:"config"`
	Node       string `json:"node"`
	Generation int64  `json:"generation"`
	Boot       string `json:"boot"`
}

func (r OwnedRelayRef) Valid() bool {
	return ValidRelayConfigID(r.Config) && ValidRelayNodeID(r.Node) && r.Generation > 0 && validTicketUsageID(r.Boot)
}

func ValidOwnedRelays(refs []OwnedRelayRef) bool {
	if len(refs) > MaxRelayConfigs {
		return false
	}
	for i, r := range refs {
		if !r.Valid() || slices.ContainsFunc(refs[:i], func(other OwnedRelayRef) bool { return other.Node == r.Node || other.Config == r.Config }) {
			return false
		}
	}
	return true
}

type PresenceRequest struct {
	// An empty array requests discovery. Omit on older clients and servers.
	OwnedRelays    []OwnedRelayRef       `json:"ownedRelays,omitzero"`
	NativeDeviceID string                `json:"nativeDeviceID,omitempty"`
	Sharing        bool                  `json:"sharing"`
	Port           int                   `json:"port"`
	UDP            bool                  `json:"udp"`
	AccountDirect  bool                  `json:"accountDirect"`
	PublicDirect   *PublicDirectEndpoint `json:"publicDirect,omitempty"`
	LAN            []string              `json:"lan"`
	Relay          *RelayPresence        `json:"relay,omitempty"`
	IDConnect      *IDConnectPresence    `json:"idConnect,omitempty"`
	AppVersion     string                `json:"appVersion"`
	Caps           []string              `json:"caps"`
}

type RelayPresence struct {
	IDSwitch           bool     `json:"idSwitch,omitempty"`
	ExchangeGeneration int64    `json:"exchangeGeneration,omitempty"`
	Exchange           bool     `json:"exchange,omitempty"`
	Node               string   `json:"node"`
	Online             bool     `json:"online"`
	Switchable         bool     `json:"switchable,omitempty"`
	Additional         []string `json:"additional,omitempty"`
}

const MaxAdditionalRelays = 8

func (r RelayPresence) Valid() bool {
	if r.IDSwitch && (!r.Switchable || !r.Online) || r.ExchangeGeneration < 0 || r.ExchangeGeneration != 0 && !r.Exchange ||
		r.Exchange && (!r.Switchable || !r.Online) || !ValidRelayNodeID(r.Node) || len(r.Additional) > MaxAdditionalRelays ||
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
	Session string `json:"session,omitempty"`
	Check   bool   `json:"check,omitempty"`
	Target  string `json:"target"`
	Node    string `json:"node,omitempty"`
}

type RelayNodeOption struct {
	Exchange bool   `json:"exchange,omitempty"`
	ID       string `json:"id"`
	Name     string `json:"name"`
	Region   string `json:"region,omitempty"`
}

type RelayNodesResponse struct {
	Registered bool              `json:"registered,omitempty"`
	Nodes      []RelayNodeOption `json:"nodes"`
}

type RelayRegistrationRequest struct {
	ExchangeSession    string `json:"exchangeSession,omitempty"`
	ExchangeGeneration int64  `json:"exchangeGeneration,omitempty"`
	Node               string `json:"node"`
	ExpiresAt          int64  `json:"expiresAt"`
}

type IDConnectPresence struct {
	Accept  bool `json:"accept"`
	Confirm bool `json:"confirm"`
}

type PresenceResponse struct {
	OwnedRelays []OwnedRelayRef `json:"ownedRelays,omitempty"`
	OK          bool            `json:"ok"`
	Interval    int             `json:"interval"`
	Rev         int64           `json:"rev"`
}

// SessionTraffic counts bytes on the reporting device across all session channels.
type SessionTraffic struct {
	Sent     int64 `json:"sent"`
	Received int64 `json:"received"`
	// LAN, public direct and hole-punched UDP, excluding relays.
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
	case "publicDirect":
		return r.Role == "viewer"
	default:
		return false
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
	PlatformRelays []PlatformRelayNode `json:"platformRelays,omitempty"`
	Rev            int64               `json:"rev"`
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
	CodeBadRequest         ErrorCode = "bad_request"
	CodeClockSkew          ErrorCode = "clock_skew"
	CodeBadSignature       ErrorCode = "bad_signature"
	CodeDeviceRevoked      ErrorCode = "device_revoked"
	CodeInvalidCredentials ErrorCode = "invalid_credentials"
	CodeTOTPRequired       ErrorCode = "totp_required"
	CodeTOTPSetupRequired  ErrorCode = "totp_setup_required"
	CodeTOTPInvalid        ErrorCode = "totp_invalid"
	CodeAccountDisabled    ErrorCode = "account_disabled"
	CodeEmailUnverified    ErrorCode = "email_unverified"
	CodeNotAllowed         ErrorCode = "not_allowed"
	CodeDenied             ErrorCode = "denied"
	CodeNotFound           ErrorCode = "not_found"
	CodeTargetUnavailable  ErrorCode = "target_unavailable"
	CodeDeviceConflict     ErrorCode = "device_conflict"
	CodeDeviceLimit        ErrorCode = "device_limit"
	CodeNoRoute            ErrorCode = "no_route"
	CodeCapacity           ErrorCode = "capacity"
	CodeExpired            ErrorCode = "expired"
	CodeTokenInvalid       ErrorCode = "token_invalid"
	CodeClientTooOld       ErrorCode = "client_too_old"
	CodePOWRequired        ErrorCode = "pow_required"
	CodePOWInvalid         ErrorCode = "pow_invalid"
	CodeRateLimited        ErrorCode = "rate_limited"
	CodeQuotaExceeded      ErrorCode = "quota_exceeded"
	CodeReplay             ErrorCode = "replay"
	CodeUpstreamError      ErrorCode = "upstream_error"
	CodeRelayUnavailable   ErrorCode = "relay_unavailable"
	CodeUnavailable        ErrorCode = "unavailable"
)

func (code ErrorCode) HTTPStatus() int {
	switch code {
	case CodeBadRequest, CodeClockSkew:
		return http.StatusBadRequest
	case CodeBadSignature, CodeDeviceRevoked, CodeInvalidCredentials, CodeTOTPRequired, CodeTOTPInvalid:
		return http.StatusUnauthorized
	case CodeAccountDisabled, CodeEmailUnverified, CodeNotAllowed, CodeDenied, CodeTOTPSetupRequired:
		return http.StatusForbidden
	case CodeNotFound, CodeTargetUnavailable:
		return http.StatusNotFound
	case CodeDeviceConflict, CodeDeviceLimit, CodeNoRoute, CodeCapacity, CodeReplay:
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
	ReasonCode string    `json:"reasonCode,omitempty"`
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
