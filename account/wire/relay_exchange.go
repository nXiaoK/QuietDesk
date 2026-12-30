package wire

// Exchange is negotiated separately from legacy platform relay selection.
type ExchangeRequest struct {
	Traffic    *TrafficGrant   `json:"traffic,omitempty"`
	Owned      bool            `json:"owned,omitempty"`
	Invite     string          `json:"invite,omitempty"`
	Session    string          `json:"session,omitempty"`
	Boot       string          `json:"boot,omitempty"`
	Operation  string          `json:"operation"`
	Node       string          `json:"node,omitempty"`
	Target     string          `json:"target,omitempty"`
	Request    string          `json:"request,omitempty"`
	Generation int64           `json:"generation,omitempty"`
	Sample     *ExchangeSample `json:"sample,omitempty"`
}

// ExchangeSample is a recent path cost, never an authorization or a meter.
// Durations are microseconds. Loss and occupied connection slots use permille.
type ExchangeSample struct {
	RTT    int64 `json:"rttUs"`
	Jitter int64 `json:"jitterUs"`
	Loss   int   `json:"loss"`
	Load   int   `json:"load"`
}

func (s ExchangeSample) Valid() bool {
	return s.RTT > 0 && s.RTT <= 15000000 && s.Jitter >= 0 && s.Jitter <= 15000000 && s.Loss >= 0 && s.Loss < 1000 && s.Load >= 0 && s.Load <= 1000
}

// ExchangeDispatch is optional. Without it the host application's existing
// weights and sample window continue to apply.
type ExchangeDispatch struct {
	RTT    int `json:"rtt"`
	Loss   int `json:"loss"`
	Jitter int `json:"jitter"`
	Load   int `json:"load"`
	MaxAge int `json:"maxAge"`
}

func (d ExchangeDispatch) Valid() bool {
	for _, p := range []int{d.RTT, d.Loss, d.Jitter, d.Load} {
		if p < 0 || p > 100 {
			return false
		}
	}
	return d.RTT+d.Loss+d.Jitter+d.Load == 100 && d.MaxAge > 0 && d.MaxAge <= 2147483647
}

type ExchangeCandidate struct {
	// Degraded is a soft scheduling penalty, never a report or reporter identity.
	Degraded        bool `json:"degraded,omitempty"`
	Owned           bool `json:"owned,omitempty"`
	Favorite        bool `json:"favorite,omitempty"`
	PreferredRegion bool `json:"preferredRegion,omitempty"`

	Name          string            `json:"name,omitempty"`
	Region        string            `json:"region,omitempty"`
	Boot          string            `json:"boot,omitempty"`
	HostSample    *ExchangeSample   `json:"hostSample,omitempty"`
	HostSampleAge int64             `json:"hostSampleAge,omitempty"`
	Dispatch      *ExchangeDispatch `json:"dispatch,omitempty"`
	Platform      bool              `json:"platform,omitempty"`
	Node          string            `json:"node"`
	Endpoint      string            `json:"endpoint"`
	Pin           string            `json:"pin"`
	Generation    int64             `json:"generation"`
}

// The inventory is only a display snapshot. It has no tickets, endpoints,
// owner identifiers, private registration metadata or access credentials.
type ExchangeInventory struct {
	Updated      int64                   `json:"updated"`
	Group        string                  `json:"group"`
	Consume      bool                    `json:"consume"`
	QualityFirst bool                    `json:"qualityFirst"`
	Available    int64                   `json:"available,string"`
	Held         int64                   `json:"held,string"`
	Nodes        []ExchangeInventoryNode `json:"nodes"`
}
type ExchangeInventoryNode struct {
	ID       string `json:"id"`
	Name     string `json:"name"`
	Platform bool   `json:"platform"`
	Disabled bool   `json:"disabled,omitempty"`
}
type ExchangeResponse struct {
	// Unreserved is a viewer-only snapshot after this reservation: spendable
	// mutual credit or remaining daily platform quota. Nil means no estimate.
	Unreserved *int64 `json:"unreserved,omitempty,string"`
	// Informational only. With the currently available balance and limits,
	// consuming the whole new segment would exhaust at least one allowance.
	LastBudget   bool                 `json:"lastBudget,omitempty"`
	Inventory    *ExchangeInventory   `json:"inventory,omitempty"`
	Boot         string               `json:"boot,omitempty"`
	QualityFirst bool                 `json:"qualityFirst,omitempty"`
	Available    int64                `json:"available,omitempty,string"`
	Dispatch     *ExchangeDispatch    `json:"dispatch,omitempty"`
	Candidates   []ExchangeCandidate  `json:"candidates,omitempty"`
	Ticket       *RelayTicketResponse `json:"ticket,omitempty"`
}
type ExchangeReceipt struct {
	Lease                          string
	Sequence                       int64
	Boot                           string
	TCPUp, TCPDown, UDPUp, UDPDown int64
	Digest                         string
	Final                          bool
}

// ExchangeUsage counts the same acknowledged TCP and UDP payload as the
// viewer receipt. It excludes pending writes, headers and abandoned datagrams.
// Remaining includes the unused portion of this segment, and is refreshed at
// renewal. The settlement record remains authoritative for the wallet.
type ExchangeUsage struct {
	LastBudget bool   `json:"lastBudget"`
	Platform   bool   `json:"platform"`
	Used       int64  `json:"used,string"`
	Reserved   int64  `json:"reserved,string"`
	Remaining  *int64 `json:"remaining,omitempty,string"`
}
