package server

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"log/slog"
	"net/http"
	"time"

	"quietdesk/account/wire"
	"quietdesk/server/internal/abuse"
	"quietdesk/server/internal/accounts"
	"quietdesk/server/internal/audit"
	"quietdesk/server/internal/auth"
	"quietdesk/server/internal/config"
	"quietdesk/server/internal/devices"
	"quietdesk/server/internal/events"
	"quietdesk/server/internal/httpx"
	"quietdesk/server/internal/keys"
	"quietdesk/server/internal/lines"
	"quietdesk/server/internal/mail"
	"quietdesk/server/internal/organizations"
	"quietdesk/server/internal/presence"
	"quietdesk/server/internal/ratelimit"
	"quietdesk/server/internal/relay"
	"quietdesk/server/internal/sessions"
	"quietdesk/server/internal/store"
	"quietdesk/server/internal/updater"
)

type Services struct {
	Organizations *organizations.Service
	Abuse         *abuse.Service
	Accounts      *accounts.Service
	Devices       *devices.Service
	Guard         *auth.Guard
	Proofs        *auth.Proofs
	Limiter       *ratelimit.Limiter
	Events        events.Publisher
	EventStream   *events.Stream
	Presence      *presence.Service
	Lines         *lines.Service
	Relay         *relay.Service
	Sessions      *sessions.Service
	Mail          *mail.Stored
	Updater       *updater.Manager

	db      *sql.DB
	ring    keys.Ring
	options Options
	logger  *slog.Logger
}

func NewServices(db *sql.DB, ring keys.Ring, options Options, logger *slog.Logger) *Services {
	limits := ratelimit.New(ring.Clock)
	proofs := auth.NewProofs(ring.Clock)
	eventStream := events.New(db, ring.Clock)
	eventSink := options.Events
	if eventSink == nil {
		eventSink = eventStream
	}
	fallback := options.Mail
	if fallback == nil {
		fallback = mail.Log{Logger: logger}
	}
	sender := &mail.Stored{DB: db, Cipher: ring.Cipher, Fallback: fallback}
	log := audit.Log{Clock: ring.Clock}
	lifecycle := options.Lifecycle
	if lifecycle == nil {
		lifecycle = context.Background()
	}
	presenceService := presence.New(db, ring.Clock, eventStream)
	lineService := lines.New(lifecycle, db, ring.Cipher, ring.Clock, eventSink)
	relayService := &relay.Service{DB: db, Ring: ring, ServerID: options.ServerID, Updates: options.RelayUpdates}
	deviceService := &devices.Service{DB: db, Clock: ring.Clock, Ring: ring, ServerID: options.ServerID, Events: eventSink, Audit: log}
	abuseService := &abuse.Service{DB: db, Clock: ring.Clock, Cipher: ring.Cipher, Events: eventSink, Devices: deviceService}
	sessionService := &sessions.Service{DB: db, Clock: ring.Clock, Events: eventSink, Lines: lineService,
		Relay: relayService, Presence: presenceService, Logger: logger, Limiter: limits}
	updateMgr := options.Updater
	if updateMgr == nil {
		updateMgr = &updater.Manager{
			Version:   options.Version,
			Revision:  options.Revision,
			ImageRepo: updater.DefaultImageRepo,
			ImageTag:  updater.DefaultImageTag,
			Now:       ring.Clock.Now,
		}
	}
	return &Services{
		Organizations: &organizations.Service{DB: db, Clock: ring.Clock, Audit: log, Presence: presenceService, Cipher: ring.Cipher},
		Accounts: &accounts.Service{DB: db, Clock: ring.Clock, Cipher: ring.Cipher,
			Passwords: auth.NewPasswords(), Proofs: proofs, Limits: limits, Mail: sender, Events: eventSink, Audit: log, Logger: logger,
			BeforeDelete: func(ctx context.Context, tx *sql.Tx, account string) ([]string, error) {
				if err := relay.DeleteAccountUsage(ctx, tx, account); err != nil {
					return nil, err
				}
				return sessionService.EndAccountTx(ctx, tx, account)
			}, RevokeGrantsOnDelete: sessionService.RevokeAccountGrants},
		Devices: deviceService, Abuse: abuseService,
		Guard: auth.NewGuard(db, ring.Clock, limits, options.Proxy), Proofs: proofs, Limiter: limits, Events: eventSink, Mail: sender,
		EventStream: eventStream, Presence: presenceService, Lines: lineService, Relay: relayService,
		Sessions: sessionService, Updater: updateMgr,
		db: db, ring: ring, options: options, logger: logger,
	}
}

func (s *Services) mountAuth(mux *http.ServeMux) {
	mux.Handle("POST "+wire.APIPrefix+"/pow/challenge", s.publicIngress(s.Proofs.Handler(func(r *http.Request, purpose wire.POWPurpose) (int, error) {
		settings, err := config.Read(r.Context(), s.db)
		if err != nil {
			return 0, err
		}
		if wait := s.Limiter.Allow(ratelimit.Key{Scope: "pow-ip", Value: s.Guard.IP(r)}, settings.Limits.LoginIP); wait > 0 {
			return 0, auth.Limited(wait)
		}
		return settings.POWDifficulty(purpose), nil
	})))
	mux.Handle("POST "+wire.APIPrefix+"/auth/login", s.publicIngress(http.HandlerFunc(s.login)))
	mux.Handle("POST "+wire.APIPrefix+"/auth/enroll", s.publicIngress(http.HandlerFunc(s.enroll)))
	mux.Handle("POST "+wire.APIPrefix+"/auth/device-code", s.publicIngress(http.HandlerFunc(s.deviceCode)))
	mux.Handle("POST "+wire.APIPrefix+"/auth/device-code/poll", s.publicIngress(http.HandlerFunc(s.pollDeviceCode)))
	mux.Handle("POST "+wire.APIPrefix+"/device/cert", s.Guard.Device(http.HandlerFunc(s.renew)))
	mux.Handle("PATCH "+wire.APIPrefix+"/devices/{uuid}", s.Guard.Device(http.HandlerFunc(s.rename)))
	mux.Handle("DELETE "+wire.APIPrefix+"/devices/{uuid}", s.Guard.Device(http.HandlerFunc(s.revoke)))
	mux.Handle("POST "+wire.APIPrefix+"/enroll/tokens", s.Guard.Device(http.HandlerFunc(s.enrollmentToken)))
	mux.Handle("GET "+wire.APIPrefix+"/enroll/device-code/{userCode}", s.Guard.Device(http.HandlerFunc(s.deviceCodeInfo)))
	mux.Handle("POST "+wire.APIPrefix+"/enroll/device-code/{userCode}/approve", s.Guard.Device(http.HandlerFunc(s.approveDeviceCode)))
	mux.Handle("POST "+wire.APIPrefix+"/web/link", s.Guard.Device(http.HandlerFunc(s.webLink)))
	s.mountDeviceApprovals(mux)
}

func (s *Services) reply(w http.ResponseWriter, status int, value any, err error) {
	if err == nil {
		httpx.JSON(w, status, value)
		return
	}
	if !auth.Reply(w, err) {
		if s.logger != nil {
			s.logger.Error("account operation failed")
		}
		httpx.Error(w, wire.CodeUnavailable, "服务暂不可用")
	}
}

func badRequest() error { return auth.Reject(wire.CodeBadRequest, "请求格式无效") }

func readBootstrap(r *http.Request, request any, device func() wire.DeviceRegistration) (devices.Registration, []byte, error) {
	body, err := httpx.ReadBody(r)
	if err != nil || httpx.DecodeJSON(body, request) != nil {
		return devices.Registration{}, nil, badRequest()
	}
	registration, err := devices.Validate(device())
	return registration, body, err
}

func (s *Services) verifyBootstrap(r *http.Request, body []byte, registration devices.Registration) error {
	return s.Guard.VerifyBootstrap(r, body, registration.Device.UUID, registration.Key)
}

func (s *Services) login(w http.ResponseWriter, r *http.Request) {
	var request wire.LoginRequest
	registration, body, err := readBootstrap(r, &request, func() wire.DeviceRegistration { return request.Device })
	if err != nil {
		s.reply(w, 0, nil, err)
		return
	}
	ctx, ip := r.Context(), s.Guard.IP(r)
	grant, err := s.Accounts.BeginDeviceLogin(ctx, accounts.LoginAttempt{Username: request.Username,
		Password: request.Password, TOTP: request.TOTP, POW: request.POW, IP: ip}, func() error {
		return s.verifyBootstrap(r, body, registration)
	})
	if err != nil {
		s.reply(w, 0, nil, err)
		return
	}
	var result deviceRegistrationResult
	err = store.Transaction(ctx, s.db, func(tx *sql.Tx) error {
		account, err := s.Accounts.CompleteLogin(ctx, tx, grant)
		if err != nil {
			return err
		}
		result, err = s.registerDevice(ctx, tx, account, registration, ip, false)
		return err
	})
	if err != nil {
		err = s.Accounts.LoginFailed(ctx, grant, err)
	} else {
		s.Accounts.LoginCommitted(grant)
	}
	s.replyDeviceRegistration(w, r, result, err)
}

func invalidToken() error {
	return auth.Reject(wire.CodeTokenInvalid, "登录链接无效或已失效")
}

func (s *Services) enroll(w http.ResponseWriter, r *http.Request) {
	var request wire.EnrollRequest
	device, body, err := readBootstrap(r, &request, func() wire.DeviceRegistration { return request.Device })
	if err != nil {
		s.reply(w, 0, nil, err)
		return
	}
	digest, err := auth.TokenDigest(request.Token)
	if err != nil {
		s.reply(w, 0, nil, invalidToken())
		return
	}
	ctx, ip := r.Context(), s.Guard.IP(r)
	settings, err := config.Read(ctx, s.db)
	if err != nil {
		s.reply(w, 0, nil, err)
		return
	}
	if delay := s.Limiter.Allow(ratelimit.Key{Scope: "enroll-ip", Value: ip}, settings.Limits.LoginIP); delay > 0 {
		s.reply(w, 0, nil, auth.Limited(delay))
		return
	}
	if err := s.verifyBootstrap(r, body, device); err != nil {
		s.reply(w, 0, nil, err)
		return
	}
	var result deviceRegistrationResult
	err = store.Transaction(ctx, s.db, func(tx *sql.Tx) error {
		var accountID string
		now := s.ring.Clock.Now().Unix()
		err := tx.QueryRowContext(ctx, `UPDATE enroll_tokens SET used_at=?
			WHERE token_hash=? AND used_at IS NULL AND expires_at>? RETURNING account_id`, now, digest, now).Scan(&accountID)
		if errors.Is(err, sql.ErrNoRows) {
			return invalidToken()
		}
		if err != nil {
			return err
		}
		account, err := s.Accounts.Active(ctx, tx, accountID)
		if err != nil {
			return err
		}
		result, err = s.registerDevice(ctx, tx, account, device, ip, false)
		if err != nil {
			return err
		}
		return s.Devices.Audit.Write(ctx, tx, audit.Entry{ActorKind: "device", ActorID: device.Device.UUID,
			Action: "auth.enroll", Target: account.ID, IP: ip})
	})
	s.replyDeviceRegistration(w, r, result, err)
}

func (s *Services) renew(w http.ResponseWriter, r *http.Request) {
	if !signedEmpty(r) {
		s.reply(w, 0, nil, badRequest())
		return
	}
	actor, _ := auth.DeviceActor(r.Context())
	response, err := s.Devices.Renew(r.Context(), actor)
	s.reply(w, http.StatusOK, response, err)
}

func signedEmpty(r *http.Request) bool {
	var body wire.EmptyRequest
	return httpx.DecodeJSON(auth.RequestBody(r.Context()), &body) == nil
}

func (s *Services) rename(w http.ResponseWriter, r *http.Request) {
	var request wire.RenameDeviceRequest
	if httpx.DecodeJSON(auth.RequestBody(r.Context()), &request) != nil {
		s.reply(w, 0, nil, badRequest())
		return
	}
	actor, _ := auth.DeviceActor(r.Context())
	err := s.Devices.Rename(r.Context(), actor, r.PathValue("uuid"), request.Name)
	s.reply(w, http.StatusOK, wire.OKResponse{OK: true}, err)
}

func (s *Services) revoke(w http.ResponseWriter, r *http.Request) {
	actor, _ := auth.DeviceActor(r.Context())
	at, err := s.Devices.Revoke(r.Context(), actor, r.PathValue("uuid"))
	s.reply(w, http.StatusOK, wire.DeviceRemoveResponse{OK: true, RevokedAt: at}, err)
}

func (s *Services) enrollmentToken(w http.ResponseWriter, r *http.Request) {
	if !signedEmpty(r) {
		s.reply(w, 0, nil, badRequest())
		return
	}
	ctx := r.Context()
	actor, _ := auth.DeviceActor(ctx)
	var response wire.EnrollmentTokenResponse
	err := store.Transaction(ctx, s.db, func(tx *sql.Tx) error {
		if err := auth.RequireActive(ctx, tx, actor); err != nil {
			return err
		}
		var err error
		response, err = s.IssueEnrollment(ctx, tx, actor.AccountID, actor.DeviceUUID)
		return err
	})
	s.reply(w, http.StatusOK, response, err)
}

// IssueEnrollment is also called from the authenticated web flow.
func (s *Services) IssueEnrollment(ctx context.Context, tx *sql.Tx, accountID, creator string) (wire.EnrollmentTokenResponse, error) {
	token, err := auth.RandomToken()
	if err != nil {
		return wire.EnrollmentTokenResponse{}, err
	}
	digest, err := auth.TokenDigest(token)
	if err != nil {
		return wire.EnrollmentTokenResponse{}, err
	}
	settings, err := config.Read(ctx, tx)
	if err != nil {
		return wire.EnrollmentTokenResponse{}, err
	}
	link, err := wire.FormatEnrollmentLink(wire.EnrollmentLink{
		ServerURL: settings.Origin(s.options.PublicURL), Token: token, CertSHA256: s.options.CertSHA256,
	}, true)
	if err != nil {
		return wire.EnrollmentTokenResponse{}, err
	}
	now := s.ring.Clock.Now()
	if _, err := tx.ExecContext(ctx, `DELETE FROM enroll_tokens WHERE expires_at<=?`, now.Unix()); err != nil {
		return wire.EnrollmentTokenResponse{}, err
	}
	expiry := now.Add(5 * time.Minute).Unix()
	_, err = tx.ExecContext(ctx, `INSERT INTO enroll_tokens(token_hash,account_id,created_by,expires_at)
		VALUES(?,?,?,?)`, digest, accountID, creator, expiry)
	return wire.EnrollmentTokenResponse{Token: token, Link: link, ExpiresAt: expiry}, err
}

func (s *Services) webLink(w http.ResponseWriter, r *http.Request) {
	if !signedEmpty(r) {
		s.reply(w, 0, nil, badRequest())
		return
	}
	ctx := r.Context()
	actor, _ := auth.DeviceActor(ctx)
	var response wire.WebLinkResponse
	err := store.Transaction(ctx, s.db, func(tx *sql.Tx) error {
		if err := auth.RequireActive(ctx, tx, actor); err != nil {
			return err
		}
		token, err := auth.RandomToken()
		if err != nil {
			return err
		}
		digest, err := auth.TokenDigest(token)
		if err != nil {
			return err
		}
		now := s.ring.Clock.Now()
		if _, err = tx.ExecContext(ctx, `DELETE FROM web_links WHERE expires_at<=?`, now.Unix()); err != nil {
			return err
		}
		expires := now.Add(time.Minute).Unix()
		_, err = tx.ExecContext(ctx, `INSERT INTO web_links(token_hash,account_id,expires_at) VALUES(?,?,?)`,
			digest, actor.AccountID, expires)
		if err != nil {
			return err
		}
		settings, err := config.Read(ctx, tx)
		if err != nil {
			return err
		}
		response = wire.WebLinkResponse{URL: settings.Origin(s.options.PublicURL) + "/link/" + token, ExpiresAt: expires}
		return nil
	})
	s.reply(w, http.StatusOK, response, err)
}

func decodeIdentity(data []byte) (wire.DeviceRegistration, error) {
	var device wire.DeviceRegistration
	err := json.Unmarshal(data, &device)
	return device, err
}
