package kernel

import (
	"slices"
	"strings"

	"quietdesk/account/wire"
)

// The console app and the unattended host have separate account keys. These
// optional presence capabilities describe a presentation relationship only.
const (
	windowsDesktop    = "win-desktop1"
	windowsUnattended = "win-unattended1"
	windowsPeer       = "win-peer1."
	windowsPeerAway   = "win-away1."
)

type windowsEndpoint struct {
	role, peer string
	away       bool
}

func windowsIdentity(platform string, caps []string) windowsEndpoint {
	if platform != "windows" {
		return windowsEndpoint{}
	}
	var endpoint windowsEndpoint
	for _, c := range caps {
		switch {
		case c == windowsDesktop || c == windowsUnattended:
			if endpoint.role != "" {
				return windowsEndpoint{}
			}
			endpoint.role = c
		case strings.HasPrefix(c, windowsPeer), strings.HasPrefix(c, windowsPeerAway):
			_, id, _ := strings.Cut(c, ".")
			if endpoint.peer != "" || !wire.ValidDeviceUUID(id) {
				return windowsEndpoint{}
			}
			endpoint.peer, endpoint.away = id, strings.HasPrefix(c, windowsPeerAway)
		}
	}
	return endpoint
}

// Only propose a new association after seeing the other process in this
// Windows session. A previous reciprocal association can survive a logout from
// Windows, but a newly installed, running peer takes precedence over it.
func companionCaps(caps []string, self string, devices []wire.DirectoryDevice, present func(string) bool) []string {
	if present == nil || len(caps) >= 64 {
		return caps
	}
	endpoint := windowsIdentity("windows", caps)
	if endpoint.role == "" || endpoint.peer != "" {
		return caps
	}
	var previous, live string
	for _, d := range devices {
		if d.UUID == self {
			if before := windowsIdentity(d.Platform, d.Caps); before.role == endpoint.role {
				previous = before.peer
			}
			break
		}
	}
	var paired bool
	for _, d := range devices {
		if d.UUID == self || !wire.ValidDeviceUUID(d.UUID) {
			continue
		}
		other := windowsIdentity(d.Platform, d.Caps)
		if other.role == "" || other.role == endpoint.role {
			continue
		}
		if present(d.UUID) {
			if live != "" {
				return caps // Ambiguous session. Keep separate entries.
			}
			live = d.UUID
		} else if d.UUID == previous && other.peer == self {
			paired = true
		}
	}
	if live != "" {
		return append(slices.Clip(caps), windowsPeer+live)
	}
	if paired {
		return append(slices.Clip(caps), windowsPeerAway+previous)
	}
	return caps
}

// This runs after constructing the full snapshot. Never merge directory
// members, routes, saved IDs, trust, permissions or revocation state.
func pairWindowsRows(devices []wire.DirectoryDevice, rows []PeerSnapshot) {
	type link struct {
		windowsEndpoint
		row *PeerSnapshot
	}
	links := make(map[string]link)
	for i, device := range devices {
		e := windowsIdentity(device.Platform, device.Caps)
		rows[i].WindowsUnattended = e.role == windowsUnattended
		if e.role != "" && e.peer != "" && e.peer != device.UUID {
			links[device.UUID] = link{e, &rows[i]}
		}
	}
	for id, app := range links {
		boot := links[app.peer]
		if app.role != windowsDesktop || boot.role != windowsUnattended || boot.peer != id {
			continue
		}
		desktop, service := app.row, boot.row
		// Prefer a shared user desktop for the full set of tools. When the
		// other process exits, its last heartbeat can remain online for 90s.
		preferService := false
		switch {
		case desktop.Self || service.Self:
			preferService = service.Self
		case desktop.Online != service.Online:
			preferService = service.Online
		case desktop.Online && app.away != boot.away:
			preferService = boot.away
		default:
			preferService = desktop.Status != "connectable" && service.Status == "connectable"
		}
		if preferService {
			desktop.RepresentedBy = service.UUID
		} else {
			service.RepresentedBy = desktop.UUID
		}
	}
}
