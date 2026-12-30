import Foundation

public enum CollaborationSurface: UInt8, CaseIterable, Sendable {
    case annotation, pen, touch

    var kind: MessageKind {
        switch self {
        case .annotation: .annotationUpdate
        case .pen: .penUpdate
        case .touch: .touchUpdate
        }
    }

}

public struct CollaborationPoint: Codable, Equatable, Sendable {
    public let id: UInt8
    public let x: UInt16
    public let y: UInt16
    public let pressure: UInt16?
    public let tiltX: Int16?
    public let tiltY: Int16?

    public init(id: UInt8, x: UInt16, y: UInt16, pressure: UInt16? = nil, tiltX: Int16? = nil, tiltY: Int16? = nil) {
        self.id = id
        self.x = x
        self.y = y
        self.pressure = pressure
        self.tiltX = tiltX
        self.tiltY = tiltY
    }
}

public struct CollaborationUpdate: Codable, Equatable, Sendable {
    public enum Action: String, Codable, Sendable { case points, clear, begin, update, end }

    public let revision: UInt64
    public let sequence: UInt64
    public let canvas: UInt32
    public let action: Action
    public let points: [CollaborationPoint]

    public init(revision: UInt64, sequence: UInt64, canvas: UInt32, action: Action, points: [CollaborationPoint]) {
        self.revision = revision
        self.sequence = sequence
        self.canvas = canvas
        self.action = action
        self.points = points
    }

    func validate(for surface: CollaborationSurface) throws {
        let limit: Int
        switch (surface, action) {
        case (.annotation, .points): limit = 32
        case (.annotation, .clear), (.pen, .end), (.touch, .end): limit = 0
        case (.pen, .begin), (.pen, .update): limit = 1
        case (.touch, .begin), (.touch, .update): limit = 10
        default: throw invalidCollaboration()
        }
        guard revision > 0, sequence > 0, canvas > 0, points.count <= limit,
              points.isEmpty == (limit == 0) else { throw invalidCollaboration() }

        var ids: Set<UInt8> = []
        for point in points {
            guard point.x <= 10_000, point.y <= 10_000 else { throw invalidCollaboration() }
            if surface == .touch {
                guard point.id < 10, ids.insert(point.id).inserted else { throw invalidCollaboration() }
            } else {
                guard point.id == 0 else { throw invalidCollaboration() }
            }
            if surface == .pen {
                guard let pressure = point.pressure, pressure <= 10_000,
                      let tiltX = point.tiltX, (-9_000...9_000).contains(tiltX),
                      let tiltY = point.tiltY, (-9_000...9_000).contains(tiltY) else { throw invalidCollaboration() }
            } else {
                guard point.pressure == nil, point.tiltX == nil, point.tiltY == nil else { throw invalidCollaboration() }
            }
        }
    }
}

public struct CollaborationTalkControl: Codable, Sendable {
    public enum Action: String, Codable, Sendable { case start, stop }

    public let revision: UInt64
    public let epoch: UInt32
    public let action: Action

    public init(revision: UInt64, epoch: UInt32, action: Action) {
        self.revision = revision
        self.epoch = epoch
        self.action = action
    }

    func validate() throws {
        guard revision > 0, epoch > 0 else { throw invalidCollaboration() }
    }
}

public enum CollaborationPacket: Sendable {
    case surface(CollaborationSurface, CollaborationUpdate)
    case talkControl(CollaborationTalkControl)
    case talkFrame(revision: UInt64, RemoteAudioPacket)

    public func message() throws -> Message {
        switch self {
        case let .surface(surface, update):
            try update.validate(for: surface)
            return try Wire.json(surface.kind, update)
        case .talkControl(let control):
            try control.validate()
            return try Wire.json(.talkControl, control)
        case let .talkFrame(revision, packet):
            try Self.validateTalkFrame(revision: revision, packet: packet)
            var payload = Data()
            payload.put(revision)
            payload.append(packet.encode())
            return Message(.talkFrame, payload)
        }
    }

    public static func decode(_ message: Message) throws -> Self {
        switch message.kind {
        case .annotationUpdate, .penUpdate, .touchUpdate:
            let surface: CollaborationSurface = switch message.kind {
            case .annotationUpdate: .annotation
            case .penUpdate: .pen
            default: .touch
            }
            let update = try Wire.readJSON(CollaborationUpdate.self, message.payload)
            try update.validate(for: surface)
            return .surface(surface, update)
        case .talkControl:
            let control = try Wire.readJSON(CollaborationTalkControl.self, message.payload)
            try control.validate()
            return .talkControl(control)
        case .talkFrame:
            guard message.payload.count <= 8 + RemoteAudioPacket.headerBytes + RemoteAudioPacket.maximumPayloadBytes else {
                throw invalidCollaboration()
            }
            var reader = ByteReader(message.payload)
            let revision: UInt64 = try reader.take()
            let packet = try RemoteAudioPacket.decode(reader.bytes(reader.remaining))
            try validateTalkFrame(revision: revision, packet: packet)
            return .talkFrame(revision: revision, packet)
        default: throw invalidCollaboration()
        }
    }

    private static func validateTalkFrame(revision: UInt64, packet: RemoteAudioPacket) throws {
        guard revision > 0, packet.sequence > 0, packet.channels == 2, packet.previousOpusPayload == nil else {
            throw invalidCollaboration()
        }
    }
}

private func invalidCollaboration() -> DeskError { .invalid("协作消息无效") }

/// Capability intersection for one authenticated control connection.
public struct CollaborationAccess: Sendable {
    private let capabilities: SessionCapabilities

    public init(_ capabilities: SessionCapabilities) { self.capabilities = capabilities }

    public func requiredPermission(for kind: MessageKind, sending: Bool) -> SessionPermission? {
        let fromViewer = sending ? capabilities.isViewer : capabilities.isHost
        let capability: SessionCapability
        let permission: SessionPermission
        switch kind {
        case .annotationUpdate:
            (capability, permission) = (.annotation, [.view, .annotate])
        case .penUpdate where fromViewer:
            (capability, permission) = (.penInput, [.view, .input, .pen])
        case .touchUpdate where fromViewer:
            (capability, permission) = (.touchInput, [.view, .input, .touch])
        case .talkControl, .talkFrame:
            (capability, permission) = fromViewer ? (.talkToHost, [.view, .talkToHost]) : (.talkToViewer, [.view, .talkToViewer])
        default:
            return nil
        }
        return capabilities.negotiated.isSuperset(of: [.sessionPermissions, capability]) ? permission : nil
    }
}

public enum CollaborationEffect: Sendable {
    case draw([CollaborationPoint]), clear
    case contacts(CollaborationSurface, [CollaborationPoint])
    case startTalk(UInt32), play(RemoteAudioPacket), stopTalk
}

/// Serialize policy changes, timers, incoming messages and effect commits per connection.
public struct CollaborationReceiver {
    private struct SurfaceState {
        var sequence: UInt64 = 0
        var lastUpdate: UInt64?
        var contactDeadline: UInt64?
    }

    private let access: CollaborationAccess
    private var snapshot: SessionPermissionSnapshot?
    private var local: SessionPermission = []
    private var canvas: UInt32 = 0
    private var surfaces = Array(repeating: SurfaceState(), count: CollaborationSurface.allCases.count)
    private var annotationPoints = 0
    private var talkEpoch: UInt32 = 0
    private var talkSequence: UInt64 = 0
    private var talkDeadline: UInt64?
    private var lastTalkStart: UInt64?
    private var lastTalkFrame: UInt64?

    public init(access: CollaborationAccess) { self.access = access }

    /// A nil snapshot ends the session. Create a new receiver for a new connection.
    public mutating func configure(snapshot: SessionPermissionSnapshot?, local: SessionPermission, canvas: UInt32) -> [CollaborationEffect] {
        let canvasChanged = self.canvas != canvas
        self.snapshot = snapshot
        self.local = local
        self.canvas = canvas
        var effects: [CollaborationEffect] = []
        if canvasChanged || !allows(.annotationUpdate) {
            if annotationPoints > 0 { effects.append(.clear) }
            annotationPoints = 0
        }
        for surface in [CollaborationSurface.pen, .touch] where canvasChanged || !allows(surface.kind) {
            if let effect = release(surface) { effects.append(effect) }
        }
        if !allows(.talkControl), let effect = stopTalk() { effects.append(effect) }
        return effects
    }

    /// Supply elapsed milliseconds from a local monotonic clock, including during silence.
    public mutating func expire(now: UInt64) -> [CollaborationEffect] {
        var effects: [CollaborationEffect] = []
        for surface in [CollaborationSurface.pen, .touch] {
            if let deadline = surfaces[Int(surface.rawValue)].contactDeadline, now >= deadline,
               let effect = release(surface) { effects.append(effect) }
        }
        if let talkDeadline, now >= talkDeadline, let effect = stopTalk() { effects.append(effect) }
        return effects
    }

    /// Run expire before receive so cleanup can be committed even if decoding throws.
    public mutating func receive(_ message: Message, now: UInt64) throws -> [CollaborationEffect] {
        guard allows(message.kind), let revision = snapshot?.revision else { return [] }
        switch try CollaborationPacket.decode(message) {
        case let .surface(surface, update) where update.canvas == canvas &&
             (update.revision == revision || (update.action == .end && update.revision < revision)):
            return apply(surface, update, now: now)
        case .talkControl(let control) where control.revision == revision ||
             (control.action == .stop && control.revision < revision && control.epoch == talkEpoch):
            return apply(control, now: now)
        case let .talkFrame(incomingRevision, packet) where incomingRevision == revision:
            guard let deadline = talkDeadline, now < deadline, packet.epoch == talkEpoch,
                  packet.sequence > talkSequence else { return [] }
            talkSequence = packet.sequence
            guard Self.spaced(lastTalkFrame, now, by: 10) else { return [] }
            lastTalkFrame = now
            talkDeadline = now + 750
            return [.play(packet)]
        default:
            return []
        }
    }

    private func allows(_ kind: MessageKind) -> Bool {
        guard let required = access.requiredPermission(for: kind, sending: false), let snapshot else { return false }
        return local.contains(required) && snapshot.permissions.contains(required)
    }

    private mutating func apply(_ surface: CollaborationSurface, _ update: CollaborationUpdate, now: UInt64) -> [CollaborationEffect] {
        let index = Int(surface.rawValue)
        guard update.sequence > surfaces[index].sequence else { return [] }
        surfaces[index].sequence = update.sequence
        switch update.action {
        case .clear:
            guard annotationPoints > 0 else { return [] }
            annotationPoints = 0
            return [.clear]
        case .end:
            return release(surface).map { [$0] } ?? []
        case .points:
            guard annotationPoints + update.points.count <= 4_096,
                  Self.spaced(surfaces[index].lastUpdate, now, by: 16) else { return [] }
            surfaces[index].lastUpdate = now
            annotationPoints += update.points.count
            return [.draw(update.points)]
        case .begin, .update:
            let deadline = surfaces[index].contactDeadline
            guard update.action == .begin ? deadline == nil : (deadline.map { now < $0 } ?? false) else { return [] }
            guard Self.spaced(surfaces[index].lastUpdate, now, by: 8) else { return [] }
            surfaces[index].lastUpdate = now
            surfaces[index].contactDeadline = now + 300
            return [.contacts(surface, update.points)]
        }
    }

    private mutating func apply(_ control: CollaborationTalkControl, now: UInt64) -> [CollaborationEffect] {
        switch control.action {
        case .stop:
            guard control.epoch >= talkEpoch else { return [] }
            talkEpoch = control.epoch
            return stopTalk().map { [$0] } ?? []
        case .start:
            guard control.epoch > talkEpoch else { return [] }
            talkEpoch = control.epoch
            var effects = stopTalk().map { [$0] } ?? []
            guard Self.spaced(lastTalkStart, now, by: 50) else { return effects }
            lastTalkStart = now
            lastTalkFrame = nil
            talkSequence = 0
            talkDeadline = now + 750
            effects.append(.startTalk(talkEpoch))
            return effects
        }
    }

    private mutating func release(_ surface: CollaborationSurface) -> CollaborationEffect? {
        let index = Int(surface.rawValue)
        guard surfaces[index].contactDeadline != nil else { return nil }
        surfaces[index].contactDeadline = nil
        return .contacts(surface, [])
    }

    private mutating func stopTalk() -> CollaborationEffect? {
        guard talkDeadline != nil else { return nil }
        talkDeadline = nil
        return .stopTalk
    }

    private static func spaced(_ last: UInt64?, _ now: UInt64, by interval: UInt64) -> Bool {
        last.map { now >= $0 && now - $0 >= interval } ?? true
    }
}
