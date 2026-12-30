package kernel

import (
	"context"
	"net/http"
	"quietdesk/account/enrollment"
	"quietdesk/account/wire"
)

func (k *Kernel) EnrollRelay(ctx context.Context, req wire.RelayEnrollmentRequest) (enrollment.Commands, error) {
	s, err := k.activeSession()
	if err != nil {
		return enrollment.Commands{}, err
	}
	addr, err := wire.NormalizeRelayAddress(req.Address)
	if err != nil || !wire.ValidRelayConfigName(req.Name) || !wire.ValidServerURL(s.client.origin, false) {
		return enrollment.Commands{}, ErrInvalid
	}
	req.Address = addr
	var ticket wire.RelayEnrollmentTicket
	if err = k.deviceRequest(ctx, s, http.MethodPost, "/relay/enroll", req, &ticket); err != nil {
		return enrollment.Commands{}, err
	}
	commands, err := enrollment.Build(s.client.origin, addr, ticket, s.client.now().Unix())
	if err != nil {
		return enrollment.Commands{}, ErrInvalid
	}
	return commands, nil
}
