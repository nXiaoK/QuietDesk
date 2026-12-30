import Foundation
import QuietDeskCore

/// Binds a file decision to one connection, one login and one permission revision.
/// Video can be peer-to-peer while the reliable file channel is still relayed.
struct MobileFileChannel: Equatable {
    let connection, attempt, authorization: UInt64
    let path: SessionLinkSummary.Path
    let login: MobileHubScope?
    let permission: SessionPermissionSnapshot?
    var metered: Bool { path == .mutual || path == .platform }
}

struct MobileFileQuote: Equatable {
    let platform: Bool
    let available: String
    let bytes: Int64
    let threshold: Int64
    let revision, consumption: Int64
    var requiresSecond: Bool { bytes > threshold }

    init(_ hub: MobileRelayHub, path: SessionLinkSummary.Path, bytes: UInt64) throws {
        guard hub.valid, path == .platform || path == .mutual, let total = Int64(exactly: bytes) else {
            throw DeskError.invalid(QuietDeskText.text("无法确认文件流量，请刷新后重试。"))
        }
        let prefs = hub.preferences
        guard !prefs.ownOnly else {
            throw DeskError.invalid(QuietDeskText.text("仅允许直连或自有节点传文件，请先切换线路。"))
        }
        platform = path == .platform
        if platform {
            guard hub.platformDaily.bytes == 0 || hub.platformRemaining.bytes > 0 else {
                throw DeskError.invalid(QuietDeskText.text("平台日配额已用完，请改用直连或自有节点。"))
            }
            available = hub.quota
        } else {
            guard hub.enabled && hub.consume && hub.canConsume && hub.available.bytes > 0 else {
                throw DeskError.invalid(QuietDeskText.text("互助消费未启用或余额不足，无法传输文件。"))
            }
            available = hub.available.text
        }
        self.bytes = total
        threshold = prefs.threshold.bytes
        revision = prefs.revision
        consumption = hub.consumptionRevision
    }

    /// Live balances change continuously. Recheck eligibility, policy and size after both decisions.
    func samePolicy(as reviewed: Self) -> Bool {
        platform == reviewed.platform && bytes == reviewed.bytes && threshold == reviewed.threshold &&
            revision == reviewed.revision && consumption == reviewed.consumption
    }
}

struct MobileFileReview: Identifiable {
    enum Action {
        case send(MobileOutgoingFiles)
        case receive(ClipboardFileOffer)

        var bytes: UInt64 {
            switch self { case .send(let files): files.bytes; case .receive(let offer): offer.bytes }
        }
        var names: [String] {
            switch self {
            case .send(let files): files.urls.prefix(3).map(\.lastPathComponent)
            case .receive(let offer): Array(offer.names.prefix(3))
            }
        }
        var permission: SessionPermission {
            switch self { case .send: .filesToHost; case .receive: .filesToViewer }
        }
        var offer: UUID? {
            if case .receive(let offer) = self { return offer.id }
            return nil
        }
    }

    let id = UUID()
    let channel: MobileFileChannel
    let action: Action
    private(set) var decision = UUID()
    private(set) var quote: MobileFileQuote?
    private(set) var second = false
    private(set) var checking = true

    mutating func present(_ quote: MobileFileQuote) {
        self.quote = quote
        decision = UUID()
        checking = false
    }

    mutating func advance(_ expected: UUID) -> Bool {
        guard decision == expected, let quote, !checking else { return false }
        decision = UUID()
        if quote.requiresSecond && !second { second = true }
        else { checking = true }
        return checking
    }
}
