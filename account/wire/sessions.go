package wire

const (
	EventSessionIncoming EventType = "session.incoming"
	EventSessionEnded    EventType = "session.ended"
)

type CreateSessionRequest struct {
	Exchange bool `json:"exchange,omitempty"`
	Target   int  `json:"target"`
}

type SessionRouteKind string

const (
	SessionRelay SessionRouteKind = "relay"
)

type SessionHost struct {
	NID      int    `json:"nid"`
	Name     string `json:"name"`
	Platform string `json:"platform"`
}

type SessionViewer struct {
	SessionHost
	UUID      string `json:"uuid"`
	Account   string `json:"account"`
	AccountID string `json:"accountID,omitempty"`
}

type RelayRoute struct {
	Mux1       bool    `json:"mux1,omitempty"`
	Node       string  `json:"node"`
	Endpoint   string  `json:"endpoint"`
	CertSHA256 *string `json:"certSHA256"`
	DeviceID   string  `json:"deviceID"`
	Ticket     string  `json:"ticket"`
}

type SessionRoute struct {
	Kind SessionRouteKind `json:"kind"`
	*RelayRoute
	UDP *bool `json:"udp,omitempty"`
}

type SessionOffer struct {
	IDSwitch       bool           `json:"idSwitch,omitempty"`
	ExchangeTarget string         `json:"exchangeTarget,omitempty"`
	Session        string         `json:"session"`
	ExpiresAt      int64          `json:"expiresAt"`
	Host           SessionHost    `json:"host"`
	Routes         []SessionRoute `json:"routes"`
}

type SessionHeartbeatRequest struct {
	State string           `json:"state"`
	Route SessionRouteKind `json:"route"`
}

type SessionHeartbeatResponse struct {
	OK  bool `json:"ok"`
	TTL int  `json:"ttl"`
}

type SessionResult string

const (
	SessionOK        SessionResult = "ok"
	SessionBadSecret SessionResult = "bad_secret"
	SessionDenied    SessionResult = "denied"
	SessionLocked    SessionResult = "locked"
	SessionFailed    SessionResult = "failed"
	SessionTimeout   SessionResult = "timeout"
)

type EndSessionRequest struct {
	Result  SessionResult `json:"result"`
	Seconds int64         `json:"seconds"`
}

type RelayTicketRequest struct {
	Owned      *OwnedRelayRef `json:"owned,omitempty"`
	Switch     bool           `json:"switch,omitempty"`
	Traffic    *TrafficGrant  `json:"traffic,omitempty"`
	AvoidNodes []string       `json:"avoidNodes,omitempty"`
	Node       string         `json:"node,omitempty"`
	AvoidNode  string         `json:"avoidNode,omitempty"`
	Kind       TicketKind     `json:"kind"`
	Target     string         `json:"target,omitempty"`
	Session    string         `json:"session,omitempty"`
}

// A viewer prepares a handoff after selecting an authorized route. The
// original host claims it once, without receiving the viewer's route details.
type RelayHandoffRequest struct {
	Session    string `json:"session"`
	Node       string `json:"node,omitempty"`
	Viewer     string `json:"viewer,omitempty"`
	Generation int64  `json:"generation,omitempty"`
	Boot       string `json:"boot,omitempty"`
}

type RelayHandoffResponse struct {
	OK   bool   `json:"ok"`
	Node string `json:"node,omitempty"`
}

type RelayTicketResponse struct {
	RelayRoute
	Exp         int64           `json:"exp"`
	Alternative *RelayCandidate `json:"alternative,omitempty"`
	// Only a metered primary host needs to renew exchange measurements.
	ExchangeGeneration int64 `json:"exchangeGeneration,omitempty"`
	// Platform viewer hint, independent of the host's transient media listener.
	UDP *bool `json:"udp,omitempty"`
}

// RelayCandidate carries no credentials. Only the account service suggests endpoints.
type RelayCandidate struct {
	Node     string `json:"node"`
	Endpoint string `json:"endpoint"`
}

type SessionIncomingEvent struct {
	Session   string             `json:"session"`
	ExpiresAt int64              `json:"expiresAt"`
	Routes    []SessionRouteKind `json:"routes"`
	Viewer    SessionViewer      `json:"viewer"`
}

type SessionEndedEvent struct {
	Session string        `json:"session"`
	Reason  SessionResult `json:"reason"`
}
