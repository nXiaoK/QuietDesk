import Foundation

public enum RecordingConsentEvent: Equatable, Sendable {
    case requested(RecordingTicket, remoteAudio: Bool)
    case decided(Bool)
    case stopped
}

public struct RecordingTicket: Equatable, Sendable {
    fileprivate let sessionID: UUID
    fileprivate let request: UInt64
}

public struct RecordingConsent {
    public enum Role: Sendable { case viewer, host }

    private struct Packet: Codable {
        let sessionID: UUID
        let request: UInt64
        var remoteAudio: Bool? = nil
        var allowed: Bool? = nil
    }

    private struct Request {
        let number: UInt64
        let remoteAudio: Bool
        let deadline: ContinuousClock.Instant
        var approved = false
    }

    private let sessionID: UUID
    private let role: Role
    private var lastRequest: UInt64 = 0
    private var current: Request?

    public init?(sessionID: UUID, role: Role, capabilities: SessionCapabilities) {
        guard (role == .host ? capabilities.isHost : capabilities.isViewer),
              capabilities.negotiated.isSuperset(of: [.recordingConsent, .sessionPermissions]) else { return nil }
        self.sessionID = sessionID
        self.role = role
    }

    public mutating func request(remoteAudio: Bool = false, now: ContinuousClock.Instant = .now) throws -> Message? {
        guard role == .viewer, current == nil else { return nil }
        let packet = Packet(sessionID: sessionID, request: lastRequest + 1, remoteAudio: remoteAudio)
        let message = try Wire.json(.recordingRequest, packet)
        lastRequest = packet.request
        begin(packet.request, remoteAudio: remoteAudio, now: now)
        return message
    }

    public mutating func decide(_ ticket: RecordingTicket, allow: Bool, now: ContinuousClock.Instant = .now) throws -> Message? {
        guard role == .host, let current, !current.approved, now < current.deadline, ticket == token(for: current) else { return nil }
        let message = try Wire.json(.recordingDecision, Packet(sessionID: sessionID, request: current.number, allowed: allow))
        resolve(allow)
        return message
    }

    public mutating func stop() throws -> Message? {
        guard let current else { return nil }
        self.current = nil
        return try Wire.json(.recordingStop, Packet(sessionID: sessionID, request: current.number))
    }

    public mutating func invalidate() { current = nil }

    /// Send the returned stop on the control connection when the pending timer fires.
    public mutating func expire(now: ContinuousClock.Instant = .now) throws -> Message? {
        guard let current, !current.approved, now >= current.deadline else { return nil }
        return try stop()
    }

    public var ticket: RecordingTicket? {
        guard role == .viewer, let current, current.approved else { return nil }
        return token(for: current)
    }

    /// Commit on the same serial owner as receive/stop. A nil return skips the write.
    public func writeSample<T>(_ ticket: RecordingTicket, remoteAudio: Bool = false, _ write: () throws -> T) rethrows -> T? {
        guard role == .viewer, let current, current.approved, ticket == token(for: current),
              !remoteAudio || current.remoteAudio else { return nil }
        return try write()
    }

    public mutating func receive(_ message: Message, now: ContinuousClock.Instant = .now) throws -> RecordingConsentEvent? {
        let packet = try Wire.readJSON(Packet.self, message.payload)
        guard packet.sessionID == sessionID else { throw DeskError.invalid("录制会话不匹配") }
        switch (message.kind, role, packet.remoteAudio, packet.allowed) {
        case (.recordingRequest, .host, let audio?, nil):
            guard packet.request > lastRequest else { return nil }
            lastRequest = packet.request
            guard current == nil else { return nil }
            begin(packet.request, remoteAudio: audio, now: now)
            return .requested(RecordingTicket(sessionID: sessionID, request: packet.request), remoteAudio: audio)
        case (.recordingDecision, .viewer, nil, let allowed?):
            guard let current, current.number == packet.request, !current.approved, now < current.deadline else { return nil }
            resolve(allowed)
            return .decided(allowed)
        case (.recordingStop, _, nil, nil):
            guard current?.number == packet.request else { return nil }
            invalidate()
            return .stopped
        default:
            throw DeskError.invalid("录制消息方向或字段无效")
        }
    }

    private func token(for request: Request) -> RecordingTicket {
        RecordingTicket(sessionID: sessionID, request: request.number)
    }

    private mutating func begin(_ number: UInt64, remoteAudio: Bool, now: ContinuousClock.Instant) {
        current = Request(number: number, remoteAudio: remoteAudio, deadline: now + .seconds(30))
    }

    private mutating func resolve(_ allowed: Bool) {
        if allowed { current?.approved = true } else { invalidate() }
    }
}
