package kernel

import (
	"net/netip"
	"testing"

	"quietdesk/account/wire"
)

const (
	desktopUUID = "7a603dc4-b8cd-4501-92b2-e94d7299c989"
	serviceUUID = "bf1b02c4-53d0-482b-8062-fb72f02477fb"
)

func fixtureWindowsPeer(uuid string, nid int, caps ...string) wire.DirectoryDevice {
	yes := true
	return wire.DirectoryDevice{UUID: uuid, NID: nid, Name: "XIAOK", Platform: "windows", Online: true,
		Caps: append([]string{"host", "qdax1"}, caps...), AccountDirect: &yes, Sharing: &yes, Port: 5908, LAN: []string{"192.168.1.8"}}
}

func TestWindowsCompanionConnectionList(t *testing.T) {
	k, err := Open(testOptions(t))
	if err != nil {
		t.Fatal(err)
	}
	defer k.Close()
	k.phase = LoggedIn
	k.state.Account = &wire.AccountSummary{ID: testAccount}
	k.host.LANPrefixes = []netip.Prefix{netip.MustParsePrefix("192.168.1.0/24")}
	desktop := fixtureWindowsPeer(desktopUUID, 111111111, "win-desktop1", "win-peer1."+serviceUUID)
	service := fixtureWindowsPeer(serviceUUID, 222222222, "win-unattended1", "win-peer1."+desktopUUID)
	service.Port = 54321
	other := fixtureWindowsPeer(fixturePeer, 333333333, "win-desktop1")
	no := false
	desktop.Sharing = &no
	check := func(preferred string) {
		t.Helper()
		k.state.Directory.Devices = []wire.DirectoryDevice{service, other, desktop}
		snapshot := k.Snapshot()
		if len(snapshot.Devices) != 3 || !snapshot.Devices[0].WindowsUnattended || snapshot.Devices[2].WindowsUnattended {
			t.Fatalf("missing account identities or incorrect roles: %+v", snapshot.Devices)
		}
		for _, peer := range snapshot.Devices {
			want := ""
			if peer.UUID != preferred && peer.UUID != other.UUID {
				want = preferred
			}
			if peer.RepresentedBy != want {
				t.Fatalf("peer %s represented by %q, want %q", peer.UUID, peer.RepresentedBy, want)
			}
		}
	}
	check(serviceUUID)
	if _, err := k.Routes(desktopUUID); err == nil {
		t.Fatal("an explicit request for the unshared desktop was redirected")
	}
	desktop.Sharing = desktop.AccountDirect
	check(desktopUUID)
	for _, device := range []wire.DirectoryDevice{desktop, service} {
		plan, err := k.Routes(device.UUID)
		if err != nil || plan.Target.UUID != device.UUID || plan.Target.NID != device.NID || len(plan.Routes) != 1 || plan.Routes[0].Port != device.Port {
			t.Fatalf("explicit route changed: %+v, %v", plan, err)
		}
	}
	// The desktop can disappear before its last heartbeat expires.
	service.Caps[3] = windowsPeerAway + desktopUUID
	check(serviceUUID)
	service.Caps[3] = windowsPeer + desktopUUID
	desktop.Online = false
	check(serviceUUID)
	service.Online = false
	check(desktopUUID)
	service.Online = true
	k.state.Identity.UUID = desktopUUID
	check(desktopUUID)
	k.state.Directory.Devices = []wire.DirectoryDevice{service, other}
	if k.Snapshot().Devices[0].RepresentedBy != "" {
		t.Fatal("a removed companion still hid the service")
	}
}

func TestWindowsCompanionRequiresMutualMarkers(t *testing.T) {
	app := fixtureWindowsPeer(desktopUUID, 111111111, windowsDesktop)
	service := fixtureWindowsPeer(serviceUUID, 222222222, windowsUnattended, windowsPeer+desktopUUID)
	other := fixtureWindowsPeer(fixturePeer, 333333333, windowsUnattended, windowsPeer+desktopUUID)
	roles := app.Caps
	directory := []wire.DirectoryDevice{service, app, other}
	noMarker := func(string) bool { return false }
	onlyService := func(id string) bool { return id == serviceUUID }
	check := func(present func(string) bool, want string) {
		t.Helper()
		caps := companionCaps(roles, app.UUID, directory, present)
		if want == "" {
			if len(caps) != len(roles) {
				t.Fatalf("unexpected association: %v", caps)
			}
		} else if len(caps) != len(roles)+1 || caps[len(roles)] != want {
			t.Fatalf("want %q, got %v", want, caps)
		}
	}
	check(noMarker, "")
	check(func(string) bool { return true }, "")
	check(onlyService, windowsPeer+serviceUUID)
	directory[1].Caps = companionCaps(roles, app.UUID, directory, onlyService)
	check(noMarker, windowsPeerAway+serviceUUID)
	check(func(id string) bool { return id == fixturePeer }, windowsPeer+fixturePeer)
	directory = directory[1:]
	check(noMarker, "")
}

func TestWindowsCompanionInvalidClaims(t *testing.T) {
	service := fixtureWindowsPeer(serviceUUID, 222222222, windowsUnattended, windowsPeer+desktopUUID)
	for _, test := range []struct {
		platform string
		caps     []string
	}{
		{"windows", nil},
		{"windows", []string{windowsDesktop}},
		{"windows", []string{windowsDesktop, windowsPeer + fixturePeer}},
		{"windows", []string{windowsDesktop, windowsPeer + "invalid"}},
		{"windows", []string{windowsDesktop, windowsPeer + serviceUUID, windowsPeerAway + serviceUUID}},
		{"windows", []string{windowsDesktop, windowsUnattended, windowsPeer + serviceUUID}},
		{"windows", []string{windowsUnattended, windowsPeer + serviceUUID}},
		{"linux", []string{windowsDesktop, windowsPeer + serviceUUID}},
	} {
		app := fixtureWindowsPeer(desktopUUID, 111111111, test.caps...)
		app.Platform = test.platform
		rows := []PeerSnapshot{{UUID: app.UUID}, {UUID: service.UUID}}
		pairWindowsRows([]wire.DirectoryDevice{app, service}, rows)
		if rows[0].RepresentedBy != "" || rows[1].RepresentedBy != "" {
			t.Fatalf("incorrectly grouped %v", test)
		}
	}
}
