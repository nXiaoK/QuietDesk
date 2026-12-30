package report

import (
	"encoding/json"
	"strings"
	"testing"
	"time"
)

var now = time.Date(2026, 12, 15, 3, 0, 0, 0, time.UTC)

const fixture = `<Event xmlns="http://schemas.microsoft.com/win/2004/08/events/event"><System>
<Provider Name="Application Error"/><EventID Qualifiers="0">1000</EventID>
<TimeCreated SystemTime="2026-12-14T22:30:00.1234567Z"/><Channel>Application</Channel>
<Computer>PRIVATE-HOST</Computer><Security UserID="PRIVATE-USER"/></System><EventData>
<Data Name="AppName">QuietDesk.exe</Data><Data Name="AppVersion">0.7.104.123</Data>
<Data Name="ModuleName">quietdesk.exe</Data><Data Name="ExceptionCode">c0000005</Data>
<Data Name="FaultingOffset">0000000000001514</Data>
<Data Name="AppPath">C:\Users\PRIVATE-NAME\QuietDesk.exe</Data>
<Data Name="ReportId">PRIVATE-REPORT</Data></EventData></Event>`

func TestNamedEvent(t *testing.T) {
	f, ok := ParseEvent(fixture, now)
	if !ok || f != (Finding{"2026-12-14", "0.7.104.123", "QuietDesk", "0xc0000005", "0x1514"}) {
		t.Fatalf("unexpected classification: %+v", f)
	}
}

func TestOldEvent(t *testing.T) {
	data := `<Data>QuietDesk.exe</Data><Data>0.6.1.80</Data><Data>unused</Data>
<Data>DXGI.dll</Data><Data>private</Data><Data>private</Data><Data>0xC0000409</Data><Data>0x999</Data>`
	old := fixture[:strings.Index(fixture, "<Data")] + data + "</EventData></Event>"
	f, ok := ParseEvent(old, now)
	if !ok || f != (Finding{"2026-12-14", "0.6.1.80", "graphics", "0xc0000409", ""}) {
		t.Fatalf("unexpected legacy classification: %+v", f)
	}
	if _, ok := ParseEvent(strings.Replace(old, "<Data>unused", `<Data Name="Other">unused`, 1), now); ok {
		t.Fatal("used positional fields in mixed record")
	}
}

func TestRejectUnrelatedOrAmbiguous(t *testing.T) {
	for i, raw := range []string{
		"", fixture[:len(fixture)/2], strings.Repeat("a", 512<<10+1),
		strings.Replace(fixture, "Application Error", "Other", 1),
		strings.Replace(fixture, ">Application<", ">Other<", 1),
		strings.Replace(fixture, ">1000<", ">1002<", 1),
		strings.Replace(fixture, "QuietDesk.exe", "OtherQuietDesk.exe", 1),
		strings.Replace(fixture, "2026-12-14", "2026-12-16", 1),
		strings.Replace(fixture, "2026-12-14", "2026-11-30", 1),
		strings.Replace(fixture, "ReportId", "AppName", 1),
	} {
		if _, ok := ParseEvent(raw, now); ok {
			t.Errorf("accepted unrelated or ambiguous record %d", i)
		}
	}
}

func TestDiscardUnrecognizedFields(t *testing.T) {
	raw := strings.NewReplacer("quietdesk.exe", "PRIVATE.dll", "0.7.104.123", "0.7.1 PRIVATE", "c0000005", "feedface").Replace(fixture)
	f, ok := ParseEvent(raw, now)
	if !ok || f != (Finding{"2026-12-14", "unknown", "other", "other", ""}) {
		t.Fatal("leaked unknown fields")
	}
	s := Summary{Events: []Finding{f}}
	b, err := json.Marshal(s)
	if err != nil || strings.Contains(string(b)+s.Message(), "PRIVATE") {
		t.Fatal("output included raw information")
	}
	for _, offset := range []string{"0", "0000000020000000", "7ffedcba1234", "PRIVATE"} {
		if value, ok := ParseEvent(strings.Replace(fixture, "0000000000001514", offset, 1), now); !ok || value.Offset != "" {
			t.Error("unexpected offset")
		}
	}
}

func TestPartialIsNotEmpty(t *testing.T) {
	s := Summary{}
	if !strings.Contains(s.Message(), "无法排除闪退") {
		t.Fatal("no events must remain inconclusive")
	}
	s.Partial = true
	if strings.Contains(s.Message(), "没有找到") || !strings.Contains(s.Message(), "不完整") {
		t.Fatal("cannot claim no records")
	}
}
