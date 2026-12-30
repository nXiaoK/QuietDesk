package kernel

import (
	"strings"
	"time"
	"unicode"

	"quietdesk/account/wire"
)

const rewardLimit = 22 << 40 // Two 1 TiB milestones plus a 20x maximum base.

func validCheckIn(s wire.CheckInSummary, updated int64) bool {
	offset := s.TimezoneOffsetMinutes
	if !s.Enabled || !validZone(offset) || !checkInDate(s.Date, updated, offset) || s.NextAt <= updated || s.NextAt-updated > 4*86400 ||
		(s.NextAt+int64(offset)*60)%86400 != 0 || s.Signed != (s.Receipt != nil) || s.Signed && s.ReasonCode != "" ||
		s.CycleLength < 0 || s.CycleLength == 1 || s.CycleLength > 365 || s.CycleDay < 1 || s.CycleDay > 1000000 || s.CycleLength > 0 && s.CycleDay > s.CycleLength ||
		s.Streak < 0 || s.Streak > s.LongestStreak || s.LongestStreak > s.TotalDays || s.TotalDays > 1000000 || s.MonthCount < 0 || s.MonthCount > 31 || s.MonthCount > s.TotalDays ||
		s.Group != "" && !wire.ValidRelayConfigName(s.Group) || s.GroupBps < 0 || s.GroupBps > 10000 ||
		s.MinBytes < 0 || s.MinBytes > s.MaxBytes || s.MaxBytes > rewardLimit || s.PlatformBytes < 0 || s.PlatformBytes > rewardLimit ||
		s.WebPOWBits != 0 && (s.WebPOWBits < wire.MinPOWBits || s.WebPOWBits > wire.MaxPOWBits) ||
		len(s.Milestones) > 30 || !checkInCodes(s.Limits) || !checkInCode(s.ReasonCode) {
		return false
	}
	last := 0
	for _, m := range s.Milestones {
		if m.Day <= last || m.Day > 1000000 || s.CycleLength > 0 && m.Day > s.CycleLength || !validBonus(&m.CheckInBonus) {
			return false
		}
		last = m.Day
	}
	if m := s.NextMonthly; m != nil && (m.Day <= s.MonthCount || m.Day > 31 || !validBonus(&m.CheckInBonus)) {
		return false
	}
	if r := s.Receipt; r != nil {
		return r.Streak > 0 && r.Streak == s.Streak && r.MonthCount > 0 && r.MonthCount <= 31 && r.CycleDay > 0 && r.CycleDay <= r.Streak &&
			r.Version > 0 && r.Version <= 1<<53-1 && r.At > 0 && r.At <= updated && validZone(r.TimezoneOffsetMinutes) && checkInDate(r.Date, r.At, r.TimezoneOffsetMinutes) &&
			(r.Source == "web" || r.Source == "device") && wire.ValidRelayConfigName(r.Group) && r.GroupBps >= 1 && r.GroupBps <= 10000 && r.LinearBps >= 0 && r.LinearBps <= 10000 &&
			r.DrawBytes >= 0 && r.DrawBytes <= 1<<40 && r.BaseExchange >= 0 && r.BaseExchange <= rewardLimit && r.BasePlatform >= 0 && r.BasePlatform <= rewardLimit &&
			r.ExchangeBytes >= 0 && r.ExchangeBytes <= rewardLimit && r.PlatformBytes >= 0 && r.PlatformBytes <= rewardLimit && (!r.PlatformUnlimited || r.PlatformBytes == 0) &&
			validBonus(r.StreakBonus) && validBonus(r.MonthlyBonus) && checkInCodes(r.Limits) && checkInCode(r.BoostOutcome) &&
			(r.BoostGroup == "" || wire.ValidRelayConfigName(r.BoostGroup)) && r.BoostUntil >= 0 && r.BoostUntil <= r.At+365*86400 &&
			((r.ExchangeBytes == 0 && r.TransferID == "") || (r.ExchangeBytes > 0 && strings.HasPrefix(r.TransferID, "checkin:") &&
				len(r.TransferID) <= 64 && !strings.ContainsFunc(r.TransferID, unicode.IsControl)))
	}
	return true
}
func validZone(offset int) bool { return offset >= -720 && offset <= 840 && offset%30 == 0 }
func checkInDate(date string, at int64, offset int) bool {
	return at > 0 && at < 253402300800 && date == time.Unix(at+int64(offset)*60, 0).UTC().Format(time.DateOnly)
}
func validBonus(b *wire.CheckInBonus) bool {
	return b == nil || b.ExchangeBytes >= 0 && b.ExchangeBytes <= 1<<40 && b.PlatformDailyBytes >= 0 && b.PlatformDailyBytes <= 1<<40 &&
		((b.BoostGroup == "" && b.BoostHours == 0) || (wire.ValidRelayConfigName(b.BoostGroup) && b.BoostHours > 0 && b.BoostHours <= 720))
}
func checkInCode(code string) bool {
	return len(code) <= 48 && strings.Trim(code, "abcdefghijklmnopqrstuvwxyz_") == ""
}
func checkInCodes(codes []string) bool {
	if len(codes) > 8 {
		return false
	}
	for _, code := range codes {
		if !checkInCode(code) {
			return false
		}
	}
	return true
}
