import Foundation

// Spreads a video message over time so a keyframe does not leave as one line-rate burst.
// Only submission timing changes; message bytes and their order on the wire stay the same.
public struct VideoSendPacing: Equatable, Sendable {
    public static let sliceBytes = 16 * 1_024
    public static let burstBytes = 32 * 1_024
    public let bytesPerSecond: Double

    init(bytesPerSecond: Double) { self.bytesPerSecond = bytesPerSecond }

    // Share the desktop burst budget across UDP and TCP, including low WAN tiers.
    public init(megabits: Int) {
        bytesPerSecond = min(200, Double(max(1, megabits)) * 1.25) * 1_000_000 / 8
    }

    public init(settings: StreamSettings) {
        if let kbps = settings.relayVideoKbpsV1, (1...999).contains(kbps) {
            self.init(bytesPerSecond: Double(kbps) * 125)
        } else {
            self.init(megabits: settings.megabits)
        }
    }

    // A 32 KiB burst would exhaust over a second of credit at 195 kbps.
    fileprivate var slice: Int {
        bytesPerSecond < 125_000 ? max(512, Int(max(0, bytesPerSecond) * 0.04)) : Self.sliceBytes
    }
    fileprivate var burst: Double { Double(slice * 2) }
}

// Byte credit refills at the pacing rate and is capped at one burst, so a late timer cannot release a whole frame.
public struct VideoSendPacer {
    public let pacing: VideoSendPacing
    private var credit: Double
    private var updatedAt: TimeInterval

    public init(_ pacing: VideoSendPacing, now: TimeInterval) {
        self.pacing = pacing
        credit = pacing.burst
        updatedAt = now
    }

    // Returns the bytes that may be submitted now, or how long to wait before asking again.
    public mutating func next(remaining: Int, now: TimeInterval) -> (bytes: Int, delay: TimeInterval) {
        guard remaining > 0 else { return (0, 0) }
        if now > updatedAt {
            credit = min(pacing.burst, credit + (now - updatedAt) * pacing.bytesPerSecond)
            updatedAt = now
        }
        let bytes = min(remaining, pacing.slice)
        // One byte of tolerance absorbs floating-point refill error after waiting the exact delay.
        guard credit + 1 >= Double(bytes) else { return (0, (Double(bytes) - credit) / pacing.bytesPerSecond) }
        credit = max(0, credit - Double(bytes))
        return (bytes, 0)
    }
}
