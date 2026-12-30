package kernel

import (
	"crypto/sha256"
	"fmt"
	"unsafe"

	"golang.org/x/sys/windows"
)

// Local named events are scoped to the interactive session. The SYSTEM host
// runs in the console session, not in the boot service's session 0. Only test
// for existence: there is no data channel, machine fingerprint or disk state.
func openCompanionMarker(server, account, device, role string) (func(string) bool, func()) {
	name := func(id, kind string) *uint16 {
		sum := sha256.Sum256([]byte(server + "\x00" + account + "\x00" + id + "\x00" + kind))
		return windows.StringToUTF16Ptr(fmt.Sprintf(`Local\QuietDesk.Companion.%x`, sum))
	}
	sd, err := windows.SecurityDescriptorFromString("D:P(A;;0x00100000;;;SY)(A;;0x00100000;;;AU)")
	if err != nil {
		return nil, nil
	}
	attr := windows.SecurityAttributes{SecurityDescriptor: sd}
	attr.Length = uint32(unsafe.Sizeof(attr))
	marker, err := windows.CreateEventEx(&attr, name(device, role), 0, windows.SYNCHRONIZE)
	// The old presence loop can be winding down during a foreground change.
	if err != nil && err != windows.ERROR_ALREADY_EXISTS {
		return nil, nil
	}
	opposite := windowsDesktop
	if role == windowsDesktop {
		opposite = windowsUnattended
	}
	return func(peer string) bool {
		handle, err := windows.OpenEvent(windows.SYNCHRONIZE, false, name(peer, opposite))
		if err != nil {
			return false
		}
		windows.CloseHandle(handle)
		return true
	}, func() { windows.CloseHandle(marker) }
}
