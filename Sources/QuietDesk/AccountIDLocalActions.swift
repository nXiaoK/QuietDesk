import Foundation
import QuietDeskCore

@MainActor
struct AccountIDLocalActions: Identifiable {
    private let account: AccountModel
    private let owner: AccountInstallationBinding
    nonisolated var id: UUID { owner.installation }

    init?(account: AccountModel) {
        guard let owner = AccountInstallationBinding(snapshot: account.snapshot), account.snapshot?.idConnect?.listMode != nil else { return nil }
        self.account = account
        self.owner = owner
    }

    var isCurrent: Bool {
        AccountInstallationBinding(snapshot: account.snapshot) == owner && account.snapshot?.idConnect?.listMode != nil
    }

    var canReport: Bool { isCurrent && account.snapshot?.server.features.reports == true }

    func actions(for decision: AccountExchangeDecision) -> AccountIDVisitActions? {
        guard isCurrent, decision.mode == .code, decision.action == .confirm, decision.peer.accountID != nil,
              let id = decision.session else { return nil }
        return AccountIDVisitActions(block: {
            _ = try await block(visit: id)
        }, report: canReport ? { reason in
            try await report(visit: id, reason: reason)
        } : nil)
    }

    func lists() async throws -> AccountIDListState {
        try await perform { try await AccountIDHostPolicy.lists(through: $0) }
    }

    func setMode(_ mode: AccountIDListMode) async throws -> AccountIDListState {
        try await perform { try await AccountIDHostPolicy.setMode(mode, through: $0) }
    }

    func add(_ target: AccountIDListTarget, label: String?, to list: AccountIDList) async throws -> AccountIDListState {
        try await perform { try await AccountIDHostPolicy.add(target, label: label, to: list, through: $0) }
    }

    func remove(_ target: AccountIDListTarget, from list: AccountIDList) async throws -> AccountIDListState {
        try await perform { try await AccountIDHostPolicy.remove(target, from: list, through: $0) }
    }

    func block(visit id: String) async throws -> AccountIDListState {
        try await perform { try await AccountIDHostPolicy.blockVisit(id, through: $0) }
    }

    func report(visit id: String, reason: AccountIDReportReason) async throws {
        try await perform { bridge in
            guard account.snapshot?.server.features.reports == true else {
                throw AccountKernelError(code: "not_allowed", message: "当前账号服务未开放举报")
            }
            try await AccountIDHostPolicy.report(id, reason: reason, through: bridge)
        }
    }

    private func perform<T>(_ operation: (any AccountKernelBridge) async throws -> T) async throws -> T {
        try Task.checkCancellation()
        guard isCurrent else { throw CancellationError() }
        let result = try await operation(account.bridge)
        try Task.checkCancellation()
        guard isCurrent else { throw CancellationError() }
        return result
    }
}

@MainActor
struct AccountIDVisitActions {
    let block: () async throws -> Void
    let report: ((AccountIDReportReason) async throws -> Void)?
}

extension AccountIDListMode {
    var title: String {
        switch self {
        case .none: "不使用名单"
        case .blacklist: "仅黑名单"
        case .whitelist: "仅白名单"
        }
    }
}

extension AccountIDList {
    var title: String { self == .blacklist ? "黑名单" : "白名单" }
}

extension AccountIDListTarget {
    var title: String {
        switch self {
        case .account(let id): "账号 ID \(id.uuidString.lowercased())"
        case .device(let id): "设备 ID \((try? AccountAddress(nid: id).displayName) ?? String(id))"
        }
    }
}

extension AccountIDVisit {
    var resultTitle: String {
        switch result {
        case "pending": "等待确认"
        case "blocked": "名单拒绝"
        case "locked": "验证已锁定"
        case "bad_secret": "验证失败"
        case "approved": "已同意"
        case "denied": "已拒绝"
        case "expired": "已过期"
        default: "状态未知"
        }
    }
}

extension AccountIDReportReason {
    var title: String {
        switch self {
        case .spam: "垃圾或骚扰请求"
        case .harassment: "骚扰行为"
        case .fraud: "欺诈"
        case .other: "其他"
        }
    }
}
