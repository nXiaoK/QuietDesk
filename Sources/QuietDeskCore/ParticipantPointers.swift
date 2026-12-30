import Foundation

public struct ParticipantPointer: Codable, Equatable, Sendable {
    public let x: UInt16
    public let y: UInt16
    public let caption: String

    public init(x: UInt16, y: UInt16, caption: String) {
        self.x = x
        self.y = y
        self.caption = caption
    }

    public var isValid: Bool {
        x <= 10_000 && y <= 10_000 && Self.validLabel(caption)
    }

    public static func validLabel(_ text: String) -> Bool {
        text.utf8.count <= 240 && !text.unicodeScalars.contains {
            CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0)
        }
    }
}

public struct ParticipantPointerPacket: Codable, Sendable {
    public let revision: UInt64
    public let canvas: UInt32
    public let participant: UUID?
    public let label: String?
    public let point: ParticipantPointer?

    public init(revision: UInt64, canvas: UInt32, participant: UUID? = nil,
                label: String? = nil, point: ParticipantPointer?) {
        self.revision = revision
        self.canvas = canvas
        self.participant = participant
        self.label = label
        self.point = point
    }

    public func message() throws -> Message { try Wire.json(.participantPointer, self) }

    public static func read(_ message: Message, fromHost: Bool) throws -> Self {
        let packet = try Wire.readJSON(Self.self, message.payload)
        guard packet.revision > 0, packet.canvas > 0,
              packet.point?.isValid != false,
              fromHost == (packet.participant != nil),
              fromHost == (packet.label != nil),
              packet.label.map(ParticipantPointer.validLabel) != false else {
            throw DeskError.invalid("参与者指针消息无效")
        }
        return packet
    }
}
