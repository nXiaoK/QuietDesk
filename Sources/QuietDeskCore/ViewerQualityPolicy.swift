import Foundation

public struct ViewerQualityPolicy {
    public private(set) var preferred: StreamSettings?
    public private(set) var maySaveCurrentChoice = true
    private var initialDecisionPending: Bool
    private var firstRoundTrip: Double?

    public init(preferred: StreamSettings? = nil) {
        self.preferred = preferred
        initialDecisionPending = preferred == nil
    }

    /// What a connection without a saved choice starts from: what the host offers, or the local default when
    /// the host left its default to the viewer and the viewer dialled it at a local address. Limited to what
    /// the host supports.
    public static func defaultCeiling(offered: StreamSettings, leftToViewer: Bool, localPath: Bool,
                                      supportsExtended: Bool, supportsHighRefresh: Bool) -> StreamSettings {
        guard leftToViewer, localPath else { return offered }
        let local = StreamSettings.automaticLocalDefault
        return supportsHighRefresh ? local : supportsExtended ? local.extendedCompatible : local.legacyCompatible
    }

    /// `defaultIsAutomatic`: the default depends on the path of this connection, so it is not saved with the
    /// record; the next connection decides again. A choice made by hand is saved as before.
    public mutating func settingsForConnection(hostDefault: StreamSettings, defaultIsAutomatic: Bool = false,
                                             supportsExtended: Bool, supportsHighRefresh: Bool = false,
                                             supportsHigherFrameRate: Bool = false) -> StreamSettings {
        let desired = preferred ?? hostDefault
        let compatible = supportsHighRefresh ? (supportsHigherFrameRate ? desired : desired.highRefreshCompatible)
            : supportsExtended ? desired.extendedCompatible : desired.legacyCompatible
        maySaveCurrentChoice = preferred == nil ? !defaultIsAutomatic : desired == compatible
        return compatible
    }

    public mutating func observeRoundTrip(_ milliseconds: Double) {
        guard initialDecisionPending, firstRoundTrip == nil, milliseconds.isFinite, milliseconds >= 0 else { return }
        firstRoundTrip = milliseconds
    }

    public mutating func takeInitialAutomaticSettings(supportsExtended: Bool, supportsHighRefresh: Bool = false) -> StreamSettings? {
        guard initialDecisionPending, let firstRoundTrip else { return nil }
        initialDecisionPending = false
        guard supportsExtended, firstRoundTrip < 10 else { return nil }
        return supportsHighRefresh ? .highest : StreamSettings.highest.extendedCompatible
    }

    public mutating func chooseManually(savePreference: Bool = true) {
        initialDecisionPending = false
        maySaveCurrentChoice = savePreference
    }

    public mutating func confirm(_ settings: StreamSettings, maySave: Bool) -> Bool {
        guard maySave else { return false }
        preferred = settings
        return true
    }

    public mutating func discardUnfinishedSample() {
        firstRoundTrip = nil
    }
}

public struct AccountVideoPreference: Codable, Equatable, Sendable {
    public var videoSettings: StreamSettings
    public var videoPresetID: String?
    public var chromaSubsampling: VideoChromaSubsampling?
    public var sustainedVideoSize: SustainedVideoSize?
    public var updatedAt: Date?

    public init(videoSettings: StreamSettings, videoPresetID: String? = nil,
                chromaSubsampling: VideoChromaSubsampling? = nil,
                sustainedVideoSize: SustainedVideoSize? = nil, updatedAt: Date? = nil) {
        self.videoSettings = videoSettings
        self.videoPresetID = videoPresetID
        self.chromaSubsampling = chromaSubsampling
        self.sustainedVideoSize = sustainedVideoSize
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case videoSettings, videoPresetID, chromaSubsampling, sustainedVideoSize, updatedAt
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let decodedSettings = try values.decode(StreamSettings.self, forKey: .videoSettings)
        guard (try? decodedSettings.validateControlValues()) != nil else {
            throw DecodingError.dataCorruptedError(forKey: .videoSettings, in: values,
                                                   debugDescription: "Invalid StreamSettings in AccountVideoPreference")
        }
        videoSettings = decodedSettings
        videoPresetID = try? values.decodeIfPresent(String.self, forKey: .videoPresetID)
        chromaSubsampling = try? values.decodeIfPresent(VideoChromaSubsampling.self, forKey: .chromaSubsampling)
        sustainedVideoSize = try? values.decodeIfPresent(SustainedVideoSize.self, forKey: .sustainedVideoSize)
        updatedAt = try? values.decodeIfPresent(Date.self, forKey: .updatedAt)
    }
}

public enum AccountVideoPreferenceStore {
    public static let storageKey = "accountDeviceVideoPreferences"
    public static let maximumEntries = 256

    private struct FailableEntry: Decodable {
        let value: AccountVideoPreference?
        init(from decoder: Decoder) {
            value = try? AccountVideoPreference(from: decoder)
        }
    }

    public static func personalKey(serverURL: String, accountID: UUID, deviceID: UUID) -> String {
        "personal|\(accountID.uuidString.lowercased())|\(deviceID.uuidString.lowercased())|\(normalizedServer(serverURL))"
    }

    public static func load(forKey key: String, from defaults: UserDefaults = .standard) -> AccountVideoPreference? {
        loadAll(from: defaults)[key]
    }

    public static func save(_ preference: AccountVideoPreference, forKey key: String,
                            in defaults: UserDefaults = .standard, now: Date = Date()) throws {
        try preference.videoSettings.validateControlValues()
        var entries = loadAll(from: defaults)
        var stored = preference
        if stored.updatedAt == nil { stored.updatedAt = now }
        entries[key] = stored
        if entries.count > maximumEntries {
            let overflow = entries.count - maximumEntries
            let oldest = entries.sorted {
                let lhs = $0.value.updatedAt ?? .distantPast
                let rhs = $1.value.updatedAt ?? .distantPast
                return lhs == rhs ? $0.key < $1.key : lhs < rhs
            }.prefix(overflow)
            for (staleKey, _) in oldest { entries.removeValue(forKey: staleKey) }
        }
        defaults.set(try JSONEncoder().encode(entries), forKey: storageKey)
    }

    public static func updateSustainedVideoSize(_ size: SustainedVideoSize?, forKey key: String,
                                                in defaults: UserDefaults = .standard) {
        var entries = loadAll(from: defaults)
        guard var existing = entries[key], existing.sustainedVideoSize != size else { return }
        existing.sustainedVideoSize = size
        entries[key] = existing
        if let data = try? JSONEncoder().encode(entries) {
            defaults.set(data, forKey: storageKey)
        }
    }

    public static func remove(forKey key: String, in defaults: UserDefaults = .standard) {
        var entries = loadAll(from: defaults)
        guard entries.removeValue(forKey: key) != nil else { return }
        if entries.isEmpty {
            defaults.removeObject(forKey: storageKey)
        } else if let data = try? JSONEncoder().encode(entries) {
            defaults.set(data, forKey: storageKey)
        }
    }

    private static func loadAll(from defaults: UserDefaults) -> [String: AccountVideoPreference] {
        guard let data = defaults.data(forKey: storageKey),
              let raw = try? JSONDecoder().decode([String: FailableEntry].self, from: data) else { return [:] }
        var result: [String: AccountVideoPreference] = [:]
        result.reserveCapacity(raw.count)
        for (key, entry) in raw {
            if let value = entry.value { result[key] = value }
        }
        return result
    }

    private static func normalizedServer(_ serverURL: String) -> String {
        var cleaned = serverURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while cleaned.hasSuffix("/") { cleaned.removeLast() }
        return cleaned
    }
}
