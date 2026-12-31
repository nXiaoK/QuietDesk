package wire

import (
	"bytes"
	"encoding/json"
	"testing"
)

func TestOwnedRelayDiscoveryCompatibility(t *testing.T) {
	legacy, _ := json.Marshal(PresenceRequest{})
	discovery, _ := json.Marshal(PresenceRequest{OwnedRelays: []OwnedRelayRef{}})
	if bytes.Contains(legacy, []byte("ownedRelays")) || !bytes.Contains(discovery, []byte(`"ownedRelays":[]`)) {
		t.Fatal("legacy presence and discovery must be distinct")
	}
	a := OwnedRelayRef{Config: "rc_AAAAAAAAAAAAAAAAAAAAAA", Node: "r1", Generation: 1, Boot: "AAAAAAAAAAAAAAAAAAAAAA"}
	if !ValidOwnedRelays([]OwnedRelayRef{a}) {
		t.Fatal("valid node rejected")
	}
	for _, bad := range []func(*OwnedRelayRef){
		func(b *OwnedRelayRef) { b.Config = "invalid" }, func(b *OwnedRelayRef) { b.Node = "https://example.test" },
		func(b *OwnedRelayRef) { b.Generation = 0 }, func(b *OwnedRelayRef) { b.Boot = "old" },
	} {
		b := a
		bad(&b)
		if b.Valid() {
			t.Fatal("invalid reference accepted")
		}
	}
	b := a
	b.Node = "r2"
	c := a
	c.Config = "rc_AQAAAAAAAAAAAAAAAAAAAA"
	if !c.Valid() || ValidOwnedRelays([]OwnedRelayRef{a, b}) || ValidOwnedRelays([]OwnedRelayRef{a, c}) {
		t.Fatal("ambiguous registration")
	}
}
