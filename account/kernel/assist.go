package kernel

import (
	"context"
	"crypto/rand"
	"errors"
	"net/http"
	"sync"
	"time"

	"quietdesk/account/wire"
)

// NewAssistInvitation generates the create request once so callers can retry it unchanged.
func NewAssistInvitation() (wire.AssistRequest, error) {
	code, err := wire.GenerateSecret(wire.SecretAssist)
	if err != nil {
		return wire.AssistRequest{}, err
	}
	var id [16]byte
	if _, err := rand.Read(id[:]); err != nil {
		return wire.AssistRequest{}, err
	}
	return wire.AssistRequest{Action: wire.AssistCreate, Invite: "s_" + wire.EncodeB64U(id[:]), Code: code}, nil
}

// A claim resolves a code to its first invitation. All later replies must
// match the request before a route opens or the helper updates its close target.
func checkAssistInvite(req wire.AssistRequest, invite string) error {
	if !wire.ValidSessionID(invite) || (req.Action != wire.AssistClaim && invite != req.Invite) {
		return Error{Code: "assist_scope_unavailable", Message: "协助邀请已更换，请重新发起协助"}
	}
	return nil
}

func (k *Kernel) AssistDevice(ctx context.Context, req wire.AssistRequest) (reply wire.AssistStatusResponse, err error) {
	active, err := k.activeSession()
	if err != nil {
		return reply, err
	}
	k.mu.Lock()
	req.Exchange = (req.Action == wire.AssistCreate || req.Action == wire.AssistClaim) && k.state.Info.Features.ExchangeRelay && !k.requireOutboundProxy
	k.mu.Unlock()
	if req.Action == wire.AssistClose {
		k.stopAssistCircuit(active, req.Invite)
	}
	sent := time.Now()
	if err := k.deviceRequest(ctx, active, http.MethodPost, wire.AssistDevicePath, req, &reply); err != nil {
		return wire.AssistStatusResponse{}, err
	}
	if err := checkAssistInvite(req, reply.Invite); err != nil {
		return wire.AssistStatusResponse{}, err
	}
	if err = k.applyAssistRoute(ctx, active, req, &reply, sent); err != nil {
		return wire.AssistStatusResponse{}, err
	}
	if reply.State == wire.AssistApproved || reply.State == wire.AssistActive {
		reply.Consumption = k.assistConsumption(active, reply.Invite)
	}
	return reply, nil
}

// AssistGuest keeps the host credential in memory for the lifetime of one invitation.
type AssistGuest struct {
	client *apiClient
	ctx    context.Context
	cancel context.CancelFunc
	mu     sync.Mutex
	token  string
}

func (k *Kernel) NewAssistGuest() (*AssistGuest, error) {
	k.mu.Lock()
	defer k.mu.Unlock()
	if k.closed {
		return nil, ErrInternal
	}
	if k.client == nil {
		return nil, ErrNoServer
	}
	return newAssistGuest(k.work, k.client)
}

// OpenPortableAssistGuest opens a single invitation without initializing account storage or device identity.
func OpenPortableAssistGuest(ctx context.Context, origin string, allowLoopback bool) (*AssistGuest, error) {
	if origin == "" && !allowLoopback {
		origin = OfficialOrigin
	}
	origin, ok := accountOrigin(origin, allowLoopback)
	if !ok {
		return nil, ErrInvalid
	}
	client := newAPIClient(origin, "", nil, realClock{}, rand.Reader, 0)
	info, err := client.info(ctx, allowLoopback)
	if err != nil {
		return nil, err
	}
	if !info.Features.TemporaryAssist {
		return nil, Error{Code: "not_available", Message: "此账号服务器未开启临时协助"}
	}
	return newAssistGuest(context.Background(), client)
}

func newAssistGuest(parent context.Context, client *apiClient) (*AssistGuest, error) {
	token, err := wire.GenerateEnrollmentToken()
	if err != nil {
		return nil, err
	}
	ctx, cancel := context.WithCancel(parent)
	return &AssistGuest{client: client, ctx: ctx, cancel: cancel, token: token}, nil
}

func (g *AssistGuest) Request(caller context.Context, req wire.AssistRequest) (reply wire.AssistStatusResponse, err error) {
	g.mu.Lock()
	req.GuestToken = g.token
	g.mu.Unlock()
	ctx, cancel := bindContext(g.ctx, caller)
	defer cancel()
	if _, err := g.client.request(ctx, http.MethodPost, wire.AssistGuestPath, req, nil, &reply); err != nil {
		return wire.AssistStatusResponse{}, err
	}
	if err := checkAssistInvite(req, reply.Invite); err != nil {
		return wire.AssistStatusResponse{}, err
	}
	reply.Consumption = nil
	if reply.Handoff != nil {
		reply.Handoff.LocalPort = 0
		reply.Handoff.Owned = false
		reply.Handoff.Exchange = nil
	}
	return reply, nil
}

func (g *AssistGuest) Close() {
	g.cancel()
	g.mu.Lock()
	g.token = ""
	g.mu.Unlock()
}

// AssistRetryAfter returns the service's throttling interval for portable frontends.
func AssistRetryAfter(err error) int {
	var service *serviceError
	if errors.As(err, &service) {
		return service.reply.Error.RetryAfter
	}
	return 0
}
