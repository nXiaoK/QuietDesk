package kernel

import (
	"context"
	"errors"
	"net/http"
	"strings"
	"unicode"

	"quietdesk/account/wire"
)

func (k *Kernel) RelayHub(ctx context.Context, req wire.RelayHubRequest) (wire.RelayHub, error) {
	return k.RelayHubForLogin(ctx, req, nil)
}

func (k *Kernel) RelayHubForLogin(ctx context.Context, req wire.RelayHubRequest, scope *LoginScope) (wire.RelayHub, error) {
	return k.hubRequest(ctx, scope, "/relay/hub", req, req.Action != "read")
}

// CheckInForLogin binds the click to the login that displayed the offer.
// The service derives all reward inputs from that authenticated session.
func (k *Kernel) CheckInForLogin(ctx context.Context, scope *LoginScope) (wire.RelayHub, error) {
	if scope == nil {
		return wire.RelayHub{}, ErrInvalid
	}
	return k.hubRequest(ctx, scope, "/checkin", wire.EmptyRequest{}, true)
}

func (k *Kernel) hubRequest(ctx context.Context, scope *LoginScope, path string, body any, changed bool) (wire.RelayHub, error) {
	var out wire.RelayHub
	k.mu.Lock()
	s, err := k.scopedSessionLocked(scope)
	k.mu.Unlock()
	if err != nil {
		return out, err
	}
	if err = k.deviceRequest(ctx, s, http.MethodPost, path, body, &out); err != nil {
		var api *serviceError
		if path != "/checkin" || !errors.As(err, &api) || api.reply.Error.Code != wire.CodeReplay || api.reply.Error.ReasonCode != "already_signed" {
			return wire.RelayHub{}, err
		}
		// Another client may have claimed since the last hub read. Refresh
		// that same login without ever retrying the write.
		return k.RelayHubForLogin(ctx, wire.RelayHubRequest{Action: "read"}, scope)
	}
	if !validHub(out) || path == "/checkin" && (out.CheckIn == nil || !out.CheckIn.Signed) {
		return wire.RelayHub{}, ErrInvalid
	}
	if changed {
		k.mu.Lock()
		if k.sessionCurrentLocked(s) && k.inventoryChanged != nil {
			close(k.inventoryChanged)
			k.inventoryChanged = nil
		}
		k.mu.Unlock()
	}
	return out, nil
}

func validHub(h wire.RelayHub) bool {
	if h.CheckIn != nil && !validCheckIn(*h.CheckIn, h.Updated) {
		return false
	}
	if (h.PriorityRevision == nil) != (h.QualityFirst == nil) || h.PriorityRevision != nil && *h.PriorityRevision < 0 {
		return false
	}
	if h.Updated <= 0 || h.Available < 0 || h.Held < 0 || h.Earned < 0 || h.Spent < 0 || h.PlatformDaily < 0 || h.PlatformRemaining < 0 || h.PlatformRemaining > h.PlatformDaily || h.Preferences.Threshold <= 0 || h.Preferences.Threshold > 1<<40 || h.Preferences.Revision < 0 || h.ConsumptionRevision < 0 || h.Plaza == nil || len(h.Plaza) > 256 || h.Mine == nil || len(h.Mine) > wire.MaxRelayConfigs || h.Leaders == nil || len(h.Leaders) > 10 {
		return false
	}
	label := func(v string) bool { return len(v) <= 160 && !strings.ContainsFunc(v, unicode.IsControl) }
	percent := func(v *int) bool { return v == nil || *v >= 0 && *v <= 1000 }
	seen := make(map[string]bool)
	if !label(h.Preferences.Region) {
		return false
	}
	for _, n := range h.Mine {
		if !wire.ValidRelayNodeID(n.ID) || seen[n.ID] || !wire.ValidRelayConfigName(n.Name) || !label(n.Region) || n.Revision < 0 {
			return false
		}
		if !label(n.Carrier) || !percent(n.Load) || n.RTT != nil && (*n.RTT < 1 || *n.RTT > 15000000) || n.Checked < 0 || n.Kbps < 0 || n.Monthly < 0 || n.Committed < 0 || n.Concurrent < 0 || n.StartMinute < 0 || n.StartMinute >= 1440 || n.EndMinute < 0 || n.EndMinute >= 1440 || !n.Registered && (n.Shared || n.CanProbe) {
			return false
		}
		switch n.State {
		case "private", "pending", "ready", "blocked", "paused", "offline":
		default:
			return false
		}
		seen[n.ID] = true
	}
	for _, n := range h.Plaza {
		if !wire.ValidRelayNodeID(n.ID) || seen[n.ID] || !wire.ValidRelayConfigName(n.Nickname) || !label(n.Region) || !label(n.Carrier) || !percent(n.Week) || !percent(n.Month) || !percent(n.Load) || n.RTT != nil && (*n.RTT < 1 || *n.RTT > 15000000) {
			return false
		}
		seen[n.ID] = true
	}
	for _, l := range h.Leaders {
		if l.Bytes < 1 || len(l.Alias) != 10 || strings.Trim(l.Alias, "0123456789abcdef") != "" {
			return false
		}
	}
	return true
}
