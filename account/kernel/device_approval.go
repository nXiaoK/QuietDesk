package kernel

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"time"

	"quietdesk/account/wire"
)

type loginSetupRequired struct {
	public Error
	webURL string
}

func (e loginSetupRequired) Error() string { return e.public.Code }

func loginFactorError(info wire.ServerInfo, err error) error {
	if serviceCode(err) == wire.CodeTOTPSetupRequired {
		return loginSetupRequired{
			public: Error{string(wire.CodeTOTPSetupRequired), "请先在网页个人中心开启两步验证，然后重新登录"},
			webURL: info.WebURL + "/login",
		}
	}
	return err
}

func (k *Kernel) registrationComplete(work loginWork, info wire.ServerInfo, status int, response wire.LoginResponse) error {
	switch {
	case status == http.StatusOK && response.Approval == nil:
		return k.loginComplete(work, info, response)
	case status == http.StatusAccepted && response.Approval != nil && response.Cert == "":
		return k.pollDeviceApproval(work, info, *response.Approval)
	default:
		return ErrInternal
	}
}

func (k *Kernel) pollDeviceApproval(work loginWork, info wire.ServerInfo, approval wire.DeviceApprovalChallenge) error {
	now := work.client.now()
	if !wire.ValidDeviceApprovalID(approval.PollToken) || approval.Interval < 1 || approval.Interval > 60 ||
		approval.ExpiresAt <= now.Unix() || approval.ExpiresAt > now.Add(15*time.Minute+5*time.Second).Unix() {
		return ErrInternal
	}
	k.mu.Lock()
	if !k.workIsCurrentLocked(work) {
		k.mu.Unlock()
		return context.Canceled
	}
	k.login = LoginSnapshot{Stage: "waitingApproval", ExpiresAt: approval.ExpiresAt, Message: "等待已登录设备或网页批准"}
	k.refreshLocked()
	k.mu.Unlock()

	interval := time.Duration(approval.Interval) * time.Second
	delay := interval
	expired := Error{string(wire.CodeExpired), "设备批准请求已过期，请重新登录"}
	for {
		remaining := time.Unix(approval.ExpiresAt, 0).Sub(work.client.now())
		if remaining <= 0 {
			return expired
		}
		if !k.sleep(work.ctx, min(delay, remaining)) {
			return work.ctx.Err()
		}
		if err := k.waitForForegroundPoll(work, approval.ExpiresAt, expired); err != nil {
			return err
		}
		var response json.RawMessage
		status, err := work.client.request(work.ctx, http.MethodPost, "/auth/device-approval/poll",
			wire.DeviceApprovalPollRequest{PollToken: approval.PollToken}, &work.identity, &response)
		if err == nil {
			switch status {
			case http.StatusAccepted:
				var pending wire.DeviceApprovalPending
				if json.Unmarshal(response, &pending) != nil || pending.Status != "pending" || pending.Approval != nil {
					return ErrInternal
				}
				delay = interval
				continue
			case http.StatusOK:
				var registered wire.LoginResponse
				if json.Unmarshal(response, &registered) != nil || registered.Approval != nil {
					return ErrInternal
				}
				return k.loginComplete(work, info, registered)
			default:
				return ErrInternal
			}
		}
		switch PublicError(err).Code {
		case "network", string(wire.CodeUnavailable):
			delay = min(delay*2, 30*time.Second)
		case string(wire.CodeRateLimited):
			var service *serviceError
			if errors.As(err, &service) {
				delay = max(delay, time.Duration(service.reply.Error.RetryAfter)*time.Second)
			}
		case string(wire.CodeExpired):
			return expired
		case string(wire.CodeDenied):
			return Error{string(wire.CodeDenied), "设备登录请求已被拒绝"}
		default:
			return loginFactorError(info, err)
		}
	}
}

func (k *Kernel) DeviceApprovals(ctx context.Context) (wire.DeviceApprovalsResponse, error) {
	active, err := k.activeSession()
	if err != nil {
		return wire.DeviceApprovalsResponse{}, err
	}
	var response wire.DeviceApprovalsResponse
	err = k.deviceRequest(ctx, active, http.MethodGet, "/enroll/approvals?"+wire.LinuxDevicesQuery+"=1", nil, &response)
	if err != nil {
		return response, err
	}
	if response.Approvals == nil {
		return response, ErrInternal
	}
	for _, approval := range response.Approvals {
		if !approval.Valid() {
			return wire.DeviceApprovalsResponse{}, ErrInternal
		}
	}
	return response, nil
}

func (k *Kernel) DecideDeviceApproval(ctx context.Context, id string, approve bool) error {
	if !wire.ValidDeviceApprovalID(id) {
		return ErrInvalid
	}
	active, err := k.activeSession()
	if err != nil {
		return err
	}
	var response wire.OKResponse
	if err := k.deviceRequest(ctx, active, http.MethodPost, "/enroll/approvals/"+id,
		wire.DeviceApprovalDecision{Approve: approve}, &response); err != nil {
		return err
	}
	if !response.OK {
		return ErrInternal
	}
	return nil
}
