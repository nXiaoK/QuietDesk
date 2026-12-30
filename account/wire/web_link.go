package wire

// WebSectionPath is the shared allowlist for app handoff and web redemption.
// The untrusted fragment can name a view, never a URL or an admin destination.
func WebSectionPath(section string) (string, bool) {
	switch section {
	case "":
		return "/me", true
	case "checkin":
		return "/me#checkin", true
	case "nodes":
		return "/me/nodes", true
	case "lines":
		return "/me/nodes#mine", true
	case "plaza":
		return "/me/nodes#plaza", true
	case "billing", "devices", "security":
		return "/me/" + section, true
	default:
		return "/me", false
	}
}
