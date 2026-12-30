package wire

// CheckInBonus is an extra award, independent of the group multiplier.
type CheckInBonus struct {
	ExchangeBytes      int64  `json:"exchangeBytes,string"`
	PlatformDailyBytes int64  `json:"platformDailyBytes,string"`
	BoostGroup         string `json:"boostGroup"`
	BoostHours         int    `json:"boostHours"`
}

type CheckInMilestone struct {
	Day int `json:"day"`
	CheckInBonus
}

// A receipt records the rule and actual settlement at claim time. Never
// reconstruct yesterday's payout from today's rules or membership.
type CheckInReceipt struct {
	Date                  string        `json:"date"`
	At                    int64         `json:"at"`
	TimezoneOffsetMinutes int           `json:"timezoneOffsetMinutes"`
	Version               int64         `json:"version"`
	Source                string        `json:"source"`
	Streak                int           `json:"streak"`
	CycleDay              int           `json:"cycleDay"`
	MonthCount            int           `json:"monthCount"`
	Group                 string        `json:"group"`
	GroupBps              int           `json:"groupBps"`
	LinearBps             int           `json:"linearBps"`
	DrawBytes             int64         `json:"drawBytes,string"`
	BaseExchange          int64         `json:"baseExchange,string"`
	BasePlatform          int64         `json:"basePlatform,string"`
	StreakBonus           *CheckInBonus `json:"streakBonus,omitempty"`
	MonthlyBonus          *CheckInBonus `json:"monthlyBonus,omitempty"`
	ExchangeBytes         int64         `json:"exchangeBytes,string"`
	PlatformBytes         int64         `json:"platformBytes,string"`
	PlatformUnlimited     bool          `json:"platformUnlimited"`
	BoostGroup            string        `json:"boostGroup"`
	BoostUntil            int64         `json:"boostUntil"`
	BoostOutcome          string        `json:"boostOutcome"`
	TransferID            string        `json:"transferID"`
	Limits                []string      `json:"limits,omitempty"`
}

type CheckInSummary struct {
	Enabled               bool               `json:"enabled"`
	Date                  string             `json:"date"`
	TimezoneOffsetMinutes int                `json:"timezoneOffsetMinutes"`
	NextAt                int64              `json:"nextAt"`
	Signed                bool               `json:"signed"`
	ReasonCode            string             `json:"reasonCode"`
	Streak                int                `json:"streak"`
	LongestStreak         int                `json:"longestStreak"`
	TotalDays             int                `json:"totalDays"`
	MonthCount            int                `json:"monthCount"`
	CycleDay              int                `json:"cycleDay"`
	CycleLength           int                `json:"cycleLength"`
	Milestones            []CheckInMilestone `json:"milestones"`
	NextMonthly           *CheckInMilestone  `json:"nextMonthly,omitempty"`
	MinBytes              int64              `json:"minBytes,string"`
	MaxBytes              int64              `json:"maxBytes,string"`
	PlatformBytes         int64              `json:"platformBytes,string"`
	PlatformUnlimited     bool               `json:"platformUnlimited"`
	Group                 string             `json:"group"`
	GroupBps              int                `json:"groupBps"`
	Limits                []string           `json:"limits,omitempty"`
	WebPOWBits            int                `json:"webPOWBits"`
	Receipt               *CheckInReceipt    `json:"receipt,omitempty"`
}
