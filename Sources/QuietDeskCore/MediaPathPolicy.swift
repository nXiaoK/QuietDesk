import Foundation

private let mediaPolicyTimeTolerance: TimeInterval = 0.000_001

public enum MediaPath: String, Codable, Sendable {
    case tcp, udp
}

public enum MediaBottleneck: String, Sendable {
    case network, encoder, decoder
}

public enum MediaPathReason: String, CaseIterable, Sendable {
    case initialProbe, recoveryProbe, probeTimeout, probeFailed, noPong, mediaTimeout, networkDegraded, epochExhausted
}

// Why the viewer moved video to another path. Diagnostic logs keep only the stable numeric code.
public enum MediaSwitchCause: Equatable, Sendable {
    case initial, recovery, retry, auxiliaryClosed, relayHandshakeTimeout, invalidDatagram
    case policy(MediaPathReason)

    /// Unknown peer codes have no effect on the local policy.
    public init?(diagnosticCode: Int) {
        let cases: [Self] = [.initial, .recovery, .retry, .auxiliaryClosed, .relayHandshakeTimeout, .invalidDatagram]
        guard let cause = (cases + MediaPathReason.allCases.map(Self.policy)).first(where: { $0.diagnosticCode == diagnosticCode })
        else { return nil }
        self = cause
    }

    public var diagnosticCode: Int {
        switch self {
        case .initial: return 1
        case .recovery: return 2
        case .retry: return 3
        case .auxiliaryClosed: return 4
        case .relayHandshakeTimeout: return 5
        case .invalidDatagram: return 6
        case .policy(let reason):
            switch reason {
            case .initialProbe: return 10
            case .recoveryProbe: return 11
            case .probeTimeout: return 12
            case .probeFailed: return 13
            case .noPong: return 14
            case .mediaTimeout: return 15
            case .networkDegraded: return 16
            case .epochExhausted: return 17
            }
        }
    }
}

public enum MediaPathAction: Equatable, Sendable {
    case beginProbe(id: UUID, timeout: TimeInterval)
    case cancelProbe(id: UUID)
    case selectPath(MediaPath, epoch: UInt32, reason: MediaPathReason)
    case reduceLoad(MediaBottleneck)
    case restartSession(reason: MediaPathReason)
    // Abandon the current UDP attempt and start a fresh keyframe on UDP after udpRetryDelay.
    case retryUDP
    // The viewer has another outer route for the same authenticated UDP flow.
    case tryRelay(MediaPathReason, interrupted: Bool)
}

public enum MediaNetworkCondition: Equatable, Sendable {
    case severe, congested, healthy
}

// Compute load is the mean over one sample window. One slow keyframe, or a frame queued behind a burst
// of earlier ones, is latency rather than evidence that the codec cannot keep up with the frame rate.
public struct MediaComputeTiming: Sendable {
    private var total: Double = 0
    private var count = 0
    public init() {}
    public var mean: Double? { count > 0 ? total / Double(count) : nil }
    public mutating func add(_ milliseconds: Double) {
        guard milliseconds.isFinite, milliseconds >= 0 else { return }
        total += milliseconds; count += 1
    }
}

// Require two adjacent, populated quarter-seconds. A single slow picture or
// one burst of loss must not stand for sustained congestion on a quiet desktop.
package struct MediaDatagramTrend {
    private var started: TimeInterval?
    private var settled = 0, lost = 0, delayed = 0
    private var previousLoss = false, previousDelay = false
    package init() {}

    package mutating func record(settled: Int, lost: Int) {
        self.settled += settled
        self.lost += lost
    }

    package mutating func record(queueMilliseconds: Double) {
        if queueMilliseconds >= 20 { delayed += 1 }
    }

    package mutating func poll(now: TimeInterval) -> Bool {
        guard let started else { self.started = now; return false }
        guard now - started >= 0.25 else { return false }
        defer { self.started = now; settled = 0; lost = 0; delayed = 0 }
        let populated = now - started < 0.5 && settled >= MediaLossWindow.minimumFragments
        let loss = populated && Double(lost) >= Double(settled) * MediaPathSample.corroboratedLoss
        let delay = populated && delayed >= 2
        defer { previousLoss = loss; previousDelay = delay }
        return (loss && previousLoss) || (delay && previousDelay)
    }
}

// A local measurement window, not a report trusted directly from the other endpoint.
public struct MediaPathSample: Sendable {
    public let duration: TimeInterval
    public let sustainedDatagramPressure: Bool
    public let mediaActive: Bool
    public let mappedTransfer: MappedTransferState?
    public let networkSamples: Int
    public let decodedFrames: Int
    public let lossFraction: Double?
    public let jitterMilliseconds: Double?
    public let queueMilliseconds: Double?
    public let encodeMilliseconds: Double?
    public let decodeMilliseconds: Double?
    public let frameBudgetMilliseconds: Double
    // Host-measured growth of frame delivery time over its recent minimum (TCP and UDP alike).
    public let deliveryMilliseconds: Double?
    // Video payload actually received in this window, used to tell a filled link from a quiet screen.
    public let receivedMegabits: Double?
    // Classified from the active transport route; a low RTT alone does not identify a local network.
    public let isLocalNetwork: Bool
    public let roundTripMilliseconds: Double?

    public init(duration: TimeInterval, mediaActive: Bool, networkSamples: Int, decodedFrames: Int,
                lossFraction: Double? = nil, jitterMilliseconds: Double? = nil, queueMilliseconds: Double? = nil,
                encodeMilliseconds: Double? = nil, decodeMilliseconds: Double? = nil,
                frameBudgetMilliseconds: Double = 1_000 / 60, deliveryMilliseconds: Double? = nil,
                receivedMegabits: Double? = nil, isLocalNetwork: Bool = false, roundTripMilliseconds: Double? = nil,
                mappedTransfer: MappedTransferState? = nil, sustainedDatagramPressure: Bool = false) {
        self.sustainedDatagramPressure = sustainedDatagramPressure
        self.mappedTransfer = mappedTransfer
        self.duration = duration; self.mediaActive = mediaActive
        self.networkSamples = networkSamples; self.decodedFrames = decodedFrames
        self.lossFraction = lossFraction; self.jitterMilliseconds = jitterMilliseconds
        self.queueMilliseconds = queueMilliseconds; self.encodeMilliseconds = encodeMilliseconds
        self.decodeMilliseconds = decodeMilliseconds; self.frameBudgetMilliseconds = frameBudgetMilliseconds
        self.deliveryMilliseconds = deliveryMilliseconds; self.receivedMegabits = receivedMegabits
        self.isLocalNetwork = isLocalNetwork; self.roundTripMilliseconds = roundTripMilliseconds
    }

    var isValid: Bool {
        guard duration.isFinite, duration > 0, duration <= 5, networkSamples >= 0, decodedFrames >= 0,
              frameBudgetMilliseconds.isFinite, frameBudgetMilliseconds > 0 else { return false }
        for value in [lossFraction, jitterMilliseconds, queueMilliseconds, encodeMilliseconds, decodeMilliseconds,
                      deliveryMilliseconds, receivedMegabits, roundTripMilliseconds] {
            if let value, !value.isFinite || value < 0 { return false }
        }
        return lossFraction.map { $0 <= 1 } ?? true
    }

    private var hasDatagramEvidence: Bool {
        networkSamples >= 8 && (lossFraction != nil || jitterMilliseconds != nil || queueMilliseconds != nil)
    }

    var hasNetworkEvidence: Bool { hasDatagramEvidence || deliveryMilliseconds != nil }

    /// A codec this much slower than the frame interval is overloaded. One just over it only delivers a few
    /// frames fewer than the cap, and the margin keeps measurement noise from reading as overload.
    public static let computeMargin = 1.1

    /// Time per frame of the slower codec: the host encodes one frame at a time, and decode time leaves out
    /// queueing behind earlier frames, so 1000 / this is the frame rate both sustain.
    public var computeMilliseconds: Double? {
        switch (encodeMilliseconds, decodeMilliseconds) {
        case let (encode?, decode?): return max(encode, decode)
        case let (encode, decode): return encode ?? decode
        }
    }

    /// Loss this high breaks frames faster than repair restores them.
    public static let heavyLoss = 0.10
    /// Below that, loss counts as congestion only together with growing delay.
    public static let corroboratedLoss = 0.03

    /// Loss in a window with enough datagrams to trust it.
    public var measuredLoss: Double? { hasDatagramEvidence ? lossFraction : nil }

    var bottleneck: MediaBottleneck? {
        // Delivery growth survives a simultaneous compute bottleneck. A queue or loss alone does not:
        // the path may lose that much at any bitrate, while the codec time is measured.
        if (deliveryMilliseconds ?? 0) >= 150 { return .network }
        // The slower codec is the one named, so the time per frame reported with it is its own.
        if let computeMilliseconds, computeMilliseconds >= frameBudgetMilliseconds * Self.computeMargin {
            return (decodeMilliseconds ?? 0) > (encodeMilliseconds ?? 0) ? .decoder : .encoder
        }
        if hasDatagramEvidence, (queueMilliseconds ?? 0) >= 60 || (lossFraction ?? 0) >= Self.heavyLoss { return .network }
        return nil
    }

    // Short subwindows distinguish persistent UDP pressure from an isolated
    // spike. Coarse windows retain the conservative delivery-growth thresholds.
    public var networkCondition: MediaNetworkCondition? {
        guard hasNetworkEvidence else { return nil }
        let loss = measuredLoss ?? 0
        let queue = hasDatagramEvidence ? queueMilliseconds ?? 0 : 0
        let delivery = deliveryMilliseconds ?? 0
        let delayed = delivery >= 80 || queue >= 60
        if delivery >= 500 || (loss >= Self.heavyLoss && delayed) { return .severe }
        if hasDatagramEvidence && sustainedDatagramPressure { return .congested }
        if delivery >= 150 || queue >= 120 || (loss >= Self.corroboratedLoss && delayed) { return .congested }
        return delayed ? nil : .healthy
    }

    /// Any sign of stress on the video path, including loss and jitter that quality adaptation
    /// tolerates. Background transfers sharing the path yield on it.
    public var showsPathStress: Bool {
        guard hasNetworkEvidence else { return false }
        if (deliveryMilliseconds ?? 0) >= 150 { return true }
        guard hasDatagramEvidence else { return false }
        return sustainedDatagramPressure || (lossFraction ?? 0) >= Self.corroboratedLoss || (queueMilliseconds ?? 0) >= 120 || (jitterMilliseconds ?? 0) >= 30
    }
}

// Host side: time from handing a non-keyframe to the transport until the viewer reports it reassembled.
// Growth over the recent minimum is queueing somewhere on the path.
public struct MediaDeliveryEstimator: Sendable {
    public static let baselineSpan: TimeInterval = 30
    private var recent: [(at: TimeInterval, seconds: TimeInterval)] = []
    private var window: [TimeInterval] = []

    public init() {}

    public mutating func add(_ seconds: TimeInterval, at now: TimeInterval) {
        guard seconds.isFinite, seconds >= 0, seconds < 60, now.isFinite else { return }
        window.append(seconds)
        recent.append((now, seconds))
        if recent.count > 4_096 { recent.removeFirst(recent.count - 4_096) }
    }

    /// Mean delivery in this window above the 30-second minimum, in milliseconds; nil with fewer than three frames.
    public mutating func takeWindow(at now: TimeInterval) -> Double? {
        defer { window.removeAll() }
        recent.removeAll { now - $0.at > Self.baselineSpan }
        guard window.count >= 3, let floor = recent.map(\.seconds).min() else { return nil }
        return max(0, window.reduce(0, +) / Double(window.count) - floor) * 1_000
    }

    public mutating func reset() { recent.removeAll(); window.removeAll() }
}

// Viewer side: smoothed variation of consecutive authenticated UDP round-trip measurements.
public struct MediaJitterEstimator: Sendable {
    private var previousSeconds: TimeInterval?
    private var smoothedSeconds: Double = 0
    private var hasEstimate = false
    private var windowSamples = 0

    public init() {}

    public mutating func observeRoundTrip(_ seconds: TimeInterval) {
        guard seconds.isFinite, seconds >= 0, seconds < 10 else { return }
        if let previous = previousSeconds {
            let delta = abs(seconds - previous)
            smoothedSeconds = hasEstimate ? smoothedSeconds + (delta - smoothedSeconds) / 4 : delta * 0.5
            hasEstimate = true
            windowSamples += 1
        }
        previousSeconds = seconds
    }

    // RTT variation includes both directions. Add half to the local reorder
    // budget, independently of when the diagnostics window is consumed.
    package var reorderDelay: TimeInterval {
        min(0.015, 0.003 + smoothedSeconds * 0.5)
    }

    public mutating func takeWindowMilliseconds() -> Double? {
        defer { windowSamples = 0 }
        guard hasEstimate, windowSamples > 0 else { return nil }
        return smoothedSeconds * 1_000
    }

    public mutating func reset() {
        previousSeconds = nil
        smoothedSeconds = 0
        hasEstimate = false
        windowSamples = 0
    }
}

/// Only for an interruption of committed UDP video. The initial trial and configuration
/// changes keep their own budgets. Count distinct usable data, including FEC repairs.
package struct UDPRecoveryWindow {
    private let started: TimeInterval
    private var advanced: TimeInterval
    private var received = 0

    package init(now: TimeInterval) {
        started = now
        advanced = now
    }

    package mutating func expired(now: TimeInterval, roundTrip: TimeInterval,
                                  progress: (received: Int, total: Int)?) -> Bool {
        let rtt = min(0.5, max(0.02, roundTrip))
        let elapsed = now - started
        guard let progress else {
            // Includes the retry gap after a failed transmission. Pongs do not count.
            return elapsed >= max(0.45, 4 * rtt + 0.15)
        }
        if progress.received >= progress.total { return false }
        if progress.received > received {
            received = progress.received
            advanced = now
        }
        // Allow the last repair round on a nearly complete frame. A single trickle
        // of fragments cannot hold the viewer on a frozen picture indefinitely.
        let close = progress.received * 10 >= progress.total * 9
        let idle = max(0.20, 2 * rtt + 0.05) + (close ? rtt : 0)
        let limit = max(1.1, 5 * rtt + 0.3) + (close ? max(0.2, 2 * rtt) : 0)
        return elapsed >= limit || (elapsed >= max(0.4, 3 * rtt) && now - advanced >= idle)
    }
}

// Only fresh echoes to this recovery probe count. A burst of delayed responses,
// a single working size or one lucky large packet cannot displace reliable video.
package struct RelayRecoveryEvidence: Sendable {
    static let minimumObservation: TimeInterval = 1.6
    private static let sampleLifetime: TimeInterval = 1.5
    private let started: TimeInterval
    private var lastFullAt: TimeInterval = -.infinity
    private(set) var observedSmallOnly = false
    var checkReturnAt: TimeInterval?
    private var replies: [(sent: TimeInterval, received: TimeInterval, full: Bool)] = []

    package init(now: TimeInterval) { started = now }

    package mutating func record(sent: TimeInterval, received: TimeInterval, full: Bool) {
        guard sent >= started, received >= sent, received - sent < 1 else { return }
        // The first full reply may arrive between two small pings. Check
        // the previous samples as of send time so a delayed echo cannot
        // extend the small-only period past the observation threshold.
        let fullAfterSmallOnly = full && !observedSmallOnly && smallOnly(at: sent)
        // A late, authenticated full reply cannot promote a new path by
        // itself, but it still rules out a small-only path.
        if full { lastFullAt = max(lastFullAt, received) }
        if let last = replies.last {
            guard sent > last.sent, received >= last.received else { return }
            if received - last.received > 0.65 { replies.removeAll(keepingCapacity: true) }
        }
        replies.removeAll { received - $0.received > Self.sampleLifetime }
        if replies.count == 32 { replies.removeFirst() }
        replies.append((sent, received, full))
        if !observedSmallOnly {
            observedSmallOnly = full ? fullAfterSmallOnly : smallOnly(at: received)
        }
    }

    private func sustained(at now: TimeInterval) -> Bool {
        guard replies.count >= 3, let first = replies.first, let last = replies.last else { return false }
        return now >= last.received && now - last.received <= 0.45
            && last.sent - first.sent >= 0.6 && last.received - first.received >= 0.6
    }

    package func ready(at now: TimeInterval) -> Bool {
        sustained(at: now) && replies.lazy.filter(\.full).prefix(2).count == 2
    }

    func smallOnly(at now: TimeInterval) -> Bool {
        now - started >= Self.minimumObservation && now - lastFullAt > Self.sampleLifetime && sustained(at: now)
    }
}

// One coordinator owns this value and executes its actions. A selection is only a request;
// the coordinator confirms a new epoch after its first complete keyframe has decoded.
public struct MediaPathPolicy: Sendable {
    public enum Phase: String, Sendable {
        case legacyTCP, initialTCP, probingUDP, trialUDP, udp, switchingTCP, tcpTrial, tcp, probingRecovery, stopped
    }

    public private(set) var phase: Phase
    public private(set) var targetPath: MediaPath = .tcp
    public private(set) var activePath: MediaPath? = .tcp
    public private(set) var epoch: UInt32
    public private(set) var probeID: UUID?
    public private(set) var recoveryAttempt = 0
    public private(set) var paused = false
    public private(set) var lastReason: MediaPathReason?
    public private(set) var nextRecoveryAt: TimeInterval?
    private var lastNow: TimeInterval
    private var lastObservationAt: TimeInterval
    private var probeDeadline: TimeInterval?
    private var selectionStartedAt: TimeInterval?
    private var lastPongAt: TimeInterval?
    private var udpSelectedAt: TimeInterval?
    private var relayRecovery = false
    private var relayCommittedAt: TimeInterval?
    private var relayInterruptionAt: TimeInterval?
    private var recoveryEvidence: RelayRecoveryEvidence?
    private var regularRecoveryAt: TimeInterval?
    private var trialDuration: TimeInterval = 0
    private var trialHasFrame = false
    private var pausedAt: TimeInterval?
    private var resumeProbeIsInitial: Bool?
    private var alternateProbeUsed = false
    // Failed candidate keyframes get lower-quality UDP retries before TCP. Interruptions after
    // a successful commit have their own bounded budget, so intermittent IDRs cannot hide broken playback.
    public static let udpMediaFailureLimit = 3
    public static let udpRetryDelay: TimeInterval = 1
    private static let udpTrialFrameTimeout: TimeInterval = 2
    static let udpRecoveryBudget = Double(udpMediaFailureLimit) * (udpTrialFrameTimeout + udpRetryDelay)
    public private(set) var udpMediaFailures = 0
    // A usable IDR does not prove that the following reference chain survives. Keep a separate,
    // bounded window of actual playback delivery failures across successful same-path recoveries.
    private var udpInterruptions: [TimeInterval] = []
    private let initialProbeTimeout: TimeInterval

    public init(capable: Bool, now: TimeInterval, initialEpoch: UInt32 = 0, initialProbeTimeout: TimeInterval = 1.5) {
        phase = capable ? .initialTCP : .legacyTCP
        epoch = initialEpoch
        lastNow = now.isFinite ? now : 0
        lastObservationAt = lastNow
        self.initialProbeTimeout = initialProbeTimeout.isFinite ? min(5, max(1.5, initialProbeTimeout)) : 1.5
    }

    public mutating func tick(now: TimeInterval) -> [MediaPathAction] {
        tick(now: now, allowTrialTimeout: true)
    }

    // A TCP fallback can leave the outer P2P mapping untouched. Keep its
    // availability separate from the single relay attempt for this outage.
    package var hasDirectMediaBridge = false
    private var relayTrialUsed = false
    package var directMediaCanUseRelay: Bool { hasDirectMediaBridge && !relayTrialUsed }

    // Sample existing pings after an interruption of committed P2P video.
    // First use them to check the retry, then watch for a change after TCP
    // takes over. Ordinary playback sends no extra probes.
    package var checkingDirectRetry: Bool {
        !paused && activePath == .udp && targetPath == .udp && directMediaCanUseRelay
            && recoveryEvidence != nil
    }

    package var checkingDirectReturn: Bool {
        !paused && targetPath == .tcp && phase != .probingRecovery
            && hasDirectMediaBridge && recoveryEvidence != nil
    }

    package mutating func stalledDirectRetry(now: TimeInterval) -> [MediaPathAction] {
        guard checkingDirectRetry, udpMediaFailures == Self.udpMediaFailureLimit - 1,
              recoveryEvidence?.smallOnly(at: now) == true else { return [] }
        return mediaRecoveryTimedOut(now: now, interrupted: true)
    }

    // A failed direct video path can keep answering small pings throughout
    // TCP playback. Check the bridge's cached relay reply on fresh echoes
    // until it is available, leaving time to verify the new destination.
    package func shouldRecheckRelay(id: UUID, now: TimeInterval) -> Bool {
        guard phase == .probingRecovery, probeID == id, !paused, now >= lastNow,
              activePath == .tcp, hasDirectMediaBridge, let deadline = probeDeadline else { return false }
        return deadline - now >= RelayRecoveryEvidence.minimumObservation
            && recoveryEvidence?.smallOnly(at: now) == true
    }

    package mutating func enableRelayRecovery() { relayRecovery = true }

    package mutating func resetRecoveryEvidence(now: TimeInterval) {
        recoveryEvidence = phase == .probingRecovery && relayRecovery ? RelayRecoveryEvidence(now: now) : nil
    }

    package mutating func recoveryEcho(sent: TimeInterval, received: TimeInterval, full: Bool) {
        guard !paused, phase == .probingRecovery || checkingDirectRetry || checkingDirectReturn else { return }
        recoveryEvidence?.record(sent: sent, received: received, full: full)
    }

    mutating func tick(now: TimeInterval, allowTrialTimeout: Bool) -> [MediaPathAction] {
        guard accept(now), phase != .legacyTCP, phase != .stopped, !paused else { return [] }
        if phase == .initialTCP { return beginProbe(initial: true, now: now) }
        if let probeDeadline, now >= probeDeadline, let probeID {
            return probeFailed(id: probeID, now: now, reason: .probeTimeout)
        }
        if targetPath == .udp, let lastPongAt, now - lastPongAt >= 1 {
            return fallBack(now: now, reason: .noPong)
        }
        if allowTrialTimeout, phase == .trialUDP, !trialHasFrame, let selectionStartedAt, now - selectionStartedAt >= Self.udpTrialFrameTimeout {
            return udpMediaFailed(now: now, abandonAttempt: true)
        }
        if phase == .tcp || phase == .tcpTrial, let nextRecoveryAt {
            if now >= nextRecoveryAt { return beginProbe(initial: false, now: now) }
            if checkingDirectReturn, let evidence = recoveryEvidence, let due = evidence.checkReturnAt, now >= due {
                if now - due > 5 {
                    recoveryEvidence = nil
                } else if evidence.observedSmallOnly, evidence.ready(at: now) {
                    // An actual change of reachability earns one early check.
                    // Its echoes never replace fresh proof or a decoded keyframe.
                    regularRecoveryAt = nextRecoveryAt
                    return beginProbe(initial: false, now: now)
                }
            }
        }
        return []
    }

    // The relay answered on time, but promoting it would cancel the first
    // reliable picture. Only a fresh authenticated pong keeps this candidate
    // alive while that transaction finishes. Never revive an expired probe.
    package mutating func holdVerifiedProbeForFirstTCPFrame(id: UUID, now: TimeInterval) {
        guard accept(now), !paused, phase == .probingUDP, id == probeID,
              let deadline = probeDeadline, now < deadline else { return }
        probeDeadline = max(deadline, now + 1)
    }

    public mutating func probeSucceeded(id: UUID, now: TimeInterval) -> [MediaPathAction] {
        guard accept(now), !paused, id == probeID, let deadline = probeDeadline, now < deadline else { return [] }
        let initial = phase == .probingUDP
        guard initial || phase == .probingRecovery else { return [] }
        if !initial, relayRecovery, recoveryEvidence?.ready(at: now) != true { return [] }
        guard advanceEpoch() else { return [.cancelProbe(id: id), .restartSession(reason: .epochExhausted)] }
        probeID = nil; probeDeadline = nil; nextRecoveryAt = nil; udpMediaFailures = 0
        regularRecoveryAt = nil; recoveryEvidence = nil
        udpInterruptions.removeAll()
        targetPath = .udp; phase = .trialUDP
        selectionStartedAt = now; lastPongAt = now; udpSelectedAt = now
        lastObservationAt = now
        resetEvidence(); trialHasFrame = false
        lastReason = initial ? .initialProbe : .recoveryProbe
        return [.cancelProbe(id: id), .selectPath(.udp, epoch: epoch, reason: lastReason!)]
    }

    public mutating func probeFailed(id: UUID, now: TimeInterval) -> [MediaPathAction] {
        probeFailed(id: id, now: now, reason: .probeFailed)
    }

    // Only the coordinator's first, delivery-failure-backed alternate route may bypass
    // the direct route's cooldown. Subsequent probes retain the normal backoff.
    public mutating func probeAlternateRoute(now: TimeInterval) -> [MediaPathAction] {
        guard accept(now), !paused, !alternateProbeUsed, targetPath == .tcp, probeID == nil,
              [.initialTCP, .tcp, .tcpTrial, .switchingTCP].contains(phase) else { return [] }
        alternateProbeUsed = true
        return beginProbe(initial: false, now: now)
    }

    public mutating func receivedPong(epoch: UInt32, now: TimeInterval) {
        guard accept(now), phase != .stopped, self.epoch == epoch, targetPath == .udp else { return }
        lastPongAt = now
    }

    mutating func mediaConfigurationChanged(now: TimeInterval) {
        guard accept(now), phase != .stopped else { return }
        udpInterruptions.removeAll()
        if targetPath == .udp || checkingDirectReturn { recoveryEvidence = nil }
    }

    // The coordinator calls this only after an actual media attempt fails. A capture
    // preparation rejection is not evidence that the network path cannot carry media.
    public mutating func mediaFailed(epoch: UInt32, now: TimeInterval) -> [MediaPathAction] {
        mediaFailed(epoch: epoch, now: now, receivedFullFragment: nil)
    }

    package mutating func mediaFailed(epoch: UInt32, now: TimeInterval, receivedFullFragment: Bool?) -> [MediaPathAction] {
        guard accept(now), !paused, self.epoch == epoch, targetPath == .udp,
              phase == .trialUDP || phase == .udp else { return [] }
        // The recovery probe passed, but no full video fragment arrived.
        // Restore the reliable picture before further trials.
        if relayRecovery, activePath == .tcp, phase == .trialUDP, lastReason == .recoveryProbe,
           receivedFullFragment == false {
            return fallBack(now: now, reason: .mediaTimeout)
        }
        if relayRecovery, activePath == .udp, directMediaCanUseRelay, udpMediaFailures == 0, recoveryEvidence == nil {
            recoveryEvidence = RelayRecoveryEvidence(now: now)
        }
        return udpMediaFailed(now: now, abandonAttempt: false)
    }

    package mutating func mediaRecoveryTimedOut(now: TimeInterval, interrupted: Bool,
                                                 reason: MediaPathReason = .mediaTimeout) -> [MediaPathAction] {
        guard accept(now), !paused, phase != .stopped else { return [] }
        return fallBack(now: now, reason: reason, interrupted: interrupted)
    }

    // During TCP playback the host still closes a silent DTLS peer. Discard our
    // half before the next probe, without touching a handshake already in flight.
    package mutating func expireIdleRelay(pongAge: TimeInterval, now: TimeInterval) -> Bool {
        guard pongAge.isFinite, pongAge >= 1, !paused, targetPath == .tcp,
              phase == .switchingTCP || phase == .tcpTrial || phase == .tcp, accept(now) else { return false }
        if let failed = relayInterruptionAt, now - failed <= 1 {
            scheduleEarlyRecovery(now: now, reason: .noPong)
        }
        relayInterruptionAt = nil
        return true
    }

    // Called once when delivery of the committed UDP reference chain fails, not for configuration,
    // decode failures or unsuccessful initial keyframes. Three interruptions within ten seconds
    // request reliable video; isolated loss still gets a same-path recovery and quality adaptation.
    public mutating func mediaInterrupted(epoch: UInt32, now: TimeInterval) -> [MediaPathAction] {
        guard accept(now), !paused, self.epoch == epoch, targetPath == .udp, activePath == .udp,
              phase == .trialUDP || phase == .udp else { return [] }
        udpInterruptions.removeAll { now - $0 > 10 }
        if let last = udpInterruptions.last, now - last < 0.25 { return [] }
        udpInterruptions.append(now)
        if relayRecovery, directMediaCanUseRelay, recoveryAttempt == 0, recoveryEvidence == nil {
            recoveryEvidence = RelayRecoveryEvidence(now: now)
        }
        guard udpInterruptions.count >= 3 else { return [] }
        udpInterruptions.removeAll()
        return fallBack(now: now, reason: .networkDegraded)
    }

    // The coordinator already lowered quality for a failure it reported; a silent trial needs both.
    private mutating func udpMediaFailed(now: TimeInterval, abandonAttempt: Bool) -> [MediaPathAction] {
        udpMediaFailures += 1
        guard udpMediaFailures < Self.udpMediaFailureLimit else {
            udpMediaFailures = 0
            return fallBack(now: now, reason: .mediaTimeout)
        }
        if phase == .trialUDP { selectionStartedAt = now + Self.udpRetryDelay }
        resetEvidence()
        return abandonAttempt ? [.reduceLoad(.network), .retryUDP] : [.retryUDP]
    }

    /// `path` carried the committed keyframe. A recovery committed on TCP while a UDP trial waits for its
    /// retry keeps the picture current, but it neither proves UDP nor clears UDP failures.
    @discardableResult
    public mutating func mediaBecameUsable(epoch: UInt32, path: MediaPath, now: TimeInterval) -> Bool {
        guard accept(now), !paused, phase != .stopped, self.epoch == epoch else { return false }
        guard path == targetPath else {
            // That recovery held the UDP retry back, so the retry's trial window starts no earlier than now.
            if phase == .trialUDP, !trialHasFrame, let started = selectionStartedAt { selectionStartedAt = max(started, now) }
            return false
        }
        if path == .udp {
            recoveryEvidence = nil
            udpMediaFailures = 0
            relayTrialUsed = false
        }
        if phase == .trialUDP {
            if relayRecovery, relayCommittedAt == nil { relayCommittedAt = now }
            activePath = .udp; trialHasFrame = true
            return true
        }
        if phase == .switchingTCP {
            recoveryEvidence?.checkReturnAt = now + 5
            activePath = .tcp; phase = .tcpTrial
            if relayRecovery, let deadline = nextRecoveryAt { nextRecoveryAt = max(deadline, now + 2) }
            selectionStartedAt = nil; lastObservationAt = now; trialDuration = 0
            return true
        }
        return false
    }

    public mutating func observe(_ sample: MediaPathSample, epoch: UInt32, now: TimeInterval) -> [MediaPathAction] {
        guard accept(now), !paused, phase != .legacyTCP, phase != .stopped, self.epoch == epoch,
              sample.isValid else { return [] }
        let elapsed = min(sample.duration, max(0, now - lastObservationAt))
        if now - lastObservationAt > sample.duration + 0.5 { resetEvidence() }
        lastObservationAt = now
        guard elapsed > 0 else { return [] }
        guard sample.mediaActive else { resetEvidence(); return [] }
        guard phase == .trialUDP || phase == .udp || phase == .tcpTrial || phase == .tcp else { return [] }
        let cause = sample.bottleneck
        // Compute pressure says nothing about the path. The quality policy lowers the load from the measured
        // codec time in the same sample; such a window only does not count toward a trial.
        if cause == .encoder || cause == .decoder { return [] }
        guard sample.hasNetworkEvidence else { return [] }
        // A congested path keeps its transport: the quality policy lowers the load instead, and only
        // failures to deliver video at all change the path.
        if cause == .network { trialDuration = 0; return [] }
        if phase == .trialUDP, trialHasFrame {
            trialDuration += elapsed
            if trialDuration + mediaPolicyTimeTolerance >= 5 { phase = .udp }
        } else if phase == .tcpTrial {
            trialDuration += elapsed
            if trialDuration + mediaPolicyTimeTolerance >= 5 { phase = .tcp }
        }
        return []
    }

    public mutating func setPaused(_ value: Bool, now: TimeInterval) -> [MediaPathAction] {
        guard accept(now), phase != .legacyTCP, phase != .stopped, paused != value else { return [] }
        paused = value; resetEvidence(); lastObservationAt = now
        udpInterruptions.removeAll()
        if value {
            pausedAt = now
            recoveryEvidence = nil
            relayInterruptionAt = nil
            if let id = probeID {
                resumeProbeIsInitial = phase == .probingUDP
                probeID = nil; probeDeadline = nil
                phase = resumeProbeIsInitial == true ? .initialTCP : .tcp
                return [.cancelProbe(id: id)]
            }
        } else {
            let duration = max(0, now - (pausedAt ?? now))
            if let nextRecoveryAt { self.nextRecoveryAt = nextRecoveryAt + duration }
            if let regularRecoveryAt { self.regularRecoveryAt = regularRecoveryAt + duration }
            if let relayCommittedAt { self.relayCommittedAt = relayCommittedAt + duration }
            if let selectionStartedAt { self.selectionStartedAt = selectionStartedAt + duration }
            if let udpSelectedAt { self.udpSelectedAt = udpSelectedAt + duration }
            if targetPath == .udp { lastPongAt = now }
            pausedAt = nil
            if let initial = resumeProbeIsInitial {
                resumeProbeIsInitial = nil
                return beginProbe(initial: initial, now: now)
            }
        }
        return []
    }

    public mutating func stop() -> [MediaPathAction] {
        guard phase != .stopped else { return [] }
        let action = probeID.map { MediaPathAction.cancelProbe(id: $0) }
        probeID = nil; probeDeadline = nil; nextRecoveryAt = nil; resumeProbeIsInitial = nil
        regularRecoveryAt = nil; relayCommittedAt = nil; recoveryEvidence = nil
        selectionStartedAt = nil; lastPongAt = nil; pausedAt = nil; udpSelectedAt = nil
        if epoch < .max { epoch += 1 }
        phase = .stopped; activePath = nil
        udpInterruptions.removeAll()
        resetEvidence()
        return action.map { [$0] } ?? []
    }

    private mutating func accept(_ now: TimeInterval) -> Bool {
        guard now.isFinite, now >= lastNow else { return false }
        lastNow = now
        return true
    }

    private mutating func beginProbe(initial: Bool, now: TimeInterval) -> [MediaPathAction] {
        let id = UUID(), timeout: TimeInterval = initial ? initialProbeTimeout : 5
        relayInterruptionAt = nil
        probeID = id; probeDeadline = now + timeout
        phase = initial ? .probingUDP : .probingRecovery
        resetRecoveryEvidence(now: now)
        lastObservationAt = now; resetEvidence()
        return [.beginProbe(id: id, timeout: timeout)]
    }

    private mutating func probeFailed(id: UUID, now: TimeInterval, reason: MediaPathReason) -> [MediaPathAction] {
        guard accept(now), !paused, id == probeID, phase == .probingUDP || phase == .probingRecovery else { return [] }
        probeID = nil; probeDeadline = nil; phase = .tcp
        lastReason = reason; recoveryEvidence = nil
        if let regularRecoveryAt {
            // An extra early check must not consume a second backoff step.
            nextRecoveryAt = max(regularRecoveryAt, now + 5)
            self.regularRecoveryAt = nil
        } else { scheduleRecovery(now: now) }
        resetEvidence(); trialHasFrame = false
        return [.cancelProbe(id: id)]
    }

    private mutating func fallBack(now: TimeInterval, reason: MediaPathReason, interrupted: Bool = false) -> [MediaPathAction] {
        guard targetPath == .udp else { return [] }
        if directMediaCanUseRelay, activePath == .udp, reason == .mediaTimeout || reason == .networkDegraded {
            relayTrialUsed = true
            udpInterruptions.removeAll()
            udpMediaFailures = 0
            return [.tryRelay(reason, interrupted: interrupted)]
        }
        guard advanceEpoch() else { return [.restartSession(reason: .epochExhausted)] }
        // Only UDP that lasted about five minutes earns a fresh backoff. A route that fails every
        // minute or so keeps escalating, instead of switching paths every 30 seconds forever.
        if let udpSelectedAt, now - udpSelectedAt + mediaPolicyTimeTolerance >= 300 { recoveryAttempt = 0 }
        udpSelectedAt = nil
        udpInterruptions.removeAll()
        targetPath = .tcp; phase = .switchingTCP
        selectionStartedAt = now; lastPongAt = nil; lastObservationAt = now
        lastReason = reason; scheduleRecovery(now: now); resetEvidence()
        // Only a missed relay rescue with the original P2P socket still
        // selected may keep sampling its normal pings during TCP playback.
        if reason != .mediaTimeout || activePath != .udp || !hasDirectMediaBridge || !relayTrialUsed || recoveryAttempt != 1 {
            recoveryEvidence = nil
        }
        // Only a previously committed, sustained relay route earns an earlier
        // background check. Keep the original cooldown after failed keyframes.
        if let committed = relayCommittedAt, now - committed >= 5 {
            if reason == .noPong || reason == .networkDegraded {
                scheduleEarlyRecovery(now: now, reason: reason)
            } else if interrupted, activePath == .udp {
                // The reference chain can time out before the one-second pong deadline.
                // Keep the normal cooldown unless this interruption also loses liveness.
                relayInterruptionAt = now
            }
        }
        relayCommittedAt = nil
        return [.selectPath(.tcp, epoch: epoch, reason: reason)]
    }

    private mutating func scheduleEarlyRecovery(now: TimeInterval, reason: MediaPathReason) {
        let delays: [TimeInterval] = reason == .noPong ? [5, 10, 20, 30] : [15, 30, 60, 120]
        regularRecoveryAt = nextRecoveryAt
        nextRecoveryAt = now + delays[recoveryAttempt - 1]
    }

    private mutating func advanceEpoch() -> Bool {
        guard epoch < .max else {
            _ = stop(); lastReason = .epochExhausted
            return false
        }
        epoch += 1
        return true
    }

    private mutating func scheduleRecovery(now: TimeInterval) {
        recoveryAttempt = min(4, recoveryAttempt + 1)
        nextRecoveryAt = now + [30.0, 60, 120, 300][recoveryAttempt - 1]
    }

    private mutating func resetEvidence() {
        trialDuration = 0
    }
}

/// The bitrate a video route settled at in its last session. A reconnect soon after, most often the
/// automatic one after a drop, starts there instead of the cautious default: a narrow path is not
/// overshot a second time, and a proven one does not climb again. Kept in memory only and short-lived:
/// the same target reached later, or from another network, proves nothing.
public struct MediaStartingBitrate: Sendable {
    public static let lifetime: TimeInterval = 10 * 60
    private var entries: [String: (megabits: Int, reducing: Bool, at: TimeInterval)] = [:]

    public init() {}

    /// `reducing` marks a session that ended below its settled bitrate, on its way down.
    public mutating func remember(_ megabits: Int, reducing: Bool, route: String, now: TimeInterval) {
        guard megabits > 0, now.isFinite else { return }
        entries = entries.filter { now - $0.value.at < Self.lifetime }
        if entries.count >= 32, entries[route] == nil, let oldest = entries.min(by: { $0.value.at < $1.value.at }) {
            entries.removeValue(forKey: oldest.key)
        }
        entries[route] = (megabits, reducing, now)
    }

    /// The starting cap for this route: its settled bitrate while fresh, otherwise the default. A session
    /// that ended while reducing may have met a path that got worse, so it never raises the default.
    public func maximum(route: String, fallback: Int, now: TimeInterval) -> Int {
        guard let entry = entries[route], now >= entry.at, now - entry.at < Self.lifetime else { return fallback }
        return entry.reducing ? min(entry.megabits, fallback) : entry.megabits
    }
}

/// The size setting a host's and viewer's codecs kept up with after a larger one proved too slow, with the
/// shape of the picture it was measured on (shorter edge over longer): an edge of another shape holds a
/// different number of pixels. Kept with the connection record, the pair's next session starts from it.
public struct SustainedVideoSize: Codable, Equatable, Sendable {
    public let longestEdge: Int
    public let aspect: Double
    /// The chosen 4:4:4 chroma was given up as well; the next session starts in 4:2:0.
    public let leftTrueColor: Bool
    /// How many times the 4:2:0 time per frame 4:4:4 took, when both were measured.
    public let trueColorCost: Double?
    /// Measured while the viewer preferred the picture size over the frame rate; the other preference
    /// gives up something else first, so it does not start from this.
    public let sharpnessFirst: Bool

    public init?(longestEdge: Int, aspect: Double, leftTrueColor: Bool = false, trueColorCost: Double? = nil,
                 sharpnessFirst: Bool = false) {
        guard StreamSettings.longestEdges.contains(longestEdge), aspect.isFinite, aspect > 0, aspect <= 1 else { return nil }
        self.longestEdge = longestEdge; self.aspect = aspect; self.leftTrueColor = leftTrueColor
        self.sharpnessFirst = sharpnessFirst
        self.trueColorCost = trueColorCost.flatMap { leftTrueColor && $0.isFinite && $0 >= 1 && $0 <= 16 ? $0 : nil }
    }

    private enum CodingKeys: String, CodingKey { case longestEdge, aspect, leftTrueColor, trueColorCost, sharpnessFirst }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guard let size = SustainedVideoSize(longestEdge: try values.decode(Int.self, forKey: .longestEdge),
                                            aspect: try values.decode(Double.self, forKey: .aspect),
                                            leftTrueColor: (try? values.decode(Bool.self, forKey: .leftTrueColor)) ?? false,
                                            trueColorCost: try? values.decode(Double.self, forKey: .trueColorCost),
                                            sharpnessFirst: (try? values.decode(Bool.self, forKey: .sharpnessFirst)) ?? false) else {
            throw DeskError.invalid("已保存的可持续画面尺寸无效")
        }
        self = size
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(longestEdge, forKey: .longestEdge)
        try values.encode(aspect, forKey: .aspect)
        if leftTrueColor { try values.encode(true, forKey: .leftTrueColor) }
        try values.encodeIfPresent(trueColorCost, forKey: .trueColorCost)
        if sharpnessFirst { try values.encode(true, forKey: .sharpnessFirst) }
    }
}

private extension StreamSettings {
    // Keep ladder steps integral, but compare traffic and pixel load with the negotiated rate.
    var videoMegabits: Double { Double(videoKbps) / 1_000 }
}

// Automatic recommendations change pending/effective settings, never the user's preferred ceiling.
// The coordinator serializes requests and confirms only settings actually applied by the host.
//
// Network adaptation is rate based: bitrate moves first in small steps, and the frame rate and then the
// longest edge drop only once the bitrate is too low to keep them sharp. Raising the bitrate needs healthy
// windows in which video actually filled a meaningful part of it, so a quiet screen never proves a level
// the path cannot carry. Compute pressure lowers the frame rate to what the codec sustains before the size.
//
// Loss without delay growth lowers the bitrate only when it is heavy or arrived with an upgrade still on
// probation. The first reduction for heavy loss is a probe: when the loss stays although less is sent
// and delivered, the path loses that much at any bitrate, so the previous settings return and that much
// loss is tolerated from then on instead of walking the quality down to its floor.
public struct MediaQualityPolicy: Sendable {
    // An upgrade reduced again within the probation window failed; each failure doubles the healthy
    // time needed before the next one, so an unsustainable level is not retried every few seconds.
    public static let initialUpgradeHold: TimeInterval = 10
    public static let maximumUpgradeHold: TimeInterval = 300
    /// A size compute pressure left waits `maximumUpgradeHold` before it is tried again. A retry the same
    /// pressure ends before the size carried frames for as long as that wait doubles it, up to this.
    public static let maximumSlowSizeHold: TimeInterval = 3_600
    // A bitrate step reaches the running encoder without a new keyframe, so it may be tried sooner.
    public static let initialBitrateHold: TimeInterval = 4
    public static let maximumBitrateHold: TimeInterval = 120
    public static let upgradeProbation: TimeInterval = 30
    /// Sustained zero-loss healthy decoded duration after which degraded resolution/FPS may step back up
    /// even when normal office/coding screen activity stays below half of the current bitrate target.
    public static let degradedPixelRecoveryHold: TimeInterval = 45
    /// Seconds of loss measurements after a loss probe applied that decide whether it helped.
    public static let lossTrialDuration: TimeInterval = 3
    /// Loss still at this share of what caused the probe did not respond to the lower bitrate.
    public static let unresponsiveLossShare = 0.7
    /// Tolerated loss fades over about this long once the path stops losing.
    public static let lossToleranceMemory: TimeInterval = 60
    /// Initial bitrate cap for non-LAN direct WAN targets before path capacity is proven.
    public static let wanDirectStartingMegabits = 20
    /// Initial bitrate cap for relayed targets, leaving headroom above Retina 60 fps readable floor.
    public static let relayStartingMegabits = 15

    /// True only for loopback, RFC1918/link-local/ULA LAN addresses, or local mDNS names.
    /// Public IPv4/IPv6, WAN domains, and CGNAT/overlay 100.64.0.0/10 start cautiously until RTT proves LAN.
    public static func isLikelyLocalHost(_ address: String) -> Bool {
        var host = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        if let zone = host.firstIndex(of: "%") {
            host = String(host[..<zone])
        }
        guard !host.isEmpty else { return false }
        if host == "localhost" || host == "::1"
            || host.hasSuffix(".local") || host.hasSuffix(".lan") || host.hasSuffix(".home.arpa")
            || (!host.contains(".") && !host.contains(":")) {
            return true
        }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        if parts.count == 4, let a = Int(parts[0]), let b = Int(parts[1]),
           let c = Int(parts[2]), let d = Int(parts[3]),
           [a, b, c, d].allSatisfy({ (0...255).contains($0) }) {
            if a == 127 || a == 10 { return true }
            if a == 192 && b == 168 { return true }
            if a == 172 && (16...31).contains(b) { return true }
            if a == 169 && b == 254 { return true }
            return false
        }
        if host.contains(":") {
            if host.hasPrefix("fe80:") || host.hasPrefix("fe8") || host.hasPrefix("fe9")
                || host.hasPrefix("fea") || host.hasPrefix("feb") {
                return true
            }
            if (host.hasPrefix("fc") || host.hasPrefix("fd")), host.count >= 4 {
                return true
            }
        }
        return false
    }

    public static func isLikelyLocalRoute(address: String?, usesRelayControl: Bool, usesProxy: Bool = false,
                                          accountRouteKind: AccountRoutePlan.Route.Kind? = nil) -> Bool {
        guard !usesRelayControl, !usesProxy else { return false }
        if let accountRouteKind { return accountRouteKind == .lan }
        guard let address else { return false }
        return isLikelyLocalHost(address)
    }

    public static func defaultStartingMegabits(address: String?, usesRelayControl: Bool, usesProxy: Bool = false,
                                               accountRouteKind: AccountRoutePlan.Route.Kind? = nil) -> Int? {
        if usesRelayControl || accountRouteKind == .relay { return relayStartingMegabits }
        return isLikelyLocalRoute(address: address, usesRelayControl: false, usesProxy: usesProxy,
                                  accountRouteKind: accountRouteKind) ? nil : wanDirectStartingMegabits
    }
    // Below this many bits per pixel and frame, screen text smears; lower the frame rate or size instead.
    public static let minimumBitsPerPixel = 0.02
    // Raising the frame rate or size needs room for twice that floor at the new level.
    public static let comfortableBitsPerPixel = 0.04
    // A bitrate upgrade needs windows that used at least this share of the current target.
    public static let filledShare = 0.5
    // Compute pressure lowers the frame rate first, straight to the rate the slower codec sustains
    // (1000 / its time per frame) but not below this floor. At the floor the size drops only when the
    // codec sustains less than `computeRateTolerance` of it, about 50 of 60 fps.
    public static let computeRateFloor = 60
    /// The floor when the viewer prefers the picture size: the rate drops this far before 4:4:4 or the size go.
    public static let sharpnessRateFloor = 30
    public static let computeRateTolerance = 0.85
    // A higher frame rate needs the measured time per frame to fit this share of its frame interval.
    public static let computeHeadroom = 0.85
    // Local links reduce only for delay. With the legacy three-frame window, about 100 ms of
    // queueing already caps the frame rate near 30 fps; scrolling was seen to hold steady near 120 ms.
    public static let localDelayedMilliseconds = 80.0
    public static let localReductionDelay: TimeInterval = 2
    public static let localHealthyMilliseconds = 50.0
    // TCP heartbeats arrive every five seconds; allow sampling jitter, but never bridge a missing heartbeat.
    private static let localRoundTripMaximumGap: TimeInterval = 6

    /// Why the last automatic recommendation was made, for diagnostics and the quality tooltip.
    public enum Adjustment: Equatable, Sendable {
        case network, localLatency, raise
        /// The session started at the size an earlier one of this pair sustained.
        case sustainedSize
        case compute(MediaBottleneck, milliseconds: Double?)
    }

    private enum UpgradeKind { case bitrate, pixels }

    public private(set) var preferred: StreamSettings?
    public private(set) var routeBitrateLimit: Int?
    private var routeSubMegabitKbps: Int?
    private var fallbackBitrateLimit: Int?
    public var upperBound: StreamSettings {
        var bound = Self.limited(preferred ?? hostDefault, to: hostLimit)
        if let cap = routeBitrateLimit { bound.megabits = min(bound.megabits, cap) }
        bound.relayVideoKbpsV1 = routeSubMegabitKbps
        return bound
    }
    public private(set) var effective: StreamSettings
    public private(set) var pending: StreamSettings?
    public private(set) var isLocalNetwork = false
    public private(set) var upgradeHold = MediaQualityPolicy.initialUpgradeHold
    public private(set) var bitrateHold = MediaQualityPolicy.initialBitrateHold
    private let hostDefault: StreamSettings
    private var hostLimit = StreamSettings(longestEdge: StreamSettings.nativeLongestEdge,
                                           framesPerSecond: StreamSettings.frameRates.last!,
                                           megabits: StreamSettings.adaptiveBitRates.last!)
    private var bitRates: [Int]
    private var sourceLongestEdge: Int?
    private var viewport: VideoViewport?
    // The shape of the last picture, shorter edge over longer; 16:10 until one was seen.
    private var learnedAspect: Double?
    private var learnedLandscape = true
    private var aspect: Double { learnedAspect ?? 0.625 }
    private var lastNow: TimeInterval
    private var lastObservationAt: TimeInterval
    private var lastChangeAt: TimeInterval
    private var computeDuration: TimeInterval = 0
    private var congestedDuration: TimeInterval = 0
    private var healthyDuration: TimeInterval = 0
    private var activeDuration: TimeInterval = 0
    private var filledDuration: TimeInterval = 0
    private var lastBottleneck: MediaBottleneck?
    private var pendingUpgrade: UpgradeKind?
    private var bitrateUpgradedAt: TimeInterval?
    private var pixelsUpgradedAt: TimeInterval?
    public private(set) var lastAdjustment: Adjustment?
    // The slowest codec time per frame in the current run of healthy windows.
    private var peakComputeMilliseconds: Double?
    // A produced edge that compute pressure left.
    private struct SlowEdge: Sendable {
        var leftAt: TimeInterval
        // The wait before the edge is tried again.
        var hold: TimeInterval
        // Time the edge has carried frames since it was tried again; nil until then.
        var retriedFor: TimeInterval?
        var windowLimited = false
    }
    private var slowEdges: [Int: SlowEdge] = [:]
    // The chosen 4:4:4 chroma, given up under compute pressure before any size is.
    private struct SlowTrueColor: Sendable {
        var leftAt: TimeInterval
        // The wait before 4:4:4 is tried again.
        var hold: TimeInterval
        // Time the stream has carried 4:4:4 frames since it was tried again; nil until then.
        var retriedFor: TimeInterval?
        // The produced edge and the slower codec's time per frame when 4:4:4 was left, if measured here.
        var edge = 0
        var milliseconds: Double?
        // How many times the 4:2:0 time per frame 4:4:4 took, and whether that was measured since it was left.
        var cost: Double?
        var costMeasured = false
        var windowLimited = false
    }
    private var slowTrueColor: SlowTrueColor?
    /// Under compute pressure the viewer would rather keep the picture size than the frame rate.
    public private(set) var prefersSharpness = false
    // That preference lowered the rate below `computeRateFloor`; it returns when the preference is given up.
    private var sharpnessLoweredRate = false
    private var rateFloor: Int {
        min(prefersSharpness ? Self.sharpnessRateFloor : Self.computeRateFloor, upperBound.framesPerSecond)
    }
    /// The stream runs with 4:4:4 chroma.
    public private(set) var trueColor = false
    /// The chroma the pending recommendation changes to, when it changes it.
    public private(set) var pendingTrueColor: Bool?
    /// Compute pressure gave up the chosen 4:4:4 chroma, and it has not lasted since.
    public var leftTrueColor: Bool { slowTrueColor != nil }
    // The slower codec's time per frame at a produced edge and chroma, smoothed over the windows that
    // measured one at the floor rate or above.
    private var recentCompute: (edge: Int, trueColor: Bool, milliseconds: Double, windows: Int)?
    private var mappedCreditWaitDuration: TimeInterval = 0
    private var mappedBitrateHoldUntil: TimeInterval = -.infinity
    // Local delay reduced the load on this route, so its recovery climbs one step at a time.
    private var localLatencyLimited = false
    private var localRoundTrip: (milliseconds: Double, at: TimeInterval)?
    private var localRoundTripCongestedDuration: TimeInterval = 0
    // A reduction made to learn whether loss follows the bitrate, and what it measured once applied.
    private struct LossProbe: Sendable {
        let trigger: Double
        let received: Double?
        let restore: StreamSettings
        let settings: StreamSettings
        var measured = LossEvidence()
    }
    // Time-weighted loss and received bitrate over consecutive windows.
    private struct LossEvidence: Sendable {
        var duration: TimeInterval = 0
        private var lossSum = 0.0, receivedSum = 0.0, receivedDuration: TimeInterval = 0
        var loss: Double { duration > 0 ? lossSum / duration : 0 }
        var received: Double? { receivedDuration > 0 ? receivedSum / receivedDuration : nil }
        mutating func add(loss: Double, received: Double?, elapsed: TimeInterval) {
            duration += elapsed; lossSum += loss * elapsed
            if let received { receivedSum += received * elapsed; receivedDuration += elapsed }
        }
    }
    /// Seconds a bitrate stays in effect before it counts as settled.
    public static let settledBitrateHold: TimeInterval = 30
    /// The bitrate most recently in effect for `settledBitrateHold` without a change on this route, if any.
    /// A level passed through for seconds while climbing or collapsing is not one the route settled at.
    public private(set) var settledMegabits: Int?
    private var bitrateHeld: (megabits: Int, since: TimeInterval)?
    // The bitrate this route had settled at when network reductions took it lower, and when they began.
    // It carried that much until then, so the way back to half of it needs no proof from a busy screen.
    private var carriedBitrate: (megabits: Int, at: TimeInterval)?
    /// Loss this path showed at a lower bitrate as well; up to about it, loss alone changes nothing.
    public private(set) var toleratedLoss = 0.0
    private var lossEvidence = LossEvidence()
    private var lossProbe: LossProbe?
    private var smoothedLoss: Double?
    // Loss before the upgrade now on probation: loss well above it came with the higher rate.
    private var lossBeforeUpgrade = 0.0

    /// `bitRates` are the steps the host accepts; the ceiling itself always comes from the user or host.
    public init(hostDefault: StreamSettings, preferred: StreamSettings? = nil, applied: StreamSettings? = nil,
                sourceLongestEdge: Int? = nil, bitRates: [Int] = StreamSettings.bitRates,
                appliedSize: (width: Int, height: Int)? = nil, sustained: SustainedVideoSize? = nil,
                choosesTrueColor: Bool = false, prefersSharpness: Bool = false,
                initialRouteBitrateLimit: Int? = nil, initialSubMegabitKbps: Int? = nil, now: TimeInterval) throws {
        try hostDefault.validateControlValues()
        if let preferred { try preferred.validateControlValues() }
        if let applied { try applied.validateControlValues() }
        let ladder = Set(bitRates.filter { StreamSettings.adaptiveBitRates.contains($0) })
        guard !ladder.isEmpty else { throw DeskError.invalid("画质码率档位无效") }
        let initial = applied ?? preferred ?? hostDefault
        self.hostDefault = hostDefault
        self.preferred = preferred
        effective = initial
        self.bitRates = ladder.union([applied?.megabits ?? hostDefault.megabits]).sorted()
        self.sourceLongestEdge = sourceLongestEdge.flatMap { (2...8192).contains($0) ? $0 : nil }
        lastNow = now.isFinite ? now : 0
        lastObservationAt = lastNow; lastChangeAt = lastNow
        // The first request is selected from the saved preference, not the host's
        // current stream. Installing the ceiling must not register a second request.
        routeBitrateLimit = normalizedRouteLimit(initialRouteBitrateLimit)
        routeSubMegabitKbps = Self.subMegabit(initialSubMegabitKbps, limit: routeBitrateLimit)
        if let appliedSize { learn(appliedSize, for: effective) }
        self.prefersSharpness = prefersSharpness
        if let sustained, sustained.sharpnessFirst == prefersSharpness { resume(from: sustained, choosesTrueColor: choosesTrueColor) }
    }

    // An earlier session of this pair settled at this size after compute pressure left the next one up. On a
    // picture of the same shape that next size starts as one just left, so this session begins below it
    // instead of finding out again.
    private mutating func resume(from sustained: SustainedVideoSize, choosesTrueColor: Bool) {
        guard let learnedAspect, abs(sustained.aspect - learnedAspect) <= 0.01 else { return }
        if sustained.leftTrueColor, choosesTrueColor {
            slowTrueColor = SlowTrueColor(leftAt: lastNow, hold: Self.maximumUpgradeHold, cost: sustained.trueColorCost)
        }
        guard let larger = StreamSettings.longestEdges.first(where: { $0 > sustained.longestEdge && $0 <= upperBound.longestEdge }) else { return }
        var kept = upperBound, slow = upperBound
        kept.longestEdge = sustained.longestEdge; slow.longestEdge = larger
        // A screen no larger than the sustained size produces the same picture at both settings.
        guard shownEdge(kept) < shownEdge(slow) else { return }
        slowEdges[shownEdge(slow)] = SlowEdge(leftAt: lastNow, hold: Self.maximumUpgradeHold)
    }

    /// The largest size setting below every size compute pressure left and that has not lasted since, with
    /// the shape of the current picture; nil while there is none.
    public var sustainedSize: SustainedVideoSize? {
        let edge = slowEdges.lazy.filter { !$0.value.windowLimited }.map { $0.key }.min()
            .flatMap { slowest in StreamSettings.longestEdges.last(where: { $0 < slowest }) }
        let color: SlowTrueColor? = slowTrueColor.flatMap { $0.windowLimited ? nil : $0 }
        guard let learnedAspect, edge != nil || color != nil else { return nil }
        return SustainedVideoSize(longestEdge: edge ?? upperBound.longestEdge, aspect: learnedAspect,
                                  leftTrueColor: color != nil, trueColorCost: color?.cost,
                                  sharpnessFirst: prefersSharpness)
    }

    /// Changes what compute pressure gives up first. Preferring the size lets a size and 4:4:4 that were
    /// given up be tried again at once; giving the preference up returns the rate it lowered with the next
    /// window, so that pressure can make the other choice.
    public mutating func setPrefersSharpness(_ value: Bool, now: TimeInterval) {
        guard accept(now), prefersSharpness != value else { return }
        prefersSharpness = value
        guard value else { return }
        for (edge, slow) in slowEdges { slowEdges[edge]?.leftAt = now - slow.hold }
        if let slow = slowTrueColor { slowTrueColor?.leftAt = now - slow.hold }
    }

    /// The chroma the host confirmed. A retry of 4:4:4 that came back as 4:2:0 was refused by the host's
    /// encoder, so it is not asked for again.
    public mutating func synchronizeTrueColor(_ applied: Bool) {
        if !applied, slowTrueColor?.retriedFor != nil { slowTrueColor = nil }
        if applied != trueColor { recentCompute = nil }
        trueColor = applied
    }

    /// The first request: the ceiling, with its bitrate capped for a path known to be narrow, at the size
    /// an earlier session sustained when it had to leave a larger one.
    public func startingSettings(maximumMegabits: Int) -> StreamSettings {
        var start = upperBound
        if let capped = bitRates.last(where: { $0 <= maximumMegabits }), capped < start.megabits { start.megabits = capped }
        if let sustained = sustainedSize { start.longestEdge = sustained.longestEdge }
        if routeBitrateLimit != nil {
            start = readableSettings(from: start)
        }
        return start
    }

    private static func subMegabit(_ kbps: Int?, limit: Int?) -> Int? {
        guard limit == 1, let kbps, (1...999).contains(kbps) else { return nil }
        return kbps
    }

    private func normalizedRouteLimit(_ megabits: Int?) -> Int? {
        guard let megabits, megabits > 0 else { return nil }
        return bitRates.last(where: { $0 <= megabits }) ?? bitRates.first
    }

    @discardableResult
    public mutating func setRouteBitrateLimit(_ megabits: Int?, subMegabitKbps: Int? = nil, fallbackMaximum: Int? = nil,
                                               now: TimeInterval) -> StreamSettings? {
        guard accept(now) else { return nil }
        let normalized = normalizedRouteLimit(megabits)
        let refined = Self.subMegabit(subMegabitKbps, limit: normalized)
        guard normalized != routeBitrateLimit || refined != routeSubMegabitKbps || fallbackMaximum != nil else { return nil }
        routeBitrateLimit = normalized
        routeSubMegabitKbps = refined
        if let fallbackMaximum {
            setLocalNetwork(false, now: now)
            resetObservation(now: now)
            fallbackBitrateLimit = normalizedRouteLimit(fallbackMaximum)
        }
        lossProbe = nil
        resetEvidence()
        guard pending == nil else { return nil }
        let next = settingsForRoute(effective)
        guard next != effective else { return nil }
        if next.videoKbps > effective.videoKbps {
            lastAdjustment = .raise
            return recommend(next, now: now)
        }
        return recommendReduction(next, adjustment: .network, now: now)
    }

    @discardableResult
    public mutating func clampAfterDirectFallback(maximumMegabits: Int, now: TimeInterval) -> StreamSettings? {
        setRouteBitrateLimit(routeBitrateLimit, subMegabitKbps: routeSubMegabitKbps,
                             fallbackMaximum: maximumMegabits, now: now)
    }

    public mutating func videoRouteChanged(now: TimeInterval) {
        guard accept(now) else { return }
        settledMegabits = nil; carriedBitrate = nil; fallbackBitrateLimit = nil
        resetObservation(now: now)
    }

    public func settingsForRoute(_ requested: StreamSettings) -> StreamSettings {
        let ceiling = min(routeBitrateLimit ?? Int.max, fallbackBitrateLimit ?? Int.max)
        var bounded = requested
        bounded.megabits = min(requested.megabits, ceiling)
        bounded.relayVideoKbpsV1 = routeSubMegabitKbps
        guard bounded.megabits < requested.megabits || routeSubMegabitKbps != nil else { return bounded }
        return readableSettings(from: bounded)
    }

    /// Reapplying an unchanged ticket to a rejected request would otherwise create a reply loop.
    public func rejectedRouteLimit(_ result: StreamSettingsResult, request: StreamSettingsRequest,
                                   tuning: VideoTuningSession) -> Bool {
        result.error != nil && request.settings != result.state.settings && tuning.desired == result.state.settings
            && tuning.desiredCodec == tuning.appliedCodec && tuning.desiredChroma == tuning.appliedChroma
            && tuning.desiredViewport == tuning.appliedViewport && !tuning.colorPreferenceChanged
            && settingsForRoute(tuning.desired) == request.settings
    }

    /// Re-evaluate the queued choice immediately before sending. A previous
    /// in-flight request must keep its original ID and settings until its reply.
    @discardableResult
    public mutating func constrainNextRequest(_ tuning: inout VideoTuningSession) throws -> Bool {
        guard tuning.pending == nil else { return false }
        let original = tuning.desired
        let bounded = settingsForRoute(original)
        if bounded != original {
            try tuning.choose(bounded)
            if pending == original { pending = bounded }
        }
        if bounded != original, bounded == tuning.applied.settings, pending == bounded,
           tuning.appliedChroma == tuning.desiredChroma, tuning.appliedCodec == tuning.desiredCodec {
            pending = nil; pendingUpgrade = nil; pendingTrueColor = nil
        }
        fallbackBitrateLimit = nil
        return bounded != original
    }

    private func readableSettings(from current: StreamSettings) -> StreamSettings {
        var next = current
        while next.videoMegabits < megabits(Self.minimumBitsPerPixel, for: next) {
            if next.framesPerSecond > 30 {
                next.framesPerSecond = StreamSettings.frameRates.last(where: { $0 < next.framesPerSecond && $0 >= 30 }) ?? 30
            } else if let lower = StreamSettings.longestEdges.last(where: { $0 < shownEdge(next) }), lower >= 1280 {
                next.longestEdge = lower
            } else if let lower = StreamSettings.frameRates.last(where: { $0 < next.framesPerSecond }) {
                next.framesPerSecond = lower
            } else { break }
        }
        return next
    }

    public mutating func chooseManually(_ settings: StreamSettings, now: TimeInterval) throws -> StreamSettings? {
        try settings.validateControlValues()
        guard accept(now) else { return nil }
        preferred = settings
        resetEvidence(); lastObservationAt = now; lastChangeAt = now
        upgradeHold = Self.initialUpgradeHold; bitrateHold = Self.initialBitrateHold
        bitrateUpgradedAt = nil; pixelsUpgradedAt = nil; carriedBitrate = nil
        slowEdges.removeAll(); slowTrueColor = nil; recentCompute = nil; sharpnessLoweredRate = false
        lastAdjustment = nil; localLatencyLimited = false; localRoundTrip = nil
        mappedBitrateHoldUntil = -.infinity
        forgetLoss()
        let target = settingsForRoute(settings)
        pending = effective == target ? nil : target
        pendingUpgrade = nil; pendingTrueColor = nil
        return pending
    }

    /// Route changes discard mixed-path timing evidence, but retain an in-flight settings request.
    public mutating func setLocalNetwork(_ enabled: Bool, now: TimeInterval) {
        guard accept(now), isLocalNetwork != enabled else { return }
        isLocalNetwork = enabled
        mappedBitrateHoldUntil = -.infinity
        localLatencyLimited = false; localRoundTrip = nil
        settledMegabits = nil; bitrateHeld = nil; carriedBitrate = nil
        forgetLoss()
        lastObservationAt = now
        resetEvidence()
    }

    /// `severe` halves the bitrate at once, for loss that is already breaking frames. For compute pressure,
    /// `computeMilliseconds` (the slower codec's measured time per frame) picks the frame rate it sustains;
    /// without it, as after a failed decode, the pixel load drops first. Local links require observed delay instead.
    public mutating func reduceLoad(for cause: MediaBottleneck, severe: Bool = false, computeMilliseconds: Double? = nil,
                                    now: TimeInterval) -> StreamSettings? {
        let spacing: TimeInterval = cause != .network ? 3 : severe ? 1 : 2
        guard accept(now), !isLocalNetwork, pending == nil, now - lastChangeAt + mediaPolicyTimeTolerance >= spacing else { return nil }
        settleUpgrade(now: now)
        var next = withinCeiling(effective)
        let adjustment: Adjustment = cause == .network ? .network : .compute(cause, milliseconds: computeMilliseconds)
        if next != effective { return recommendReduction(next, adjustment: adjustment, now: now) }
        if cause == .network {
            next = networkReduction(from: next, factor: severe ? 0.5 : 0.75)
            return next != effective ? recommendReduction(next, adjustment: adjustment, now: now) : nil
        }
        if let computeMilliseconds, computeMilliseconds.isFinite, computeMilliseconds > 0 {
            // Short of the floor rate, a viewer whose decoder is the slower side gives up 4:4:4 before the size:
            // 4:2:0 decodes clearly faster, and the whole size in 4:2:0 shows text better than a smaller picture
            // in 4:4:4 scaled up. A hardware encoder takes as long for either (measured on an M2 Pro at 4K), so
            // when the host is the slower side the chroma would be lost for nothing: the size goes instead.
            if trueColor, cause == .decoder, shortOfFloor(next, milliseconds: computeMilliseconds) {
                let hold = slowTrueColor.map { $0.retriedFor == nil ? $0.hold : min(Self.maximumSlowSizeHold, $0.hold * 2) }
                    ?? Self.maximumUpgradeHold
                slowTrueColor = SlowTrueColor(leftAt: now, hold: hold, edge: shownEdge(next), milliseconds: computeMilliseconds,
                                              cost: slowTrueColor?.cost,
                                              windowLimited: slowTrueColor?.windowLimited != false && viewportLimits(next))
                return recommendReduction(next, trueColor: false, adjustment: adjustment, now: now)
            }
            next = computeReduction(from: next, milliseconds: computeMilliseconds)
            guard next != effective else { return nil }
            if shownEdge(next) < shownEdge(effective) { leaveSlowEdge(effective, now: now) }
            if prefersSharpness, next.framesPerSecond < min(Self.computeRateFloor, effective.framesPerSecond) { sharpnessLoweredRate = true }
            return recommendReduction(next, adjustment: adjustment, now: now)
        }
        for dimension in [1, 2, 0] {
            switch dimension {
            case 0:
                if let lower = bitRates.last(where: { $0 < next.megabits }) { next.megabits = lower }
            case 1:
                if let lower = StreamSettings.longestEdges.last(where: { $0 < shownEdge(next) }) { next.longestEdge = lower }
            default:
                if let lower = StreamSettings.frameRates.last(where: { $0 < next.framesPerSecond }) { next.framesPerSecond = lower }
            }
            if next != effective { return recommendReduction(next, adjustment: adjustment, now: now) }
        }
        return nil
    }

    // Direct path failures already adapt nonlocal links, so their bad windows must not adapt twice.
    // Local links still need sampled delay after a path action asks to reduce the load.
    public mutating func observe(_ sample: MediaPathSample, now: TimeInterval) -> StreamSettings? {
        guard accept(now) else { return nil }
        if bitrateHeld?.megabits != effective.megabits { bitrateHeld = (effective.megabits, now) }
        else if let held = bitrateHeld, now - held.since + mediaPolicyTimeTolerance >= Self.settledBitrateHold { settledMegabits = held.megabits }
        guard sample.isValid else {
            mappedCreditWaitDuration = 0
            if isLocalNetwork { lastObservationAt = now; resetEvidence() }
            return nil
        }
        setLocalNetwork(sample.isLocalNetwork, now: now)
        settleUpgrade(now: now)
        let elapsed = min(sample.duration, max(0, now - lastObservationAt))
        if now - lastObservationAt > sample.duration + 0.5 { resetEvidence() }
        lastObservationAt = now
        guard elapsed > 0 else { return nil }
        guard sample.mediaActive, pending == nil else { resetEvidence(); return nil }
        if !prefersSharpness, sharpnessLoweredRate {
            sharpnessLoweredRate = false
            if effective.framesPerSecond < rateFloor {
                var next = effective
                next.framesPerSecond = rateFloor
                lastAdjustment = .raise
                return recommend(next, now: now)
            }
        }
        noteCompute(sample, elapsed: elapsed)
        if sample.mappedTransfer != nil, now < mappedBitrateHoldUntil { mappedBitrateHoldUntil = now + 6 }
        if let next = relieveMappedFrameWait(sample, elapsed: elapsed, now: now) { return next }
        if isLocalNetwork {
            // Local links keep the chosen quality despite codec load or loss. Only sustained delay
            // reduces the load, including when congestion prevents frames from finishing decoding.
            var sustainedRoundTrip = false
            if let roundTrip = sample.roundTripMilliseconds {
                let continued = localRoundTripCongestedDuration > 0
                    && localRoundTrip.map { now - $0.at <= Self.localRoundTripMaximumGap } == true
                if roundTrip >= Self.localDelayedMilliseconds {
                    localRoundTripCongestedDuration = (continued ? localRoundTripCongestedDuration : 0) + elapsed
                    sustainedRoundTrip = continued
                        && localRoundTripCongestedDuration + mediaPolicyTimeTolerance >= Self.localReductionDelay
                } else { localRoundTripCongestedDuration = 0 }
                localRoundTrip = (roundTrip, now)
            } else if let observed = localRoundTrip, now - observed.at > Self.localRoundTripMaximumGap {
                localRoundTripCongestedDuration = 0
            }
            if let delivery = sample.deliveryMilliseconds, delivery >= Self.localDelayedMilliseconds {
                congestedDuration += elapsed
            } else { congestedDuration = 0 }
            guard let delay = [sample.deliveryMilliseconds, sample.roundTripMilliseconds].compactMap({ $0 }).max() else {
                // Missing per-second measurements are normal between TCP heartbeats. Preserve only
                // their bounded run; no delivery or recovery evidence accrues in an unmeasured window.
                healthyDuration = 0; activeDuration = 0; filledDuration = 0
                return nil
            }
            if delay >= Self.localDelayedMilliseconds {
                healthyDuration = 0; activeDuration = 0; filledDuration = 0
                guard sustainedRoundTrip || congestedDuration + mediaPolicyTimeTolerance >= Self.localReductionDelay else { return nil }
                congestedDuration = 0; localRoundTripCongestedDuration = 0
                let current = withinCeiling(effective)
                let next = networkReduction(from: current, factor: 0.75)
                guard next != effective else { return nil }
                localLatencyLimited = true
                return recommendReduction(next, adjustment: .localLatency, now: now)
            }
            // A low relative delivery delay cannot disprove a high absolute RTT. Keep that recovery
            // veto across settings requests, until a new healthy RTT arrives or the route is reset.
            guard delay < Self.localHealthyMilliseconds, sample.decodedFrames > 0,
                  localRoundTrip.map({ $0.milliseconds < Self.localHealthyMilliseconds }) ?? true else {
                healthyDuration = 0; activeDuration = 0; filledDuration = 0
                return nil
            }
            healthyDuration += elapsed
            if !localLatencyLimited {
                // Below the ceiling for another reason, such as a cautious start: restore it at once.
                guard now >= mappedBitrateHoldUntil, healthyDuration + mediaPolicyTimeTolerance >= 3, effective != upperBound else { return nil }
                lastAdjustment = .raise
                return recommend(upperBound, now: now)
            }
            // Delay already showed what this route carries. A quiet screen has low delay at any bitrate,
            // so climb one step at a time, and only on windows in which video used a real share of it.
            if let received = sample.receivedMegabits {
                if received >= effective.videoMegabits * Self.filledShare { filledDuration += elapsed }
                if received >= min(effective.videoMegabits * Self.filledShare, megabits(Self.minimumBitsPerPixel, for: effective)) {
                    activeDuration += elapsed
                }
            }
            return upgrade(now: now)
        }
        if let cause = sample.bottleneck, cause != .network {
            congestedDuration = 0; healthyDuration = 0; activeDuration = 0; filledDuration = 0; peakComputeMilliseconds = nil
            if cause != lastBottleneck { computeDuration = 0 }
            lastBottleneck = cause; computeDuration += elapsed
            guard computeDuration + mediaPolicyTimeTolerance >= 3 else { return nil }
            return reduceLoad(for: cause, computeMilliseconds: sample.computeMilliseconds, now: now)
        }
        computeDuration = 0; lastBottleneck = nil
        // A saturated link can deliver a fraction of the requested cadence for
        // seconds before the ordinary two-window downgrade. Require *both*
        // frame and byte shortfalls plus independent evidence of queue growth.
        // Quiet desktops, slow codecs and uncorrelated loss are not capacity probes.
        if let next = constrainedDelivery(sample, elapsed: elapsed, now: now) {
            // A capacity collapse needs a longer clean run than a single
            // dropped bitrate step, especially while the old queue drains.
            bitrateHold = max(bitrateHold, Self.initialUpgradeHold)
            return recommendReduction(next, adjustment: .network, now: now)
        }
        let loss = sample.measuredLoss, priorLoss = smoothedLoss
        if let loss { smoothedLoss = smoothedLoss.map { $0 + (loss - $0) * 0.3 } ?? loss }
        var condition = sample.networkCondition
        if sample.sustainedDatagramPressure, condition == .congested {
            // A first response must fit an in-place bitrate update. Keep the
            // existing probe/restore logic for a lossy hop insensitive to rate.
            let lossOnly = (sample.queueMilliseconds ?? 0) < 20 && (sample.deliveryMilliseconds ?? 0) < 80
            var trigger = loss, received = sample.receivedMegabits
            if lossOnly {
                // The trend's quarter-second buckets can straddle a stats
                // boundary. A residual frame isn't a new loss measurement.
                guard let loss else { lossEvidence = LossEvidence(); return nil }
                let nearThreshold = priorLoss.map {
                    $0 < MediaPathSample.corroboratedLoss && !Self.lossRose(loss, above: $0)
                } ?? false
                if lossProbe != nil || loss <= toleratedLoss * 1.3 + 0.02 {
                    // Let judgeLoss finish the trial. Once loss is known to
                    // be rate-independent, decoded video earns recovery time.
                    condition = .healthy
                } else if toleratedLoss > 0 || nearThreshold {
                    // A noisy bucket above an established baseline is not a
                    // new trend. Require fresh evidence as for coarse samples.
                    lossEvidence.add(loss: loss, received: received, elapsed: elapsed)
                    guard lossEvidence.duration + mediaPolicyTimeTolerance >= 2 else {
                        healthyDuration = 0; activeDuration = 0; filledDuration = 0
                        return nil
                    }
                    trigger = lossEvidence.loss; received = lossEvidence.received
                    lossEvidence = LossEvidence()
                } else if elapsed < 0.5, let priorLoss, priorLoss >= MediaPathSample.corroboratedLoss,
                          loss < MediaPathSample.heavyLoss, let smoothedLoss {
                    // Keep fast initial relief, but don't compare a full
                    // trial against just the final short peak of a lossy
                    // run. A clean baseline must not mask new congestion.
                    trigger = min(loss, smoothedLoss)
                }
            }
            if condition == .congested, now - lastChangeAt + mediaPolicyTimeTolerance >= 0.5, withinCeiling(effective) == effective,
               let lower = bitRates.last(where: { $0 < effective.megabits && Double($0) >= megabits(Self.minimumBitsPerPixel, for: effective) }) {
                var next = effective
                next.megabits = lower
                let change = recommendReduction(next, adjustment: .network, now: now)
                if lossOnly, let trigger {
                    lossProbe = LossProbe(trigger: trigger, received: received, restore: effective, settings: next)
                }
                return change
            }
        }
        switch condition {
        case .severe?:
            congestedDuration = 0; lossEvidence = LossEvidence(); healthyDuration = 0; activeDuration = 0; filledDuration = 0
            return reduceLoad(for: .network, severe: true, now: now)
        case .congested?:
            healthyDuration = 0; activeDuration = 0; filledDuration = 0; peakComputeMilliseconds = nil
            lossEvidence = LossEvidence()
            congestedDuration += elapsed
            guard congestedDuration + mediaPolicyTimeTolerance >= 2 else { return nil }
            return reduceLoad(for: .network, now: now)
        case .healthy?:
            congestedDuration = 0
            if let loss {
                switch judgeLoss(loss, received: sample.receivedMegabits, elapsed: elapsed, now: now) {
                case .tolerated: break
                case .unproven: healthyDuration = 0; activeDuration = 0; filledDuration = 0; return nil
                case .change(let next): return next
                }
            }
            guard sample.decodedFrames > 0 else { return nil }
            healthyDuration += elapsed
            if let compute = sample.computeMilliseconds { peakComputeMilliseconds = max(peakComputeMilliseconds ?? 0, compute) }
            if let received = sample.receivedMegabits {
                if received >= effective.videoMegabits * Self.filledShare { filledDuration += elapsed }
                if received >= min(effective.videoMegabits * Self.filledShare, megabits(Self.minimumBitsPerPixel, for: effective)) {
                    activeDuration += elapsed
                }
            }
            return upgrade(now: now)
        case nil:
            // Between thresholds, or a quiet screen: neither a reason to reduce nor proof for more.
            congestedDuration = 0; lossEvidence = LossEvidence()
            return nil
        }
    }

    private static let deliveryShortfall = 0.65
    private static let deliveryLoss = 0.12
    private static let deliveryDelay = 75.0

    // Use only when repairs are outstanding on the same UDP stream. Waiting for
    // settlement cannot help a full-rate sample or one that already proves a collapse.
    package static func mayAwaitFragmentLoss(duration: TimeInterval, settings: StreamSettings, frames: Int,
                                             bytes: Int, queueMilliseconds: Double, deliveryMilliseconds: Double?,
                                             loss: Double?) -> Bool {
        let deadline = 1.4
        return (1..<deadline).contains(duration) && settings.relayVideoKbpsV1 == nil
            && frames >= 6 && Double(frames) < Double(settings.framesPerSecond) * deadline * deliveryShortfall
            && bytes > 0 && Double(bytes) * 8 < settings.videoMegabits * 1_000_000 * duration * deliveryShortfall
            && queueMilliseconds >= 20 && (deliveryMilliseconds ?? 0) < deliveryDelay && (loss ?? 0) < deliveryLoss
    }

    private func constrainedDelivery(_ sample: MediaPathSample, elapsed: TimeInterval, now: TimeInterval) -> StreamSettings? {
        guard elapsed >= 0.45, sample.duration <= 1.5, sample.decodedFrames >= 6,
              now - lastChangeAt >= 0.5, effective.relayVideoKbpsV1 == nil, effective == withinCeiling(effective),
              Double(sample.decodedFrames) < Double(effective.framesPerSecond) * sample.duration * Self.deliveryShortfall,
              (sample.computeMilliseconds ?? 0) < sample.frameBudgetMilliseconds * MediaPathSample.computeMargin,
              let received = sample.receivedMegabits, received > 0, received < effective.videoMegabits * Self.deliveryShortfall,
              (sample.deliveryMilliseconds ?? 0) >= Self.deliveryDelay
               || ((sample.measuredLoss ?? 0) >= Self.deliveryLoss && (sample.queueMilliseconds ?? 0) >= 20)
               || (sample.sustainedDatagramPressure && sample.networkSamples >= 8
                   && (sample.queueMilliseconds ?? 0) >= 25 && (sample.roundTripMilliseconds ?? 0) >= 100)
        else { return nil }
        // Leave room for feedback and repairs. Keep the first response in
        // place: a short observation must never force a resolution/FPS restart.
        let minimum = max(effective.videoMegabits / 4, megabits(Self.minimumBitsPerPixel, for: effective))
        let target = max(minimum, received * 0.90)
        guard let lower = bitRates.last(where: { Double($0) <= target && Double($0) >= minimum })
                ?? bitRates.first(where: { Double($0) >= minimum }), lower < effective.megabits else { return nil }
        var next = effective
        next.megabits = lower
        return next
    }

    private enum LossVerdict { case tolerated, unproven, change(StreamSettings) }

    private static func lossRose(_ loss: Double, above baseline: Double) -> Bool {
        loss >= max(MediaPathSample.corroboratedLoss, baseline * 2 + 0.01)
    }

    // Loss in a window without delay growth. Tolerated loss lets the window count as healthy; unproven
    // loss neither changes anything yet nor supports an upgrade.
    private mutating func judgeLoss(_ loss: Double, received: Double?, elapsed: TimeInterval, now: TimeInterval) -> LossVerdict {
        if let smoothedLoss, smoothedLoss * 2 < toleratedLoss {
            toleratedLoss -= (toleratedLoss - smoothedLoss * 2) * min(1, elapsed / Self.lossToleranceMemory)
        }
        if let probe = lossProbe, probe.settings != effective { lossProbe = nil }
        if var probe = lossProbe {
            probe.measured.add(loss: loss, received: received, elapsed: elapsed)
            guard probe.measured.duration + mediaPolicyTimeTolerance >= Self.lossTrialDuration else {
                lossProbe = probe
                return .unproven
            }
            lossProbe = nil
            // A full path keeps delivering what it can carry; random loss delivers less when less is sent.
            let after = probe.measured.loss
            let deliveredLess = probe.received.flatMap { before in probe.measured.received.map { $0 <= before * 0.9 } } ?? true
            if after >= probe.trigger * Self.unresponsiveLossShare {
                lossEvidence = LossEvidence()
                if deliveredLess {
                    toleratedLoss = max(toleratedLoss, after, probe.trigger)
                    let restore = withinCeiling(probe.restore)
                    guard restore != effective else { return .tolerated }
                    lastAdjustment = .raise
                    return .change(recommend(restore, now: now))
                }
                // The loss stayed and the path still delivers as much: it is full below the probe as well.
                var carried = withinCeiling(effective)
                if let received = probe.measured.received, received < carried.videoMegabits {
                    carried.megabits = max(1, Int(received.rounded(.up)))
                }
                let next = networkReduction(from: carried, factor: 0.75)
                guard next != effective else { return .unproven }
                return .change(recommendReduction(next, adjustment: .network, now: now))
            }
        }
        let onProbation = bitrateUpgradedAt != nil || pixelsUpgradedAt != nil
        let risen = onProbation && Self.lossRose(loss, above: lossBeforeUpgrade)
        guard loss > toleratedLoss * 1.3 + 0.02, loss >= MediaPathSample.heavyLoss || risen else {
            lossEvidence = LossEvidence()
            return .tolerated
        }
        lossEvidence.add(loss: loss, received: received, elapsed: elapsed)
        guard lossEvidence.duration + mediaPolicyTimeTolerance >= 2, now - lastChangeAt + mediaPolicyTimeTolerance >= 2 else { return .unproven }
        let evidence = lossEvidence
        lossEvidence = LossEvidence()
        // Loss that came with an upgrade still on probation takes that upgrade back.
        if risen { return reduceLoad(for: .network, now: now).map { .change($0) } ?? .unproven }
        let current = withinCeiling(effective)
        guard current == effective else { return .change(recommendReduction(current, adjustment: .network, now: now)) }
        // The probe has to lower what is actually sent, which a quiet screen keeps below the target. What
        // arrived is also what a full path carries, so three quarters of it leaves room for repair and
        // parity without giving up more than congestion requires.
        var sent = current
        if let received = evidence.received, received < current.videoMegabits { sent.megabits = max(1, Int(received.rounded(.up))) }
        var next = networkReduction(from: sent, factor: 0.75)
        next.megabits = min(next.megabits, current.megabits)
        // A probe is an experiment, and a new frame rate or size would restart the stream on a path that is
        // already losing. While the bitrate alone can drop and keep this picture readable, only it changes;
        // recoveries interrupt what arrives, so the estimate above tends to be low rather than high.
        if next.framesPerSecond != current.framesPerSecond || next.longestEdge != current.longestEdge,
           let readable = bitRates.first(where: { Double($0) >= megabits(Self.minimumBitsPerPixel, for: current) }),
           readable < current.megabits {
            next = current; next.megabits = readable
        }
        guard next != effective else {
            // Nothing lower to try: the remaining choice is to carry the loss.
            toleratedLoss = max(toleratedLoss, evidence.loss)
            return .tolerated
        }
        let recommended = recommendReduction(next, adjustment: .network, now: now)
        lossProbe = LossProbe(trigger: evidence.loss, received: evidence.received, restore: effective, settings: next)
        return .change(recommended)
    }

    private func withinCeiling(_ settings: StreamSettings) -> StreamSettings {
        var next = Self.limited(settings, to: upperBound)
        next.relayVideoKbpsV1 = routeSubMegabitKbps
        return next
    }

    private static func limited(_ settings: StreamSettings, to limit: StreamSettings) -> StreamSettings {
        StreamSettings(longestEdge: min(settings.longestEdge, limit.longestEdge),
                       framesPerSecond: min(settings.framesPerSecond, limit.framesPerSecond),
                       megabits: min(settings.megabits, limit.megabits))
    }

    private mutating func forgetLoss() {
        toleratedLoss = 0; lossProbe = nil; smoothedLoss = nil; lossBeforeUpgrade = 0; lossEvidence = LossEvidence()
    }

    // A full send window can hold decoded FPS below target even after the relative delay estimator
    // has learned the slower path. Confirm that the video uses its budget and the codecs have time.
    private mutating func relieveMappedFrameWait(_ sample: MediaPathSample, elapsed: TimeInterval, now: TimeInterval) -> StreamSettings? {
        guard sample.mappedTransfer == .waitingForVideoCredit, now >= mappedBitrateHoldUntil,
              Double(sample.decodedFrames) / sample.duration < Double(effective.framesPerSecond) * 0.88,
              let received = sample.receivedMegabits, received >= effective.videoMegabits * 0.80,
              let compute = sample.computeMilliseconds, compute < sample.frameBudgetMilliseconds,
              let lower = bitRates.last(where: { $0 < effective.megabits }),
              Double(lower) >= megabits(Self.minimumBitsPerPixel, for: effective) else {
            mappedCreditWaitDuration = 0
            return nil
        }
        mappedCreditWaitDuration += elapsed
        guard mappedCreditWaitDuration + mediaPolicyTimeTolerance >= 2 else { return nil }
        var next = effective
        next.megabits = lower
        mappedBitrateHoldUntil = now + 6
        return recommendReduction(next, adjustment: .network, now: now)
    }

    @discardableResult
    public mutating func confirmApplied(_ settings: StreamSettings, now: TimeInterval) -> Bool {
        guard accept(now), pending == settings else { return false }
        finishPending(appliedAsRequested: true, now: now)
        updateApplied(settings, now: now)
        return true
    }

    /// Completes a reply whose request ID and stream state were accepted by `VideoTuningSession.completeRequest`.
    public mutating func receiveSettingsResult(_ result: StreamSettingsResult, for request: StreamSettings,
                                               viewport: VideoViewport? = nil, now: TimeInterval) {
        guard accept(now) else { return }
        let applied = result.state.settings
        if result.error == nil {
            if applied.longestEdge < request.longestEdge { hostLimit.longestEdge = applied.longestEdge }
            if applied.framesPerSecond < request.framesPerSecond { hostLimit.framesPerSecond = applied.framesPerSecond }
            if applied.megabits < request.megabits { hostLimit.megabits = applied.megabits }
        }
        if pending == request {
            finishPending(appliedAsRequested: result.error == nil && applied == request, now: now)
        } else if pending == applied {
            finishPending(appliedAsRequested: true, now: now)
        }
        self.viewport = viewport
        updateApplied(applied, size: (result.state.width, result.state.height), now: now)
    }

    private mutating func finishPending(appliedAsRequested: Bool, now: TimeInterval) {
        if appliedAsRequested, let pendingUpgrade {
            switch pendingUpgrade {
            case .bitrate: bitrateUpgradedAt = now
            case .pixels: pixelsUpgradedAt = now
            }
        }
        if !appliedAsRequested {
            lossProbe = nil
            // A 4:4:4 retry that was never applied waits its turn again.
            if pendingTrueColor == true, var slow = slowTrueColor {
                slow.retriedFor = nil; slow.leftAt = now
                slowTrueColor = slow
            }
        }
        pending = nil; pendingUpgrade = nil; pendingTrueColor = nil
    }

    /// The host's actual settings and, when known, the output size they produced.
    public mutating func synchronizeApplied(_ settings: StreamSettings, size: (width: Int, height: Int)? = nil,
                                            now: TimeInterval) throws {
        try settings.validateControlValues()
        guard accept(now) else { return }
        if pending == settings { pending = nil; pendingUpgrade = nil; pendingTrueColor = nil }
        updateApplied(settings, size: size, now: now)
    }

    private mutating func updateApplied(_ settings: StreamSettings, size: (width: Int, height: Int)? = nil, now: TimeInterval) {
        effective = settings
        if let fallbackBitrateLimit, settings.megabits <= fallbackBitrateLimit { self.fallbackBitrateLimit = nil }
        hostLimit.longestEdge = max(hostLimit.longestEdge, settings.longestEdge)
        hostLimit.framesPerSecond = max(hostLimit.framesPerSecond, settings.framesPerSecond)
        hostLimit.megabits = max(hostLimit.megabits, settings.megabits)
        if let size { learn(size, for: settings) }
        if !bitRates.contains(settings.megabits) {
            bitRates.append(settings.megabits)
            bitRates.sort()
        }
        lastChangeAt = now; lastObservationAt = now
        resetEvidence()
    }

    public mutating func rejectPending(now: TimeInterval) {
        guard accept(now) else { return }
        finishPending(appliedAsRequested: false, now: now)
        lastChangeAt = now; lastObservationAt = now
        resetEvidence()
    }

    public mutating func resetObservation(now: TimeInterval) {
        guard accept(now) else { return }
        lastObservationAt = now; localRoundTrip = nil; mappedBitrateHoldUntil = -.infinity; bitrateHeld = nil
        forgetLoss(); resetEvidence()
    }

    private mutating func accept(_ now: TimeInterval) -> Bool {
        guard now.isFinite, now >= lastNow else { return false }
        lastNow = now
        return true
    }

    // An output clearly smaller than its requested edge is the whole source, which caps every larger setting.
    // Scaling floors to even pixels, so an output within two pixels of the edge only shows the source is at
    // least that large, and lifts a smaller size learned before (the shared display may have changed).
    private mutating func learn(_ size: (width: Int, height: Int), for settings: StreamSettings) {
        let longest = max(size.width, size.height), shortest = min(size.width, size.height)
        guard (2...8192).contains(longest), shortest >= 2 else { return }
        let shape = Double(shortest) / Double(longest)
        // Another shape is another display: an edge of it holds a different number of pixels.
        if let learnedAspect, abs(shape - learnedAspect) > 0.01 {
            sourceLongestEdge = nil; slowEdges.removeAll(); recentCompute = nil
            // The time per frame 4:4:4 was left at belongs to the other display; its cost ratio still holds.
            slowTrueColor = trueColor ? nil : slowTrueColor.map {
                SlowTrueColor(leftAt: $0.leftAt, hold: $0.hold, cost: $0.cost, windowLimited: $0.windowLimited)
            }
        }
        learnedAspect = shape
        learnedLandscape = size.width >= size.height
        if let known = sourceLongestEdge, known < longest { sourceLongestEdge = nil }
        // A fitted frame near either canvas edge gives no upper bound on the source size.
        if let viewport, size.width >= viewport.width - 2 || size.height >= viewport.height - 2 { return }
        if longest < settings.longestEdge - 2 {
            sourceLongestEdge = longest
            // No size above the whole screen exists. One listed there before the screen's edge was known,
            // and being tried again now, is the whole screen; any other is forgotten.
            for (edge, entry) in slowEdges where edge > longest {
                slowEdges[edge] = nil
                if entry.retriedFor != nil, slowEdges[longest] == nil { slowEdges[longest] = entry }
            }
        }
    }

    private func shownEdge(_ settings: StreamSettings) -> Int {
        let sourceEdge = sourceEdge(for: settings)
        return min(sourceEdge, viewportLongestEdge ?? sourceEdge)
    }

    private func sourceEdge(for settings: StreamSettings) -> Int {
        min(settings.longestEdge, sourceLongestEdge ?? settings.longestEdge)
    }

    private var viewportLongestEdge: Int? {
        guard let viewport else { return nil }
        let longAxis = learnedLandscape ? viewport.width : viewport.height
        let shortAxis = learnedLandscape ? viewport.height : viewport.width
        return Int(min(Double(longAxis), Double(shortAxis) / aspect))
    }

    private func viewportLimits(_ settings: StreamSettings) -> Bool {
        guard let viewportLongestEdge else { return false }
        return viewportLongestEdge < sourceEdge(for: settings)
    }

    private func megabits(_ bitsPerPixel: Double, for settings: StreamSettings) -> Double {
        let edge = Double(shownEdge(settings))
        return bitsPerPixel * min(36_000_000, edge * edge * aspect) * Double(settings.framesPerSecond) / 1_000_000
    }

    // The highest supported rate the codec keeps up with, not below the floor; at the floor, one size step
    // only when the codec falls clearly short of it, then the remaining rate and bitrate steps.
    private func computeReduction(from current: StreamSettings, milliseconds: Double) -> StreamSettings {
        var next = current
        let sustained = 1_000 / milliseconds
        let floor = rateFloor
        if current.framesPerSecond > floor {
            let rate = StreamSettings.frameRates.last(where: { Double($0) <= sustained && $0 < current.framesPerSecond }) ?? floor
            next.framesPerSecond = max(floor, rate)
            return next
        }
        guard shortOfFloor(current, milliseconds: milliseconds) else { return current }
        if let lower = StreamSettings.longestEdges.last(where: { $0 < shownEdge(current) }) {
            next.longestEdge = lower
        } else if let lower = StreamSettings.frameRates.last(where: { $0 < current.framesPerSecond }) {
            next.framesPerSecond = lower
        } else if let lower = bitRates.last(where: { $0 < current.megabits }) {
            next.megabits = lower
        }
        return next
    }

    // At the floor rate and clearly short of it.
    private func shortOfFloor(_ current: StreamSettings, milliseconds: Double) -> Bool {
        let floor = rateFloor
        return current.framesPerSecond <= floor && 1_000 / milliseconds < Double(floor) * Self.computeRateTolerance
    }

    private func computeFits(_ framesPerSecond: Int) -> Bool {
        peakComputeMilliseconds.map { $0 <= Self.computeHeadroom * 1_000 / Double(framesPerSecond) } ?? true
    }

    private func recentlySlow(_ settings: StreamSettings, now: TimeInterval) -> Bool {
        slowEdges[shownEdge(settings)].map { now - $0.leftAt < $0.hold } ?? false
    }

    // An edge is still listed when it is left only if its retry did not last; the next wait is twice as long.
    private mutating func leaveSlowEdge(_ settings: StreamSettings, now: TimeInterval) {
        let edge = shownEdge(settings)
        let hold = slowEdges[edge].map { $0.retriedFor == nil ? $0.hold : min(Self.maximumSlowSizeHold, $0.hold * 2) }
            ?? Self.maximumUpgradeHold
        slowEdges[edge] = SlowEdge(leftAt: now, hold: hold,
                                   windowLimited: slowEdges[edge]?.windowLimited != false && viewportLimits(settings))
    }

    // At the floor rate or above the codec's time per frame is what the produced size costs; below it a Mac
    // host's encoder paces itself to the frame rate. A size tried again that carries frames for as long as
    // it had to wait is no longer a slow one.
    private mutating func noteCompute(_ sample: MediaPathSample, elapsed: TimeInterval) {
        guard let milliseconds = sample.computeMilliseconds, milliseconds > 0 else { return }
        let edge = shownEdge(effective)
        if effective.framesPerSecond >= Self.computeRateFloor {
            if let recent = recentCompute, recent.edge == edge, recent.trueColor == trueColor {
                recentCompute = (edge, trueColor, recent.milliseconds + (milliseconds - recent.milliseconds) / 4, recent.windows + 1)
            } else { recentCompute = (edge, trueColor, milliseconds, 1) }
            // Four windows of 4:2:0 at the edge 4:4:4 was left on show what 4:4:4 cost there.
            if !trueColor, let recent = recentCompute, recent.windows >= 4, let slow = slowTrueColor, !slow.costMeasured,
               slow.edge == edge, let left = slow.milliseconds {
                slowTrueColor?.cost = max(1, left / recent.milliseconds)
                slowTrueColor?.costMeasured = true
            }
        }
        guard sample.bottleneck == nil else { return }
        if let slow = slowEdges[edge], let retriedFor = slow.retriedFor {
            if retriedFor + elapsed + mediaPolicyTimeTolerance >= slow.hold { slowEdges[edge] = nil }
            else { slowEdges[edge]?.retriedFor = retriedFor + elapsed }
        }
        if trueColor, let slow = slowTrueColor, let retriedFor = slow.retriedFor {
            if retriedFor + elapsed + mediaPolicyTimeTolerance >= slow.hold { slowTrueColor = nil }
            else { slowTrueColor?.retriedFor = retriedFor + elapsed }
        }
    }

    // 4:4:4 comes back like a size does: only when the 4:2:0 time per frame, times what 4:4:4 cost when it
    // was left, stays within what keeps a size at the floor rate. Without that cost the wait decides, and
    // after the longest wait it is tried whatever the estimate says.
    private func trueColorFits(now: TimeInterval) -> Bool {
        guard let slow = slowTrueColor, now - slow.leftAt < Self.maximumSlowSizeHold, let cost = slow.cost,
              effective.framesPerSecond >= Self.computeRateFloor,
              let recent = recentCompute, recent.edge == shownEdge(effective), !recent.trueColor else { return true }
        return recent.milliseconds * cost <= 1_000 / (Double(rateFloor) * Self.computeRateTolerance)
    }

    // A size compute pressure left is tried again only when the codec's recent time per frame, grown by the
    // pixels the size adds, stays within what keeps a size at the floor rate: an unchanged codec would end
    // the retry the way the last one ended. Below the floor rate there is no such time and the wait decides.
    // The estimate can be wrong, so once the longest wait has passed the size is tried whatever it says.
    private func computeFits(size candidate: StreamSettings, now: TimeInterval) -> Bool {
        guard let slow = slowEdges[shownEdge(candidate)], now - slow.leftAt < Self.maximumSlowSizeHold,
              effective.framesPerSecond >= Self.computeRateFloor,
              let recent = recentCompute, recent.edge == shownEdge(effective) else { return true }
        let scale = Double(shownEdge(candidate)) / Double(recent.edge)
        return recent.milliseconds * scale * scale <= 1_000 / (Double(rateFloor) * Self.computeRateTolerance)
    }

    private func networkReduction(from current: StreamSettings, factor: Double) -> StreamSettings {
        var next = current
        let target = current.videoMegabits * factor
        if let lower = bitRates.last(where: { Double($0) <= target && $0 < current.megabits }) ?? bitRates.last(where: { $0 < current.megabits }) {
            next.megabits = lower
        }
        return readableSettings(from: next)
    }

    // Smoothness, then sharpness, once the bitrate leaves room for them; otherwise a larger bitrate.
    private mutating func upgrade(now: TimeInterval) -> StreamSettings? {
        guard now >= mappedBitrateHoldUntil, now - lastChangeAt + mediaPolicyTimeTolerance >= 3 else { return nil }
        var next = effective
        if let step = recoveryStep(from: next, now: now) {
            next.megabits = step
            return recommendUpgrade(next, kind: .bitrate, now: now)
        }
        let pixelsDuration = localLatencyLimited ? filledDuration : (next.megabits < upperBound.megabits ? activeDuration : healthyDuration)
        let pixelsBelowCeiling = next.framesPerSecond < upperBound.framesPerSecond || shownEdge(next) < shownEdge(upperBound)
        let sustainedDegradedHealth = !isLocalNetwork && !localLatencyLimited && pixelsBelowCeiling
            && healthyDuration + mediaPolicyTimeTolerance >= max(Self.degradedPixelRecoveryHold, max(upgradeHold, bitrateHold) * 2)
        var bitrateDuration = filledDuration
        if pixelsDuration + mediaPolicyTimeTolerance >= upgradeHold || sustainedDegradedHealth {
            var blockedByBitrate = false
            if let higher = StreamSettings.frameRates.first(where: { $0 > next.framesPerSecond && $0 <= upperBound.framesPerSecond }),
               computeFits(higher) {
                var candidate = next; candidate.framesPerSecond = higher
                if next.videoMegabits >= megabits(Self.comfortableBitsPerPixel, for: candidate) {
                    return recommendUpgrade(candidate, kind: .pixels, now: now)
                }
                blockedByBitrate = true
            }
            if shownEdge(next) < shownEdge(upperBound),
               let higher = StreamSettings.longestEdges.first(where: { $0 > next.longestEdge && $0 <= upperBound.longestEdge }) {
                var candidate = next; candidate.longestEdge = higher
                if !recentlySlow(candidate, now: now), computeFits(size: candidate, now: now) {
                    if next.videoMegabits >= megabits(Self.comfortableBitsPerPixel, for: candidate) {
                        slowEdges[shownEdge(candidate)]?.retriedFor = 0
                        return recommendUpgrade(candidate, kind: .pixels, now: now)
                    }
                    blockedByBitrate = true
                }
            }
            // 4:4:4 returns last, once the size is back where the ceiling has it.
            if let slow = slowTrueColor, !trueColor, shownEdge(next) >= shownEdge(upperBound),
               now - slow.leftAt + mediaPolicyTimeTolerance >= slow.hold, trueColorFits(now: now) {
                slowTrueColor?.retriedFor = 0
                return recommendUpgrade(next, kind: .pixels, trueColor: true, now: now)
            }
            if blockedByBitrate {
                // Desktop activity can justify the bitrate needed for a pixel upgrade after the usual bitrate hold.
                bitrateDuration = sustainedDegradedHealth ? healthyDuration : pixelsDuration
            }
        }
        guard next.megabits < upperBound.megabits, bitrateDuration + mediaPolicyTimeTolerance >= bitrateHold,
              let higher = nextBitrateStep(from: next.megabits) else { return nil }
        next.megabits = higher
        return recommendUpgrade(next, kind: .bitrate, now: now)
    }

    // After network reductions the bitrate first returns to half of what the route carried before them, at
    // most doubling each time. Healthy windows with decoded frames are enough for that: the route carried
    // twice as much minutes ago. Beyond half, or once that is old, a higher bitrate has to be filled again.
    private mutating func recoveryStep(from current: StreamSettings, now: TimeInterval) -> Int? {
        guard let carried = carriedBitrate, !isLocalNetwork else { return nil }
        let goal = bitRates.last(where: { $0 <= min(upperBound.megabits, carried.megabits / 2) }) ?? 0
        guard now - carried.at < MediaStartingBitrate.lifetime, current.megabits < goal else {
            carriedBitrate = nil
            return nil
        }
        guard healthyDuration + mediaPolicyTimeTolerance >= bitrateHold else { return nil }
        return bitRates.last(where: { $0 > current.megabits && $0 <= min(goal, current.megabits * 2) })
            ?? bitRates.first(where: { $0 > current.megabits && $0 <= goal })
    }

    private func nextBitrateStep(from current: Int) -> Int? {
        let target = Double(current) * 1.25
        return bitRates.first(where: { Double($0) >= target && $0 <= upperBound.megabits })
            ?? bitRates.last(where: { $0 > current && $0 <= upperBound.megabits })
    }

    private mutating func recommendUpgrade(_ settings: StreamSettings, kind: UpgradeKind, trueColor: Bool? = nil,
                                           now: TimeInterval) -> StreamSettings {
        let recommended = recommend(settings, trueColor: trueColor, now: now)
        lossBeforeUpgrade = smoothedLoss ?? 0
        pendingUpgrade = kind
        lastAdjustment = .raise
        return recommended
    }

    private mutating func recommend(_ settings: StreamSettings, trueColor: Bool? = nil, now: TimeInterval) -> StreamSettings {
        pending = settings; pendingTrueColor = trueColor; pendingUpgrade = nil; lastChangeAt = now; lossProbe = nil; resetEvidence()
        return settings
    }

    private mutating func recommendReduction(_ settings: StreamSettings, trueColor: Bool? = nil, adjustment: Adjustment,
                                             now: TimeInterval) -> StreamSettings {
        lastAdjustment = adjustment
        if adjustment == .network {
            if bitrateUpgradedAt != nil, let carried = carriedBitrate {
                // A step back up did not hold: the route no longer carries what it did.
                carriedBitrate = (carried.megabits / 2, carried.at)
            } else if let settled = settledMegabits, settled > settings.megabits, settled > carriedBitrate?.megabits ?? 0 {
                carriedBitrate = (settled, now)
            }
        }
        if bitrateUpgradedAt != nil {
            bitrateHold = min(Self.maximumBitrateHold, bitrateHold * 2)
            bitrateUpgradedAt = nil
        }
        if pixelsUpgradedAt != nil {
            upgradeHold = min(Self.maximumUpgradeHold, upgradeHold * 2)
            pixelsUpgradedAt = nil
        }
        return recommend(settings, trueColor: trueColor, now: now)
    }

    // An applied upgrade that survives probation proves that level; later pressure starts from the short hold.
    private mutating func settleUpgrade(now: TimeInterval) {
        if let at = bitrateUpgradedAt, now - at + mediaPolicyTimeTolerance >= Self.upgradeProbation {
            bitrateUpgradedAt = nil
            bitrateHold = Self.initialBitrateHold
        }
        if let at = pixelsUpgradedAt, now - at + mediaPolicyTimeTolerance >= Self.upgradeProbation {
            pixelsUpgradedAt = nil
            upgradeHold = Self.initialUpgradeHold
        }
    }

    private mutating func resetEvidence() {
        mappedCreditWaitDuration = 0
        computeDuration = 0; congestedDuration = 0; healthyDuration = 0; activeDuration = 0; filledDuration = 0; lastBottleneck = nil
        peakComputeMilliseconds = nil; localRoundTripCongestedDuration = 0; lossEvidence = LossEvidence()
    }
}
