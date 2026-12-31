package kernel

import (
	"context"
	"io"
	"net/http"
	"slices"

	"quietdesk/account/wire"
)

func (k *Kernel) ownedHostEnabledLocked() bool {
	return k.canSetIDLocked() && k.host.Sharing && !k.host.WindowsDesktopUnavailable && k.directAllowedLocked() &&
		k.state.Info.Features.OwnedRelay && k.state.Info.Features.RelayConfigs && !k.requireOutboundProxy
}

// Never take an endpoint, pin or reusable credential from the peer directory.
func (k *Kernel) ownedConfigLocked(ref wire.OwnedRelayRef) (wire.RelayConfig, bool) {
	if ref.Valid() && k.state.Info.Features.OwnedRelay && k.state.Info.Features.RelayConfigs && !k.requireOutboundProxy && !k.exchangeDisabledLocked(ref.Node) {
		for _, c := range k.relayConfigs {
			if c.ID == ref.Config && validRelayEndpoint(c.Address) && wire.ValidRelaySHA256(c.CertSHA256) {
				return c, true
			}
		}
	}
	return wire.RelayConfig{}, false
}

func (k *Kernel) ownedRegistrationsLocked() []wire.OwnedRelayRef {
	if !k.ownedHostEnabledLocked() {
		k.ownedHosts = nil
	}
	var refs []wire.OwnedRelayRef
	for _, r := range k.ownedHosts {
		if _, ok := k.ownedConfigLocked(r); ok {
			refs = append(refs, r)
		}
	}
	before := len(k.ownedOnline)
	k.ownedOnline = slices.DeleteFunc(k.ownedOnline, func(r wire.OwnedRelayRef) bool { return !slices.Contains(refs, r) })
	if len(k.ownedOnline) != before {
		k.signalPresence()
	}
	return refs
}

func (k *Kernel) OwnedHostStatus(ref wire.OwnedRelayRef, epoch uint64, online bool) error {
	k.mu.Lock()
	defer k.mu.Unlock()
	if epoch != k.relayEpoch || !k.ownedHostEnabledLocked() || !slices.Contains(k.view.OwnedHosts, ref) {
		return ErrNotFound
	}
	if i := slices.Index(k.ownedOnline, ref); i < 0 && online {
		k.ownedOnline = append(k.ownedOnline, ref)
	} else if i >= 0 && !online {
		k.ownedOnline = slices.Delete(k.ownedOnline, i, i+1)
	} else {
		return nil
	}
	k.signalPresence()
	return nil
}

func (k *Kernel) relayOwnerKeyLocked() ([]byte, error) {
	next := k.state.idSettings()
	if len(next.OwnerKey) != 32 {
		next.OwnerKey = make([]byte, 32)
		if _, err := io.ReadFull(k.random, next.OwnerKey); err != nil {
			return nil, ErrInternal
		}
		if err := k.setIDLocked(next); err != nil {
			return nil, err
		}
	}
	return slices.Clone(next.OwnerKey), nil
}

func (k *Kernel) OwnedHostTicket(ctx context.Context, ref wire.OwnedRelayRef, epoch uint64) (HostRelayTicket, error) {
	active, err := k.activeSession()
	if err != nil {
		return HostRelayTicket{}, err
	}
	if active.relayEpoch != epoch {
		return HostRelayTicket{}, ErrNotFound
	}
	return k.privateTicket(ctx, active, ref, "")
}

// A host can register before going online. Viewers must see this exact
// registration on a currently connectable device in their own directory.
func (k *Kernel) privateAllowedLocked(active session, ref wire.OwnedRelayRef, target string) bool {
	if !k.sessionCurrentLocked(active) || active.relayEpoch != k.relayEpoch || !k.maintenanceAllowed() {
		return false
	}
	if target == "" {
		return k.ownedHostEnabledLocked() && slices.Contains(k.ownedHosts, ref)
	}
	peer, ok := k.routeTargetLocked(target)
	return ok && peer.UUID != active.identity.UUID && peerStatus(peer) == "connectable" && slices.Contains(peer.OwnedRelays, ref)
}

func (k *Kernel) privateTicket(ctx context.Context, active session, ref wire.OwnedRelayRef, target string) (HostRelayTicket, error) {
	k.mu.Lock()
	cfg, ok := k.ownedConfigLocked(ref)
	allowed := ok && k.privateAllowedLocked(active, ref, target)
	k.mu.Unlock()
	if !allowed {
		return HostRelayTicket{}, ErrNotFound
	}
	request := wire.RelayTicketRequest{Kind: wire.TicketHost, Owned: &ref, Target: target}
	if target != "" {
		request.Kind = wire.TicketViewer
	}
	var reply wire.RelayTicketResponse
	if err := k.deviceRequest(ctx, active, http.MethodPost, "/relay/tickets", request, &reply); err != nil {
		return HostRelayTicket{}, err
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	if current, ok := k.ownedConfigLocked(ref); !ok || current != cfg || !k.privateAllowedLocked(active, ref, target) {
		return HostRelayTicket{}, ErrNotFound
	}
	claims, err := k.verifyRelayLocked(&reply.RelayRoute, request.Kind, target, active.client.now())
	if err != nil || reply.Exp != claims.ExpiresAt || claims.Kbps != 0 || claims.UsageID != "" || reply.Node != ref.Node || reply.Endpoint != cfg.Address || reply.CertSHA256 == nil || *reply.CertSHA256 != cfg.CertSHA256 {
		return HostRelayTicket{}, ErrInternal
	}
	result := HostRelayTicket{RelayTicketResponse: reply}
	if target == "" {
		result.OwnerKey, err = k.relayOwnerKeyLocked()
	}
	return result, err
}

func (k *Kernel) privateRoutesLocked(target wire.DirectoryDevice) []Route {
	var routes []Route
	for _, ref := range target.OwnedRelays {
		if cfg, ok := k.ownedConfigLocked(ref); ok {
			routes = append(routes, Route{Kind: "relay", SelectedNode: ref.Node, Owned: &OwnedRelay{Generation: ref.Generation, Boot: ref.Boot},
				RelayRoute: &wire.RelayRoute{Node: ref.Node, DeviceID: target.UUID, Endpoint: cfg.Address, CertSHA256: &cfg.CertSHA256}})
		}
	}
	return routes
}
