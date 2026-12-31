package kernel

import (
	"context"
	"errors"
	"io"
	"net/http"
	"net/netip"
	"os"
	"reflect"
	"slices"
	"sort"
	"sync"
	"time"

	"quietdesk/account/wire"
)

const maximumCertificateLifetime = 30 * 24 * time.Hour
const visibleRevocations = 24 * time.Hour

type Kernel struct {
	telemetry  telemetryState
	reports    telemetryState
	mu         sync.Mutex
	workers    sync.WaitGroup
	ctx        context.Context
	stop       context.CancelFunc
	closed     bool
	loggingOut bool

	clock              Clock
	random             io.Reader
	source             *http.Transport
	loopback           bool
	store              *stateStore
	metadata           DeviceMetadata
	state              diskState
	client             *apiClient
	phase              Phase
	login              LoginSnapshot
	view               Snapshot
	host               HostStatus
	foreground         bool
	noticeSeq          uint64
	noticeExpiry       int64
	directoryCheckedAt time.Time
	directoryEpoch     uint64
	assistCircuits     map[string]*assistCircuit
	exchanges          map[string]*exchangeSession
	exchangeSweeping   bool
	roster             *rosterCheck
	idSessions         map[string]*idSession
	endedID            map[string]int64
	pendingIDEnds      map[string]*pendingIDEnd
	idWatch            bool
	idPolicyBlocked    bool
	relayEpoch         uint64
	networkEpoch       uint64
	infoCheckedAt      time.Time
	hostRelayTicket    *wire.RelayTicketResponse
	hostChoiceUntil    time.Time
	hostRetryAt        time.Time
	hostRetryDelay     time.Duration
	viewerStarts       map[string]*viewerStart
	platformRelay      *wire.RelayPresence
	switchHost         bool
	platformRelays     []wire.PlatformRelayNode
	relayRequests      map[string]int64
	exchangeSession    map[string]string
	exchangeGeneration map[string]int64
	sampleWorkers      map[string]context.CancelFunc
	exchangeChoices    map[string]recentRelay
	exchangeStarts     map[string]exchangeStart
	exchangeInventory  *wire.ExchangeInventory
	inventoryChanged   chan struct{}
	extraRelays        []string
	relayConfigs       []wire.RelayConfig
	ownedHosts         []wire.OwnedRelayRef
	ownedOnline        []wire.OwnedRelayRef
	relayRefreshEpoch  uint64

	requireOutboundProxy bool

	generation    uint64
	work          context.Context
	cancelWork    context.CancelFunc
	stopMaint     context.CancelFunc
	wakePresence  chan struct{}
	localPrefixes func() []netip.Prefix
	changed       chan struct{}
}

func Open(options Options) (*Kernel, error) {
	if options.DefaultServer == "" && !options.AllowLoopbackHTTP {
		options.DefaultServer = OfficialOrigin
	}
	if options.DefaultServer != "" {
		canonical, ok := accountOrigin(options.DefaultServer, options.AllowLoopbackHTTP)
		if !ok {
			return nil, ErrInvalid
		}
		options.DefaultServer = canonical
	}
	if !wire.ValidDeviceName(options.Device.Name) || !wire.ValidPlatform(options.Device.Platform) ||
		options.Device.NativeDeviceID != "" && !wire.ValidDeviceUUID(options.Device.NativeDeviceID) {
		return nil, ErrInvalid
	}
	source := options.Transport
	if options.OutboundProxy != nil {
		var err error
		source, err = options.OutboundProxy.accountTransport(source)
		if err != nil {
			return nil, err
		}
	}
	c := options.Clock
	if c == nil {
		c = realClock{}
	}
	random := entropy(options.Random)
	store, err := newStore(options, random)
	if err != nil {
		return nil, err
	}
	state, err := store.load()
	reset := errors.Is(err, errCorruptState)
	// Decide ownership before installing a client, restoring background
	// workers or exposing cached account, reporting or relay credentials.
	foreign := false
	if err == nil {
		origin, valid := accountOrigin(state.ServerURL, options.AllowLoopbackHTTP)
		_, pinErr := normalizeFingerprint(state.Fingerprint)
		foreign = !valid || pinErr != nil || !options.AllowLoopbackHTTP && state.Fingerprint != ""
		if options.AllowLoopbackHTTP && state.ServerURL == "" && state.Account == nil && state.Fingerprint == "" {
			foreign = false
		}
		if !foreign {
			state.ServerURL = origin
			if state.Info.WebURL != "" {
				web, ok := accountOrigin(state.Info.WebURL, options.AllowLoopbackHTTP)
				if !ok {
					foreign = true
				} else {
					state.Info.WebURL = web
				}
			}
		}
	}
	if reset || foreign {
		reason := "corrupt"
		if foreign {
			reason = "previous-origin"
		}
		if err := store.preserve(reason, c.Now()); err != nil {
			return nil, err
		}
	}
	if reset || foreign || errors.Is(err, os.ErrNotExist) {
		id, err := newIdentity(random)
		if err != nil {
			return nil, err
		}
		state = diskState{Identity: id, ServerURL: options.DefaultServer, Settings: Settings{AccountDirect: true}}
		if foreign {
			state.Notices = []Notice{{ID: "official-account", Type: "officialAccountRequired", Text: "新版仅支持 QuietDesk 官方账号。已在本机隔离并保留旧账号资料，请重新登录。原设备 ID、账本与节点归属不会自动迁移。", At: c.Now().Unix()}}
		}
		if reset {
			state.Notices = []Notice{{ID: "state-reset", Type: "stateReset", Text: "已保留损坏的账号文件，请重新登录", At: c.Now().Unix()}}
		}
		if err := store.save(state); err != nil {
			return nil, err
		}
	} else if err != nil {
		return nil, err
	}
	ctx, stop := context.WithCancel(context.Background())
	k := &Kernel{ctx: ctx, stop: stop, clock: c, random: random, source: source, loopback: options.AllowLoopbackHTTP,
		requireOutboundProxy: options.OutboundProxy != nil,
		store:                store, metadata: options.Device, state: state, phase: LoggedOut, login: LoginSnapshot{Stage: "idle"},
		foreground: options.Foreground, wakePresence: make(chan struct{}, 1), changed: make(chan struct{}), exchanges: make(map[string]*exchangeSession)}
	k.metadata.Caps = slices.Clone(options.Device.Caps)
	k.localPrefixes = options.LocalPrefixes
	if k.localPrefixes == nil {
		k.localPrefixes = defaultLocalPrefixes
	}
	k.work, k.cancelWork = context.WithCancel(ctx)
	if state.ServerURL != "" {
		k.client = k.configuredClient(state.ServerURL, state.Fingerprint, state.ClockOffset)
	}
	if state.Account != nil && k.client != nil {
		k.phase = LoggedIn
		if state.Suspended {
			k.phase = Suspended
		}
	}
	k.mu.Lock()
	previousIDState := state.IDConnect
	expireRestoredIDVisits(&state)
	if k.client != nil {
		if err := k.applyIDPolicyLocked(&state, k.client.now().Unix()); err != nil {
			k.mu.Unlock()
			k.stop()
			return nil, err
		}
	}
	if state.IDConnect != previousIDState {
		if err := k.storeLocked(state); err != nil {
			k.mu.Unlock()
			k.stop()
			return nil, err
		}
	}
	k.refreshLocked()
	k.restartMaintenanceLocked()
	k.mu.Unlock()
	return k, nil
}

func (k *Kernel) configuredClient(origin, fingerprint string, offset time.Duration) *apiClient {
	c := newAPIClient(origin, fingerprint, k.source, k.clock, k.random, offset)
	c.requireOutboundProxy = k.requireOutboundProxy
	c.onReachable = func(changed *apiClient) {
		k.mu.Lock()
		defer k.mu.Unlock()
		if k.client == changed && !k.closed {
			k.refreshLocked()
		}
	}
	return c
}

func (k *Kernel) Close() {
	k.mu.Lock()
	if !k.closed {
		k.closed = true
		k.relayConfigs = nil
		k.refreshLocked()
		k.pruneExchangesLocked()
		close(k.changed)
		k.stop()
		if k.client != nil {
			k.client.transport.CloseIdleConnections()
		}
	}
	k.mu.Unlock()
	k.workers.Wait()
}

func (k *Kernel) startLocked(run func()) {
	k.workers.Add(1)
	go func() {
		defer k.workers.Done()
		run()
	}()
}

func (k *Kernel) resetWorkLocked() {
	k.platformRelays = nil
	k.exchangeInventory = nil
	k.assistCircuits = nil
	k.telemetry.stop()
	k.reports.stop()
	k.cancelWork()
	if k.stopMaint != nil {
		k.stopMaint()
		k.stopMaint = nil
	}
	k.generation++
	k.idSessions, k.endedID, k.pendingIDEnds, k.idWatch = nil, nil, nil, false
	k.idPolicyBlocked = false
	k.clearPlatformRelayLocked()
	k.relayConfigs = nil
	k.pruneExchangesLocked()
	k.work, k.cancelWork = context.WithCancel(k.ctx)
}

// The device owner key and ID settings outlive any one relay installation.
func (k *Kernel) clearPlatformRelayLocked() {
	k.ownedHosts, k.ownedOnline = nil, nil
	k.hostRelayTicket, k.platformRelay = nil, nil
	k.switchHost, k.relayRequests, k.extraRelays = false, nil, nil
	k.stopHostSamplesLocked()
	k.hostChoiceUntil = time.Time{}
	k.hostRetryAt, k.hostRetryDelay = time.Time{}, 0
	k.viewerStarts = nil
	k.exchangeChoices = nil
	k.exchangeStarts = nil
}

func (k *Kernel) Snapshot() Snapshot {
	k.mu.Lock()
	defer k.mu.Unlock()
	k.refreshLocked()
	state := k.view
	if configured := state.Server.Features.MailConfigured; configured != nil {
		value := *configured
		state.Server.Features.MailConfigured = &value
	}
	if state.Account != nil {
		account := *state.Account
		state.Account = &account
	}
	if state.Login.Error != nil {
		e := *state.Login.Error
		state.Login.Error = &e
	}
	state.Devices = slices.Clone(state.Devices)
	state.PlatformRelays = slices.Clone(state.PlatformRelays)
	state.ExchangeInventory = copyInventory(state.ExchangeInventory)
	state.OwnedHosts = slices.Clone(state.OwnedHosts)
	state.RelayConfigs = slices.Clone(state.RelayConfigs)
	state.RelayRequests = slices.Clone(state.RelayRequests)
	state.Revoked = slices.Clone(state.Revoked)
	if state.RevokedAt != nil {
		state.RevokedAt = cloneRevocations(state.RevokedAt)
	}
	state.Notices = slices.Clone(state.Notices)
	state.Incoming = slices.Clone(state.Incoming)
	for i := range state.Incoming {
		state.Incoming[i].Routes = slices.Clone(state.Incoming[i].Routes)
	}
	state.EndedSessions = slices.Clone(state.EndedSessions)
	if state.IDConnect != nil {
		value := *state.IDConnect
		value.RecentVisitors = slices.Clone(value.RecentVisitors)
		value.Restrictions = slices.Clone(value.Restrictions)
		state.IDConnect = &value
	}
	return state
}

func (k *Kernel) refreshLocked() {
	s := k.state
	server := ServerSnapshot{URL: s.ServerURL, Name: s.Info.Name, Pinned: s.Fingerprint != "", WebURL: s.Info.WebURL,
		Registration: s.Info.Registration, Features: s.Info.Features}
	var now time.Time
	if k.client != nil {
		server.Reachable = k.client.reachable.Load()
		now = k.client.now()
	} else {
		now = k.clock.Now()
	}
	next := Snapshot{OwnedHosts: k.ownedRegistrationsLocked(), Rev: k.view.Rev, RelayEpoch: k.relayEpoch, DirectoryEpoch: k.generation, Phase: k.phase, Server: server, Login: k.login,
		Device: DeviceSnapshot{UUID: s.Identity.UUID, Name: k.metadata.Name}, Settings: s.Settings,
		Devices: []PeerSnapshot{}, Revoked: []string{}, Notices: slices.Clone(s.Notices)}
	if next.Notices == nil {
		next.Notices = []Notice{}
	}
	if s.Account != nil {
		if s.Info.Features.ExchangeRelay && k.phase == LoggedIn && !k.loggingOut && k.exchangeInventory != nil {
			next.ExchangeInventory = copyInventory(k.exchangeInventory)
			for i, n := range next.ExchangeInventory.Nodes {
				next.ExchangeInventory.Nodes[i].Disabled = s.DisabledExchangeRelays[n.ID]
			}
		}
		if s.Info.Features.PlatformRelayList {
			for _, n := range k.platformRelays {
				registered := k.platformRelay != nil && k.platformRelay.Online && k.platformRelay.Node == n.ID || slices.Contains(k.extraRelays, n.ID)
				next.PlatformRelays = append(next.PlatformRelays, PlatformRelaySnapshot{ID: n.ID, Name: n.Name, Region: n.Region, State: n.State, Enabled: !s.DisabledPlatformRelays[n.ID], Registered: registered})
			}
		}
		if len(k.relayConfigs) != 0 {
			next.RelayConfigs = k.relayConfigs
		}
		next.Account = &AccountSnapshot{ID: s.Account.ID, Username: s.Account.Username, DisplayName: s.Account.DisplayName}
		next.Device.NID, next.Device.Name, next.Device.CertExp = s.Device.NID, s.Device.Name, s.CertExp
		next.Settings.AccountDirect = k.directAllowedLocked()
		if k.phase == LoggedIn && !k.loggingOut && !k.closed {
			next.TelemetryRevision = s.TelemetryRevision
			next.ConnectionReportRevision = s.ConnectionReportRevision
		}
		next.IDConnect = k.idConnectSnapshotLocked(now.Unix())
		next.Incoming, next.EndedSessions = k.idSnapshotsLocked(now.Unix())
		if s.Info.Features.ClientRouteSwitch && k.host.Sharing && k.switchHost {
			for node, expires := range k.relayRequests {
				if expires > now.Unix() {
					next.RelayRequests = append(next.RelayRequests, node)
				} else {
					delete(k.relayRequests, node)
				}
			}
			sort.Strings(next.RelayRequests)
		}
		for _, device := range s.Directory.Devices {
			var relayNode string
			if s.Info.Features.PlatformRelayList && device.Relay != nil && device.Relay.Online {
				relayNode = device.Relay.Node
			}
			next.Devices = append(next.Devices, PeerSnapshot{RelayNode: relayNode, UUID: device.UUID, NID: device.NID, Name: device.Name,
				RelaySwitchable: device.Relay != nil && device.Relay.Online && device.Relay.Switchable,
				DialBack:        slices.Contains(device.Caps, wire.CapDialBack),
				NativeDeviceID:  device.NativeDeviceID,
				Platform:        device.Platform, Model: device.Model, AppVersion: device.AppVersion, Self: device.UUID == s.Identity.UUID,
				Online: device.Online, LastSeen: device.LastSeen, Status: peerStatus(device)})
			if device.UUID == s.Identity.UUID {
				next.Device.Name = device.Name
			}
		}
		pairWindowsRows(s.Directory.Devices, next.Devices)
		if len(s.Revocations) > 0 {
			next.RevokedAt = s.Revocations
		}
		for id, at := range s.Revocations {
			if now.Sub(time.Unix(at, 0)) < visibleRevocations {
				next.Revoked = append(next.Revoked, id)
			}
		}
		sort.Strings(next.Revoked)
	}
	if !reflect.DeepEqual(next, k.view) {
		next.Rev++
		k.view = next
		k.notifyLocked()
	}
}

func (k *Kernel) notifyLocked() {
	if !k.closed {
		close(k.changed)
		k.changed = make(chan struct{})
	}
}

func peerStatus(device wire.DirectoryDevice) string {
	switch {
	case !device.Online:
		return "offline"
	case !slices.Contains(device.Caps, "host"):
		return "viewerOnly"
	case !slices.Contains(device.Caps, "qdax1"):
		return "needsUpgrade"
	case device.Sharing == nil || !*device.Sharing || device.AccountDirect == nil || !*device.AccountDirect:
		return "notSharing"
	default:
		return "connectable"
	}
}

func (k *Kernel) storeLocked(next diskState) error {
	if err := k.store.save(next); err != nil {
		return err
	}
	if next.Info.Features.ExchangeRelay != k.state.Info.Features.ExchangeRelay {
		k.exchangeInventory = nil
		if k.inventoryChanged != nil {
			close(k.inventoryChanged)
			k.inventoryChanged = nil
		}
	}
	k.state = next
	k.refreshLocked()
	return nil
}

func (k *Kernel) SetForeground(active bool) error {
	k.mu.Lock()
	defer k.mu.Unlock()
	if k.closed {
		return ErrInternal
	}
	if k.foreground != active {
		k.foreground = active
		if !k.maintenanceAllowed() && k.client != nil {
			for id := range k.idSessions {
				k.retireIDLocked(id, k.client.now().Unix())
			}
		}
		k.notifyLocked()
		k.restartMaintenanceLocked()
	}
	return nil
}

func (k *Kernel) NetworkChanged() error {
	k.mu.Lock()
	defer k.mu.Unlock()
	if k.closed {
		return ErrInternal
	}
	k.networkEpoch++
	k.signalPresence()
	return nil
}

func (k *Kernel) maintenanceAllowed() bool {
	return k.foreground || (k.metadata.Platform != "ios" && k.metadata.Platform != "android")
}

func (k *Kernel) SetHost(host HostStatus) error {
	if host.Port < 0 || host.Port > 65535 || host.Sharing && host.Port == 0 || len(host.LAN) > 4 || len(host.LANPrefixes) > 4 {
		return ErrInvalid
	}
	for _, rawAddress := range host.LAN {
		if !validLAN(rawAddress) {
			return ErrInvalid
		}
	}
	for _, prefix := range host.LANPrefixes {
		if prefix.Bits() <= 0 || !prefix.Addr().IsGlobalUnicast() || prefix.Addr().Is4In6() {
			return ErrInvalid
		}
	}
	host.LAN = slices.Clone(host.LAN)
	host.LANPrefixes = slices.Clone(host.LANPrefixes)
	if host.PublicDirect != nil {
		endpoint, valid := host.PublicDirect.Canonical()
		if !valid {
			return ErrInvalid
		}
		host.PublicDirect = &endpoint
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	if k.closed {
		return ErrInternal
	}
	if !reflect.DeepEqual(host, k.host) {
		if !reflect.DeepEqual(host.LANPrefixes, k.host.LANPrefixes) || !slices.Equal(host.LAN, k.host.LAN) {
			k.networkEpoch++
		}
		k.host = host
		if !k.ownedHostEnabledLocked() {
			k.ownedHosts, k.ownedOnline = nil, nil
		}
		if !host.Sharing {
			k.platformRelay = nil
			k.switchHost, k.relayRequests, k.extraRelays = false, nil, nil
			k.stopHostSamplesLocked()
			k.hostChoiceUntil = time.Time{}
			k.hostRetryAt, k.hostRetryDelay = time.Time{}, 0
		}
		k.notifyLocked()
		k.signalPresence()
	}
	return nil
}

func validLAN(raw string) bool {
	ip, err := netip.ParseAddr(raw)
	if err != nil || ip.Zone() != "" || ip.Is4In6() {
		return false
	}
	return ip.IsGlobalUnicast()
}

func (k *Kernel) signalPresence() {
	select {
	case k.wakePresence <- struct{}{}:
	default:
	}
}

func (k *Kernel) SetSettings(patch SettingsPatch) (Settings, error) {
	k.mu.Lock()
	defer k.mu.Unlock()
	if k.closed {
		return Settings{}, ErrInternal
	}
	next := k.state
	if patch.AccountDirect != nil {
		next.Settings.AccountDirect = *patch.AccountDirect
	}
	if patch.ConfirmAccountDirect != nil {
		next.Settings.ConfirmAccountDirect = *patch.ConfirmAccountDirect
	}
	if next.Settings != k.state.Settings {
		if err := k.storeLocked(next); err != nil {
			return Settings{}, err
		}
		k.signalPresence()
	}
	settings := next.Settings
	settings.AccountDirect = k.directAllowedLocked()
	return settings, nil
}

func (k *Kernel) DismissNotice(id string) error {
	if id == "" {
		return ErrInvalid
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	if k.closed {
		return ErrInternal
	}
	next := k.state
	next.Notices = slices.DeleteFunc(slices.Clone(next.Notices), func(n Notice) bool { return n.ID == id })
	if len(next.Notices) == len(k.state.Notices) {
		return nil
	}
	return k.storeLocked(next)
}

func (k *Kernel) cleanupLocked(notice bool) error {
	k.resetWorkLocked()
	next := k.state.signedOut()
	k.directoryCheckedAt = time.Time{}
	k.noticeExpiry = 0
	if notice {
		k.addNoticeLocked(&next, "signedOut", "此设备已登出，请重新登录", k.clock.Now().Unix())
	}
	k.phase, k.login = LoggedOut, LoginSnapshot{Stage: "idle"}
	writeErr := k.storeLocked(next)
	if writeErr != nil {
		k.state = next
		k.refreshLocked()
		if err := os.Remove(k.store.path()); err == nil {
			writeErr = k.store.save(next)
		}
	}
	return writeErr
}

func (k *Kernel) addNoticeLocked(next *diskState, kind, text string, at int64) {
	k.noticeSeq++
	next.Notices = slices.Clone(next.Notices)
	next.Notices = append(next.Notices, newNotice(kind, text, at, k.noticeSeq))
	if len(next.Notices) > 64 {
		next.Notices = next.Notices[len(next.Notices)-64:]
	}
}
