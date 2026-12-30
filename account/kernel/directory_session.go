package kernel

import (
	"context"

	"quietdesk/account/wire"
)

// DirectorySession binds local directory actions to the current login lifetime.
func (k *Kernel) DirectorySession() (context.Context, wire.AddressBookScope, uint64, error) {
	k.mu.Lock()
	defer k.mu.Unlock()
	active, err := k.activeSessionLocked()
	if err != nil {
		return nil, wire.AddressBookScope{}, 0, err
	}
	return active.ctx, wire.AddressBookScope{ServerID: k.state.Info.ServerID, AccountID: active.accountID}, active.generation, nil
}
