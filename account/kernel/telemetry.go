package kernel

import (
	"context"
	"encoding/hex"
	"errors"
	"io"
	"net/http"
	"runtime"
	"strings"
	"time"

	"quietdesk/account/wire"
)

type telemetryState struct {
	cancel context.CancelFunc
	next   time.Time
	serial uint64
}

func (s *telemetryState) stop() {
	if s.cancel != nil {
		s.cancel()
	}
	*s = telemetryState{serial: s.serial + 1}
}

// A stale settings dialog cannot grant consent to a different owner. The
// revision is local, rotates on re-enabling and is never sent to the server.
type TelemetryPreference struct {
	Enabled    *bool  `json:"enabled"`
	Server     string `json:"server"`
	AccountID  string `json:"accountID"`
	DeviceUUID string `json:"deviceUUID"`
	Revision   string `json:"revision,omitempty"`
}
type TelemetryResult struct {
	Revision string `json:"revision,omitempty"`
}

func (k *Kernel) SetTelemetry(p TelemetryPreference) (TelemetryResult, error) {
	return k.setDiagnosticPreference(p, false)
}

func (k *Kernel) SetConnectionReports(p TelemetryPreference) (TelemetryResult, error) {
	return k.setDiagnosticPreference(p, true)
}

func (k *Kernel) setDiagnosticPreference(p TelemetryPreference, connections bool) (TelemetryResult, error) {
	k.mu.Lock()
	defer k.mu.Unlock()
	active, err := k.activeSessionLocked()
	if err != nil {
		return TelemetryResult{}, err
	}
	next := k.state
	revision, worker := &next.TelemetryRevision, &k.telemetry
	available, missing := next.Info.Features.ClientIncidents, "当前账号服务器未提供故障统计"
	if connections {
		revision, worker = &next.ConnectionReportRevision, &k.reports
		available, missing = next.Info.Features.ConnectionReports, "当前账号服务器未提供连接诊断"
	}
	if p.Enabled == nil || p.AccountID != active.accountID || p.Server != next.ServerURL ||
		p.DeviceUUID != active.identity.UUID || p.Revision != *revision {
		return TelemetryResult{}, ErrInvalid
	}
	if *p.Enabled && !available {
		return TelemetryResult{}, Error{string(wire.CodeNotAllowed), missing}
	}
	if *p.Enabled && *revision == "" {
		var id [16]byte
		if _, err := io.ReadFull(k.random, id[:]); err != nil {
			return TelemetryResult{}, err
		}
		*revision = hex.EncodeToString(id[:])
	} else if !*p.Enabled {
		*revision = ""
	}
	if *revision != p.Revision {
		if connections {
			next.PendingReports = nil
		}
		if err := k.storeLocked(next); err != nil {
			return TelemetryResult{}, err
		}
		worker.stop()
	}
	return TelemetryResult{Revision: *revision}, nil
}

func (k *Kernel) DiagnosticConsent() string {
	k.mu.Lock()
	defer k.mu.Unlock()
	if _, err := k.activeSessionLocked(); err != nil || !k.state.Info.Features.ClientIncidents || k.clock.Now().Before(k.telemetry.next) {
		return ""
	}
	return k.state.TelemetryRevision
}

func connectionIncident(op string, err error, version string) (wire.ClientIncident, bool) {
	e := wire.ClientIncident{Kind: "connectFailed", Stage: "connect", Role: "viewer", Version: strings.TrimPrefix(version, "v")}
	switch op {
	case "account.line.open", "relay.viewerTicket":
		e.Stage = "transport"
	case "relay.hostTicket":
		e.Role, e.Stage = "host", "transport"
	case "qdax.host.start":
		e.Role = "host"
	case "account.routes", "qdax.viewer.start", "session.begin":
	default:
		return e, false
	}
	if err == nil || errors.Is(err, context.Canceled) {
		return e, false
	}
	switch PublicError(err).Code {
	case "network":
		e.Reason = "network"
	case "unavailable", "relay_unavailable":
		e.Reason = "unavailable"
	case "internal":
		e.Reason = "internal"
	default:
		return e, false
	}
	if errors.Is(err, context.DeadlineExceeded) {
		e.Reason = "timeout"
	}
	switch runtime.GOARCH {
	case "amd64":
		e.Arch = "x64"
	case "arm64", "arm":
		e.Arch = runtime.GOARCH
	case "386":
		e.Arch = "x86"
	default:
		e.Arch = "unknown"
	}
	if !e.Valid() {
		e.Version = "unknown"
	}
	return e, e.Valid()
}

// Best effort. Never queue a backlog, wait in a connection callback or turn
// a diagnostics failure into an account/session error.
func (k *Kernel) NoteConnectionFailure(revision, op string, failure error) {
	k.mu.Lock()
	defer k.mu.Unlock()
	if k.closed || revision == "" || revision != k.state.TelemetryRevision || !k.state.Info.Features.ClientIncidents ||
		k.telemetry.cancel != nil || k.clock.Now().Before(k.telemetry.next) {
		return
	}
	item, ok := connectionIncident(op, failure, k.metadata.AppVersion)
	if !ok {
		return
	}
	k.telemetry.next = k.clock.Now().Add(10 * time.Minute)
	k.startLocked(func() { _ = k.SendIncident(k.ctx, revision, item) })
}

func (k *Kernel) SendIncident(caller context.Context, revision string, item wire.ClientIncident) error {
	if !item.Valid() || revision == "" {
		return ErrInvalid
	}
	k.mu.Lock()
	active, err := k.activeSessionLocked()
	if err != nil {
		k.mu.Unlock()
		return err
	}
	if k.telemetry.cancel != nil || revision != k.state.TelemetryRevision || !k.state.Info.Features.ClientIncidents {
		k.mu.Unlock()
		return Error{string(wire.CodeNotAllowed), "故障统计未启用、授权已变化或正在上报"}
	}
	ctx, stop := bindContext(active.ctx, caller)
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	k.telemetry.serial++
	serial := k.telemetry.serial
	k.telemetry.cancel = cancel
	k.mu.Unlock()
	defer stop()
	defer cancel()
	var result wire.OKResponse
	_, err = active.client.request(ctx, http.MethodPost, wire.ClientIncidentPath, item, &active.identity, &result)
	k.mu.Lock()
	defer k.mu.Unlock()
	if serial != k.telemetry.serial {
		return context.Canceled
	}
	k.telemetry.cancel = nil
	if err != nil {
		return err
	}
	if ctx.Err() != nil || !k.sessionCurrentLocked(active) || k.loggingOut || k.phase != LoggedIn ||
		k.state.TelemetryRevision != revision {
		return context.Canceled
	}
	if !result.OK {
		return ErrInternal
	}
	return nil
}
