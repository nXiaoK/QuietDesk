import Foundation

public struct SessionSystemSummary: Codable, Equatable, Sendable {
    public let osVersion: String?
    public let architecture: String?
    public let hardwareModel: String?
    public let logicalProcessors: UInt32?
    public let memoryMiB: UInt32?

    public init(osVersion: String? = nil, architecture: String? = nil, hardwareModel: String? = nil,
                logicalProcessors: UInt32? = nil, memoryMiB: UInt32? = nil) {
        self.osVersion = osVersion
        self.architecture = architecture
        self.hardwareModel = hardwareModel
        self.logicalProcessors = logicalProcessors
        self.memoryMiB = memoryMiB
    }

    fileprivate func validate() throws {
        let labels = [osVersion, architecture, hardwareModel].compactMap { $0 }
        guard !labels.isEmpty || logicalProcessors != nil || memoryMiB != nil,
              logicalProcessors != 0, memoryMiB != 0,
              labels.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 128
                  && !$0.unicodeScalars.contains(where: Self.invalidLabelScalar) }) else {
            throw DeskError.invalid("系统摘要字段无效")
        }
    }

    private static func invalidLabelScalar(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.properties.generalCategory == .control { return true }
        switch scalar.value {
        case 0x061c, 0x200b...0x200f, 0x2028...0x202e, 0x2060...0x206f, 0xfeff: return true
        default: return false
        }
    }
}

public enum SessionSummaryFailure: String, Codable, Sendable {
    case denied, unavailable
}

public enum SessionSummaryOutcome: Equatable, Sendable {
    case available(SessionSystemSummary)
    case failed(SessionSummaryFailure)
}

public struct SessionSystemSummaryRequest: Codable, Sendable {
    public let sessionID: UUID
    public let id: UUID

    public static func receive(_ message: Message, sessionID: UUID, using capabilities: SessionCapabilities) throws -> Self {
        guard message.kind == .sessionSystemSummaryRequest, capabilities.isHost, Self.enabled(capabilities) else {
            throw DeskError.invalid("会话未协商系统摘要")
        }
        let request = try Wire.readJSON(Self.self, message.payload)
        guard request.sessionID == sessionID else { throw DeskError.invalid("系统摘要会话不匹配") }
        return request
    }

    public func reply(_ outcome: SessionSummaryOutcome) throws -> Message {
        let packet: SessionSystemSummaryQuery.Reply
        switch outcome {
        case .available(let summary): packet = .init(sessionID: sessionID, id: id, summary: summary, failure: nil)
        case .failed(let failure): packet = .init(sessionID: sessionID, id: id, summary: nil, failure: failure)
        }
        return try Wire.json(.sessionSystemSummaryResult, packet)
    }

    fileprivate static func enabled(_ capabilities: SessionCapabilities) -> Bool {
        capabilities.negotiated.isSuperset(of: [.sessionPermissions, .systemSummary])
    }
}

/// One outstanding viewer request per control connection.
public struct SessionSystemSummaryQuery {
    fileprivate struct Reply: Codable {
        let sessionID: UUID
        let id: UUID
        let summary: SessionSystemSummary?
        let failure: SessionSummaryFailure?
    }

    private let sessionID: UUID
    private var pending: (id: UUID, deadline: ContinuousClock.Instant)?

    public init?(sessionID: UUID, capabilities: SessionCapabilities) {
        guard capabilities.isViewer, SessionSystemSummaryRequest.enabled(capabilities) else { return nil }
        self.sessionID = sessionID
    }

    public mutating func request(id: UUID = UUID(), now: ContinuousClock.Instant = .now) throws -> Message? {
        expire(now: now)
        guard pending == nil else { return nil }
        let message = try Wire.json(.sessionSystemSummaryRequest, SessionSystemSummaryRequest(sessionID: sessionID, id: id))
        pending = (id, now + .seconds(10))
        return message
    }

    @discardableResult
    public mutating func expire(now: ContinuousClock.Instant = .now) -> Bool {
        guard let pending, now >= pending.deadline else { return false }
        cancel()
        return true
    }

    public mutating func cancel() { pending = nil }

    public mutating func receive(_ message: Message, now: ContinuousClock.Instant = .now) throws -> SessionSummaryOutcome? {
        guard message.kind == .sessionSystemSummaryResult else { throw DeskError.invalid("系统摘要回复类型无效") }
        let reply = try Wire.readJSON(Reply.self, message.payload)
        guard reply.sessionID == sessionID else { throw DeskError.invalid("系统摘要会话不匹配") }
        expire(now: now)
        guard pending?.id == reply.id else { return nil }
        let outcome: SessionSummaryOutcome
        switch (reply.summary, reply.failure) {
        case (let summary?, nil):
            try summary.validate()
            outcome = .available(summary)
        case (nil, let failure?): outcome = .failed(failure)
        default: throw DeskError.invalid("系统摘要回复字段无效")
        }
        cancel()
        return outcome
    }
}
