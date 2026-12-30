package kernel

import (
	"net/netip"
	"testing"

	"quietdesk/account/wire"
)

func TestRoutesUseOnLinkPrefixesAndFilterOffLinkSubnets(t *testing.T) {
	p := newIDPair(t)
	k := p.viewer
	peerUUID := p.host.Snapshot().Device.UUID
	on := true
	k.mu.Lock()
	k.localPrefixes = func() []netip.Prefix { return []netip.Prefix{} }
	k.state.Directory.Devices = append(k.state.Directory.Devices, wire.DirectoryDevice{
		UUID:          peerUUID,
		NID:           987654321,
		Name:          "Remote LAN Host",
		Platform:      "macos",
		Online:        true,
		Sharing:       &on,
		AccountDirect: &on,
		Port:          5908,
		Caps:          []string{"host", "qdax1"},
		LAN:           []string{"192.168.3.4", "192.168.3.5", "192.168.3.6", "fd00::14"},
	})
	k.mu.Unlock()

	// .4 and .5 are on-link; the other advertised v4 address (.6) is on a different /31.
	if err := k.SetHost(HostStatus{LANPrefixes: []netip.Prefix{
		netip.MustParsePrefix("192.168.3.5/31"), netip.MustParsePrefix("fd00::a/64"),
	}}); err != nil {
		t.Fatal(err)
	}
	plan, err := k.Routes(peerUUID)
	if err != nil || len(plan.Routes) != 3 || plan.Routes[0].Host != "192.168.3.4" ||
		plan.Routes[1].Host != "192.168.3.5" || plan.Routes[2].Host != "fd00::14" {
		t.Fatalf("unexpected local routes: %+v, %v", plan.Routes, err)
	}

	if err := k.SetHost(HostStatus{LANPrefixes: []netip.Prefix{netip.MustParsePrefix("192.168.3.129/25")}}); err != nil {
		t.Fatal(err)
	}
	if _, err := k.Routes(peerUUID); err == nil || PublicError(err).Code != "no_route" {
		t.Fatalf("different subnet without relay should return no_route, got %v", err)
	}
}
