import CryptoKit
import Foundation
import Network
import Security

public enum MediaTrafficChannel: Sendable {
    case controlTCP, videoTCP, bulkTCP, mediaUDP
}

// A child meter can outlive its Peer while Network.framework finishes submitted data.
private final class MediaTrafficRelay: @unchecked Sendable {
    private let lock = NSLock()
    private let parent: TrafficMeter
    private let onTraffic: (TrafficTotals) -> Void
    private var previous = TrafficTotals()

    init(parent: TrafficMeter, onTraffic: @escaping (TrafficTotals) -> Void) {
        self.parent = parent
        self.onTraffic = onTraffic
    }

    func receive(_ snapshot: TrafficSnapshot) {
        let delta = lock.withLock { () -> TrafficTotals in
            let sent = max(previous.sentBytes, snapshot.totals.sentBytes)
            let received = max(previous.receivedBytes, snapshot.totals.receivedBytes)
            let delta = TrafficTotals(sentBytes: sent - previous.sentBytes, receivedBytes: received - previous.receivedBytes)
            previous = TrafficTotals(sentBytes: sent, receivedBytes: received)
            return delta
        }
        guard delta.sentBytes > 0 || delta.receivedBytes > 0 else { return }
        parent.record(sentBytes: delta.sentBytes, receivedBytes: delta.receivedBytes)
        onTraffic(delta)
    }
}

package struct MediaDatagramChallenges {
    package static let standardBytes = 1_024
    package static let mediaBytes = MediaFragment.maximumDatagramBytes + 1
    private static let lifetime: TimeInterval = 1
    private static let maximumOutstanding = 20
    private var outstanding: [(nonce: Data, sentAt: TimeInterval, bytes: Int)] = []
    private var lastBytes = 0

    package init() {}

    // A few lost challenges or echoes can exhaust the entire liveness
    // window. Retry sooner on an established path, only while a pong is
    // overdue. Verification, nonce expiry and the fallback deadline stay fixed.
    package static func keepaliveInterval(activeUDP: Bool, pongAge: TimeInterval, roundTrip: TimeInterval) -> TimeInterval {
        guard activeUDP, pongAge >= min(0.6, max(0.36, roundTrip * 2)), pongAge < lifetime else { return 0.2 }
        return 0.075
    }

    package func nextBytes(testMedia: Bool) -> Int {
        testMedia && lastBytes == Self.standardBytes ? Self.mediaBytes : Self.standardBytes
    }

    package mutating func sent(_ nonce: Data, at now: TimeInterval, bytes: Int = 1_024) {
        outstanding.removeAll { now - $0.sentAt >= Self.lifetime }
        if outstanding.count == Self.maximumOutstanding { outstanding.removeFirst() }
        lastBytes = bytes
        outstanding.append((nonce, now, bytes))
    }

    package mutating func answer(_ nonce: Data, at now: TimeInterval, bytes: Int = 1_024) -> (sentAt: TimeInterval, roundTrip: TimeInterval)? {
        guard let index = outstanding.firstIndex(where: { $0.bytes == bytes && $0.nonce == nonce }) else { return nil }
        let sentAt = outstanding.remove(at: index).sentAt
        let roundTrip = now - sentAt
        guard roundTrip >= 0, roundTrip < Self.lifetime else { return nil }
        return (sentAt, roundTrip)
    }

    package mutating func clear() {
        lastBytes = 0
        outstanding.removeAll(keepingCapacity: true)
    }
}

// A 1.25x burst plus DTLS overhead can outrun a metered link even
// while the encoder is meeting its target. Use only locally timed,
// authenticated challenges, independent of decode and repair delays.
package struct LowRateUDPPacing {
    private var lastVideoAt = -TimeInterval.infinity
    private var lastProbeAt = -TimeInterval.infinity
    private var minimumRTT = TimeInterval.infinity
    private var limitedUntil = -TimeInterval.infinity
    private var drainUntil: TimeInterval = 0

    package init() {}

    package mutating func sentVideo(at now: TimeInterval) {
        lastVideoAt = now
    }

    package mutating func observePong(sentAt: TimeInterval, at now: TimeInterval) {
        let rtt = now - sentAt
        guard sentAt > lastProbeAt, rtt >= 0, rtt < 1 else { return }
        // Relearn the path on idle samples. A consistently high RTT on
        // an otherwise empty path must not permanently cap the sender.
        if now - lastVideoAt > 1 || sentAt - lastProbeAt > 2 {
            minimumRTT = rtt
            limitedUntil = -.infinity
            drainUntil = 0
        }
        lastProbeAt = sentAt
        minimumRTT = min(minimumRTT, rtt)
        let excess = rtt - minimumRTT
        guard now - lastVideoAt <= 0.65, excess > 0.035 else { return }
        limitedUntil = now + 3
        if excess > 0.120 { drainUntil = now + 0.45 }
    }

    package func ceiling(megabits: Int, at now: TimeInterval) -> Double? {
        // A step back to 1.25x can fill the entire downstream queue
        // before the next pong. Probe the spare capacity over three seconds.
        guard (1...2).contains(megabits), now < limitedUntil + 3 else { return nil }
        let fraction = now < drainUntil ? 0.70 : 0.80 + max(0, now - limitedUntil) * 0.15
        return Double(megabits) * 125_000 * fraction
    }
}

// One queue owns negotiation, transport selection, frame credit and cutover transactions.
public final class MediaSession: @unchecked Sendable {
    public struct DatagramEndpoint: Sendable {
        public let host: String
        public let port: UInt16
        // Called on the media queue when this route's current datagram lease is retired.
        public let retire: (@Sendable () -> Void)?
        public init(host: String, port: UInt16, retire: (@Sendable () -> Void)? = nil) {
            self.host = host; self.port = port; self.retire = retire
        }
    }
    public static let maximumTCPAudioFallbackPendingBytes = 512 * 1024
    public var diagnostics: PerformanceDiagnostics?
    public var onVideo: ((MediaFrame, @escaping (Bool) -> Void) -> Void)?
    /// Successful decodes in reference order, with the original delivery time
    /// for recording consent and sample timing. Display need not wait for this.
    public var onVideoConfirmed: ((MediaFrame, TimeInterval) -> Void)?
    public var onCommitStream: ((MediaStreamID, VideoPacket) -> Void)?
    public var onReceiveFrameWindow: ((Int?) -> Void)?
    public var onPrepareRecovery: ((@escaping (Bool) -> Void) -> Void)?
    public var onPrepareStream: ((MediaStreamID, @escaping (Bool) -> Void) -> Void)?
    /// The host has accepted this exact preparation result for the current transaction.
    public var onHostStreamPrepared: ((MediaStreamID) -> Void)?
    public var onProduceRecoveryFrame: (() -> Void)?
    public var onResumeFrames: (() -> Void)?
    /// Set before start. Only a viewer with a patch-aware renderer advertises
    /// support. Only a host with a registered capture callback may confirm it.
    public var acceptsScrollPatches = false
    public var onScrollPatchesNegotiated: (() -> Void)?
    public var acceptsReferenceRefresh = false
    public var onReferencesNegotiated: (() -> Void)?
    public var onDecodedReference: ((UInt32) -> Void)?
    /// Returns the exact capture sequence submitted for refresh, or nil for normal IDR recovery.
    public var onRefreshReference: ((@escaping (UInt32?) -> Void) -> Void)?
    public var onAcknowledged: ((UInt32) -> Void)?
    public var onState: ((String) -> Void)?
    // Viewer only, on the media queue: a new transaction moves video to another path (labels match onState).
    public var onPathSwitch: ((String, MediaSwitchCause) -> Void)?
    /// Host and viewer. Includes aborted attempts, same-path recoveries and probe outcomes.
    public var onPathDiagnostic: ((MediaPathDiagnostic) -> Void)?
    /// Viewer only, set before start. A bridge can still be waiting for an authenticated
    /// UDP mapping when the host offers video. Let TCP start without spending the UDP probe.
    public var initialDatagramPathReady: (@Sendable () -> Bool)?
    public var onBytes: ((Int) -> Void)?
    /// Application payload in (channel, sent, received) order, on the transport delivering it.
    /// Use the control Peer to observe its own TCP traffic.
    public var onChannelTraffic: ((MediaTrafficChannel, UInt64, UInt64) -> Void)?
    /// The same UDP payload with the installed socket's route, in (relayed, sent, received) order.
    /// A relay bridge counts its opaque DTLS payload on a different boundary.
    public var onDatagramChannelTraffic: ((Bool, UInt64, UInt64) -> Void)?
    public var onFrameSent: (() -> Void)?
    public var onReliableData: ((Message) -> Void)?
    public var onCursorPosition: ((CursorPosition) -> Void)?
    public var onInteractiveInput: ((RemoteInput) -> Void)?
    /// Host: sequenced inputs, once each and in order. Setting it lets the host negotiate reliableInputV1.
    public var onReliableInput: ((RemoteInput) -> Void)?
    /// Host: shared with the control connection's input handler. Set before `start`.
    public var reliableInputReceiver = ReliableInputReceiver()
    /// Viewer: whether keys, clicks and scrolls currently leave on the datagram path.
    public var onReliableInputPath: ((Bool) -> Void)?
    public var onAudioPacket: ((RemoteAudioPacket) -> Void)?
    public var onReduceLoad: ((MediaBottleneck) -> Void)?
    public var onSample: ((MediaPathSample) -> Void)?
    /// Host-side frame delivery delay above the recent minimum, excluding keyframes and planned pacing.
    public var onVideoDeliveryDelay: ((Double) -> Void)?
    /// Host only, on the media queue. Temporarily limits the encoder while earlier video is queued.
    public var onVideoSendBacklog: ((Bool) -> Void)?
    public var hasRecentMappedPayload: (() -> Bool)?
    // Actual video route classification, delivered before its sample or direct reduction callback.
    public var onLocalNetwork: ((Bool) -> Void)?
    public var prepareAlternateDatagramPath: ((@escaping (DatagramEndpoint?) -> Void) -> Void)?
    public var onDatagramPathRetired: (() -> Void)?
    // Resolve the host lease at admission, before DTLS authentication can outlive that lease.
    /// The app can expose the host media socket on a private overlay for its bound lifetime.
    public var beforeHostDatagramBind: ((@escaping () -> Void) -> Void)?
    public var onHostDatagramReadiness: ((NWListener, Bool) -> Void)?
    public var retireHostDatagramListener: ((NWListener) -> Void)?
    public var hostDatagramBinding: ((NWEndpoint) -> ((Data) -> Void)?)?
    public var onReliablePathFailure: (() -> Void)?
    /// Both sides, once per verified relayed DTLS connection when negotiated.
    public var onRelayMediaLink: ((RelayMediaLink) -> Void)?
    // Viewer only, once per relayed DTLS flow after it passed the session-key handshake and a
    // challenge in both directions. The secret lets the relay bridges authenticate a direct path.
    public var onRelayedDatagramAuthenticated: ((NWEndpoint, Data) -> Void)?
    // Once per authenticated relay flow, before enabling its peer path.
    public var onPeerAssistCapability: ((NWEndpoint, Bool) -> Void)?
    public var onPeerAssistCandidates: ((Data, [RelayCandidate]) -> Void)?
    // Viewer only, on the media queue, once per sample window: the share of UDP video fragments that
    // missed the reorder window over about five seconds. Nil while video is not being received over
    // UDP (committed or on trial) or too few fragments arrived. Display and diagnostics only; path and quality policy do not use it.
    public var onDatagramLoss: ((Double?) -> Void)?
    // Viewer report observations are ordered on the media queue. An outgoing receiver settles its
    // fragments before the new receiver's trial or preparation event is published.
    public var onDiagnosticVideoPath: ((DiagnosticVideoPath) -> Void)?
    public var onDiagnosticUDPRoundTrip: ((Double) -> Void)?
    @_spi(MediaChecks) public var onAuthenticatedUDPPong: ((TimeInterval) -> Void)?
    @_spi(MediaChecks) public var onMediaSchedulingGap: ((TimeInterval) -> Void)?
    public var onDiagnosticUDPLoss: ((_ settled: Int, _ lost: Int) -> Void)?

    public static func peerAssistSecret(datagramKey: Data, sessionID: UUID) -> Data {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: datagramKey), salt: Data(sessionID.uuidString.utf8),
                               info: Data("QuietDesk relay peer path v1".utf8), outputByteCount: 32).withUnsafeBytes { Data($0) }
    }

    private enum Side { case host, viewer }
    public enum Path: String, Sendable { case udp, tcp, shared }
    public enum VideoRoute: Sendable { case direct, peer, relay }
    public enum DiagnosticVideoPath: Equatable, Sendable {
        case preparing
        case trialUDP(relayed: Bool)
        case committed(Path, relayedUDP: Bool)

        /// Peer assist only bypasses the node on the bridge's datagrams. A
        /// healthy UDP keepalive says nothing about a TCP video stream.
        public func videoRoute(relayControl: Bool, directPeer: Bool) -> VideoRoute {
            switch self {
            case .trialUDP(let relayed), .committed(.udp, let relayed):
                guard relayed else { return .direct }
                return directPeer ? .peer : .relay
            case .preparing, .committed(.tcp, _), .committed(.shared, _):
                return relayControl ? .relay : .direct
            }
        }
    }
    private enum Stage { case preparing, ready, producing, decoded, committed }
    private struct Transaction {
        let id: UUID
        let stream: MediaStreamID
        let path: Path
        let started: TimeInterval
        var stage: Stage = .preparing
        var cause: MediaSwitchCause?
        var packet: VideoPacket?
        var diagnostic: PerformanceDiagnostics.Token?
        var frameSubmitted = false
        var localNetwork = false
        var awaitingUDPVerification = false
        // A recovery on the path already in use: the host produces the keyframe without waiting for the
        // viewer's ready, and each side commits once the viewer decoded it.
        var fast = false
        // Viewer, fast only: the host's ready arrived, so every control message sent before it has too.
        var hostReady = false
        // Host, fast on UDP only: the keyframe waits for the pong of a ping sent after this transaction
        // began. That ping crossed the path behind everything the old stream had sent, so its answer shows
        // the path is up and its queue no longer holds the old stream's datagrams.
        var awaitingLiveness = false
        var livenessFrom: TimeInterval = 0
        // Viewer, fast only: when the datagram copy of the prepare last left, and how often.
        var requestSentAt: TimeInterval = 0
        var requestSends = 0
        // Viewer, fast only: the keyframe arrived before the host's ready. Control messages the host sent
        // while preparing this stream (its cursor binding) precede that ready, so decoding waits for it.
        var heldFrame: MediaFrame?
    }
    private static let fastRequestInterval: TimeInterval = 0.05
    private static let maximumFastRequests = 20
    private struct Datagram {
        let header: MediaFrameHeader
        let fragmentIndex: UInt16?
        var data: Data
        let repair: Bool
        // The last original fragment of its frame: once it left, the viewer's word about the frame is due.
        var completesOriginals = false
        var submittedPrefix = 0
    }
    private struct PathFingerprint: Equatable {
        let status: NWPath.Status
        let wifi: Bool
        let ethernet: Bool
        let cellular: Bool
        let loopback: Bool
        let other: Bool
        let ipv4: Bool
        let ipv6: Bool

        init(_ path: NWPath) {
            status = path.status; wifi = path.usesInterfaceType(.wifi)
            ethernet = path.usesInterfaceType(.wiredEthernet); cellular = path.usesInterfaceType(.cellular)
            loopback = path.usesInterfaceType(.loopback); other = path.usesInterfaceType(.other)
            ipv4 = path.supportsIPv4; ipv6 = path.supportsIPv6
        }
    }
    private let queue = DispatchQueue(label: "quietdesk.media-session", qos: .userInteractive)
    private let control: Peer
    private let key: PairingKey
    private let side: Side
    private let host: String?
    private let outboundProxy: OutboundProxy?
    private let port: UInt16
    private let udpEnabled: Bool
    private let relayRoutingEnabled: Bool
    private let initialDatagramRelayed: Bool
    private var relayRoutingNegotiated = false
    private var viewerAcceptsMarkedRepairs = false
    private var timedFragments = false
    private let sequenceOrigin = SessionClock.uptime
    private var lastOriginalStamp: UInt64 = 0
    private var datagramTrend = MediaDatagramTrend()
    private var datagramInteractiveNegotiated = false
    private var dynamicFrameWindowNegotiated = false
    private var decodeWindowEnabled = false
    private var decodeWindow = MediaDecodeWindow()
    private var parityFECNegotiated = false
    private var blockFECNegotiated = false
    private var interleavedFEC = false
    // Host only: the largest frame, in fragments, the viewer accepts block FEC shards for.
    private var fecFragmentLimit = BlockFECPlanner.legacyProtectedFrameFragments
    private var datagramAudioNegotiated = false
    private var fastRecoveryNegotiated = false
    private var scrollPatchesNegotiated = false
    private var referencesNegotiated = false
    private var relayMediaNegotiated = false
    private var mediaProbeNegotiated = false
    private static let referenceFlag: UInt8 = 0x80
    private var referenceAttempt: (id: UUID, sequence: UInt32?)?
    private var referenceDeadline: TimeInterval?
    private var referenceFrame: MediaFrameHeader?
    private var advertisedReceiveFrameWindow: Int?
    private var lastReportedReceiveWindow: Int?
    private var hasMeasuredRoundTrip = false
    private var lastHostNackAt: TimeInterval?
    private var recentNackEvents: [(at: TimeInterval, count: Int)] = []
    private let interactiveDatagramLock = NSLock()
    private var interactiveDatagramAvailable = false
    private static let repairedFragmentKind: UInt8 = 5
    private static let cursorPositionDatagramKind: UInt8 = 6
    private static let interactiveInputDatagramKind: UInt8 = 7
    private static let parityDatagramKind: UInt8 = 8
    private static let audioPacketDatagramKind: UInt8 = 9
    private static let blockFECDatagramKind: UInt8 = 10
    private static let recoveryRequestDatagramKind: UInt8 = 11
    private static let reliableInputDatagramKind: UInt8 = 12
    private static let reliableInputAcknowledgementDatagramKind: UInt8 = 13
    private static let interleavedFragmentKind: UInt8 = 14
    private var reliableInputNegotiated = false
    private var reliableInputEnabled = false // Guarded by interactiveDatagramLock.
    private var reliableInputSender = ReliableInputSender(maximumDatagramBytes: MediaFragment.maximumDatagramBytes)
    private var reportedReliableInputPath = false
    private var alternateRequested = false
    private var alternateProbePending = false
    private var alternateRetryDeferred = false
    private var alternateEndpoint: DatagramEndpoint?
    private var reliableDeliveryFailures = 0
    private var reliableFailureNotified = false
    private var hostAssist: ((Data) -> Void)?
    private var udpRelayed = false
    private var udpDirectPeer = false
    private var udpDirectLocalLAN = false
    private var settings: StreamSettings
    private var stopped = false
    private var started = false
    private var paused = false
    private var configurationSuspended = false
    private var recoveryHold = false
    private let ingressLock = NSLock()
    private var ingressBytes = 0
    private var ingressMessages = 0
    private var negotiated = false
    private var peerAssistV1Negotiated = false
    private var sessionID: UUID?
    private var datagramKey: Data?
    private var grant: MediaBindingGrant?
    private var bindingToken: Data?
    private var offerSent = false
    private var udpAvailable = false
    private var waitingForDatagramPath = false
    private var udpListener: NWListener?
    private var udpPeer: BoundedDatagramPeer?
    private weak var assistAnnouncedPeer: BoundedDatagramPeer?
    private var pendingDatagramPeers: [ObjectIdentifier: BoundedDatagramPeer] = [:]
    private var udpVerified = false
    private var receivedChallenge = false
    private var challenges = MediaDatagramChallenges()
    private var lastPingAt: TimeInterval = 0
    private var lastPongAt: TimeInterval = 0
    private var livenessResumedAt: TimeInterval = 0
    private var schedulingClock = MediaSchedulingClock()
    private var mediaTime: TimeInterval { schedulingClock.now }
    private var udpRecoveryStartedAt: TimeInterval?
    private var interruptedRecovery: UDPRecoveryWindow?
    private var pendingReliableSwitch: MediaSwitchCause?
    private var roundTrip: TimeInterval = 0.01
    // Higher RTT observed from unrepaired UDP reassembly feedback before the next challenge answers.
    private var observedDeliveryRoundTrip: (seconds: TimeInterval, sentAt: TimeInterval, observedAt: TimeInterval)?
    // Send time of the newest answered challenge.
    private var lastAnsweredChallengeAt: TimeInterval = 0
    private var controlRoundTrip: (milliseconds: Double, at: TimeInterval)?
    private var reportedLocalNetwork: Bool?
    private var videoPeer: Peer?
    private var bulkPeer: Peer?
    private var videoBound = false
    private var retriedVideoBinding = false
    private var bulkBound = false
    private var pendingAuxiliary: [ObjectIdentifier: Peer] = [:]
    private var timer: DispatchSourceTimer?
    private var pathMonitor: NWPathMonitor?
    private var pathFingerprint: PathFingerprint?
    private var policy: MediaPathPolicy
    private var active: (stream: MediaStreamID, path: Path, localNetwork: Bool)?
    private var transaction: Transaction?
    private var receiver: MediaFrameReassembler?
    private var lossWindow = MediaLossWindow()
    private var cache: MediaRetransmissionCache?
    private var nextFrameID: UInt64 = 1
    private var transportEpoch: UInt32 = 0
    private var codecEpoch: UInt32 = 0
    private static let initialVideoTimeout: TimeInterval = 1.5
    private var fallbackAt: TimeInterval = 0
    private var relayHandshakeDeadline: TimeInterval = .infinity
    private var retryAt: TimeInterval = 0
    private var retryPath: Path?
    private var requestedRecoveryAt: TimeInterval = 0
    private var interruptedStream: MediaStreamID?
    private var pendingDatagrams: [Datagram] = []
    private var datagramOffset = 0
    private var pendingDatagramBytes = 0
    private var pacingWindowLimited = false
    private var lowRatePacing = LowRateUDPPacing()
    private var pacingCredit: Double = 0
    private var pacingUpdatedAt: TimeInterval = 0
    private var retryRelayKeyframeAtTargetRate = false
    private var pacingScheduled = false
    private var pacingTimer: DispatchSourceTimer?
    private var pacingGeneration: UInt64 = 0
    private var pollScheduled = false
    private var pollDueAt: TimeInterval = .infinity
    private var pollTimer: DispatchSourceTimer?
    private var decoding: Set<MediaFrameHeader> = []
    private var reassembledLocally: Set<MediaFrameHeader> = []
    private var reassembledAtPeer: Set<MediaFrameHeader> = []
    private var pendingReliableDecodeReceipt: MediaFeedback?
    private var lastReliableDecodeReceipt: MediaFrameHeader?
    private var nextReliableDecodeReceiptAt: TimeInterval = 0
    private var reliableDecodeReceiptInFlight = false
    private var originalSubmittedCounts: [MediaFrameHeader: Int] = [:]
    private var sampleStartedAt = SessionClock.now
    private var samplePackets = 0
    private var sampleFrames = 0
    private var sampleWaitMilliseconds: Double = 0
    private var sampleBytes = 0
    private var sampleSettledFragments = 0
    private var sampleLostFragments = 0
    private var sampleDeliveryMilliseconds: Double?
    private var sampleMappedTransfer: MappedTransferState?
    private var waitingCreditStream: MediaStreamID?
    private var videoBacklogSince: TimeInterval?
    private var videoBacklogDrainedAt: TimeInterval?
    private var videoBacklogLimited = false
    private var udpJitter = MediaJitterEstimator()
    private var deliveryEstimator = MediaDeliveryEstimator()
    private var deliveryPath: Path?
    // Hand-off time, media clock, pacing and prior backlog, so feedback measures path RTT without queueing.
    private var deliverySentAt: [MediaFrameHeader: (at: TimeInterval, mediaAt: TimeInterval, paced: TimeInterval, queued: TimeInterval)] = [:]
    private var sampleEncode = MediaComputeTiming()
    private var sampleDecode = MediaComputeTiming()
    private var sampleDirectReduction = false
    private var lastVideoAt: TimeInterval = 0
    private var lastDecodedAt: TimeInterval?
    private var progress = MediaProgress()

    public static func host(control: Peer, key: PairingKey, port: UInt16, settings: StreamSettings,
                            relayRouting: Bool = false, udpEnabled: Bool = true, applicationOnly: Bool = false,
                            hostAllowsSensitiveTraffic: (@Sendable () -> Bool)? = nil) throws -> MediaSession {
        try MediaSession(control: control, key: key, side: .host, host: nil, port: port, settings: settings,
                         udpEnabled: udpEnabled, relayRouting: relayRouting, relayedDatagram: false,
                         applicationOnly: applicationOnly, hostAllowsSensitiveTraffic: hostAllowsSensitiveTraffic)
    }

    public static func viewer(control: Peer, key: PairingKey, host: String, port: UInt16,
                              settings: StreamSettings, udpEnabled: Bool = true, relayRouting: Bool = false,
                              relayedDatagram: Bool = false, outboundProxy: OutboundProxy? = nil) throws -> MediaSession {
        guard !host.isEmpty else { throw DeskError.invalid("媒体目标地址为空") }
        return try MediaSession(control: control, key: key, side: .viewer, host: host, port: port,
                                settings: settings, udpEnabled: udpEnabled && outboundProxy == nil, relayRouting: relayRouting,
                                relayedDatagram: relayedDatagram, outboundProxy: outboundProxy)
    }

    private init(control: Peer, key: PairingKey, side: Side, host: String?, port: UInt16,
                 settings: StreamSettings, udpEnabled: Bool, relayRouting: Bool, relayedDatagram: Bool,
                 outboundProxy: OutboundProxy? = nil, applicationOnly: Bool = false,
                 hostAllowsSensitiveTraffic: (@Sendable () -> Bool)? = nil) throws {
        try settings.validateControlValues()
        guard port > 0 else { throw DeskError.invalid("媒体端口无效") }
        self.control = control; self.key = key; self.side = side; self.host = host
        self.outboundProxy = outboundProxy
        self.applicationOnly = applicationOnly
        awaitingApplication = applicationOnly
        self.hostAllowsSensitiveTraffic = hostAllowsSensitiveTraffic
        self.port = port; self.settings = settings; self.udpEnabled = udpEnabled
        relayRoutingEnabled = relayRouting
        initialDatagramRelayed = relayedDatagram
        policy = MediaPathPolicy(capable: udpEnabled, now: SessionClock.uptime, initialProbeTimeout: relayedDatagram ? 5 : 1.5)
    }

    public func start() {
        queue.async { [weak self] in
            guard let self, !self.started, !self.stopped else { return }
            self.started = true
            self.schedulingClock = MediaSchedulingClock()
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { [weak self] path in
                guard let self, !self.stopped else { return }
                let fingerprint = PathFingerprint(path)
                if let previous = self.pathFingerprint, previous != fingerprint { self.networkPathChanged() }
                self.pathFingerprint = fingerprint
            }
            self.pathMonitor = monitor; monitor.start(queue: self.queue)
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + .milliseconds(10), repeating: .milliseconds(10), leeway: .milliseconds(1))
            timer.setEventHandler { [weak self] in self?.tick() }
            self.timer = timer; timer.resume()
            if self.side == .viewer {
                self.onDiagnosticVideoPath?(.preparing)
                self.sendControl(MediaControl(.request, relayRouting: self.relayRoutingEnabled ? true : nil,
                                              receiveFrameWindow: MediaBufferLimits.receiveFrameWindow, markedRepairs: true,
                                              datagramInteractive: true, dynamicFrameWindow: true, parityFEC: true,
                                              blockFEC: true, datagramAudio: true,
                                              fecFragmentLimit: BlockFECPlanner.maximumProtectedFrameFragments,
                                              fastRecovery: true,
                                              scrollPatchV1: self.acceptsScrollPatches ? true : nil,
                                              peerAssistV1: self.relayRoutingEnabled && self.udpEnabled ? true : nil,
                                              reliableInputV1: true, timedFragmentsV1: true, interleavedFECV1: true,
                                              referenceRefreshV1: self.acceptsReferenceRefresh ? true : nil,
                                              relayMediaV1: self.onRelayMediaLink != nil && self.udpEnabled ? true : nil,
                                              mediaProbeV1: self.initialDatagramRelayed && self.udpEnabled ? true : nil))
                self.onState?("正在优化传输")
            }
        }
    }

    // This method only classifies synchronously; all state changes stay on the media queue.
    public func receive(_ message: Message) -> Bool {
        guard [.mediaControl, .mediaFrame, .mediaFeedback].contains(message.kind) else { return false }
        guard message.payload.count <= Wire.maximumMessageBytes else { control.close("媒体消息过大"); return true }
        let cost = message.payload.count + 5
        let accepted = ingressLock.withLock { () -> Bool in
            guard ingressMessages < 256, cost <= 32 * 1024 * 1024 - ingressBytes else { return false }
            ingressBytes += cost; ingressMessages += 1
            return true
        }
        guard accepted else { control.close("媒体接收队列已满"); return true }
        queue.async { [weak self] in
            guard let self else { return }
            self.ingressLock.withLock { self.ingressBytes -= cost; self.ingressMessages -= 1 }
            self.receiveMessage(message, auxiliary: nil)
        }
        return true
    }

    // The viewer can spend minutes in the picker. Delay the initial stream transaction and
    // its keyframe deadline until the host has selected and started an application filter.
    private let applicationOnly: Bool
    private var awaitingApplication: Bool
    private var pendingApplicationRequest: MediaControl?

    public func applicationSelected() {
        queue.async { [weak self] in
            guard let self, !self.stopped, self.awaitingApplication else { return }
            self.awaitingApplication = false
            if let request = self.pendingApplicationRequest {
                self.pendingApplicationRequest = nil
                do { try self.receiveControl(request) }
                catch { self.control.close(error.localizedDescription, retryable: false) }
            }
        }
    }

    private let hostAllowsSensitiveTraffic: (@Sendable () -> Bool)?

    public func sendVideo(_ packet: VideoPacket) {
        queue.async { [weak self] in self?.sendFrame(packet) }
    }

    public func sendPeerAssistCandidates(datagramID: Data, candidates: [RelayCandidate]) {
        queue.async { [weak self] in
            guard let self, !self.stopped, self.peerAssistV1Negotiated, let sessionID = self.sessionID,
                  let message = try? MediaControl(.peerCandidates, sessionID: sessionID,
                                                  peerDatagramID: datagramID, peerCandidates: candidates).message() else { return }
            self.control.send(message)
        }
    }

    public func sendReliableData(_ message: Message) {
        queue.async { [weak self] in
            guard let self, !self.stopped else { return }
            guard self.hostAllowsSensitiveTraffic?() ?? true else { return }
            if Self.isBulk(message.kind), self.bulkBound, let peer = self.bulkPeer { peer.send(message) }
            else { self.control.send(message) }
        }
    }

    @discardableResult
    public func sendCursorPosition(_ position: CursorPosition) -> Bool {
        guard side == .host, interactiveDatagramLock.withLock({ interactiveDatagramAvailable }) else { return false }
        let encoded = position.encode()
        var packet = Data(capacity: 1 + encoded.count)
        packet.append(Self.cursorPositionDatagramKind)
        packet.append(encoded)
        queue.async { [weak self, packet] in
            guard let self, !self.stopped, self.hostAllowsSensitiveTraffic?() ?? true else { return }
            if !self.paused, !self.configurationSuspended, self.datagramInteractiveNegotiated,
               self.udpVerified, let peer = self.udpPeer, self.sendDatagram(packet, using: peer) {
                return
            }
            self.control.send(Message(.cursorPosition, encoded))
        }
        return true
    }

    @discardableResult
    public func sendInteractiveInput(_ input: RemoteInput) -> Bool {
        guard side == .viewer,
              input.kind == .move || input.kind == .drag,
              input.pointerSequence != nil,
              interactiveDatagramLock.withLock({ interactiveDatagramAvailable }),
              let encoded = try? JSONEncoder().encode(input),
              encoded.count + 1 <= MediaFragment.maximumDatagramBytes + 1 else {
            return false
        }
        var packet = Data(capacity: 1 + encoded.count)
        packet.append(Self.interactiveInputDatagramKind)
        packet.append(encoded)
        queue.async { [weak self, packet] in
            guard let self, !self.stopped else { return }
            if !self.paused, !self.configurationSuspended, self.datagramInteractiveNegotiated,
               self.udpVerified, let peer = self.udpPeer {
                _ = self.sendDatagram(packet, using: peer)
                return
            }
            self.control.send(Message(.input, encoded))
        }
        return true
    }

    /// Viewer: takes a key, click, scroll or gesture once reliableInputV1 is negotiated. False leaves it to the caller.
    @discardableResult
    public func sendReliableInput(_ input: RemoteInput) -> Bool {
        guard side == .viewer, input.kind != .switchInputSource,
              interactiveDatagramLock.withLock({ reliableInputEnabled }) else { return false }
        queue.async { [weak self] in
            guard let self, !self.stopped else { return }
            let now = SessionClock.now
            let recentLoss = self.sampleLostFragments > 0 || (self.lossWindow.fraction(at: now) ?? 0) > 0
            guard let outputs = try? self.reliableInputSender.send(input, now: now,
                                                                   datagramsAvailable: self.reliableInputDatagramsAvailable,
                                                                   recentLoss: recentLoss) else { return }
            self.perform(outputs)
        }
        return true
    }

    /// Viewer: sends a control message that must not overtake inputs still waiting on the datagram path.
    public func sendAfterReliableInput(_ message: Message) {
        queue.async { [weak self] in
            guard let self, !self.stopped else { return }
            self.perform(self.reliableInputSender.handOff())
            self.control.send(message)
        }
    }

    private var reliableInputDatagramsAvailable: Bool {
        reliableInputNegotiated && interactiveDatagramLock.withLock { interactiveDatagramAvailable }
    }

    private func perform(_ outputs: [ReliableInputSender.Output]) {
        for output in outputs {
            switch output {
            case .datagram(let body):
                guard let peer = udpPeer else { continue }
                var packet = Data(capacity: 1 + body.count)
                packet.append(Self.reliableInputDatagramKind); packet.append(body)
                _ = sendDatagram(packet, using: peer)
            case .control(let input): control.send(Message(.input, input))
            }
        }
        let path = reliableInputSender.usesDatagrams
        if path != reportedReliableInputPath { reportedReliableInputPath = path; onReliableInputPath?(path) }
    }

    @discardableResult
    public func sendAudioPacket(_ packet: RemoteAudioPacket) -> Bool {
        guard side == .host else { return false }
        let encoded = packet.encode()
        guard encoded.count + 1 <= MediaFragment.maximumDatagramBytes + 1 else { return false }
        var datagram = Data(capacity: 1 + encoded.count)
        datagram.append(Self.audioPacketDatagramKind)
        datagram.append(encoded)
        queue.async { [weak self, datagram] in
            guard let self, !self.stopped, !self.paused, !self.configurationSuspended,
                  self.hostAllowsSensitiveTraffic?() ?? true else { return }
            if self.datagramAudioNegotiated, self.udpVerified, let peer = self.udpPeer {
                _ = self.sendDatagram(datagram, using: peer)
                return
            }
            // Over TCP fallback, drop live audio packets if the control socket is congested (> 512 KiB).
            if self.control.queuedSendBytes <= Self.maximumTCPAudioFallbackPendingBytes {
                self.control.send(Message(.audioFrame, encoded))
            }
        }
        return true
    }

    private func refreshInteractiveDatagramAvailability() {
        let ready = !stopped && negotiated && datagramInteractiveNegotiated
            && !paused && !configurationSuspended && udpVerified && udpPeer != nil
            && (transaction == nil ? active?.path == .udp : transaction?.path == .udp)
        interactiveDatagramLock.withLock { interactiveDatagramAvailable = ready }
    }

    public func matchesHostBinding(_ id: UUID) -> Bool {
        queue.sync { side == .host && !stopped && sessionID == id }
    }

    public func acceptAuxiliary(_ peer: Peer, role: MediaChannelRole, initialBinding: Message? = nil) {
        guard role.isMediaAuxiliary else { peer.close("辅助媒体通道角色无效"); return }
        installAuxiliaryHandlers(peer, role: role, accepting: true)
        if let initialBinding {
            queue.async { [weak self, peer] in
                guard let self, self.pendingAuxiliary[ObjectIdentifier(peer)] === peer else { return }
                self.receiveMessage(initialBinding, auxiliary: peer, role: role)
            }
        }
    }

    /// `restartsStream` is false when the host changed only the running encoder's bitrate, so the
    /// current reference chain stays valid and no new keyframe transaction is needed. A restarting
    /// configuration establishes a new playback observation window even when only the codec changed.
    public func updateSettings(_ value: StreamSettings, restartsStream: Bool = true) {
        guard (try? value.validateControlValues()) != nil else { return }
        queue.async { [weak self] in
            guard let self, !self.stopped else { return }
            let changed = self.settings != value
            let oldRate = self.bytesPerSecond
            if value.videoKbps != self.settings.videoKbps { self.lowRatePacing = LowRateUDPPacing() }
            if value.framesPerSecond != self.settings.framesPerSecond { self.decodeWindow = MediaDecodeWindow() }
            self.settings = value
            if !restartsStream { self.accountForSlowerPacing(from: oldRate) }
            if restartsStream { self.policy.mediaConfigurationChanged(now: self.mediaTime) }
            self.videoPeer?.setVideoPacing(VideoSendPacing(settings: value))
            if self.side == .viewer { self.receiver?.updateLimits(self.bufferLimits) }
            else { self.refreshHostFrameWindow() }
            if changed, restartsStream, self.active != nil, !self.configurationSuspended { self.requestRecovery() }
        }
    }

    public func recordComputeTiming(encodeMilliseconds: Double? = nil, decodeMilliseconds: Double? = nil) {
        guard [encodeMilliseconds, decodeMilliseconds].allSatisfy({ $0.map { $0.isFinite && $0 >= 0 } ?? true }) else { return }
        queue.async { [weak self] in
            guard let self, !self.stopped else { return }
            if let encodeMilliseconds { self.sampleEncode.add(encodeMilliseconds) }
            if let decodeMilliseconds { self.sampleDecode.add(decodeMilliseconds) }
        }
    }

    /// The capture pump had an eligible new image and a free encoder, but no frame credit.
    public func recordFrameCreditWait() {
        queue.async { [weak self] in
            guard let self, self.side == .host, !self.stopped, !self.paused, !self.configurationSuspended,
                  self.transaction == nil, !self.recoveryHold, let stream = self.active?.stream,
                  !self.pacingWindowLimited, self.waitingCreditStream != stream else { return }
            let cutoff = SessionClock.now - 1 / Double(self.settings.framesPerSecond)
            // Entries are non-IDR frames removed at the first reassembly/decoded feedback.
            if self.deliverySentAt.contains(where: { $0.key.stream == stream && $0.value.at <= cutoff }),
               self.hasRecentMappedPayload?() == true {
                self.waitingCreditStream = stream
            }
        }
    }

    public func recordControlRoundTrip(milliseconds: Double) {
        guard milliseconds.isFinite, (0...60_000).contains(milliseconds) else { return }
        queue.async { [weak self] in
            guard let self, !self.stopped else { return }
            self.controlRoundTrip = (milliseconds, SessionClock.now)
            if self.side == .viewer { self.receiver?.updateLimits(self.bufferLimits) }
            else { self.refreshHostFrameWindow() }
        }
    }

    public func setPaused(_ value: Bool) {
        queue.async { [weak self] in
            guard let self, !self.stopped, self.paused != value else { return }
            self.paused = value
            self.challenges.clear()
            self.observedDeliveryRoundTrip = nil
            self.refreshInteractiveDatagramAvailability()
            self.reliableDeliveryFailures = 0; self.reliableFailureNotified = false
            if !value { self.livenessResumedAt = self.mediaTime }
            else { self.udpJitter.reset() }
            self.handleActions(self.policy.setPaused(value, now: self.mediaTime))
            self.clearDatagrams()
            if value {
                self.udpRecoveryStartedAt = nil
                self.interruptedRecovery = nil
                self.abortTransaction(retry: false)
            }
            else if self.active != nil {
                if self.active?.path == .udp, !self.udpVerified, self.udpAvailable { self.startUDP() }
                self.requestRecovery()
            }
        }
    }

    public func networkPathChanged() {
        queue.async { [weak self] in
            guard let self, !self.stopped else { return }
            self.udpVerified = false
            self.hasMeasuredRoundTrip = false
            self.observedDeliveryRoundTrip = nil
            self.refreshInteractiveDatagramAvailability()
            self.controlRoundTrip = nil
            self.udpJitter.reset()
            self.receivedChallenge = false
            self.challenges.clear()
            self.udpPeer?.close("媒体网络路径变化，需要重新验证")
            self.clearDatagrams()
        }
    }

    // The prepared alternate route closed: later probes return to the direct endpoint, and a
    // further delivery failure may prepare a new route under the normal probe backoff.
    public func alternateDatagramPathClosed() {
        queue.async { [weak self] in
            guard let self, !self.stopped, self.alternateEndpoint != nil else { return }
            let usingAlternate = self.udpPeer != nil && self.udpRelayed && !self.initialDatagramRelayed
            self.alternateEndpoint = nil; self.alternateProbePending = false; self.alternateRequested = false
            guard usingAlternate else { return }
            self.udpVerified = false; self.receivedChallenge = false; self.challenges.clear()
            self.udpDirectPeer = false; self.udpDirectLocalLAN = false
            self.observedDeliveryRoundTrip = nil
            self.refreshInteractiveDatagramAvailability()
            self.udpJitter.reset()
            self.udpPeer?.close("中继媒体路径已关闭")
            self.clearDatagrams()
        }
    }

    public func outerPeerPathChanged(direct: Bool, localLAN: Bool = false) {
        queue.async { [weak self] in
            guard let self, !self.stopped else { return }
            let normalizedLAN = direct && localLAN
            guard self.udpDirectPeer != direct || self.udpDirectLocalLAN != normalizedLAN else { return }
            self.udpDirectPeer = direct
            self.udpDirectLocalLAN = normalizedLAN
            if let active = self.active, active.path == .udp, self.udpRelayed {
                self.trace(.outerChanged, path: .udp, epoch: active.stream.transportEpoch)
            }
            self.policy.resetRecoveryEvidence(now: self.mediaTime)
            self.observedDeliveryRoundTrip = nil
            self.deliveryEstimator.reset()
            self.deliverySentAt.removeAll()
            self.udpJitter.reset()
            self.datagramTrend = MediaDatagramTrend()
            self.lowRatePacing = LowRateUDPPacing()
            self.lossWindow.reset()
            self.sampleSettledFragments = 0
            self.sampleLostFragments = 0
            self.sampleWaitMilliseconds = 0
            self.sampleDeliveryMilliseconds = nil
            if self.side == .viewer {
                self.receiver?.updateLimits(self.bufferLimits)
                _ = self.reportLocalNetwork()
            } else {
                self.refreshHostFrameWindow()
            }
            if self.udpPeer != nil, self.udpVerified, !self.paused, !self.configurationSuspended {
                self.sendPing()
            }
        }
    }

    private var configurationWaiters: [UUID: @Sendable () -> Void] = [:]

    public func suspendForConfiguration(completion: @escaping @Sendable () -> Void) {
        queue.async { [weak self] in
            guard let self, !self.stopped else { completion(); return }
            guard self.negotiated else { completion(); return }
            self.configurationSuspended = true
            self.udpRecoveryStartedAt = nil
            self.interruptedRecovery = nil
            self.refreshInteractiveDatagramAvailability()
            self.recoveryHold = true
            self.observedDeliveryRoundTrip = nil
            self.udpJitter.reset()
            self.abortTransaction(retry: false)
            self.clearDatagrams()
            if let cache = self.cache {
                self.handleSendEvents(cache.replaceStream(cache.stream))
            }
            self.cache = nil
            self.handleActions(self.policy.setPaused(true, now: self.mediaTime))
            if self.side == .host, !self.paused, let prepare = self.onPrepareRecovery {
                let id = UUID()
                self.configurationWaiters[id] = completion
                prepare { [weak self] _ in
                    self?.queue.async { [weak self] in
                        self?.configurationWaiters.removeValue(forKey: id)?()
                    }
                }
            } else { completion() }
        }
    }

    public func resumeAfterConfiguration() {
        queue.async { [weak self] in
            guard let self, !self.stopped else { return }
            self.resumeConfiguredStream()
        }
    }

    /// Publish the result, release capture, and accept the viewer's first prepare in order on the media queue.
    public func resumeAfterConfiguration(sending result: Message, releaseCapture: @escaping @Sendable () -> Void) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                defer { continuation.resume() }
                guard !stopped else { return }
                control.send(result)
                releaseCapture()
                resumeConfiguredStream()
            }
        }
    }

    private func resumeConfiguredStream() {
        guard negotiated else { return }
        configurationSuspended = false
        refreshInteractiveDatagramAvailability()
        livenessResumedAt = mediaTime
        handleActions(policy.setPaused(paused, now: mediaTime))
        if !paused {
            requestedRecoveryAt = 0
            // Before the first frame there is no active stream to recover. Keep
            // the relay's initial probe in charge of selecting the first path.
            if side == .viewer, initialDatagramRelayed, udpAvailable, active == nil { return }
            requestRecovery()
        }
    }

    public func stop() {
        queue.async { [self] in
            guard !self.stopped else { return }
            if let pending = self.transaction, pending.stage != .committed {
                self.trace(.aborted, pending, failure: .cancelled)
            }
            self.stopped = true
            self.refreshInteractiveDatagramAvailability()
            _ = self.policy.stop()
            self.timer?.cancel(); self.timer = nil
            self.pollTimer?.cancel(); self.pollTimer = nil; self.pollScheduled = false; self.pollDueAt = .infinity
            self.pathMonitor?.cancel(); self.pathMonitor = nil
            self.releaseHostDatagramListener()
            self.udpPeer?.close(); self.udpPeer = nil
            self.challenges.clear()
            self.observedDeliveryRoundTrip = nil
            for peer in self.pendingDatagramPeers.values { peer.close() }
            self.pendingDatagramPeers.removeAll()
            self.videoPeer?.close(); self.videoPeer = nil
            self.bulkPeer?.close(); self.bulkPeer = nil
            for peer in self.pendingAuxiliary.values { peer.close() }
            self.pendingAuxiliary.removeAll()
            self.transaction = nil; self.active = nil; self.receiver = nil; self.cache = nil
            self.bindingToken = nil; self.datagramKey = nil; self.grant = nil
            self.clearDatagrams()
            self.onDatagramPathRetired?(); self.alternateEndpoint?.retire?()
            let waiters = self.configurationWaiters.values
            self.configurationWaiters.removeAll()
            for complete in waiters { complete() }
        }
    }

    private func receiveMessage(_ message: Message, auxiliary: Peer?, role: MediaChannelRole? = nil) {
        guard !stopped else { return }
        observeLocalScheduling()
        do {
            switch message.kind {
            case .mediaControl:
                let value = try MediaControl.read(message.payload)
                if let auxiliary {
                    guard value.role == role else { throw DeskError.invalid("媒体绑定与 ALPN 角色不匹配") }
                    try receiveBinding(value, peer: auxiliary)
                }
                else { try receiveControl(value) }
            case .mediaFrame:
                guard side == .viewer, negotiated else { throw DeskError.invalid("媒体帧会话尚未协商") }
                if let auxiliary, auxiliary !== videoPeer || !videoBound { throw DeskError.invalid("媒体连接尚未绑定") }
                let frame = try MediaFrame.decode(message.payload)
                guard expectedStream == frame.header.stream else { return }
                lastVideoAt = SessionClock.now; sampleBytes += message.payload.count
                handleReceiveEvents(try receiver?.receive(frame) ?? [])
            case .mediaFeedback:
                guard auxiliary == nil else { throw DeskError.invalid("辅助通道不接受媒体反馈") }
                guard side == .host, negotiated else { return }
                receiveFeedback(try MediaFeedback.decode(message.payload), viaControl: true)
            default:
                guard let auxiliary, auxiliary === bulkPeer, bulkBound, Self.isBulk(message.kind) else {
                    throw DeskError.invalid("辅助媒体通道消息无效")
                }
                onReliableData?(message)
            }
        } catch {
            if let auxiliary { auxiliary.close("媒体消息无效：\(error.localizedDescription)") }
            else { control.close("媒体协商失败：\(error.localizedDescription)") }
        }
    }

    private func receiveControl(_ value: MediaControl) throws {
        if awaitingApplication {
            guard value.operation == .request else { throw DeskError.invalid("请先选择远程应用") }
            if pendingApplicationRequest == nil { pendingApplicationRequest = value }
            return
        }
        if value.operation == .request {
            guard side == .host else { throw DeskError.invalid("媒体能力请求方向无效") }
            if sessionID != nil { if offerSent { sendOffer() }; return }
            mediaProbeNegotiated = value.mediaProbeV1 == true && udpEnabled
            relayMediaNegotiated = value.relayMediaV1 == true && onRelayMediaLink != nil && udpEnabled
            viewerAcceptsMarkedRepairs = value.markedRepairs == true
            timedFragments = viewerAcceptsMarkedRepairs && value.timedFragmentsV1 == true
            relayRoutingNegotiated = relayRoutingEnabled && value.relayRouting == true
            peerAssistV1Negotiated = relayRoutingNegotiated && value.peerAssistV1 == true
            datagramInteractiveNegotiated = value.datagramInteractive == true
            reliableInputNegotiated = datagramInteractiveNegotiated && value.reliableInputV1 == true && onReliableInput != nil
            interactiveDatagramLock.withLock { reliableInputEnabled = reliableInputNegotiated }
            dynamicFrameWindowNegotiated = value.dynamicFrameWindow == true
            #if os(macOS)
            decodeWindowEnabled = dynamicFrameWindowNegotiated && value.decodeWindowV1 == true
            #endif
            parityFECNegotiated = value.parityFEC == true
            blockFECNegotiated = value.blockFEC == true
            interleavedFEC = blockFECNegotiated && value.interleavedFECV1 == true
            fecFragmentLimit = value.fecFragmentLimit.map { min(BlockFECPlanner.maximumProtectedFrameFragments, max(2, $0)) }
                ?? BlockFECPlanner.legacyProtectedFrameFragments
            datagramAudioNegotiated = value.datagramAudio == true
            fastRecoveryNegotiated = value.fastRecovery == true
            scrollPatchesNegotiated = value.scrollPatchV1 == true && onScrollPatchesNegotiated != nil
            referencesNegotiated = value.referenceRefreshV1 == true && onRefreshReference != nil
                && onDecodedReference != nil && onReferencesNegotiated != nil
            if referencesNegotiated { onReferencesNegotiated?() }
            advertisedReceiveFrameWindow = value.receiveFrameWindow
            let identifier = UUID(), token = try randomBytes(32), sessionKey = try randomBytes(32)
            sessionID = identifier; bindingToken = token; datagramKey = sessionKey
            grant = try MediaBindingGrant(sessionID: identifier, token: token, now: SessionClock.now)
            negotiated = true
            refreshInteractiveDatagramAvailability()
            refreshHostFrameWindow(forceNotify: true)
            if !udpEnabled { sendOffer() }
            else if let beforeHostDatagramBind {
                beforeHostDatagramBind { [weak self] in
                    self?.queue.async { [weak self] in
                        guard let self, !self.stopped else { return }
                        self.prepareListener(sessionKey: sessionKey, identifier: identifier)
                    }
                }
            } else { prepareListener(sessionKey: sessionKey, identifier: identifier) }
            return
        }
        if value.operation == .offer {
            guard side == .viewer, sessionID == nil, let identifier = value.sessionID,
                  let token = value.token, let sessionKey = value.datagramKey else { return }
            sessionID = identifier; bindingToken = token; datagramKey = sessionKey
            mediaProbeNegotiated = initialDatagramRelayed && udpEnabled && value.mediaProbeV1 == true
            if mediaProbeNegotiated { policy.enableRelayRecovery() }
            relayMediaNegotiated = value.relayMediaV1 == true && onRelayMediaLink != nil && udpEnabled
            timedFragments = value.timedFragmentsV1 == true
            negotiated = true; udpAvailable = udpEnabled && value.path != "tcp"
            if udpAvailable, initialDatagramPathReady?() == false {
                udpAvailable = false
                waitingForDatagramPath = true
            }
            relayRoutingNegotiated = relayRoutingEnabled && value.relayRouting == true
            peerAssistV1Negotiated = relayRoutingNegotiated && udpEnabled && value.peerAssistV1 == true
            datagramInteractiveNegotiated = value.datagramInteractive == true
            reliableInputNegotiated = datagramInteractiveNegotiated && value.reliableInputV1 == true
            interactiveDatagramLock.withLock { reliableInputEnabled = reliableInputNegotiated }
            dynamicFrameWindowNegotiated = value.dynamicFrameWindow == true
            parityFECNegotiated = value.parityFEC == true
            blockFECNegotiated = value.blockFEC == true
            interleavedFEC = blockFECNegotiated && value.interleavedFECV1 == true
            datagramAudioNegotiated = value.datagramAudio == true
            fastRecoveryNegotiated = value.fastRecovery == true
            scrollPatchesNegotiated = value.scrollPatchV1 == true && acceptsScrollPatches
            referencesNegotiated = acceptsReferenceRefresh && value.referenceRefreshV1 == true
            refreshInteractiveDatagramAvailability()
            fallbackAt = SessionClock.now + Self.initialVideoTimeout
            openAuxiliary(.video); openAuxiliary(.bulk)
            if udpAvailable { handleActions(policy.tick(now: mediaTime)) }
            return
        }
        guard negotiated, value.sessionID == sessionID else { return }
        if value.operation == .peerCandidates {
            guard peerAssistV1Negotiated, let datagramID = value.peerDatagramID, let candidates = value.peerCandidates else { return }
            onPeerAssistCandidates?(datagramID, candidates)
            return
        }
        if value.operation == .stats {
            guard side == .viewer, let milliseconds = value.encodeMilliseconds else { return }
            // Newer hosts report their window mean; an older host's per-second maximum is treated the same way.
            if value.encodeIdle != true { sampleEncode.add(milliseconds) }
            sampleMappedTransfer = value.mappedTransfer
            if let delivery = value.deliveryMilliseconds { sampleDeliveryMilliseconds = max(sampleDeliveryMilliseconds ?? 0, delivery) }
            return
        }
        if value.operation == .recover {
            guard value.transportEpoch == active?.stream.transportEpoch,
                  value.codecEpoch == active?.stream.codecEpoch else { return }
            if side == .viewer {
                let hostReportedFailure = relayRoutingNegotiated && value.mediaFailure == true
                // A direct host may give up before the viewer's own incomplete frame expires.
                let incompleteUDPRepair = active?.path == .udp && receiver?.stream == active?.stream && receiver?.hasIncompleteRepair == true
                let deliveryFailed = hasDeliveryFailureEvidence && (hostReportedFailure || incompleteUDPRepair)
                if deliveryFailed, active?.path != .udp { reliableDeliveryFailed() }
                requestRecovery(mediaFailure: deliveryFailed)
            }
            return
        }
        guard let id = value.transactionID, let transport = value.transportEpoch, let codec = value.codecEpoch,
              let rawPath = value.path, let path = Path(rawValue: rawPath), let identifier = sessionID else {
            throw DeskError.invalid("媒体切换身份缺失")
        }
        let stream = MediaStreamID(sessionID: identifier, transportEpoch: transport, codecEpoch: codec)
        switch value.operation {
        case .prepare:
            guard side == .host else { throw DeskError.invalid("媒体切换请求方向无效") }
            var request = Transaction(id: id, stream: stream, path: path, started: deliveryTime(for: path))
            request.cause = value.switchCause.flatMap(MediaSwitchCause.init(diagnosticCode:))
            if let current = transaction {
                guard current.id == id else {
                    rejectPreparation(request)
                    return
                }
                guard current.stream == stream, current.path == path else { throw DeskError.invalid("媒体事务标识冲突") }
                if current.stage != .preparing { sendTransaction(.ready, current) }
                return
            }
            let canAwaitUDP = path == .udp && !udpVerified && (udpPeer != nil || !pendingDatagramPeers.isEmpty)
            guard transport > transportEpoch, codec > codecEpoch, !paused, !configurationSuspended,
                  path != .udp || udpVerified || canAwaitUDP, path != .tcp || videoBound else {
                rejectPreparation(request)
                return
            }
            resetReferenceAttempt()
            transportEpoch = transport; codecEpoch = codec
            recoveryHold = true
            var pending = request
            trace(.requested, pending)
            pending.diagnostic = diagnostics?.start()
            // The viewer coordinates switches and already holds this stream's receiver when it asks for the
            // short exchange. This side's own view of the active path can lag an aborted commit, so it is not consulted.
            pending.fast = fastRecoveryNegotiated && value.fast == true
            pending.awaitingUDPVerification = canAwaitUDP
            if pending.fast, path == .udp, !canAwaitUDP {
                pending.awaitingLiveness = true; pending.livenessFrom = mediaTime
                sendPing()
            }
            transaction = pending
            refreshInteractiveDatagramAvailability()
            if canAwaitUDP {
                sendPing()
                return
            }
            startHostPreparation(id: id, stream: stream)
        case .ready:
            guard var pending = transaction, pending.id == id, pending.stream == stream, pending.path == path else { return }
            if side == .viewer {
                if pending.fast {
                    let held = pending.heldFrame
                    pending.hostReady = true; pending.heldFrame = nil; transaction = pending
                    if let held { handleReceiveEvents([.frameReady(held)]) }
                    commitViewerTransaction()
                    return
                }
                guard pending.stage == .preparing else { return }
                try prepareViewerReceiver(stream: stream, path: path)
                pending.stage = .ready; transaction = pending
                sendTransaction(.ready, pending)
            } else {
                guard pending.stage == .ready else { return }
                pending.stage = .producing; transaction = pending
                onProduceRecoveryFrame?()
            }
        case .decodedReady:
            guard side == .host, var pending = transaction, pending.id == id,
                  pending.stream == stream, pending.path == path,
                  pending.frameSubmitted, pending.stage == .producing || pending.stage == .decoded else { return }
            if pending.stage == .producing {
                let header = MediaFrameHeader(stream: stream, frameID: 1, isIDR: true)
                // This reliable, transaction-bound confirmation may precede the UDP ACK.
                progress.feedback = SessionClock.now
                handleSendEvents(cache?.handle(try MediaFeedback(kind: .decoded, header: header), estimatedRoundTrip: roundTrip) ?? [])
                guard transaction?.id == id else { return }
            }
            if pending.stage != .decoded { diagnostics?.record(.mediaSwitch, since: pending.diagnostic, kind: .mediaFrame, identifier: 1) }
            pending.stage = .decoded; transaction = pending
            sendTransaction(.commit, pending)
        case .commit:
            guard side == .viewer, let pending = transaction, pending.id == id, pending.stream == stream,
                  pending.path == path, !pending.fast else { return }
            commitViewerTransaction()
        case .committed:
            if side == .host, let pending = transaction, pending.id == id, pending.stream == stream, pending.fast {
                commitFastHostTransaction()
                return
            }
            guard side == .host, let pending = transaction, pending.id == id,
                  pending.stream == stream, pending.path == path, pending.stage == .decoded else { return }
            active = (stream, path, pending.localNetwork); transaction = nil; recoveryHold = false
            retryRelayKeyframeAtTargetRate = false
            refreshInteractiveDatagramAvailability()
            recordTransport(pending)
            if scrollPatchesNegotiated { onScrollPatchesNegotiated?() }
            onState?(stateLabel(path)); onResumeFrames?()
        case .abort:
            guard transaction?.id == id, transaction?.stream == stream else { return }
            let udp = transaction?.path == .udp
            abortTransaction(retry: true, notify: false, mediaFailure: value.mediaFailure == true && (udp || hasDeliveryFailureEvidence))
        default: throw DeskError.invalid("控制通道不接受媒体绑定消息")
        }
    }

    // Viewer: the reassembler of a transaction's stream, in place before its keyframe can arrive.
    private func prepareViewerReceiver(stream: MediaStreamID, path: Path) throws {
        collectLoss(abandoning: true)
        receiver = try MediaFrameReassembler(stream: stream, limits: bufferLimits,
                                              clock: deliveryClock(for: path))
        datagramTrend = MediaDatagramTrend()
        if path == .udp {
            receiver?.onSettledFragments = { [weak self] settled, lost in
                self?.datagramTrend.record(settled: settled, lost: lost)
                self?.onDiagnosticUDPLoss?(settled, lost)
            }
        }
        onDiagnosticVideoPath?(path == .udp ? .trialUDP(relayed: udpRelayed) : .preparing)
        decoding.removeAll(); reassembledLocally.removeAll()
    }

    // Viewer: the transaction's keyframe decoded and, for the fast exchange, the host's ready arrived.
    private func commitViewerTransaction() {
        guard side == .viewer, var pending = transaction, pending.stage == .decoded, let packet = pending.packet,
              !pending.fast || pending.hostReady else { return }
        let stream = pending.stream, path = pending.path
        pending.stage = .committed; transaction = pending
        active = (stream, path, pending.localNetwork)
        refreshInteractiveDatagramAvailability()
        diagnostics?.record(.mediaSwitch, since: pending.diagnostic, kind: .mediaFrame, identifier: 1)
        recordTransport(pending)
        onCommitStream?(stream, packet)
        _ = policy.mediaBecameUsable(epoch: policy.epoch, path: path == .udp ? .udp : .tcp, now: mediaTime)
        sendTransaction(.committed, pending)
        transaction = nil
        if path == .udp { udpRecoveryStartedAt = nil }
        interruptedRecovery = nil
        reliableDeliveryFailures = 0
        reliableFailureNotified = false
        onDiagnosticVideoPath?(.committed(path, relayedUDP: path == .udp && udpRelayed))
        onState?(stateLabel(path))
    }

    // Host: a recovery follows an outage or a queue that overflowed, and a keyframe paced into either is
    // lost. It leaves once the stream is prepared and the transaction's own ping was answered; pings go
    // out faster meanwhile.
    private func produceFastKeyFrame() {
        guard side == .host, var pending = transaction, pending.fast, pending.stage == .ready else { return }
        if pending.awaitingLiveness, lastAnsweredChallengeAt < pending.livenessFrom { return }
        pending.awaitingLiveness = false; pending.stage = .producing; transaction = pending
        onProduceRecoveryFrame?()
    }

    // Viewer: the datagram copy of a fast prepare, repeated until the host answers on either path.
    private func sendFastRequest() {
        guard side == .viewer, var pending = transaction, pending.fast, pending.path == .udp,
              let request = try? transactionControl(.prepare, pending).message() else { return }
        pending.requestSentAt = SessionClock.uptime; pending.requestSends += 1
        transaction = pending
        var datagram = Data([Self.recoveryRequestDatagramKind]); datagram.append(request.payload)
        sendDatagram(datagram)
    }

    // Host: the viewer decoded the keyframe of a fast transaction, reported by its decode feedback or
    // by its committed message, whichever arrives first.
    private func commitFastHostTransaction() {
        guard side == .host, let pending = transaction, pending.fast, pending.frameSubmitted, pending.stage == .producing,
              let decoded = try? MediaFeedback(kind: .decoded, header: MediaFrameHeader(stream: pending.stream, frameID: 1, isIDR: true))
        else { return }
        handleSendEvents(cache?.handle(decoded, estimatedRoundTrip: roundTrip) ?? [])
        guard transaction?.id == pending.id else { return }
        diagnostics?.record(.mediaSwitch, since: pending.diagnostic, kind: .mediaFrame, identifier: 1)
        active = (pending.stream, pending.path, pending.localNetwork); transaction = nil; recoveryHold = false
        refreshInteractiveDatagramAvailability()
        recordTransport(pending)
        if scrollPatchesNegotiated { onScrollPatchesNegotiated?() }
        onState?(stateLabel(pending.path)); onResumeFrames?()
    }

    private func prepareListener(sessionKey: Data, identifier: UUID) {
        do {
            let listener = try NWListener(using: MediaSecureTransport.dtlsParameters(sessionKey: sessionKey,
                identity: Data(identifier.uuidString.utf8)), on: NWEndpoint.Port(rawValue: port)!)
            let admission = PendingHandshakeGate()
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { connection.cancel(); return }
                let address: String?
                if case .hostPort(let host, _) = connection.endpoint { address = host.debugDescription } else { address = nil }
                guard let reservation = admission.reserve(address: address, now: SessionClock.now) else { connection.cancel(); return }
                let binding = self.hostDatagramBinding?(connection.endpoint)
                self.queue.async { [weak self] in
                    guard let self, !self.stopped,
                          self.udpPeer == nil || self.relayRoutingNegotiated && self.pendingDatagramPeers.count < 2 else {
                        admission.release(reservation); connection.cancel(); return
                    }
                    do {
                        let peer = try BoundedDatagramPeer(connection: connection,
                            maximumDatagramBytes: MediaFragment.maximumDatagramBytes + 1, queue: self.queue)
                        if self.udpPeer == nil { self.installDatagram(peer, hostBinding: binding, release: { admission.release(reservation) }) }
                        else {
                            let id = ObjectIdentifier(peer)
                            self.pendingDatagramPeers[id] = peer
                            peer.onReady = { [weak self, weak peer] in
                                admission.release(reservation)
                                guard let self, let peer, !self.stopped,
                                      self.pendingDatagramPeers.removeValue(forKey: id) === peer else { return }
                                let previous = self.udpPeer
                                self.installDatagram(peer, hostBinding: binding, start: false)
                                previous?.close("已认证的新媒体路径替代旧路径")
                            }
                            peer.onClose = { [weak self] _ in
                                admission.release(reservation)
                                self?.pendingDatagramPeers.removeValue(forKey: id)
                            }
                            peer.start()
                        }
                    } catch { admission.release(reservation); connection.cancel() }
                }
            }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self, let listener, !self.stopped, self.sessionID == identifier else { return }
                switch state {
                case .ready:
                    self.onHostDatagramReadiness?(listener, true)
                    self.udpAvailable = true; self.sendOffer()
                case .failed:
                    self.onHostDatagramReadiness?(listener, false)
                    self.udpAvailable = false; self.sendOffer()
                case .waiting, .cancelled: self.onHostDatagramReadiness?(listener, false)
                default: break
                }
            }
            udpListener = listener; listener.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self, !self.stopped, !self.offerSent else { return }
                self.sendOffer()
            }
        } catch { udpAvailable = false; sendOffer() }
    }

    private func sendOffer() {
        guard let sessionID, let token = bindingToken, let datagramKey, !stopped else { return }
        offerSent = true
        sendControl(MediaControl(.offer, sessionID: sessionID, token: token, datagramKey: datagramKey,
                                 path: udpAvailable ? "udp" : "tcp", relayRouting: relayRoutingNegotiated ? true : nil,
                                 datagramInteractive: datagramInteractiveNegotiated ? true : nil,
                                 dynamicFrameWindow: dynamicFrameWindowNegotiated ? true : nil,
                                 parityFEC: parityFECNegotiated ? true : nil,
                                 blockFEC: blockFECNegotiated ? true : nil,
                                 datagramAudio: datagramAudioNegotiated ? true : nil,
                                 fastRecovery: fastRecoveryNegotiated ? true : nil,
                                 scrollPatchV1: scrollPatchesNegotiated ? true : nil,
                                 peerAssistV1: peerAssistV1Negotiated ? true : nil,
                                 reliableInputV1: reliableInputNegotiated ? true : nil, timedFragmentsV1: timedFragments ? true : nil,
                                 interleavedFECV1: interleavedFEC ? true : nil,
                                 referenceRefreshV1: referencesNegotiated ? true : nil, relayMediaV1: relayMediaNegotiated ? true : nil,
                                 mediaProbeV1: mediaProbeNegotiated && udpAvailable ? true : nil))
    }

    private func openAuxiliary(_ role: MediaChannelRole) {
        guard let host, role.isMediaAuxiliary else { return }
        do {
            let parameters = try MediaSecureTransport.tlsParameters(key: key, roles: [role])
            let port = NWEndpoint.Port(rawValue: port)!
            let endpoint = try outboundProxy?.endpoint(for: host, port: port, using: parameters)
                ?? .hostPort(host: NWEndpoint.Host(host), port: port)
            let connection = NWConnection(to: endpoint, using: parameters)
            let peer = Peer(connection: connection, handshakeTimeout: 5, usesProxy: outboundProxy != nil)
            if role == .video { videoPeer = peer; peer.setVideoPacing(VideoSendPacing(settings: settings)) }
            else { bulkPeer = peer }
            installAuxiliaryHandlers(peer, role: role, accepting: false)
            peer.onReady = { [weak self, weak peer] in
                guard let self, let peer else { return }
                self.queue.async { [weak self, weak peer] in
                    guard let self, let peer, !self.stopped, let sessionID = self.sessionID,
                          let token = self.bindingToken else { return }
                    guard MediaSecureTransport.negotiatedRole(on: connection) == role else { peer.close("媒体 ALPN 未协商"); return }
                    do { peer.send(try MediaControl(.bind, sessionID: sessionID, token: token, role: role).message()) }
                    catch { peer.close("媒体绑定参数无效") }
                    if role == .video {
                        self.queue.asyncAfter(deadline: .now() + 5) { [weak self, weak peer] in
                            guard let self, let peer, self.videoPeer === peer, !self.videoBound else { return }
                            peer.close("媒体通道绑定超时")
                        }
                    }
                }
            }
            peer.start()
        } catch { onState?("辅助通道不可用，保留 TCP 兼容路径") }
    }

    // Called before returning from the accepted Peer's ready callback.
    private func installAuxiliaryHandlers(_ peer: Peer, role: MediaChannelRole, accepting: Bool) {
        peer.onMessageHandled = { [weak self, weak peer] message, resume in
            guard let self, let peer else { resume(); return }
            self.queue.async { [weak self, weak peer] in
                defer { resume() }
                guard let self, let peer else { return }
                self.receiveMessage(message, auxiliary: peer, role: role)
            }
        }
        let previousClose = peer.onClose
        peer.onClose = { [weak self, weak peer] reason in
            previousClose?(reason)
            guard let self, let peer else { return }
            let retryable = peer.closeIsRetryable && !peer.closeIsSecurityFailure && peer.closeOutboundProxyFailure == nil
            self.queue.async { [weak self, weak peer] in
                guard let self, let peer, !self.stopped else { return }
                self.pendingAuxiliary.removeValue(forKey: ObjectIdentifier(peer))
                if self.videoPeer === peer {
                    let interruptedBind = !self.videoBound && retryable
                    self.videoPeer = nil; self.videoBound = false
                    if self.side == .viewer, interruptedBind, self.transportEpoch == 0 {
                        self.retryInitialVideoBinding()
                    } else if self.side == .viewer, self.active?.path == .tcp || self.transaction?.path == .tcp {
                        self.abortTransaction(retry: false); self.beginSwitch(.shared, cause: .auxiliaryClosed)
                    } else if self.side == .host { self.requestRecovery() }
                }
                if self.bulkPeer === peer { self.bulkPeer = nil; self.bulkBound = false }
            }
        }
        let channel: MediaTrafficChannel = role == .video ? .videoTCP : .bulkTCP
        let relay = MediaTrafficRelay(parent: control.trafficMeter) { [weak self] delta in
            self?.onChannelTraffic?(channel, delta.sentBytes, delta.receivedBytes)
            let total = delta.sentBytes.addingReportingOverflow(delta.receivedBytes)
            guard !total.overflow, let count = Int(exactly: total.partialValue) else { return }
            self?.queue.async { [weak self] in
                guard let self, !self.stopped else { return }
                self.onBytes?(count)
            }
        }
        peer.onTraffic = nil
        peer.trafficMeter.onUpdate = { [relay] snapshot in relay.receive(snapshot) }
        relay.receive(peer.trafficMeter.snapshot())
        if accepting {
            queue.async { [weak self, peer] in
                guard let self, !self.stopped, self.side == .host,
                      self.pendingAuxiliary.count < 4 else { peer.close(); return }
                let identifier = ObjectIdentifier(peer)
                self.pendingAuxiliary[identifier] = peer
                self.queue.asyncAfter(deadline: .now() + 5) { [weak self, weak peer] in
                    guard let self, let peer, self.pendingAuxiliary[identifier] === peer else { return }
                    peer.close("媒体通道绑定超时")
                }
            }
        }
    }

    // A short-lived socket can close before the host binds the video role.
    // Reuse the existing startup budget and the original one-use grant. Never
    // reopen a bound role or hold up a verified UDP path for the retry.
    private func retryInitialVideoBinding() {
        let remaining = fallbackAt - SessionClock.now
        guard remaining > 0, !retriedVideoBinding, !paused, !configurationSuspended else { return }
        retriedVideoBinding = true
        openAuxiliary(.video)
        queue.asyncAfter(deadline: .now() + remaining) { [weak self] in
            guard let self, !self.stopped, !self.videoBound else { return }
            self.videoPeer?.close("媒体通道重新绑定超时")
        }
    }

    private func receiveBinding(_ value: MediaControl, peer: Peer) throws {
        guard value.sessionID == sessionID, let role = value.role, role.isMediaAuxiliary else { throw DeskError.invalid("媒体会话绑定不匹配") }
        if side == .host {
            guard value.operation == .bind, var grant, grant.consume(value, now: SessionClock.now),
                  role == .video ? videoPeer == nil : bulkPeer == nil else { throw DeskError.invalid("媒体绑定令牌失效或重复") }
            self.grant = grant
            if role == .video {
                videoPeer = peer; videoBound = true
                peer.setVideoPacing(VideoSendPacing(settings: settings))
            } else { bulkPeer = peer; bulkBound = true }
            pendingAuxiliary.removeValue(forKey: ObjectIdentifier(peer))
            peer.send(try MediaControl(.bound, sessionID: sessionID, token: value.token, role: role).message())
        } else {
            guard value.operation == .bound, value.token == bindingToken,
                  role == .video ? videoPeer === peer : bulkPeer === peer else { throw DeskError.invalid("媒体绑定确认无效") }
            if role == .video { videoBound = true } else { bulkBound = true }
        }
    }

    private func installDatagram(_ peer: BoundedDatagramPeer, hostBinding: ((Data) -> Void)? = nil, start: Bool = true, release: @escaping () -> Void = {}) {
        lowRatePacing = LowRateUDPPacing()
        if side == .host { hostAssist = hostBinding; udpRelayed = hostBinding != nil }
        udpDirectPeer = false; udpDirectLocalLAN = false
        retryRelayKeyframeAtTargetRate = false
        udpPeer = peer; udpVerified = false; receivedChallenge = false; challenges.clear(); lastPongAt = 0
        lastAnsweredChallengeAt = 0
        observedDeliveryRoundTrip = nil
        if decodeWindowEnabled { refreshHostFrameWindow() }
        refreshInteractiveDatagramAvailability()
        udpJitter.reset()
        peer.onReady = { [weak self, weak peer] in
            release()
            guard let self, let peer, !self.stopped, self.udpPeer === peer else { return }
            // Once DTLS is up, let the challenge finish within the full probe budget.
            self.relayHandshakeDeadline = .infinity
            self.sendPing()
        }
        peer.onDatagram = { [weak self, weak peer] data in
            guard let self, let peer, !self.stopped, self.udpPeer === peer else { return }
            let receivedBytes = UInt64(data.count)
            self.control.trafficMeter.record(receivedBytes: receivedBytes)
            self.onBytes?(data.count)
            self.onChannelTraffic?(.mediaUDP, 0, receivedBytes)
            self.onDatagramChannelTraffic?(self.udpRelayed, 0, receivedBytes)
            self.diagnostics?.recordValue(.mediaDatagramReceivedBytes, data.count, kind: .mediaFrame)
            self.receiveDatagram(data)
        }
        peer.onClose = { [weak self, weak peer] _ in
            release()
            guard let self, let peer, self.udpPeer === peer else { return }
            self.udpPeer = nil; self.udpVerified = false
            self.challenges.clear()
            self.refreshInteractiveDatagramAvailability()
            self.clearDatagrams()
            if self.side == .host, self.pendingDatagramPeers.isEmpty,
               self.transaction?.awaitingUDPVerification == true || self.transaction?.awaitingLiveness == true {
                self.abortTransaction(retry: true)
            }
            if self.side == .viewer, let probe = self.policy.probeID {
                self.handleActions(self.policy.probeFailed(id: probe, now: self.mediaTime))
            }
        }
        if start { peer.start() }
        else { sendPing() }
    }

    private func startUDP() {
        guard !stopped, udpAvailable, udpPeer == nil, let host, let identifier = sessionID, let datagramKey else { return }
        do {
            let destination = alternateEndpoint ?? DatagramEndpoint(host: host, port: port)
            let connection = NWConnection(host: NWEndpoint.Host(destination.host), port: NWEndpoint.Port(rawValue: destination.port)!,
                using: try MediaSecureTransport.dtlsParameters(sessionKey: datagramKey, identity: Data(identifier.uuidString.utf8)))
            let peer = try BoundedDatagramPeer(connection: connection,
                maximumDatagramBytes: MediaFragment.maximumDatagramBytes + 1,
                handshakeTimeout: alternateEndpoint != nil || initialDatagramRelayed ? 5 : 1.5, queue: queue)
            udpRelayed = alternateEndpoint != nil || initialDatagramRelayed
            if initialDatagramRelayed, policy.phase == .probingUDP {
                relayHandshakeDeadline = mediaTime + Self.initialVideoTimeout
            }
            installDatagram(peer)
        } catch {
            if let probe = policy.probeID { handleActions(policy.probeFailed(id: probe, now: mediaTime)) }
        }
    }

    private func sendPing() {
        guard !paused, udpPeer != nil, let nonce = try? randomBytes(16) else { return }
        let now = SessionClock.uptime
        lastPingAt = now
        let overdue = mediaTime - max(lastPongAt, livenessResumedAt) >= 0.36
        let testMedia = mediaProbeNegotiated && (!udpVerified || policy.phase == .probingRecovery || overdue)
        let bytes = challenges.nextBytes(testMedia: testMedia)
        var payload = Data([1]); payload.append(nonce); payload.append(Data(count: bytes - payload.count))
        if sendDatagram(payload) { challenges.sent(nonce, at: mediaTime, bytes: bytes) }
    }

    private func receiveDatagram(_ data: Data) {
        guard let rawKind = data.first else { return }
        let refresh = rawKind & Self.referenceFlag != 0
        let kind = rawKind & ~Self.referenceFlag
        if refresh {
            guard referencesNegotiated, side == .viewer, active?.path == .udp, transaction == nil,
                  kind == 3 || kind == Self.repairedFragmentKind || kind == Self.interleavedFragmentKind else { return }
        }
        observeLocalScheduling()
        do {
            switch kind {
            case 1:
                guard data.count == MediaDatagramChallenges.standardBytes ||
                        (mediaProbeNegotiated && data.count == MediaDatagramChallenges.mediaBytes) else { return }
                receivedChallenge = true
                var response = data; response[response.startIndex] = 2
                sendDatagram(response)
                if !paused, !udpVerified, lastPongAt > 0, mediaTime - lastPongAt < 1 {
                    verifiedUDP(receivedPong: false)
                }
            case 2:
                guard !paused, data.count == MediaDatagramChallenges.standardBytes ||
                        (mediaProbeNegotiated && data.count == MediaDatagramChallenges.mediaBytes) else { return }
                let now = mediaTime
                guard let sample = challenges.answer(data.dropFirst().prefix(16), at: now, bytes: data.count) else { return }
                let measured = sample.roundTrip
                lastAnsweredChallengeAt = max(lastAnsweredChallengeAt, sample.sentAt)
                lastPongAt = now
                progress.pong = SessionClock.now
                if sample.sentAt >= schedulingClock.lastGapAt {
                    policy.recoveryEcho(sent: sample.sentAt, received: now, full: data.count == MediaDatagramChallenges.mediaBytes)
                    if tracksLowRatePacing {
                        let oldRate = bytesPerSecond
                        lowRatePacing.observePong(sentAt: sample.sentAt, at: now)
                        accountForSlowerPacing(from: oldRate)
                    }
                    roundTrip = max(0.001, measured)
                    hasMeasuredRoundTrip = true
                    if let observed = observedDeliveryRoundTrip, sample.sentAt >= observed.sentAt {
                        observedDeliveryRoundTrip = nil
                    }
                    udpJitter.observeRoundTrip(measured)
                    if side == .viewer { receiver?.updateLimits(bufferLimits) }
                    else { refreshHostFrameWindow() }
                    recordDuration(.mediaRoundTrip, seconds: measured)
                    if let onDiagnosticUDPRoundTrip, let active, active.path == .udp, receiver?.stream == active.stream,
                       transaction == nil, udpVerified, !paused, !configurationSuspended {
                        onDiagnosticUDPRoundTrip(measured * 1_000)
                    }
                }
                onAuthenticatedUDPPong?(SessionClock.now)
                if receivedChallenge { verifiedUDP() }
                if transaction?.awaitingLiveness == true { produceFastKeyFrame() }
            case 3, Self.repairedFragmentKind, Self.interleavedFragmentKind:
                let striped = kind == Self.interleavedFragmentKind
                guard side == .viewer, udpVerified, !striped || interleavedFEC else { return }
                let fragment = try MediaFragment.decode(Data(data.dropFirst()))
                guard fragment.header.stream == expectedStream else { return }
                if refresh, referenceFrame != fragment.header {
                    guard referenceFrame == nil, decoding.isEmpty,
                          receiver?.resumeFromReference(fragment.header) == true else { return }
                    referenceDeadline = nil
                    referenceFrame = fragment.header
                    reassembledLocally.removeAll()
                }
                samplePackets += 1; sampleBytes += data.count; lastVideoAt = SessionClock.now
                handleReceiveEvents(try receiver?.receive(fragment, isRepair: kind == Self.repairedFragmentKind, interleaved: striped) ?? [])
                scheduleReceiverPoll()
            case Self.parityDatagramKind:
                guard side == .viewer, parityFECNegotiated, udpVerified else { return }
                let parity = try MediaFrameParity.decode(Data(data.dropFirst()))
                guard parity.header.stream == expectedStream else { return }
                samplePackets += 1; sampleBytes += data.count; lastVideoAt = SessionClock.now
                handleReceiveEvents(try receiver?.receive(parity) ?? [])
                scheduleReceiverPoll()
            case Self.blockFECDatagramKind:
                guard side == .viewer, blockFECNegotiated, udpVerified else { return }
                let shard = try MediaFrameFECShard.decode(Data(data.dropFirst()))
                guard shard.header.stream == expectedStream else { return }
                samplePackets += 1; sampleBytes += data.count; lastVideoAt = SessionClock.now
                handleReceiveEvents(try receiver?.receive(shard) ?? [])
                scheduleReceiverPoll()
            case 4:
                guard side == .host, udpVerified else { return }
                receiveFeedback(try MediaFeedback.decode(Data(data.dropFirst())))
            case Self.recoveryRequestDatagramKind:
                // The same prepare also travels on the control connection; whichever arrives first starts it.
                guard side == .host, fastRecoveryNegotiated, udpVerified else { return }
                let value = try MediaControl.read(Data(data.dropFirst()))
                guard value.operation == .prepare, value.fast == true else { return }
                try receiveControl(value)
            case Self.cursorPositionDatagramKind:
                guard side == .viewer, datagramInteractiveNegotiated, udpVerified else { return }
                do {
                    onCursorPosition?(try CursorPosition.decode(Data(data.dropFirst())))
                } catch {
                    control.close("交互光标数据报无效：\(error.localizedDescription)")
                }
            case Self.interactiveInputDatagramKind:
                guard side == .host, datagramInteractiveNegotiated, udpVerified else { return }
                do {
                    let input = try Wire.readJSON(RemoteInput.self, Data(data.dropFirst()))
                    try input.validate()
                    guard input.kind == .move || input.kind == .drag, input.pointerSequence != nil else {
                        throw DeskError.invalid("交互数据报输入类型无效")
                    }
                    onInteractiveInput?(input)
                } catch {
                    control.close("交互输入数据报无效：\(error.localizedDescription)")
                }
            case Self.reliableInputDatagramKind:
                guard side == .host, reliableInputNegotiated, udpVerified else { return }
                do {
                    for input in try ReliableInputDatagram.decode(Data(data.dropFirst())) {
                        reliableInputReceiver.accept(input) { onReliableInput?($0) }
                    }
                    var packet = Data([Self.reliableInputAcknowledgementDatagramKind])
                    packet.append(ReliableInputDatagram.encodeAcknowledgement(reliableInputReceiver.acknowledged))
                    if let peer = udpPeer { _ = sendDatagram(packet, using: peer) }
                } catch {
                    control.close("可靠输入数据报无效：\(error.localizedDescription)")
                }
            case Self.reliableInputAcknowledgementDatagramKind:
                guard side == .viewer, reliableInputNegotiated, udpVerified else { return }
                do {
                    perform(reliableInputSender.acknowledge(
                        try ReliableInputDatagram.decodeAcknowledgement(Data(data.dropFirst())), now: SessionClock.now))
                } catch {
                    control.close("可靠输入确认无效：\(error.localizedDescription)")
                }
            case Self.audioPacketDatagramKind:
                guard side == .viewer, datagramAudioNegotiated, udpVerified else { return }
                do {
                    onAudioPacket?(try RemoteAudioPacket.decode(Data(data.dropFirst())))
                } catch {
                    control.close("远端音频数据报无效：\(error.localizedDescription)")
                }
            default: return
            }
        } catch {
            // Authenticated but malformed media is not allowed to grow a reassembly or select a path.
            requestRecovery()
        }
    }

    private func verifiedUDP(receivedPong: Bool = true) {
        udpVerified = true
        if side == .host, hostAssist == nil, let peer = udpPeer, let binding = hostDatagramBinding?(peer.endpoint) {
            hostAssist = binding
            udpRelayed = true
            if let active, active.path == .udp {
                trace(.outerChanged, path: .udp, epoch: active.stream.transportEpoch)
                onState?(stateLabel(.udp))
            }
        }
        refreshInteractiveDatagramAvailability()
        if udpRelayed, let peer = udpPeer, assistAnnouncedPeer !== peer, let datagramKey, let sessionID {
            assistAnnouncedPeer = peer
            if relayMediaNegotiated, let link = peer.makeRelayMediaLink(host: side == .host) {
                onRelayMediaLink?(link)
            }
            let secret = Self.peerAssistSecret(datagramKey: datagramKey, sessionID: sessionID)
            onPeerAssistCapability?(peer.endpoint, peerAssistV1Negotiated)
            if side == .host { hostAssist?(secret) }
            else { onRelayedDatagramAuthenticated?(peer.endpoint, secret) }
        }
        if side == .host, var pending = transaction, pending.awaitingUDPVerification, pending.stage == .preparing {
            pending.awaitingUDPVerification = false
            transaction = pending
            startHostPreparation(id: pending.id, stream: pending.stream)
        }
        if side == .viewer {
            if receivedPong { policy.receivedPong(epoch: policy.epoch, now: mediaTime) }
            // Selecting UDP aborts an in-flight transaction. Finish the first reliable IDR first.
            if initialDatagramRelayed, active == nil, transaction?.path == .tcp {
                if receivedPong, let probe = policy.probeID {
                    policy.holdVerifiedProbeForFirstTCPFrame(id: probe, now: mediaTime)
                }
                return
            }
            promoteVerifiedProbe()
        }
    }

    private func promoteVerifiedProbe() {
        guard let probe = policy.probeID else { return }
        if mediaProbeNegotiated, policy.phase == .probingRecovery {
            guard transaction == nil, pendingReliableSwitch == nil, retryAt == 0,
                  active?.path == .tcp || active?.path == .shared else { return }
        }
        handleActions(policy.probeSucceeded(id: probe, now: mediaTime))
    }

    private func startHostPreparation(id: UUID, stream: MediaStreamID) {
        let prepare: ((@escaping (Bool) -> Void) -> Void)?
        if let onPrepareStream { prepare = { complete in onPrepareStream(stream, complete) } }
        else { prepare = onPrepareRecovery }
        guard let prepare else { abortTransaction(retry: true); return }
        prepare { [weak self] success in
            self?.queue.async { [weak self] in
                guard let self, !self.stopped, let pending = self.transaction, pending.id == id,
                      pending.stage == .preparing, !pending.awaitingUDPVerification else { return }
                guard success, pending.path != .udp || self.udpVerified else {
                    self.abortTransaction(retry: true)
                    return
                }
                do {
                    self.clearDatagrams()
                    self.cache = try MediaRetransmissionCache(stream: stream, limits: self.bufferLimits,
                                                              clock: self.deliveryClock(for: pending.path))
                    self.reassembledAtPeer.removeAll()
                    self.nextFrameID = 1
                    self.transaction?.stage = .ready
                    self.onHostStreamPrepared?(stream)
                    if let pending = self.transaction { self.sendTransaction(.ready, pending) }
                    if self.transaction?.fast == true { self.produceFastKeyFrame() }
                } catch { self.abortTransaction(retry: true) }
            }
        }
    }

    private func beginReliableSwitch(cause: MediaSwitchCause) {
        // A bound video connection can carry its first IDR independently of the control queue.
        // While its binding is pending, retain the fallback request through retries and close callbacks.
        if videoPeer != nil, !videoBound {
            pendingReliableSwitch = cause
            return
        }
        pendingReliableSwitch = nil
        beginSwitch(videoBound ? .tcp : .shared, cause: cause)
    }

    private func beginSwitch(_ path: Path, cause: MediaSwitchCause) {
        guard side == .viewer, !stopped, !paused, !configurationSuspended, negotiated,
              transaction == nil, let sessionID else { return }
        guard transportEpoch < UInt32.max, codecEpoch < UInt32.max else {
            control.close("媒体会话代次已耗尽，需要重新连接", retryable: true)
            return
        }
        guard path != .udp || udpVerified, path != .tcp || videoBound else { return }
        if path == .udp, udpRecoveryStartedAt == nil { udpRecoveryStartedAt = mediaTime }
        retryAt = 0; retryPath = nil
        transportEpoch += 1; codecEpoch += 1
        var pending = Transaction(id: UUID(), stream: MediaStreamID(sessionID: sessionID,
            transportEpoch: transportEpoch, codecEpoch: codecEpoch), path: path, started: deliveryTime(for: path))
        pending.cause = cause
        trace(.requested, pending)
        pending.localNetwork = localNetworkClassification(path) ?? false
        pending.diagnostic = diagnostics?.start()
        transaction = pending
        refreshInteractiveDatagramAvailability()
        reportLocalNetwork()
        // Same-path recoveries are counted by diagnostics; only route changes are reported with a cause.
        if active?.path != path {
            sampleStartedAt = SessionClock.now; samplePackets = 0; sampleFrames = 0; sampleWaitMilliseconds = 0
            sampleBytes = 0; sampleSettledFragments = 0; sampleLostFragments = 0; sampleDeliveryMilliseconds = nil
            sampleMappedTransfer = nil
            sampleEncode = MediaComputeTiming(); sampleDecode = MediaComputeTiming(); sampleDirectReduction = false
            _ = udpJitter.takeWindowMilliseconds()
            onPathSwitch?(stateLabel(path), cause)
        }
        onState?(active == nil ? "正在准备视频" : "正在恢复画面")
        // Recovering on the path already in use needs no proof of the path: receive the keyframe as soon as
        // the host can produce it, and ask on the datagram path as well, where a lost segment delays nothing.
        if fastRecoveryNegotiated, active?.path == path, (try? prepareViewerReceiver(stream: pending.stream, path: path)) != nil {
            pending.fast = true; pending.stage = .ready
            transaction = pending
        }
        sendTransaction(.prepare, pending)
        sendFastRequest()
    }

    private func rejectPreparation(_ request: Transaction) {
        trace(.aborted, request, failure: .rejected)
        sendTransaction(.abort, request)
    }

    private func abortTransaction(retry: Bool, notify: Bool = true, mediaFailure: Bool = false,
                                  failure: MediaPathDiagnostic.Failure? = nil) {
        guard let pending = transaction else { return }
        let reason = failure ?? (mediaFailure ? .delivery : !notify ? .remote : retry ? .unavailable : .cancelled)
        let reattempt = side == .viewer && retry && !(mediaFailure && pending.path == .udp)
        trace(.aborted, pending, failure: reason, retry: reattempt ? 0.5 : nil)
        if side == .host, udpRelayed, pending.path == .udp, active?.path != .udp, pending.frameSubmitted, mediaFailure {
            retryRelayKeyframeAtTargetRate = true
        }
        if notify { sendTransaction(.abort, pending, mediaFailure: mediaFailure ? true : nil) }
        transaction = nil; clearDatagrams()
        refreshInteractiveDatagramAvailability()
        if side == .viewer {
            // A rejected preparation or a decoder reset says nothing about delivery.
            if !mediaFailure { interruptedRecovery = nil }
            retryAt = retry ? SessionClock.now + 0.5 : 0
            retryPath = retry ? pending.path : nil
            collectLoss(abandoning: true)
            // A failed UDP attempt settles its lost fragments only now; report them before any switch.
            if pending.path == .udp { onDatagramLoss?(lossWindow.fraction(at: SessionClock.now)) }
            receiver = nil; decoding.removeAll(); reassembledLocally.removeAll()
            onDiagnosticVideoPath?(.preparing)
            onState?("正在恢复画面")
            if mediaFailure { reportReduction(.network, localNetwork: pending.localNetwork) }
            if mediaFailure, pending.path != .udp { reliableDeliveryFailed() }
            if mediaFailure, pending.path == .udp {
                retryAt = 0; retryPath = nil
                handleActions(policy.mediaFailed(epoch: policy.epoch, now: mediaTime), localNetwork: pending.localNetwork)
            }
        }
    }

    private func deliveryTime(for path: Path) -> TimeInterval {
        path == .udp ? mediaTime : SessionClock.now
    }

    private func deliveryClock(for path: Path) -> () -> TimeInterval {
        if path == .udp { return { [unowned self] in self.mediaTime } }
        return { SessionClock.now }
    }

    private var expectedStream: MediaStreamID? { transaction?.stream ?? active?.stream }

    private var activeObservedDeliveryRoundTrip: TimeInterval? {
        guard side == .host, (transaction?.path ?? active?.path) == .udp,
              let observed = observedDeliveryRoundTrip,
              mediaTime - observed.observedAt <= 1.0 else { return nil }
        return observed.seconds
    }

    private var udpDeliveryRoundTrip: TimeInterval {
        max(roundTrip, activeObservedDeliveryRoundTrip ?? 0)
    }

    private var udpPredictionFeedbackBudget: TimeInterval { udpDeliveryRoundTrip * 3 + 0.08 }

    private var effectiveRoundTripSeconds: TimeInterval? {
        let udpRTT: TimeInterval? = ((transaction?.path ?? active?.path) == .udp && hasMeasuredRoundTrip) ? udpDeliveryRoundTrip : nil
        let ctrlRTT: TimeInterval? = controlRoundTrip.flatMap {
            SessionClock.now - $0.at <= 15 ? $0.milliseconds / 1_000 : nil
        }
        switch (udpRTT, ctrlRTT) {
        case let (u?, c?): return max(u, c)
        case let (u?, nil): return u
        case let (nil, c?): return c
        case (nil, nil): return hasMeasuredRoundTrip ? roundTrip : nil
        }
    }

    private var effectiveHostReceiveWindow: Int? {
        guard dynamicFrameWindowNegotiated else { return advertisedReceiveFrameWindow }
        return MediaBufferLimits.recommendedFrameWindow(framesPerSecond: settings.framesPerSecond,
                                                        roundTripSeconds: effectiveRoundTripSeconds)
    }

    private var canLimitDecodeWindow: Bool {
        decodeWindowEnabled && active?.path == .udp && transaction == nil && !recoveryHold && !paused && !configurationSuspended
            && udpVerified && hasMeasuredRoundTrip && !schedulingClock.hasRecentGap
            && MediaDecodeWindow.allows(roundTrip: effectiveRoundTripSeconds, lastPongAt: lastPongAt, at: mediaTime)
    }

    private var tracksLowRatePacing: Bool {
        side == .host && dynamicFrameWindowNegotiated && (1...2).contains(settings.megabits)
            && active?.path == .udp && transaction == nil && udpVerified && !paused && !configurationSuspended
    }

    // Light repair traffic can absorb one large delta. Up to two normal
    // windows of target bytes keep small, frequent captures going while
    // the pacer drains. With sustained repairs, use the actual wire rate
    // and straddle the 100 ms bitrate brake instead.
    package static func limitForPacing(queuedBytes: Int, megabits: Int, framesPerSecond: Int, limited: Bool,
                                       repairLoad: Bool, bytesPerSecond: Double, targetBytesPerSecond: Double? = nil) -> Bool {
        guard (1...2).contains(megabits), queuedBytes > 0 else { return false }
        if repairLoad {
            let seconds = Double(queuedBytes) / bytesPerSecond
            return limited ? seconds > 0.080 : seconds >= 0.120
        }
        let windows = Double(2 * MediaBufferLimits.receiveFrameWindow) / Double(max(1, framesPerSecond))
        let high = min(0.300, max(0.120, windows)) * (targetBytesPerSecond ?? udpPacingBytesPerSecond(megabits: megabits))
        return limited ? Double(queuedBytes) > high * 2 / 3 : Double(queuedBytes) >= high
    }

    private var needsPacingLimit: Bool {
        guard tracksLowRatePacing, !recoveryHold, pendingDatagramBytes > 0 else { return false }
        return Self.limitForPacing(queuedBytes: pendingDatagramBytes, megabits: settings.megabits,
                                   framesPerSecond: settings.framesPerSecond, limited: pacingWindowLimited,
                                   repairLoad: hasRepairLoad, bytesPerSecond: bytesPerSecond,
                                   targetBytesPerSecond: VideoSendPacing(settings: settings).bytesPerSecond)
    }

    private func refreshHostFrameWindow(forceNotify: Bool = false) {
        guard side == .host, negotiated, !stopped else { return }
        cache?.updateLimits(bufferLimits)
        if decodeWindowEnabled && !canLimitDecodeWindow { decodeWindow = MediaDecodeWindow() }
        pacingWindowLimited = needsPacingLimit
        let window = decodeWindow.limited ? MediaBufferLimits.legacyFrameWindow : effectiveHostReceiveWindow
        let target = pacingWindowLimited ? 1 : window
        if forceNotify || target != lastReportedReceiveWindow {
            lastReportedReceiveWindow = target
            onReceiveFrameWindow?(target)
        }
    }

    private var bufferLimits: MediaBufferLimits {
        let maximumFrames: Int
        // An RTT drop can shrink capture admission while previously granted
        // frames are still encoding. Keep the UDP cache at the negotiated
        // receiver ceiling so those predictions cannot force a new IDR.
        if side == .viewer || (dynamicFrameWindowNegotiated && (transaction?.path ?? active?.path) == .udp) {
            maximumFrames = dynamicFrameWindowNegotiated
                ? MediaBufferLimits.maximumDynamicFrameWindow : MediaBufferLimits.receiveFrameWindow
        } else {
            maximumFrames = max(MediaBufferLimits.receiveFrameWindow,
                                effectiveHostReceiveWindow ?? MediaBufferLimits.receiveFrameWindow)
        }
        let udp = (transaction?.path ?? active?.path) == .udp
        var limits = MediaBufferLimits(maximumFrames: maximumFrames,
                                       frameTimeToLive: udp ? max(0.25, udpPredictionFeedbackBudget) : 5,
                                       keyFrameTimeToLive: 5, reorderDelay: udpJitter.reorderDelay, completedFrameTimeToLive: 5,
                                       maximumConcurrentDecodes: side == .viewer ? (settings.framesPerSecond >= 60 ? 3 : 2) : 1)
        if udp { limits.udpPacing = VideoSendPacing(settings: settings) }
        return limits
    }

    // Each entry represents at least one eligible repair. Only the last
    // six can be needed to decide this on the pacer's per-packet path.
    private var hasRepairLoad: Bool {
        let now = SessionClock.now
        let threshold = 6
        return recentNackEvents.suffix(threshold).reduce(0) {
            $0 + (now - $1.at <= 5 ? $1.count : 0)
        } >= threshold
    }

    private var hasRecentLoss: Bool { lastHostNackAt.map { SessionClock.now - $0 <= 8.0 } ?? false }

    // Extra protection only pays off if it costs less pacing time than another
    // repair round trip. Include the queue and never expand the negotiated block.
    private static func extraParityBudget(bytesPerSecond: Double, queuedBytes: Int, roundTrip: TimeInterval) -> Double {
        let shardBytes = MediaFragment.maximumPayloadBytes + MediaFrameFECShard.encodedHeaderBytes + 1
        let allowance = min(0.08, max(0.01, roundTrip)) * bytesPerSecond - Double(queuedBytes)
        return allowance / Double(shardBytes)
    }

    package static func lossParityCount(fragments: Int, bytesPerSecond: Double, queuedBytes: Int,
                                        roundTrip: TimeInterval, protectingChain: Bool) -> Int {
        let limit = BlockFECPlanner.maximumBlockDataCount
        let blocks = (fragments + limit - 1) / limit
        let allowance = extraParityBudget(bytesPerSecond: bytesPerSecond, queuedBytes: queuedBytes, roundTrip: roundTrip)
        let baseline = protectingChain ? 2 : 1
        for count in stride(from: BlockFECPlanner.maximumParityCount, through: baseline + 1, by: -1) {
            if Double((count - baseline) * blocks) <= allowance { return count }
        }
        return baseline
    }

    package static func udpFECPlan(fragments: Int, parityPerBlock: Int, protectTail: Bool,
                                    bytesPerSecond: Double, queuedBytes: Int, roundTrip: TimeInterval) -> [BlockFECPlanner.BlockDescriptor] {
        var blocks = BlockFECPlanner.partition(fragmentCount: fragments, parityPerBlock: parityPerBlock)
        guard protectTail, parityPerBlock == 1 else { return blocks }
        // Earlier repairs can overlap the remaining transmissions. Cover
        // whole groups where that overlap is less than one available RTT.
        // The suffix costs one extra shard per block and must itself fit
        // the same budget. Preserve the original first group and partition.
        let budget = extraParityBudget(bytesPerSecond: bytesPerSecond, queuedBytes: queuedBytes, roundTrip: roundTrip)
        var start = 0
        while let next = BlockFECPlanner.nextInterleavedGroup(after: start, fragmentCount: fragments) {
            let remaining = (fragments - next.index) + (blocks.count - next.block)
            if start > 0, Double(remaining) <= budget, Double(blocks.count - start) <= budget { break }
            start = next.block
        }
        guard start > 0, Double(blocks.count - start) <= budget else { return blocks }
        for i in start..<blocks.count {
            let block = blocks[i]
            blocks[i] = .init(start: block.start, dataCount: block.dataCount, parityCount: 2)
        }
        return blocks
    }

    // A large unprotected frame on a lossy path often costs more time
    // waiting for repairs than one parity shard per block. Keep this
    // exception inside half an RTT and bound the full queued send span.
    package static func canProtectQueuedPrediction(fragments: Int, queuedBytes: Int,
                                                   bytesPerSecond: Double, roundTrip: TimeInterval) -> Bool {
        guard (2...BlockFECPlanner.maximumProtectedFrameFragments).contains(fragments),
              queuedBytes > 0, bytesPerSecond.isFinite, bytesPerSecond > 0, roundTrip.isFinite, roundTrip > 0 else { return false }
        let originals = Double(fragments * (1 + MediaFragment.maximumDatagramBytes)) / bytesPerSecond
        guard originals >= videoBacklogThreshold else { return false }
        let limit = BlockFECPlanner.maximumBlockDataCount
        let blocks = (fragments + limit - 1) / limit
        let shardBytes = 1 + MediaFrameFECShard.encodedHeaderBytes + MediaFragment.maximumPayloadBytes
        let parity = Double(blocks * shardBytes) / bytesPerSecond
        return parity <= min(0.025, roundTrip / 2)
            && Double(queuedBytes) / bytesPerSecond + originals + parity <= 0.50
    }

    private func desiredBlockFECParityCount(header: MediaFrameHeader, fragmentCount: Int, payloadBytes: Int) -> Int {
        guard blockFECNegotiated, (2...fecFragmentLimit).contains(fragmentCount) else { return 0 }
        let isIDR = header.isIDR
        let refreshing = header == referenceFrame
        let repairLoad = hasRepairLoad
        let recentLoss = hasRecentLoss
        // Frames queued behind the pacer are the large ones of a scroll or a video. On a path that is
        // losing they need parity most, so a short backlog keeps one step less of it instead of none.
        let backlogged = pendingDatagramBytes > 0
        if Double(pendingDatagramBytes) > bytesPerSecond * Self.videoBacklogThreshold {
            guard settings.megabits > 2, interleavedFEC, repairLoad || recentLoss, !isIDR, !refreshing else { return 0 }
            return Self.canProtectQueuedPrediction(fragments: fragmentCount, queuedBytes: pendingDatagramBytes,
                                                    bytesPerSecond: bytesPerSecond, roundTrip: udpDeliveryRoundTrip) ? 1 : 0
        }
        if refreshing || (repairLoad && interleavedFEC && !backlogged) {
            return Self.lossParityCount(fragments: fragmentCount, bytesPerSecond: bytesPerSecond,
                                        queuedBytes: pendingDatagramBytes, roundTrip: udpDeliveryRoundTrip,
                                        protectingChain: isIDR || refreshing)
        }
        let rawParity: Int
        if repairLoad {
            rawParity = backlogged ? 2 : 3
        } else if recentLoss {
            rawParity = backlogged ? 1 : 2
        } else if isIDR || fragmentCount > BlockFECPlanner.maximumBlockDataCount || settings.framesPerSecond >= 60 || roundTrip >= 0.015 {
            rawParity = 1
        } else {
            return 0
        }
        if isIDR {
            return min(rawParity, 2)
        }
        let fps = Double(max(1, settings.framesPerSecond))
        let perFrameBudget = (Double(settings.videoKbps) * 125.0) / fps
        let budgetScale = (recentLoss || roundTrip >= 0.015) ? 1.35 : 1.15
        let singleBlockBurst = recentLoss && !backlogged && settings.megabits > 2
            && (3...BlockFECPlanner.maximumBlockDataCount).contains(fragmentCount)
            && Double(MediaFragment.maximumDatagramBytes + 1) / bytesPerSecond <= min(0.004, udpDeliveryRoundTrip / 4)
        for candidate in stride(from: rawParity, through: 1, by: -1) {
            let blocks = BlockFECPlanner.partition(fragmentCount: fragmentCount, parityPerBlock: candidate)
            let totalShards = blocks.reduce(0) { $0 + $1.parityCount }
            let totalBytes = payloadBytes + totalShards * MediaFragment.maximumPayloadBytes
            if Double(totalBytes) <= perFrameBudget * budgetScale
                || (candidate == 2 && singleBlockBurst)
                || (candidate == 1 && (recentLoss || fragmentCount > BlockFECPlanner.maximumBlockDataCount)) {
                return candidate
            }
        }
        return 0
    }

    // A frame that fits one fragment has no block to protect: a lost copy is the whole frame, and when
    // nothing follows it the viewer cannot even ask for it. On a path that is losing, a second copy a few
    // milliseconds later (apart from the first in a loss burst) costs one datagram.
    private static let singleFragmentRepeatDelay: TimeInterval = 0.004

    private func repeatSingleFragment(_ fragment: MediaFragment) {
        guard hasRecentLoss else { return }
        let header = fragment.header
        queue.asyncAfter(deadline: .now() + Self.singleFragmentRepeatDelay) { [weak self] in
            guard let self, !self.stopped, !self.paused, !self.configurationSuspended,
                  self.cache?.frameHeader(for: header.frameID) == header, !self.reassembledAtPeer.contains(header),
                  (self.transaction?.stream ?? self.active?.stream) == header.stream else { return }
            self.enqueue([fragment])
        }
    }

    private func shouldEmitParity(isIDR: Bool, fragmentCount: Int, payloadBytes: Int) -> Bool {
        guard !blockFECNegotiated, parityFECNegotiated, !isIDR, (2...MediaFrameParity.maximumProtectedFragments).contains(fragmentCount),
              pendingDatagramBytes == 0 else { return false }
        let fps = Double(max(1, settings.framesPerSecond))
        let perFrameBudget = (Double(settings.videoKbps) * 125.0) / fps
        let recentLoss = lastHostNackAt.map { SessionClock.now - $0 <= 8.0 } ?? false
        let budgetScale = (recentLoss || roundTrip >= 0.015) ? 1.0 : 0.85
        let maxCount = (recentLoss || roundTrip >= 0.015) ? MediaFrameParity.maximumProtectedFragments : 6
        return fragmentCount <= maxCount
            && Double(payloadBytes + MediaFragment.maximumPayloadBytes) <= perFrameBudget * budgetScale
    }

    private func sendFrame(_ packet: VideoPacket) {
        guard side == .host, !stopped else { return }
        observeLocalScheduling()
        guard !paused, !configurationSuspended, hostAllowsSensitiveTraffic?() ?? true else { onAcknowledged?(packet.sequence); return }
        if let attempt = referenceAttempt {
            guard attempt.sequence == packet.sequence else { onAcknowledged?(packet.sequence); return }
            referenceAttempt = nil; referenceDeadline = nil
            guard !packet.isScrollPatch, transaction == nil, let active, active.path == .udp, udpVerified,
                  cache?.resumeFromReference(stream: active.stream, frameID: nextFrameID) == true else {
                onAcknowledged?(packet.sequence); requestRecovery(); return
            }
            recoveryHold = false
            referenceFrame = MediaFrameHeader(stream: active.stream, frameID: nextFrameID, isIDR: packet.hasParameterSets)
        }
        if recoveryHold, transaction == nil { onAcknowledged?(packet.sequence); requestRecovery(); return }
        if packet.isScrollPatch && (!scrollPatchesNegotiated || active == nil || transaction != nil) {
            onAcknowledged?(packet.sequence)
            return
        }
        guard negotiated, let target = transaction.map({ ($0.stream, $0.path) }) ?? active.map({ ($0.stream, $0.path) }) else {
            // Never use legacy unbound video when a selection and its display binding are required.
            if applicationOnly { onAcknowledged?(packet.sequence); return }
            if !negotiated, packet.sps.isEmpty { noteVideoSendBacklog() }
            do { control.send(Message(.video, try packet.encode())); onFrameSent?() }
            catch { control.close(error.localizedDescription) }
            return
        }
        if let pending = transaction, pending.stage != .producing { onAcknowledged?(packet.sequence); return }
        do {
            let isIDR = try !packet.isScrollPatch && MediaFrame.containsIDR(packet.avcc, codec: packet.codec)
            if transaction != nil, !isIDR { abortTransaction(retry: true); onAcknowledged?(packet.sequence); return }
            if !isIDR { noteVideoSendBacklog() }
            if cache?.stream != target.0 {
                cache = try MediaRetransmissionCache(stream: target.0, limits: bufferLimits, clock: deliveryClock(for: target.1))
                reassembledAtPeer.removeAll()
                nextFrameID = 1
            }
            let header = MediaFrameHeader(stream: target.0, frameID: nextFrameID, isIDR: isIDR)
            let frame = try MediaFrame(header: header, packet: packet)
            let bytes = frame.packetBytes.count
            let fragmentCount = (bytes + MediaFragment.maximumPayloadBytes - 1) / MediaFragment.maximumPayloadBytes
            let blockParityCount = target.1 == .udp
                ? desiredBlockFECParityCount(header: header, fragmentCount: fragmentCount, payloadBytes: bytes) : 0
            let pacingRate = bytesPerSecond
            let plan = Self.udpFECPlan(fragments: fragmentCount, parityPerBlock: blockParityCount,
                                       protectTail: interleavedFEC && !isIDR && header != referenceFrame && hasRecentLoss,
                                       bytesPerSecond: pacingRate, queuedBytes: pendingDatagramBytes, roundTrip: udpDeliveryRoundTrip)
            let parityShards = plan.reduce(0) { $0 + $1.parityCount }
            // The frame leaves together with its parity, after what the pacer already holds. Waiting there
            // must not use up the delivery deadline; it still shows in the delivery estimate, where
            // sustained queueing behind earlier frames is load the quality policy lowers.
            let paced = Self.udpPacingSpan(payloadBytes: bytes, rate: pacingRate, parityShards: parityShards)
            let queued = target.1 == .udp ? Double(pendingDatagramBytes) / pacingRate : 0
            let slowIDR = isIDR && settings.relayVideoKbpsV1 != nil
            let ceiling = slowIDR ? MediaBufferLimits.transactionLifetime : 5
            let budget: TimeInterval
            if target.1 != .udp {
                budget = slowIDR ? max(5, Double(bytes) / pacingRate + 0.5) : 5
            } else if isIDR {
                budget = max(1, queued + paced + udpDeliveryRoundTrip * 2 + (slowIDR ? max(0.2, paced * 0.1) : 0.2))
            } else {
                budget = max(0.25, queued + paced + udpPredictionFeedbackBudget)
            }
            let fragments = try cache!.insert(frame, deadline: deliveryTime(for: target.1) + min(ceiling, budget),
                                              pacingRate: target.1 == .udp ? pacingRate : nil)
            if deliveryPath != target.1 {
                deliveryPath = target.1
                deliveryEstimator.reset()
                deliverySentAt.removeAll()
                observedDeliveryRoundTrip = nil
            }
            if !isIDR, deliverySentAt.count < 16 {
                let pacedSpan = target.1 == .udp ? paced : Double(bytes) / VideoSendPacing(settings: settings).bytesPerSecond
                deliverySentAt[header] = (SessionClock.now, mediaTime, pacedSpan, queued)
            }
            if transaction != nil { transaction?.frameSubmitted = true }
            nextFrameID += 1
            if target.1 == .udp {
                if !plan.isEmpty,
                   let fecBlocks = try? MediaFrameFECShard.makeBlocks(
                       header: header,
                       frameBytes: bytes,
                       fragments: fragments,
                       descriptors: plan
                   ) {
                    enqueue(fragments, fecBlocks: fecBlocks)
                } else {
                    let parity = shouldEmitParity(isIDR: isIDR, fragmentCount: fragments.count, payloadBytes: bytes)
                        ? (try? MediaFrameParity.make(header: header, frameBytes: bytes, fragments: fragments)) : nil
                    enqueue(fragments, parity: parity)
                    if fragments.count == 1 { repeatSingleFragment(fragments[0]) }
                }
            }
            else {
                let peer = target.1 == .tcp ? videoPeer : control
                guard let peer else { requestRecovery(); return }
                peer.send(Message(.mediaFrame, try frame.encode()))
            }
            onFrameSent?()
        } catch { onAcknowledged?(packet.sequence); requestRecovery() }
    }

    // A decode receipt covers a contiguous prefix even when several workers
    // completed in reverse order. Keep future pictures and other epochs intact.
    package static func retireDecoded(through receipt: MediaFrameHeader, reassembled: inout Set<MediaFrameHeader>,
                                      reference: inout MediaFrameHeader?) {
        func covered(_ frame: MediaFrameHeader) -> Bool {
            frame.stream == receipt.stream && frame.frameID <= receipt.frameID
        }
        reassembled.remove(receipt)
        if reassembled.contains(where: covered) { reassembled = reassembled.filter { !covered($0) } }
        if let frame = reference, covered(frame) { reference = nil }
    }

    private func handleReceiveEvents(_ events: [MediaReceiveEvent], decoderFailure: Bool = false) {
        for event in events {
            switch event {
            case .frameReady(let frame):
                guard frame.header.stream == expectedStream, let onVideo else { continue }
                guard !frame.packet.isScrollPatch || scrollPatchesNegotiated else {
                    control.close("收到未协商的滚动画面", retryable: false)
                    return
                }
                if transaction?.fast == true, transaction?.hostReady == false, transaction?.stream == frame.header.stream {
                    transaction?.heldFrame = frame
                    continue
                }
                guard decoding.insert(frame.header).inserted else { continue }
                let receivedAt = SessionClock.uptime
                onVideo(frame) { [weak self] success in
                    self?.queue.async { [weak self] in
                        guard let self, !self.stopped, self.expectedStream == frame.header.stream,
                              self.decoding.remove(frame.header) != nil else { return }
                        self.observeLocalScheduling()
                        if success {
                            let now = SessionClock.now
                            if let last = self.lastDecodedAt { self.recordDuration(.mediaDecodeInterval, seconds: now - last, identifier: frame.header.frameID) }
                            self.lastDecodedAt = now
                            self.sampleFrames += 1
                        }
                        if !success { self.reportReduction(.decoder) }
                        let confirmed = self.onVideoConfirmed.map { notify in { notify(frame, receivedAt) } }
                        let events = self.receiver?.decoded(frame.header, success: success, onConfirmed: confirmed) ?? []
                        self.handleReceiveEvents(events, decoderFailure: !success)
                        if !success, self.transaction?.stream == frame.header.stream {
                            self.abortTransaction(retry: true, failure: .decoder)
                            return
                        }
                        if success, var pending = self.transaction, pending.stream == frame.header.stream,
                           pending.stage == .ready, frame.header.isIDR {
                            pending.stage = .decoded; pending.packet = frame.packet; self.transaction = pending
                            if pending.fast { self.commitViewerTransaction() }
                            else { self.sendTransaction(.decodedReady, pending) }
                        }
                    }
                }
            case .feedback(let feedback):
                if feedback.kind == .reassembled { reassembledLocally.insert(feedback.header) }
                if feedback.kind == .decoded {
                    Self.retireDecoded(through: feedback.header, reassembled: &reassembledLocally, reference: &referenceFrame)
                }
                // The reassembler owns this wait, so late, repeated or expired fragments cannot leave stale timing.
                if feedback.kind == .reassembled, let waited = receiver?.collectionDuration(of: feedback.header) {
                    if !feedback.header.isIDR, timedFragments, let delay = receiver?.originalQueueDelay(of: feedback.header) {
                        sampleWaitMilliseconds = max(sampleWaitMilliseconds, delay * 1000)
                        datagramTrend.record(queueMilliseconds: delay * 1000)
                    } else if !feedback.header.isIDR, receiver?.wasRepaired(feedback.header) != true {
                        let paced = Self.udpPacingSpan(payloadBytes: receiver?.fragmentedBytes(of: feedback.header) ?? 0,
                                                       rate: VideoSendPacing(settings: settings).bytesPerSecond,
                                                       parityShards: receiver?.parityShardCount(of: feedback.header) ?? 0)
                        let excess = max(0, waited - paced) * 1000
                        sampleWaitMilliseconds = max(sampleWaitMilliseconds, excess)
                        datagramTrend.record(queueMilliseconds: excess)
                    }
                    recordDuration(.mediaReassembly, seconds: waited, identifier: feedback.header.frameID)
                }
                if feedback.kind == .nack { progress.repair = SessionClock.now }
                if feedback.kind == .expired { progress.expired = SessionClock.now; diagnostics?.recordValue(.mediaExpired, 1, kind: .mediaFrame, identifier: feedback.header.frameID) }
                if !decoderFailure || feedback.kind != .expired { sendFeedback(feedback) }
            case .recoveryRequired(let header):
                let udp = (transaction?.path ?? active?.path) == .udp
                let deliveryFailed = (udp || hasDeliveryFailureEvidence) && !decoderFailure && !reassembledLocally.contains(header)
                // The reassembler invalidated this entire prediction chain.
                reassembledLocally = reassembledLocally.filter { $0.stream != header.stream }
                if transaction?.stream == header.stream {
                    abortTransaction(retry: true, mediaFailure: deliveryFailed, failure: decoderFailure ? .decoder : nil)
                }
                else if deliveryFailed, canRefresh(header), decoding.isEmpty {
                    // The expired feedback already asks the sender to repair the
                    // chain. A lost request or absent token must never stall it.
                    referenceDeadline = mediaTime + referenceTimeout
                } else { requestRecovery(mediaFailure: deliveryFailed) }
            }
        }
    }

    private var referenceTimeout: TimeInterval { min(1, max(0.35, udpDeliveryRoundTrip * 2 + 0.1)) }

    private func resetReferenceAttempt() {
        referenceAttempt = nil; referenceDeadline = nil; referenceFrame = nil
    }

    private func canRefresh(_ header: MediaFrameHeader) -> Bool {
        referencesNegotiated && !header.isIDR && !stopped && !paused && !configurationSuspended
            && active?.stream == header.stream && active?.path == .udp && udpVerified && transaction == nil
            && referenceFrame == nil && referenceAttempt == nil && referenceDeadline == nil
    }

    private func requestReference(_ header: MediaFrameHeader) {
        guard canRefresh(header), let onRefreshReference else { requestRecovery(mediaFailure: true); return }
        let id = UUID()
        referenceAttempt = (id, nil)
        referenceDeadline = mediaTime + referenceTimeout
        onRefreshReference { [weak self] sequence in
            self?.queue.async { [weak self] in
                guard let self, !self.stopped, self.referenceAttempt?.id == id else { return }
                guard let sequence else {
                    self.resetReferenceAttempt()
                    self.requestRecovery(mediaFailure: true)
                    return
                }
                self.referenceAttempt?.sequence = sequence
            }
        }
    }

    private func handleSendEvents(_ events: [MediaSendEvent]) {
        var sentBeforeExpiry: Set<MediaFrameHeader> = []
        for event in events {
            switch event {
            case .terminal(let header, let sequence, let reason):
                if reason == .expired {
                    recoveryHold = true
                    if originalSubmittedCounts[header, default: 0] > 0,
                       !pendingDatagrams[datagramOffset...].contains(where: { $0.header == header && !$0.repair }) {
                        sentBeforeExpiry.insert(header)
                    }
                }
                discardQueued(header)
                originalSubmittedCounts.removeValue(forKey: header)
                deliverySentAt.removeValue(forKey: header)
                if reason == .decoded {
                    reassembledAtPeer.remove(header)
                    if referencesNegotiated { onDecodedReference?(sequence) }
                    if header == referenceFrame { referenceFrame = nil }
                }
                onAcknowledged?(sequence)
            case .retransmit(let fragments):
                enqueue(fragments, repair: true)
            case .recoveryRequired(let header):
                let pending = transaction.flatMap { $0.stream == header.stream ? $0 : nil }
                let path = pending?.path ?? active?.path
                let submitted = path == .udp ? sentBeforeExpiry.contains(header)
                    : hasDeliveryFailureEvidence && (pending?.frameSubmitted ?? true)
                let deliveryFailed = submitted && !reassembledAtPeer.contains(header)
                if pending != nil { abortTransaction(retry: true, mediaFailure: deliveryFailed) }
                else if deliveryFailed && canRefresh(header) { requestReference(header) }
                else { requestRecovery(mediaFailure: deliveryFailed) }
                reassembledAtPeer.removeAll()
            }
        }
    }

    private func receiveFeedback(_ feedback: MediaFeedback, viaControl: Bool = false) {
        guard feedback.header.stream == cache?.stream,
              let targetHeader = cache?.frameHeader(for: feedback.header.frameID) else { return }
        let udp = (transaction?.stream == targetHeader.stream ? transaction?.path : active?.path) == .udp
        if viaControl, udp, feedback.kind != .decoded { return }
        if feedback.kind == .decoded, feedback.header == targetHeader, targetHeader.isIDR, targetHeader.frameID == 1,
           transaction?.fast == true, transaction?.stream == targetHeader.stream {
            progress.feedback = SessionClock.now
            commitFastHostTransaction()
            return
        }
        var accepted = feedback
        if feedback.kind == .nack {
            let submitted = originalSubmittedCounts[targetHeader] ?? 0
            // A range crossing the submitted prefix is a speculative tail.
            // Clipping it would retransmit originals still in flight ahead
            // of the rest of the frame. Keep independent, exposed holes.
            let ranges = feedback.missingRanges.filter { Int($0.first) + Int($0.count) <= submitted }
            guard !ranges.isEmpty, let filtered = try? MediaFeedback(kind: .nack, header: targetHeader, missingRanges: ranges) else { return }
            // Its delivery time now includes a repair round trip, which is loss rather than queueing.
            deliverySentAt.removeValue(forKey: targetHeader)
            accepted = filtered
        }
        if accepted.header == targetHeader {
            progress.feedback = SessionClock.now
            if accepted.kind == .nack { progress.repair = progress.feedback }
            if accepted.kind == .expired { progress.expired = progress.feedback }
        }
        if !(viaControl && udp), feedback.kind == .reassembled || feedback.kind == .decoded,
           let sent = deliverySentAt.removeValue(forKey: feedback.header) {
            deliveryEstimator.add(max(0, SessionClock.now - sent.at - sent.paced), at: SessionClock.now)
            if udp, feedback.kind == .reassembled, sent.mediaAt >= schedulingClock.lastGapAt {
                let observed = min(1.0, max(0, mediaTime - sent.mediaAt - sent.paced - sent.queued))
                if observed > udpDeliveryRoundTrip {
                    observedDeliveryRoundTrip = (observed, sent.mediaAt, mediaTime)
                    refreshHostFrameWindow()
                    if udpPeer != nil, SessionClock.uptime - lastPingAt >= 0.05 { sendPing() }
                }
            }
        }
        if feedback.kind == .reassembled, feedback.header == targetHeader,
           reassembledAtPeer.insert(feedback.header).inserted {
            discardQueued(feedback.header)
        }
        if feedback.kind == .decoded, !viaControl, canLimitDecodeWindow,
           let backlog = cache?.decodeBacklog(for: feedback.header) {
            let wasLimited = decodeWindow.limited
            decodeWindow.observe(delay: backlog.delay, depth: backlog.depth, framesPerSecond: settings.framesPerSecond, at: mediaTime)
            if wasLimited != decodeWindow.limited { refreshHostFrameWindow() }
        }
        let events = cache?.handle(accepted, estimatedRoundTrip: udpDeliveryRoundTrip) ?? []
        if case .retransmit(let fragments)? = events.first {
            // Count only eligible, paced repairs. Repeated NACKs for the same
            // in-flight fragment must not increase protection on every packet.
            let now = SessionClock.now
            lastHostNackAt = now
            recentNackEvents.removeAll { now - $0.at > 5.0 }
            if recentNackEvents.count < 128 { recentNackEvents.append((now, fragments.count)) }
        }
        handleSendEvents(events)
    }

    private func sendTailProbes() {
        guard let probes = cache?.tailProbes(estimatedRoundTrip: udpDeliveryRoundTrip), !probes.isEmpty else { return }
        // A paced frame the viewer never reported is loss, and its delivery time now includes the probe.
        lastHostNackAt = SessionClock.now
        for case .retransmit(let fragments) in probes {
            if let header = fragments.first?.header { deliverySentAt.removeValue(forKey: header) }
        }
        handleSendEvents(probes)
    }

    private func sendFeedback(_ feedback: MediaFeedback) {
        guard side == .viewer else { return }
        let path = transaction?.path ?? active?.path
        if path == .udp {
            var data = Data([4]); data.append(feedback.encode()); sendDatagram(data)
            if feedback.kind == .decoded, feedback.header != lastReliableDecodeReceipt {
                pendingReliableDecodeReceipt = feedback
            }
        } else { control.send(Message(.mediaFeedback, feedback.encode())) }
    }

    private func sendReliableDecodeReceipt(now: TimeInterval) {
        guard !reliableDecodeReceiptInFlight, let feedback = pendingReliableDecodeReceipt,
              now >= nextReliableDecodeReceiptAt else { return }
        pendingReliableDecodeReceipt = nil
        guard feedback.header.stream == expectedStream, (transaction?.path ?? active?.path) == .udp else { return }
        // UDP continues to carry per-frame feedback and repair requests. A delayed
        // uplink cannot hide already decoded video from the sender's timeout.
        lastReliableDecodeReceipt = feedback.header
        nextReliableDecodeReceiptAt = now + 0.05
        reliableDecodeReceiptInFlight = true
        control.send(Message(.mediaFeedback, feedback.encode())) { [weak self] _ in
            self?.queue.async { [weak self] in self?.reliableDecodeReceiptInFlight = false }
        }
    }

    private func requestRecovery(mediaFailure: Bool = false) {
        guard negotiated, !stopped, !paused, !configurationSuspended, transaction == nil, pendingReliableSwitch == nil,
              SessionClock.now - requestedRecoveryAt >= 0.25 else { return }
        resetReferenceAttempt()
        requestedRecoveryAt = SessionClock.now
        diagnostics?.recordValue(.mediaRecovery, 1, kind: .mediaFrame)
        if side == .viewer {
            if mediaFailure, let active, active.path == .udp, interruptedStream != active.stream {
                interruptedStream = active.stream
                interruptedRecovery = UDPRecoveryWindow(now: mediaTime)
                let actions = policy.mediaInterrupted(epoch: policy.epoch, now: mediaTime)
                if !actions.isEmpty { handleActions(actions); return }
            }
            if active?.path == .udp, policy.targetPath == .udp {
                if udpVerified { beginSwitch(.udp, cause: .recovery) }
                else if udpAvailable, udpPeer != nil {
                    retryAt = SessionClock.now + 0.3; retryPath = .udp
                } else { beginReliableSwitch(cause: .recovery) }
            } else { beginReliableSwitch(cause: .recovery) }
        } else if let active {
            sendControl(MediaControl(.recover, sessionID: active.stream.sessionID,
                transportEpoch: active.stream.transportEpoch, codecEpoch: active.stream.codecEpoch,
                mediaFailure: relayRoutingNegotiated && mediaFailure ? true : nil))
        }
    }

    private func reliableDeliveryFailed() {
        guard side == .viewer, relayRoutingNegotiated, !stopped, !paused, !configurationSuspended else { return }
        reliableDeliveryFailures += 1
        if udpEnabled, udpAvailable, !alternateRequested, let prepareAlternateDatagramPath {
            alternateRequested = true
            prepareAlternateDatagramPath { [weak self] endpoint in
                self?.queue.async { [weak self] in
                    guard let self, !self.stopped, self.alternateEndpoint == nil,
                          let endpoint, !endpoint.host.isEmpty, endpoint.port > 0 else { return }
                    self.alternateEndpoint = endpoint
                    self.alternateProbePending = true
                }
            }
        }
        if reliableDeliveryFailures >= 3, !reliableFailureNotified {
            reliableFailureNotified = true
            onReliablePathFailure?()
        }
    }

    private func enqueue(
        _ fragments: [MediaFragment],
        repair: Bool = false,
        parity: MediaFrameParity? = nil,
        fecBlocks: [(descriptor: BlockFECPlanner.BlockDescriptor, shards: [MediaFrameFECShard])] = []
    ) {
        guard !fragments.isEmpty else { return }
        let kindByte: UInt8 = repair && viewerAcceptsMarkedRepairs ? Self.repairedFragmentKind : 3
        let encodedParity: Data? = parity.map { value in
            let payload = value.encode()
            var data = Data(capacity: 1 + payload.count)
            data.append(Self.parityDatagramKind)
            data.append(payload)
            return data
        }
        let shardCount = fecBlocks.reduce(0) { $0 + $1.shards.count }
        let bytes = fragments.reduce(0) { $0 + 1 + MediaFragment.encodedHeaderBytes + $1.payload.count }
            + (encodedParity?.count ?? 0)
            + shardCount * (1 + MediaFrameFECShard.encodedHeaderBytes + MediaFragment.maximumPayloadBytes)
        guard bytes <= 32 * 1024 * 1024 - pendingDatagramBytes else { requestRecovery(); return }
        var encoded: [Datagram] = []
        encoded.reserveCapacity(fragments.count + (encodedParity == nil ? 0 : 1) + shardCount)
        let striped = !repair && interleavedFEC && fecBlocks.count > 1
        func appendOriginal(_ fragment: MediaFragment, prefix: Int) {
            var data = Data(capacity: 1 + MediaFragment.encodedHeaderBytes + fragment.payload.count)
            let kind = striped ? Self.interleavedFragmentKind : kindByte
            data.append(referenceFrame == fragment.header ? kind | Self.referenceFlag : kind)
            data.append(fragment.encode())
            encoded.append(Datagram(header: fragment.header, fragmentIndex: fragment.fragmentIndex, data: data, repair: repair,
                                    completesOriginals: !repair && prefix == Int(fragment.fragmentCount), submittedPrefix: prefix))
        }
        func appendParity(_ shard: MediaFrameFECShard) {
            var data = Data([Self.blockFECDatagramKind])
            data.append(shard.encode())
            encoded.append(Datagram(header: shard.header, fragmentIndex: nil, data: data, repair: false))
        }
        if striped {
            for item in BlockFECPlanner.interleave(fecBlocks.map(\.descriptor)) {
                switch item {
                case .original(let index, let prefix): appendOriginal(fragments[index], prefix: prefix)
                case .parity(let block, let shard): appendParity(fecBlocks[block].shards[shard])
                }
            }
        } else {
            var block = 0
            for (index, fragment) in fragments.enumerated() {
                appendOriginal(fragment, prefix: index + 1)
                if block < fecBlocks.count {
                    let descriptor = fecBlocks[block].descriptor
                    if index + 1 == descriptor.start + descriptor.dataCount {
                        fecBlocks[block].shards.forEach(appendParity)
                        block += 1
                    }
                }
            }
        }
        if let parity, let encodedParity {
            encoded.append(Datagram(header: parity.header, fragmentIndex: nil, data: encodedParity, repair: false))
        }
        pendingDatagramBytes += bytes
        if repair, datagramOffset < pendingDatagrams.count {
            if datagramOffset > 0 {
                pendingDatagrams.removeFirst(datagramOffset)
                datagramOffset = 0
            }
            let frameID = fragments[0].header.frameID
            let insertAt = pendingDatagrams.firstIndex { !$0.repair || $0.header.frameID > frameID } ?? pendingDatagrams.count
            pendingDatagrams.insert(contentsOf: encoded, at: insertAt)
        } else {
            pendingDatagrams.append(contentsOf: encoded)
        }
        pumpDatagrams()
    }

    // Charge fragment headers and parity against the same wire budget.
    public static func udpPacingBytesPerSecond(megabits: Int) -> Double {
        VideoSendPacing(megabits: megabits).bytesPerSecond
    }

    public static func udpPacingBurstBytes(megabits: Int) -> Double {
        udpPacingBurstBytes(rate: udpPacingBytesPerSecond(megabits: megabits))
    }

    private static func udpPacingBurstBytes(rate: Double) -> Double {
        min(32_768.0, max(Double(MediaFragment.maximumDatagramBytes + 1) * 4, rate * 0.008))
    }

    /// Time the pacer needs for a frame and the parity shards sent with it.
    public static func udpPacingSpan(payloadBytes: Int, megabits: Int, parityShards: Int = 0) -> TimeInterval {
        udpPacingSpan(payloadBytes: payloadBytes, rate: udpPacingBytesPerSecond(megabits: megabits), parityShards: parityShards)
    }

    private static func udpPacingSpan(payloadBytes: Int, rate: Double, parityShards: Int) -> TimeInterval {
        guard payloadBytes > 0 else { return 0 }
        let fragments = max(1, (payloadBytes + MediaFragment.maximumPayloadBytes - 1) / MediaFragment.maximumPayloadBytes)
        let wireBytes = payloadBytes + fragments * (1 + MediaFragment.encodedHeaderBytes)
            + max(0, parityShards) * (1 + MediaFrameFECShard.encodedHeaderBytes + MediaFragment.maximumPayloadBytes)
        return Double(wireBytes) / rate
    }

    private var bytesPerSecond: Double {
        if settings.relayVideoKbpsV1 != nil { return VideoSendPacing(settings: settings).bytesPerSecond }
        // A metered relay drops packets above its burst allowance. After a failed
        // opening IDR, retry without the burst multiplier and
        // reserve 10% of the video target for DTLS overhead and other traffic.
        if retryRelayKeyframeAtTargetRate, transaction?.path == .udp {
            return Double(max(1, settings.megabits)) * 125_000 * 0.9
        }
        if tracksLowRatePacing, let rate = lowRatePacing.ceiling(megabits: settings.megabits, at: mediaTime) {
            return rate
        }
        return Self.udpPacingBytesPerSecond(megabits: settings.megabits)
    }

    private func accountForSlowerPacing(from oldRate: Double) {
        guard side == .host, transaction == nil, active?.path == .udp, udpVerified,
              !paused, !configurationSuspended, pendingDatagramBytes > 0, let cache else { return }
        let rate = bytesPerSecond
        guard rate < oldRate else { return }
        // Walk only on a real rate drop. Count local data and parity still
        // ahead of each original, never peer-requested retransmissions.
        var remaining = 0
        for packet in pendingDatagrams.dropFirst(datagramOffset) where !packet.repair && packet.header.stream == cache.stream {
            remaining += packet.data.count
            if packet.completesOriginals {
                cache.pacingSlowed(packet.header, remainingBytes: remaining, from: oldRate, to: rate)
            }
        }
    }

    private static let videoBacklogThreshold: TimeInterval = 0.10

    private var videoSendBacklog: TimeInterval? {
        guard !paused, !configurationSuspended, !recoveryHold, transaction == nil else { return nil }
        if active?.path == .udp { return udpVerified ? Double(pendingDatagramBytes) / bytesPerSecond : nil }
        guard !negotiated || active != nil else { return nil }
        let peer = active?.path == .tcp ? videoPeer : control
        guard let peer else { return nil }
        return Double(peer.queuedSendBytes) / VideoSendPacing(settings: settings).bytesPerSecond
    }

    private func noteVideoSendBacklog() {
        // Start from a prediction frame waiting behind earlier sends. Its own size and startup IDRs
        // cannot start the brake. Keep checking if the sender runs out of frame credits.
        guard onVideoSendBacklog != nil, !videoBacklogLimited, videoBacklogSince == nil,
              let backlog = videoSendBacklog, backlog >= Self.videoBacklogThreshold else { return }
        videoBacklogSince = SessionClock.now
    }

    private func checkVideoSendBacklog(now: TimeInterval) {
        guard let notify = onVideoSendBacklog, videoBacklogSince != nil || videoBacklogLimited else { return }
        let backlog = videoSendBacklog
        if videoBacklogLimited {
            if let backlog {
                guard backlog <= 0.035 else { videoBacklogDrainedAt = nil; return }
                let drainedAt = videoBacklogDrainedAt ?? now
                videoBacklogDrainedAt = drainedAt
                guard now - drainedAt >= 1 else { return }
            }
            videoBacklogDrainedAt = nil
            videoBacklogLimited = false
            notify(false)
        } else if let since = videoBacklogSince {
            guard let backlog, backlog >= Self.videoBacklogThreshold else { videoBacklogSince = nil; return }
            guard now - since >= 0.05 else { return }
            videoBacklogSince = nil
            videoBacklogLimited = true
            notify(true)
        }
    }

    private func pumpDatagrams() {
        guard !stopped, !paused, let peer = udpPeer, udpVerified else { return }
        defer {
            // Reopen on the last pacing tick even if no ACK is due.
            if (pacingWindowLimited || settings.megabits <= 2), pacingWindowLimited != needsPacingLimit {
                refreshHostFrameWindow()
            }
        }
        let now = SessionClock.now, burst = Self.udpPacingBurstBytes(rate: bytesPerSecond)
        pacingCredit = min(burst, pacingCredit + max(0, now - pacingUpdatedAt) * bytesPerSecond)
        pacingUpdatedAt = now
        while datagramOffset < pendingDatagrams.count {
            guard hostAllowsSensitiveTraffic?() ?? true else {
                clearDatagrams()
                return
            }
            if timedFragments, !pendingDatagrams[datagramOffset].repair, pendingDatagrams[datagramOffset].fragmentIndex != nil,
               pacingCredit >= Double(pendingDatagrams[datagramOffset].data.count) {
                lastOriginalStamp = max(lastOriginalStamp + 1, UInt64(max(0, SessionClock.uptime - sequenceOrigin) * 1_000_000))
                MediaFragment.stampOriginal(&pendingDatagrams[datagramOffset].data, microseconds: lastOriginalStamp)
            }
            let item = pendingDatagrams[datagramOffset]
            if item.header.stream != transaction?.stream && item.header.stream != active?.stream {
                pendingDatagramBytes -= item.data.count; datagramOffset += 1; continue
            }
            guard pacingCredit >= Double(item.data.count) else {
                schedulePacing(after: max(0.0002, (Double(item.data.count) - pacingCredit) / bytesPerSecond))
                return
            }
            guard sendDatagram(item.data, using: peer, repair: item.repair) else { schedulePacing(after: 0.001); return }
            if tracksLowRatePacing { lowRatePacing.sentVideo(at: mediaTime) }
            if !item.repair, item.submittedPrefix > 0 {
                originalSubmittedCounts[item.header] = max(originalSubmittedCounts[item.header] ?? 0, item.submittedPrefix)
            }
            if item.completesOriginals {
                cache?.originalsSubmitted(item.header, feedbackBudget: udpPredictionFeedbackBudget)
            }
            pacingCredit -= Double(item.data.count); pendingDatagramBytes -= item.data.count; datagramOffset += 1
        }
        pendingDatagrams.removeAll(keepingCapacity: true); datagramOffset = 0
    }

    private func schedulePacing(after delay: TimeInterval) {
        if datagramOffset >= 256 {
            pendingDatagrams.removeFirst(datagramOffset)
            datagramOffset = 0
        }
        guard !pacingScheduled else { return }
        pacingScheduled = true
        if let pacingTimer {
            pacingTimer.schedule(deadline: .now() + delay, leeway: .microseconds(200))
            return
        }
        let generation = pacingGeneration
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        timer.setEventHandler { [weak self] in
            guard let self, generation == self.pacingGeneration else { return }
            self.pacingScheduled = false; self.pumpDatagrams()
        }
        timer.schedule(deadline: .now() + delay, leeway: .microseconds(200))
        pacingTimer = timer; timer.resume()
    }

    private func scheduleReceiverPoll() {
        guard side == .viewer, !stopped, !paused, !configurationSuspended,
              let delay = receiver?.nextPollDelay, delay <= 0.045 else { return }
        let wait = max(0.0005, delay)
        let targetDue = SessionClock.uptime + wait
        if pollScheduled, targetDue + 0.0005 >= pollDueAt { return }
        pollScheduled = true
        pollDueAt = targetDue
        if let pollTimer {
            pollTimer.schedule(deadline: .now() + wait, leeway: .microseconds(300))
            return
        }
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        timer.setEventHandler { [weak self] in
            guard let self, !self.stopped else { return }
            self.pollScheduled = false
            self.pollDueAt = .infinity
            guard self.side == .viewer, !self.paused, !self.configurationSuspended else { return }
            self.observeLocalScheduling()
            self.handleReceiveEvents(self.receiver?.poll() ?? [])
            self.scheduleReceiverPoll()
        }
        timer.schedule(deadline: .now() + wait, leeway: .microseconds(300))
        pollTimer = timer; timer.resume()
    }

    private func clearDatagrams() {
        lowRatePacing = LowRateUDPPacing()
        resetReferenceAttempt()
        pacingGeneration &+= 1
        pacingTimer?.cancel(); pacingTimer = nil; pacingScheduled = false
        pollTimer?.cancel(); pollTimer = nil; pollScheduled = false; pollDueAt = .infinity
        pendingDatagrams.removeAll(); datagramOffset = 0; pendingDatagramBytes = 0
        pacingCredit = 0; pacingUpdatedAt = SessionClock.now
        originalSubmittedCounts.removeAll()
        if (decodeWindowEnabled || pacingWindowLimited) && !stopped {
            decodeWindow = MediaDecodeWindow()
            refreshHostFrameWindow()
        }
    }

    private func discardQueued(_ header: MediaFrameHeader) {
        pendingDatagrams = pendingDatagrams.dropFirst(datagramOffset).filter { $0.header != header }
        datagramOffset = 0
        pendingDatagramBytes = pendingDatagrams.reduce(0) { $0 + $1.data.count }
        if pacingWindowLimited && !needsPacingLimit { refreshHostFrameWindow() }
    }

    @discardableResult
    private func sendDatagram(_ data: Data, using peer: BoundedDatagramPeer? = nil, repair: Bool = false) -> Bool {
        guard let target = peer ?? udpPeer else { return false }
        let meter = control.trafficMeter
        let relayed = udpRelayed
        return target.send(data) { [weak self] success in
            guard success else { return }
            let sentBytes = UInt64(data.count)
            meter.record(sentBytes: sentBytes)
            self?.diagnostics?.recordValue(.mediaDatagramSentBytes, data.count, kind: .mediaFrame)
            if repair { self?.diagnostics?.recordValue(.mediaRepairBytes, data.count, kind: .mediaFrame) }
            self?.onBytes?(data.count)
            self?.onChannelTraffic?(.mediaUDP, sentBytes, 0)
            self?.onDatagramChannelTraffic?(relayed, sentBytes, 0)
        }
    }

    private func observeLocalScheduling() {
        if let gap = schedulingClock.observe(uptime: SessionClock.uptime) {
            lowRatePacing = LowRateUDPPacing()
            udpJitter.reset()
            datagramTrend = MediaDatagramTrend()
            onMediaSchedulingGap?(gap)
        }
    }

    private var hasDeliveryFailureEvidence: Bool { !schedulingClock.hasRecentGap }

    private func startInitialVideoIfReady(now: TimeInterval) {
        if initialDatagramRelayed, udpAvailable {
            if policy.phase == .probingUDP {
                // Keep the probe alive after the startup timeout. A slow relay
                // can still take over after the first reliable frame.
                if videoBound, mediaTime >= relayHandshakeDeadline {
                    relayHandshakeDeadline = .infinity
                    beginReliableSwitch(cause: .relayHandshakeTimeout)
                }
                return
            }
            if policy.targetPath == .udp {
                // A pause or configuration change may have aborted the first IDR.
                if udpVerified { beginSwitch(.udp, cause: .retry) }
                return
            }
            if policy.probeID == nil, let reason = policy.lastReason, reason == .probeFailed || reason == .probeTimeout {
                beginReliableSwitch(cause: .policy(reason))
                return
            }
        }
        if policy.probeID == nil, (videoBound && !udpAvailable || now >= fallbackAt) {
            beginReliableSwitch(cause: .initial)
        }
    }

    private func tick() {
        guard !stopped else { return }
        observeLocalScheduling()
        let uptime = SessionClock.uptime
        let now = SessionClock.now
        if let pending = transaction, pending.awaitingUDPVerification, mediaTime - pending.started >= 0.35 {
            abortTransaction(retry: true, failure: .timeout)
        } else if let pending = transaction, (pending.path != .udp || side == .host),
                  deliveryTime(for: pending.path) - pending.started > MediaBufferLimits.transactionLifetime {
            let header = MediaFrameHeader(stream: pending.stream, frameID: 1, isIDR: true)
            abortTransaction(retry: true, mediaFailure: pending.path != .udp && hasDeliveryFailureEvidence && pending.frameSubmitted && pending.stage == .producing && !reassembledAtPeer.contains(header), failure: .timeout)
        }
        if side == .host { checkVideoSendBacklog(now: now) }
        else if reliableInputNegotiated {
            perform(reliableInputSender.tick(now: now, datagramsAvailable: reliableInputDatagramsAvailable, roundTrip: roundTrip))
        }
        guard negotiated, !paused, !configurationSuspended else { return }
        if let referenceDeadline, mediaTime >= referenceDeadline {
            resetReferenceAttempt()
            requestRecovery(mediaFailure: true)
        }
        let pongAge = mediaTime - max(lastPongAt, livenessResumedAt)
        if udpPeer != nil {
            let interval = transaction?.awaitingLiveness == true ? Self.fastRequestInterval
                : MediaDatagramChallenges.keepaliveInterval(activeUDP: udpVerified && active?.path == .udp,
                                                             pongAge: pongAge, roundTrip: roundTrip)
            if uptime - lastPingAt >= interval { sendPing() }
        }
        if side == .viewer, let pending = transaction, pending.fast, pending.path == .udp, !pending.hostReady,
           pending.stage == .ready, receiver?.pendingFrameCount == 0, pending.requestSends < Self.maximumFastRequests,
           uptime - pending.requestSentAt >= Self.fastRequestInterval { sendFastRequest() }
        if side == .host, udpVerified, pongAge >= 1 {
            udpVerified = false
            refreshInteractiveDatagramAvailability()
            udpPeer?.close("媒体路径保活超时")
        }
        if side == .viewer {
            // Do not interrupt a TCP keyframe transaction when the binding arrives late.
            if waitingForDatagramPath, transaction == nil, pendingReliableSwitch == nil,
               retryAt == 0, initialDatagramPathReady?() == true {
                waitingForDatagramPath = false
                udpAvailable = true
            }
            if alternateProbePending, pendingReliableSwitch == nil, transaction == nil, policy.probeID == nil {
                let actions = policy.probeAlternateRoute(now: mediaTime)
                if !actions.isEmpty {
                    alternateProbePending = false; alternateRetryDeferred = retryAt > 0
                    retryAt = 0; retryPath = nil
                    retireDatagramPath()
                    handleActions(actions)
                }
            }
            if udpAvailable, pendingReliableSwitch == nil {
                if initialDatagramRelayed, transaction == nil, udpVerified, policy.probeID != nil,
                   lastPongAt > 0, mediaTime - lastPongAt < 1 {
                    promoteVerifiedProbe()
                }
                handleActions(policy.tick(now: mediaTime, allowTrialTimeout: false))
                if let started = udpRecoveryStartedAt, policy.targetPath == .udp {
                    // A complete picture awaiting decode/commit is no longer a delivery stall.
                    let pending = transaction
                    let receiving = pending?.path == .udp && pending?.stream == receiver?.stream
                    let ready = pending.map { $0.stage == .ready && (!$0.fast || $0.hostReady) } ?? true
                    let blocked = ready && pending?.heldFrame == nil && decoding.isEmpty
                        && interruptedRecovery?.expired(now: mediaTime, roundTrip: udpDeliveryRoundTrip,
                                                       progress: receiving ? receiver?.recoveryProgress : nil) == true
                    if blocked || mediaTime - started >= MediaPathPolicy.udpRecoveryBudget {
                        handleActions(policy.mediaRecoveryTimedOut(now: mediaTime))
                    }
                }
            }
            if transaction == nil, now >= retryAt {
                if let cause = pendingReliableSwitch {
                    beginReliableSwitch(cause: cause)
                } else if retryAt > 0 {
                    if retryPath == .udp, !udpVerified, udpPeer != nil {
                        retryAt = now + 0.1
                        return
                    }
                    let retry = retryPath
                    retryAt = 0; retryPath = nil
                    if retry == .udp, udpVerified { beginSwitch(.udp, cause: .retry) }
                    else { beginReliableSwitch(cause: .retry) }
                } else if active == nil {
                    startInitialVideoIfReady(now: now)
                }
            }
            handleReceiveEvents(receiver?.poll() ?? [])
            sendReliableDecodeReceipt(now: now)
            let sustained = datagramTrend.poll(now: now) && udpVerified && active?.path == .udp && transaction == nil
            if now - sampleStartedAt >= 1 || sustained {
                collectLoss()
                let duration = min(5, now - sampleStartedAt)
                let localNetwork = reportLocalNetwork()
                // Control heartbeats arrive every five seconds; each counts only in the window it arrived in, so
                // one delayed heartbeat cannot stand for several windows of local delay. Never reuse an old route's
                // UDP RTT, or the initial 10 ms estimate, as evidence that the current video path is healthy.
                var measuredRoundTrip = controlRoundTrip.flatMap { $0.at >= sampleStartedAt ? $0.milliseconds : nil }
                let isActiveUDP = (transaction?.path ?? active?.path) == .udp && udpVerified
                if isActiveUDP, lastPongAt > 0, mediaTime - lastPongAt < 1 {
                    measuredRoundTrip = max(measuredRoundTrip ?? 0, roundTrip * 1_000)
                }
                let windowJitter = udpJitter.takeWindowMilliseconds()
                let sample = MediaPathSample(duration: duration,
                    mediaActive: now - lastVideoAt < 1, networkSamples: samplePackets, decodedFrames: sampleFrames,
                    lossFraction: sampleSettledFragments >= MediaLossWindow.minimumFragments
                        ? Double(sampleLostFragments) / Double(sampleSettledFragments) : nil,
                    jitterMilliseconds: isActiveUDP && samplePackets > 0 ? windowJitter : nil,
                    queueMilliseconds: samplePackets > 0 ? sampleWaitMilliseconds : nil,
                    encodeMilliseconds: sampleEncode.mean, decodeMilliseconds: sampleDecode.mean,
                    frameBudgetMilliseconds: 1000 / Double(settings.framesPerSecond),
                    deliveryMilliseconds: sampleDeliveryMilliseconds,
                    receivedMegabits: Double(sampleBytes) * 8 / duration / 1_000_000,
                    isLocalNetwork: localNetwork, roundTripMilliseconds: measuredRoundTrip, mappedTransfer: sampleMappedTransfer,
                    sustainedDatagramPressure: sustained)
                let actions = policy.observe(sample, epoch: policy.epoch, now: mediaTime)
                if localNetwork || (!sampleDirectReduction && !actions.contains(where: { if case .reduceLoad = $0 { return true }; return false })) { onSample?(sample) }
                // A UDP trial that has not committed yet is when loss explains a fallback, so follow
                // the path currently receiving video rather than only the committed one.
                onDatagramLoss?((transaction?.path ?? active?.path) == .udp ? lossWindow.fraction(at: now) : nil)
                handleActions(actions)
                sampleStartedAt = now; samplePackets = 0; sampleFrames = 0; sampleWaitMilliseconds = 0
                sampleBytes = 0; sampleSettledFragments = 0; sampleLostFragments = 0; sampleDeliveryMilliseconds = nil
                sampleMappedTransfer = nil
                sampleEncode = MediaComputeTiming(); sampleDecode = MediaComputeTiming()
                sampleDirectReduction = false
            }
        } else {
            if decodeWindowEnabled, decodeWindow.expire(at: mediaTime, outstanding: cache?.pendingFrameCount ?? 0)
                || (decodeWindow.limited && !canLimitDecodeWindow) {
                refreshHostFrameWindow()
            }
            handleSendEvents(cache?.expire() ?? [])
            sendTailProbes()
            if now - sampleStartedAt >= 1 {
                let delivery = deliveryEstimator.takeWindow(at: now).map { min(60_000, $0) }
                if let delivery { onVideoDeliveryDelay?(delivery) }
                if let identifier = sessionID {
                    var mapped: MappedTransferState?
                    if hasRecentMappedPayload?() == true {
                        let waited = waitingCreditStream != nil && waitingCreditStream == active?.stream && transaction == nil
                        mapped = waited ? .waitingForVideoCredit : .transferring
                    }
                    let encode = sampleEncode.mean.flatMap { $0 <= 10_000 ? $0 : nil }
                    if encode != nil || delivery != nil || mapped != nil {
                        sendControl(MediaControl(.stats, sessionID: identifier, encodeMilliseconds: encode ?? 0,
                                                 deliveryMilliseconds: delivery, encodeIdle: encode == nil ? true : nil,
                                                 mappedTransfer: mapped))
                    }
                }
                waitingCreditStream = nil
                sampleStartedAt = now; sampleEncode = MediaComputeTiming(); sampleDecode = MediaComputeTiming()
            }
        }
        pumpDatagrams()
    }

    private func handleActions(_ actions: [MediaPathAction], localNetwork: Bool? = nil) {
        guard side == .viewer, !stopped else { return }
        for action in actions {
            switch action {
            case .beginProbe:
                trace(.probeStarted, path: .udp, cause: .policy(policy.phase == .probingRecovery ? .recoveryProbe : .initialProbe))
                startUDP(); if udpPeer != nil { sendPing() }
            case .cancelProbe:
                if let reason = policy.lastReason, reason == .probeFailed || reason == .probeTimeout {
                    if !policy.paused {
                        trace(.probeFailed, path: .udp, cause: .policy(reason), retry: policy.nextRecoveryAt.map { $0 - mediaTime })
                    }
                    retireDatagramPath()
                }
                // A failed alternate resumes the reliable retry it deferred, so delivery failures stay bounded.
                if alternateRetryDeferred, !paused {
                    alternateRetryDeferred = false
                    if policy.targetPath == .tcp, transaction == nil { retryAt = SessionClock.now; retryPath = nil }
                }
            case .selectPath(let path, _, let reason):
                if path == .tcp, let deadline = policy.nextRecoveryAt {
                    trace(.retryScheduled, path: .udp, cause: .policy(reason), retry: deadline - mediaTime)
                }
                if path == .tcp, reason == .noPong { retireDatagramPath() }
                if transaction != nil { abortTransaction(retry: false) }
                else { retryAt = 0; retryPath = nil }
                if path == .udp { beginSwitch(.udp, cause: .policy(reason)) }
                else {
                    udpRecoveryStartedAt = nil
                    interruptedRecovery = nil
                    beginReliableSwitch(cause: .policy(reason))
                }
            case .reduceLoad(let bottleneck): reportReduction(bottleneck, localNetwork: localNetwork)
            case .retryUDP:
                // The lower quality requested with this failure reaches the host before the fresh keyframe.
                if transaction != nil { abortTransaction(retry: false) }
                trace(.retryScheduled, path: .udp, cause: .retry, retry: MediaPathPolicy.udpRetryDelay)
                retryAt = SessionClock.now + MediaPathPolicy.udpRetryDelay; retryPath = .udp
            case .restartSession: control.close("媒体传输代次已耗尽，请重新连接", retryable: true)
            }
        }
    }

    @discardableResult
    private func reportLocalNetwork(_ failedRoute: Bool? = nil) -> Bool {
        let local = failedRoute ?? localNetworkClassification(transaction?.path ?? active?.path ?? .shared)
            ?? transaction?.localNetwork ?? active?.localNetwork ?? false
        if failedRoute == nil {
            if transaction != nil { transaction?.localNetwork = local }
            else if active != nil { active?.localNetwork = local }
        }
        if reportedLocalNetwork != local {
            reportedLocalNetwork = local
            onLocalNetwork?(local)
        }
        return local
    }

    private func localNetworkClassification(_ path: Path) -> Bool? {
        switch path {
        case .udp: return udpRelayed ? (udpDirectPeer && udpDirectLocalLAN) : udpPeer?.localNetworkClassification
        case .tcp: return initialDatagramRelayed ? false : videoPeer?.localNetworkClassification
        case .shared: return initialDatagramRelayed ? false : control.localNetworkClassification
        }
    }

    private func reportReduction(_ cause: MediaBottleneck, localNetwork: Bool? = nil) {
        // A closed connection may no longer have a NWPath. Keep the failed epoch's known classification;
        // every new transaction starts from its own connection, including switches to a relay.
        let local = reportLocalNetwork(localNetwork ?? transaction?.localNetwork ?? active?.localNetwork)
        // LAN reductions require sustained latency samples; a decoder or delivery failure alone must
        // neither lower the chosen ceiling nor hide the latency window from that policy.
        if !local { sampleDirectReduction = true }
        onReduceLoad?(cause)
    }

    private func retireDatagramPath() {
        let previous = udpPeer
        udpPeer = nil; udpVerified = false; receivedChallenge = false; challenges.clear(); lastPongAt = 0
        udpDirectPeer = false; udpDirectLocalLAN = false
        observedDeliveryRoundTrip = nil
        refreshInteractiveDatagramAvailability()
        udpJitter.reset()
        previous?.close("媒体路径失活，需要重新握手")
        clearDatagrams()
        onDatagramPathRetired?(); alternateEndpoint?.retire?()
    }

    private func sendControl(_ value: MediaControl) {
        do { control.send(try value.message()) }
        catch { control.close("媒体控制参数无效") }
    }

    private func transactionControl(_ operation: MediaControl.Operation, _ value: Transaction, mediaFailure: Bool? = nil) -> MediaControl {
        MediaControl(operation, sessionID: value.stream.sessionID, transactionID: value.id,
            transportEpoch: value.stream.transportEpoch, codecEpoch: value.stream.codecEpoch, path: value.path.rawValue,
            mediaFailure: mediaFailure, fast: operation == .prepare && value.fast ? true : nil,
            switchCause: operation == .prepare ? value.cause?.diagnosticCode : nil)
    }

    private func sendTransaction(_ operation: MediaControl.Operation, _ value: Transaction, mediaFailure: Bool? = nil) {
        sendControl(transactionControl(operation, value, mediaFailure: mediaFailure))
    }

    // Counts of a reassembler that is about to be replaced still belong to the current window.
    private func collectLoss(abandoning: Bool = false) {
        if abandoning { receiver?.abandon() }
        guard let counts = receiver?.takeFragmentCounts() else { return }
        lossWindow.add(settled: counts.settled, lost: counts.lost, at: SessionClock.now)
        sampleSettledFragments += counts.settled; sampleLostFragments += min(counts.lost, counts.settled)
    }

    private func randomBytes(_ count: Int) throws -> Data {
        var bytes = Data(count: count)
        let status = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!) }
        guard status == errSecSuccess else { throw DeskError.invalid("无法生成媒体会话凭据") }
        return bytes
    }

    private func stateLabel(_ path: Path) -> String {
        if path == .udp, udpRelayed { return "中继 UDP 视频" }
        switch path { case .udp: return "UDP 视频"; case .tcp: return "TCP 视频"; case .shared: return "TCP 兼容模式" }
    }

    private func recordDuration(_ metric: PerformanceMetric, seconds: TimeInterval, identifier: UInt64? = nil) {
        guard seconds.isFinite, seconds >= 0, let value = Int(exactly: (seconds * 1_000_000).rounded()) else { return }
        diagnostics?.recordValue(metric, value, kind: .mediaFrame, identifier: identifier)
    }

    private func trace(_ phase: MediaPathDiagnostic.Phase, _ pending: Transaction,
                       failure: MediaPathDiagnostic.Failure? = nil, retry: TimeInterval? = nil) {
        trace(phase, path: pending.path, epoch: pending.stream.transportEpoch, cause: pending.cause,
              failure: failure, retry: retry)
    }

    private func trace(_ phase: MediaPathDiagnostic.Phase, path: Path, epoch: UInt32? = nil,
                       cause: MediaSwitchCause? = nil, failure: MediaPathDiagnostic.Failure? = nil,
                       retry: TimeInterval? = nil) {
        guard let onPathDiagnostic, let sessionID else { return }
        let now = SessionClock.now
        func age(_ at: TimeInterval?) -> Int? { MediaPathDiagnostic.milliseconds(at.map { now - $0 }) }
        let relay = path == .udp && (udpRelayed || initialDatagramRelayed)
        var loss = lossWindow
        onPathDiagnostic(MediaPathDiagnostic(
            connectionID: MediaPathDiagnostic.connectionID(for: sessionID), phase: phase,
            epoch: epoch, path: path, relayedUDP: relay, directPeer: relay && udpDirectPeer,
            samePath: phase == .requested && active?.path == path,
            cause: cause, failure: failure, retryMilliseconds: MediaPathDiagnostic.milliseconds(retry),
            retryAttempt: retry != nil && policy.recoveryAttempt > 0 ? policy.recoveryAttempt : nil,
            pongAge: age(progress.pong), videoAge: age(lastVideoAt > 0 ? lastVideoAt : nil),
            decodeAge: age(lastDecodedAt), feedbackAge: age(progress.feedback),
            repairAge: age(progress.repair), expiredAge: age(progress.expired),
            incompleteRepair: receiver?.hasIncompleteRepair == true,
            settledFragments: sampleSettledFragments, lostFragments: sampleLostFragments,
            lossPermille: loss.fraction(at: now).map { Int(($0 * 1000).rounded()) }))
    }

    private func recordTransport(_ pending: Transaction) {
        trace(.committed, pending)
        let path = pending.path
        diagnostics?.recordValue(.mediaTransport, path == .udp ? 1 : path == .tcp ? 2 : 3, kind: .mediaFrame)
    }

    private static func isBulk(_ kind: MessageKind) -> Bool {
        [.clipboardBegin, .clipboardEntry, .clipboardChunk, .clipboardEnd,
         .clipboardReceipt, .clipboardCancel, .clipboardManifest, .clipboardPull].contains(kind)
    }

    private func releaseHostDatagramListener() {
        guard let listener = udpListener else { return }
        udpListener = nil
        if let retireHostDatagramListener { retireHostDatagramListener(listener) }
        else { listener.cancel() }
    }

    deinit {
        for complete in configurationWaiters.values { complete() }
        releaseHostDatagramListener()
        timer?.cancel(); pacingTimer?.cancel(); pathMonitor?.cancel(); udpPeer?.close(); videoPeer?.close(); bulkPeer?.close()
        for peer in pendingAuxiliary.values { peer.close() }
        for peer in pendingDatagramPeers.values { peer.close() }
    }
}
