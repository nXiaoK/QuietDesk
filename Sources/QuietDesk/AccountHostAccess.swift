import Foundation
import Network
import QuietDeskCore

@MainActor
final class AccountHostAccess {
    struct Exchange {
        fileprivate let accountGeneration: UUID
        fileprivate let observedChange: UInt64
    }

    struct Change {
        let invalidatesEveryone: Bool
        let removedDevices: Set<UUID>
    }

    let credentials = AccountCredentialTable()
    private var allowedAccount: UUID?
    private var accountDirect = false
    private var idAllowed = false
    private var generation = UUID()
    private var change: UInt64 = 0
    private var previousRevocations: [UUID: Int64] = [:]
    private var previousDevices: Set<UUID> = []
    private var invalidatedAt: [UUID: UInt64] = [:]

    func beginExchange() -> Exchange {
        Exchange(accountGeneration: generation, observedChange: change)
    }

    func permits(_ peer: UUID, for exchange: Exchange) -> Bool {
        accountDirect && allowedAccount != nil && exchange.accountGeneration == generation
            && (invalidatedAt[peer] ?? 0) <= exchange.observedChange
    }

    func permits(_ decision: AccountExchangeDecision, for exchange: Exchange) -> Bool {
        switch decision.mode {
        case .account: permits(decision.peer.uuid, for: exchange)
        case .code: idAllowed && allowedAccount != nil && exchange.accountGeneration == generation && decision.session != nil
        }
    }

    @discardableResult
    func apply(_ state: AccountStateSnapshot?) -> Change {
        let account = state?.phase == .loggedIn ? state?.account?.id : nil
        let priorDirect = accountDirect
        let priorID = idAllowed
        accountDirect = account != nil && state?.settings.accountDirect == true
        idAllowed = account != nil && state?.idConnect?.available == true
        let invalidatesEveryone = account != allowedAccount
        if invalidatesEveryone {
            allowedAccount = account
            generation = UUID()
            credentials.removeAll(reason: "账号直连状态已变更")
            invalidatedAt.removeAll()
            previousDevices.removeAll()
            previousRevocations.removeAll()
        }
        guard let state, account != nil else {
            return Change(invalidatesEveryone: invalidatesEveryone, removedDevices: [])
        }
        if priorDirect && !accountDirect {
            credentials.removeMode(.account, reason: "账号直连已停用")
        }
        if priorID && !idAllowed { credentials.removeMode(.code, reason: "ID 连接已停用") }
        if let ended = state.endedSessions { credentials.removeSessions(Set(ended), reason: "账号会话已结束") }

        let devices = Set(state.devices.map(\.uuid))
        let removed = state.revocations(newerThan: previousRevocations).union(previousDevices.subtracting(devices))
        previousRevocations = state.revocationCutoffs
        previousDevices = devices
        if !removed.isEmpty {
            change &+= 1
            for device in removed { invalidatedAt[device] = change }
            credentials.removeDevices(removed, reason: "对端设备已从账号中移除")
        }
        return Change(invalidatesEveryone: invalidatesEveryone, removedDevices: removed)
    }

    func stopSharing() {
        generation = UUID()
        credentials.removeAll(reason: "账号共享已停止")
    }
}

enum AccountHostChannelIdentity {
    case manual
    case trusted
    case account(AccountCredentialTable.Entry)

    var account: AccountCredentialTable.Entry? {
        if case .account(let entry) = self { return entry }
        return nil
    }

    var permitsStandalone: Bool {
        switch self {
        case .manual: true
        case .trusted: false
        case .account(let entry): entry.credential.scope == .full
        }
    }

    static func authenticate(_ connection: NWConnection, peer: Peer, connectionID: UUID,
                             credentials: AccountCredentialTable,
                             approved: ApprovedConnectionStore? = nil) -> Self? {
        let source = ConnectionApproval.authenticatedCredential(on: connection)
        let identity: Self
        if let source {
            let entry = credentials.attach(connection: connectionID, credential: source.id,
                                           role: MediaSecureTransport.negotiatedRole(on: connection), close: { [weak peer] reason in
                peer?.close(reason, retryable: false)
            })
            if let entry {
                guard !entry.unattended || ScreenLockState.isOnConsole else {
                    credentials.detach(connection: connectionID, credential: source.id)
                    return nil
                }
                identity = .account(entry)
            } else {
                guard source.scope == .desktop,
                      let storedKey = try? approved?.credential(for: source.id),
                      let key = ConnectionApproval.authenticatedKey(on: connection),
                      storedKey.data == key.data else { return nil }
                identity = .trusted
            }
        } else {
            identity = .manual
        }
        // Nobody is present at the login window, so only the unattended password admits a connection.
        guard !ScreenLockState.atLoginWindow || (identity.account?.unattended == true
            && [.control, .video, .bulk].contains(MediaSecureTransport.negotiatedRole(on: connection))) else {
            if let source { credentials.detach(connection: connectionID, credential: source.id) }
            return nil
        }
        peer.onTransportClosed = {
            if let source { credentials.detach(connection: connectionID, credential: source.id) }
        }
        return identity
    }

}

final class AccountHostHandshakeReservation: @unchecked Sendable {
    private let gate: PendingHandshakeGate
    private let id: UUID
    private let lock = NSLock()
    private var raw = false

    init(gate: PendingHandshakeGate, id: UUID) {
        self.gate = gate
        self.id = id
    }

    func takeRaw() { lock.withLock { raw = true } }

    func transportClosed() {
        if !lock.withLock({ raw }) { gate.release(id) }
    }

    func finishRaw(approved: Bool) {
        if approved { gate.authenticated(id) }
        else { gate.release(id) }
    }
}

struct AccountHostSession {
    enum Route: String, Encodable {
        case lan, relay
    }

    private struct Audit: Encodable {
        let peer: String
        let role = "host"
        let mode = "account"
        let route: Route
        let startedAt: Int64
        let endedAt: Int64
        let result: String
        let reason = ""
        let traffic: SessionTrafficReport?
    }

    private struct Acknowledgement: Decodable {}

    let credentialID: UUID
    let peer: AccountExchangeDecision.Peer
    let route: Route
    let startedAt: Date
    var session: String? = nil
    var lockAfterSession = false

    func report(using bridge: any AccountKernelBridge, success: Bool, traffic: SessionTrafficReport? = nil) {
        if let session {
            let seconds = max(0, Int64(Date().timeIntervalSince(startedAt)))
            Task.detached { try? await AccountIDConnection.end(session, result: success ? .ok : .failed, seconds: seconds, through: bridge) }
            return
        }
        let start = Int64(startedAt.timeIntervalSince1970)
        let report = Audit(peer: peer.uuid.uuidString.lowercased(), route: route, startedAt: start,
                           endedAt: max(start, Int64(Date().timeIntervalSince1970)), result: success ? "ok" : "failed",
                           traffic: traffic)
        Task { _ = try? await bridge.call("account.session.report", params: report, as: Acknowledgement.self) }
    }
}

/// A relay switch closes one desktop transport before its replacement arrives.
/// Keep the service session only if the host can redeem its one-time permit.
/// Transport input, capture and clipboard state still stop immediately.
@MainActor
final class IDRelayHandoffs {
    private struct Permit: Decodable { let ok: Bool; let node: String? }
    private struct Pending {
        let token: UUID
        let session: AccountHostSession
        let expires: ContinuousClock.Instant
        let lookup: Task<String?, Never>
        let finish: () -> Void
    }
    private var pending: [UUID: Pending] = [:]

    func hold(_ hosted: AccountHostSession, through bridge: any AccountKernelBridge, finish: @escaping () -> Void) {
        let key = hosted.credentialID
        guard let session = hosted.session, pending[key] == nil else { finish(); return }
        let token = UUID()
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        let lookup = Task<String?, Never> {
            let params = ["session": session, "uuid": hosted.peer.uuid.uuidString.lowercased()]
            guard let result: Permit = try? await bridge.call("session.handoff", params: params),
                  result.ok, let node = result.node, !node.isEmpty else { return nil }
            return node
        }
        pending[key] = Pending(token: token, session: hosted, expires: deadline, lookup: lookup, finish: finish)
        Task { [weak self] in
            if await lookup.value == nil { self?.expire(key, token: token) }
        }
        // A stalled helper must not keep a credential or delay the final lock.
        Task { [weak self] in
            try? await ContinuousClock().sleep(until: deadline)
            self?.expire(key, token: token)
        }
    }

    func resume(credential: UUID, peer: UUID, session: String?, node: String?) async throws -> AccountHostSession? {
        guard let previous = pending[credential] else { return nil }
        guard previous.session.peer.uuid == peer, session == nil || previous.session.session == session,
              let node, await previous.lookup.value == node,
              pending[credential]?.token == previous.token, ContinuousClock.now < previous.expires else {
            throw CancellationError()
        }
        pending.removeValue(forKey: credential)
        return previous.session
    }

    func invalidate(unless valid: (AccountHostSession) -> Bool) {
        for (key, item) in pending where !valid(item.session) { expire(key, token: item.token) }
    }

    private func expire(_ key: UUID, token: UUID) {
        guard pending[key]?.token == token, let item = pending.removeValue(forKey: key) else { return }
        item.lookup.cancel()
        item.finish()
    }
}
