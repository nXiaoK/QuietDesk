package kernel

import (
	"context"
	"net/http"

	"quietdesk/account/wire"
	protocol "quietdesk/relay"
)

// OwnedRelay is a routing hint only. Never give a remote account the
// owner's reusable access key, even on an authenticated ID connection.
type OwnedRelay struct {
	Generation int64  `json:"generation"`
	Boot       string `json:"boot"`
}

func (k *Kernel) OwnedTicket(ctx context.Context, target, scope, node string, own OwnedRelay) (out wire.RelayTicketResponse, err error) {
	if !wire.ValidRelayNodeID(node) || own.Generation < 1 || !protocol.ValidUsageID(own.Boot) || (scope == "") == (target == "") {
		return out, ErrInvalid
	}
	active, err := k.activeSession()
	if err != nil {
		return out, err
	}
	active.exchangeSession = scope
	k.mu.Lock()
	if scope == "" && k.state.Info.Features.OwnedRelay {
		peer, _ := k.routeTargetLocked(target)
		for _, ref := range peer.OwnedRelays {
			if ref.Node == node && ref.Generation == own.Generation && ref.Boot == own.Boot {
				k.mu.Unlock()
				ticket, err := k.privateTicket(ctx, active, ref, target)
				return ticket.RelayTicketResponse, err
			}
		}
	}
	if scope != "" {
		if offer := k.liveIDLocked(scope, active.client.now().Unix()); offer != nil && offer.incoming == nil {
			target = offer.exchangeTarget
		}
	}
	allowed := wire.ValidDeviceUUID(target) && k.exchangeAllowedLocked(active, target, node) && k.exchangeReadyLocked(active, target, node)
	k.mu.Unlock()
	if !allowed {
		return out, ErrNotFound
	}
	var result wire.ExchangeResponse
	req := wire.ExchangeRequest{Owned: true, Operation: "viewer", Target: target, Session: scope, Node: node, Generation: own.Generation, Boot: own.Boot}
	if err = k.deviceRequest(ctx, active, http.MethodPost, "/relay/exchange", req, &result); err != nil {
		return out, err
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	t := result.Ticket
	if !k.exchangeAllowedLocked(active, target, node) || !k.exchangeReadyLocked(active, target, node) || t == nil || t.Node != node || t.DeviceID != target || t.CertSHA256 == nil {
		return out, ErrNotFound
	}
	claims, err := k.verifyRelayLocked(&t.RelayRoute, wire.TicketViewer, target, active.client.now())
	if err != nil || claims.UsageID != "" || claims.Kbps != 0 || t.Exp != claims.ExpiresAt {
		return out, ErrInternal
	}
	return *t, nil
}
