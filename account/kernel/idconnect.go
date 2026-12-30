package kernel

import (
	"crypto/subtle"
	"io"
	"slices"
	"strings"
	"time"
	"unicode/utf8"

	"golang.org/x/crypto/argon2"

	"quietdesk/account/wire"
)

const (
	codeDigits        = "0123456789"
	codeLetters       = "23456789ABCDEFGHJKLMNPQRSTUVWXYZ"
	passwordSaltBytes = 16
	passwordHashBytes = 32
)

type IDConnectSettings struct {
	Permission       string `json:"permission"`
	Verify           string `json:"verify"`
	CodeStyle        string `json:"codeStyle"`
	Rotate           string `json:"rotate"`
	LockAfterSession bool   `json:"lockAfterSession"`
}

type IDConnectPatch struct {
	Permission       *string `json:"permission,omitempty"`
	Verify           *string `json:"verify,omitempty"`
	CodeStyle        *string `json:"codeStyle,omitempty"`
	Rotate           *string `json:"rotate,omitempty"`
	LockAfterSession *bool   `json:"lockAfterSession,omitempty"`
}

type IDConnectSnapshot struct {
	IDConnectSettings
	Available           bool            `json:"available"`
	Reason              string          `json:"reason"`
	Code                string          `json:"code"`
	CodeIssuedAt        int64           `json:"codeIssuedAt"`
	HasPassword         bool            `json:"hasPassword"`
	LockedUntil         int64           `json:"lockedUntil"`
	ListMode            string          `json:"listMode,omitempty"`
	RecentVisitors      []IDVisitor     `json:"recentVisitors,omitempty"`
	Restrictions        []IDRestriction `json:"restrictions,omitempty"`
	MinFixedPassword    int             `json:"minFixedPassword,omitempty"`
	AllowsFixedPassword bool            `json:"allowsFixedPassword"`
}

type idState struct {
	IDConnectSettings
	Code           string      `json:"code"`
	CodeIssuedAt   int64       `json:"codeIssuedAt"`
	Hash           []byte      `json:"hash,omitempty"`
	Salt           []byte      `json:"salt,omitempty"`
	OwnerKey       []byte      `json:"ownerKey,omitempty"`
	Failures       int         `json:"failures,omitempty"`
	LastFailure    int64       `json:"lastFailure,omitempty"`
	LockLevel      int         `json:"lockLevel,omitempty"`
	LockedUntil    int64       `json:"lockedUntil,omitempty"`
	PasswordLength int         `json:"passwordLength,omitempty"`
	Lists          IDLists     `json:"lists,omitzero"`
	RecentVisitors []IDVisitor `json:"recentVisitors,omitempty"`
}

func (s diskState) idSettings() idState {
	if s.IDConnect != nil {
		return *s.IDConnect
	}
	return idState{IDConnectSettings: IDConnectSettings{
		Permission: "all", Verify: "temp", CodeStyle: "alnum6", Rotate: "afterSession",
	}}
}

func (k *Kernel) directAllowedLocked() bool {
	return k.state.Settings.AccountDirect && k.state.idSettings().Permission != "none"
}

func (k *Kernel) allowedIDInLocked() bool {
	permissions := k.state.Directory.Permissions
	return permissions == nil || permissions.In
}

func (k *Kernel) idConnectSnapshotLocked(now int64) *IDConnectSnapshot {
	if k.phase != LoggedIn || !slices.Contains(k.metadata.Caps, "host") {
		return nil
	}
	state := k.state.idSettings()
	policy := k.state.Info.Policy.IDConnect.Effective()
	snapshot := IDConnectSnapshot{IDConnectSettings: state.IDConnectSettings, Code: state.Code,
		CodeIssuedAt: state.CodeIssuedAt, HasPassword: state.knownPasswordLength() >= policy.MinFixedPassword,
		ListMode: state.Lists.mode(), RecentVisitors: state.RecentVisitors,
		Restrictions: idRestrictions(state, policy), MinFixedPassword: policy.MinFixedPassword,
		AllowsFixedPassword: policy.AllowFixedPassword}
	if state.LockedUntil > now {
		snapshot.LockedUntil = state.LockedUntil
	}
	switch {
	case !k.state.Info.Features.IDConnect:
		snapshot.Reason = "账号服务未开启设备 ID 连接"
	case k.idPolicyBlocked:
		snapshot.Reason = "未能应用服务器的 ID 连接安全策略"
	case !k.allowedIDInLocked():
		snapshot.Reason = "此账号无权接受设备 ID 连接"
	case !k.host.Sharing:
		snapshot.Reason = "请先开启本机共享"
	case state.Permission != "all" && state.Permission != "confirm":
		snapshot.Reason = "本机设置不接受设备 ID 连接"
	case state.Verify == "fixed" && !snapshot.HasPassword:
		snapshot.Reason = "请先设置固定密码"
	default:
		snapshot.Available = true
	}
	return &snapshot
}

func codeAlphabet(style string) (string, int) {
	switch style {
	case "digits6":
		return codeDigits, 6
	case "alnum6":
		return codeLetters, 6
	case "alnum8":
		return codeLetters, 8
	default:
		return "", 0
	}
}

func rotateInterval(mode string) time.Duration {
	switch mode {
	case "hourly":
		return time.Hour
	case "12h":
		return 12 * time.Hour
	case "daily":
		return 24 * time.Hour
	default:
		return 0
	}
}

func (k *Kernel) rotateIDCodeLocked(state *idState, now int64) error {
	alphabet, length := codeAlphabet(state.CodeStyle)
	if length == 0 {
		return ErrInvalid
	}
	limit := 256 - 256%len(alphabet)
	var random [1]byte
	var output [8]byte
	for {
		for i := 0; i < length; {
			if _, err := io.ReadFull(k.random, random[:]); err != nil {
				return ErrInternal
			}
			if int(random[0]) < limit {
				output[i] = alphabet[int(random[0])%len(alphabet)]
				i++
			}
		}
		code := string(output[:length])
		if code != state.Code {
			state.Code, state.CodeIssuedAt = code, now
			return nil
		}
	}
}

func (k *Kernel) canSetIDLocked() bool {
	return !k.closed && !k.loggingOut && k.phase == LoggedIn && k.state.Account != nil &&
		slices.Contains(k.metadata.Caps, "host")
}

func (k *Kernel) setIDLocked(state idState) error {
	next := k.state
	next.IDConnect = &state
	return k.storeLocked(next)
}

func (k *Kernel) SetIDConnect(patch IDConnectPatch) (*IDConnectSnapshot, error) {
	k.mu.Lock()
	defer k.mu.Unlock()
	if !k.canSetIDLocked() {
		return nil, ErrNotLogged
	}
	next := k.state.idSettings()
	previousStyle := next.CodeStyle
	if patch.Permission != nil {
		next.Permission = *patch.Permission
	}
	if patch.Verify != nil {
		next.Verify = *patch.Verify
	}
	if patch.CodeStyle != nil {
		next.CodeStyle = *patch.CodeStyle
	}
	if patch.Rotate != nil {
		next.Rotate = *patch.Rotate
	}
	if patch.LockAfterSession != nil {
		next.LockAfterSession = *patch.LockAfterSession
	}
	_, codeLength := codeAlphabet(next.CodeStyle)
	if !slices.Contains([]string{"all", "confirm", "accountOnly", "none"}, next.Permission) ||
		!slices.Contains([]string{"temp", "fixed", "both"}, next.Verify) || codeLength == 0 ||
		next.Rotate != "manual" && next.Rotate != "afterSession" && rotateInterval(next.Rotate) == 0 {
		return nil, ErrInvalid
	}
	if k.idPolicyBlocked || !next.meetsIDPolicy(k.state.Info.Policy.IDConnect.Effective()) {
		return nil, idPolicyError()
	}
	now := k.client.now().Unix()
	if next.Code == "" || previousStyle != next.CodeStyle {
		if err := k.rotateIDCodeLocked(&next, now); err != nil {
			return nil, err
		}
	}
	if err := k.setIDLocked(next); err != nil {
		return nil, err
	}
	k.signalPresence()
	return k.idConnectSnapshotLocked(now), nil
}

func (k *Kernel) RefreshIDCode() (string, error) {
	k.mu.Lock()
	defer k.mu.Unlock()
	if !k.canSetIDLocked() {
		return "", ErrNotLogged
	}
	if k.idPolicyBlocked {
		return "", idPolicyError()
	}
	next := k.state.idSettings()
	if err := k.rotateIDCodeLocked(&next, k.client.now().Unix()); err != nil {
		return "", err
	}
	return next.Code, k.setIDLocked(next)
}

func validFixedPassword(password string) bool {
	return utf8.ValidString(password) && len(password) <= 64*utf8.UTFMax &&
		utf8.RuneCountInString(password) >= 8 && utf8.RuneCountInString(password) <= 64
}

func hashIDPassword(password string, salt []byte) []byte {
	bytes := []byte(password)
	defer clear(bytes)
	return argon2.IDKey(bytes, salt, 2, 64*1024, 1, passwordHashBytes)
}

func (k *Kernel) SetIDPassword(raw string) error {
	password := strings.TrimSpace(raw)
	if password != "" && !validFixedPassword(password) {
		return ErrInvalid
	}
	k.mu.Lock()
	length := utf8.RuneCountInString(password)
	generation := k.generation
	if !k.canSetIDLocked() {
		k.mu.Unlock()
		return ErrNotLogged
	}
	if length != 0 && !k.maySetIDPasswordLocked(length) {
		k.mu.Unlock()
		return idPolicyError()
	}
	k.mu.Unlock()
	var salt, hash []byte
	if password != "" {
		salt = make([]byte, passwordSaltBytes)
		if _, err := io.ReadFull(k.random, salt); err != nil {
			return ErrInternal
		}
		hash = hashIDPassword(password, salt)
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	if !k.canSetIDLocked() || generation != k.generation {
		clear(hash)
		return ErrNotLogged
	}
	if length != 0 && !k.maySetIDPasswordLocked(length) {
		clear(hash)
		return idPolicyError()
	}
	next := k.state.idSettings()
	next.Salt, next.Hash, next.PasswordLength = salt, hash, length
	if err := k.setIDLocked(next); err != nil {
		clear(hash)
		return err
	}
	k.signalPresence()
	return nil
}

func (k *Kernel) maySetIDPasswordLocked(length int) bool {
	policy := k.state.Info.Policy.IDConnect.Effective()
	return !k.idPolicyBlocked && policy.AllowFixedPassword && length >= policy.MinFixedPassword
}

func idSecretMatches(state idState, input string) bool {
	if state.Verify != "fixed" && state.Code != "" {
		normalized := strings.ToUpper(strings.NewReplacer(" ", "", "-", "").Replace(input))
		if subtle.ConstantTimeCompare([]byte(normalized), []byte(state.Code)) == 1 {
			return true
		}
	}
	password := strings.TrimSpace(input)
	if state.Verify == "temp" || len(state.Salt) != passwordSaltBytes ||
		len(state.Hash) != passwordHashBytes || !validFixedPassword(password) {
		return false
	}
	hash := hashIDPassword(password, state.Salt)
	defer clear(hash)
	return subtle.ConstantTimeCompare(hash, state.Hash) == 1
}

func lockTime(level int) time.Duration {
	delay := 5 * time.Minute
	for level > 0 && delay < 24*time.Hour {
		delay = min(24*time.Hour, 3*delay)
		level--
	}
	return delay
}

func resetQuietFailures(state *idState, now int64) {
	if state.LastFailure > 0 && now-state.LastFailure >= int64((24*time.Hour)/time.Second) {
		state.LastFailure, state.Failures, state.LockLevel = 0, 0, 0
	}
}

func (k *Kernel) recordIDFailureLocked(now int64, offer *wire.SessionIncomingEvent) error {
	state := k.state.idSettings()
	if offer != nil {
		state.setVisit(offer, visitBadSecret, now)
	}
	resetQuietFailures(&state, now)
	state.LastFailure = now
	state.Failures++
	var rotationErr error
	if state.Failures >= 5 {
		state.LockedUntil = now + int64(lockTime(state.LockLevel)/time.Second)
		state.LockLevel = min(state.LockLevel+1, 8)
		state.Failures = 0
		if rotationErr = k.rotateIDCodeLocked(&state, now); rotationErr != nil {
			// Preserve the lock and discard the code until fresh randomness is available.
			state.Code, state.CodeIssuedAt = "", 0
		}
	}
	if err := k.setIDLocked(state); err != nil {
		k.state.IDConnect = &state
		k.refreshLocked()
		return err
	}
	return rotationErr
}

func (k *Kernel) recordIDSuccessLocked(now int64, offer *wire.SessionIncomingEvent) error {
	state := k.state.idSettings()
	state.setVisit(offer, visitApproved, now)
	state.Failures, state.LockLevel, state.LastFailure, state.LockedUntil = 0, 0, 0, 0
	return k.setIDLocked(state)
}

func (k *Kernel) maintainIDCodeLocked(now int64) {
	if !k.canSetIDLocked() || !k.state.Info.Features.IDConnect || k.idPolicyBlocked {
		return
	}
	state := k.state.idSettings()
	delay := rotateInterval(state.Rotate)
	due := delay > 0 && now-state.CodeIssuedAt >= int64(delay/time.Second) && !k.hasActiveIDHostLocked(now)
	if state.Code == "" || due {
		if k.rotateIDCodeLocked(&state, now) == nil {
			_ = k.setIDLocked(state)
		}
	}
}
