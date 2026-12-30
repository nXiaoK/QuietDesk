package wire

import (
	"regexp"
	"slices"
)

const ClientIncidentPath = "/diagnostics/incidents"

// No free text, identifiers, addresses, precise timestamps, or raw errors.
// A panic site is a build-local hash of a source suffix and line.
type ClientIncident struct {
	Version string `json:"version"`
	Build   uint32 `json:"build,omitempty"`
	Arch    string `json:"arch"`
	Role    string `json:"role"`
	Stage   string `json:"stage"`
	Kind    string `json:"kind"`
	Reason  string `json:"reason"`
	Site    uint32 `json:"site,omitempty"`
}

var diagnosticVersion = regexp.MustCompile(`^(?:0|[1-9][0-9]{0,2})\.(?:0|[1-9][0-9]{0,3})\.(?:0|[1-9][0-9]{0,5})$`)

func (e ClientIncident) Valid() bool {
	if (e.Version != "unknown" && !diagnosticVersion.MatchString(e.Version)) || e.Build > 99999999 ||
		!slices.Contains([]string{"x64", "arm64", "arm", "x86", "unknown"}, e.Arch) ||
		!slices.Contains([]string{"app", "host", "viewer", "both"}, e.Role) ||
		!slices.Contains([]string{"app", "session", "account", "connect", "transport", "input", "capture", "encode", "decode", "cursor", "clipboard", "render"}, e.Stage) ||
		(e.Kind != "panic" && e.Site != 0) {
		return false
	}
	switch e.Kind {
	case "panic", "uncleanExit", "uncaughtException", "notResponding":
		return e.Reason == "unknown"
	case "nativeCrash":
		return slices.Contains([]string{"accessViolation", "stackOverflow", "illegalInstruction", "divideByZero", "unknown"}, e.Reason)
	case "connectFailed", "interrupted", "componentFailed":
		return slices.Contains([]string{"network", "timeout", "unavailable", "internal", "unknown"}, e.Reason)
	}
	return false
}
