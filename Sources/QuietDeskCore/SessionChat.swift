import Foundation

public enum SessionChatEvent: Equatable, Sendable {
    case peerConsent(Bool)
    case text(String)
}

/// Keep one instance on the serial owner of an authenticated conversation.
public struct SessionChat {
    public static let maximumTextBytes = 1024
    private struct Packet: Codable {
        let sessionID: UUID
        let sequence: UInt64
        var consent: Bool? = nil
        var recipientConsent: UInt64? = nil
        var text: String? = nil
    }

    private let sessionID: UUID
    private var sent: UInt64 = 0
    private var received: UInt64 = 0
    private var localConsent: UInt64?
    private var peerConsent: UInt64?
    private var lastSent: ContinuousClock.Instant?
    private var lastReceived: ContinuousClock.Instant?

    public init?(sessionID: UUID, capabilities: SessionCapabilities) {
        guard capabilities.negotiated.isSuperset(of: [.textChat, .sessionPermissions]) else { return nil }
        self.sessionID = sessionID
    }

    public mutating func resetConsent() {
        localConsent = nil
        peerConsent = nil
    }

    public mutating func setConsent(_ allows: Bool) throws -> Message {
        let packet = Packet(sessionID: sessionID, sequence: sent + 1, consent: allows)
        let message = try encode(packet)
        localConsent = allows ? sent : nil
        return message
    }

    public mutating func send(_ text: String, now: ContinuousClock.Instant = .now) throws -> Message? {
        guard localConsent != nil, let peerConsent, Self.ready(lastSent, now) else { return nil }
        try Self.checkText(text)
        let message = try encode(Packet(sessionID: sessionID, sequence: sent + 1, recipientConsent: peerConsent, text: text))
        lastSent = now
        return message
    }

    public mutating func receive(_ message: Message, now: ContinuousClock.Instant = .now) throws -> SessionChatEvent? {
        guard message.kind == .sessionChat else { throw DeskError.invalid("聊天消息类型无效") }
        let packet = try Wire.readJSON(Packet.self, message.payload)
        guard packet.sessionID == sessionID else { throw DeskError.invalid("聊天会话不匹配") }
        guard packet.sequence > received else { return nil }
        switch (packet.consent, packet.recipientConsent, packet.text) {
        case (let allows?, nil, nil):
            peerConsent = allows ? packet.sequence : nil
            received = packet.sequence
            return .peerConsent(allows)
        case (nil, let recipientConsent?, let text?):
            try Self.checkText(text)
            received = packet.sequence
            guard localConsent == recipientConsent, peerConsent != nil, Self.ready(lastReceived, now) else { return nil }
            lastReceived = now
            return .text(text)
        default:
            throw DeskError.invalid("聊天消息字段无效")
        }
    }

    private static func checkText(_ text: String) throws {
        guard (1...maximumTextBytes).contains(text.utf8.count) else { throw DeskError.invalid("聊天文本长度无效") }
    }

    private static func ready(_ last: ContinuousClock.Instant?, _ now: ContinuousClock.Instant) -> Bool {
        last.map { $0.duration(to: now) >= .milliseconds(100) } ?? true
    }

    private mutating func encode(_ packet: Packet) throws -> Message {
        let message = try Wire.json(.sessionChat, packet)
        guard message.payload.count <= Wire.maximumControlBytes else { throw DeskError.invalid("聊天消息过大") }
        sent = packet.sequence
        return message
    }
}
