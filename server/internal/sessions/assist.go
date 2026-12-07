package sessions

import (
	"bytes"
	"context"
	"crypto/sha256"
	"crypto/subtle"
	"database/sql"
	"encoding/json"
	"errors"

	"quietdesk/account/wire"
	"quietdesk/server/internal/audit"
	"quietdesk/server/internal/auth"
	"quietdesk/server/internal/config"
	"quietdesk/server/internal/ratelimit"
	"quietdesk/server/internal/secret"
	"quietdesk/server/internal/store"
)

const (
	assistInviteTTL  = 5 * 60
	assistConfirmTTL = 2 * 60
	assistConnectTTL = 90
	assistActiveTTL  = 30 * 60
	assistRetention  = 24 * 60 * 60
)

type assistInvite struct {
	wire.AssistStatusResponse
	codeDigest, guestDigest []byte
	guestInitiated          bool
	technician              auth.Actor
	epoch                   int64
	deskTicket              string
}

type assistRoutes struct {
	Host, Viewer wire.AssistRoute
}

type assistCaller struct {
	auth.Actor
	guestDigest []byte
}

func (c assistCaller) guest() bool { return c.guestDigest != nil }

func (c assistCaller) participant(x assistInvite) bool {
	if c.guest() {
		return subtle.ConstantTimeCompare(c.guestDigest, x.guestDigest) == 1
	}
	return c.AccountID == x.technician.AccountID && c.DeviceUUID == x.technician.DeviceUUID
}

const assistFields = `id,code_digest,issued_by_guest,guest_digest,technician_device,technician_account,
	technician_epoch,technician_name,state,reason,expires_at,helpdesk_ticket,organization_id`

func scanAssist(row scanner) (assistInvite, error) {
	var x assistInvite
	err := row.Scan(&x.Invite, &x.codeDigest, &x.guestInitiated, &x.guestDigest, &x.technician.DeviceUUID,
		&x.technician.AccountID, &x.epoch, &x.Technician, &x.State, &x.Reason, &x.ExpiresAt, &x.deskTicket, &x.OrganizationID)
	return x, err
}

func (s *Service) Assist(ctx context.Context, actor auth.Actor, guest bool, req wire.AssistRequest) (out wire.AssistStatusResponse, err error) {
	caller := assistCaller{Actor: actor}
	if guest {
		caller.guestDigest, err = auth.TokenDigest(req.GuestToken)
		if err != nil {
			return out, badRequest
		}
	} else if req.GuestToken != "" {
		return out, badRequest
	}
	if req.OrganizationID != "" && (!guest || !wire.ValidUUID(req.OrganizationID)) {
		return out, badRequest
	}
	var digest [sha256.Size]byte
	switch req.Action {
	case wire.AssistCreate, wire.AssistClaim:
		code, err := wire.NormalizeSecret(wire.SecretAssist, req.Code)
		if err != nil {
			return out, badRequest
		}
		digest = sha256.Sum256([]byte(code))
	case wire.AssistDecide:
		switch req.Decision {
		case wire.AssistDeny, wire.AssistView, wire.AssistViewControl:
		default:
			return out, badRequest
		}
	case wire.AssistStatus, wire.AssistHandoff, wire.AssistConnected, wire.AssistClose:
	default:
		return out, badRequest
	}
	if req.Action == wire.AssistClaim {
		if req.Invite != "" {
			return out, badRequest
		}
	} else if !wire.ValidSessionID(req.Invite) {
		return out, badRequest
	}

	var refused error
	err = store.Transaction(ctx, s.DB, func(tx *sql.Tx) error {
		// Read policy within the write transaction before granting authority.
		settings, err := config.Read(ctx, tx)
		if err != nil {
			return err
		}
		if err := s.limitAssist(caller, req.Action, settings.Limits); err != nil {
			return err
		}
		now := s.Clock.Now().Unix()
		enabled := settings.TemporaryAssist && settings.IDConnect && settings.PlatformRelay
		filter, value := "id", any(req.Invite)
		if req.Action == wire.AssistClaim {
			filter, value = "code_digest", digest[:]
		}
		x, err := scanAssist(tx.QueryRowContext(ctx, `SELECT `+assistFields+` FROM assist_invites WHERE `+filter+`=?`, value))
		switch {
		case errors.Is(err, sql.ErrNoRows) && req.Action == wire.AssistCreate:
			if !enabled {
				return notAllowed
			}
			x, err = s.createAssist(ctx, tx, caller, req.Invite, req.OrganizationID, digest[:], now, settings.Limits)
		case errors.Is(err, sql.ErrNoRows):
			return notFound
		case err == nil:
			participant := caller.participant(x)
			unboundClaim := req.Action == wire.AssistClaim && !participant && x.OrganizationID == ""
			if caller.guest() && !unboundClaim && req.OrganizationID != x.OrganizationID {
				return notFound
			}
			if req.Action == wire.AssistCreate &&
				(!participant || caller.guest() != x.guestInitiated || !bytes.Equal(digest[:], x.codeDigest)) {
				return notFound
			}
			if req.Action == wire.AssistClaim && caller.guest() == x.guestInitiated {
				return notFound
			}
			if req.Action == wire.AssistClaim && !participant {
				if x.State != wire.AssistWaiting {
					return notFound
				}
				if x.deskTicket != "" {
					allowed, err := deskAssistAllowed(ctx, tx, x.deskTicket, caller.AccountID)
					if err != nil {
						return err
					}
					if !allowed {
						return notFound
					}
				}
				if err := s.refreshAssist(ctx, tx, &x, now, enabled); err != nil {
					return err
				}
				if x.State != wire.AssistWaiting {
					refused = notFound
					return nil
				}
				err = s.claimAssist(ctx, tx, caller, &x, req.OrganizationID, now, settings.Limits)
			} else if !participant {
				return notFound
			} else {
				err = s.refreshAssist(ctx, tx, &x, now, enabled)
				if err == nil && x.State.Live() {
					err = s.actAssist(ctx, tx, caller, &x, req, now, settings)
				}
			}
		}
		if err != nil {
			return err
		}
		out = x.AssistStatusResponse
		return s.assistSnapshot(ctx, tx, caller, req.Action, now, &out)
	})
	if err != nil {
		return wire.AssistStatusResponse{}, err
	}
	return out, refused
}

func (s *Service) limitAssist(c assistCaller, action wire.AssistAction, limits config.Limits) error {
	var wait int
	switch action {
	case wire.AssistCreate, wire.AssistClaim:
		ip := ratelimit.Key{Scope: "assist-attempt-ip", Value: c.IP}
		wait = s.Limiter.Allow(ip, limits.SessionIP)
		if wait == 0 && !c.guest() {
			wait = s.Limiter.Allow(ratelimit.Key{Scope: "assist-attempt-account", Value: c.AccountID}, limits.SessionAccount)
		}
	default:
		if c.guest() {
			wait = s.Limiter.Allow(ratelimit.Key{Scope: "assist-guest-ip", Value: c.IP}, limits.DeviceAPI)
		}
	}
	if wait > 0 {
		return auth.Limited(wait)
	}
	return nil
}

func (s *Service) assistTechnician(ctx context.Context, tx *sql.Tx, actor auth.Actor, now int64, limits config.Limits) (party, error) {
	p, err := findParty(ctx, tx, "WHERE d.uuid=?", actor.DeviceUUID)
	if errors.Is(err, sql.ErrNoRows) || err == nil && (!p.matches(actor, p.epoch) || !p.out) {
		return p, notAllowed
	}
	if err != nil {
		return p, err
	}
	var blocked int64
	var count int
	err = tx.QueryRowContext(ctx, `SELECT COALESCE((SELECT until FROM session_blocks WHERE account_id=?),0),
		(SELECT count(*) FROM assist_invites WHERE technician_account=? AND closed_at IS NULL AND expires_at>?)`,
		actor.AccountID, actor.AccountID, now).Scan(&blocked, &count)
	if err != nil {
		return p, err
	}
	if blocked > now {
		return p, quota(blocked - now)
	}
	if count >= limits.SessionConcurrent {
		return p, quota(5)
	}
	return p, nil
}

func (s *Service) bindAssistTechnician(ctx context.Context, tx *sql.Tx, c assistCaller, x *assistInvite, now int64, limits config.Limits) error {
	p, err := s.assistTechnician(ctx, tx, c.Actor, now, limits)
	if err == nil {
		x.technician, x.epoch, x.Technician = p.actor, p.epoch, p.name
	}
	return err
}

func (s *Service) createAssist(ctx context.Context, tx *sql.Tx, c assistCaller, id, organization string, digest []byte, now int64, limits config.Limits) (assistInvite, error) {
	x := assistInvite{AssistStatusResponse: wire.AssistStatusResponse{Invite: id, State: wire.AssistWaiting, ExpiresAt: now + assistInviteTTL, OrganizationID: organization},
		codeDigest: digest, guestDigest: c.guestDigest, guestInitiated: c.guest()}
	if !c.guest() {
		if err := s.bindAssistTechnician(ctx, tx, c, &x, now, limits); err != nil {
			return x, err
		}
	}
	if organization != "" {
		if err := assistProvider(ctx, tx, &x); errors.Is(err, sql.ErrNoRows) {
			return x, notFound
		} else if err != nil {
			return x, err
		}
	}
	// The client retains its request ID and code across a lost create response.
	err := tx.QueryRowContext(ctx, `INSERT INTO assist_invites (`+assistFields+`)
		VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?) ON CONFLICT DO NOTHING RETURNING id`,
		x.Invite, x.codeDigest, x.guestInitiated, x.guestDigest, x.technician.DeviceUUID, x.technician.AccountID,
		x.epoch, x.Technician, x.State, "", x.ExpiresAt, "", organization).Scan(&id)
	if errors.Is(err, sql.ErrNoRows) {
		return x, notFound
	}
	if err != nil {
		return x, err
	}
	return x, s.auditAssist(ctx, tx, c, x)
}

func (s *Service) claimAssist(ctx context.Context, tx *sql.Tx, c assistCaller, x *assistInvite, organization string, now int64, limits config.Limits) error {
	if c.guest() {
		x.guestDigest = c.guestDigest
		x.OrganizationID = organization
	} else if err := s.bindAssistTechnician(ctx, tx, c, x, now, limits); err != nil {
		return err
	}
	if x.OrganizationID != "" {
		if err := assistProvider(ctx, tx, x); errors.Is(err, sql.ErrNoRows) {
			return notFound
		} else if err != nil {
			return err
		}
	}
	// store.Transaction uses an immediate write transaction, so the waiting read and claim are serialized.
	err := tx.QueryRowContext(ctx, `UPDATE OR IGNORE assist_invites SET guest_digest=?,technician_device=?,technician_account=?,
		technician_epoch=?,technician_name=?,organization_id=? WHERE id=? RETURNING id`, x.guestDigest, x.technician.DeviceUUID, x.technician.AccountID,
		x.epoch, x.Technician, x.OrganizationID, x.Invite).Scan(&x.Invite)
	if errors.Is(err, sql.ErrNoRows) {
		return notFound
	}
	if err != nil {
		return err
	}
	x.ExpiresAt = min(x.ExpiresAt, now+assistConfirmTTL)
	return s.transitionAssist(ctx, tx, c, x, wire.AssistConfirmation, "", now)
}

func (s *Service) refreshAssist(ctx context.Context, tx *sql.Tx, x *assistInvite, now int64, enabled bool) error {
	if !x.State.Live() {
		return nil
	}
	if x.ExpiresAt <= now {
		return s.transitionAssist(ctx, tx, assistCaller{}, x, wire.AssistExpired, string(x.State)+"_timeout", now)
	}
	if !enabled {
		return s.transitionAssist(ctx, tx, assistCaller{}, x, wire.AssistRevoked, "service_disabled", now)
	}
	if x.OrganizationID != "" {
		if err := assistProvider(ctx, tx, x); errors.Is(err, sql.ErrNoRows) {
			return s.transitionAssist(ctx, tx, assistCaller{}, x, wire.AssistRevoked, "technician_unavailable", now)
		} else if err != nil {
			return err
		}
	}
	if x.technician.DeviceUUID == "" {
		return nil
	}
	if x.deskTicket != "" {
		allowed, err := deskAssistAllowed(ctx, tx, x.deskTicket, x.technician.AccountID)
		if err != nil {
			return err
		}
		if !allowed {
			return s.transitionAssist(ctx, tx, assistCaller{}, x, wire.AssistRevoked, "technician_unavailable", now)
		}
	}
	p, err := findParty(ctx, tx, "WHERE d.uuid=?", x.technician.DeviceUUID)
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return err
	}
	if !p.matches(x.technician, x.epoch) || !p.out {
		return s.transitionAssist(ctx, tx, assistCaller{}, x, wire.AssistRevoked, "technician_unavailable", now)
	}
	return nil
}

func assistProvider(ctx context.Context, tx *sql.Tx, x *assistInvite) error {
	return tx.QueryRowContext(ctx, `SELECT o.name FROM organizations o
		WHERE o.id=? AND (?='' OR EXISTS(SELECT 1 FROM organization_members m
			WHERE m.organization_id=o.id AND m.account_id=?))`,
		x.OrganizationID, x.technician.AccountID, x.technician.AccountID).Scan(&x.Provider)
}

func (s *Service) actAssist(ctx context.Context, tx *sql.Tx, c assistCaller, x *assistInvite, req wire.AssistRequest,
	now int64, settings config.Settings) error {
	switch req.Action {
	case wire.AssistClose:
		if x.State == wire.AssistActive {
			return s.transitionAssist(ctx, tx, c, x, wire.AssistEnded, "participant_ended", now)
		}
		return s.transitionAssist(ctx, tx, c, x, wire.AssistRevoked, "participant_revoked", now)
	case wire.AssistDecide:
		if !c.guest() {
			return notAllowed
		}
		if x.State == wire.AssistConfirmation {
			if req.Decision == wire.AssistDeny {
				return s.transitionAssist(ctx, tx, c, x, wire.AssistDenied, "host_denied", now)
			}
			return s.approveAssist(ctx, tx, c, x, req.Decision, now, settings)
		}
	case wire.AssistConnected:
		if !c.guest() {
			return notAllowed
		}
		if x.State == wire.AssistApproved {
			x.ExpiresAt = now + assistActiveTTL
			return s.transitionAssist(ctx, tx, c, x, wire.AssistActive, "", now)
		}
	}
	return nil
}

func (s *Service) approveAssist(ctx context.Context, tx *sql.Tx, c assistCaller, x *assistInvite,
	permission wire.AssistDecision, now int64, settings config.Settings) error {
	host, err := auth.NewUUID()
	if err != nil {
		return err
	}
	node, err := s.Relay.Ready(ctx, tx, "", host)
	if errors.Is(err, sql.ErrNoRows) {
		return relayUnavailable
	}
	if err != nil {
		return err
	}
	viewer, err := auth.NewUUID()
	if err != nil {
		return err
	}
	password, err := auth.RandomToken()
	if err != nil {
		return err
	}
	x.ExpiresAt = now + assistConnectTTL
	hostTicket, viewerTicket, err := s.Relay.IssueAssist(ctx, tx, node, x.technician.AccountID, viewer, host, settings.Relay, x.ExpiresAt-1)
	if err != nil {
		return err
	}
	routes, err := json.Marshal(assistRoutes{
		Host:   wire.AssistRoute{Session: host, Relay: hostTicket, Password: password},
		Viewer: wire.AssistRoute{Session: host, Relay: viewerTicket, Password: password},
	})
	if err != nil {
		return err
	}
	defer clear(routes)
	sealed := s.Relay.Ring.Cipher.Seal(routes, secret.AssistHandoffAAD(x.Invite))
	if _, err := tx.ExecContext(ctx, `INSERT INTO assist_sessions(invite,id,permission,handoff) VALUES(?,?,?,?)`,
		x.Invite, host, permission, sealed); err != nil {
		return err
	}
	return s.transitionAssist(ctx, tx, c, x, wire.AssistApproved, "", now)
}

func (s *Service) assistSnapshot(ctx context.Context, tx *sql.Tx, c assistCaller, action wire.AssistAction, now int64, out *wire.AssistStatusResponse) error {
	if !out.State.Live() {
		return nil
	}
	out.PollAfter = 2
	if out.State != wire.AssistApproved && out.State != wire.AssistActive {
		return nil
	}
	out.Lease = int(min(10, out.ExpiresAt-now))
	loadRoute := out.State == wire.AssistApproved && action == wire.AssistHandoff
	var handoff []byte
	if err := tx.QueryRowContext(ctx, `SELECT permission,CASE WHEN ? THEN handoff END FROM assist_sessions WHERE invite=?`, loadRoute, out.Invite).
		Scan(&out.Permission, &handoff); err != nil || !loadRoute {
		return err
	}
	raw, err := s.Relay.Ring.Cipher.Open(handoff, secret.AssistHandoffAAD(out.Invite))
	if err != nil {
		return err
	}
	defer clear(raw)
	var routes assistRoutes
	if err := json.Unmarshal(raw, &routes); err != nil {
		return err
	}
	out.Handoff = &routes.Viewer
	if c.guest() {
		out.Handoff = &routes.Host
	}
	return nil
}

func (s *Service) transitionAssist(ctx context.Context, tx *sql.Tx, c assistCaller, x *assistInvite, state wire.AssistState, reason string, now int64) error {
	terminal := !state.Live()
	var closed any
	if terminal {
		closed = now
	}
	if terminal || state == wire.AssistActive {
		if _, err := tx.ExecContext(ctx, `UPDATE assist_sessions SET handoff=NULL WHERE invite=? AND handoff IS NOT NULL`, x.Invite); err != nil {
			return err
		}
	}
	x.State, x.Reason = state, reason
	if _, err := tx.ExecContext(ctx, `UPDATE assist_invites SET state=?,reason=?,expires_at=?,closed_at=? WHERE id=?`,
		x.State, x.Reason, x.ExpiresAt, closed, x.Invite); err != nil {
		return err
	}
	if x.deskTicket != "" {
		if err := s.recordDeskAssist(ctx, tx, *x, now); err != nil {
			return err
		}
	}
	return s.auditAssist(ctx, tx, c, *x)
}

func (s *Service) auditAssist(ctx context.Context, tx *sql.Tx, c assistCaller, x assistInvite) error {
	kind, id := "service", ""
	if c.guest() {
		kind, id = "assist_guest", x.Invite
	} else if c.DeviceUUID != "" {
		kind, id = "device", c.DeviceUUID
	} else if c.AccountID != "" {
		kind, id = "account", c.AccountID
	}
	entry := audit.Entry{ActorKind: kind, ActorID: id, AccountID: x.technician.AccountID,
		Action: "assist." + string(x.State), Target: x.Invite, IP: c.IP, Detail: map[string]any{"reason": x.Reason}}
	if x.deskTicket != "" {
		err := tx.QueryRowContext(ctx, `SELECT organization_id FROM helpdesk_tickets WHERE id=?`, x.deskTicket).Scan(&entry.OrganizationID)
		if err != nil && !errors.Is(err, sql.ErrNoRows) {
			return err
		}
		entry.OrganizationResource, entry.CorrelationID, entry.Outcome = x.deskTicket, x.Invite, string(x.State)
	}
	return (audit.Log{Clock: s.Clock}).Write(ctx, tx, entry)
}

func (s *Service) sweepAssist(ctx context.Context, tx *sql.Tx, now int64) error {
	rows, err := tx.QueryContext(ctx, `SELECT `+assistFields+` FROM assist_invites WHERE closed_at IS NULL AND expires_at<=?`, now)
	if err != nil {
		return err
	}
	var expired []assistInvite
	for rows.Next() {
		x, err := scanAssist(rows)
		if err != nil {
			rows.Close()
			return err
		}
		expired = append(expired, x)
	}
	if err := errors.Join(rows.Err(), rows.Close()); err != nil {
		return err
	}
	for _, x := range expired {
		if err := s.refreshAssist(ctx, tx, &x, now, true); err != nil {
			return err
		}
	}
	_, err = tx.ExecContext(ctx, `DELETE FROM assist_invites WHERE closed_at<=?`, now-assistRetention)
	return err
}
