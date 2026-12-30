package wire

// RelayHub has no addresses, pins, explicit account IDs or authority to connect.
// A membership or balance snapshot cannot substitute for a signed ticket.
type RelayHub struct {
	CheckIn             *CheckInSummary  `json:"checkIn,omitempty"`
	Updated             int64            `json:"updated"`
	Available           int64            `json:"available,string"`
	Held                int64            `json:"held,string"`
	Earned              int64            `json:"earned,string"`
	Spent               int64            `json:"spent,string"`
	PlatformDaily       int64            `json:"platformDaily,string"`
	PlatformRemaining   int64            `json:"platformRemaining,string"`
	PlatformReported    bool             `json:"platformReported"`
	Enabled             bool             `json:"enabled"`
	Consume             bool             `json:"consume"`
	CanConsume          bool             `json:"canConsume"`
	CanRegister         bool             `json:"canRegister"`
	CanShare            bool             `json:"canShare"`
	QualityFirst        *bool            `json:"qualityFirst,omitempty"`
	PriorityRevision    *int64           `json:"priorityRevision,omitempty"`
	ConsumptionRevision int64            `json:"consumptionRevision"`
	Preferences         RelayPreferences `json:"preferences"`
	Mine                []RelayNode      `json:"mine"`
	Plaza               []PlazaNode      `json:"plaza"`
	Leaders             []PlazaLeader    `json:"leaders"`
}

type RelayNode struct {
	ID          string `json:"id"`
	Name        string `json:"name"`
	Region      string `json:"region"`
	Carrier     string `json:"carrier"`
	Registered  bool   `json:"registered"`
	CanProbe    bool   `json:"canProbe"`
	Checking    bool   `json:"checking"`
	Checked     int64  `json:"checked"`
	UDP         bool   `json:"udp"`
	RTT         *int64 `json:"rttUs"`
	Load        *int   `json:"load"`
	Kbps        int64  `json:"kbps,string"`
	Monthly     int64  `json:"monthly,string"`
	Committed   int64  `json:"committed,string"`
	Concurrent  int64  `json:"concurrent"`
	StartMinute int    `json:"startMinute"`
	EndMinute   int    `json:"endMinute"`

	Shared   bool   `json:"shared"`
	Verified bool   `json:"verified"`
	State    string `json:"state"`
	Revision int64  `json:"revision"`
}
type RelayPreferences struct {
	Revision  int64  `json:"revision"`
	Region    string `json:"region"`
	OwnOnly   bool   `json:"ownOnly"`
	Threshold int64  `json:"threshold,string"`
}
type PlazaNode struct {
	ID       string `json:"id"`
	Nickname string `json:"nickname"`
	Region   string `json:"region"`
	Carrier  string `json:"carrier"`
	Favorite bool   `json:"favorite"`
	UDP      bool   `json:"udp"`
	RTT      *int64 `json:"rttUs"`
	Load     *int   `json:"load"`
	Week     *int   `json:"uptime7"`
	Month    *int   `json:"uptime30"`
}
type PlazaLeader struct {
	Alias string `json:"alias"`
	Bytes int64  `json:"bytes,string"`
}
type RelayHubRequest struct {
	Action    string `json:"action"`
	Node      string `json:"node,omitempty"`
	Region    string `json:"region,omitempty"`
	Revision  *int64 `json:"revision,omitempty"`
	Enabled   *bool  `json:"enabled,omitempty"`
	Consent   bool   `json:"consent,omitempty"`
	Threshold int64  `json:"threshold,omitempty,string"`
}
