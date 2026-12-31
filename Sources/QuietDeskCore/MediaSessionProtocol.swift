import Foundation

public enum MappedTransferState: String, Codable, Sendable {
    case transferring, waitingForVideoCredit
}

public struct MediaControl: Codable, Sendable {
    public enum Operation: String, Codable, Sendable {
        case request, offer, bind, bound, prepare, ready, decodedReady, commit, committed, abort, recover, stats, peerCandidates
    }
    public let operation: Operation
    public let sessionID: UUID?
    public let token: Data?
    public let datagramKey: Data?
    public let role: MediaChannelRole?
    public let transactionID: UUID?
    public let transportEpoch: UInt32?
    public let codecEpoch: UInt32?
    public let path: String?
    public let mediaFailure: Bool?
    public let encodeMilliseconds: Double?
    public let relayRouting: Bool?
    // Advertised by the viewer in its request. Older viewers accept three outstanding frames.
    public let receiveFrameWindow: Int?
    public let markedRepairs: Bool?
    // With marked repairs, original packet sequences are monotonic send times in microseconds.
    public let timedFragmentsV1: Bool?
    // Host stats only: how far recent frame delivery (send to reassembly) exceeds its recent minimum.
    public let deliveryMilliseconds: Double?
    // Host stats only: true when encodeMilliseconds is a zero placeholder carrying delivery stats for an idle encode window.
    public let encodeIdle: Bool?
    public let mappedTransfer: MappedTransferState?
    // Negotiated over request/offer to allow authenticated DTLS datagrams for cursor positions and sequenced pointer moves.
    public let datagramInteractive: Bool?
    // Negotiated over request/offer so both peers scale frame credits dynamically with FPS and measured RTT (up to 24).
    public let dynamicFrameWindow: Bool?
    public let decodeWindowV1: Bool?
    // Negotiated over request/offer so UDP video streams can protect multi-fragment P-frames with single-packet XOR parity FEC.
    public let parityFEC: Bool?
    // Negotiated over request/offer so UDP video streams can protect large P-frames and IDR keyframes with multi-shard Cauchy Reed-Solomon block FEC.
    public let blockFEC: Bool?
    public let interleavedFECV1: Bool?
    // Negotiated over request/offer to allow authenticated DTLS datagrams for low-latency Opus remote audio packets.
    public let datagramAudio: Bool?
    // Advertised by the viewer in its request: the most fragments a frame may have for the viewer to accept
    // block FEC shards for it. Older viewers accept 256 and reject shards of larger frames.
    public let fecFragmentLimit: Int?
    // Negotiated over request/offer: a recovery that keeps the video path may skip the ready round trip
    // and commit when the viewer decoded its keyframe.
    public let fastRecovery: Bool?
    public let referenceRefreshV1: Bool?
    /// DTLS-exported records can cross the local relay bridge in memory.
    public let relayMediaV1: Bool?
    /// Both sides can echo a full media-sized challenge in addition to the legacy size.
    public let mediaProbeV1: Bool?
    /// Both endpoints must opt into predictive NV12 screen updates.
    public let scrollPatchV1: Bool?
    // Prepare only, after fastRecovery was negotiated: this transaction uses that shorter exchange.
    public let fast: Bool?
    /// Optional viewer observation on prepare only. Never a policy input.
    public let switchCause: Int?
    // Exchanged on the desktop control connection after both peers advertise the capability.
    public let peerAssistV1: Bool?
    // Negotiated over request/offer: keys, clicks and scrolls carry `reliableSequence` and may use acknowledged datagrams.
    public let reliableInputV1: Bool?
    /// The host requires interactive datagrams to name the committed canvas.
    public let streamInputV1: Bool?
    public let peerDatagramID: Data?
    public let peerCandidates: [RelayCandidate]?

    public init(_ operation: Operation, sessionID: UUID? = nil, token: Data? = nil,
                datagramKey: Data? = nil, role: MediaChannelRole? = nil, transactionID: UUID? = nil,
                transportEpoch: UInt32? = nil, codecEpoch: UInt32? = nil, path: String? = nil,
                mediaFailure: Bool? = nil, encodeMilliseconds: Double? = nil, relayRouting: Bool? = nil,
                deliveryMilliseconds: Double? = nil, receiveFrameWindow: Int? = nil, markedRepairs: Bool? = nil,
                encodeIdle: Bool? = nil, datagramInteractive: Bool? = nil, dynamicFrameWindow: Bool? = nil, decodeWindowV1: Bool? = nil,
                parityFEC: Bool? = nil, blockFEC: Bool? = nil, datagramAudio: Bool? = nil, mappedTransfer: MappedTransferState? = nil,
                fecFragmentLimit: Int? = nil, fastRecovery: Bool? = nil, scrollPatchV1: Bool? = nil, fast: Bool? = nil,
                peerAssistV1: Bool? = nil, peerDatagramID: Data? = nil, peerCandidates: [RelayCandidate]? = nil,
                reliableInputV1: Bool? = nil, streamInputV1: Bool? = nil, timedFragmentsV1: Bool? = nil, interleavedFECV1: Bool? = nil,
                referenceRefreshV1: Bool? = nil, relayMediaV1: Bool? = nil, mediaProbeV1: Bool? = nil, switchCause: Int? = nil) {
        self.operation = operation; self.sessionID = sessionID; self.token = token
        self.datagramKey = datagramKey; self.role = role; self.transactionID = transactionID
        self.transportEpoch = transportEpoch; self.codecEpoch = codecEpoch; self.path = path
        self.mediaFailure = mediaFailure; self.encodeMilliseconds = encodeMilliseconds
        self.relayRouting = relayRouting; self.deliveryMilliseconds = deliveryMilliseconds
        self.receiveFrameWindow = receiveFrameWindow
        self.markedRepairs = markedRepairs
        self.timedFragmentsV1 = timedFragmentsV1
        self.encodeIdle = encodeIdle
        self.mappedTransfer = mappedTransfer
        self.datagramInteractive = datagramInteractive
        self.dynamicFrameWindow = dynamicFrameWindow
        self.decodeWindowV1 = decodeWindowV1
        self.parityFEC = parityFEC
        self.blockFEC = blockFEC
        self.interleavedFECV1 = interleavedFECV1
        self.datagramAudio = datagramAudio
        self.fecFragmentLimit = fecFragmentLimit
        self.fastRecovery = fastRecovery
        self.referenceRefreshV1 = referenceRefreshV1
        self.relayMediaV1 = relayMediaV1
        self.mediaProbeV1 = mediaProbeV1
        self.scrollPatchV1 = scrollPatchV1
        self.switchCause = switchCause
        self.fast = fast
        self.peerAssistV1 = peerAssistV1
        self.peerDatagramID = peerDatagramID
        self.peerCandidates = peerCandidates
        self.reliableInputV1 = reliableInputV1
        self.streamInputV1 = streamInputV1
    }

    public func validate() throws {
        guard token == nil || token?.count == 32, datagramKey == nil || datagramKey?.count == 32,
              path == nil || ["udp", "tcp", "shared"].contains(path!),
              mediaFailure == nil || operation == .abort || operation == .recover,
              relayRouting == nil || operation == .request || operation == .offer,
              receiveFrameWindow.map({ operation == .request && $0 > 0 }) ?? true,
              markedRepairs == nil || operation == .request,
              timedFragmentsV1 == nil || (operation == .request && markedRepairs == true) || operation == .offer,
              datagramInteractive == nil || operation == .request || operation == .offer,
              dynamicFrameWindow == nil || operation == .request || operation == .offer,
              decodeWindowV1 == nil || (operation == .request && dynamicFrameWindow == true),
              parityFEC == nil || operation == .request || operation == .offer,
              blockFEC == nil || operation == .request || operation == .offer,
              interleavedFECV1 == nil || blockFEC == true,
              datagramAudio == nil || operation == .request || operation == .offer,
              fecFragmentLimit.map({ operation == .request && $0 > 0 }) ?? true,
              fastRecovery == nil || operation == .request || operation == .offer,
              relayMediaV1 == nil || operation == .request || operation == .offer,
              mediaProbeV1 == nil || operation == .request || operation == .offer,
              referenceRefreshV1 == nil || operation == .request || operation == .offer,
              scrollPatchV1 == nil || operation == .request || operation == .offer,
              fast == nil || operation == .prepare,
              switchCause.map({ operation == .prepare && (1...255).contains($0) }) ?? true,
              peerAssistV1 == nil || operation == .request || operation == .offer,
              reliableInputV1 == nil || operation == .request || operation == .offer,
              streamInputV1 == nil || operation == .request || operation == .offer,
              streamInputV1 != true || (reliableInputV1 == true && datagramInteractive == true),
              peerDatagramID == nil || operation == .peerCandidates,
              peerCandidates == nil || operation == .peerCandidates,
              encodeMilliseconds == nil || operation == .stats,
              encodeIdle == nil || operation == .stats,
              mappedTransfer == nil || operation == .stats,
              deliveryMilliseconds.map({ operation == .stats && $0.isFinite && (0...60_000).contains($0) }) ?? true else {
            throw DeskError.invalid("媒体协商参数无效")
        }
        switch operation {
        case .request:
            guard sessionID == nil, token == nil, datagramKey == nil, role == nil,
                  transactionID == nil, transportEpoch == nil, codecEpoch == nil, path == nil else {
                throw DeskError.invalid("媒体能力请求无效")
            }
        case .offer:
            guard sessionID != nil, token != nil, datagramKey != nil else {
                throw DeskError.invalid("媒体会话凭据缺失")
            }
        case .bind, .bound:
            guard sessionID != nil, let role, role.isMediaAuxiliary, token != nil else {
                throw DeskError.invalid("媒体通道绑定无效")
            }
        case .prepare, .ready, .decodedReady, .commit, .committed, .abort:
            guard sessionID != nil, transactionID != nil, transportEpoch != nil, codecEpoch != nil, path != nil else {
                throw DeskError.invalid("媒体切换事务无效")
            }
        case .recover:
            guard sessionID != nil, transportEpoch != nil, codecEpoch != nil else {
                throw DeskError.invalid("媒体恢复请求无效")
            }
        case .stats:
            guard sessionID != nil, let encodeMilliseconds, encodeMilliseconds.isFinite,
                  (0...10_000).contains(encodeMilliseconds), token == nil, datagramKey == nil,
                  role == nil, transactionID == nil, transportEpoch == nil, codecEpoch == nil, path == nil else {
                throw DeskError.invalid("媒体计算观测无效")
            }
        case .peerCandidates:
            guard sessionID != nil, peerDatagramID?.count == 16, let peerCandidates,
                  peerCandidates.count <= RelayCandidate.maximumPeer,
                  peerCandidates.allSatisfy({ $0.kind == .host && $0.wireValid }),
                  token == nil, datagramKey == nil, role == nil, transactionID == nil,
                  transportEpoch == nil, codecEpoch == nil, path == nil else {
                throw DeskError.invalid("媒体打洞候选无效")
            }
        }
    }

    public func message() throws -> Message { try validate(); return try Wire.json(.mediaControl, self) }
    public static func read(_ payload: Data) throws -> Self {
        let value = try Wire.readJSON(Self.self, payload)
        try value.validate()
        return value
    }
}

// This state is independent of diagnostics: disabling logging must not disable expiry or replay checks.
public struct MediaBindingGrant {
    public let sessionID: UUID
    public let token: Data
    public let expiresAt: TimeInterval
    private var bound: Set<MediaChannelRole> = []

    public init(sessionID: UUID, token: Data, now: TimeInterval, lifetime: TimeInterval = 15) throws {
        guard token.count == 32, now.isFinite, now >= 0, lifetime.isFinite, lifetime > 0, (now + lifetime).isFinite else {
            throw DeskError.invalid("媒体绑定凭据无效")
        }
        self.sessionID = sessionID; self.token = token; expiresAt = now + lifetime
    }

    public mutating func consume(_ request: MediaControl, now: TimeInterval) -> Bool {
        guard now.isFinite, now >= 0, now <= expiresAt, request.operation == .bind,
              request.sessionID == sessionID, let candidate = request.token, candidate.count == token.count,
              let role = request.role, role.isMediaAuxiliary, !bound.contains(role) else { return false }
        var difference: UInt8 = 0
        for (left, right) in zip(candidate, token) { difference |= left ^ right }
        guard difference == 0 else { return false }
        bound.insert(role)
        return true
    }
}
