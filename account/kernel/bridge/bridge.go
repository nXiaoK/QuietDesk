package bridge

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"io"
	"net/netip"
	"strings"
	"sync"

	"quietdesk/account/kernel"
	"quietdesk/account/wire"
)

const MaxRequestBytes = 1024 * 1024

type Request struct {
	ID     uint64          `json:"id"`
	Op     string          `json:"op"`
	Params json.RawMessage `json:"params"`
}

type Response struct {
	ID     uint64        `json:"id"`
	Result any           `json:"result,omitempty"`
	Error  *kernel.Error `json:"error,omitempty"`
}

type Bridge struct {
	wakeMu       sync.Mutex
	wakeSession  context.Context
	wakeAttempts map[string]ownerWakeAttempt
	mu           sync.Mutex
	options      kernel.Options
	current      *kernel.Kernel
	closed       bool
	assistGuest  *kernel.AssistGuest
	assistHandle uint64
	directoryMu  sync.Mutex
	directory    localDirectory
}

func New(options kernel.Options) *Bridge {
	options.StorageKey = nil
	return &Bridge{options: options}
}

type StartParams struct {
	StorageKey    string                      `json:"storageKey"`
	Device        kernel.DeviceMetadata       `json:"device"`
	DefaultServer string                      `json:"defaultServer"`
	Foreground    *bool                       `json:"foreground"`
	OutboundProxy *kernel.OutboundProxyConfig `json:"outboundProxy,omitempty"`
}

type StartResult struct {
	Rev uint64 `json:"rev"`
}

func (b *Bridge) Start(params StartParams) (StartResult, error) {
	const paddedKeyLength = 44
	if len(params.StorageKey) != paddedKeyLength || strings.ContainsAny(params.StorageKey, "\r\n") ||
		params.Foreground == nil {
		return StartResult{}, kernel.ErrInvalid
	}
	key, err := base64.StdEncoding.Strict().DecodeString(params.StorageKey)
	if err != nil || len(key) != 32 {
		return StartResult{}, kernel.ErrInvalid
	}
	defer clear(key)
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.closed || b.current != nil {
		return StartResult{}, kernel.ErrInvalid
	}
	opts := b.options
	if params.OutboundProxy != nil {
		opts.OutboundProxy = params.OutboundProxy
	}
	opts.StorageKey, opts.Device = key, params.Device
	opts.DefaultServer, opts.Foreground = params.DefaultServer, *params.Foreground
	instance, err := kernel.Open(opts)
	if err != nil {
		return StartResult{}, err
	}
	b.current = instance
	return StartResult{Rev: instance.Snapshot().Rev}, nil
}

func (b *Bridge) Close() {
	b.mu.Lock()
	current, guest := b.current, b.assistGuest
	b.closed = true
	b.current, b.assistGuest = nil, nil
	b.mu.Unlock()
	if guest != nil {
		guest.Close()
	}
	if current != nil {
		current.Close()
	}
}

func (b *Bridge) DispatchJSON(ctx context.Context, data []byte) []byte {
	var request Request
	if len(data) > MaxRequestBytes || json.Unmarshal(data, &request) != nil {
		return marshalResponse(reply(request.ID, nil, kernel.ErrInvalid))
	}
	return marshalResponse(b.Dispatch(ctx, request))
}

func marshalResponse(response Response) []byte {
	data, err := json.Marshal(response)
	if err == nil {
		return data
	}
	failure, _ := json.Marshal(reply(response.ID, nil, kernel.ErrInternal))
	return failure
}

func reply(id uint64, result any, err error) Response {
	if err != nil {
		public := kernel.PublicError(err)
		return Response{ID: id, Error: &public}
	}
	return Response{ID: id, Result: result}
}

func (b *Bridge) Dispatch(ctx context.Context, request Request) Response {
	if request.ID == 0 || request.Op == "" {
		return reply(request.ID, nil, kernel.ErrInvalid)
	}
	if request.Op == "account.start" {
		var params StartParams
		if err := read(request.Params, &params); err != nil {
			return reply(request.ID, nil, err)
		}
		result, err := b.Start(params)
		return reply(request.ID, result, err)
	}

	b.mu.Lock()
	current := b.current
	b.mu.Unlock()
	if current == nil {
		return reply(request.ID, nil, kernel.Error{Code: "not_started", Message: "账号内核尚未启动"})
	}
	if request.Op == "directory.wake" {
		result, err := b.deviceWake(ctx, current, request)
		return reply(request.ID, result, err)
	}
	if strings.HasPrefix(request.Op, "directory.book.") {
		result, err := b.deviceDirectory(ctx, current, request)
		return reply(request.ID, result, err)
	}
	if strings.HasPrefix(request.Op, "assist.") {
		result, err := b.dispatchAssist(ctx, current, request)
		return reply(request.ID, result, err)
	}
	if request.Op == "machine.owner" {
		request.Op = "account.machines.manage"
	}
	if strings.HasPrefix(request.Op, "wake.") || strings.HasPrefix(request.Op, "machine.") {
		result, err := dispatchMachine(ctx, current, request)
		return reply(request.ID, result, err)
	}
	var consent string
	switch request.Op {
	case "account.routes", "account.line.open", "relay.viewerTicket", "qdax.viewer.start", "session.begin", "relay.hostTicket", "qdax.host.start":
		consent = current.DiagnosticConsent()
	}
	result, err := dispatch(ctx, current, request)
	if consent != "" && err != nil && ctx.Err() == nil {
		current.NoteConnectionFailure(consent, request.Op, err)
	}
	return reply(request.ID, result, err)
}

type ok struct {
	OK bool `json:"ok"`
}

type accepted struct {
	Accepted bool `json:"accepted"`
}

func read(raw json.RawMessage, output any) error {
	raw = bytes.TrimSpace(raw)
	if len(raw) == 0 {
		raw = []byte("{}")
	}
	if raw[0] != '{' || json.Unmarshal(raw, output) != nil {
		return kernel.ErrInvalid
	}
	return nil
}

func dispatch(ctx context.Context, k *kernel.Kernel, request Request) (any, error) {
	switch request.Op {
	case "account.state":
		var params struct {
			Since *uint64 `json:"since"`
		}
		if err := read(request.Params, &params); err != nil {
			return nil, err
		}
		snapshot := k.Snapshot()
		if params.Since != nil && *params.Since == snapshot.Rev {
			return struct {
				Rev       uint64 `json:"rev"`
				Unchanged bool   `json:"unchanged"`
			}{snapshot.Rev, true}, nil
		}
		return snapshot, nil
	case "account.setForeground":
		var params struct {
			Foreground *bool `json:"foreground"`
		}
		if err := read(request.Params, &params); err != nil || params.Foreground == nil {
			return nil, kernel.ErrInvalid
		}
		return ok{true}, k.SetForeground(*params.Foreground)
	case "account.networkChanged":
		return ok{true}, k.NetworkChanged()
	case "account.server.set":
		var params struct {
			URL         string `json:"url"`
			Fingerprint string `json:"fingerprint"`
		}
		if err := read(request.Params, &params); err != nil {
			return nil, err
		}
		return k.SetServer(ctx, params.URL, params.Fingerprint)
	case "account.server.clear":
		return empty(request, k.ClearServer)
	case "account.login.password":
		var params kernel.PasswordLogin
		if err := read(request.Params, &params); err != nil {
			return nil, err
		}
		return accepted{true}, k.LoginPassword(params)
	case "account.login.link":
		var params struct {
			Link string `json:"link"`
		}
		if err := read(request.Params, &params); err != nil {
			return nil, err
		}
		return accepted{true}, k.LoginLink(params.Link)
	case "account.login.deviceCode":
		if err := read(request.Params, &struct{}{}); err != nil {
			return nil, err
		}
		return k.LoginDeviceCode(ctx)
	case "account.login.cancel":
		return empty(request, k.CancelLogin)
	case "account.logout":
		return empty(request, func() error { return k.Logout(ctx) })
	case "account.browserHost":
		var params struct {
			Server  string                  `json:"server"`
			Device  string                  `json:"device"`
			Request wire.BrowserHostRequest `json:"request"`
		}
		if err := read(request.Params, &params); err != nil {
			return nil, err
		}
		return k.BrowserHost(ctx, params.Server, params.Device, params.Request)
	case "account.sessionNotes":
		var params struct {
			Server         string                   `json:"server"`
			Account        string                   `json:"account"`
			Device         string                   `json:"device"`
			DirectoryEpoch *uint64                  `json:"directoryEpoch,omitempty"`
			Request        wire.SessionNotesRequest `json:"request"`
		}
		if err := read(request.Params, &params); err != nil {
			return nil, err
		}
		return k.SessionNotesAtEpoch(ctx, params.Server, params.Account, params.Device, params.DirectoryEpoch, params.Request)
	case "account.addressBook.scope":
		if err := read(request.Params, &struct{}{}); err != nil {
			return nil, err
		}
		return k.AddressBookScope()
	case "account.addressBook.pull":
		var params wire.AddressBookPullRequest
		if err := read(request.Params, &params); err != nil {
			return nil, err
		}
		return k.PullAddressBook(ctx, params)
	case "account.addressBook.write":
		var params wire.AddressBookWriteRequest
		if err := read(request.Params, &params); err != nil {
			return nil, err
		}
		return k.WriteAddressBook(ctx, params)
	case "account.machines.manage":
		var params wire.ManagedMachineOwnerRequest
		if err := read(request.Params, &params); err != nil {
			return nil, err
		}
		return k.ManageMachine(ctx, params)
	case "account.devices.rename":
		var params struct {
			UUID string `json:"uuid"`
			Name string `json:"name"`
		}
		if err := read(request.Params, &params); err != nil {
			return nil, err
		}
		return ok{true}, k.RenameDevice(ctx, params.UUID, params.Name)
	case "account.devices.remove":
		var params struct {
			UUID string `json:"uuid"`
		}
		if err := read(request.Params, &params); err != nil {
			return nil, err
		}
		return ok{true}, k.RemoveDevice(ctx, params.UUID)
	case "account.enroll.createLink":
		if err := read(request.Params, &struct{}{}); err != nil {
			return nil, err
		}
		return k.CreateEnrollmentLink(ctx)
	case "account.enroll.lookup":
		var params struct {
			UserCode string `json:"userCode"`
		}
		if err := read(request.Params, &params); err != nil {
			return nil, err
		}
		return k.LookupEnrollment(ctx, params.UserCode)
	case "account.enroll.approve":
		var params struct {
			UserCode string `json:"userCode"`
			Approve  *bool  `json:"approve"`
		}
		if err := read(request.Params, &params); err != nil || params.Approve == nil {
			return nil, kernel.ErrInvalid
		}
		return ok{true}, k.ApproveEnrollment(ctx, params.UserCode, *params.Approve)
	case "account.approvals":
		if err := read(request.Params, &struct{}{}); err != nil {
			return nil, err
		}
		return k.DeviceApprovals(ctx)
	case "account.approval.decide":
		var params struct {
			ID      string `json:"id"`
			Approve *bool  `json:"approve"`
		}
		if err := read(request.Params, &params); err != nil || params.Approve == nil {
			return nil, kernel.ErrInvalid
		}
		return ok{true}, k.DecideDeviceApproval(ctx, params.ID, *params.Approve)
	case "account.webLink":
		if err := read(request.Params, &struct{}{}); err != nil {
			return nil, err
		}
		url, err := k.WebLink(ctx)
		return struct {
			URL string `json:"url"`
		}{url}, err
	case "account.settings.set":
		var params kernel.SettingsPatch
		if err := read(request.Params, &params); err != nil {
			return nil, err
		}
		return k.SetSettings(params)
	case "idconnect.set":
		var params kernel.IDConnectPatch
		if err := read(request.Params, &params); err != nil {
			return nil, err
		}
		return k.SetIDConnect(params)
	case "idconnect.setPassword":
		var params struct {
			Password *string `json:"password"`
		}
		if err := read(request.Params, &params); err != nil || params.Password == nil {
			return nil, kernel.ErrInvalid
		}
		return ok{true}, k.SetIDPassword(*params.Password)
	case "idconnect.refreshCode":
		if err := read(request.Params, &struct{}{}); err != nil {
			return nil, err
		}
		code, err := k.RefreshIDCode()
		return struct {
			Code string `json:"code"`
		}{code}, err
	case "idconnect.lists":
		if err := read(request.Params, &struct{}{}); err != nil {
			return nil, err
		}
		return k.IDConnectLists()
	case "idconnect.list.mode":
		var params struct {
			Mode string `json:"mode"`
		}
		if err := read(request.Params, &params); err != nil {
			return nil, err
		}
		return k.SetIDListMode(params.Mode)
	case "idconnect.list.add", "idconnect.list.remove":
		var params kernel.IDListUpdate
		if err := read(request.Params, &params); err != nil {
			return nil, err
		}
		if request.Op == "idconnect.list.add" {
			return k.AddIDListEntry(params)
		}
		return k.RemoveIDListEntry(params)
	case "idconnect.list.blockVisit":
		var params struct {
			ID string `json:"id"`
		}
		if err := read(request.Params, &params); err != nil {
			return nil, err
		}
		return k.BlockIDVisitor(params.ID)
	case "account.notices.dismiss":
		var params struct {
			ID string `json:"id"`
		}
		if err := read(request.Params, &params); err != nil {
			return nil, err
		}
		return ok{true}, k.DismissNotice(params.ID)
	case "account.host.set":
		var params struct {
			WindowsDesktopUnavailable bool                       `json:"windowsDesktopUnavailable"`
			Sharing                   *bool                      `json:"sharing"`
			Port                      *int                       `json:"port"`
			UDP                       *bool                      `json:"udp"`
			LAN                       *[]string                  `json:"lan"`
			LANPrefixes               []netip.Prefix             `json:"lanPrefixes"`
			PublicDirect              *wire.PublicDirectEndpoint `json:"publicDirect"`
		}
		if err := read(request.Params, &params); err != nil || params.Sharing == nil || params.Port == nil ||
			params.UDP == nil || params.LAN == nil {
			return nil, kernel.ErrInvalid
		}
		return ok{true}, k.SetHost(kernel.HostStatus{Sharing: *params.Sharing, Port: *params.Port, UDP: *params.UDP,
			LAN: *params.LAN, LANPrefixes: params.LANPrefixes, PublicDirect: params.PublicDirect, WindowsDesktopUnavailable: params.WindowsDesktopUnavailable})
	case "account.line.login":
		var params struct {
			Line string `json:"line"`
		}
		if err := read(request.Params, &params); err != nil {
			return nil, kernel.ErrInvalid
		}
		return ok{true}, k.StartLineLogin(params.Line)
	case "account.line.setEnabled":
		var params struct {
			Line    string `json:"line"`
			Enabled *bool  `json:"enabled"`
		}
		if err := read(request.Params, &params); err != nil || params.Enabled == nil {
			return nil, kernel.ErrInvalid
		}
		return ok{true}, k.SetLineEnabled(params.Line, *params.Enabled)
	case "account.platformRelay.setEnabled":
		var params struct {
			Node    string `json:"node"`
			Enabled *bool  `json:"enabled"`
		}
		if err := read(request.Params, &params); err != nil || params.Enabled == nil {
			return nil, kernel.ErrInvalid
		}
		return ok{true}, k.SetPlatformRelayEnabled(params.Node, *params.Enabled)
	case "account.publicNetwork.set":
		var params struct {
			Mode        string `json:"mode"`
			FixedNodeID string `json:"fixedNodeID"`
		}
		if err := read(request.Params, &params); err != nil {
			return nil, kernel.ErrInvalid
		}
		return k.SetPublicNetworkMode(params.Mode, params.FixedNodeID)
	case "account.dialBack.check":
		var params struct {
			UUID     string                    `json:"uuid"`
			Endpoint wire.PublicDirectEndpoint `json:"endpoint"`
		}
		if err := read(request.Params, &params); err != nil {
			return nil, err
		}
		return ok{k.MatchesDialBackEndpoint(params.UUID, params.Endpoint)}, nil
	case "account.routes":
		var params struct {
			UUID         string `json:"uuid"`
			NID          *int   `json:"nid"`
			TicketRelay  bool   `json:"ticketRelay"`
			Stage        string `json:"stage"`
			PublicDirect bool   `json:"publicDirect"`
		}
		if err := read(request.Params, &params); err != nil {
			return nil, err
		}
		if (params.UUID == "") == (params.NID == nil) {
			return nil, kernel.ErrInvalid
		}
		if params.NID != nil {
			return k.InitialRouteBatchByNIDWithPublicDirect(ctx, *params.NID, params.TicketRelay, params.Stage, params.PublicDirect)
		}
		return k.RouteBatchWithPublicDirect(ctx, params.UUID, params.TicketRelay, params.Stage, params.PublicDirect)
	case "account.line.open":
		var params struct {
			Line    string `json:"line"`
			IP      string `json:"ip"`
			Port    int    `json:"port"`
			Session string `json:"session"`
		}
		if err := read(request.Params, &params); err != nil {
			return nil, err
		}
		return k.LineOpenForSession(params.Line, params.IP, params.Port, params.Session)
	case "account.line.path":
		var params struct {
			LocalPort int `json:"localPort"`
		}
		if err := read(request.Params, &params); err != nil {
			return nil, err
		}
		return k.LinePath(params.LocalPort)
	case "account.line.close":
		var params struct {
			LocalPort int `json:"localPort"`
		}
		if err := read(request.Params, &params); err != nil {
			return nil, err
		}
		return ok{true}, k.LineClose(params.LocalPort)
	case "account.organization.list":
		var params wire.OrganizationListRequest
		if err := read(request.Params, &params); err != nil {
			return nil, err
		}
		return k.ListOrganizationDirectory(ctx, params)
	case "account.organization.registerDevice":
		var params struct {
			OrganizationID string  `json:"organizationId"`
			DirectoryEpoch *uint64 `json:"directoryEpoch"`
		}
		if err := read(request.Params, &params); err != nil {
			return nil, err
		}
		if params.DirectoryEpoch == nil {
			return nil, kernel.ErrInvalid
		}
		return k.RegisterOrganizationDevice(ctx, params.OrganizationID, *params.DirectoryEpoch)
	case "account.organization.route":
		var params wire.OrganizationDeviceReference
		if err := read(request.Params, &params); err != nil {
			return nil, err
		}
		return k.OrganizationRoutes(ctx, params)
	case "account.organization.hostAccess":
		var params struct {
			DirectoryEpoch *uint64 `json:"directoryEpoch,omitempty"`
		}
		if err := read(request.Params, &params); err != nil {
			return nil, err
		}
		return k.ManagedHostAccessAtEpoch(ctx, params.DirectoryEpoch)
	case "account.organization.policy.read":
		var params wire.OrganizationPolicyRead
		if err := read(request.Params, &params); err != nil {
			return nil, err
		}
		return k.ReadOrganizationPolicy(ctx, params)
	case "account.organization.policy.write":
		var params wire.OrganizationPolicyWrite
		if err := read(request.Params, &params); err != nil {
			return nil, err
		}
		return k.WriteOrganizationPolicy(ctx, params)
	case "qdax.viewer.organization":
		var params wire.OrganizationGrantIssue
		if err := read(request.Params, &params); err != nil {
			return nil, err
		}
		return k.ViewerStartOrganization(ctx, params)
	case "qdax.host.organizationEnded":
		var params wire.OrganizationGrantEnd
		if err := read(request.Params, &params); err != nil {
			return nil, err
		}
		return struct{}{}, k.ReportOrganizationEnd(ctx, params)
	case "qdax.host.organizationActive":
		var params struct {
			Credential    string `json:"credential"`
			IdleChallenge string `json:"idleChallenge,omitempty"`
		}
		if err := read(request.Params, &params); err != nil || !wire.ValidUUID(params.Credential) || (params.IdleChallenge != "" && !wire.ValidUUID(params.IdleChallenge)) {
			return nil, kernel.ErrInvalid
		}
		return k.OrganizationCredentialIdleStatus(ctx, params.Credential, params.IdleChallenge), nil
	case "qdax.viewer.start":
		var params struct {
			UnattendedPIN *string `json:"unattendedPIN"`
			Mode          string  `json:"mode"`
			UUID          string  `json:"uuid"`
			NID           int     `json:"nid"`
			Secret        string  `json:"secret"`
			Session       string  `json:"session"`
		}
		if err := read(request.Params, &params); err != nil {
			return nil, err
		}
		if params.Mode == "code" {
			if params.UUID != "" || params.UnattendedPIN != nil {
				return nil, kernel.ErrInvalid
			}
			return k.ViewerStartID(params.NID, params.Secret, params.Session)
		}
		if params.NID != 0 || params.Secret != "" || params.Session != "" {
			return nil, kernel.ErrInvalid
		}
		return k.ViewerStartWithPIN(params.Mode, params.UUID, params.UnattendedPIN)
	case "session.begin":
		var params struct {
			Session string `json:"session"`
			Role    string `json:"role"`
			Route   string `json:"route"`
		}
		if err := read(request.Params, &params); err != nil {
			return nil, err
		}
		return ok{true}, k.BeginIDSession(ctx, params.Session, params.Role, params.Route)
	case "session.claimTrusted":
		var params struct {
			UUID      string `json:"uuid"`
			AccountID string `json:"accountID"`
		}
		if err := read(request.Params, &params); err != nil {
			return nil, err
		}
		session, err := k.ClaimTrustedID(ctx, params.UUID, params.AccountID)
		return struct {
			Session string `json:"session"`
		}{session}, err
	case "session.end":
		var params struct {
			Session string             `json:"session"`
			Result  wire.SessionResult `json:"result"`
			Seconds int64              `json:"seconds"`
		}
		if err := read(request.Params, &params); err != nil {
			return nil, err
		}
		return ok{true}, k.EndIDSession(ctx, params.Session, params.Result, params.Seconds)
	case "session.flushEnd":
		var params struct {
			Session string `json:"session"`
		}
		if err := read(request.Params, &params); err != nil {
			return nil, err
		}
		return ok{true}, k.CompleteIDRejection(params.Session)
	case "relay.nodes", "relay.switch", "relay.extraHostTicket", "relay.extraHostStatus":
		var params struct {
			UUID       string  `json:"uuid"`
			Node       string  `json:"node"`
			Online     *bool   `json:"online"`
			RelayEpoch *uint64 `json:"relayEpoch"`
		}
		if err := read(request.Params, &params); err != nil {
			return nil, err
		}
		switch request.Op {
		case "relay.nodes":
			return k.RelayNodes(ctx, params.UUID)
		case "relay.switch":
			return k.SwitchRelay(ctx, params.UUID, params.Node)
		case "relay.extraHostTicket":
			return k.ExtraHostTicket(ctx, params.Node)
		default:
			if params.Online == nil {
				return nil, kernel.ErrInvalid
			}
			return ok{true}, k.ExtraHostStatusAtEpoch(params.Node, *params.Online, params.RelayEpoch)
		}
	case "relay.hostTicket":
		if err := read(request.Params, &struct{}{}); err != nil {
			return nil, err
		}
		return k.HostTicket(ctx)
	case "relay.preferHost":
		var params struct {
			Current   string `json:"current"`
			Preferred string `json:"preferred"`
		}
		if err := read(request.Params, &params); err != nil {
			return nil, err
		}
		return k.PreferHostRelay(ctx, params.Current, params.Preferred)
	case "relay.viewerTicket":
		var params struct {
			UUID    string `json:"uuid"`
			Session string `json:"session"`
			Attempt string `json:"relayAttempt"`
			Purpose string `json:"purpose"`
			Node    string `json:"node"`
		}
		if err := read(request.Params, &params); err != nil {
			return nil, err
		}
		if params.Attempt != "" || params.Purpose != "" || params.Node != "" {
			return k.ViewerSelectedTicket(ctx, params.UUID, params.Session, params.Attempt, params.Purpose, params.Node)
		}
		return k.ViewerTicket(ctx, params.UUID, params.Session)
	case "relay.hostStatus":
		var params struct {
			Node       string  `json:"node"`
			Online     *bool   `json:"online"`
			Switchable bool    `json:"switchable"`
			RelayEpoch *uint64 `json:"relayEpoch"`
		}
		if err := read(request.Params, &params); err != nil || params.Online == nil {
			return nil, kernel.ErrInvalid
		}
		return ok{true}, k.RelayHostStatusAtEpoch(params.Node, *params.Online, params.Switchable, params.RelayEpoch)
	case "qdax.host.start":
		if err := read(request.Params, &struct{}{}); err != nil {
			return nil, err
		}
		return k.HostStart()
	case "qdax.viewer.step", "qdax.host.step":
		var params struct {
			Session string `json:"session"`
			Recv    string `json:"recv"`
		}
		if err := read(request.Params, &params); err != nil || params.Session == "" {
			return nil, kernel.ErrInvalid
		}
		frame, err := decodeExchangeFrame(params.Recv)
		if err != nil {
			return nil, err
		}
		defer clear(frame)
		if request.Op == "qdax.viewer.step" {
			return k.ViewerStep(ctx, params.Session, frame)
		}
		return k.HostStep(ctx, params.Session, frame)
	case "qdax.host.finish":
		var params struct {
			Rejection  wire.ExchangeReason        `json:"rejection"`
			Session    string                     `json:"session"`
			Allow      *bool                      `json:"allow"`
			Credential *kernel.ExchangeCredential `json:"cred"`
		}
		if err := read(request.Params, &params); err != nil || params.Session == "" || params.Allow == nil {
			return nil, kernel.ErrInvalid
		}
		if params.Credential != nil {
			defer clear(params.Credential.Key)
		}
		return k.HostFinishWithRejection(ctx, params.Session, *params.Allow, params.Credential, params.Rejection)
	case "qdax.cancel":
		var params struct {
			Session string `json:"session"`
		}
		if err := read(request.Params, &params); err != nil || params.Session == "" {
			return nil, kernel.ErrInvalid
		}
		k.CancelExchange(params.Session)
		return ok{true}, nil

	case "account.connectionReports.submit":
		var params struct {
			Revision string                `json:"revision"`
			Report   wire.ConnectionReport `json:"report"`
		}
		decoder := json.NewDecoder(bytes.NewReader(request.Params))
		decoder.DisallowUnknownFields()
		if decoder.Decode(&params) != nil || decoder.Decode(new(any)) != io.EOF {
			return nil, kernel.ErrInvalid
		}
		if err := k.QueueConnectionReport(params.Revision, params.Report); err != nil {
			return nil, err
		}
		return ok{true}, nil
	case "account.telemetry.set", "account.connectionReports.set":
		var params kernel.TelemetryPreference
		if err := read(request.Params, &params); err != nil {
			return nil, err
		}
		if request.Op == "account.connectionReports.set" {
			return k.SetConnectionReports(params)
		}
		return k.SetTelemetry(params)
	case "account.telemetry.send":
		var params struct {
			Revision string              `json:"revision"`
			Incident wire.ClientIncident `json:"incident"`
		}
		if err := read(request.Params, &params); err != nil {
			return nil, err
		}
		if err := k.SendIncident(ctx, params.Revision, params.Incident); err != nil {
			return nil, err
		}
		return ok{true}, nil
	case "report.submit":
		var params wire.ReportRequest
		if err := read(request.Params, &params); err != nil {
			return nil, err
		}
		return k.SubmitReport(ctx, params)
	case "account.session.report":
		var params wire.SessionAuditRequest
		if err := read(request.Params, &params); err != nil {
			return nil, err
		}
		return ok{true}, k.ReportSession(params)
	default:
		return nil, kernel.ErrInvalid
	}
}

func empty(request Request, operation func() error) (any, error) {
	if err := read(request.Params, &struct{}{}); err != nil {
		return nil, err
	}
	return ok{true}, operation()
}

func decodeExchangeFrame(encoded string) ([]byte, error) {
	if len(encoded) == 0 || len(encoded) > base64.StdEncoding.EncodedLen(wire.MaxExchangeFrameBytes) ||
		strings.ContainsAny(encoded, "\r\n") {
		return nil, kernel.ErrInvalid
	}
	data, err := base64.StdEncoding.Strict().DecodeString(encoded)
	if err != nil || len(data) == 0 || len(data) > wire.MaxExchangeFrameBytes {
		return nil, kernel.ErrInvalid
	}
	return data, nil
}
