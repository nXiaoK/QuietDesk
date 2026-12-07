package sessions

import (
	"context"
	"database/sql"
	"errors"

	"quietdesk/account/wire"
	"quietdesk/server/internal/auth"
	"quietdesk/server/internal/config"
	"quietdesk/server/internal/presence"
	"quietdesk/server/internal/relay"
)

func (s *Service) Ticket(ctx context.Context, actor auth.Actor, request wire.RelayTicketRequest) (response wire.RelayTicketResponse, err error) {
	switch request.Kind {
	case wire.TicketHost:
		if request.Target != "" || request.Session != "" {
			return response, badRequest
		}
	case wire.TicketViewer:
		if request.Target != "" && request.Session == "" {
			if !wire.ValidDeviceUUID(request.Target) {
				return response, badRequest
			}
		} else if request.Target != "" || !wire.ValidSessionID(request.Session) {
			return response, badRequest
		}
	default:
		return response, badRequest
	}
	err = s.transaction(ctx, func(tx *sql.Tx, lookup presence.Lookup) error {
		if err := auth.RequireActive(ctx, tx, actor); err != nil {
			return err
		}
		settings, err := config.Read(ctx, tx)
		if err != nil {
			return err
		}
		var node relay.Node
		var target auth.Actor
		switch {
		case request.Kind == wire.TicketHost:
			local, err := findParty(ctx, tx, "WHERE d.uuid=?", actor.DeviceUUID)
			if err != nil {
				return err
			}
			if !local.capable {
				return notAllowed
			}
			if !settings.PlatformRelay {
				return relayUnavailable
			}
			if report, visible := lookup(actor.AccountID, actor.DeviceUUID, local.epoch); visible {
				node, err = s.readyRelay(ctx, tx, report)
				if err != nil && !errors.Is(err, sql.ErrNoRows) {
					return err
				}
			}
			if node.ID == "" {
				node, err = s.Relay.Ready(ctx, tx, "", actor.DeviceUUID)
				if errors.Is(err, sql.ErrNoRows) {
					return relayUnavailable
				}
				if err != nil {
					return err
				}
			}
		case request.Target != "":
			host, err := findParty(ctx, tx, "WHERE d.uuid=?", request.Target)
			if errors.Is(err, sql.ErrNoRows) || err == nil && (!host.active || host.actor.AccountID != actor.AccountID) {
				return notFound
			}
			if err != nil {
				return err
			}
			if !host.capable {
				return notAllowed
			}
			if !settings.PlatformRelay {
				return relayUnavailable
			}
			report, online := lookup(host.actor.AccountID, host.actor.DeviceUUID, host.epoch)
			if !online {
				return relayUnavailable
			}
			node, err = s.readyRelay(ctx, tx, report)
			if errors.Is(err, sql.ErrNoRows) {
				return relayUnavailable
			}
			if err != nil {
				return err
			}
			target = host.actor
		default:
			x, err := readSession(ctx, tx, request.Session)
			if err != nil {
				return err
			}
			viewer, host, err := x.parties(ctx, tx)
			if err != nil {
				return err
			}
			if !x.live(s.Clock.Now().Unix()) || x.role(actor, viewer, host) != "viewer" || !host.matches(x.host, x.hostEpoch) {
				return notFound
			}
			if !settings.IDConnect || !host.in || !viewer.out {
				return notAllowed
			}
			if !settings.PlatformRelay || !x.relayNode.Valid {
				return relayUnavailable
			}
			report, online := host.target(lookup)
			if !online || report.Relay == nil || report.Relay.Node != x.relayNode.String {
				return relayUnavailable
			}
			node, err = s.readyRelay(ctx, tx, report)
			if errors.Is(err, sql.ErrNoRows) {
				return relayUnavailable
			}
			if err != nil {
				return err
			}
			target = host.actor
		}
		response, err = s.Relay.Issue(ctx, tx, node, request.Kind, actor, target, settings.Relay)
		return err
	})
	return response, err
}
