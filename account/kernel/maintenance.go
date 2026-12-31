package kernel

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"slices"
	"strconv"
	"time"

	"quietdesk/account/wire"
)

var errDirectorySuperseded = errors.New("directory changed during refresh")

type session struct {
	tool              *wire.TrafficRequest
	traffic           *wire.TrafficGrant
	skipOwned         bool // registered private nodes were already offered in this plan
	exchangeSession   string
	assistInvite      string
	ctx               context.Context
	generation        uint64
	relayEpoch        uint64
	client            *apiClient
	identity          identity
	accountID         string
	relayWake         chan struct{}
	platformRelayWake chan struct{}
}

func (k *Kernel) sessionLocked(ctx context.Context) session {
	return session{ctx: ctx, generation: k.generation, relayEpoch: k.relayEpoch, client: k.client,
		identity: k.state.Identity, accountID: k.state.Account.ID}
}

func (k *Kernel) sessionCurrentLocked(s session) bool {
	return !k.closed && s.ctx.Err() == nil && k.generation == s.generation
}

func (k *Kernel) restartMaintenanceLocked() {
	k.startReportWorkerLocked()
	k.idWatch = false
	if k.stopMaint != nil {
		k.stopMaint()
		k.stopMaint = nil
	}
	if k.closed || k.loggingOut || k.state.Account == nil || k.client == nil || !k.maintenanceAllowed() {
		return
	}
	ctx, cancel := context.WithCancel(k.work)
	k.stopMaint = cancel
	active := k.sessionLocked(ctx)
	if k.phase == Suspended {
		k.startLocked(func() { k.watchSuspension(active) })
		return
	}
	active.relayWake = make(chan struct{}, 1)
	active.platformRelayWake = make(chan struct{}, 1)
	if len(k.state.PendingExchange) > 0 {
		k.startLocked(func() { k.flushExchange(active) })
	}
	k.startLocked(func() { k.watchEvents(active) })
	k.startLocked(func() { k.watchRelayConfigs(active) })
	k.startLocked(func() { k.watchPlatformRelays(active) })
	k.startLocked(func() { k.watchExchangeInventory(active) })
	k.startLocked(func() { k.watchPresence(active) })
	k.startLocked(func() { k.watchCertificate(active) })
	k.ensureIDWatchLocked(active)
}

func (k *Kernel) sleep(ctx context.Context, delay time.Duration) bool {
	select {
	case <-ctx.Done():
		return false
	case <-k.clock.After(delay):
		return ctx.Err() == nil
	}
}

func (k *Kernel) handleSessionError(active session, err error) {
	switch serviceCode(err) {
	case wire.CodeDeviceRevoked:
		k.mu.Lock()
		defer k.mu.Unlock()
		if k.sessionCurrentLocked(active) {
			_ = k.cleanupLocked(true)
		}
	case wire.CodeAccountDisabled:
		k.mu.Lock()
		defer k.mu.Unlock()
		if k.sessionCurrentLocked(active) && k.phase != Suspended {
			k.resetWorkLocked()
			k.phase = Suspended
			next := k.state
			next.Suspended = true
			if err := k.storeLocked(next); err != nil {
				k.state = next
				k.refreshLocked()
			}
			k.restartMaintenanceLocked()
		}
	}
}

func (k *Kernel) watchSuspension(active session) {
	for k.sleep(active.ctx, 5*time.Minute) {
		directory, err := k.fetchDirectory(active)
		if err != nil {
			k.handleSessionError(active, err)
			continue
		}
		k.mu.Lock()
		if !k.sessionCurrentLocked(active) {
			k.mu.Unlock()
			return
		}
		next := k.state
		next.Suspended = false
		k.updateDirectoryLocked(&next, directory, active.client.now().Unix())
		if err := k.storeLocked(next); err == nil {
			k.phase = LoggedIn
			k.refreshLocked()
			k.restartMaintenanceLocked()
			k.mu.Unlock()
			return
		}
		k.mu.Unlock()
	}
}

func (k *Kernel) watchPresence(active session) {
	var present func(string) bool
	if role := windowsIdentity(k.metadata.Platform, k.metadata.Caps).role; role != "" {
		k.mu.Lock()
		server := k.state.Info.ServerID
		k.mu.Unlock()
		var closeMarker func()
		present, closeMarker = openCompanionMarker(server, active.accountID, active.identity.UUID, role)
		if closeMarker != nil {
			defer closeMarker()
		}
	}
	var delay time.Duration
	for active.ctx.Err() == nil {
		if delay > 0 {
			select {
			case <-active.ctx.Done():
				return
			case <-k.wakePresence:
			case <-k.clock.After(delay):
			}
		}
		k.mu.Lock()
		if !k.sessionCurrentLocked(active) {
			k.mu.Unlock()
			return
		}
		h := k.host
		devices := k.state.Directory.Devices
		interval := k.state.Info.Policy.PresenceInterval
		payload := wire.PresenceRequest{
			Sharing: h.Sharing, Port: h.Port, UDP: h.UDP, LAN: slices.Clone(h.LAN),
			AccountDirect: k.state.Settings.AccountDirect, AppVersion: k.metadata.AppVersion, Caps: k.metadata.Caps,
		}
		if k.state.Info.Features.DeviceRecordID {
			payload.NativeDeviceID = k.metadata.NativeDeviceID
		}
		payload.AccountDirect = k.directAllowedLocked()
		if k.metadata.Platform == "windows" && h.WindowsDesktopUnavailable {
			payload.Sharing = false
		}
		epoch := k.relayEpoch
		if k.ownedHostEnabledLocked() {
			payload.OwnedRelays = append([]wire.OwnedRelayRef{}, k.ownedOnline...)
		}
		if k.state.Info.Features.PublicDirect && payload.Sharing && payload.AccountDirect {
			payload.PublicDirect = h.PublicDirect
		}
		if k.state.Info.Features.IDConnect {
			settings := k.state.idSettings()
			payload.IDConnect = &wire.IDConnectPresence{Accept: k.codeConnectionAllowedLocked(settings) &&
				(settings.Verify != "fixed" || len(settings.Hash) == passwordHashBytes), Confirm: settings.Permission == "confirm"}
		}
		if k.state.Info.Features.PlatformRelay && payload.Sharing && k.platformRelay != nil {
			relay := *k.platformRelay
			relay.IDSwitch = relay.IDSwitch && k.state.Info.Features.IDRelaySwitch && k.canRegisterExtraLocked() && payload.AccountDirect
			relay.Exchange = k.meteredHostLocked() && payload.AccountDirect
			if relay.Exchange {
				relay.ExchangeGeneration = k.exchangeGeneration[relay.Node]
			}
			if k.switchHost && k.state.Info.Features.ClientRouteSwitch && payload.AccountDirect {
				relay.Switchable = true
				for _, node := range k.extraRelays {
					if node != relay.Node {
						relay.Additional = append(relay.Additional, node)
					}
				}
			}
			payload.Relay = &relay
		}
		k.mu.Unlock()
		payload.Caps = companionCaps(payload.Caps, active.identity.UUID, devices, present)
		if payload.LAN == nil {
			payload.LAN = []string{}
		}
		if payload.Caps == nil {
			payload.Caps = []string{}
		}
		var response wire.PresenceResponse
		_, err := active.client.request(active.ctx, http.MethodPost, "/presence", payload, &active.identity, &response)
		if err != nil {
			k.handleSessionError(active, err)
		} else if response.OK && response.Interval > 0 && response.Interval <= 24*60*60 {
			interval = response.Interval
			if payload.OwnedRelays != nil {
				k.mu.Lock()
				if k.sessionCurrentLocked(active) && epoch == k.relayEpoch && k.ownedHostEnabledLocked() {
					if !wire.ValidOwnedRelays(response.OwnedRelays) {
						response.OwnedRelays = nil
					}
					if !slices.Equal(k.ownedHosts, response.OwnedRelays) {
						k.ownedHosts = response.OwnedRelays
						k.refreshLocked()
					}
				}
				k.mu.Unlock()
			}
		}
		delay = time.Duration(max(1, interval)) * time.Second
	}
}

func (k *Kernel) watchEvents(active session) {
	failDelay := time.Second
	synced := false
	for active.ctx.Err() == nil {
		var err error
		if !synced {
			err = k.synchronize(active)
			synced = err == nil
		} else {
			err = k.pollEvents(active)
		}
		if err == nil {
			failDelay = time.Second
			continue
		}
		k.handleSessionError(active, err)
		synced = false
		if !k.sleep(active.ctx, failDelay) {
			return
		}
		failDelay = min(failDelay*2, 30*time.Second)
	}
}

type syncRefresh struct {
	directory, info, relays, resetRelay bool
}

func (k *Kernel) synchronize(active session) error {
	var cursor *int64
	k.mu.Lock()
	if !k.sessionCurrentLocked(active) {
		k.mu.Unlock()
		return context.Canceled
	}
	cursor = k.state.Cursor
	k.mu.Unlock()
	if cursor == nil {
		// Establish the subscription boundary before reading the directory to retain concurrent changes.
		var start wire.EventsResponse
		_, err := active.client.request(active.ctx, http.MethodGet, "/events", nil, &active.identity, &start)
		if err != nil {
			return err
		}
		if start.Cursor < 0 || start.Reset || len(start.Events) != 0 {
			return ErrInternal
		}
		cursor = &start.Cursor
	}
	return k.commitSynchronized(active, cursor, syncRefresh{directory: true, info: true, relays: true}, nil)
}

func (k *Kernel) pollEvents(active session) error {
	k.mu.Lock()
	if !k.sessionCurrentLocked(active) || k.state.Cursor == nil {
		k.mu.Unlock()
		return context.Canceled
	}
	current := *k.state.Cursor
	k.mu.Unlock()
	start := k.clock.Now()
	path := "/events?cursor=" + strconv.FormatInt(current, 10) + "&wait=25&" + wire.LinuxDevicesQuery + "=1"
	var response wire.EventsResponse
	_, err := active.client.request(active.ctx, http.MethodGet, path, nil, &active.identity, &response)
	if err != nil {
		return err
	}
	if response.Reset {
		if response.Cursor < 0 || len(response.Events) != 0 {
			return ErrInternal
		}
		return k.commitSynchronized(active, &response.Cursor, syncRefresh{directory: true, info: true, relays: true}, nil)
	}
	if response.Cursor < current {
		return ErrInternal
	}
	var notices []Notice
	var revoked []revocation
	var incoming []wire.SessionIncomingEvent
	var registrations []wire.RelayRegistrationRequest
	var ended []string
	var refresh syncRefresh
	var signOut bool
	for _, event := range response.Events {
		if event.Seq <= current || event.Seq > response.Cursor {
			return ErrInternal
		}
		current = event.Seq
		switch event.Type {
		case wire.EventDeviceRevoked:
			var device wire.DeviceRevokedEvent
			if json.Unmarshal(event.Data, &device) != nil || !wire.ValidDeviceUUID(device.UUID) ||
				!validRevocationTime(device.At, active.client.now()) {
				return ErrInternal
			}
			if device.UUID == active.identity.UUID {
				signOut = true
			} else {
				revoked = append(revoked, revocation{device: device.UUID, at: device.At, seq: event.Seq})
				refresh.directory = true
			}
		case wire.EventAccountSignedOut:
			signOut = true
		case wire.EventDirectoryChanged:
			refresh.directory = true
		case wire.EventPolicyChanged:
			var change wire.PolicyChangedEvent
			if json.Unmarshal(event.Data, &change) == nil && change.RelayReset {
				refresh.resetRelay = true
			}
			refresh.info = true
			refresh.directory = true
			refresh.relays = true
		case wire.EventLinesChanged:
			refresh.relays = true
		case wire.EventNewDevice:
			var details wire.NewDeviceEvent
			if json.Unmarshal(event.Data, &details) != nil || !wire.ValidDeviceUUID(details.UUID) ||
				!wire.ValidDeviceName(details.Name) || !wire.ValidPlatform(details.Platform) || details.At <= 0 {
				return ErrInternal
			}
			if details.UUID != active.identity.UUID {
				notices = append(notices, Notice{ID: "event-" + strconv.FormatInt(event.Seq, 10), Type: "newDevice",
					Text: "新设备「" + details.Name + "」已登录", At: details.At})
			}
		case wire.EventDeviceApproval:
			var details wire.DeviceApprovalSummary
			if json.Unmarshal(event.Data, &details) != nil || !details.Valid() {
				return ErrInternal
			}
			if details.ExpiresAt > active.client.now().Unix() {
				notices = append(notices, Notice{ID: "event-" + strconv.FormatInt(event.Seq, 10), Type: "deviceApproval",
					Text: "新设备「" + details.Name + "」请求登录批准", At: details.CreatedAt})
			}
		case wire.EventRelayRequested:
			var request wire.RelayRegistrationRequest
			if json.Unmarshal(event.Data, &request) == nil && wire.ValidRelayNodeID(request.Node) {
				registrations = append(registrations, request)
			}
		case wire.EventSessionIncoming:
			var offer wire.SessionIncomingEvent
			if json.Unmarshal(event.Data, &offer) != nil {
				return ErrInternal
			}
			incoming = append(incoming, offer)
		case wire.EventSessionEnded:
			var result wire.SessionEndedEvent
			if json.Unmarshal(event.Data, &result) != nil || !wire.ValidSessionID(result.Session) || !validSessionResult(result.Reason) {
				return ErrInternal
			}
			ended = append(ended, result.Session)
		}
	}
	if signOut {
		k.mu.Lock()
		defer k.mu.Unlock()
		if !k.sessionCurrentLocked(active) {
			return context.Canceled
		}
		return k.cleanupLocked(true)
	}
	if err := k.markRevocations(active, revoked); err != nil {
		return err
	}
	if len(registrations) > 0 {
		k.mu.Lock()
		if k.sessionCurrentLocked(active) {
			k.addRelayRequestsLocked(registrations, active.client.now().Unix())
		}
		k.mu.Unlock()
	}
	if len(incoming)+len(ended) > 0 {
		k.mu.Lock()
		if !k.sessionCurrentLocked(active) {
			k.mu.Unlock()
			return context.Canceled
		}
		now := active.client.now().Unix()
		for _, id := range ended {
			k.retireIDLocked(id, now)
		}
		for _, offer := range incoming {
			k.addIncomingLocked(offer, now)
		}
		k.ensureIDWatchLocked(active)
		k.refreshLocked()
		k.mu.Unlock()
	}
	// Older servers do not signal relay availability. Piggyback a bounded
	// recheck on the event loop only while the relay feature is unavailable.
	refresh.relays = refresh.relays || refresh.info
	if !refresh.info {
		k.mu.Lock()
		refresh.info = !k.state.Info.Features.PlatformRelay && k.clock.Now().Sub(k.infoCheckedAt) >= time.Minute
		k.mu.Unlock()
	}
	if refresh.directory || refresh.info || len(notices) > 0 || response.Cursor != current || len(response.Events) > 0 {
		if err := k.commitSynchronized(active, &response.Cursor, refresh, notices); err != nil {
			return err
		}
	}
	if len(response.Events) == 0 && k.clock.Now().Sub(start) < time.Second {
		k.sleep(active.ctx, time.Second)
	}
	return nil
}

func (k *Kernel) fetchDirectory(active session) (wire.DirectoryResponse, error) {
	var directory wire.DirectoryResponse
	_, err := active.client.request(active.ctx, http.MethodGet, "/devices?"+wire.LinuxDevicesQuery+"=1", nil, &active.identity, &directory)
	if err != nil {
		return directory, err
	}
	if directory.Rev < 0 || directory.Devices == nil {
		return directory, ErrInternal
	}
	seen := make(map[string]bool, len(directory.Devices))
	for _, device := range directory.Devices {
		if !wire.ValidDeviceUUID(device.UUID) || !wire.ValidNID(device.NID) || !wire.ValidDeviceName(device.Name) ||
			!wire.ValidOwnedRelays(device.OwnedRelays) || device.Relay != nil && !device.Relay.Valid() ||
			device.NativeDeviceID != "" && !wire.ValidDeviceUUID(device.NativeDeviceID) ||
			!wire.ValidPlatform(device.Platform) || seen[device.UUID] || device.LastSeen < 0 ||
			device.Port < 0 || device.Port > 65535 || len(device.LAN) > 4 || len(device.Caps) > 64 {
			return directory, ErrInternal
		}
		for _, address := range device.LAN {
			if !validLAN(address) {
				return directory, ErrInternal
			}
		}
		seen[device.UUID] = true
	}
	if !seen[active.identity.UUID] {
		return directory, &serviceError{wire.ErrorResponse{
			Error: wire.APIError{Code: wire.CodeDeviceRevoked, Message: "设备已被移除"},
		}}
	}
	return directory, nil
}

func (k *Kernel) commitSynchronized(active session, cursor *int64, refresh syncRefresh, notices []Notice) error {
	var directory wire.DirectoryResponse
	var info wire.ServerInfo
	var err error
	var directoryEpoch uint64
	if refresh.directory {
		k.mu.Lock()
		directoryEpoch = k.directoryEpoch
		k.mu.Unlock()
		directory, err = k.fetchDirectory(active)
		if err != nil {
			return err
		}
	}
	if refresh.info {
		info, err = active.client.info(active.ctx, k.loopback)
		if err != nil {
			return err
		}
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	if !k.sessionCurrentLocked(active) {
		return context.Canceled
	}
	next := k.state
	if refresh.directory {
		if directoryEpoch != k.directoryEpoch {
			return errDirectorySuperseded
		}
		k.updateDirectoryLocked(&next, directory, active.client.now().Unix())
	}
	if refresh.info {
		if info.ServerID != next.Info.ServerID {
			return Error{"network", "账号服务器身份已改变，请重新核对配置"}
		}
		if !next.Info.Features.PlatformRelayList && info.Features.PlatformRelayList {
			for node, disabled := range next.DisabledPlatformRelays {
				if disabled && k.usingRelayLocked(node) {
					refresh.resetRelay = true
					break
				}
			}
		}
		if next.Info.Features.ClientRouteSwitch != info.Features.ClientRouteSwitch {
			k.relayRequests = nil
		}
		if next.Info.Features.PlatformRelay && !info.Features.PlatformRelay {
			refresh.resetRelay = true
		}
		next.Info = info
		if err := k.applyIDPolicyLocked(&next, active.client.now().Unix()); err != nil {
			k.setIDPolicyBlockedLocked(true)
			return err
		}
	}
	if len(notices) > 0 {
		next.Notices = append(slices.Clone(next.Notices), notices...)
		if len(next.Notices) > 64 {
			next.Notices = next.Notices[len(next.Notices)-64:]
		}
	}
	next.Cursor, next.ClockOffset = cursor, active.client.clockOffset()
	if cursor != nil && next.LastRevocationSeq > *cursor {
		next.LastRevocationSeq = 0
	}
	if err := k.storeLocked(next); err != nil {
		if refresh.info && next.Info.Policy.IDConnect.Effective() != k.state.Info.Policy.IDConnect.Effective() {
			k.setIDPolicyBlockedLocked(true)
		}
		return err
	}
	if refresh.info {
		k.infoCheckedAt = k.clock.Now()
		for node := range k.relayRequests {
			if k.relayDisabledLocked(node) {
				delete(k.relayRequests, node)
				k.refreshLocked()
			}
		}
		if refresh.resetRelay {
			k.relayEpoch++
			k.clearPlatformRelayLocked()
			k.refreshLocked()
		}
		k.setIDPolicyBlockedLocked(false)
		k.signalPresence()
	}
	if refresh.relays {
		k.signalRelayRefreshLocked(active)
	}
	k.ensureIDWatchLocked(active)
	if refresh.directory {
		k.directoryCheckedAt = k.clock.Now()
		if next.Info.Features.ClientRouteSwitch {
			// Registration changes may not affect the public peer snapshot.
			k.notifyLocked()
		}
	}
	return nil
}

func (k *Kernel) updateDirectoryLocked(state *diskState, next wire.DirectoryResponse, now int64) {
	// Recheck local markers as soon as a Windows counterpart appears. Do
	// not echo changes to the pairing hints themselves back into presence.
	if k.metadata.Platform == "windows" && !slices.EqualFunc(state.Directory.Devices, next.Devices, func(a, b wire.DirectoryDevice) bool {
		return a.UUID == b.UUID && a.Online == b.Online && windowsIdentity(a.Platform, a.Caps).role == windowsIdentity(b.Platform, b.Caps).role
	}) {
		k.signalPresence()
	}
	membership := make(map[string]bool, len(next.Devices))
	for _, device := range next.Devices {
		membership[device.UUID] = true
	}
	retained := make(map[string]int64, len(state.Revocations))
	minimum := now - int64((maximumCertificateLifetime + wire.CertificateClockTolerance).Seconds())
	for device, at := range state.Revocations {
		if at >= minimum {
			retained[device] = at
		}
	}
	for _, before := range state.Directory.Devices {
		if !membership[before.UUID] && now > retained[before.UUID] {
			retained[before.UUID] = now
		}
	}
	state.Directory, state.Revocations = next, retained
}

type revocation struct {
	device string
	at     int64
	seq    int64
}

func validRevocationTime(at int64, now time.Time) bool {
	return at >= 0 && at <= now.Add(wire.CertificateClockTolerance).Unix()
}

func (k *Kernel) markRevocations(active session, updates []revocation) error {
	if len(updates) == 0 {
		return nil
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	if !k.sessionCurrentLocked(active) {
		return context.Canceled
	}
	next := k.state
	next.Revocations = cloneRevocations(next.Revocations)
	removed := make(map[string]bool, len(updates))
	now := active.client.now().Unix()
	for _, update := range updates {
		at := update.at
		if at == 0 {
			// Old servers omit the transaction time. Persist the event boundary before
			// refreshing the directory so a retry cannot revoke the same device twice.
			if update.seq != 0 {
				if update.seq <= next.LastRevocationSeq {
					continue
				}
				next.LastRevocationSeq = update.seq
			}
			at = now
		}
		if at > next.Revocations[update.device] {
			next.Revocations[update.device] = at
			removed[update.device] = true
		}
	}
	if len(removed) == 0 && next.LastRevocationSeq == k.state.LastRevocationSeq {
		return nil
	}
	if len(removed) > 0 {
		k.directoryEpoch++
		next.Directory.Devices = slices.DeleteFunc(slices.Clone(next.Directory.Devices), func(device wire.DirectoryDevice) bool {
			return removed[device.UUID]
		})
	}
	if err := k.storeLocked(next); err != nil {
		k.state = next
		k.refreshLocked()
		return err
	}
	return nil
}

func cloneRevocations(previous map[string]int64) map[string]int64 {
	newMap := make(map[string]int64, len(previous))
	for id, at := range previous {
		newMap[id] = at
	}
	return newMap
}

var renewalBackoff = [...]time.Duration{time.Minute, 5 * time.Minute, 15 * time.Minute, time.Hour}

func (k *Kernel) watchCertificate(active session) {
	failures := 0
	for active.ctx.Err() == nil {
		k.mu.Lock()
		if !k.sessionCurrentLocked(active) {
			k.mu.Unlock()
			return
		}
		issued, expiry := k.state.CertIssuedAt, k.state.CertExp
		k.mu.Unlock()
		now := active.client.now()
		nowUnix := now.Unix()
		if expiry <= nowUnix {
			k.noteCertificateExpiry(active, expiry)
		}
		if failures == 0 && nowUnix < issued+(expiry-issued)/2 {
			until := time.Unix(issued+(expiry-issued)/2, 0)
			if !k.sleep(active.ctx, until.Sub(now)) {
				return
			}
		}
		err := k.renew(active)
		if err == nil {
			failures = 0
			continue
		}
		k.handleSessionError(active, err)
		delay := renewalBackoff[min(failures, len(renewalBackoff)-1)]
		failures++
		left := time.Unix(expiry, 0).Sub(active.client.now())
		if left > 0 && left < delay {
			if !k.sleep(active.ctx, left) {
				return
			}
			k.noteCertificateExpiry(active, expiry)
			delay -= left
		}
		if !k.sleep(active.ctx, delay) {
			return
		}
	}
}

func (k *Kernel) noteCertificateExpiry(active session, expiry int64) {
	k.mu.Lock()
	defer k.mu.Unlock()
	if k.sessionCurrentLocked(active) && k.state.CertExp == expiry && k.noticeExpiry != expiry {
		next := k.state
		k.addNoticeLocked(&next, "clock", "设备证书已过期，重新连接账号服务后将自动续期", active.client.now().Unix())
		k.noticeExpiry = expiry
		if err := k.storeLocked(next); err != nil {
			k.state = next
			k.refreshLocked()
		}
	}
}

func (k *Kernel) renew(active session) error {
	k.mu.Lock()
	if !k.sessionCurrentLocked(active) {
		k.mu.Unlock()
		return context.Canceled
	}
	info, device := k.state.Info, k.state.Device
	device.Name = ""
	k.mu.Unlock()
	var certificate wire.CertificateResponse
	_, err := active.client.request(active.ctx, http.MethodPost, "/device/cert", wire.EmptyRequest{}, &active.identity, &certificate)
	if err != nil {
		return err
	}
	claims, err := validateOwnCertificate(active.client, info, active.accountID, device, active.identity, certificate.Cert, certificate.CertExp)
	refreshed := false
	if err != nil {
		newInfo, refreshErr := active.client.info(active.ctx, k.loopback)
		if refreshErr != nil {
			return errors.Join(err, refreshErr)
		}
		if newInfo.ServerID != info.ServerID {
			return Error{"network", "账号服务器身份已改变，请重新核对配置"}
		}
		info = newInfo
		refreshed = true
		claims, err = validateOwnCertificate(active.client, info, active.accountID, device, active.identity, certificate.Cert, certificate.CertExp)
		if err != nil {
			return err
		}
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	if !k.sessionCurrentLocked(active) {
		return context.Canceled
	}
	next := k.state
	if claims.ExpiresAt <= active.client.now().Unix() {
		return ErrInternal
	}
	if refreshed && info.Time >= next.Info.Time {
		next.Info = info
	}
	next.ClockOffset = active.client.clockOffset()
	next.Certificate, next.CertIssuedAt, next.CertExp = certificate.Cert, claims.IssuedAt, claims.ExpiresAt
	next.Device.Name = claims.Name
	return k.storeLocked(next)
}
