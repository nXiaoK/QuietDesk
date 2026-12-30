import Foundation

// Snapshot the sender's budget once per UDP frame. Both the legacy parity
// packet and negotiated block FEC must respect the same per-frame byte cap.
struct MediaDatagramProtection {
    let settings: StreamSettings
    let bytesPerSecond: Double
    let queuedBytes: Int
    let roundTrip: TimeInterval
    let deliveryRoundTrip: TimeInterval
    let interleaved: Bool
    let repairLoad: Bool
    let recentLoss: Bool

    private var perFrameBudget: Double {
        Double(settings.videoKbps) * 125.0 / Double(max(1, settings.framesPerSecond))
    }

    private var protectMore: Bool { recentLoss || roundTrip >= 0.015 }

    func blocks(isIDR: Bool, refreshing: Bool, fragmentCount: Int, payloadBytes: Int,
                limit: Int) -> [BlockFECPlanner.BlockDescriptor] {
        let count = parityCount(isIDR: isIDR, refreshing: refreshing, fragmentCount: fragmentCount,
                                payloadBytes: payloadBytes, limit: limit)
        return MediaSession.udpFECPlan(fragments: fragmentCount, parityPerBlock: count,
                                       protectTail: interleaved && !isIDR && !refreshing && recentLoss,
                                       bytesPerSecond: bytesPerSecond, queuedBytes: queuedBytes, roundTrip: deliveryRoundTrip)
    }

    private func parityCount(isIDR: Bool, refreshing: Bool, fragmentCount: Int, payloadBytes: Int, limit: Int) -> Int {
        guard limit >= 2, (2...limit).contains(fragmentCount) else { return 0 }
        // Frames queued behind the pacer are the large ones of a scroll or a video. On a path that is
        // losing they need parity most, so a short backlog keeps one step less of it instead of none.
        let backlogged = queuedBytes > 0
        if Double(queuedBytes) > bytesPerSecond * MediaSession.videoBacklogThreshold {
            guard settings.megabits > 2, interleaved, repairLoad || recentLoss, !isIDR, !refreshing else { return 0 }
            return MediaSession.canProtectQueuedPrediction(fragments: fragmentCount, queuedBytes: queuedBytes,
                                                    bytesPerSecond: bytesPerSecond, roundTrip: deliveryRoundTrip) ? 1 : 0
        }
        if refreshing || (repairLoad && interleaved && !backlogged) {
            return MediaSession.lossParityCount(fragments: fragmentCount, bytesPerSecond: bytesPerSecond,
                                        queuedBytes: queuedBytes, roundTrip: deliveryRoundTrip,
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
        let budgetScale = protectMore ? 1.35 : 1.15
        let singleBlockBurst = recentLoss && !backlogged && settings.megabits > 2
            && (3...BlockFECPlanner.maximumBlockDataCount).contains(fragmentCount)
            && Double(MediaFragment.maximumDatagramBytes + 1) / bytesPerSecond <= min(0.004, deliveryRoundTrip / 4)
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

    func shouldEmitParity(isIDR: Bool, fragmentCount: Int, payloadBytes: Int) -> Bool {
        guard !isIDR, (2...MediaFrameParity.maximumProtectedFragments).contains(fragmentCount),
              queuedBytes == 0 else { return false }
        let budgetScale = protectMore ? 1.0 : 0.85
        let maxCount = protectMore ? MediaFrameParity.maximumProtectedFragments : 6
        return fragmentCount <= maxCount
            && Double(payloadBytes + MediaFragment.maximumPayloadBytes) <= perFrameBudget * budgetScale
    }
}

extension MediaSession {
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
}
