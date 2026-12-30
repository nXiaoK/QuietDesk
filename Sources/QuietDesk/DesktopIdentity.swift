import Foundation
import QuietDeskCore

extension WorkspacePanels {
    func badge(_ account: AccountModel) -> RPC.IdentityBadge? {
        guard let state = account.snapshot, state.phase == .loggedIn, let id = state.idConnect,
              let owner = AccountInstallationBinding(snapshot: state), let device = try? AccountAddress(nid: state.device.nid) else { return nil }
        if idListOwner != owner {
            idLists = nil
            idListOwner = owner
            idCodeIssued = nil
            idExpiry = .distantPast
        }
        let key = rowID("\(owner.account):\(owner.installation):\(owner.serverURL):\(state.device.nid):\(id.codeIssuedAt)")
        let canReveal = id.available && id.lockedUntil <= Int64(Date().timeIntervalSince1970) && id.verify != .fixed && !id.code.isEmpty
        let shown = idCodeIssued == id.codeIssuedAt && idExpiry > Date()
        return .init(key: key, nid: device.displayName, canReveal: canReveal, code: (canReveal && shown) ? id.code : nil,
                     reason: id.reason, lockedUntil: id.lockedUntil, busy: account.busy || idListTask != nil)
    }

    func identity(_ account: AccountModel) -> RPC.IdentityState {
        guard let badge = badge(account), let id = account.snapshot?.idConnect else {
            return .init(restrictions: [], passwordSet: false, canSet: false, minimum: 8,
                         entries: [], loaded: false, visits: [], reports: false,
                         status: t("当前账号暂不支持设备 ID 访问。", "ID access is unavailable for this account."))
        }
        let actions = AccountIDLocalActions(account: account)
        let rules = RPC.IdentityRules(permission: id.permission.rawValue, verify: id.verify.rawValue,
                                      codeStyle: id.codeStyle.rawValue, rotate: id.rotate.rawValue,
                                      lockAfterSession: SystemScreenLock().unavailableReason == nil ? id.lockAfterSession : nil)
        let restrictions = (id.restrictions ?? []).map { RPC.PolicyRestriction(field: $0.field.rawValue, value: $0.value, reason: $0.reason) }
        var entries = [RPC.RosterEntry]()
        if let idLists, actions != nil {
            for list in [AccountIDList.blacklist, .whitelist] {
                for item in idLists[list] {
                    let name: String
                    switch item.id {
                    case .account(let id): name = id.uuidString.lowercased()
                    case .device(let nid): name = (try? AccountAddress(nid: nid).displayName) ?? String(nid)
                    }
                    entries.append(.init(id: rowID(badge.key + list.rawValue + item.id.title),
                                         list: list == .blacklist ? .blacklist : .whitelist, name: name, note: item.label, addedAt: item.addedAt))
                }
            }
        }
        let visits = (id.recentVisitors ?? []).map { visit in
            RPC.Visit(id: rowID(badge.key + visit.id), account: visit.accountName, device: visit.deviceName,
                      nid: String(visit.deviceID), time: visit.at, result: visit.result)
        }
        return .init(badge: badge, rules: rules, restrictions: restrictions, passwordSet: id.hasPassword,
                     canSet: id.allowsFixedPassword != false, minimum: id.minFixedPassword ?? 8,
                     mode: (idLists?.mode ?? id.listMode).flatMap { RPC.RosterMode(rawValue: $0.rawValue) },
                     entries: entries, loaded: actions != nil && idLists != nil,
                     visits: actions == nil ? [] : visits, reports: actions?.canReport == true, status: account.actionError)
    }

    func changeCode(_ change: RPC.CodeChange, _ account: AccountModel) throws {
        guard let current = badge(account), current.key == change.key,
              let state = account.snapshot, let id = state.idConnect else { throw RPC.Failure.stale }
        switch change.step {
        case .copyId: copy(String(state.device.nid))
        case .hide:
            idCodeIssued = nil
            idExpiry = .distantPast
        case .show where current.canReveal:
            idCodeIssued = id.codeIssuedAt
            idExpiry = Date().addingTimeInterval(60)
        case .copyCode where current.canReveal: copy(id.code)
        case .rotate where current.canReveal && !current.busy:
            idCodeIssued = nil
            idExpiry = .distantPast
            account.refreshIDConnectCode()
        default: throw RPC.Failure.stale
        }
    }

    func changeIdentity(_ operation: RPC.Operation, _ account: AccountModel) throws {
        guard let badge = badge(account), let id = account.snapshot?.idConnect else { throw RPC.Failure.stale }
        if case .identityCode(let input) = operation { try changeCode(input, account); return }
        guard !badge.busy else { throw RPC.Failure(code: "busy") }
        switch operation {
        case .updatePolicy(let input) where input.key == badge.key:
            try account.updateIDConnect(id.checkedPatch(input.rules, lockAvailable: SystemScreenLock().unavailableReason == nil))
        case .clearIdentityPassword(let ref) where ref.id == badge.key && id.hasPassword:
            account.saveIDConnectPassword("")
        case .setIdentityPassword(let input) where input.key == badge.key && id.allowsFixedPassword != false:
            guard id.acceptsPasswordLength(input.password), input.password.rangeOfCharacter(from: .controlCharacters) == nil else {
                let minimum = id.minFixedPassword ?? 8
                throw RPC.Failure.invalid("password", t("请使用至少 \(minimum) 个字符，不含控制字符。", "Use at least \(minimum) characters and no control characters."))
            }
            account.saveIDConnectPassword(input.password)
        default: try changeList(operation, account, id, badge.key)
        }
    }

    private func changeList(_ operation: RPC.Operation, _ account: AccountModel, _ state: AccountIDConnectState, _ key: String) throws {
        guard let actions = AccountIDLocalActions(account: account), actions.isCurrent else { throw RPC.Failure.stale }
        func run(_ work: @escaping @MainActor () async throws -> AccountIDListState) {
            let current = token
            idListTask = Task {
                defer { if !Task.isCancelled { self.idListTask = nil } }
                do {
                    let list = try await work()
                    guard !Task.isCancelled, current == self.token, actions.isCurrent else { return }
                    self.idLists = list
                } catch { if current == self.token { self.problem = error.localizedDescription } }
            }
        }
        switch operation {
        case .loadRoster(let ref) where ref.id == key: run { try await actions.lists() }
        case .setRosterMode(let input) where input.key == key:
            guard let mode = AccountIDListMode(rawValue: input.mode.rawValue) else { throw RPC.Failure.stale }
            run { try await actions.setMode(mode) }
        case .addPrincipal(let input) where input.key == key && idLists != nil:
            let raw = input.target.trimmingCharacters(in: .whitespaces)
            let target: AccountIDListTarget
            if let uuid = UUID(uuidString: raw) { target = .account(uuid) }
            else if let address = try? AccountIDConnection.parseAddress(raw) { target = .device(address.nid) }
            else { throw RPC.Failure.invalid("target", t("请输入 9 位设备 ID 或账号 UUID。", "Enter a nine-digit device ID or an account UUID.")) }
            let list: AccountIDList = input.list == .blacklist ? .blacklist : .whitelist
            run { try await actions.add(target, label: input.note, to: list) }
        case .removePrincipal(let input) where input.key == key:
            let list: AccountIDList = input.list == .blacklist ? .blacklist : .whitelist
            guard let item = idLists?[list].first(where: { rowID(key + list.rawValue + $0.id.title) == input.id }) else { throw RPC.Failure.stale }
            run { try await actions.remove(item.id, from: list) }
        case .blockVisitor(let input), .reportVisitor(let input):
            guard input.key == key, let visit = state.recentVisitors?.first(where: { rowID(key + $0.id) == input.id }) else { throw RPC.Failure.stale }
            if case .blockVisitor = operation { run { try await actions.block(visit: visit.id) }; return }
            guard actions.canReport, let raw = input.reason?.rawValue, let reason = AccountIDReportReason(rawValue: raw) else { throw RPC.Failure.stale }
            run { try await actions.report(visit: visit.id, reason: reason); return try await actions.lists() }
        default: throw RPC.Failure.stale
        }
    }
}

extension AccountIDConnectState {
    func checkedPatch(_ input: RPC.IdentityRules, lockAvailable: Bool) throws -> AccountIDConnectPatch {
        guard let permission = Permission(rawValue: input.permission), let verify = Verify(rawValue: input.verify),
              let codeStyle = CodeStyle(rawValue: input.codeStyle), let rotate = Rotate(rawValue: input.rotate),
              input.lockAfterSession == nil || lockAvailable else { throw RPC.Failure.stale }
        for rule in restrictions ?? [] {
            let changed: Bool
            switch rule.field {
            case .verify: changed = verify != self.verify && rule.value == input.verify
            case .codeStyle: changed = codeStyle != self.codeStyle && rule.value == input.codeStyle
            case .rotate: changed = rotate != self.rotate && rule.value == input.rotate
            }
            if changed { throw RPC.Failure.invalid(rule.field.rawValue, rule.reason) }
        }
        return .init(permission: permission, verify: verify == self.verify ? nil : verify, codeStyle: codeStyle == self.codeStyle ? nil : codeStyle,
                     rotate: rotate == self.rotate ? nil : rotate, lockAfterSession: input.lockAfterSession)
    }
}
