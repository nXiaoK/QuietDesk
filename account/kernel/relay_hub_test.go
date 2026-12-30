package kernel

import (
	"quietdesk/account/wire"
	"testing"
	"time"
)

func TestHubValidationAndSoftPreferenceFallback(t *testing.T) {
	h := wire.RelayHub{Updated: 10, Preferences: wire.RelayPreferences{Threshold: 500 << 20}, Mine: []wire.RelayNode{}, Plaza: []wire.PlazaNode{{ID: "ra", Nickname: "A"}}, Leaders: []wire.PlazaLeader{}}
	if !validHub(h) {
		t.Fatal("missing probe measures should be supported")
	}
	yes, rev := true, int64(-1)
	h.QualityFirst = &yes
	if validHub(h) {
		t.Fatal("partial priority state")
	}
	h.PriorityRevision = &rev
	if validHub(h) {
		t.Fatal("negative routing revision")
	}
	rev = 0
	if !validHub(h) {
		t.Fatal("initial routing revision")
	}
	invalid := 1001
	h.Plaza[0].Load = &invalid
	if validHub(h) {
		t.Fatal("invalid load accepted")
	}
	now := time.Now()
	list := []wire.ExchangeCandidate{{Node: "ra", Boot: "a", Favorite: true}, {Node: "rb", Boot: "b", Favorite: true}, {Node: "rc", Boot: "c", Favorite: true}, {Node: "rd", Boot: "d", Platform: true}}
	short := shortlist(list, "", recentRelay{}, now)
	if len(short) != 3 || short[2].Node != "rd" {
		t.Fatal("no fallback left")
	}
	fast := PathSample{At: now, RTT: .18}
	near := PathSample{At: now, RTT: .20}
	slow := PathSample{At: now, RTT: .9}
	probes := map[string]ExchangeQuality{"ra": {near, near}, "rd": {fast, fast}}
	pick := func(id string) {
		t.Helper()
		got, ok := SelectExchange(short, probes, [4]float64{1}, now.Add(-time.Minute), now)
		if !ok || got.Node != id {
			t.Fatalf("expected %s got %s", id, got.Node)
		}
	}
	pick("ra")
	probes["ra"] = ExchangeQuality{slow, near}
	pick("rd")
	delete(probes, "ra")
	pick("rd")
}

func TestRelaySettingsStayWithTheLoginThatPresentedThem(t *testing.T) {
	f := newKernelFixture(t)
	k, _ := f.open(t)
	fixtureLogin(t, f, k, 1)
	old := k.Snapshot()
	if err := k.Logout(t.Context()); err != nil {
		t.Fatal(err)
	}
	fixtureLogin(t, f, k, 1)
	current := k.Snapshot()
	for _, scope := range []LoginScope{
		{old.Server.URL, old.Account.ID, old.Device.UUID, &old.DirectoryEpoch},
		{current.Server.URL, current.Account.ID, current.Device.UUID, nil},
		{current.Server.URL, "other", current.Device.UUID, &current.DirectoryEpoch},
		{current.Server.URL, current.Account.ID, "other", &current.DirectoryEpoch},
		{"https://different.invalid", current.Account.ID, current.Device.UUID, &current.DirectoryEpoch},
	} {
		if _, err := k.RelayHubForLogin(t.Context(), wire.RelayHubRequest{Action: "read"}, &scope); err != ErrNotLogged {
			t.Fatalf("relay command escaped login scope: %v", err)
		}
		if _, err := k.CheckInForLogin(t.Context(), &scope); err != ErrNotLogged {
			t.Fatalf("check-in escaped login scope: %v", err)
		}
		if _, err := k.WebLinkForLogin(t.Context(), &scope); err != ErrNotLogged {
			t.Fatalf("web link escaped login scope: %v", err)
		}
		if k.SetPlatformRelayEnabledForLogin("ra", false, &scope) != ErrNotLogged || k.SetExchangeRelayEnabledForLogin("rb", false, &scope) != ErrNotLogged {
			t.Fatal("local command escaped login scope")
		}
	}
}

func TestCheckInValidation(t *testing.T) {
	now := time.Date(2026, 12, 30, 12, 0, 0, 0, time.UTC).Unix()
	s := wire.CheckInSummary{Enabled: true, Date: "2026-12-30", TimezoneOffsetMinutes: 480, NextAt: now + 4*3600,
		Group: "lv0", GroupBps: 1000, CycleDay: 1, CycleLength: 7, MinBytes: 10, MaxBytes: 50,
		Milestones: []wire.CheckInMilestone{{Day: 7, CheckInBonus: wire.CheckInBonus{BoostGroup: "lv1", BoostHours: 24}}}}
	if !validCheckIn(s, now) {
		t.Fatal("rejected normal summary")
	}
	for _, change := range []func(*wire.CheckInSummary){
		func(s *wire.CheckInSummary) { s.Signed = true },
		func(s *wire.CheckInSummary) { s.NextAt = now },
		func(s *wire.CheckInSummary) { s.Date = "2026-02-31" },
		func(s *wire.CheckInSummary) { s.MinBytes = 51 },
		func(s *wire.CheckInSummary) { s.Milestones = append(s.Milestones, s.Milestones[0]) },
		func(s *wire.CheckInSummary) { s.WebPOWBits = 100 },
		func(s *wire.CheckInSummary) { s.Limits = []string{"unsafe\ntext"} },
	} {
		changed := s
		change(&changed)
		if validCheckIn(changed, now) {
			t.Fatal("accepted invalid summary", changed)
		}
	}
	s.Signed = true
	s.Streak, s.LongestStreak, s.TotalDays, s.MonthCount = 1, 1, 1, 1
	s.Receipt = &wire.CheckInReceipt{Date: s.Date, At: now, Version: 1, Source: "web", Streak: 1, CycleDay: 1, MonthCount: 1, Group: "lv0", GroupBps: 1000, ExchangeBytes: 10, TransferID: "checkin:8:20817"}
	if !validCheckIn(s, now) {
		t.Fatal("rejected normal receipt")
	}
	s.Receipt.ExchangeBytes = -1
	if validCheckIn(s, now) {
		t.Fatal("negative award")
	}
}
