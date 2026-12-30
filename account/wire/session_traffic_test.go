package wire

import "testing"

func TestSessionTrafficNormalize(t *testing.T) {
	var zero, neg, limit int64 = 0, -1, 1 << 50
	over := limit + 1
	for _, v := range []SessionTraffic{
		{Sent: neg}, {Received: over}, {DirectSent: &zero}, {DirectReceived: &zero},
		{DirectSent: &over, DirectReceived: &zero}, {DirectSent: &zero, DirectReceived: &neg},
	} {
		if v.Normalize() {
			t.Errorf("accepted %+v", v)
		}
	}
	v := SessionTraffic{Sent: limit}
	if !v.Normalize() || v.DirectSent != nil || v.DirectReceived != nil {
		t.Fatal("missing split should remain unknown")
	}
	v = SessionTraffic{Sent: 12, Received: 3, DirectSent: &limit, DirectReceived: &limit}
	if !v.Normalize() || *v.DirectSent != 12 || *v.DirectReceived != 3 {
		t.Fatal("split not clamped per direction")
	}
}
