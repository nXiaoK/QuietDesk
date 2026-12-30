package wire

const (
	AssistDevicePath = "/assist/device"
	AssistGuestPath  = "/assist/guest"
)

type AssistAction string

const (
	AssistCreate    AssistAction = "create"
	AssistClaim     AssistAction = "claim"
	AssistStatus    AssistAction = "status"
	AssistDecide    AssistAction = "decide"
	AssistHandoff   AssistAction = "handoff"
	AssistConnected AssistAction = "connected"
	AssistClose     AssistAction = "close"
)

type AssistState string

const (
	AssistWaiting      AssistState = "waiting"
	AssistConfirmation AssistState = "confirmation"
	AssistApproved     AssistState = "approved"
	AssistActive       AssistState = "connected"
	AssistDenied       AssistState = "denied"
	AssistRevoked      AssistState = "revoked"
	AssistExpired      AssistState = "expired"
	AssistEnded        AssistState = "ended"
)

func (s AssistState) Live() bool {
	switch s {
	case AssistWaiting, AssistConfirmation, AssistApproved, AssistActive:
		return true
	}
	return false
}

type AssistDecision string

const (
	AssistDeny        AssistDecision = "deny"
	AssistView        AssistDecision = "view"
	AssistViewControl AssistDecision = "view_control"
)

type AssistRequest struct {
	Exchange   bool           `json:"exchange,omitempty"`
	Action     AssistAction   `json:"action"`
	Invite     string         `json:"invite,omitempty"`
	Code       string         `json:"code,omitempty"`
	Decision   AssistDecision `json:"decision,omitempty"`
	GuestToken string         `json:"guestToken,omitempty"`
}

// AssistConsumption is a local projection from the authenticated viewer
// kernel. It never contains the invite secret, a relay ticket or its endpoint.
type AssistConsumption struct {
	Session string        `json:"session"`
	Name    string        `json:"name,omitempty"`
	Usage   ExchangeUsage `json:"usage"`
}

type AssistStatusResponse struct {
	Consumption *AssistConsumption `json:"consumption,omitempty"`
	Invite      string             `json:"invite"`
	State       AssistState        `json:"state"`
	Reason      string             `json:"reason,omitempty"`
	ExpiresAt   int64              `json:"expiresAt"`
	PollAfter   int                `json:"pollAfter,omitempty"`
	Lease       int                `json:"lease,omitempty"`
	Technician  string             `json:"technician,omitempty"`
	Permission  AssistDecision     `json:"permission,omitempty"`
	Handoff     *AssistRoute       `json:"handoff,omitempty"`
}

type AssistRoute struct {
	Owned    bool               `json:"owned,omitempty"`
	Exchange *ExchangeCandidate `json:"exchange,omitempty"`
	// LocalPort is written exclusively by the authenticated viewer kernel.
	LocalPort uint16              `json:"localPort,omitempty"`
	Session   string              `json:"session"`
	Relay     RelayTicketResponse `json:"relay"`
	Password  string              `json:"password"`
}
