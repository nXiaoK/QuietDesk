import Foundation

public struct SessionPermission: OptionSet, Sendable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let view = Self(rawValue: 1 << 0)
    public static let input = Self(rawValue: 1 << 1)
    public static let clipboardToHost = Self(rawValue: 1 << 2)
    public static let clipboardToViewer = Self(rawValue: 1 << 3)
    public static let filesToHost = Self(rawValue: 1 << 4)
    public static let filesToViewer = Self(rawValue: 1 << 5)
    public static let recording = Self(rawValue: 1 << 6)
    public static let chat = Self(rawValue: 1 << 7)
    public static let systemSummary = Self(rawValue: 1 << 8)
    public static let power = Self(rawValue: 1 << 9)
    public static let annotate = Self(rawValue: 1 << 10)
    public static let pen = Self(rawValue: 1 << 11)
    public static let touch = Self(rawValue: 1 << 12)
    public static let talkToHost = Self(rawValue: 1 << 13)
    public static let talkToViewer = Self(rawValue: 1 << 14)
    public static let screenshot = Self(rawValue: 1 << 15)
}

/// Values come from authenticated admission and are kept off the wire.
public struct SessionPermissionBinding: Equatable, Sendable {
    public let sessionID: UUID
    public let actorID: String
    public let targetID: String

    public init(sessionID: UUID = UUID(), actorID: String, targetID: String) {
        self.sessionID = sessionID
        self.actorID = actorID
        self.targetID = targetID
    }
}

public struct SessionPermissionSnapshot: Codable, Equatable, Sendable {
    public let sessionID: UUID
    public let revision: UInt64
    private let grants: UInt32

    public var permissions: SessionPermission { SessionPermission(rawValue: grants) }

    fileprivate init(sessionID: UUID, revision: UInt64, permissions: SessionPermission) {
        self.sessionID = sessionID
        self.revision = revision
        self.grants = permissions.rawValue
    }

    public func message(using capabilities: SessionCapabilities) throws -> Message? {
        guard capabilities.isHost, capabilities.negotiated.contains(.sessionPermissions) else { return nil }
        return try Wire.json(.sessionPermissions, self)
    }
}

/// Own one mirror per authenticated control connection.
public struct SessionPermissionMirror {
    public private(set) var snapshot: SessionPermissionSnapshot?
    public init() {}

    @discardableResult
    public mutating func receive(_ message: Message, using capabilities: SessionCapabilities) throws -> SessionPermission {
        guard message.kind == .sessionPermissions, capabilities.isViewer, capabilities.negotiated.contains(.sessionPermissions) else {
            throw SessionPermissionError.unexpected
        }
        let incoming = try Wire.readJSON(SessionPermissionSnapshot.self, message.payload)
        if let snapshot {
            guard incoming.sessionID == snapshot.sessionID, incoming.revision > snapshot.revision else {
                throw SessionPermissionError.stale
            }
        } else if incoming.revision == 0 {
            throw SessionPermissionError.stale
        }
        let removed = (snapshot?.permissions ?? []).subtracting(incoming.permissions)
        snapshot = incoming
        return removed
    }
}

public enum SessionPermissionError: Error {
    case unexpected, stale
}

public struct SessionPermissionTicket: Equatable, Sendable {
    fileprivate let gateID: UUID
    public let revision: UInt64
    fileprivate let required: SessionPermission
}

/// The effect closure commits one bounded operation under the same lock as policy updates.
/// The closure must not reenter this gate. Deferred work must return with its original ticket.
public final class SessionPermissionGate: @unchecked Sendable {
    private let lock = NSLock()
    private let gateID = UUID()
    public let binding: SessionPermissionBinding
    private var deadline: ContinuousClock.Instant?
    private var current: SessionPermissionSnapshot
    private var ended = false

    public init(binding: SessionPermissionBinding, permissions: SessionPermission,
                deadline: ContinuousClock.Instant? = nil) {
        self.binding = binding
        self.deadline = deadline
        current = SessionPermissionSnapshot(sessionID: binding.sessionID, revision: 1, permissions: permissions)
    }

    public var snapshot: SessionPermissionSnapshot {
        lock.withLock {
            active ? current : SessionPermissionSnapshot(sessionID: binding.sessionID,
                                                          revision: current.revision + (current.permissions.isEmpty ? 0 : 1), permissions: [])
        }
    }

    public func renew(until proposed: ContinuousClock.Instant) -> Bool {
        lock.withLock {
            guard active, let deadline, ContinuousClock.now < proposed else { return false }
            self.deadline = max(deadline, proposed)
            return true
        }
    }

    @discardableResult
    public func replace(_ permissions: SessionPermission) -> SessionPermission {
        lock.withLock { update(active ? permissions : []) }
    }

    @discardableResult
    public func end() -> SessionPermission {
        lock.withLock {
            ended = true
            return update([])
        }
    }

    public func authorize(_ required: SessionPermission, for binding: SessionPermissionBinding) -> SessionPermissionTicket? {
        lock.withLock {
            guard active, binding == self.binding, !required.isEmpty, current.permissions.contains(required) else { return nil }
            return SessionPermissionTicket(gateID: gateID, revision: current.revision, required: required)
        }
    }

    /// False means the effect was skipped.
    @discardableResult
    public func perform(_ ticket: SessionPermissionTicket, requiring required: SessionPermission, _ effect: () throws -> Void) rethrows -> Bool {
        try lock.withLock {
            guard active, ticket.gateID == gateID, ticket.revision == current.revision, ticket.required == required else { return false }
            try effect()
            return true
        }
    }

    // For a synchronous commit with no independently admitted permission-bearing work.
    func performIfGranted(_ permission: SessionPermission, _ effect: () -> Void) {
        lock.withLock {
            if active, current.permissions.contains(permission) { effect() }
        }
    }

    private var active: Bool { !ended && (deadline.map { ContinuousClock.now < $0 } ?? true) }

    private func update(_ permissions: SessionPermission) -> SessionPermission {
        let previous = current.permissions
        if previous != permissions {
            current = SessionPermissionSnapshot(sessionID: binding.sessionID, revision: current.revision + 1, permissions: permissions)
        }
        return previous.subtracting(permissions)
    }
}
