package wire

import (
	"strings"
	"testing"
)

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
	for i, change := range []func(*ConnectionReport){
		func(v *ConnectionReport) { v.Role = "root" },
		func(v *ConnectionReport) { v.Result = "error text" },
		func(v *ConnectionReport) { v.ReportID = "account-name" },
		func(v *ConnectionReport) { v.Entry = "account@example.test" },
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
