import Foundation

public struct RetryBackoff {
    public private(set) var attempt = 0
    public init() {}
    public mutating func next() -> TimeInterval {
        attempt += 1
        return min(30, pow(2, Double(min(attempt - 1, 5))))
    }
    public mutating func reset() { attempt = 0 }
}

// After an automatic relay fallback fails, later media-only fallbacks to the same target wait
// 30/60/120/300 seconds, so a direct session and an unreachable relay cannot alternate endlessly.
public struct RelayFallbackCooldown {
    public private(set) var failures = 0
    private var retryAt: TimeInterval = 0
    public init() {}
    public func allows(now: TimeInterval) -> Bool { failures == 0 || now >= retryAt }
    public mutating func failed(now: TimeInterval) {
        failures += 1
        retryAt = now + [30, 60, 120, 300][min(failures - 1, 3)]
    }
    public mutating func reset() { failures = 0; retryAt = 0 }
}

/// Owned by one media session. A recovery or pause invalidates pending failures.
struct ReliableVideoFailures {
    private var failures = 0
    private var notified = false

    mutating func reset() { self = Self() }
    mutating func record() { failures = min(failures + 1, 3) }

    mutating func takeNotification(now: TimeInterval, cooldown: RelayFallbackCooldown) -> Bool {
        guard failures == 3, !notified, cooldown.allows(now: now) else { return false }
        notified = true
        return true
    }
}

public struct ConnectionRecord: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public var address: String
    public var port: UInt16
    public var name: String
    public var customName: String?
    public var lastConnected: Date
    /// Bounded local history. No endpoint, screenshot or credential is retained here.
    public private(set) var previousConnections: [Date] = []
    public mutating func markConnected(_ date: Date) {
        if lastConnected.timeIntervalSince1970 > 0 && date.timeIntervalSince(lastConnected) >= 1 {
            previousConnections = Array(([lastConnected] + previousConnections).prefix(7))
        }
        lastConnected = date
    }
    public var videoSettings: StreamSettings?
    public var chromaSubsampling: VideoChromaSubsampling?
    public var videoPresetID: String?
    public var keyboardShortcutOverrides: [String: Bool]?
    public var favorite: Bool?
    public var relay: RelayConnectionInfo?
    public var accountRelayID: String?
    public var deviceID: UUID?
    public var knownRelayDeviceID: UUID?
    public var hostRelayNodeDigests: [String]?
    public var wakeOnLAN: WakeOnLANConfiguration?
    /// The size the codecs of this pair kept up with when the saved choice asked for more. A session on a
    /// path that is not the local network starts from it; a new saved choice clears it.
    public var sustainedVideoSize: SustainedVideoSize?
    public init(id: UUID = UUID(), address: String, port: UInt16, name: String, lastConnected: Date = Date(), videoSettings: StreamSettings? = nil, chromaSubsampling: VideoChromaSubsampling? = nil, relay: RelayConnectionInfo? = nil, deviceID: UUID? = nil, wakeOnLAN: WakeOnLANConfiguration? = nil, sustainedVideoSize: SustainedVideoSize? = nil, knownRelayDeviceID: UUID? = nil, hostRelayNodeDigests: [String]? = nil, accountRelayID: String? = nil) {
        self.id = id; self.address = address; self.port = port; self.name = name; self.lastConnected = lastConnected
        self.videoSettings = videoSettings
        self.chromaSubsampling = chromaSubsampling
        self.relay = relay
        self.accountRelayID = accountRelayID
        self.deviceID = deviceID
        self.knownRelayDeviceID = knownRelayDeviceID
        self.hostRelayNodeDigests = hostRelayNodeDigests
        self.wakeOnLAN = wakeOnLAN
        self.sustainedVideoSize = sustainedVideoSize
    }
    private enum CodingKeys: String, CodingKey {
        case id, address, port, name, lastConnected, videoSettings, chromaSubsampling, relay, higherFrameRateVideoSettings, deviceID, wakeOnLAN
        case keyboardShortcutOverrides, favorite, previousConnections
        case videoPresetID, sustainedVideoSize, customName, knownRelayDeviceID, hostRelayNodeDigests, accountRelayID
    }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        address = try values.decode(String.self, forKey: .address)
        port = try values.decode(UInt16.self, forKey: .port)
        name = try values.decode(String.self, forKey: .name)
        customName = (try? values.decode(String.self, forKey: .customName))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if customName?.isEmpty == true { customName = nil }
        keyboardShortcutOverrides = try? values.decodeIfPresent([String: Bool].self, forKey: .keyboardShortcutOverrides)
        favorite = try? values.decodeIfPresent(Bool.self, forKey: .favorite)
        lastConnected = try values.decode(Date.self, forKey: .lastConnected)
        if let history = try? values.decode([Date].self, forKey: .previousConnections), history.count <= 7 {
            previousConnections = history.filter { $0 <= lastConnected && $0.timeIntervalSince1970 > 0 }
        }
        videoSettings = try values.decodeIfPresent(StreamSettings.self, forKey: .videoSettings)
        videoPresetID = try? values.decode(String.self, forKey: .videoPresetID)
        chromaSubsampling = try? values.decode(VideoChromaSubsampling.self, forKey: .chromaSubsampling)
        relay = try values.decodeIfPresent(RelayConnectionInfo.self, forKey: .relay)
        accountRelayID = try? values.decodeIfPresent(String.self, forKey: .accountRelayID)
        deviceID = try? values.decode(UUID.self, forKey: .deviceID)
        knownRelayDeviceID = try? values.decodeIfPresent(UUID.self, forKey: .knownRelayDeviceID)
        if let digests = try? values.decodeIfPresent([String].self, forKey: .hostRelayNodeDigests),
           digests.count <= RelayNodeNaming.maximumNodeDigests, digests.allSatisfy(RelayNodeNaming.isEndpointDigest) {
            hostRelayNodeDigests = digests
        }
        wakeOnLAN = try? values.decode(WakeOnLANConfiguration.self, forKey: .wakeOnLAN)
        sustainedVideoSize = try? values.decode(SustainedVideoSize.self, forKey: .sustainedVideoSize)
        if let higher = try? values.decode(StreamSettings.self, forKey: .higherFrameRateVideoSettings),
           higher.framesPerSecond > 60, (try? higher.validateControlValues()) != nil,
           higher.highRefreshCompatible == videoSettings {
            videoSettings = higher
        }
    }
    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        try values.encode(address, forKey: .address)
        try values.encode(port, forKey: .port)
        try values.encode(name, forKey: .name)
        try values.encodeIfPresent(customName, forKey: .customName)
        try values.encode(lastConnected, forKey: .lastConnected)
        if !previousConnections.isEmpty { try values.encode(previousConnections, forKey: .previousConnections) }
        try values.encodeIfPresent(videoSettings?.highRefreshCompatible, forKey: .videoSettings)
        try values.encodeIfPresent(chromaSubsampling, forKey: .chromaSubsampling)
        try values.encodeIfPresent(videoPresetID, forKey: .videoPresetID)
        try values.encodeIfPresent(keyboardShortcutOverrides, forKey: .keyboardShortcutOverrides)
        try values.encodeIfPresent(favorite, forKey: .favorite)
        try values.encodeIfPresent(relay, forKey: .relay)
        try values.encodeIfPresent(accountRelayID, forKey: .accountRelayID)
        try values.encodeIfPresent(deviceID, forKey: .deviceID)
        try values.encodeIfPresent(knownRelayDeviceID, forKey: .knownRelayDeviceID)
        try values.encodeIfPresent(hostRelayNodeDigests, forKey: .hostRelayNodeDigests)
        try values.encodeIfPresent(wakeOnLAN, forKey: .wakeOnLAN)
        try values.encodeIfPresent(sustainedVideoSize, forKey: .sustainedVideoSize)
        if let videoSettings, videoSettings.framesPerSecond > 60 {
            try values.encode(videoSettings, forKey: .higherFrameRateVideoSettings)
        }
    }
    public var displayName: String { customName ?? name }
    public var effectiveRelayDeviceID: UUID? { relay?.deviceID ?? knownRelayDeviceID }

    public func matches(address: String, port: UInt16) -> Bool {
        self.port == port && self.address.caseInsensitiveCompare(address) == .orderedSame
    }
}
