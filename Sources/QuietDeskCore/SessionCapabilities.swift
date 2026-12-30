import Foundation

// BEGIN WIRE REGISTRY
public enum SessionCapability: UInt16, CaseIterable, Sendable {
    case textChat = 1
    case sessionPermissions = 2
    case recordingConsent = 3
    case systemSummary = 4
    case qualityPreset = 5
    case powerActionOutcome = 6
    case annotation = 7
    case penInput = 8
    case touchInput = 9
    case talkToHost = 10
    case talkToViewer = 11
    case localCamera = 12
    case sessionPDFPrint = 13
    case interactiveTerminal = 14
    case gamepad = 15
    case participantPointers = 16
    case controlHandoff = 17
    case reverseShare = 18
    case sessionPrintQueue = 19
    case serialBridge = 20
    case presentation = 21
    case sessionMicrophone = 22
    case surroundSystemAudio = 23
    case unattendedTerminal = 24
    case desktopTransitionV1 = 25
    case remoteApplication = 26
    case applicationOnly = 27
    case directPaste = 28
    case applicationCandidates = 29
    case applicationText = 30
    case inputBlockNotice = 31
    case independentAnnotations = 32
}

private let maximumCapabilityOfferBytes = 128
// END WIRE REGISTRY

public enum CapabilityNegotiationError: String, Codable, LocalizedError {
    case unexpected, duplicate, oversized, truncated

    public var errorDescription: String? {
        switch self {
        case .unexpected: "当前连接未协商扩展能力"
        case .duplicate: "重复的扩展能力消息"
        case .oversized: "扩展能力消息过大"
        case .truncated: "扩展能力消息被截断"
        }
    }
}

public struct SessionCapabilities: Sendable {
    private enum Role: Sendable { case unavailable, viewer, host }

    private let role: Role
    private let local: Set<SessionCapability>
    private var agreement: Set<SessionCapability>?

    private init(role: Role, local: Set<SessionCapability>) {
        self.role = role
        self.local = local
    }

    public static func host(advertised: Bool = true, local: Set<SessionCapability> = []) -> Self {
        Self(role: advertised ? .host : .unavailable, local: local)
    }

    public static func viewer(hostAdvertised: Bool, local: Set<SessionCapability> = []) -> Self {
        Self(role: hostAdvertised ? .viewer : .unavailable, local: local)
    }

    var isHost: Bool { role == .host }
    var isViewer: Bool { role == .viewer }

    public var negotiated: Set<SessionCapability> { agreement ?? [] }

    public func initialOffer() -> Message? {
        role == .viewer ? offer() : nil
    }

    private func offer() -> Message {
        var payload = Data()
        for number in local.map(\.rawValue).sorted() { payload.put(number) }
        return Message(.capabilityOffer, payload)
    }

    @discardableResult
    public mutating func receive(_ payload: Data) throws -> Message? {
        guard role != .unavailable else { throw CapabilityNegotiationError.unexpected }
        guard agreement == nil else { throw CapabilityNegotiationError.duplicate }
        guard payload.count <= maximumCapabilityOfferBytes else { throw CapabilityNegotiationError.oversized }
        guard payload.count.isMultiple(of: 2) else { throw CapabilityNegotiationError.truncated }
        var reader = ByteReader(payload)
        var intersection: Set<SessionCapability> = []
        while reader.remaining > 0 {
            if let capability = SessionCapability(rawValue: try reader.take()), local.contains(capability) {
                intersection.insert(capability)
            }
        }
        agreement = intersection
        return role == .host ? offer() : nil
    }

    public func permits(_ capability: SessionCapability, hostAllows: Bool, viewerAllows: Bool) -> Bool {
        hostAllows && viewerAllows && negotiated.contains(capability)
    }
}
