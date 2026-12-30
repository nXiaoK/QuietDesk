package kernel

import (
	"slices"

	"quietdesk/account/wire"
)

type IDRestriction struct {
	Field  string `json:"field"`
	Value  string `json:"value"`
	Reason string `json:"reason"`
}

func (s idState) knownPasswordLength() int {
	if len(s.Hash) != passwordHashBytes || len(s.Salt) != passwordSaltBytes {
		return 0
	}
	if s.PasswordLength == 0 {
		return 8
	}
	return s.PasswordLength
}

func (s idState) fixedPasswordAllowed(policy wire.IDSecurityPolicy) bool {
	length := s.knownPasswordLength()
	return policy.AllowFixedPassword && (length == 0 || length >= policy.MinFixedPassword)
}

func idRestrictions(state idState, policy wire.IDSecurityPolicy) []IDRestriction {
	var restrictions []IDRestriction
	for _, style := range []string{"digits6", "alnum6", "alnum8"} {
		if !policy.AllowsCodeStyle(style) {
			restrictions = append(restrictions, IDRestriction{"codeStyle", style, "服务要求使用更强的验证码"})
		}
	}
	if !policy.AllowManual {
		restrictions = append(restrictions, IDRestriction{"rotate", "manual", "服务要求自动更新验证码"})
	}
	if !state.fixedPasswordAllowed(policy) {
		reason := "服务不允许使用固定密码"
		if policy.AllowFixedPassword {
			reason = "请先设置符合服务策略的固定密码"
		}
		restrictions = append(restrictions, IDRestriction{"verify", "fixed", reason}, IDRestriction{"verify", "both", reason})
	}
	return restrictions
}

func idPolicyError() error {
	return Error{string(wire.CodeNotAllowed), "该设置不符合服务器的 ID 连接安全策略"}
}

func (state idState) meetsIDPolicy(policy wire.IDSecurityPolicy) bool {
	return policy.AllowsCodeStyle(state.CodeStyle) &&
		(policy.AllowManual || state.Rotate != "manual") &&
		(state.Verify == "temp" || state.fixedPasswordAllowed(policy))
}

// applyIDPolicyLocked adjusts the proposed state before its one durable write.
func (k *Kernel) applyIDPolicyLocked(next *diskState, now int64) error {
	if next.Account == nil || !slices.Contains(k.metadata.Caps, "host") {
		return nil
	}
	policy := next.Info.Policy.IDConnect.Effective()
	state := next.idSettings()
	adjusted := false
	if !policy.AllowsCodeStyle(state.CodeStyle) {
		state.CodeStyle = policy.MinCodeStyle
		if err := k.rotateIDCodeLocked(&state, now); err != nil {
			return err
		}
		adjusted = true
	}
	if state.Rotate == "manual" && !policy.AllowManual {
		state.Rotate = "afterSession"
		adjusted = true
	}
	if state.Verify != "temp" && !state.fixedPasswordAllowed(policy) {
		state.Verify = "temp"
		adjusted = true
	}
	if adjusted {
		next.IDConnect = &state
		k.addNoticeLocked(next, "idPolicy", "已按服务器策略调整设备 ID 连接的验证设置", now)
	}
	return nil
}

func (k *Kernel) setIDPolicyBlockedLocked(blocked bool) {
	if k.idPolicyBlocked != blocked {
		k.idPolicyBlocked = blocked
		k.refreshLocked()
		k.signalPresence()
	}
}

func validStoredIDSecurity(state diskState) bool {
	policy := state.Info.Policy.IDConnect
	if policy != nil && !policy.Valid() {
		return false
	}
	if id := state.IDConnect; id != nil {
		if id.Lists.Mode != "" && !validListMode(id.Lists.Mode) ||
			!validIDListEntries(id.Lists.Blacklist) || !validIDListEntries(id.Lists.Whitelist) || !validIDVisitors(id.RecentVisitors) {
			return false
		}
		if id.PasswordLength != 0 && (id.PasswordLength < 8 || id.PasswordLength > 64 ||
			len(id.Hash) != passwordHashBytes || len(id.Salt) != passwordSaltBytes) {
			return false
		}
	}
	return true
}

func expireRestoredIDVisits(next *diskState) {
	if next.IDConnect == nil {
		return
	}
	state := next.idSettings()
	var visitors []IDVisitor
	for i, visit := range state.RecentVisitors {
		if visit.Result != visitPending {
			continue
		}
		if visitors == nil {
			visitors = slices.Clone(state.RecentVisitors)
		}
		visitors[i].Result = visitExpired
	}
	if visitors == nil {
		return
	}
	state.RecentVisitors = visitors
	next.IDConnect = &state
}
