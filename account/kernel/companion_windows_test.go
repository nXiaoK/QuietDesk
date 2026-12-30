package kernel

import "testing"

func TestWindowsCompanionLocalSession(t *testing.T) {
	// Use a distinct scope even when multiple architectures are tested together.
	scope := t.TempDir()
	marker := func(server, account, id, role string) (func(string) bool, func()) {
		t.Helper()
		probe, release := openCompanionMarker(server, account, id, role)
		if probe == nil || release == nil {
			t.Fatal("cannot open session marker")
		}
		return probe, release
	}
	app, closeApp := marker(scope, testAccount, desktopUUID, windowsDesktop)
	defer closeApp()
	if app(serviceUUID) || app(desktopUUID) {
		t.Fatal("matched missing peer or own role")
	}
	for _, other := range [][2]string{{scope, "other-account"}, {"other-server", testAccount}} {
		probe, release := marker(other[0], other[1], serviceUUID, windowsUnattended)
		if probe(desktopUUID) || app(serviceUUID) {
			t.Error("matched marker from another account or server")
		}
		release()
	}
	boot, closeBoot := marker(scope, testAccount, serviceUUID, windowsUnattended)
	if !app(serviceUUID) || !boot(desktopUUID) {
		t.Error("local processes did not detect one another")
	}
	_, closeNext := marker(scope, testAccount, serviceUUID, windowsUnattended)
	closeBoot()
	if !app(serviceUUID) {
		t.Error("lost marker during presence restart")
	}
	closeNext()
	if app(serviceUUID) {
		t.Error("marker survived process exit")
	}
}
