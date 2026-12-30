import Foundation

/// Standalone policy API retained for existing callers. Active desktop sessions
/// use RelayPeerAgent for peer selection and MediaPathPolicy for video transport.
public enum TransportPathKind: UInt8, Comparable, CaseIterable, Sendable {
    case p2p = 0
    case udpRelay = 1
    case tlsRelay = 2

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// Quality-based path selection. Latency is in seconds and loss is a fraction from zero to one.
/// Pass missing P2P probe windows as nil; they interrupt a healthy recovery streak.
public struct TransportPathStateMachine: Sendable {
    public static let minimumSamples = 15
    public private(set) var path: TransportPathKind
    public private(set) var manualSwitched = false
    private let downgradeLoss: Double
    private let downgradeLatency: TimeInterval
    private var samples: [(loss: Double, latency: TimeInterval)] = []
    private var healthyP2PSince: TimeInterval?
    private var lastSampleAt: TimeInterval?

    public init(path: TransportPathKind = .p2p, downgradeLoss: Double = 0.10, downgradeLatency: TimeInterval = 0.2) {
        self.path = path
        self.downgradeLoss = downgradeLoss
        self.downgradeLatency = downgradeLatency
    }

    @discardableResult
    public mutating func update(loss: Double, latency: TimeInterval, p2pProbeLoss: Double? = nil,
                                p2pProbeLatency: TimeInterval? = nil, now: TimeInterval) -> TransportPathKind {
        guard !manualSwitched, now.isFinite else { return path }
        if let lastSampleAt, now < lastSampleAt { resetSamples() }
        lastSampleAt = now

        if let next = TransportPathKind(rawValue: path.rawValue + 1),
           (0...1).contains(loss), latency.isFinite, latency >= 0 {
            samples.append((loss, latency))
            if samples.count > Self.minimumSamples { samples.removeFirst() }
            if samples.count == Self.minimumSamples,
               samples.reduce(0, { $0 + ($1.loss - downgradeLoss) }) > 0
                || samples.reduce(0, { $0 + ($1.latency - downgradeLatency) }) > 0 {
                transition(to: next)
                return path
            }
        }

        guard path != .p2p, let p2pProbeLoss, (0..<0.02).contains(p2pProbeLoss),
              let p2pProbeLatency, (0..<0.08).contains(p2pProbeLatency) else {
            healthyP2PSince = nil
            return path
        }
        let since = healthyP2PSince ?? now
        healthyP2PSince = since
        if now - since >= 30 { transition(to: .p2p) }
        return path
    }

    public mutating func switchManually(to path: TransportPathKind) {
        manualSwitched = true
        transition(to: path)
    }

    public mutating func resumeAutomaticSelection() {
        manualSwitched = false
        resetSamples()
    }

    private mutating func transition(to path: TransportPathKind) {
        self.path = path
        resetSamples()
    }

    private mutating func resetSamples() {
        samples.removeAll(keepingCapacity: true)
        healthyP2PSince = nil
        lastSampleAt = nil
    }
}
