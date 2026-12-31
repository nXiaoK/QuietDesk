package kernel

import (
	"net/http"
	"slices"
	"time"

	"quietdesk/account/wire"
)

// relayConfigs and platformRelays are only published for the current authenticated maintenance run.
func (k *Kernel) signalRelayRefreshLocked(active session) {
	k.relayRefreshEpoch++
	if !k.state.Info.Features.RelayConfigs {
		if len(k.relayConfigs) != 0 {
			k.relayConfigs = nil
			k.refreshLocked()
		}
	} else {
		select {
		case active.relayWake <- struct{}{}:
		default:
		}
	}
	if !k.state.Info.Features.PlatformRelayList {
		if len(k.platformRelays) != 0 {
			k.platformRelays = nil
			k.refreshLocked()
		}
	} else if active.platformRelayWake != nil {
		select {
		case active.platformRelayWake <- struct{}{}:
		default:
		}
	}
}

func (k *Kernel) watchRelayConfigs(active session) {
	var retry <-chan time.Time
	delay := time.Second
	for {
		select {
		case <-active.ctx.Done():
			return
		case <-active.relayWake:
		case <-retry:
		}
		k.mu.Lock()
		if !k.sessionCurrentLocked(active) {
			k.mu.Unlock()
			return
		}
		supported, epoch := k.state.Info.Features.RelayConfigs, k.relayRefreshEpoch
		select {
		case <-active.relayWake:
		default:
		}
		k.mu.Unlock()

		retry = nil
		if !supported {
			delay = time.Second
			continue
		}
		var response wire.RelayConfigsResponse
		status, err := active.client.request(active.ctx, http.MethodGet, "/relay-configs", nil, &active.identity, &response)
		if err == nil && !response.Valid() {
			err = ErrInternal
		}
		// A downgraded server can lose the route before the next /server/info refresh.
		if status == http.StatusNotFound {
			response.Nodes, err = nil, nil
		}
		if err != nil {
			// A denied refresh revokes use of the previous account credentials
			// immediately, even if a gateway returned a non-JSON error page.
			// Preserve normal retry behavior for transient connectivity failures.
			if status == http.StatusUnauthorized || status == http.StatusForbidden {
				k.mu.Lock()
				if k.sessionCurrentLocked(active) && k.relayRefreshEpoch == epoch {
					k.relayConfigs = nil
					k.refreshLocked()
				}
				k.mu.Unlock()
			}
			k.handleSessionError(active, err)
			if active.ctx.Err() != nil {
				return
			}
			retry = k.clock.After(delay)
			delay = min(2*delay, 30*time.Second)
			continue
		}
		delay = time.Second

		k.mu.Lock()
		if k.sessionCurrentLocked(active) && k.relayRefreshEpoch == epoch {
			if k.ownedHostEnabledLocked() && !slices.Equal(k.relayConfigs, response.Nodes) {
				k.signalPresence()
			}
			k.relayConfigs = response.Nodes
			k.refreshLocked()
		}
		k.mu.Unlock()
	}
}
