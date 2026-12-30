package kernel

import (
	"context"
	"net/http"

	"quietdesk/account/wire"
)

func (k *Kernel) SubmitReport(ctx context.Context, request wire.ReportRequest) (wire.ReportResponse, error) {
	if !request.Valid() {
		return wire.ReportResponse{}, ErrInvalid
	}
	active, err := k.activeSession()
	if err != nil {
		return wire.ReportResponse{}, err
	}
	k.mu.Lock()
	supported := k.state.Info.Features.Reports
	k.mu.Unlock()
	if !supported {
		return wire.ReportResponse{}, Error{string(wire.CodeNotAllowed), "当前账号服务器不支持举报"}
	}
	var result wire.ReportResponse
	if err := k.deviceRequest(ctx, active, http.MethodPost, "/reports", request, &result); err != nil {
		return wire.ReportResponse{}, err
	}
	if !wire.ValidUUID(result.ID) {
		return wire.ReportResponse{}, ErrInternal
	}
	return result, nil
}
