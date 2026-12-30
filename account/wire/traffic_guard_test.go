package wire

import "testing"

func TestTrafficGuardThreshold(t *testing.T) {
	const device = "00000000-0000-4000-8000-000000000001"
	const node = "rfixture"
	p := RelayPreferences{Threshold: 500 << 20, Revision: 8}
	g := TrafficGrant{TrafficRequest: TrafficRequest{Purpose: "files", Estimate: p.Threshold}, Target: device, Node: node, Revision: 8, Confirmed: true}
	ok := func() bool { return g.Allows(device, node, false, p) }
	if !ok() {
		t.Fatal("exact threshold")
	}
	g.Estimate++
	if ok() {
		t.Fatal("excess accepted")
	}
	g.LargeConfirmed = true
	if !ok() {
		t.Fatal("explicit large consent")
	}
	if g.Allows(device, node, true, p) || g.Allows(device, "rother", false, p) {
		t.Fatal("transferred grant")
	}
	g.Purpose = "port"
	if ok() {
		t.Fatal("mapping claimed finite estimate")
	}
	g.Estimate = -1
	if !ok() {
		t.Fatal("explicit mapping consent")
	}
	p.OwnOnly = true
	if ok() {
		t.Fatal("own-only bypass")
	}
	p.OwnOnly = false
	p.Revision++
	if ok() {
		t.Fatal("stale grant")
	}
}
