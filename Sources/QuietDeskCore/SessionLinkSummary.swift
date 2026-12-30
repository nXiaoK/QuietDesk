import Foundation

/// The transport is what actually delivered a committed frame. The charge
/// follows the control lease even if the video has since moved to direct UDP.
public struct SessionLinkSummary: Equatable, Sendable {
    public enum Path: Sendable { case direct, lan, internet, reverse, manual, owned, platform, mutual, unclassifiedRelay }
    public let path: Path
    public let node: String?
    public let punched: Bool
    public let rtt: Double?
    public let bars: Int?
    public let usage: AccountExchangeRelay.Usage?

    public init(path: Path, node: String? = nil, punched: Bool = false, rtt: Double?, loss: Double? = nil,
                usage: AccountExchangeRelay.Usage? = nil) {
        self.path = path
        self.node = node.flatMap { text in
            guard !text.isEmpty, text.count <= 64, !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            else { return nil }
            return text
        }
        self.punched = punched
        self.rtt = rtt.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        self.usage = usage.flatMap { $0.platform ? (path == .platform ? $0 : nil) : (path == .mutual ? $0 : nil) }
        self.bars = self.rtt.map { value in
            var bars = value < 50 ? 4 : value < 120 ? 3 : value < 220 ? 2 : 1
            if let loss, (0...1).contains(loss) {
                if loss >= 0.10 { bars = 1 }
                else if loss >= 0.03 { bars = min(bars, 2) }
                else if loss >= 0.01 { bars = min(bars, 3) }
            }
            return bars
        }
    }

    public init(route: AccountRoutePlan.Route?, manualRelay: Bool = false, local: Bool, reverse: Bool = false,
                punched: Bool, rtt: Double?, loss: Double?, usage: AccountExchangeRelay.Usage?) {
        let path: Path
        switch route?.kind {
        case .lan: path = .lan
        case .publicDirect: path = reverse ? .reverse : .internet
        case .relay:
            if route?.owned != nil { path = .owned }
            else if route?.exchange?.platform == false { path = .mutual }
            else { path = .platform }
        case nil: path = manualRelay ? .manual : local ? .lan : .direct
        }
        self.init(path: path, node: route?.exchange?.name, punched: punched, rtt: rtt, loss: loss, usage: usage)
    }

    public var latency: String? {
        rtt.map { String(format: $0 < 10 ? "%.1f ms" : "%.0f ms", $0) }
    }

    public var metered: Bool { path == .mutual || path == .platform || path == .unclassifiedRelay }
    public var name: String {
        let label = switch path {
        case .direct: "直连"
        case .lan: "局域网"
        case .internet: "公网直连"
        case .reverse: "公网直连（回拨）"
        case .manual: "手动中继"
        case .owned: "自有中继"
        case .platform: "平台中继"
        case .mutual: "互助"
        case .unclassifiedRelay: "中继"
        }
        let base = QuietDeskText.text(label) + (node.map { " [\($0)]" } ?? "")
        if punched {
            let direct = QuietDeskText.text("UDP 打洞")
            return metered ? direct + " · " + base : direct
        }
        return base
    }

    public var cost: String {
        switch path {
        case .platform: QuietDeskText.text("平台日配额")
        case .mutual: QuietDeskText.text("互助流量 1∶1")
        case .unclassifiedRelay: QuietDeskText.text("费用待确认")
        default: QuietDeskText.text("免费")
        }
    }

    public var charge: String {
        guard let usage else { return cost }
        var values = [QuietDeskText.format("已用 %@", Self.volume(usage.used))]
        if let remaining = usage.remaining { values.append(QuietDeskText.format("余约 %@", Self.volume(remaining))) }
        else if usage.platform { values.append(cost) }
        return values.joined(separator: " · ")
    }

    public var capsule: String { name + " · " + charge }

    public static func volume(_ bytes: Int64) -> String {
        TrafficTotals(receivedBytes: UInt64(clamping: bytes)).runningTotalLabel
    }
}
