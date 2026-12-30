package wire

// Unknown estimates (-1), including a long-lived TCP mapping, are treated
// like large transfers. Zero means a known empty file, never "unlimited".
type TrafficRequest struct {
	Purpose  string `json:"purpose"`
	Estimate int64  `json:"estimate,string"`
}

func (t TrafficRequest) Valid() bool {
	return (t.Purpose == "files" && t.Estimate >= -1) || (t.Purpose == "port" && t.Estimate == -1)
}

type TrafficGrant struct {
	TrafficRequest
	Target         string `json:"target"`
	Node           string `json:"node"`
	Platform       bool   `json:"platform"`
	Revision       int64  `json:"revision"`
	Confirmed      bool   `json:"confirmed"`
	LargeConfirmed bool   `json:"largeConfirmed"`
}

func (t TrafficGrant) Allows(target, node string, platform bool, p RelayPreferences) bool {
	return t.Valid() && ValidDeviceUUID(target) && target == t.Target && ValidRelayNodeID(node) && node == t.Node &&
		t.Platform == platform && p.Threshold > 0 && p.Revision >= 0 && !p.OwnOnly && t.Revision == p.Revision &&
		t.Confirmed && (t.LargeConfirmed || !t.RequiresSecond(p.Threshold))
}
func (t TrafficRequest) RequiresSecond(threshold int64) bool {
	return t.Estimate < 0 || t.Estimate > threshold
}

type TrafficQuote struct {
	Grant             TrafficGrant `json:"grant"`
	Available         int64        `json:"available,string"`
	PlatformRemaining int64        `json:"platformRemaining,string"`
	PlatformDaily     int64        `json:"platformDaily,string"`
	Threshold         int64        `json:"threshold,string"`
	Second            bool         `json:"second"`
}
