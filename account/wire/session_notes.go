package wire

const SessionNotesPath = "/sessions/notes"

type SessionNotesRequest struct {
	Action  string `json:"action"`
	Session string `json:"session,omitempty"`
	Body    string `json:"body,omitempty"`
}

type SessionNote struct {
	Session    string `json:"session"`
	DeviceName string `json:"deviceName"`
	DeviceNID  int    `json:"deviceNid"`
	Direction  string `json:"direction"`
	State      string `json:"state"`
	Body       string `json:"body,omitempty"`
	ExpiresAt  int64  `json:"expiresAt,omitempty"`
}

type SessionNotesResponse struct {
	Notes []SessionNote `json:"notes,omitempty"`
}
