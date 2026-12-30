import Foundation

public struct ReverseShareSignal: Codable, Sendable {
    public enum Action: String, Codable, Sendable {
        case invite, offer, accept, ready, stop, acknowledge
    }

    public let action: Action
    public let id: UUID
    public let sequence: UInt32?
    public let width: Int?
    public let height: Int?

    public init(_ action: Action, id: UUID, sequence: UInt32? = nil, width: Int? = nil, height: Int? = nil) {
        self.action = action
        self.id = id
        self.sequence = sequence
        self.width = width
        self.height = height
    }

    public func message() throws -> Message { try Wire.json(.reverseShareControl, self) }

    public static func read(_ message: Message) throws -> Self {
        let signal = try Wire.readJSON(Self.self, message.payload)
        let ready = signal.action == .ready
        guard (signal.sequence != nil) == (signal.action == .acknowledge),
              ready == (signal.width != nil), ready == (signal.height != nil),
              signal.width.map({ (1...1280).contains($0) }) != false,
              signal.height.map({ (1...1280).contains($0) }) != false else {
            throw DeskError.invalid("反向共享控制消息无效")
        }
        return signal
    }

    public static let maximumVideoBytes = 512 * 1024

    public static func video(_ packet: VideoPacket, id: UUID) throws -> Message {
        let data = try packet.encode()
        guard data.count + 16 <= maximumVideoBytes else { throw DeskError.invalid("反向共享帧过大") }
        return Message(.reverseShareVideo, withUnsafeBytes(of: id.uuid) { Data($0) } + data)
    }

    public static func readVideo(_ message: Message, id: UUID) throws -> VideoPacket? {
        guard message.payload.count <= maximumVideoBytes else { throw DeskError.invalid("反向共享帧过大") }
        guard withUnsafeBytes(of: id.uuid, { message.payload.prefix(16).elementsEqual($0) }) else { return nil }
        let packet = try VideoPacket.decode(Data(message.payload.dropFirst(16)))
        guard packet.codec == .h264 else { throw DeskError.invalid("反向共享编码无效") }
        return packet
    }
}

/// The original viewer is the sole presenter of a new reverse share. The original host is its viewer.
public struct ReverseShareConsent: Sendable {
    public enum Role: Sendable { case originalHost, originalViewer }
    public enum Phase: Sendable { case idle, invited, offered, active }

    public let role: Role
    public private(set) var phase: Phase = .idle
    public private(set) var id: UUID?
    private var retired: UUID?

    public init(role: Role) { self.role = role }

    @discardableResult
    public mutating func apply(_ signal: ReverseShareSignal, outgoing: Bool) -> Bool {
        let fromHost = (role == .originalHost) == outgoing
        switch signal.action {
        case .invite:
            guard fromHost, phase == .idle, signal.id != retired else { return false }
            phase = .invited
            id = signal.id
        case .offer:
            guard !fromHost, signal.id != retired,
                  phase == .idle || phase == .invited else { return false }
            phase = .offered
            id = signal.id
        case .accept:
            guard fromHost, phase == .offered, id == signal.id else { return false }
            phase = .active
        case .ready:
            return !fromHost && phase == .active && id == signal.id
        case .stop:
            guard id == signal.id else { return false }
            retired = id
            id = nil
            phase = .idle
        case .acknowledge:
            return fromHost && phase == .active && id == signal.id
        }
        return true
    }
}

public struct ReversePlaybackCaptureGate: Sendable {
    public private(set) var isSuppressed = false
    private var earliestDisplayTime: UInt64?

    public init() {}

    public mutating func setPlaybackVisible(_ visible: Bool, at displayTime: UInt64) {
        isSuppressed = visible
        earliestDisplayTime = visible ? nil : displayTime
    }

    public func permitsFrame(displayTime: UInt64?) -> Bool {
        guard !isSuppressed else { return false }
        guard let earliestDisplayTime else { return true }
        return displayTime.map { $0 >= earliestDisplayTime } ?? false
    }
}
