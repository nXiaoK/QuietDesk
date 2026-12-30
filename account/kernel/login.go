package kernel

import (
	"context"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"strings"
	"time"

	"quietdesk/account/wire"
)

type loginWork struct {
	ctx        context.Context
	generation uint64
	client     *apiClient
	identity   identity
	metadata   DeviceMetadata
	issuer     string
}

func bindContext(lifetime, caller context.Context) (context.Context, func()) {
	ctx, cancel := context.WithCancel(lifetime)
	unregister := context.AfterFunc(caller, cancel)
	if caller.Err() != nil {
		cancel()
	}
	return ctx, func() {
		unregister()
		cancel()
	}
}

func (k *Kernel) SetServer(caller context.Context, origin, fingerprint string) (ServerProbe, error) {
	var err error
	origin, valid := accountOrigin(origin, k.loopback)
	if !valid || !k.loopback && fingerprint != "" {
		return ServerProbe{}, ErrInvalid
	}
	fingerprint, err = normalizeFingerprint(fingerprint)
	if err != nil || fingerprint != "" && !strings.HasPrefix(origin, "https://") {
		return ServerProbe{}, ErrInvalid
	}
	k.mu.Lock()
	if k.closed || k.loggingOut || k.phase != LoggedOut {
		k.mu.Unlock()
		return ServerProbe{}, ErrInvalid
	}
	generation := k.generation
	work := k.work
	if origin == k.state.ServerURL && fingerprint == "" {
		fingerprint = k.state.Fingerprint
	}
	k.mu.Unlock()

	c := k.configuredClient(origin, fingerprint, 0)
	defer c.transport.CloseIdleConnections()
	ctx, cancel := bindContext(work, caller)
	defer cancel()
	info, err := c.info(ctx, k.loopback)

	k.mu.Lock()
	defer k.mu.Unlock()
	if ctx.Err() != nil || k.closed || k.loggingOut || k.generation != generation || k.phase != LoggedOut {
		return ServerProbe{}, ErrInvalid
	}
	if err != nil {
		if k.client != nil && origin == k.client.origin && fingerprint == k.client.fingerprint {
			k.client.reachable.Store(false)
			k.refreshLocked()
		}
		var candidate pinCandidate
		if k.loopback && errors.As(err, &candidate) {
			return ServerProbe{NeedsPin: true, Fingerprint: candidate.fingerprint}, nil
		}
		return ServerProbe{}, err
	}
	next := k.state
	next.ServerURL, next.Fingerprint, next.Info, next.ClockOffset = origin, fingerprint, info, c.clockOffset()
	if err := k.storeLocked(next); err != nil {
		return ServerProbe{}, err
	}
	// A capability refresh must not invalidate the login form, reset its
	// one-shot probe or interrupt a standalone assistance session.
	if k.client == nil || k.client.origin != origin || k.client.fingerprint != fingerprint {
		k.resetWorkLocked()
	}
	k.installClientLocked(c)
	k.refreshLocked()
	return ServerProbe{Name: info.Name, Registration: info.Registration}, nil
}

func (k *Kernel) ClearServer() error {
	if !k.loopback {
		return ErrInvalid
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	if k.closed || k.loggingOut || k.phase != LoggedOut {
		return ErrInvalid
	}
	next := k.state
	next.ServerURL, next.Fingerprint, next.Info, next.ClockOffset = "", "", wire.ServerInfo{}, 0
	if err := k.storeLocked(next); err != nil {
		return err
	}
	k.resetWorkLocked()
	k.installClientLocked(nil)
	k.refreshLocked()
	return nil
}

func (k *Kernel) installClientLocked(client *apiClient) {
	if k.client != nil && k.client != client {
		k.client.transport.CloseIdleConnections()
	}
	k.client = client
}

func (k *Kernel) beginLoginLocked(client *apiClient) (loginWork, error) {
	if k.closed || k.loggingOut || k.phase != LoggedOut {
		return loginWork{}, ErrInvalid
	}
	if client == nil {
		return loginWork{}, ErrNoServer
	}
	k.resetWorkLocked()
	k.phase, k.login = LoggingIn, LoginSnapshot{Stage: "working"}
	k.refreshLocked()
	issuer := ""
	if k.state.ServerURL == client.origin {
		issuer = k.state.Info.ServerID
	}
	return loginWork{ctx: k.work, generation: k.generation, client: client, identity: k.state.Identity,
		metadata: k.metadata, issuer: issuer}, nil
}

func (k *Kernel) LoginPassword(input PasswordLogin) error {
	if strings.TrimSpace(input.Username) == "" || input.Password == "" ||
		len(input.Username) > 254 || len(input.Password) > 512 || len(input.TOTP) > 32 {
		return ErrInvalid
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	work, err := k.beginLoginLocked(k.client)
	if err != nil {
		return err
	}
	k.startLocked(func() {
		err := k.password(work, input)
		if err != nil {
			k.loginFailed(work, err)
		}
	})
	return nil
}

func (k *Kernel) password(work loginWork, input PasswordLogin) error {
	info, err := k.loginInfo(work, work.ctx)
	if err != nil {
		return err
	}
	var response wire.LoginResponse
	var proof *wire.POWSolution
	triedProof, rotated := false, false
	for {
		request := wire.LoginRequest{Username: input.Username, Password: input.Password,
			TOTP: input.TOTP, POW: proof, Device: work.identity.register(work.metadata)}
		proof = nil
		status, err := work.client.request(work.ctx, http.MethodPost, "/auth/login", request, &work.identity, &response)
		if err == nil {
			return k.registrationComplete(work, info, status, response)
		}
		switch serviceCode(err) {
		case wire.CodePOWRequired:
			var failure *serviceError
			if triedProof || !errors.As(err, &failure) || failure.reply.Challenge == nil {
				return err
			}
			triedProof = true
			solution, solveErr := solve(work.ctx, work.client, *failure.reply.Challenge)
			if solveErr != nil {
				return solveErr
			}
			proof = &solution
		case wire.CodeDeviceConflict:
			if rotated {
				return err
			}
			rotated = true
			triedProof = false
			if err := k.rotateIdentity(&work); err != nil {
				return err
			}
		default:
			return loginFactorError(info, err)
		}
	}
}

func (k *Kernel) LoginLink(raw string) error {
	link, err := wire.ParseEnrollmentLink(strings.TrimSpace(raw), k.loopback)
	if err != nil || !validEnrollment(link, k.loopback) {
		return ErrInvalid
	}
	link.ServerURL, _ = accountOrigin(link.ServerURL, k.loopback)
	k.mu.Lock()
	defer k.mu.Unlock()
	client := k.client
	if client != nil && client.origin == link.ServerURL && client.fingerprint != "" {
		if link.CertSHA256 != "" && link.CertSHA256 != client.fingerprint {
			return Error{"network", "登录链接与已固定的服务器证书不符"}
		}
	} else if client == nil || client.origin != link.ServerURL || client.fingerprint != link.CertSHA256 {
		client = k.configuredClient(link.ServerURL, link.CertSHA256, 0)
	}
	work, err := k.beginLoginLocked(client)
	if err != nil {
		return err
	}
	k.startLocked(func() {
		err := k.enroll(work, link.Token)
		if err != nil {
			k.loginFailed(work, err)
			if client != k.currentClient() {
				client.transport.CloseIdleConnections()
			}
		}
	})
	return nil
}

func (k *Kernel) currentClient() *apiClient {
	k.mu.Lock()
	defer k.mu.Unlock()
	return k.client
}

func (k *Kernel) enroll(work loginWork, token string) error {
	info, err := k.loginInfo(work, work.ctx)
	if err != nil {
		return err
	}
	for attempt := range 2 {
		var response wire.LoginResponse
		request := wire.EnrollRequest{Token: token, Device: work.identity.register(work.metadata)}
		status, err := work.client.request(work.ctx, http.MethodPost, "/auth/enroll", request, &work.identity, &response)
		if err == nil {
			return k.registrationComplete(work, info, status, response)
		}
		if attempt != 0 || serviceCode(err) != wire.CodeDeviceConflict {
			return loginFactorError(info, err)
		}
		if err := k.rotateIdentity(&work); err != nil {
			return err
		}
	}
	return ErrInternal
}

func (k *Kernel) LoginDeviceCode(caller context.Context) (DeviceCode, error) {
	k.mu.Lock()
	work, err := k.beginLoginLocked(k.client)
	k.mu.Unlock()
	if err != nil {
		return DeviceCode{}, err
	}
	ctx, cancel := bindContext(work.ctx, caller)
	defer cancel()
	info, err := k.loginInfo(work, ctx)
	if err != nil {
		k.loginFailed(work, err)
		return DeviceCode{}, err
	}
	code, err := issueDeviceCode(ctx, work)
	if err != nil {
		k.loginFailed(work, err)
		return DeviceCode{}, err
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	if !k.workIsCurrentLocked(work) {
		return DeviceCode{}, context.Canceled
	}
	if ctx.Err() != nil {
		k.resetWorkLocked()
		k.phase, k.login = LoggedOut, LoginSnapshot{Stage: "idle"}
		k.refreshLocked()
		return DeviceCode{}, ctx.Err()
	}
	k.showDeviceCodeLocked(code)
	k.startLocked(func() {
		if err := k.pollDeviceCode(work, info, code); err != nil {
			k.loginFailed(work, err)
		}
	})
	return DeviceCode{UserCode: code.UserCode, ExpiresAt: code.ExpiresAt}, nil
}

func solve(ctx context.Context, client *apiClient, challenge wire.POWChallenge) (wire.POWSolution, error) {
	remaining := time.Unix(challenge.ExpiresAt, 0).Sub(client.now())
	if remaining <= 0 || remaining > wire.POWLifetime+5*time.Second {
		return wire.POWSolution{}, Error{"expired", "安全验证已失效，请重试"}
	}
	ctx, cancel := context.WithTimeout(ctx, remaining)
	defer cancel()
	return challenge.Solve(ctx)
}

func issueDeviceCode(ctx context.Context, work loginWork) (wire.DeviceCodeResponse, error) {
	var challenge wire.POWChallenge
	_, err := work.client.request(ctx, http.MethodPost, "/pow/challenge", wire.POWChallengeRequest{Purpose: wire.POWDeviceCode}, nil, &challenge)
	if err != nil {
		return wire.DeviceCodeResponse{}, err
	}
	proof, err := solve(ctx, work.client, challenge)
	if err != nil {
		return wire.DeviceCodeResponse{}, err
	}
	var code wire.DeviceCodeResponse
	_, err = work.client.request(ctx, http.MethodPost, "/auth/device-code",
		wire.DeviceCodeRequest{Device: work.identity.register(work.metadata), POW: &proof}, &work.identity, &code)
	if err != nil {
		return wire.DeviceCodeResponse{}, err
	}
	token, tokenErr := wire.DecodeB64U(code.PollToken)
	defer clear(token)
	_, codeErr := wire.NormalizeDeviceCode(code.UserCode)
	if tokenErr != nil || len(token) != 32 || codeErr != nil || code.Interval < 1 || code.Interval > 60 ||
		code.ExpiresAt <= work.client.now().Unix() || code.ExpiresAt > work.client.now().Add(10*time.Minute+5*time.Second).Unix() {
		return wire.DeviceCodeResponse{}, ErrInternal
	}
	return code, nil
}

func (k *Kernel) showDeviceCodeLocked(code wire.DeviceCodeResponse) {
	k.login = LoginSnapshot{Stage: "deviceCode", UserCode: code.UserCode, ExpiresAt: code.ExpiresAt}
	k.refreshLocked()
}

func (k *Kernel) pollDeviceCode(work loginWork, info wire.ServerInfo, code wire.DeviceCodeResponse) error {
	delay := time.Duration(code.Interval) * time.Second
	rotated := false
	expired := Error{"expired", "设备码已失效"}
	for {
		remaining := time.Unix(code.ExpiresAt, 0).Sub(work.client.now())
		if remaining <= 0 {
			return expired
		}
		if !k.sleep(work.ctx, min(delay, remaining)) {
			return work.ctx.Err()
		}
		if err := k.waitForForegroundPoll(work, code.ExpiresAt, expired); err != nil {
			return err
		}
		var response json.RawMessage
		status, err := work.client.request(work.ctx, http.MethodPost, "/auth/device-code/poll",
			wire.DeviceCodePollRequest{PollToken: code.PollToken}, &work.identity, &response)
		if err == nil && status == http.StatusAccepted {
			var pending wire.DeviceCodePendingResponse
			if json.Unmarshal(response, &pending) != nil || pending.Status != "pending" {
				return ErrInternal
			}
			delay = time.Duration(code.Interval) * time.Second
			continue
		}
		if err == nil {
			var registered wire.LoginResponse
			if status != http.StatusOK || json.Unmarshal(response, &registered) != nil {
				return ErrInternal
			}
			return k.loginComplete(work, info, registered)
		}
		if serviceCode(err) == wire.CodeDeviceConflict && !rotated {
			rotated = true
			if err := k.rotateIdentity(&work); err != nil {
				return err
			}
			code, err = issueDeviceCode(work.ctx, work)
			if err != nil {
				return err
			}
			k.mu.Lock()
			if !k.workIsCurrentLocked(work) {
				k.mu.Unlock()
				return context.Canceled
			}
			k.showDeviceCodeLocked(code)
			k.mu.Unlock()
			delay = time.Duration(code.Interval) * time.Second
			continue
		}
		switch PublicError(err).Code {
		case "network", string(wire.CodeUnavailable):
			delay = min(delay*2, 30*time.Second)
		case string(wire.CodeRateLimited):
			var service *serviceError
			if errors.As(err, &service) {
				delay = max(delay, time.Duration(service.reply.Error.RetryAfter)*time.Second)
			}
		default:
			return loginFactorError(info, err)
		}
	}
}

func (k *Kernel) waitForForegroundPoll(work loginWork, expires int64, expired Error) error {
	for {
		remaining := time.Unix(expires, 0).Sub(work.client.now())
		if remaining <= 0 {
			return expired
		}
		k.mu.Lock()
		if !k.workIsCurrentLocked(work) {
			k.mu.Unlock()
			return context.Canceled
		}
		allowed := k.maintenanceAllowed()
		changed := k.changed
		k.mu.Unlock()
		if allowed {
			return nil
		}
		select {
		case <-work.ctx.Done():
			return work.ctx.Err()
		case <-changed:
		case <-k.clock.After(remaining):
		}
	}
}

func (k *Kernel) loginInfo(work loginWork, ctx context.Context) (wire.ServerInfo, error) {
	info, err := work.client.info(ctx, k.loopback)
	if err != nil {
		var pin pinCandidate
		if errors.As(err, &pin) {
			return wire.ServerInfo{}, Error{"network", "请先核对并固定服务器证书"}
		}
		return wire.ServerInfo{}, err
	}
	if work.issuer != "" && work.issuer != info.ServerID {
		return wire.ServerInfo{}, Error{"network", "账号服务器身份已改变，请重新核对配置"}
	}
	return info, nil
}

func (k *Kernel) workIsCurrentLocked(work loginWork) bool {
	return !k.closed && work.ctx.Err() == nil && k.generation == work.generation
}

func (k *Kernel) rotateIdentity(work *loginWork) error {
	id, err := newIdentity(k.random)
	if err != nil {
		return err
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	if !k.workIsCurrentLocked(*work) {
		return context.Canceled
	}
	next := k.state
	next.Identity = id
	if err := k.storeLocked(next); err != nil {
		return err
	}
	work.identity = id
	return nil
}

func validateOwnCertificate(client *apiClient, info wire.ServerInfo, accountID string, dev wire.DeviceSummary,
	id identity, certificate string, expiry int64) (wire.Certificate, error) {
	keys, err := signingKeys(info.CertKeys)
	if err != nil {
		return wire.Certificate{}, err
	}
	claims, err := wire.VerifyCertificate(certificate, keys, info.ServerID, client.now())
	if err != nil || claims.ExpiresAt <= client.now().Unix() ||
		claims.ExpiresAt-claims.IssuedAt > int64(maximumCertificateLifetime.Seconds()) {
		return wire.Certificate{}, ErrInternal
	}
	registered := id.register(DeviceMetadata{})
	if subtle.ConstantTimeCompare([]byte(claims.SignPub), []byte(registered.SignPub)) != 1 ||
		claims.AccountID != accountID || claims.DeviceUUID != id.UUID || claims.NID != dev.NID ||
		claims.ExpiresAt != expiry || dev.Name != "" && claims.Name != dev.Name {
		return wire.Certificate{}, ErrInternal
	}
	return claims, nil
}

func (k *Kernel) loginComplete(work loginWork, info wire.ServerInfo, response wire.LoginResponse) error {
	if !wire.ValidUUID(response.Account.ID) || response.Account.Username == "" || !wire.ValidDeviceName(response.Account.DisplayName) ||
		response.Device.UUID != work.identity.UUID || !wire.ValidNID(response.Device.NID) ||
		response.ServerTime <= 0 || !wire.ValidDeviceName(response.Device.Name) {
		return ErrInternal
	}
	work.client.updateTime(time.Unix(response.ServerTime, 0))
	claims, err := validateOwnCertificate(work.client, info, response.Account.ID, response.Device, work.identity, response.Cert, response.CertExp)
	if err != nil {
		latest, refreshErr := k.loginInfo(work, work.ctx)
		if refreshErr != nil || latest.ServerID != info.ServerID {
			return err
		}
		info = latest
		claims, err = validateOwnCertificate(work.client, info, response.Account.ID, response.Device, work.identity, response.Cert, response.CertExp)
		if err != nil {
			return err
		}
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	if !k.workIsCurrentLocked(work) {
		return context.Canceled
	}
	next := k.state.signedOut()
	next.Notices = k.state.Notices
	next.ServerURL, next.Fingerprint, next.Info, next.ClockOffset = work.client.origin, work.client.fingerprint, info, work.client.clockOffset()
	next.Account, next.Device, next.Certificate = &response.Account, response.Device, response.Cert
	next.CertIssuedAt, next.CertExp = claims.IssuedAt, claims.ExpiresAt
	if err := k.applyIDPolicyLocked(&next, work.client.now().Unix()); err != nil {
		return err
	}
	if absDuration(next.ClockOffset) >= wire.RequestClockTolerance {
		k.addNoticeLocked(&next, "clock", "设备与服务器时间不同步，已校正账号连接时间", work.client.now().Unix())
	}
	if err := k.storeLocked(next); err != nil {
		return err
	}
	k.installClientLocked(work.client)
	k.phase, k.login = LoggedIn, LoginSnapshot{Stage: "idle"}
	k.refreshLocked()
	k.restartMaintenanceLocked()
	return nil
}

func absDuration(value time.Duration) time.Duration {
	if value < 0 {
		return -value
	}
	return value
}

func (k *Kernel) loginFailed(work loginWork, err error) {
	k.mu.Lock()
	defer k.mu.Unlock()
	if k.workIsCurrentLocked(work) && k.phase == LoggingIn {
		public := PublicError(err)
		k.phase, k.login = LoggedOut, LoginSnapshot{Stage: "failed", Error: &public}
		var setup loginSetupRequired
		if errors.As(err, &setup) {
			k.login.Error = &setup.public
			k.login.WebURL = setup.webURL
		}
		k.refreshLocked()
	}
}

func (k *Kernel) CancelLogin() error {
	k.mu.Lock()
	defer k.mu.Unlock()
	if k.closed {
		return ErrInternal
	}
	if k.phase == LoggingIn {
		k.resetWorkLocked()
		k.phase, k.login = LoggedOut, LoginSnapshot{Stage: "idle"}
		k.refreshLocked()
	}
	return nil
}

func (k *Kernel) Logout(caller context.Context) error {
	k.mu.Lock()
	if k.closed {
		k.mu.Unlock()
		return ErrInternal
	}
	if k.loggingOut {
		k.mu.Unlock()
		return ErrInvalid
	}
	k.loggingOut = true
	k.workers.Add(1)
	defer k.workers.Done()
	c, id, formerlySignedIn := k.client, k.state.Identity, k.state.Account != nil
	k.resetWorkLocked()
	k.notifyLocked()
	k.mu.Unlock()
	if formerlySignedIn && c != nil {
		bound, unbind := bindContext(k.ctx, caller)
		ctx, cancel := context.WithTimeout(bound, 2*time.Second)
		_, _ = c.request(ctx, http.MethodDelete, "/devices/"+id.UUID, nil, &id, nil)
		cancel()
		unbind()
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	k.loggingOut = false
	return k.cleanupLocked(false)
}

func newNotice(kind, text string, at int64, sequence uint64) Notice {
	return Notice{ID: fmt.Sprintf("%s-%d-%d", kind, at, sequence), Type: kind, Text: text, At: at}
}
