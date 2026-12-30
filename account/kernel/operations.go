package kernel

import (
	"context"
	"net/http"
	"net/url"
	"strings"
	"time"

	"quietdesk/account/wire"
)

// LoginScope binds a queued UI action to the login that displayed its controls.
// It is local bridge metadata and must never be sent to the service.
type LoginScope struct {
	Server  string  `json:"server"`
	Account string  `json:"account"`
	Device  string  `json:"device"`
	Epoch   *uint64 `json:"directoryEpoch"`
}

func (k *Kernel) scopedSessionLocked(scope *LoginScope) (session, error) {
	s, err := k.activeSessionLocked()
	if err != nil || scope == nil {
		return s, err
	}
	if scope.Epoch == nil || *scope.Epoch != s.generation || scope.Server != s.client.origin || scope.Account != s.accountID || scope.Device != s.identity.UUID {
		return session{}, ErrNotLogged
	}
	return s, nil
}

func (k *Kernel) activeSession() (session, error) {
	k.mu.Lock()
	defer k.mu.Unlock()
	return k.activeSessionLocked()
}

func (k *Kernel) activeSessionLocked() (session, error) {
	if k.closed {
		return session{}, ErrInternal
	}
	if k.loggingOut || k.phase != LoggedIn || k.state.Account == nil {
		if k.phase == Suspended {
			return session{}, Error{string(wire.CodeAccountDisabled), "账号已停用"}
		}
		return session{}, ErrNotLogged
	}
	return k.sessionLocked(k.work), nil
}

func (k *Kernel) deviceRequest(caller context.Context, active session, method, path string, body, output any) error {
	ctx, cancel := bindContext(active.ctx, caller)
	defer cancel()
	_, err := active.client.request(ctx, method, path, body, &active.identity, output)
	if err != nil {
		k.handleSessionError(active, err)
		return err
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	if !k.sessionCurrentLocked(active) || ctx.Err() != nil || k.loggingOut || k.phase != LoggedIn {
		return context.Canceled
	}
	return nil
}

func (k *Kernel) RenameDevice(ctx context.Context, uuid, name string) error {
	if !wire.ValidDeviceUUID(uuid) || !wire.ValidDeviceName(name) {
		return ErrInvalid
	}
	active, err := k.activeSession()
	if err != nil {
		return err
	}
	var reply wire.OKResponse
	err = k.deviceRequest(ctx, active, http.MethodPatch, "/devices/"+uuid, wire.RenameDeviceRequest{Name: name}, &reply)
	if err != nil {
		return err
	}
	if !reply.OK {
		return ErrInternal
	}
	return nil
}

func (k *Kernel) RemoveDevice(ctx context.Context, uuid string) error {
	if !wire.ValidDeviceUUID(uuid) {
		return ErrInvalid
	}
	active, err := k.activeSession()
	if err != nil {
		return err
	}
	if uuid == active.identity.UUID {
		return ErrInvalid
	}
	var reply wire.DeviceRemoveResponse
	err = k.deviceRequest(ctx, active, http.MethodDelete, "/devices/"+uuid, nil, &reply)
	if err != nil {
		return err
	}
	if !reply.OK || !validRevocationTime(reply.RevokedAt, active.client.now()) {
		return ErrInternal
	}
	return k.markRevocations(active, []revocation{{device: uuid, at: reply.RevokedAt}})
}

type EnrollmentLink struct {
	Link      string `json:"link"`
	ExpiresAt int64  `json:"expiresAt"`
}

func (k *Kernel) CreateEnrollmentLink(ctx context.Context) (EnrollmentLink, error) {
	active, err := k.activeSession()
	if err != nil {
		return EnrollmentLink{}, err
	}
	var reply wire.EnrollmentTokenResponse
	err = k.deviceRequest(ctx, active, http.MethodPost, "/enroll/tokens", wire.EmptyRequest{}, &reply)
	if err != nil {
		return EnrollmentLink{}, err
	}
	link, err := wire.ParseEnrollmentLink(reply.Link, k.loopback)
	if err != nil || !validEnrollment(link, k.loopback) || link.Token != reply.Token || reply.ExpiresAt <= active.client.now().Unix() ||
		reply.ExpiresAt > active.client.now().Add(5*time.Minute+5*time.Second).Unix() {
		return EnrollmentLink{}, ErrInternal
	}
	return EnrollmentLink{Link: reply.Link, ExpiresAt: reply.ExpiresAt}, nil
}

func (k *Kernel) LookupEnrollment(ctx context.Context, raw string) (wire.DeviceCodeInfoResponse, error) {
	code, err := wire.NormalizeDeviceCode(raw)
	if err != nil {
		return wire.DeviceCodeInfoResponse{}, ErrInvalid
	}
	active, err := k.activeSession()
	if err != nil {
		return wire.DeviceCodeInfoResponse{}, err
	}
	var response wire.DeviceCodeInfoResponse
	err = k.deviceRequest(ctx, active, http.MethodGet, "/enroll/device-code/"+code, nil, &response)
	if err == nil && (!wire.ValidDeviceName(response.Device.Name) || !wire.ValidPlatform(response.Device.Platform) ||
		response.Device.CreatedAt <= 0) {
		return wire.DeviceCodeInfoResponse{}, ErrInternal
	}
	return response, err
}

func (k *Kernel) ApproveEnrollment(ctx context.Context, value string, allow bool) error {
	code, err := wire.NormalizeDeviceCode(value)
	if err != nil {
		return ErrInvalid
	}
	active, err := k.activeSession()
	if err != nil {
		return err
	}
	var response wire.OKResponse
	if err := k.deviceRequest(ctx, active, http.MethodPost, "/enroll/device-code/"+code+"/approve",
		wire.DeviceCodeApprovalRequest{Approve: allow}, &response); err != nil {
		return err
	}
	if !response.OK {
		return ErrInternal
	}
	return nil
}

func (k *Kernel) WebLink(ctx context.Context) (string, error) {
	return k.WebLinkForLogin(ctx, nil)
}

func (k *Kernel) WebLinkForLogin(ctx context.Context, scope *LoginScope) (string, error) {
	k.mu.Lock()
	active, err := k.scopedSessionLocked(scope)
	webOrigin := k.state.Info.WebURL
	k.mu.Unlock()
	if err != nil {
		return "", err
	}
	var response wire.WebLinkResponse
	if err := k.deviceRequest(ctx, active, http.MethodPost, "/web/link", wire.EmptyRequest{}, &response); err != nil {
		return "", err
	}
	token, ok := strings.CutPrefix(response.URL, webOrigin+"/link/")
	if !ok || response.ExpiresAt <= active.client.now().Unix() {
		return "", ErrInternal
	}
	parsed, err := url.Parse(response.URL)
	if err != nil || parsed.RawQuery != "" || parsed.Fragment != "" {
		return "", ErrInternal
	}
	digest, err := wire.DecodeB64U(token)
	defer clear(digest)
	if err != nil || len(digest) != 32 {
		return "", ErrInternal
	}
	return response.URL, nil
}

func (k *Kernel) ReportSession(report wire.SessionAuditRequest) error {
	if report.Traffic != nil {
		traffic := *report.Traffic
		if !traffic.Normalize() {
			return ErrInvalid
		}
		report.Traffic = &traffic
	}
	if !wire.ValidDeviceUUID(report.Peer) || (report.Role != "viewer" && report.Role != "host") || report.Mode != "account" ||
		!report.ValidRoute() || report.StartedAt <= 0 || report.EndedAt < report.StartedAt || len(report.Reason) > 128 ||
		(report.Result != "ok" && report.Result != "failed" && report.Result != "denied") {
		return ErrInvalid
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	if k.closed {
		return ErrInternal
	}
	if k.loggingOut || k.phase != LoggedIn || k.state.Account == nil {
		return ErrNotLogged
	}
	active := k.sessionLocked(k.work)
	k.startLocked(func() {
		if _, err := active.client.request(active.ctx, http.MethodPost, "/audit/sessions", report, &active.identity, nil); err != nil {
			k.handleSessionError(active, err)
		}
	})
	return nil
}
