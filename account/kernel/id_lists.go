package kernel

import (
	"slices"
	"strings"

	"quietdesk/account/wire"
)

const (
	maxIDListEntries = 200
	maxIDVisitors    = 20
)

type IDListTarget struct {
	Kind      string `json:"kind"`
	AccountID string `json:"accountID,omitempty"`
	DeviceID  int    `json:"deviceID,omitempty"`
}

type IDListEntry struct {
	IDListTarget
	Label   string `json:"label"`
	AddedAt int64  `json:"addedAt"`
}

type IDListUpdate struct {
	IDListTarget
	List  string `json:"list"`
	Label string `json:"label,omitempty"`
}

type IDLists struct {
	Mode      string        `json:"mode"`
	Blacklist []IDListEntry `json:"blacklist"`
	Whitelist []IDListEntry `json:"whitelist"`
}

type IDVisitor struct {
	ID          string `json:"id"`
	AccountID   string `json:"accountID"`
	AccountName string `json:"accountName"`
	DeviceID    int    `json:"deviceID"`
	DeviceName  string `json:"deviceName"`
	At          int64  `json:"at"`
	Result      string `json:"result"`
}

const (
	visitPending   = "pending"
	visitBlocked   = "blocked"
	visitLocked    = "locked"
	visitBadSecret = "bad_secret"
	visitApproved  = "approved"
	visitDenied    = "denied"
	visitExpired   = "expired"
)

func validListMode(mode string) bool {
	return mode == "none" || mode == "blacklist" || mode == "whitelist"
}

func (target IDListTarget) valid() bool {
	switch target.Kind {
	case "account":
		return wire.ValidUUID(target.AccountID) && target.DeviceID == 0
	case "device":
		return target.AccountID == "" && wire.ValidNID(target.DeviceID)
	default:
		return false
	}
}

func (lists IDLists) mode() string {
	if lists.Mode == "" {
		return "none"
	}
	return lists.Mode
}

func (lists IDLists) snapshot() IDLists {
	return IDLists{Mode: lists.mode(), Blacklist: append([]IDListEntry{}, lists.Blacklist...),
		Whitelist: append([]IDListEntry{}, lists.Whitelist...)}
}

func (lists *IDLists) entries(name string) *[]IDListEntry {
	switch name {
	case "blacklist":
		return &lists.Blacklist
	case "whitelist":
		return &lists.Whitelist
	default:
		return nil
	}
}

func (lists IDLists) allows(account string, nid int) bool {
	mode := lists.mode()
	entries := lists.entries(mode)
	if entries == nil {
		return true
	}
	matched := slices.ContainsFunc(*entries, func(entry IDListEntry) bool {
		return entry.Kind == "account" && entry.AccountID == account ||
			entry.Kind == "device" && entry.DeviceID == nid
	})
	return matched == (mode == "whitelist")
}

func (k *Kernel) IDConnectLists() (IDLists, error) {
	k.mu.Lock()
	defer k.mu.Unlock()
	if !k.canSetIDLocked() {
		return IDLists{}, ErrNotLogged
	}
	return k.state.idSettings().Lists.snapshot(), nil
}

func (k *Kernel) SetIDListMode(mode string) (IDLists, error) {
	if !validListMode(mode) {
		return IDLists{}, ErrInvalid
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	if !k.canSetIDLocked() {
		return IDLists{}, ErrNotLogged
	}
	next := k.state.idSettings()
	if next.Lists.mode() == mode {
		return next.Lists.snapshot(), nil
	}
	next.Lists.Mode = mode
	if err := k.setIDLocked(next); err != nil {
		return IDLists{}, err
	}
	return next.Lists.snapshot(), nil
}

func (k *Kernel) AddIDListEntry(input IDListUpdate) (IDLists, error) {
	input.Label = strings.TrimSpace(input.Label)
	if !input.IDListTarget.valid() || input.Label != "" && !wire.ValidDeviceName(input.Label) {
		return IDLists{}, ErrInvalid
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	if !k.canSetIDLocked() {
		return IDLists{}, ErrNotLogged
	}
	return k.addIDListEntryLocked(input)
}

func (k *Kernel) addIDListEntryLocked(input IDListUpdate) (IDLists, error) {
	next := k.state.idSettings()
	entries := next.Lists.entries(input.List)
	if entries == nil {
		return IDLists{}, ErrInvalid
	}
	index := slices.IndexFunc(*entries, func(e IDListEntry) bool { return e.IDListTarget == input.IDListTarget })
	if index >= 0 {
		if input.Label == "" || (*entries)[index].Label == input.Label {
			return next.Lists.snapshot(), nil
		}
		list := slices.Clone(*entries)
		list[index].Label = input.Label
		*entries = list
	} else {
		if len(*entries) >= maxIDListEntries {
			return IDLists{}, Error{string(wire.CodeQuotaExceeded), "此名单已达到 200 项上限"}
		}
		*entries = append(slices.Clone(*entries), IDListEntry{
			IDListTarget: input.IDListTarget, Label: input.Label, AddedAt: k.client.now().Unix(),
		})
	}
	if err := k.setIDLocked(next); err != nil {
		return IDLists{}, err
	}
	return next.Lists.snapshot(), nil
}

func (k *Kernel) RemoveIDListEntry(input IDListUpdate) (IDLists, error) {
	if !input.IDListTarget.valid() {
		return IDLists{}, ErrInvalid
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	if !k.canSetIDLocked() {
		return IDLists{}, ErrNotLogged
	}
	next := k.state.idSettings()
	entries := next.Lists.entries(input.List)
	if entries == nil {
		return IDLists{}, ErrInvalid
	}
	index := slices.IndexFunc(*entries, func(e IDListEntry) bool { return e.IDListTarget == input.IDListTarget })
	if index < 0 {
		return next.Lists.snapshot(), nil
	}
	*entries = slices.Delete(slices.Clone(*entries), index, index+1)
	if err := k.setIDLocked(next); err != nil {
		return IDLists{}, err
	}
	return next.Lists.snapshot(), nil
}

func (k *Kernel) BlockIDVisitor(id string) (IDLists, error) {
	if !wire.ValidSessionID(id) {
		return IDLists{}, ErrInvalid
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	if !k.canSetIDLocked() {
		return IDLists{}, ErrNotLogged
	}
	state := k.state.idSettings()
	for _, visitor := range state.RecentVisitors {
		if visitor.ID == id {
			return k.addIDListEntryLocked(IDListUpdate{List: "blacklist", Label: visitor.DeviceName,
				IDListTarget: IDListTarget{Kind: "device", DeviceID: visitor.DeviceID}})
		}
	}
	return IDLists{}, ErrNotFound
}

func validIDListEntries(entries []IDListEntry) bool {
	if len(entries) > maxIDListEntries {
		return false
	}
	seen := make(map[IDListTarget]bool, len(entries))
	for _, entry := range entries {
		if !entry.IDListTarget.valid() || entry.Label != "" && !wire.ValidDeviceName(entry.Label) ||
			entry.AddedAt <= 0 || seen[entry.IDListTarget] {
			return false
		}
		seen[entry.IDListTarget] = true
	}
	return true
}

func validIDVisitors(visitors []IDVisitor) bool {
	if len(visitors) > maxIDVisitors {
		return false
	}
	seen := make(map[string]bool, len(visitors))
	for _, item := range visitors {
		if !wire.ValidSessionID(item.ID) || seen[item.ID] || !wire.ValidUUID(item.AccountID) ||
			!wire.ValidNID(item.DeviceID) || !wire.ValidDeviceName(item.AccountName) ||
			!wire.ValidDeviceName(item.DeviceName) || item.At <= 0 {
			return false
		}
		switch item.Result {
		case visitPending, visitBlocked, visitLocked, visitBadSecret, visitApproved, visitDenied, visitExpired:
		default:
			return false
		}
		seen[item.ID] = true
	}
	return true
}

func (state *idState) setVisit(offer *wire.SessionIncomingEvent, result string, now int64) bool {
	index := slices.IndexFunc(state.RecentVisitors, func(v IDVisitor) bool { return v.ID == offer.Session })
	if index >= 0 {
		if state.RecentVisitors[index].Result == result {
			return false
		}
		state.RecentVisitors = slices.Clone(state.RecentVisitors)
		state.RecentVisitors[index].Result = result
		return true
	}
	viewer := offer.Viewer
	first := IDVisitor{ID: offer.Session, AccountID: viewer.AccountID, AccountName: viewer.Account,
		DeviceID: viewer.NID, DeviceName: viewer.Name, At: now, Result: result}
	state.RecentVisitors = append([]IDVisitor{first}, state.RecentVisitors[:min(len(state.RecentVisitors), maxIDVisitors-1)]...)
	return true
}

func (k *Kernel) storeVisitLocked(offer *wire.SessionIncomingEvent, result string, now int64) error {
	next := k.state.idSettings()
	if !next.setVisit(offer, result, now) {
		return nil
	}
	return k.setIDLocked(next)
}
