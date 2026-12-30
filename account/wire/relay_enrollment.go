package wire

// The device API returns data only. The already authenticated client chooses
// the account origin and builds the deployment commands itself.
type RelayEnrollmentRequest struct {
	Name    string `json:"name"`
	Address string `json:"address"`
	Region  string `json:"region"`
	Carrier string `json:"carrier"`
}
type RelayEnrollmentTicket struct {
	Node      string `json:"node"`
	Token     string `json:"token"`
	ExpiresAt int64  `json:"expiresAt"`
}
