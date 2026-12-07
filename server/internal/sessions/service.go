// Package sessions coordinates cross-account offers and their durable route authorization.
package sessions

import (
	"context"
	"crypto/rand"
	"database/sql"
	"errors"
	"log/slog"
	"sync"
	"time"

	"quietdesk/account/wire"
	"quietdesk/server/internal/audit"
	"quietdesk/server/internal/auth"
	"quietdesk/server/internal/clock"
	"quietdesk/server/internal/config"
	"quietdesk/server/internal/events"
	"quietdesk/server/internal/lines"
	"quietdesk/server/internal/presence"
	"quietdesk/server/internal/ratelimit"
	"quietdesk/server/internal/relay"
	"quietdesk/server/internal/store"
)

const (
	offerTTL      = 120 * time.Second
	heartbeatTTL  = 90 * time.Second
	sweepInterval = 5 * time.Second
)

var (
	unavailableTarget = auth.Reject(wire.CodeTargetUnavailable, "对方设备当前不可连接")
	notAllowed        = auth.Reject(wire.CodeNotAllowed, "不允许此账号连接操作")
	noRoute           = auth.Reject(wire.CodeNoRoute, "没有可用的连接线路")
	notFound          = auth.Reject(wire.CodeNotFound, "会话或设备不存在")
	relayUnavailable  = auth.Reject(wire.CodeRelayUnavailable, "平台中继暂不可用")
	badRequest        = auth.Reject(wire.CodeBadRequest, "请求格式无效")
)

type Service struct {
	DB       *sql.DB
	Clock    clock.Clock
	Events   events.Publisher
	Lines    *lines.Service
	Relay    *relay.Service
	Presence *presence.Service
	Logger   *slog.Logger
	Limiter  *ratelimit.Limiter
	// Synchronization failures remain queued until the sweep can hand them to the policy worker.
	policies sync.Mutex
	dirty    map[string]struct{}
}

type party struct {
	actor                                 auth.Actor
	epoch                                 int64
	host                                  wire.SessionHost
	name                                  string
	active, in, out, capable, publicNodes bool
}

const partySQL = `SELECT d.uuid,d.account_id,d.presence_epoch,d.nid,d.name,d.platform,a.display_name,
	d.status='active' AND a.status='active', COALESCE(json_extract(a.perms_json,'$.idConnectIn'),1),
	COALESCE(json_extract(a.perms_json,'$.idConnectOut'),1),EXISTS(SELECT 1 FROM json_each(d.caps_json) WHERE value='host'),
	EXISTS(SELECT 1 FROM json_each(d.caps_json) WHERE value='public-nodes1')
	FROM devices d JOIN accounts a ON a.id=d.account_id `

func findParty(ctx context.Context, db store.DBTX, where string, value any) (party, error) {
	var p party
	err := db.QueryRowContext(ctx, partySQL+where, value).Scan(&p.actor.DeviceUUID, &p.actor.AccountID, &p.epoch,
		&p.host.NID, &p.host.Name, &p.host.Platform, &p.name, &p.active, &p.in, &p.out, &p.capable, &p.publicNodes)
	return p, err
}

func (p party) matches(actor auth.Actor, epoch int64) bool {
	return p.active && p.actor.DeviceUUID == actor.DeviceUUID && p.actor.AccountID == actor.AccountID && p.epoch == epoch
}

func (p party) target(lookup presence.Lookup) (presence.Online, bool) {
	online, ok := lookup(p.actor.AccountID, p.actor.DeviceUUID, p.epoch)
	return online, ok && p.active && p.in && p.capable && online.Sharing && online.IDConnect
}

func (s *Service) transaction(ctx context.Context, work func(*sql.Tx, presence.Lookup) error) error {
	return s.Presence.WithOnline(func(lookup presence.Lookup) error {
		return store.Transaction(ctx, s.DB, func(tx *sql.Tx) error { return work(tx, lookup) })
	})
}

func (s *Service) readyRelay(ctx context.Context, tx *sql.Tx, online presence.Online) (relay.Node, error) {
	if online.Relay == nil || !online.Relay.Online {
		return relay.Node{}, sql.ErrNoRows
	}
	return s.Relay.Ready(ctx, tx, online.Relay.Node, "")
}

func (s *Service) Create(ctx context.Context, actor auth.Actor, target int) (wire.SessionOffer, error) {
	return s.CreateWithOptions(ctx, actor, target, "")
}

func (s *Service) CreateWithOptions(ctx context.Context, actor auth.Actor, target int, preferredLine string) (offer wire.SessionOffer, err error) {
	if !wire.ValidNID(target) || (preferredLine != "" && !wire.IsPlatformLineID(preferredLine)) {
		return offer, badRequest
	}
	var nonce [16]byte
	if _, err = rand.Read(nonce[:]); err != nil {
		return offer, err
	}
	id := "s_" + wire.EncodeB64U(nonce[:])
	var grantInstance string
	var declined error
	err = s.transaction(ctx, func(tx *sql.Tx, lookup presence.Lookup) error {
		if err := auth.RequireActive(ctx, tx, actor); err != nil {
			return err
		}
		settings, err := config.Read(ctx, tx)
		if err != nil {
			return err
		}
		viewer, err := findParty(ctx, tx, "WHERE d.uuid=?", actor.DeviceUUID)
		if err != nil {
			return err
		}
		if !settings.IDConnect || !viewer.out {
			return notAllowed
		}
		now := s.Clock.Now().Unix()
		if err := s.admit(ctx, tx, actor, target, settings.Limits, now); err != nil {
			return err
		}
		host, err := findParty(ctx, tx, "WHERE d.nid=?", target)
		if errors.Is(err, sql.ErrNoRows) {
			declined = unavailableTarget
			return nil
		}
		if err != nil {
			return err
		}
		if host.active && host.actor.AccountID == actor.AccountID {
			declined = notAllowed
			return nil
		}
		status, ok := host.target(lookup)
		if !ok {
			declined = unavailableTarget
			return nil
		}
		expires := now + int64(offerTTL/time.Second)
		if _, err := tx.ExecContext(ctx, `INSERT INTO sessions
			(id,viewer_device,viewer_account,viewer_nid,viewer_epoch,host_device,host_account,host_nid,host_epoch,state,created_at,expires_at)
			VALUES(?,?,?,?,?,?,?,?,?,'preparing',?,?)`, id, viewer.actor.DeviceUUID, viewer.actor.AccountID, viewer.host.NID, viewer.epoch,
			host.actor.DeviceUUID, host.actor.AccountID, host.host.NID, host.epoch, now, expires); err != nil {
			return err
		}
		viewerOnline, _ := lookup(viewer.actor.AccountID, viewer.actor.DeviceUUID, viewer.epoch)
		selection := buildGrantSelection(settings.PublicNetwork, preferredLine, viewer.publicNodes, viewerOnline.Lines, status.Lines)
		grantInstance, err = s.Lines.ReserveSessionGrant(ctx, tx, id, actor, host.actor, status.Port, expires, selection)
		return err
	})
	if err != nil || declined != nil {
		return offer, errors.Join(err, declined)
	}
	settled := false
	defer func() {
		if !settled {
			cleanup, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
			defer cancel()
			_, cleanupErr := s.DB.ExecContext(cleanup, `DELETE FROM sessions WHERE id=? AND state='preparing'`, id)
			if grantInstance != "" {
				_, cleanupPolicy := s.syncPolicy(cleanup, grantInstance)
				cleanupErr = errors.Join(cleanupErr, cleanupPolicy)
			}
			if cleanupErr != nil {
				s.failure("discard unfinished session", cleanupErr)
				err = errors.Join(err, cleanupErr)
			}
		}
	}()
	lineReady := false
	if grantInstance != "" {
		version, err := s.syncPolicy(ctx, grantInstance)
		if err == nil {
			err = s.Lines.WaitForPolicy(ctx, grantInstance, version)
		}
		lineReady = err == nil
	}
	var removed string
	err = s.transaction(ctx, func(tx *sql.Tx, lookup presence.Lookup) error {
		x, err := readSession(ctx, tx, id)
		if err != nil {
			if errors.Is(err, notFound) {
				return unavailableTarget
			}
			return err
		}
		if x.state != "preparing" || x.expires <= s.Clock.Now().Unix() {
			return noRoute
		}
		viewer, host, err := x.parties(ctx, tx)
		if err != nil {
			return err
		}
		if !viewer.matches(x.viewer, x.viewerEpoch) || !viewer.out {
			return notAllowed
		}
		status, online := host.target(lookup)
		if !host.matches(x.host, x.hostEpoch) || !online {
			return unavailableTarget
		}
		settings, err := config.Read(ctx, tx)
		if err != nil {
			return err
		}
		if !settings.IDConnect {
			return notAllowed
		}
		routes := make([]wire.SessionRoute, 0, 2)
		if lineReady && s.Lines.SessionGrantApplied(grantInstance, id) {
			line, err := s.Lines.SessionGrant(ctx, tx, id, status.Port)
			if err == nil {
				lineID := lines.Platform
				if viewer.publicNodes {
					lineID = wire.PlatformLineID(line.Instance)
				}
				routes = append(routes, wire.SessionRoute{Kind: wire.SessionLine, Line: lineID, IP: line.Address, Port: line.Port})
			} else if !errors.Is(err, sql.ErrNoRows) {
				return err
			}
		}
		hasLine := len(routes) > 0
		if grantInstance != "" && !hasLine {
			removed, err = deleteGrant(ctx, tx, id)
			if err != nil {
				return err
			}
		}
		var nodeID sql.NullString
		var relayQuota error
		if settings.PlatformRelay {
			node, err := s.readyRelay(ctx, tx, status)
			if err == nil {
				ticket, err := s.Relay.Issue(ctx, tx, node, wire.TicketViewer, x.viewer, x.host, settings.Relay)
				var failure auth.Failure
				switch {
				case err == nil:
					routes = append(routes, wire.SessionRoute{Kind: wire.SessionRelay, RelayRoute: &ticket.RelayRoute, UDP: &node.Health.UDP})
					nodeID = sql.NullString{String: node.ID, Valid: true}
				case !errors.As(err, &failure):
					return err
				case failure.Response.Error.Code == wire.CodeQuotaExceeded:
					relayQuota = err
				case failure.Response.Error.Code != wire.CodeRelayUnavailable:
					return err
				}
			} else if !errors.Is(err, sql.ErrNoRows) {
				return err
			}
		}
		if len(routes) == 0 {
			declined = noRoute
			if relayQuota != nil {
				declined = relayQuota
			}
			_, err := tx.ExecContext(ctx, `DELETE FROM sessions WHERE id=?`, id)
			return err
		}
		if _, err = tx.ExecContext(ctx, `UPDATE sessions SET state='offered',line=?,relay_node=? WHERE id=?`, hasLine, nodeID, id); err != nil {
			return err
		}
		kinds := make([]wire.SessionRouteKind, 0, len(routes))
		for _, route := range routes {
			kinds = append(kinds, route.Kind)
		}
		if err := (audit.Log{Clock: s.Clock}).Write(ctx, tx, audit.Entry{ActorKind: "device", ActorID: actor.DeviceUUID, Action: "session.create", Target: id, IP: actor.IP,
			Detail: map[string]any{"host": host.actor.DeviceUUID, "routes": kinds}}); err != nil {
			return err
		}
		if err := s.Events.Publish(ctx, tx, events.Notification{AccountID: host.actor.AccountID, DeviceUUID: host.actor.DeviceUUID, Type: wire.EventSessionIncoming,
			Data: wire.SessionIncomingEvent{Session: id, ExpiresAt: x.expires, Routes: kinds, Viewer: wire.SessionViewer{
				SessionHost: viewer.host, UUID: viewer.actor.DeviceUUID, Account: viewer.name, AccountID: viewer.actor.AccountID}}}); err != nil {
			return err
		}
		offer = wire.SessionOffer{Session: id, ExpiresAt: x.expires, Host: host.host, Routes: routes}
		return nil
	})
	if err != nil {
		return wire.SessionOffer{}, err
	}
	settled = true
	if removed != "" {
		s.scheduleCleanup(ctx, removed)
	}
	return offer, declined
}

func buildGrantSelection(policy wire.PublicNetworkPolicy, preferredLine string, viewerPublicNodes bool, viewerLines, hostLines []wire.PresenceLine) lines.GrantSelection {
	mode, fixedNodeID, allowOverride := policy.Effective()
	sel := lines.GrantSelection{LegacyOnly: !viewerPublicNodes}
	switch {
	case !allowOverride && mode == wire.PublicNetworkModeFixed && fixedNodeID != "":
		sel.ForcedInstanceID = fixedNodeID
	case preferredLine != "":
		if id, ok := wire.PlatformInstanceID(preferredLine); ok {
			sel.ForcedInstanceID = id
		}
	case mode == wire.PublicNetworkModeFixed && !viewerPublicNodes && fixedNodeID != "":
		sel.ForcedInstanceID = fixedNodeID
	}
	sel.ViewerLatencies, sel.ViewerRunning = extractLineSignals(viewerLines)
	sel.HostLatencies, sel.HostRunning = extractLineSignals(hostLines)
	return sel
}

func extractLineSignals(reported []wire.PresenceLine) (map[string]int, map[string]bool) {
	if len(reported) == 0 {
		return nil, nil
	}
	latencies := make(map[string]int)
	running := make(map[string]bool)
	for _, item := range reported {
		instanceID, ok := wire.PlatformInstanceID(item.Line)
		if !ok {
			continue
		}
		if item.State == "running" {
			running[instanceID] = true
		}
		if item.LatencyMs > 0 {
			latencies[instanceID] = item.LatencyMs
		}
	}
	return latencies, running
}

func (s *Service) failure(operation string, err error) {
	if s.Logger != nil && err != nil {
		s.Logger.Error("account session maintenance failed", "operation", operation)
	}
}
