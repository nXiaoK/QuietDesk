import Foundation

/// One host-selected source and four independent, read-only desktop connections.
public struct PresentationRoom: Sendable {
    public static let maximumViewers = 4
    public let id = UUID()
    public let displayID: UInt32
    public private(set) var viewers: [UUID: Bool] = [:]
    public var hasSeat: Bool { viewers.count < Self.maximumViewers }

    public init(displayID: UInt32) { self.displayID = displayID }

    public mutating func admit(_ participant: UUID) -> Bool {
        guard hasSeat, viewers[participant] == nil else { return false }
        viewers[participant] = false
        return true
    }

    public mutating func remove(_ participant: UUID) {
        viewers.removeValue(forKey: participant)
    }

    @discardableResult
    public mutating func setHand(_ packet: PresentationSignal, from participant: UUID) -> Bool {
        guard packet.room == id, packet.participant == participant,
              let previous = viewers[participant], previous != packet.raised else { return false }
        viewers[participant] = packet.raised
        return true
    }
}

/// The host sends the accepted membership and echoes changes to the participant's hand.
public struct PresentationSignal: Codable, Equatable, Sendable {
    public let room: UUID
    public let participant: UUID
    public let raised: Bool

    public init(room: UUID, participant: UUID, raised: Bool) {
        self.room = room
        self.participant = participant
        self.raised = raised
    }

    public func message() throws -> Message { try Wire.json(.presentation, self) }

    public static func read(_ message: Message) throws -> Self {
        guard message.kind == .presentation, message.payload.count <= 128 else {
            throw DeskError.invalid("演示状态消息无效")
        }
        return try Wire.readJSON(Self.self, message.payload)
    }
}
