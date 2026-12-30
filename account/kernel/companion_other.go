//go:build !windows

package kernel

func openCompanionMarker(server, account, device, role string) (func(string) bool, func()) {
	return nil, nil
}
