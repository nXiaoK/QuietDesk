package bridge

import (
	"context"

	"quietdesk/account/kernel"
	"quietdesk/account/wire"
)

type assistGuestHandle struct {
	Handle uint64 `json:"handle"`
}

func (b *Bridge) dispatchAssist(ctx context.Context, k *kernel.Kernel, request Request) (any, error) {
	switch request.Op {
	case "assist.invitation.new":
		if err := read(request.Params, &struct{}{}); err != nil {
			return nil, err
		}
		return kernel.NewAssistInvitation()
	case "assist.device.request":
		var params wire.AssistRequest
		if err := read(request.Params, &params); err != nil {
			return nil, err
		}
		return k.AssistDevice(ctx, params)
	case "assist.guest.open":
		if err := read(request.Params, &struct{}{}); err != nil {
			return nil, err
		}
		return b.openAssistGuest(k)
	case "assist.guest.request":
		var params struct {
			assistGuestHandle
			Request wire.AssistRequest `json:"request"`
		}
		if err := read(request.Params, &params); err != nil {
			return nil, err
		}
		guest, err := b.getAssistGuest(params.Handle, false)
		if err != nil {
			return nil, err
		}
		return guest.Request(ctx, params.Request)
	case "assist.guest.close":
		var params assistGuestHandle
		if err := read(request.Params, &params); err != nil {
			return nil, err
		}
		guest, err := b.getAssistGuest(params.Handle, true)
		if err != nil {
			return nil, err
		}
		guest.Close()
		return ok{true}, nil
	default:
		return nil, kernel.ErrInvalid
	}
}

func (b *Bridge) openAssistGuest(k *kernel.Kernel) (assistGuestHandle, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.closed || b.assistGuest != nil {
		return assistGuestHandle{}, kernel.ErrInvalid
	}
	guest, err := k.NewAssistGuest()
	if err != nil {
		return assistGuestHandle{}, err
	}
	b.assistGuest = guest
	b.assistHandle++
	return assistGuestHandle{Handle: b.assistHandle}, nil
}

func (b *Bridge) getAssistGuest(handle uint64, closeGuest bool) (*kernel.AssistGuest, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.assistGuest == nil || b.assistHandle != handle {
		return nil, kernel.ErrNotFound
	}
	guest := b.assistGuest
	if closeGuest {
		b.assistGuest = nil
	}
	return guest, nil
}
