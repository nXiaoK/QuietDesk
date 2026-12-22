import CryptoKit
import Foundation

/// A snapshot at a transition, taken on the media queue. The trace is derived
/// only from the random session UUID, never from a device or an account.
public struct MediaPathDiagnostic: Sendable, Equatable {
    public enum Phase: Int, Sendable {
        case requested = 1, committed, aborted, probeStarted, probeFailed, retryScheduled, outerChanged
    }
    public enum Failure: Int, Sendable {
        case cancelled = 1, remote, delivery, timeout, decoder, unavailable, rejected
    }

    public let connectionID: Int
    public let phase: Phase
    public let epoch: UInt32?
    public let path: MediaSession.Path
    public let relayedUDP: Bool
    public let directPeer: Bool
    public let cause: MediaSwitchCause?
    public let failure: Failure?
    public let retryMilliseconds: Int?
    public let retryAttempt: Int?
    public let pongAge: Int?
    public let videoAge: Int?
    public let decodeAge: Int?
    public let feedbackAge: Int?
    public let repairAge: Int?
    public let expiredAge: Int?
    public let incompleteRepair: Bool
    public let settledFragments: Int
    public let lostFragments: Int

    public static func connectionID(for sessionID: UUID) -> Int {
        let data = Data(("QuietDesk media trace v1/" + sessionID.uuidString.lowercased()).utf8)
        let value = SHA256.hash(data: data).prefix(4).reduce(0) { ($0 << 8) | Int($1) }
        return max(1, value & 0x7fff_ffff)
    }

    static func milliseconds(_ seconds: TimeInterval?) -> Int? {
        guard let seconds, seconds.isFinite else { return nil }
        return Int((min(86_400, max(0, seconds)) * 1000).rounded())
    }
}

struct MediaProgress {
    var pong: TimeInterval?
    var feedback: TimeInterval?
    var repair: TimeInterval?
    var expired: TimeInterval?
}
