import Foundation

/// Decides when a viewer on a platform relay should move to another node.
/// It only sees this session's own round trips, so a node is judged by the samples taken while on it.
public struct RelayAutoSwitchPolicy: Sendable {
    /// Consecutive five-second samples that must all be poor before the node counts as stalling.
    public static let sustainedSamples = 4
    public static let poorRoundTrip = 300.0
    /// With corroborated media loss a lower delay already makes the picture stutter.
    public static let poorRoundTripWithLoss = 150.0
    public static let cooldown: TimeInterval = 60
    public static let recordLifetime: TimeInterval = 600
    /// A known node must be this much faster than the current one to be worth an interruption.
    public static let requiredGain = 0.8

    private struct Record: Sendable {
        var roundTrip: Double
        var at: TimeInterval
    }

    private var node = ""
    private var recent: [Double] = []
    private var poorStreak = 0
    private var records: [String: Record] = [:]
    private var restAfter: TimeInterval = 0

    public init() {}

    /// Starts judging `node`; the cooldown lets its connection and media settle first.
    public mutating func begin(node: String, at now: TimeInterval) {
        guard node != self.node else { return }
        self.node = node
        recent = []
        poorStreak = 0
        restAfter = now + Self.cooldown
    }

    /// Returns true once the current node has been poor for the whole sustained window.
    public mutating func observe(roundTrip: Double, lossHigh: Bool, at now: TimeInterval) -> Bool {
        guard !node.isEmpty, roundTrip.isFinite, roundTrip >= 0 else { return false }
        recent.append(roundTrip)
        if recent.count > Self.sustainedSamples { recent.removeFirst() }
        records[node] = Record(roundTrip: recent.sorted()[recent.count / 2], at: now)
        poorStreak = roundTrip >= (lossHigh ? Self.poorRoundTripWithLoss : Self.poorRoundTrip) ? poorStreak + 1 : 0
        return poorStreak >= Self.sustainedSamples && now >= restAfter
    }

    /// Picks a node not measured recently, else the fastest measured one that clearly beats the current node.
    public mutating func target(among nodes: [String], at now: TimeInterval) -> String? {
        records = records.filter { now - $0.value.at <= Self.recordLifetime }
        guard let current = records[node] else { return nil }
        let others = nodes.filter { $0 != node }
        if let untried = others.first(where: { records[$0] == nil }) { return untried }
        return others.compactMap { id in records[id].map { (id, $0.roundTrip) } }
            .filter { $0.1 <= current.roundTrip * Self.requiredGain }
            .min { $0.1 < $1.1 }?.0
    }

    /// Spaces attempts out after a switch was started, refused or found no target.
    public mutating func rest(at now: TimeInterval) {
        poorStreak = 0
        restAfter = now + Self.cooldown
    }
}
