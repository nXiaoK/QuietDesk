package wire

import (
	"encoding/json"
	"strings"
	"testing"
)

func TestConnectionReportPictureBeforeAdaptation(t *testing.T) {
	const input = `{
		"reportID":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","version":"1.0.0","role":"viewer","result":"connected",
		"startedAt":1,"durationMs":5900,"codec":"hevc","width":2560,"height":1440,"chroma":"yuv420","videoKbps":3000,
		"mediaTransitions":[{"atMs":4000,"connectionID":42,"phase":1,"cause":15,"path":1,
			"picture":{"codec":"hevc","chroma":"yuv444","width":3200,"height":1800,"fps":30,"videoKbps":15000}}]
	}`
	var report ConnectionReport
	if err := json.Unmarshal([]byte(input), &report); err != nil || !report.Valid() || report.Width != 2560 || report.Chroma != "yuv420" ||
		len(report.Media) != 1 || report.Media[0].Picture == nil || report.Media[0].Picture.VideoKbps != 15000 {
		t.Fatal("lost the current or original picture", err)
	}
	for _, pair := range [][2]string{
		{"yuv444", "host@example.test"}, {"yuv420", "other"}, {"hevc", "h264"},
		{"3200", "65537"}, {"1800", "65537"}, {"15000", "10000001"}, {`"fps":30`, `"fps":1001`},
		{`"phase":1`, `"phase":2`}, {`"cause":15`, `"cause":10`},
	} {
		var invalid ConnectionReport
		if err := json.Unmarshal([]byte(strings.Replace(input, pair[0], pair[1], 1)), &invalid); err != nil || invalid.Valid() {
			t.Fatal("unexpected picture validation", pair, err)
		}
	}
}

func TestConnectionReportBoundaries(t *testing.T) {
	var ms uint64 = 500
	setup := func() ConnectionReport {
		return ConnectionReport{ReportID: strings.Repeat("1", 32), Version: "0.7.129", Role: "host", Result: "ended",
			StartedAt: 1700000000, DurationMS: 1000, ConnectedMS: &ms, ControlRoute: "relay", MediaRoute: "relayTCP",
			Media: []MediaTransition{{AtMS: 800, ConnectionID: 123, Phase: 2, Path: 2, Cause: 15}},
			Peers: []PeerObservation{{AtMS: 600, Reason: 11, PeerTrace: 88, Targets: 2, TargetsIPv6: 1}}}
	}
	if !setup().Valid() || !setup().Final() {
		t.Fatal("valid report rejected")
	}
	missing := setup()
	missing.Role = "viewer"
	missing.Peers[0] = PeerObservation{AtMS: 599, Reason: 16, PeerTrace: 88, StatusOnly: true}
	if !missing.Valid() {
		t.Fatal("missing recent relay reply status rejected")
	}
	for i, change := range []func(*ConnectionReport){
		func(v *ConnectionReport) { v.Role = "root" },
		func(v *ConnectionReport) { v.Result = "error text" },
		func(v *ConnectionReport) { v.ReportID = "account-name" },
		func(v *ConnectionReport) { v.Entry = "account@example.test" },
		func(v *ConnectionReport) { v.ControlRoute = "unsupported" },
		func(v *ConnectionReport) { v.MediaRoute = "unsupportedUDP" },
		func(v *ConnectionReport) { v.Entry = "unsupported" },
		func(v *ConnectionReport) { v.Version = "secret" },
		func(v *ConnectionReport) { v.MediaRoute = "192.168.0.1" },
		func(v *ConnectionReport) { v.PeerPlatform = "private-device" },
		func(v *ConnectionReport) { v.DurationMS = 499 },
		func(v *ConnectionReport) { v.Media[0].Cause = 9 },
		func(v *ConnectionReport) { v.Media[0].ConnectionID = 0 },
		func(v *ConnectionReport) { v.Media[0].AtMS = 1001 },
		func(v *ConnectionReport) { value := uint32(1001); v.Media[0].LossPermille = &value },
		func(v *ConnectionReport) { v.Peers[0].Reason = 0 },
		func(v *ConnectionReport) { v.Peers[0].Reason = 16 },
		func(v *ConnectionReport) { v.Peers[0].Reason = 17 },
		func(v *ConnectionReport) { v.Peers[0].Reason = 16; v.Peers[0].StatusOnly = true },
		func(v *ConnectionReport) { v.Peers[0].Reason = 16; v.Role = "viewer" },
		func(v *ConnectionReport) { v.Peers[0].TargetsIPv6 = 4 },
		func(v *ConnectionReport) {
			for len(v.Media) <= MaxMediaTransitions {
				v.Media = append(v.Media, v.Media[0])
			}
		},
		func(v *ConnectionReport) {
			for len(v.Peers) <= MaxPeerObservations {
				v.Peers = append(v.Peers, v.Peers[0])
			}
		},
	} {
		v := setup()
		change(&v)
		if v.Valid() {
			t.Fatalf("accepted invalid report %d", i)
		}
	}
}
