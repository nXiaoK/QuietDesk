import Foundation

/// Live connection metrics that can be displayed inside the pinned full-screen top toolbar
/// when full-screen live statistics are enabled in compact capsule mode.
public enum FullScreenToolbarMetric: String, CaseIterable, Codable, Hashable, Identifiable, Sendable {
    case latency
    case frameRate
    case traffic
    case loss
    case duration
    case transport
    case sessionTraffic
    case resolution

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .latency: return "往返延迟"
        case .frameRate: return "实时帧率"
        case .traffic: return "实时速率"
        case .loss: return "丢包率"
        case .duration: return "连接时长"
        case .transport: return "视频传输"
        case .sessionTraffic: return "累计流量"
        case .resolution: return "分辨率"
        }
    }
}

/// Persisted selection and column layout for metrics integrated into the pinned full-screen toolbar.
public struct FullScreenToolbarMetricsConfig: Equatable, Sendable {
    public static let maximumVisibleCount = 6
    public static let rowsPerColumn = 2
    public static let defaultEnabled: [FullScreenToolbarMetric] = [
        .latency, .frameRate, .traffic, .duration
    ]

    public private(set) var enabled: [FullScreenToolbarMetric]

    public init(enabled: [FullScreenToolbarMetric] = Self.defaultEnabled) {
        self.enabled = Self.normalized(enabled)
    }

    /// Decodes a persisted `UserDefaults` string array; `nil` (never saved) falls back to `defaultEnabled`,
    /// while an explicit array (including empty) is preserved after deduplication and cap enforcement.
    public init(rawValues: [String]?) {
        guard let rawValues else {
            self.enabled = Self.defaultEnabled
            return
        }
        let parsed = rawValues.compactMap(FullScreenToolbarMetric.init(rawValue:))
        self.enabled = Self.normalized(parsed)
    }

    public var rawValues: [String] { enabled.map(\.rawValue) }

    /// Groups enabled metrics into vertical columns of at most `rowsPerColumn` (2) items,
    /// yielding at most 3 columns (6 values total).
    public var columns: [[FullScreenToolbarMetric]] {
        guard !enabled.isEmpty else { return [] }
        var result: [[FullScreenToolbarMetric]] = []
        result.reserveCapacity((enabled.count + Self.rowsPerColumn - 1) / Self.rowsPerColumn)
        var index = 0
        while index < enabled.count {
            let end = min(index + Self.rowsPerColumn, enabled.count)
            result.append(Array(enabled[index..<end]))
            index = end
        }
        return result
    }

    public var canEnableMore: Bool { enabled.count < Self.maximumVisibleCount }

    public var isDefault: Bool { enabled == Self.defaultEnabled }

    public func isEnabled(_ metric: FullScreenToolbarMetric) -> Bool {
        enabled.contains(metric)
    }

    /// Toggles `metric`; returns `false` without changing state if enabling would exceed `maximumVisibleCount`.
    @discardableResult
    public mutating func setEnabled(_ metric: FullScreenToolbarMetric, _ isOn: Bool) -> Bool {
        if isOn {
            if enabled.contains(metric) { return true }
            guard enabled.count < Self.maximumVisibleCount else { return false }
            var next = enabled
            next.append(metric)
            enabled = Self.normalized(next)
            return true
        } else {
            enabled.removeAll { $0 == metric }
            return true
        }
    }

    public mutating func resetToDefault() {
        enabled = Self.defaultEnabled
    }

    /// Compact single-row capsule statistics integrate into the top toolbar only while in full screen
    /// with the toolbar pinned and visible.
    public static func shouldIntegrateInToolbar(
        immersive: Bool,
        toolbarPinned: Bool,
        toolbarVisible: Bool,
        showStatistics: Bool,
        compactStyle: Bool
    ) -> Bool {
        immersive && toolbarPinned && toolbarVisible && showStatistics && compactStyle
    }

    private static func normalized(_ metrics: [FullScreenToolbarMetric]) -> [FullScreenToolbarMetric] {
        let wanted = Set(metrics)
        var ordered: [FullScreenToolbarMetric] = []
        ordered.reserveCapacity(min(wanted.count, maximumVisibleCount))
        for candidate in FullScreenToolbarMetric.allCases where wanted.contains(candidate) {
            ordered.append(candidate)
            if ordered.count == maximumVisibleCount { break }
        }
        return ordered
    }
}
