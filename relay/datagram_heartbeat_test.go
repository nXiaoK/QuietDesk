package relay

import (
	"io"
	"strings"
	"testing"
	"time"
)

func TestUDPHeartbeatDeltaRequiresFreshMonotonicCounters(t *testing.T) {
	start := time.Now()
	base := udpSample{at: start, load: Snapshot{ForwardedDatagramBytes: 17, RateLimitedDatagrams: 2, UDPReadErrors: 3}}
	next := udpSample{at: start.Add(33 * time.Second), load: Snapshot{UDPReaders: 4, UDPProbeReader: true,
		ForwardedDatagramBytes: 300, RateLimitedDatagrams: 7, UDPReadErrors: 3, UDPWriteErrors: 1, LastUDPForwardUnix: 123}}
	if h := next.healthSince(&base); h.Readers != 4 || !h.ProbeReader || h.LastForward != 123 || h.Recent == nil ||
		*h.Recent != (UDPInterval{Seconds: 33, Bytes: 283, Limited: 5, WriteErrors: 1}) {
		t.Fatalf("wrong last acknowledged interval: %+v", h)
	}
	if next.healthSince(nil).Recent != nil || next.healthSince(&next).Recent != nil {
		t.Fatal("first or duplicate sample has a delta")
	}
	older := base
	older.at = start.Add(-24 * time.Hour)
	if next.healthSince(&older).Recent != nil {
		t.Fatal("stale interval")
	}
	next.load.UDPReadErrors = 0
	if next.healthSince(&base).Recent != nil {
		t.Fatal("counter rollback wrapped")
	}
}

func TestUDPHeartbeatFitsLegacySignedEnvelope(t *testing.T) {
	r := usageReporter{node: "rtest", key: randomKey(t)}
	boot, err := NewUsageID()
	if err != nil {
		t.Fatal(err)
	}
	// A JSON-escaped message combined with a proxy trial may leave no space for diagnostics.
	beat := Heartbeat{Version: 1, Boot: boot, Platform: strings.Repeat("p", 48), RelayVersion: strings.Repeat("v", 64),
		SlotCapacity: 65536, SlotsUsed: 10, Draining: false, ProxyRoute: strings.Repeat("a", 32), ManagedUpdate: true,
		UpdateStatus: "failed", UpdateDetail: strings.Repeat("<", 86), UDPHealth: &UDPHeartbeat{Readers: 4, ReadErrors: 110, ProbeReader: true,
			LastForward: 1234567890, Recent: &UDPInterval{Seconds: 5, ReadErrors: 30}}}
	for _, extended := range []bool{false, true} {
		if extended {
			beat.UpdateDetail = "short"
		}
		req, err := r.signedPost(t.Context(), "https://manager.invalid"+HeartbeatPath, heartbeatMACLabel, beat)
		if err != nil {
			t.Fatal(err)
		}
		body, err := io.ReadAll(req.Body)
		req.Body.Close()
		if err != nil {
			t.Fatal(err)
		}
		auth, err := ReadUsageAuth(req.Header)
		if err != nil || !auth.VerifyHeartbeat(r.key, body) {
			t.Fatal("unsigned heartbeat")
		}
		parsed, err := DecodeHeartbeat(body)
		if err != nil || parsed.UpdateDetail != beat.UpdateDetail || parsed.ProxyRoute != beat.ProxyRoute || (parsed.UDPHealth != nil) != extended {
			t.Fatalf("legacy limit or optional telemetry failure, size=%d extended=%t err=%v", len(body), extended, err)
		}
	}
}
