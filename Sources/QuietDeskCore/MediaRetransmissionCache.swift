import Foundation

public enum MediaFrameTerminalReason: Sendable { case decoded, expired, superseded }

public enum MediaSendEvent: Sendable {
    case retransmit([MediaFragment])
    case terminal(header: MediaFrameHeader, sequence: UInt32, reason: MediaFrameTerminalReason)
    case recoveryRequired(MediaFrameHeader)
}

// Deadlines are in this sender's clock domain, normally capture time plus a bounded media budget.
public final class MediaRetransmissionCache {
    public private(set) var stream: MediaStreamID
    public private(set) var requiresRecovery = false
    public private(set) var bufferedBytes = 0
    public var pendingFrameCount: Int { frames.count }
    private var limits: MediaBufferLimits
    private var clock: MediaBufferClock
    private var nextFrameID: UInt64
    private var nextPacketSequence: UInt64 = 1
    private var awaitingIDR: MediaFrameHeader?
    private var needsFirstIDR = true
    private var frames: [UInt64: CachedFrame] = [:]
    private var highestInserted: UInt64?
    private var refreshID: UInt64?

    // A paced frame can still be leaving the sender when the first block requests
    // repair. Each fragment has its own cooldown and finite transmission allowance.
    // Allocate only on loss, bounded by the locally generated fragment count.
    private final class RepairHistory {
        struct Entry {
            var count = 0
            var sentAt: TimeInterval = 0
        }
        var entries: [Entry]
        var tailRepairs = 0
        init(count: Int) { entries = Array(repeating: Entry(), count: count) }
    }

    private struct CachedFrame {
        let header: MediaFrameHeader
        let sequence: UInt32
        let fragments: [MediaFragment]
        let bytes: Int
        let insertedAt: TimeInterval
        let extraBudget: TimeInterval
        var deadline: TimeInterval
        var reassembledAt: TimeInterval?
        var reassembled: Bool { reassembledAt != nil }
        var repairs: RepairHistory?
        // When pacing of the original fragments finished, and whether the receiver reported on the
        // frame since: reassembled, or asked for some of it.
        var submittedAt: TimeInterval?
        var slowestPacingRate: Double?
        var finalRetryLimit: TimeInterval?
        var heard = false
        var probes = 0
        var lastProbeAt: TimeInterval?
    }
    public static let maximumTailProbes = 2

    public init(stream: MediaStreamID, firstFrameID: UInt64 = 1, limits: MediaBufferLimits = .init(),
                clock: @escaping () -> TimeInterval = { SessionClock.now }) throws {
        try limits.validate()
        self.clock = try MediaBufferClock(source: clock)
        guard firstFrameID < UInt64.max else { throw DeskError.invalid("媒体时钟或初始帧号无效") }
        self.stream = stream
        self.nextFrameID = firstFrameID
        self.limits = limits
    }

    public func updateLimits(_ limits: MediaBufferLimits) {
        guard (try? limits.validate()) != nil else { return }
        let grew = limits.frameTimeToLive > self.limits.frameTimeToLive
        self.limits = limits
        guard grew else { return }
        for id in frames.keys {
            guard var cached = frames[id], !cached.header.isIDR, !cached.reassembled else { continue }
            let maximumDeadline = cached.insertedAt + limits.keyFrameTimeToLive
            let extended = min(maximumDeadline, cached.insertedAt + limits.frameTimeToLive + cached.extraBudget)
            if extended > cached.deadline {
                cached.deadline = extended
                frames[id] = cached
            }
        }
    }

    // On an insertion error after encoding, the caller must abandon that reference chain and replace the epoch.
    public func insert(_ frame: MediaFrame, deadline: TimeInterval) throws -> [MediaFragment] {
        try insert(frame, deadline: deadline, pacingRate: limits.udpPacing?.bytesPerSecond)
    }

    // The effective rate can already be below the configured target while
    // the low-rate sender drains. A rebound must not renew that budget.
    package func insert(_ frame: MediaFrame, deadline: TimeInterval, pacingRate: Double?) throws -> [MediaFragment] {
        let now = clock.now()
        guard !requiresRecovery, frame.header.stream == stream, frame.header.frameID == nextFrameID,
              nextFrameID < UInt64.max, awaitingIDR == nil,
              !needsFirstIDR || frame.header.isIDR, deadline.isFinite, deadline > now else {
            throw DeskError.invalid("媒体帧顺序、恢复屏障或截止时间无效")
        }
        let payloadBytes = frame.packetBytes.count
        guard payloadBytes <= limits.maximumFrameBytes else { throw DeskError.invalid("媒体帧超过缓存上限") }
        let count = (payloadBytes + MediaFragment.maximumPayloadBytes - 1) / MediaFragment.maximumPayloadBytes
        let bytes = payloadBytes + count * MediaFragment.encodedHeaderBytes
        guard frames.count < limits.maximumFrames, bytes <= limits.maximumBufferedBytes - bufferedBytes,
              nextPacketSequence < UInt64.max - UInt64(count) else {
            throw DeskError.invalid("媒体发送窗口或缓存已满")
        }
        let fragments = try MediaFragment.fragment(frame: frame, startingPacketSequence: nextPacketSequence)
        nextPacketSequence += UInt64(count)
        let extraBudget = frame.header.isIDR ? 0 : max(0, deadline - now - limits.frameTimeToLive)
        frames[frame.header.frameID] = CachedFrame(header: frame.header, sequence: frame.packet.sequence,
                                                 fragments: fragments, bytes: bytes,
                                                 insertedAt: now, extraBudget: extraBudget, deadline: deadline,
                                                 slowestPacingRate: pacingRate)
        bufferedBytes += bytes
        nextFrameID += 1
        highestInserted = frame.header.frameID
        if needsFirstIDR { awaitingIDR = frame.header }
        return fragments
    }

    /// The encoder has submitted a refresh referencing an already decoded
    /// picture. Keep both sequence spaces monotonic across the abandoned range.
    package func resumeFromReference(stream: MediaStreamID, frameID: UInt64) -> Bool {
        guard self.stream == stream, requiresRecovery, !needsFirstIDR, frames.isEmpty,
              nextFrameID == frameID, frameID < UInt64.max else { return false }
        requiresRecovery = false
        refreshID = frameID
        return true
    }

    public func frameHeader(for frameID: UInt64) -> MediaFrameHeader? {
        frames[frameID]?.header
    }

    package func decodeBacklog(for header: MediaFrameHeader) -> (delay: TimeInterval, depth: Int)? {
        guard !header.isIDR, let frame = frames[header.frameID], frame.header == header,
              let reassembledAt = frame.reassembledAt, frame.repairs == nil, frame.probes == 0,
              frames.keys.min() == header.frameID else { return nil }
        let depth = frames.values.lazy.filter { $0.reassembled && !$0.header.isIDR }.count
        return (clock.now() - reassembledAt, depth)
    }

    // A bandwidth reduction can put the last original beyond the old
    // deadline. Account only for the unsent prefix through this frame.
    // A rate oscillation cannot buy the same time twice.
    package func pacingSlowed(_ header: MediaFrameHeader, remainingBytes: Int, from oldRate: Double, to newRate: Double) {
        guard oldRate.isFinite, newRate.isFinite, newRate > 0, newRate < oldRate, remainingBytes > 0,
              !requiresRecovery, limits.udpPacing != nil, !header.isIDR, header.frameID != refreshID,
              var cached = frames[header.frameID], cached.header == header,
              !cached.reassembled, cached.submittedAt == nil, let slowest = cached.slowestPacingRate,
              slowest.isFinite, newRate < slowest, clock.now() < cached.deadline else { return }
        let extra = Double(remainingBytes) * (1 / newRate - 1 / min(slowest, oldRate))
        let latest = cached.insertedAt + min(MediaBufferLimits.maximumPacedLifetime, limits.keyFrameTimeToLive)
        cached.deadline = max(cached.deadline, min(latest, cached.deadline + extra))
        cached.slowestPacingRate = newRate
        frames[header.frameID] = cached
    }

    /// The sender finished pacing a frame's original fragments.
    public func originalsSubmitted(_ header: MediaFrameHeader) {
        originalsSubmitted(header, feedbackBudget: 0)
    }

    package func originalsSubmitted(_ header: MediaFrameHeader, feedbackBudget: TimeInterval) {
        guard header.stream == stream, var cached = frames[header.frameID], cached.header == header,
              cached.submittedAt == nil else { return }
        let now = clock.now()
        cached.submittedAt = now
        // Repairs for older frames can overtake this prediction in the pacer.
        // Restore only the missing feedback time once, on local submission.
        // A probe or duplicate cannot move the local hard limit.
        if let pacing = limits.udpPacing, !header.isIDR, header.frameID != refreshID,
           !cached.reassembled, now < cached.deadline, feedbackBudget.isFinite, feedbackBudget > 0 {
            let latest = cached.insertedAt + limits.keyFrameTimeToLive
            let cap = min(latest, now + 0.25)
            cached.deadline = max(cached.deadline, min(cap, now + feedbackBudget))
            if header.frameID == highestInserted, pacing.bytesPerSecond <= VideoSendPacing(megabits: 2).bytesPerSecond,
               cached.deadline <= cap {
                cached.finalRetryLimit = cap
            }
        }
        frames[header.frameID] = cached
    }

    /// A receiver asks for fragments only below something it received, so the newest frame is the one it
    /// cannot ask for: lost whole with nothing after it, such as the last small frame before the screen
    /// goes still, it stays unknown until the sender's deadline replaces the whole reference chain.
    /// After a quiet round trip without any word about that frame, its last fragment goes out again:
    /// that completes a single-fragment frame and shows the receiver what else to ask for.
    /// Older frames need no probe; the receiver sees their gap below the newer ones. A stream that keeps
    /// sending is therefore never probed, however late a queueing path makes its feedback.
    public func tailProbes(estimatedRoundTrip: TimeInterval) -> [MediaSendEvent] {
        guard !requiresRecovery, estimatedRoundTrip.isFinite, estimatedRoundTrip >= 0,
              let newest = highestInserted, var cached = frames[newest],
              !cached.heard, !cached.reassembled, cached.probes < Self.maximumTailProbes,
              let submittedAt = cached.submittedAt, let last = cached.fragments.last else { return [] }
        let now = clock.now()
        let quiet = max(0.03, estimatedRoundTrip * 1.5 + 0.02)
        guard now - (cached.lastProbeAt ?? submittedAt) >= quiet * Double(cached.probes + 1),
              now + estimatedRoundTrip + limits.repairSafetyMargin < cached.deadline else { return [] }
        cached.probes += 1
        cached.lastProbeAt = now
        frames[newest] = cached
        return [.retransmit([last])]
    }

    private func heard(_ id: UInt64) {
        guard var cached = frames[id], !cached.heard else { return }
        cached.heard = true
        frames[id] = cached
    }

    public func handle(_ feedback: MediaFeedback, estimatedRoundTrip: TimeInterval) -> [MediaSendEvent] {
        guard feedback.header.stream == stream, !requiresRecovery,
              let frame = frames[feedback.header.frameID] else { return [] }
        // An unknown missing frame can carry a guessed IDR flag.
        if feedback.kind != .expired && feedback.kind != .nack && frame.header != feedback.header { return [] }
        let now = clock.now()
        // Apply positive receipts while the generation is live. A callback can reach
        // this queue just after its deadline but ahead of the expiration timer.
        var events: [MediaSendEvent] = []
        switch feedback.kind {
        case .decoded:
            // Repeated cumulative decode status recovers a lost earlier ACK without retransmitting video.
            let confirmed = frames.keys.filter { $0 <= feedback.header.frameID }.sorted()
            for id in confirmed {
                if let frame = remove(id) {
                    events.append(.terminal(header: frame.header, sequence: frame.sequence, reason: .decoded))
                }
            }
            if let awaitingIDR, feedback.header.frameID >= awaitingIDR.frameID {
                self.awaitingIDR = nil
                needsFirstIDR = false
            }
        case .expired:
            return invalidate(at: frame.header)
        case .reassembled:
            heard(feedback.header.frameID)
            if var cached = frames[feedback.header.frameID] {
                if !cached.reassembled {
                    cached.reassembledAt = now
                    if let timeout = limits.completedFrameTimeToLive {
                        cached.deadline = max(cached.deadline, now + timeout)
                    }
                }
                frames[feedback.header.frameID] = cached
            }
        case .nack:
            heard(feedback.header.frameID)
            guard var cached = frames[feedback.header.frameID], !cached.reassembled,
                  estimatedRoundTrip.isFinite, estimatedRoundTrip >= 0,
                  now < cached.deadline,
                  let last = feedback.missingRanges.last,
                  Int(last.first) + Int(last.count) <= cached.fragments.count else { return events }
            // A negotiated reference refresh also repairs the whole chain. Give it
            // the keyframe allowance, still inside the shorter predictive deadline.
            let protectsChain = cached.header.isIDR || cached.header.frameID == refreshID
            let limit = protectsChain ? limits.maximumKeyFrameRepairRounds : limits.maximumRepairRounds
            guard limit > 0 else { return events }
            let interval = max(limits.nackInterval, estimatedRoundTrip)
            // A small final update may have no successor. Allow it one
            // last repair. Large predictions share at most four extra
            // repairs per frame, with at most two extras per fragment.
            let holes = feedback.missingRanges.reduce(0) { $0 + Int($1.count) }
            let newest = cached.header.frameID == highestInserted
            let sizeBudget = min(4, cached.fragments.count / MediaBufferLimits.largePredictionFragments)
            let tailBudget = newest ? max(1, sizeBudget) : sizeBudget
            let repairTail = limits.udpPacing != nil && !protectsChain && limit == 2
                && cached.submittedAt != nil && holes <= tailBudget
            // A lost reply can consume the last RTT at low rates. Only a
            // repeat repair for the newest frame may use the remaining time
            // reserved at submission. Silence keeps the ordinary deadline.
            let finish = now + estimatedRoundTrip + limits.repairSafetyMargin
            let lateRetry = finish >= cached.deadline
            if newest, repairTail, let history = cached.repairs, let cap = cached.finalRetryLimit {
                // If the second repair arrives within a NACK interval of the
                // deadline, a lost response can prevent a third attempt. Count
                // the same one-shot allowance even when the ordinary feedback
                // budget already reached the 250 ms submission cap.
                let nextRound = min(0.05, estimatedRoundTrip + limits.nackInterval)
                let sent = history.entries[Int(last.first)].count
                let lastChance = holes == 1 && history.tailRepairs + 2 <= tailBudget
                    && ((sent == limit && finish + nextRound >= cached.deadline)
                        || (sent == limit - 1 && finish + min(nextRound, limits.nackInterval) >= cached.deadline))
                if lateRetry || lastChance {
                    let due = min(cap, cached.deadline + estimatedRoundTrip + limits.nackInterval)
                    let reserve = lastChance ? min(cached.insertedAt + limits.keyFrameTimeToLive, due + nextRound) : due
                    let allowed = max(cached.deadline, reserve)
                    guard finish < allowed else { return events }
                    // Commit only when at least one fragment passes cooldown.
                    cached.deadline = allowed
                    cached.finalRetryLimit = nil
                }
            } else if lateRetry {
                return events
            }
            let history = cached.repairs ?? RepairHistory(count: cached.fragments.count)
            // A burst can take both repairs together. Close to expiry, let
            // the newest frame retry both if there is credit for the pair.
            // Keep the same per-fragment cooldown and delivery deadline.
            let retryPair = repairTail && newest && holes == 2 && history.tailRepairs + holes <= tailBudget
                && cached.deadline - now <= 3 * interval
            var fragments: [MediaFragment] = []
            // MediaFeedback validates sorted, non-overlapping, positive ranges.
            for range in feedback.missingRanges {
                let end = Int(range.first) + Int(range.count)
                for index in Int(range.first)..<end {
                    let entry = history.entries[index]
                    guard entry.count == 0 ? !lateRetry : now - entry.sentAt >= interval else { continue }
                    if entry.count >= limit {
                        guard repairTail, history.tailRepairs < tailBudget,
                              entry.count == limit || ((holes == 1 || retryPair) && entry.count == limit + 1) else { continue }
                        history.tailRepairs += 1
                    }
                    history.entries[index] = .init(count: entry.count + 1, sentAt: now)
                    fragments.append(cached.fragments[index])
                }
            }
            guard !fragments.isEmpty else { return events }
            cached.repairs = history
            frames[feedback.header.frameID] = cached
            events.append(.retransmit(fragments))
        }
        return events
    }

    public func expire() -> [MediaSendEvent] { expire(at: clock.now()) }

    public func replaceStream(_ stream: MediaStreamID, firstFrameID: UInt64 = 1) -> [MediaSendEvent] {
        var events: [MediaSendEvent] = []
        for id in frames.keys.sorted() {
            if let frame = remove(id) { events.append(.terminal(header: frame.header, sequence: frame.sequence, reason: .superseded)) }
        }
        self.stream = stream
        nextFrameID = firstFrameID
        nextPacketSequence = 1
        awaitingIDR = nil
        needsFirstIDR = true
        requiresRecovery = firstFrameID == UInt64.max
        highestInserted = nil
        refreshID = nil
        return events
    }

    private func remove(_ id: UInt64) -> CachedFrame? {
        guard let frame = frames.removeValue(forKey: id) else { return nil }
        bufferedBytes -= frame.bytes
        return frame
    }

    private func expire(at now: TimeInterval) -> [MediaSendEvent] {
        guard !requiresRecovery, let frame = frames.values.filter({ now >= $0.deadline })
            .min(by: { $0.header.frameID < $1.header.frameID }) else { return [] }
        return invalidate(at: frame.header)
    }

    private func invalidate(at header: MediaFrameHeader) -> [MediaSendEvent] {
        guard !requiresRecovery else { return [] }
        requiresRecovery = true
        var events: [MediaSendEvent] = []
        for id in frames.keys.sorted() {
            if let frame = remove(id) { events.append(.terminal(header: frame.header, sequence: frame.sequence, reason: .expired)) }
        }
        awaitingIDR = nil
        events.append(.recoveryRequired(header))
        return events
    }
}
