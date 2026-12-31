import Foundation

public struct MediaBufferLimits: Sendable {
    public static let legacyFrameWindow = 3
    public static let receiveFrameWindow = 6
    public static let maximumDynamicFrameWindow = 24

    public static func recommendedFrameWindow(framesPerSecond: Int, roundTripSeconds: TimeInterval? = nil) -> Int {
        let fps = max(1, min(240, framesPerSecond))
        let baseline = fps > 60 ? 8 : fps >= 60 ? Self.receiveFrameWindow : 4
        guard let rtt = roundTripSeconds, rtt.isFinite, rtt > 0 else { return baseline }
        let bdp = Int(ceil(Double(fps) * min(1.0, rtt) * 1.5)) + 3
        return min(Self.maximumDynamicFrameWindow, max(baseline, bdp))
    }

    public let maximumFrameBytes: Int
    public let maximumBufferedBytes: Int
    public let maximumFrames: Int
    public let frameTimeToLive: TimeInterval
    public let keyFrameTimeToLive: TimeInterval
    // Optional decode/confirmation budget after full receipt; nil preserves the delivery deadline.
    public let completedFrameTimeToLive: TimeInterval?
    public let reorderDelay: TimeInterval
    public let nackInterval: TimeInterval
    public let acknowledgementRepeatInterval: TimeInterval
    public let maximumRepairRounds: Int
    // A keyframe is the recovery itself. One that a full queue or a loss burst left incomplete after two
    // rounds would otherwise wait out its deadline and be sent again whole; while the deadline allows,
    // asking again for what is still missing is the cheaper way.
    public let maximumKeyFrameRepairRounds: Int
    public let repairSafetyMargin: TimeInterval
    public var maximumConcurrentDecodes: Int
    // Live UDP only. IDRs, reference refreshes and callers using custom
    // repair limits retain their existing retransmission budgets.
    package var udpPacing: VideoSendPacing?
    static let largePredictionFragments = 2 * BlockFECPlanner.maximumBlockDataCount
    static let maximumPacedLifetime: TimeInterval = 1.5
    var predictionRepairGrace: TimeInterval { min(0.125, frameTimeToLive / 2) }
    // Match the outer media transaction. A slow IDR may take longer than
    // five seconds, but must never keep a dead transaction alive.
    static let transactionLifetime: TimeInterval = 8
    var subMegabitPacketTime: TimeInterval? {
        guard let rate = udpPacing?.bytesPerSecond, rate > 0, rate < 125_000 else { return nil }
        return Double(MediaFragment.maximumDatagramBytes + 1) / rate
    }

    public init(maximumFrameBytes: Int = MediaFrame.maximumPacketBytes,
                maximumBufferedBytes: Int = 32 * 1_024 * 1024, maximumFrames: Int = Self.legacyFrameWindow,
                frameTimeToLive: TimeInterval = 0.15, keyFrameTimeToLive: TimeInterval = 2.0,
                reorderDelay: TimeInterval = 0.003,
                nackInterval: TimeInterval = 0.01, acknowledgementRepeatInterval: TimeInterval = 0.02,
                maximumRepairRounds: Int = 2, repairSafetyMargin: TimeInterval = 0.005,
                completedFrameTimeToLive: TimeInterval? = nil, maximumKeyFrameRepairRounds: Int = 6,
                maximumConcurrentDecodes: Int = 1) {
        self.maximumFrameBytes = maximumFrameBytes
        self.maximumBufferedBytes = maximumBufferedBytes
        self.maximumFrames = maximumFrames
        self.frameTimeToLive = frameTimeToLive
        self.keyFrameTimeToLive = keyFrameTimeToLive
        self.completedFrameTimeToLive = completedFrameTimeToLive
        self.reorderDelay = reorderDelay
        self.nackInterval = nackInterval
        self.acknowledgementRepeatInterval = acknowledgementRepeatInterval
        self.maximumRepairRounds = maximumRepairRounds
        self.maximumKeyFrameRepairRounds = maximumKeyFrameRepairRounds
        self.repairSafetyMargin = repairSafetyMargin
        self.maximumConcurrentDecodes = maximumConcurrentDecodes
    }

    func validate() throws {
        guard (1...MediaFrame.maximumPacketBytes).contains(maximumFrameBytes), maximumBufferedBytes > 0,
              (1...64).contains(maximumFrames), frameTimeToLive.isFinite, frameTimeToLive > 0,
              keyFrameTimeToLive.isFinite, keyFrameTimeToLive > 0,
              completedFrameTimeToLive.map({ $0.isFinite && $0 > 0 }) ?? true,
              reorderDelay.isFinite, reorderDelay >= 0, reorderDelay < min(frameTimeToLive, keyFrameTimeToLive),
              nackInterval.isFinite, nackInterval > 0,
              acknowledgementRepeatInterval.isFinite, acknowledgementRepeatInterval > 0,
              (0...16).contains(maximumRepairRounds), (0...16).contains(maximumKeyFrameRepairRounds),
              (1...4).contains(maximumConcurrentDecodes),
              repairSafetyMargin.isFinite, repairSafetyMargin >= 0 else {
            throw DeskError.invalid("媒体缓存或时限配置无效")
        }
    }
}

// One clock per buffer. A late or invalid reading must not rewind a deadline
// or transfer time from another stream, including after a local stream reset.
package struct MediaBufferClock {
    private let source: () -> TimeInterval
    private var last: TimeInterval

    package init(source: @escaping () -> TimeInterval) throws {
        let initial = source()
        guard initial.isFinite else { throw DeskError.invalid("媒体时钟或初始帧号无效") }
        self.source = source
        last = initial
    }

    package mutating func now() -> TimeInterval {
        let value = source()
        if value.isFinite { last = max(last, value) }
        return last
    }
}

// Round trips through a growing queue should not themselves increase the
// number of frames admitted to it. Only gate future capture; the cache keeps
// every credit already issued, including those of the old, larger window.
package struct MediaDeliveryWindow {
    private var baseline: (seconds: TimeInterval, at: TimeInterval)?
    private var lastAt: TimeInterval?
    private var delayed = 0
    private var heldUntil: TimeInterval = -.infinity
    package private(set) var limit: Int?

    package init() {}

    package mutating func observe(_ seconds: TimeInterval, at now: TimeInterval, fps: Int) {
        guard now.isFinite, seconds.isFinite, (0..<5).contains(seconds), fps > 0,
              lastAt.map({ now >= $0 }) ?? true else { return }
        if let lastAt, now - lastAt > 0.5 { self = Self() }
        lastAt = now
        if let floor = baseline, now - floor.at <= 15, seconds > floor.seconds {
            delayed = seconds - floor.seconds >= 0.050 ? min(delayed + 1, 3) : 0
            if delayed >= 3 {
                let credits = Int(ceil(floor.seconds * Double(min(fps, 240)))) + 2
                limit = min(MediaBufferLimits.maximumDynamicFrameWindow, max(MediaBufferLimits.legacyFrameWindow, credits))
                heldUntil = now + 1
            }
        } else {
            baseline = (seconds, now)
            delayed = 0
        }
        _ = expire(at: now)
    }

    package mutating func expire(at now: TimeInterval) -> Bool {
        guard limit != nil, now >= heldUntil else { return false }
        limit = nil
        return true
    }
}

package struct MediaDecodeWindow {
    private static let progressTimeout: TimeInterval = 0.15
    private var lastDecodeAt: TimeInterval?
    private var consecutive = 0
    private var bypass = false
    package private(set) var limited = false

    package init() {}

    package static func allows(roundTrip: TimeInterval?, lastPongAt: TimeInterval, at now: TimeInterval) -> Bool {
        guard let roundTrip, (0...0.020).contains(roundTrip), lastPongAt > 0 else { return false }
        return (0..<0.5).contains(now - lastPongAt)
    }

    package mutating func observe(delay: TimeInterval, depth: Int, framesPerSecond: Int, at now: TimeInterval) {
        guard !bypass, delay.isFinite, delay >= 0, depth > 0, framesPerSecond > 0, now.isFinite else { return }
        let interval = lastDecodeAt.map { now - $0 }
        lastDecodeAt = now
        guard let interval, interval > 0, interval < Self.progressTimeout else {
            consecutive = 0
            return
        }
        let budget = 1 / Double(framesPerSecond)
        if limited {
            consecutive = delay <= 2 * budget && (depth == 1 || interval <= 1.2 * budget) ? consecutive + 1 : 0
            if consecutive >= 12 { limited = false; consecutive = 0 }
        } else {
            consecutive = depth >= 3 && delay >= max(0.060, 3 * budget) && interval >= 1.1 * budget ? consecutive + 1 : 0
            if consecutive >= 4 { limited = true; consecutive = 0 }
        }
    }

    package mutating func expire(at now: TimeInterval, outstanding: Int) -> Bool {
        guard let lastDecodeAt, now - lastDecodeAt >= Self.progressTimeout else { return false }
        let wasLimited = limited
        self = Self()
        bypass = wasLimited && outstanding >= MediaBufferLimits.legacyFrameWindow
        return wasLimited
    }
}
