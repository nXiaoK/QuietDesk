import Foundation
import QuietDeskCore

final class AccountCredentialTable: @unchecked Sendable {
    struct Entry: Sendable {
        let credential: AccountSessionCredential
        let peer: AccountExchangeDecision.Peer
        let session: String?
        let mode: AccountExchangeDecision.Mode
        let deadline: ContinuousClock.Instant
        let unattended: Bool
    }

    private struct Stored {
        let entry: Entry
        let expiry: Task<Void, Never>
        var connections: [UUID: @Sendable (String) -> Void] = [:]

        func close(_ reason: String) {
            expiry.cancel()
            for close in connections.values { close(reason) }
        }
    }

    private static let maximumCredentials = 256
    private static let maximumLifetimeMS: Int64 = 12 * 60 * 60 * 1_000
    private let lock = NSLock()
    private var storage: [UUID: Stored] = [:]

    deinit { removeAll(reason: "账号共享已停止") }

    func register(_ decision: AccountExchangeDecision, startedAt: ContinuousClock.Instant,
                  existing credential: AccountSessionCredential? = nil,
                  unattended: Bool = false, unattendedExpiry: Date? = nil) throws -> Entry? {
        guard let lifetime = decision.expiresInMs, (1...Self.maximumLifetimeMS).contains(lifetime) else {
            throw DeskError.invalid("账号内核未返回有效的会话凭据期限")
        }
        let sessionDeadline = startedAt.advanced(by: .milliseconds(lifetime))
        let deadline: ContinuousClock.Instant
        if let unattendedExpiry {
            deadline = min(sessionDeadline, ContinuousClock.now.advanced(by: .seconds(unattendedExpiry.timeIntervalSinceNow)))
        } else {
            deadline = sessionDeadline
        }
        let credential = try credential ?? AccountSessionCredential(id: UUID(), key: PairingKey.generate().data, scope: decision.scope,
                                                                    exp: decision.exp, persistent: false)
        guard credential.scope == decision.scope else { return nil }
        let entry = Entry(credential: credential, peer: decision.peer, session: decision.session, mode: decision.mode,
                          deadline: deadline, unattended: unattended)
        return lock.withLock {
            guard deadline > ContinuousClock.now, storage.count < Self.maximumCredentials else { return nil }
            let id = credential.id
            let expiry = Task { [weak self] in
                do { try await ContinuousClock().sleep(until: deadline) }
                catch { return }
                self?.remove(id, reason: "账号会话凭据已到期")
            }
            storage[id] = Stored(entry: entry, expiry: expiry)
            return entry
        }
    }

    func isCurrent(_ id: UUID) -> Bool {
        lock.withLock { storage[id].map { $0.entry.deadline > ContinuousClock.now } ?? false }
    }

    /// Only the host's authenticated, unexpired grant can expand a window catalog.
    func permitsUnattendedWindows(_ id: UUID) -> Bool {
        lock.withLock {
            guard let entry = storage[id]?.entry else { return false }
            return entry.unattended && entry.mode == .account && entry.peer.sameAccount
                && entry.deadline > ContinuousClock.now
        }
    }

    func key(for id: UUID) -> PairingKey? {
        lock.withLock {
            guard let entry = storage[id]?.entry, entry.deadline > ContinuousClock.now else { return nil }
            return entry.credential.pairingKey
        }
    }

    /// Only a live session credential of a device on this account may ask this Mac to dial out.
    func reverseDirectKey(for id: UUID) -> Data? {
        lock.withLock {
            guard let entry = storage[id]?.entry, entry.deadline > ContinuousClock.now, entry.mode == .account,
                  entry.session == nil, entry.peer.sameAccount, entry.credential.scope == .full,
                  !entry.credential.persistent else { return nil }
            return entry.credential.key
        }
    }

    func attach(connection: UUID, credential: UUID, role: MediaChannelRole? = nil, close: @escaping @Sendable (String) -> Void) -> Entry? {
        lock.withLock {
            guard let entry = storage[credential]?.entry, entry.deadline > ContinuousClock.now else { return nil }
            storage[credential]?.connections[connection] = close
            return entry
        }
    }

    func detach(connection: UUID, credential: UUID) {
        lock.withLock {
            storage[credential]?.connections.removeValue(forKey: connection)
        }
    }

    func remove(_ credential: UUID, reason: String) {
        let removed = lock.withLock { storage.removeValue(forKey: credential) }
        removed?.close(reason)
    }

    func removeDevices(_ devices: Set<UUID>, reason: String) {
        removeEntries(reason: reason) { $0.session == nil && devices.contains($0.peer.uuid) }
    }

    func removeSessions(_ sessions: Set<String>, reason: String) {
        removeEntries(reason: reason) { $0.session.map(sessions.contains) ?? false }
    }

    func removeMode(_ mode: AccountExchangeDecision.Mode, reason: String) {
        removeEntries(reason: reason) { $0.mode == mode }
    }

    func removeUnattended() {
        removeEntries(reason: "无人值守授权已结束") { $0.unattended }
    }

    func removeAll(reason: String) {
        removeEntries(reason: reason) { _ in true }
    }

    func removeExpired(at now: ContinuousClock.Instant = ContinuousClock.now) {
        removeEntries(reason: "账号会话凭据已到期") { $0.deadline <= now }
    }

    private func removeEntries(reason: String, matching predicate: (Entry) -> Bool) {
        let removed: [Stored] = lock.withLock {
            let ids = storage.values.compactMap { predicate($0.entry) ? $0.entry.credential.id : nil }
            return ids.compactMap { storage.removeValue(forKey: $0) }
        }
        for record in removed { record.close(reason) }
    }
}
