package wire

import "testing"

func TestClientIncidentBoundedVocabulary(t *testing.T) {
	for _, kind := range []string{"connectFailed", "interrupted", "componentFailed", "nativeCrash", "panic", "uncleanExit", "uncaughtException", "notResponding"} {
		e := ClientIncident{Kind: kind, Reason: "unknown", Version: "0.7.105", Arch: "arm64", Role: "host", Stage: "encode"}
		if !e.Valid() {
			t.Fatal(kind)
		}
		for _, field := range []*string{&e.Version, &e.Arch, &e.Role, &e.Stage, &e.Kind, &e.Reason} {
			old := *field
			for _, value := range []string{"", "a@b.test", "0.7.1\n", "192.168.1.2", "filename.rs", "unexpected failure"} {
				*field = value
				if e.Valid() {
					t.Fatalf("accepted %q", value)
				}
			}
			*field = old
		}
		e.Site = 14
		if e.Valid() != (kind == "panic") {
			t.Fatal("site on wrong event")
		}
		e.Site = 0
		e.Reason = "accessViolation"
		if e.Valid() != (kind == "nativeCrash") {
			t.Fatal("incorrect exception")
		}
	}
}
