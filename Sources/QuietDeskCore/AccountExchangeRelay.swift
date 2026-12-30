import Foundation
import Network

/// Informational only. The kernel revalidates consent and credit at activation
/// and each renewal. The saved account/device record never contains a lease.
public struct AccountExchangeInventory: Codable, Equatable, Sendable {
    public struct Node: Codable, Equatable, Identifiable, Sendable {
        public let id: String
        public let name: String
        public let platform: Bool
        public let disabled: Bool?
    }
    public let updated: Int64
    public let group: String
    public let consume: Bool
    public let qualityFirst: Bool
    public let available: String
    public let held: String
    public let nodes: [Node]
}

public struct AccountExchangeHint: Decodable, Sendable {
    public let session: String?
    public let name: String
    public let platform: Bool
    public let qualityFirst: Bool
    public let manual: Bool
    public let available: String
    public let viewerRTT: Int64
    public let hostRTT: Int64

    public var label: String {
        label(balance: QuietDeskText.format("连接时可用 %@ B", available))
    }

    public func label(balance: String?) -> String {
        let charge = platform ? QuietDeskText.text("平台日配额") : QuietDeskText.text("互助流量 1∶1")
        let choice = manual ? QuietDeskText.text("手动选择") :
            QuietDeskText.text(qualityFirst ? "质量优先" : "自有优先")
        let quality = QuietDeskText.format("双端延迟 %lld / %lld ms", max(1, viewerRTT / 1000), max(1, hostRTT / 1000))
        return [name, charge, choice, quality, platform ? nil : balance].compactMap { $0 }.joined(separator: " · ")
    }

    var valid: Bool {
        !name.isEmpty && name.count <= 64 && !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            && (1...15_000_000).contains(viewerRTT) && (1...15_000_000).contains(hostRTT)
            && Int64(available).map { $0 >= 0 } == true
    }
}

/// Owns a loopback port for this single route attempt. Remote TLS credentials
/// and transfer receipts stay inside the account process.
public final class AccountExchangeRelay: @unchecked Sendable {
    private struct Open: Encodable, Sendable { let uuid, node, attempt: String; let session: String?; let traffic: AccountTrafficGrant? }
    private struct Started: Decodable, Sendable { let handle: String; let localPort: UInt16; let udp: Bool; let lastBudget: Bool? }
    /// Only the viewer receipt is measured. The unused reservation belongs to
    /// this circuit and is already included in the estimate, if supplied.
    public struct Usage: Equatable, Sendable {
        public let platform: Bool
        public let used, reserved: Int64
        public let remaining: Int64?
        public let lastBudget: Bool
    }
    struct Status: Decodable, Sendable {
        let lastBudget: Bool
        let platform: Bool?
        let used, reserved, remaining: String?

        func usage(platform expected: Bool) -> Usage? {
            guard platform == expected, let used = used.flatMap(Int64.init), used >= 0,
                  let reserved = reserved.flatMap(Int64.init), reserved >= 0 else { return nil }
            let balance = remaining.flatMap(Int64.init)
            guard remaining == nil || balance.map({ $0 >= reserved }) == true else { return nil }
            return Usage(platform: expected, used: used, reserved: reserved, remaining: balance, lastBudget: lastBudget)
        }
    }
    private struct Handle: Encodable { let handle: String }
    private struct Stopped: Decodable { let ok: Bool }
    private let bridge: any AccountKernelBridge
    private let lock = NSLock()
    private var handle: String?
    private let limitedAtOpen: Bool?
    private let platform: Bool
    private var warned = false
    private var peerRequest: Task<Void, Never>?
    private var peerEnabled = false
    public let port: UInt16
    public let udp: Bool

    private init(_ started: Started, platform: Bool, bridge: any AccountKernelBridge) {
        self.platform = platform
        limitedAtOpen = started.lastBudget
        port = started.localPort
        udp = started.udp
        self.bridge = bridge
        handle = started.handle
    }

    public static func open(_ route: AccountRoutePlan.Route, session: String?,
                            through bridge: any AccountKernelBridge, traffic: AccountTrafficGrant? = nil) async throws -> AccountExchangeRelay {
        try Task.checkCancellation()
        guard (route.traffic == nil) == (traffic == nil), route.exchange?.session == session, route.kind == .relay, let endpoint = route.relay,
              let attempt = route.relayAttempt, (16...64).contains(attempt.utf8.count),
              endpoint.node == route.selectedNode, route.exchange?.valid == true,
              !OutboundProxyRouting.required(.relay) else {
            throw AccountKernelError(code: "no_route", message: QuietDeskText.text("无法使用该共享节点"))
        }
        let request = Open(uuid: endpoint.deviceID.uuidString.lowercased(), node: endpoint.node, attempt: attempt, session: session, traffic: traffic)
        // Cancellation must not orphan a delayed successful allocation.
        let opening = Task.detached {
            try await bridge.call("relay.exchange.start", params: request, as: Started.self)
        }
        let started = try await opening.value
        let link = AccountExchangeRelay(started, platform: route.exchange?.platform == true, bridge: bridge)
        guard started.localPort > 0, (16...64).contains(started.handle.utf8.count),
              !Task.isCancelled, !OutboundProxyRouting.required(.relay) else {
            link.close()
            try Task.checkCancellation()
            throw AccountKernelError(code: "no_route", message: QuietDeskText.text("无法使用该共享节点"))
        }
        return link
    }

    private struct Assist: Encodable, Sendable {
        let handle: String
        let enabled, automatic: Bool
        let datagram: Data?
    }

    // Authenticate the exact loopback UDP endpoint before authorizing the
    // local helper. A helper without this operation stays on the relay.
    public func authorizePeer(_ secret: Data, for endpoint: NWEndpoint, mode: RelayPeerAssistMode) {
        guard secret.count == 32, udp, mode != .off, !OutboundProxyRouting.required(.relay), !OutboundProxyRouting.required(.direct),
              RelayHostRegistration.loopbackPort(of: endpoint) == port else { return }
        sendAssist(secret, automatic: mode == .automatic)
    }

    public func disablePeer() { sendAssist(nil, automatic: false) }

    private func sendAssist(_ secret: Data?, automatic: Bool) {
        lock.withLock {
            guard let id = handle, secret != nil || peerEnabled else { return }
            peerEnabled = secret != nil
            // Preserve ordering if the user switches off during authentication.
            peerRequest = Task.detached { [bridge, previous = peerRequest] in
                await previous?.value
                let request = Assist(handle: id, enabled: secret != nil, automatic: automatic, datagram: secret)
                let _: Stopped? = try? await bridge.call("relay.exchange.assist", params: request)
            }
        }
    }

    /// Read the local helper only. A missing reply from an older helper or a
    /// delayed response after this connection closed cannot raise an alert.
    public func takeBudgetWarning() async -> String? {
        await sample(warningOnly: true).warning
    }

    public func sample() async -> (usage: Usage?, warning: String?) {
        await sample(warningOnly: false)
    }

    private func sample(warningOnly: Bool) async -> (usage: Usage?, warning: String?) {
        if OutboundProxyRouting.required(.relay) || OutboundProxyRouting.required(.direct) { disablePeer() }
        guard let limitedAtOpen, let id = lock.withLock({ warningOnly && warned ? nil : handle }) else { return (nil, nil) }
        var status: Status?
        if !warningOnly || !limitedAtOpen {
            status = try? await bridge.call("relay.exchange.status", params: Handle(handle: id))
        }
        return lock.withLock {
            guard !Task.isCancelled, handle == id else { return (nil, nil) }
            let usage = status?.usage(platform: platform)
            guard !warned, limitedAtOpen || status?.lastBudget == true else { return (usage, nil) }
            warned = true
            return (usage, QuietDeskText.text("共享线路已进入最后一段可用额度。用尽后请改用直连或其他可用线路。"))
        }
    }

    deinit { close() }

    public func close() {
        let id = lock.withLock { defer { handle = nil }; return handle }
        guard let id, !id.isEmpty else { return }
        Task.detached { [bridge] in
            let _: Stopped? = try? await bridge.call("relay.exchange.stop", params: Handle(handle: id))
        }
    }
}

/// A route needs only the negotiated label and the user's decision about the
/// concrete batch. Keep the account bridge and native dialogs in the app.
@MainActor
public protocol ToolTrafficConsent: AnyObject {
    var routeLabel: String? { get }
    var quote: AccountTrafficQuote? { get }
    func confirmBatch(bytes: UInt64) async throws -> Bool
}

/// A browsing connection and each subsequent batch use separate decisions.
/// Unknown size is explicit. A TCP mapping cannot promise a finite total.
public struct AccountTrafficIntent: Codable, Equatable, Sendable {
    public enum Purpose: String, Codable, Sendable { case files, port }
    public let purpose: Purpose
    public let estimate: String
    public init(_ purpose: Purpose, bytes: UInt64? = nil) {
        self.purpose = purpose
        self.estimate = purpose == .port ? "-1" : bytes.flatMap(Int64.init(exactly:)).map(String.init) ?? "-1"
    }
}

public struct AccountTrafficGrant: Codable, Sendable {
    public let purpose: AccountTrafficIntent.Purpose
    public let estimate: String
    public let node: String
    public let target: String
    public let platform: Bool
    public let revision: Int64
    public private(set) var confirmed: Bool
    public private(set) var largeConfirmed: Bool

    fileprivate mutating func accept(second: Bool) {
        confirmed = true
        largeConfirmed = second
    }
}

public struct AccountTrafficQuote: Decodable, Sendable {
    public let grant: AccountTrafficGrant
    public let available: String
    public let platformRemaining: String
    public let platformDaily: String
    public let threshold: String
    public let second: Bool

    public func matches(_ request: AccountTrafficIntent, route: AccountRoutePlan.Route) -> Bool {
        guard request.purpose == grant.purpose, request.estimate == grant.estimate,
              !grant.confirmed, !grant.largeConfirmed, grant.revision >= 0,
              let entry = route.relay, entry.node == grant.node, grant.target == entry.deviceID.uuidString.lowercased(),
              route.owned == nil, grant.platform == (route.exchange?.platform ?? true),
              let limit = Int64(threshold), limit > 0, let size = Int64(grant.estimate), size >= -1,
              [available, platformRemaining, platformDaily].allSatisfy({ (Int64($0) ?? -1) >= 0 }) else { return false }
        return second == (size < 0 || size > limit)
    }

    public func needsSecondConfirmation(for bytes: UInt64?) -> Bool {
        guard let bytes, let limit = UInt64(threshold) else { return true }
        return bytes > limit
    }

    public func approving(secondDecision: Bool) throws -> AccountTrafficGrant {
        guard !second || secondDecision else { throw CancellationError() }
        var decision = grant
        decision.accept(second: secondDecision)
        return decision
    }

    public func message(estimated bytes: UInt64? = nil, secondDecision: Bool = false) -> String {
        func format(_ number: String) -> String {
            guard let count = Int64(number), count >= 0 else { return QuietDeskText.text("总量未知，按实际流量结算") }
            return ByteCountFormatter.string(fromByteCount: count, countStyle: .binary)
        }
        let cost = grant.platform ? QuietDeskText.text("平台日配额") : QuietDeskText.text("互助流量 1∶1")
        let quota = platformDaily == "0" ? QuietDeskText.text("不限额") : format(platformRemaining)
        let size = bytes.map { String($0) } ?? grant.estimate
        let estimate = grant.purpose == .files && size == "0" && bytes == nil
            ? QuietDeskText.text("仅浏览目录，传输前单独确认") : format(size)
        let lines = [
            cost,
            QuietDeskText.format("互助余额 %@ · 平台剩余 %@", format(available), quota),
            QuietDeskText.format("预估用量 %@", estimate),
            secondDecision ? QuietDeskText.format("用量可能超过 %@，请再次确认。", format(threshold)) : nil
        ]
        return lines.compactMap { $0 }.joined(separator: "\n")
    }
}

extension AccountTrafficQuote {
    /// Refresh monetary values immediately before a file batch, including
    /// recovery and reconnects. Never authorize against a saved quote.
    public func refreshed(through bridge: any AccountKernelBridge) async throws -> Self {
        struct Snapshot: Decodable {
            struct Policy: Decodable { let ownOnly: Bool; let threshold: String }
            let available: String
            let platformRemaining: String
            let platformDaily: String
            let consume: Bool
            let canConsume: Bool
            let preferences: Policy
        }
        let hub: Snapshot = try await bridge.call("account.relayHub", params: ["action": "read"])
        guard !hub.preferences.ownOnly else {
            throw DeskError.invalid(QuietDeskText.text("已启用仅直连与自有节点，请重新连接"))
        }
        guard grant.platform || (hub.consume && hub.canConsume && (Int64(hub.available) ?? 0) > 0) else {
            throw DeskError.invalid(QuietDeskText.text("互助额度不足或消费已关闭"))
        }
        return .init(grant: grant, available: hub.available, platformRemaining: hub.platformRemaining,
                     platformDaily: hub.platformDaily, threshold: hub.preferences.threshold, second: second)
    }
}
