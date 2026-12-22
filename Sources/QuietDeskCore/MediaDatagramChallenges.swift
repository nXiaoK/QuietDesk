import Foundation

// Lifetime is scoped to one DTLS peer. All timestamps use the media scheduling clock.
package struct MediaDatagramChallenges {
    package static let standardBytes = 1_024
    package static let mediaBytes = MediaFragment.maximumDatagramBytes + 1
    private static let lifetime: TimeInterval = 1
    private static let maximumOutstanding = 20
    private var outstanding: [(nonce: Data, sentAt: TimeInterval, bytes: Int)] = []
    private var lastBytes = 0

    package private(set) var receivedChallenge = false
    package private(set) var lastPongAt: TimeInterval = 0
    // Send time of the newest answered challenge, even if echoes are reordered.
    package private(set) var lastAnsweredChallengeAt: TimeInterval = 0

    package init() {}

    // Only record a nonce after the transport accepts the packet.
    package func request(nonce: Data, testMedia: Bool) -> Data? {
        guard nonce.count == 16 else { return nil }
        var data = Data([1])
        data.append(nonce)
        data.append(Data(count: nextBytes(testMedia: testMedia) - data.count))
        return data
    }

    private static func validSize(_ bytes: Int, media: Bool) -> Bool {
        bytes == standardBytes || (media && bytes == mediaBytes)
    }

    package mutating func response(to data: Data, media: Bool) -> Data? {
        guard data.first == 1, Self.validSize(data.count, media: media) else { return nil }
        receivedChallenge = true
        var response = data
        response[response.startIndex] = 2
        return response
    }

    package mutating func receiveEcho(_ data: Data, at now: TimeInterval, media: Bool)
        -> (sentAt: TimeInterval, roundTrip: TimeInterval)? {
        guard data.first == 2, Self.validSize(data.count, media: media),
              let sample = answer(data.dropFirst().prefix(16), at: now, bytes: data.count) else { return nil }
        lastAnsweredChallengeAt = max(lastAnsweredChallengeAt, sample.sentAt)
        lastPongAt = now
        return sample
    }

    package func hasFreshEcho(at now: TimeInterval) -> Bool {
        lastPongAt > 0 && now >= lastPongAt && now - lastPongAt < Self.lifetime
    }

    // Preserve the previous pong's age through path shutdown for the fallback
    // timer. A new DTLS peer always starts with a fresh instance.
    mutating func invalidatePath() {
        receivedChallenge = false
        clear()
    }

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
