import Foundation
import QuietDeskCore

/// A write uses the version the viewer reviewed. The kernel performs a
/// second login check when it dequeues a request.
struct MobileHubCommand: Encodable, Sendable {
    let scope: MobileHubScope
    let action: String
    var revision: Int64?
    var node, region: String?
    var enabled, consent: Bool?
    var threshold: String?

    enum Change: Equatable, Sendable {
        case consume(Bool)
        case quality(Bool)
        case region(String)
        case limit(ownOnly: Bool, threshold: Int64)
        case favorite(String, Bool)
        case share(String, Bool)
        case probe(String)
    }

    static func change(_ change: Change, in hub: MobileRelayHub, scope: MobileHubScope,
                       confirmed: Bool = false) throws -> Self {
        let preferences = hub.preferences
        switch change {
        case .consume(let enabled) where confirmed && hub.consume != enabled && (!enabled || hub.enabled && hub.canConsume):
            return .init(scope: scope, action: "consume", revision: hub.consumptionRevision, enabled: enabled, consent: enabled)
        case .quality(let enabled) where hub.priorityRevision != nil && hub.qualityFirst == !enabled:
            return .init(scope: scope, action: "priority", revision: hub.priorityRevision, enabled: enabled)
        case .region(let value) where preferences.region != value && (value.isEmpty || hub.regions.contains(value)):
            return .init(scope: scope, action: "region", revision: preferences.revision, region: value)
        case let .limit(ownOnly, bytes) where (1...MobileTrafficAmount.maximum).contains(bytes)
            && (!preferences.ownOnly || ownOnly || confirmed):
            return .init(scope: scope, action: "guard", revision: preferences.revision, enabled: ownOnly, threshold: String(bytes))
        case let .favorite(node, on) where hub.plaza.contains(where: { $0.id == node && $0.favorite != on }):
            return .init(scope: scope, action: "favorite", revision: preferences.revision, node: node, enabled: on)
        case let .share(id, enabled) where confirmed:
            if let relay = hub.mine.first(where: { $0.id == id }), relay.shared != enabled, relay.registered,
               !enabled || (hub.canShare && relay.state != .blocked) {
                return .init(scope: scope, action: "share", revision: relay.revision, node: id, enabled: enabled, consent: enabled)
            }
        case .probe(let id):
            if let relay = hub.mine.first(where: { $0.id == id && $0.canProbe && !$0.checking }) {
                return .init(scope: scope, action: "check", revision: relay.revision, node: id)
            }
        default: break
        }
        throw DeskError.invalid(QuietDeskText.text("账号或节点已变化，请刷新后重试。"))
    }
}

extension MobileHubScope {
    @MainActor
    func request(_ account: MobileAccountManager, _ command: MobileHubCommand? = nil) async throws -> MobileRelayHub {
        let request = command ?? MobileHubCommand(scope: self, action: "read")
        guard request.scope == self else { throw CancellationError() }
        try validate(account)
        let value: MobileRelayHub = try await account.call("account.relayHub", params: request)
        try validate(account)
        guard value.valid else { throw DeskError.invalid(QuietDeskText.text("暂时无法更新，请检查网络后重试。")) }
        return value
    }

    @MainActor
    func validate(_ account: MobileAccountManager) throws {
        try Task.checkCancellation()
        guard self == MobileHubScope(account.snapshot) else { throw CancellationError() }
    }

    enum Section: String { case nodes, billing, home = "" }

    /// A server may have a different signed web origin. No other host, path,
    /// query, credentials or fragment may be introduced by a response.
    func webDestination(_ raw: String, base: String, section: Section) -> URL? {
        guard let origin = URLComponents(string: base), let host = origin.host, !host.isEmpty,
              origin.user == nil, origin.password == nil, origin.query == nil, origin.fragment == nil,
              origin.scheme == "https" || (origin.scheme == "http" && ["127.0.0.1", "localhost", "[::1]"].contains(host)),
              raw.hasPrefix(base + "/link/") else { return nil }
        let suffix = raw.dropFirst(base.count + 6)
        let token = suffix.prefix(43)
        let hash = section == .home ? "" : "#" + section.rawValue
        guard token.utf8.count == 43, suffix.dropFirst(43) == hash,
              token.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 }),
              let url = URL(string: raw), url.absoluteString == raw else { return nil }
        return url
    }

    @MainActor
    func link(_ section: Section, through account: MobileAccountManager) async throws -> URL {
        struct Request: Encodable { let scope: MobileHubScope; let section: String }
        struct Reply: Decodable { let url: String }
        try validate(account)
        let reply: Reply = try await account.call("account.webLink", params: Request(scope: self, section: section.rawValue))
        try validate(account)
        guard let base = account.snapshot?.server.webURL, let address = webDestination(reply.url, base: base, section: section) else {
            throw DeskError.invalid(QuietDeskText.text("无法打开账号管理页面。"))
        }
        return address
    }

    enum LocalKind { case platform, exchange }

    @MainActor
    func setLocal(_ id: String, kind: LocalKind, enabled: Bool, through account: MobileAccountManager) async throws {
        struct Local: Encodable { let scope: MobileHubScope; let node: String; let enabled: Bool }
        struct Ack: Decodable { let ok: Bool }
        try validate(account)
        let current: Bool?
        let op: String
        switch kind {
        case .platform:
            current = account.snapshot?.platformRelays?.first { $0.id == id }?.enabled
            op = "account.platformRelay.setEnabled"
        case .exchange:
            current = account.snapshot?.exchangeInventory?.nodes.first { $0.id == id }.map { $0.disabled != true }
            op = "relay.exchange.setEnabled"
        }
        guard current == !enabled else { throw DeskError.invalid(QuietDeskText.text("账号或节点已变化，请刷新后重试。")) }
        let ack: Ack = try await account.call(op, params: Local(scope: self, node: id, enabled: enabled))
        try validate(account)
        guard ack.ok else { throw DeskError.invalid(QuietDeskText.text("暂时无法更新，请检查网络后重试。")) }
        try await account.refresh()
        try validate(account)
    }
}
