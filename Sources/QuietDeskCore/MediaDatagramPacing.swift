import Foundation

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

extension MediaSession {
    static let videoBacklogThreshold: TimeInterval = 0.10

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

    // Charge fragment headers and parity against the same wire budget.
    public static func udpPacingBytesPerSecond(megabits: Int) -> Double {
        VideoSendPacing(megabits: megabits).bytesPerSecond
    }

    public static func udpPacingBurstBytes(megabits: Int) -> Double {
        udpPacingBurstBytes(rate: udpPacingBytesPerSecond(megabits: megabits))
    }

    static func udpPacingBurstBytes(rate: Double) -> Double {
        min(32_768.0, max(Double(MediaFragment.maximumDatagramBytes + 1) * 4, rate * 0.008))
    }

    /// Time the pacer needs for a frame and the parity shards sent with it.
    public static func udpPacingSpan(payloadBytes: Int, megabits: Int, parityShards: Int = 0) -> TimeInterval {
        udpPacingSpan(payloadBytes: payloadBytes, rate: udpPacingBytesPerSecond(megabits: megabits), parityShards: parityShards)
    }

    static func udpPacingSpan(payloadBytes: Int, rate: Double, parityShards: Int) -> TimeInterval {
        guard payloadBytes > 0 else { return 0 }
        let fragments = max(1, (payloadBytes + MediaFragment.maximumPayloadBytes - 1) / MediaFragment.maximumPayloadBytes)
        let wireBytes = payloadBytes + fragments * (1 + MediaFragment.encodedHeaderBytes)
            + max(0, parityShards) * (1 + MediaFrameFECShard.encodedHeaderBytes + MediaFragment.maximumPayloadBytes)
        return Double(wireBytes) / rate
    }
}
