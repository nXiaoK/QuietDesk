package kernel

import (
	"context"
	"net/http"

	"quietdesk/account/wire"
)

func (k *Kernel) addressBookSession() (session, wire.AddressBookScope, error) {
	k.mu.Lock()
	defer k.mu.Unlock()
	active, err := k.activeSessionLocked()
	if err != nil {
		return session{}, wire.AddressBookScope{}, err
	}
	if !k.state.Info.Features.AddressBook {
		return session{}, wire.AddressBookScope{}, Error{"address_book_unsupported", "账号服务器不支持个人地址簿"}
	}
	scope := wire.AddressBookScope{ServerID: k.state.Info.ServerID, AccountID: active.accountID}
	return active, scope, nil
}

func (k *Kernel) AddressBookScope() (wire.AddressBookScope, error) {
	_, scope, err := k.addressBookSession()
	return scope, err
}

func (k *Kernel) PullAddressBook(ctx context.Context, req wire.AddressBookPullRequest) (wire.AddressBookPage, error) {
	return addressBookRequest[wire.AddressBookPage](ctx, k, req.Scope, wire.AddressBookPullPath, req)
}

func (k *Kernel) WriteAddressBook(ctx context.Context, req wire.AddressBookWriteRequest) (wire.AddressBookWriteReply, error) {
	return addressBookRequest[wire.AddressBookWriteReply](ctx, k, req.Scope, wire.AddressBookWritePath, req)
}

func addressBookRequest[Reply any](ctx context.Context, k *Kernel, scope wire.AddressBookScope, path string, req any) (Reply, error) {
	var reply Reply
	active, current, err := k.addressBookSession()
	if err != nil {
		return reply, err
	}
	if scope != current {
		return reply, ErrInvalid
	}
	var received Reply
	if err := k.deviceRequest(ctx, active, http.MethodPost, path, req, &received); err != nil {
		return reply, err
	}
	return received, nil
}
