import Foundation
import Network
import QuietDeskCore

private struct BridgeEmpty: Decodable {}

enum AccountHostApproval { case deny, allow, trust }

@MainActor
final class AccountHostExchange {
    private let credentials: AccountCredentialTable
    private let approvals: ApprovedConnectionStore?
    private let owner: AccountInstallationBinding?
    private let unattendedPassword: UnattendedPassword?
    private let isOnConsole: () -> Bool
    private var issued: AccountCredentialTable.Entry?
    private var issuedTrust: UUID?
    private var issuanceFailure: (any Error)?

    init(credentials: AccountCredentialTable, approvals: ApprovedConnectionStore? = nil, owner: AccountInstallationBinding? = nil,
         unattendedPassword: UnattendedPassword? = nil, isOnConsole: @escaping () -> Bool = { ScreenLockState.isOnConsole }) {
        self.credentials = credentials
        self.approvals = approvals
        self.owner = owner
        self.unattendedPassword = unattendedPassword
        self.isOnConsole = isOnConsole
    }

    func serve(on connection: NWConnection, firstByte: UInt8, bridge: any AccountKernelBridge,
               permits: @escaping @MainActor (AccountExchangeDecision.Peer) -> Bool,
               confirm: @escaping @MainActor (AccountExchangeDecision.Peer) async -> Bool) async throws -> AccountHostExchangeResult {
        try await serve(on: connection, firstByte: firstByte, bridge: bridge,
                        authorize: { permits($0.peer) }, confirm: { await confirm($0.peer) ? .allow : .deny })
    }

    func serve(on connection: NWConnection, firstByte: UInt8, bridge: any AccountKernelBridge,
               authorize: @escaping @MainActor (AccountExchangeDecision) -> Bool,
               confirm: @escaping @MainActor (AccountExchangeDecision) async -> AccountHostApproval) async throws -> AccountHostExchangeResult {
        defer {
            if let issued { credentials.remove(issued.credential.id, reason: "账号握手未完成") }
            if let issuedTrust { try? approvals?.revoke(id: issuedTrust) }
            issued = nil
            issuedTrust = nil
            issuanceFailure = nil
        }
        let result = try await AccountExchange.serve(connection: connection, bridge: bridge, firstByte: firstByte,
                                                     decideWithStart: { decision, startedAt in
            await self.decide(decision, startedAt: startedAt, bridge: bridge, permits: authorize, confirm: confirm)
        })
        if let issuanceFailure { throw issuanceFailure }
        if case .approved(let credential, _) = result {
            if issued?.mode == .organization {
                credentials.watchOrganization(credential.id, through: bridge)
            }
            issued = nil
            issuedTrust = nil
        }
        return result
    }

    private func decide(_ decision: AccountExchangeDecision, startedAt: ContinuousClock.Instant,
                        bridge: any AccountKernelBridge,
                        permits: @MainActor (AccountExchangeDecision) -> Bool,
                        confirm: @MainActor (AccountExchangeDecision) async -> AccountHostApproval) async -> AccountExchangeAuthorization {
        guard permits(decision) else { return .deny }
        let choice: AccountHostApproval
        var unattended = false
        var unattendedExpiry: Date?
        do {
            if decision.mode == .account, decision.peer.sameAccount, let owner, let unattendedPassword,
               let policy = try unattendedPassword.load(owner) {
                if let pin = decision.unattendedPIN, policy.isCurrent() {
                    guard isOnConsole() else { return .deny }
                    if let reason = try unattendedPassword.verify(pin, peer: decision.peer.uuid, policy: policy) {
                        if !pin.isEmpty { DiagnosticLog.shared.record(.unattendedAuthentication, role: .host, state: .rejected) }
                        if reason == "denied" { return .deny }
                        return .rejectUnattended(reason)
                    }
                    if !pin.isEmpty { try? unattendedPassword.remember(decision.peer.uuid, policy: policy, for: owner) }
                    unattended = true
                    unattendedExpiry = policy.expiresAt
                    choice = .allow
                } else if decision.unattendedPIN?.isEmpty == false {
                    return .deny
                } else {
                    choice = await confirm(decision)
                }
            } else if decision.unattendedPIN?.isEmpty == false {
                return .deny
            } else {
                let legacy = try hasLegacyGrant(for: decision)
                choice = decision.action == .confirm || legacy ? await confirm(decision) : .allow
            }
        } catch {
            return .deny
        }
        guard choice != .deny, !Task.isCancelled, permits(decision) else { return .deny }
        do {
            if choice == .trust {
                guard decision.mode == .code, decision.scope == .desktop, decision.session != nil,
                      decision.peer.accountID != nil, let owner, let approvals else { return .deny }
                let id = UUID()
                let key = try approvals.approve(id: id, name: decision.peer.name,
                                                idViewer: TrustedIDViewer(owner: owner, peer: decision.peer))
                issuedTrust = id
                let credential = try AccountSessionCredential(id: id, key: key.data, scope: .desktop, exp: 0, persistent: true)
                // The original QDAX already claimed its offer; only subsequent sessions claim a new offer.
                guard let first = try credentials.register(decision, startedAt: startedAt, existing: credential) else { return .deny }
                issued = first
                return .allow(credential)
            }
            let reportEnd: (@Sendable () -> Void)?
            if let grant = decision.organizationGrantId, decision.mode == .organization {
                reportEnd = {
                    Task {
                        let _: BridgeEmpty? = try? await bridge.call("qdax.host.organizationEnded",
                            params: ["id": grant.uuidString.lowercased()])
                    }
                }
            } else {
                reportEnd = nil
            }
            guard let entry = try credentials.register(decision, startedAt: startedAt, reportEnd: reportEnd,
                                                       unattended: unattended, unattendedExpiry: unattendedExpiry) else { return .deny }
            if unattended { DiagnosticLog.shared.record(.unattendedAuthentication, role: .host, state: .accepted) }
            issued = entry
            return .allow(entry.credential)
        } catch {
            issuanceFailure = error
            return .deny
        }
    }

    private func hasLegacyGrant(for decision: AccountExchangeDecision) throws -> Bool {
        guard decision.mode == .account, unattendedPassword != nil, let owner else { return false }
        return try KeyStore.unattendedGrants.load(.init(server: owner.serverURL, account: owner.account, peer: decision.peer.uuid)) != nil
    }

    func servePreview(on connection: NWConnection, firstByte: UInt8, bridge: any AccountKernelBridge,
                      requiresConfirmation: @escaping @MainActor @Sendable () -> Bool = { false },
                      authorize: @escaping @MainActor (AccountExchangeDecision) -> Bool,
                      capture: @escaping @MainActor @Sendable () async throws -> Data) async throws {
        enum Grant: Equatable { case direct, unattended(Data) }
        var initial: Grant?
        try await AccountExchange.servePreview(connection: connection, bridge: bridge, firstByte: firstByte,
            permits: { decision in
                guard authorize(decision), let owner = self.owner, let passwords = self.unattendedPassword else { return false }
                let current: Grant
                do {
                    if let policy = try passwords.load(owner) {
                        guard try passwords.verify("", peer: decision.peer.uuid, policy: policy) == nil else { return false }
                        current = .unattended(policy.salt)
                    } else {
                        guard decision.action == .approve, !requiresConfirmation(),
                              try !self.hasLegacyGrant(for: decision) else { return false }
                        current = .direct
                    }
                } catch { return false }
                if let initial { return initial == current }
                initial = current
                return true
            }, capture: capture)
    }

    nonisolated static func firstUnsecuredByte(on connection: NWConnection) async throws -> UInt8 {
        let timeout = DispatchWorkItem { connection.cancel() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: timeout)
        defer { timeout.cancel() }
        return try await CallbackOperation.run { finish in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { data, _, _, error in
                if let error { finish(.failure(error)) }
                else if let byte = data?.first { finish(.success(byte)) }
                else { finish(.failure(DeskError.invalid("远端在握手开始前关闭连接"))) }
            }
        }
    }
}
