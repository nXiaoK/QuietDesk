package kernel

import (
	"context"
	"net/http"

	"quietdesk/account/wire"
)

func (k *Kernel) SessionNotes(ctx context.Context, server, account, device string, request wire.SessionNotesRequest) (wire.SessionNotesResponse, error) {
	return k.SessionNotesAtEpoch(ctx, server, account, device, nil, request)
}

// SessionNotesAtEpoch rejects queued work from an earlier login before contacting the server.
func (k *Kernel) SessionNotesAtEpoch(ctx context.Context, server, account, device string, epoch *uint64, request wire.SessionNotesRequest) (reply wire.SessionNotesResponse, err error) {
	k.mu.Lock()
	active, err := k.activeSessionLocked()
	supported := k.state.Info.Features.SessionNotes
	k.mu.Unlock()
	if err != nil {
		return reply, err
	}
	if epoch != nil && *epoch != active.generation {
		return reply, ErrNotLogged
	}
	if !supported || server != active.client.origin || account != active.accountID || device != active.identity.UUID {
		return reply, ErrInvalid
	}
	err = k.deviceRequest(ctx, active, http.MethodPost, wire.SessionNotesPath, request, &reply)
	return reply, err
}
