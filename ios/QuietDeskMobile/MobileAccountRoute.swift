import Foundation
import Network
#if os(iOS)
import UIKit
#endif
import QuietDeskCore

private extension AccountExchangeHint {
    var mobileLabel: String {
        label(balance: Int64(available).map { QuietDeskText.format("连接时可用 %@", MobileTrafficAmount($0).text) })
    }
}

public final class MobileAccountRoute: @unchecked Sendable {
    let trafficQuote: AccountTrafficQuote?
    public struct Endpoint: Equatable, Sendable {
        public let host: String
        public let port: UInt16
    }

    public let target: AccountDeviceIdentity
    public let credential: AccountSessionCredential
    public let endpoint: Endpoint
    public let lineName: String
    public let reusedCredential: Bool
    let relayBridge: RelayViewerBridge?
    let relayNode: String?
    let relayDisplayName: String?
    let udpEnabled: Bool?
    let exchange: AccountExchangeRelay?
    let isDirect: Bool
    let kind: AccountRoutePlan.Route.Kind
    /// Clipboard and tools follow the authenticated control channel even if video moves to direct UDP.
    let controlPath: SessionLinkSummary.Path
    let offer: MobileIDOffer?
    let membership: MobileAccountMembership
    let desktop: DesktopSelection?

    struct DesktopSelection {
        let reason: DiagnosticRoute.SelectionReason
        let proxyScope: OutboundProxyRouting.Scope?
        let refreshCredential: (@MainActor (_ allowNetworkFallback: Bool) async throws -> MobileAccountRoute)?
        let record: @MainActor (Observation) -> Void

        enum Observation { case connected, roundTrip(Double), failed }

        // Only same-account desktop selections can opt a platform lease into peer assist.
        // An older route plan can omit UDP support, leaving discovery to the authenticated node.
        func relayAssist(_ preference: RelayPeerAssistMode, viewerUDP: Bool, routeUDP: Bool?) -> RelayPeerAssistMode {
            guard proxyScope == nil, viewerUDP, routeUDP != false else { return .off }
            return preference
        }
    }
    private let release: @Sendable () -> Void
    private let alternate: (@MainActor () async throws -> MobileAccountRoute)?
    private let lock = NSLock()
    private var closed = false

    fileprivate init(target: AccountDeviceIdentity, credential: AccountSessionCredential, endpoint: Endpoint,
                     candidate: AccountRoutePlan.Route, lineName: String, reusedCredential: Bool,
                     relayBridge: RelayViewerBridge?, exchange: AccountExchangeRelay? = nil, offer: MobileIDOffer?, membership: MobileAccountMembership,
                     alternate: (@MainActor () async throws -> MobileAccountRoute)?,
                     desktop: DesktopSelection?, release: @escaping @Sendable () -> Void) {
        self.target = target
        self.credential = credential
        self.endpoint = endpoint
        self.lineName = lineName
        trafficQuote = candidate.traffic
        self.reusedCredential = reusedCredential
        self.relayBridge = relayBridge
        relayNode = candidate.relayChoiceID
        relayDisplayName = candidate.exchange?.name ?? candidate.relay?.node
        self.exchange = exchange
        udpEnabled = exchange?.udp ?? candidate.udp
        isDirect = candidate.usesDirectSocket
        kind = candidate.kind
        controlPath = SessionLinkSummary(route: candidate, local: candidate.kind == .lan,
                                         punched: false, rtt: nil, loss: nil, usage: nil).path
        self.offer = offer
        self.membership = membership
        self.desktop = desktop
        self.alternate = alternate
        self.release = release
    }

    deinit { close() }

    public func close() { close(result: .failed) }

    func close(result: AccountIDConnection.Result) {
        if closeEndpoint() { offer?.finish(result) }
    }

    @MainActor
    func takeAlternate() -> (@MainActor () async throws -> MobileAccountRoute)? {
        guard let alternate, closeEndpoint() else { return nil }
        return alternate
    }

    private func closeEndpoint() -> Bool {
        let first = lock.withLock {
            guard !closed else { return false }
            closed = true
            return true
        }
        if first { release() }
        return first
    }

    var diagnosticControlRoute: DiagnosticRoute.Control {
        kind == .relay ? .relay : .direct
    }

    public var auditRoute: String {
        kind.rawValue
    }
}

struct MobileIDCodeRequired: LocalizedError {
    let previouslyAuthorized: Bool

    var errorDescription: String? {
        previouslyAuthorized ? "已信任凭据未获接受，请重新输入验证码。" : "请输入对方设备的验证码或访问密码。"
    }
}

struct MobileUnattendedPINRequired: Error {
    let device: UUID
    let incorrect: Bool
}

final class MobileIDOffer: @unchecked Sendable {
    let id: String
    private let bridge: any AccountKernelBridge
    private let lock = NSLock()
    private var ended = false
    private var beganAt: TimeInterval?

    init(id: String, bridge: any AccountKernelBridge) {
        self.id = id
        self.bridge = bridge
    }

    deinit { finish(.failed) }

    func begin(route: AccountIDConnection.Route) async throws {
        try await AccountIDConnection.begin(id, role: .viewer, route: route, through: bridge)
        lock.withLock { beganAt = SessionClock.uptime }
    }

    func finish(_ result: AccountIDConnection.Result) {
        let seconds: Int64? = lock.withLock {
            guard !ended else { return nil }
            ended = true
            return beganAt.map { Int64(max(0, SessionClock.uptime - $0)) } ?? 0
        }
        guard let seconds else { return }
        let id = self.id
        let bridge = self.bridge
        Task.detached { try? await AccountIDConnection.end(id, result: result, seconds: seconds, through: bridge) }
    }
}

@MainActor
final class MobileAccountRouteExecutor {
    private enum Authentication {
        case account(AccountDeviceIdentity, reuse: Bool)
        case code(ExchangeCode)
        case persistent(MobileIDApproval)
    }

    private struct ExchangeCode {
        let nid: Int
        let secret: String
    }

    private struct CacheEntry {
        let account: UUID
        let credential: AccountSessionCredential
        let route: AccountRoutePlan.Route
    }

    private struct QualityKey: Hashable {
        let device: UUID
        let route: AccountRoutePlan.Route
        let proxied: Bool
    }

    private struct Quality {
        var connected: Double?
        var roundTrip: Double?
        var failed: TimeInterval?
        var updated: TimeInterval
    }

    private struct DesktopAttempt {
        let onProxy: @MainActor (UUID) -> Void
        let epoch: UInt64
        let revocation: Int64
        let reason: DiagnosticRoute.SelectionReason
        let remainingAfterRefresh: Set<AccountRoutePlan.Route>
    }

    private var quality: [QualityKey: Quality] = [:]
    private var membership: MobileAccountMembership?
    private var epoch: UInt64 = 0


    private weak var bridge: MobileAccountManager?
    private var cache: [UUID: CacheEntry] = [:]
    private let queue = DispatchQueue(label: "local.quietdesk.mobile.account.exchange", qos: .userInitiated)

    init(bridge: MobileAccountManager) { self.bridge = bridge }

    func invalidate(_ device: UUID) { cache.removeValue(forKey: device) }

    func reconcile(_ snapshot: AccountStateSnapshot, previouslyRevoked: [UUID: Int64]) {
        let current = MobileAccountMembership(snapshot)
        if current != membership {
            membership = current
            epoch &+= 1
            cache.removeAll()
            quality.removeAll()
        }
        guard let account = current?.accountID else { return }
        let revoked = snapshot.revocations(newerThan: previouslyRevoked)
        let present = Set(snapshot.devices.map(\.uuid))
        quality = quality.filter { present.contains($0.key.device) && !revoked.contains($0.key.device) }
        let now = Date().timeIntervalSince1970
        cache = cache.filter { id, entry in
            entry.account == account && present.contains(id) && !revoked.contains(id) && Double(entry.credential.exp) > now
        }
    }

    func open(device: UUID, membership: MobileAccountMembership, reuse: Bool, unattendedPIN: String = "",
              onProxy: (@MainActor (UUID) -> Void)? = nil, requireProxy: Bool = false,
              selectedRelay: MobileRelaySelection? = nil, tool: AccountTrafficIntent? = nil) async throws -> MobileAccountRoute {
        try await openAccount(device: device, membership: membership, reuse: reuse, unattendedPIN: unattendedPIN, onProxy: onProxy,
                              requireProxy: requireProxy, selectedRelay: selectedRelay, tool: tool)
    }

    private func openAccount(device: UUID, membership: MobileAccountMembership, reuse: Bool, unattendedPIN: String = "",
              onProxy: (@MainActor (UUID) -> Void)? = nil, requireProxy: Bool = false,
              selectedRelay: MobileRelaySelection? = nil, tool: AccountTrafficIntent? = nil,
              restrictedTo allowed: Set<AccountRoutePlan.Route>? = nil, expectedNID: Int? = nil,
              previous: DesktopAttempt? = nil, renewing: AccountRoutePlan.Route? = nil,
              remainingAfterRefresh: Set<AccountRoutePlan.Route> = []) async throws -> MobileAccountRoute {
        guard let bridge else { throw DeskError.invalid("账号内核尚未启动") }
        let startedEpoch = epoch
        let revocation = bridge.snapshot?.revocationCutoffs[device] ?? 0
        if let previous, previous.epoch != startedEpoch || previous.revocation != revocation {
            throw CancellationError()
        }
        let plan: AccountRoutePlan
        do {
            if let selectedRelay {
                guard onProxy != nil else { throw DeskError.invalid("切换节点仅适用于同账号远控") }
                guard device == selectedRelay.peer else { throw CancellationError() }
                plan = try await AccountIDConnection.switchRelay(for: device, node: selectedRelay.id, through: bridge)
                guard selectedRelay.matches(plan) else {
                    throw DeskError.invalid(QuietDeskText.text("节点或计费方式已变化，请重新选择。"))
                }
            } else {
                plan = try await AccountIDConnection.routes(for: device, through: bridge,
                    publicDirect: !requireProxy && !OutboundProxyRouting.required(.direct),
                    exchange: (onProxy != nil || tool != nil) && !requireProxy && !OutboundProxyRouting.required(.relay)
                        && bridge.snapshot?.server.features.supportsPersonalRoutes == true, tool: tool)
            }
        } catch let failure as AccountKernelError where failure.code == "no_route" {
            let name = bridge.snapshot?.devices.first(where: { $0.uuid == device })?.name ?? "设备"
            throw AccountKernelError(code: failure.code, message: "无法连接「\(name)」：\(failure.message)")
        }
        guard plan.mode == .account, plan.session == nil, let identity = plan.target.identity, identity.uuid == device, expectedNID.map({ $0 == identity.nid }) ?? true else {
            throw DeskError.invalid("账号线路计划无效")
        }
        if let tool {
            guard selectedRelay == nil, onProxy == nil, plan.routes.allSatisfy({ route in
                route.usesDirectSocket || route.owned != nil || route.traffic?.matches(tool, route: route) == true
            }) else { throw DeskError.invalid(QuietDeskText.text("缺少有效的流量确认信息")) }
        }
        return try await selectAccount(plan.routes.filter { allowed?.contains($0) ?? true }, identity: identity,
                                       membership: membership, reuse: reuse && selectedRelay == nil, unattendedPIN: unattendedPIN, onProxy: onProxy,
                                       requireProxy: requireProxy, epoch: startedEpoch, revocation: revocation,
                                       recovering: previous != nil && reuse, renewing: renewing,
                                       remainingAfterRefresh: remainingAfterRefresh)
    }

    func open(address: AccountAddress, membership: MobileAccountMembership, secret: String?,
              approval: MobileIDApproval?, onAwaitingHostResult: @escaping @Sendable () async -> Void,
              onProxy: (@MainActor (UUID) -> Void)? = nil, requireProxy: Bool = false) async throws -> MobileAccountRoute {
        guard let bridge else { throw DeskError.invalid("账号内核尚未启动") }
        let startedEpoch = epoch
        let prior = bridge.snapshot?.revocationCutoffs
        let plan = try await AccountIDConnection.routes(for: address, through: bridge,
            publicDirect: !requireProxy && !OutboundProxyRouting.required(.direct),
            exchange: onProxy != nil && !requireProxy && !OutboundProxyRouting.required(.relay)
                && bridge.snapshot?.server.features.supportsPersonalRoutes == true)
        let offer = plan.session.map { MobileIDOffer(id: $0, bridge: bridge) }
        do {
            guard MobileAccountMembership(bridge.snapshot) == membership else { throw CancellationError() }
            let authentication: Authentication
            switch plan.mode {
            case .account:
                guard offer == nil, let identity = plan.target.identity else { throw DeskError.invalid("账号线路计划无效") }
                return try await selectAccount(plan.routes, identity: identity, membership: membership, reuse: true,
                                               onProxy: onProxy, requireProxy: requireProxy, epoch: startedEpoch,
                                               revocation: prior?[identity.uuid] ?? 0)
            case .code:
                guard offer != nil else { throw DeskError.invalid("连接已过期，请重新发起。") }
                if let secret, !secret.isEmpty {
                    authentication = .code(ExchangeCode(nid: address.nid, secret: secret))
                } else if let approval, approval.membership == membership, approval.target.nid == address.nid {
                    if let target = plan.target.uuid, target != approval.target.uuid {
                        throw MobileIDCodeRequired(previouslyAuthorized: true)
                    }
                    authentication = .persistent(approval)
                } else {
                    throw MobileIDCodeRequired(previouslyAuthorized: false)
                }
            }
            return try await select(from: plan.routes[...], name: plan.target.name, authentication: authentication,
                                    membership: membership, offer: offer, onAwaitingHostResult: onAwaitingHostResult)
        } catch {
            offer?.finish(.failed)
            throw error
        }
    }

    private static func proxyScope(_ route: AccountRoutePlan.Route) -> OutboundProxyRouting.Scope? {
        switch route.kind {
        case .lan, .publicDirect: .direct
        case .relay: .relay
        }
    }

    private static func isProxied(_ route: AccountRoutePlan.Route) -> Bool {
        proxyScope(route).map { OutboundProxyRouting.required($0) } ?? false
    }

    private func selectAccount(_ candidates: [AccountRoutePlan.Route], identity: AccountDeviceIdentity,
                               membership: MobileAccountMembership, reuse: Bool, unattendedPIN: String = "", onProxy: (@MainActor (UUID) -> Void)?,
                               requireProxy: Bool, epoch: UInt64, revocation: Int64,
                               recovering: Bool = false, renewing: AccountRoutePlan.Route? = nil,
                               remainingAfterRefresh: Set<AccountRoutePlan.Route> = []) async throws -> MobileAccountRoute {
        var routes = candidates
        var reason: DiagnosticRoute.SelectionReason = recovering ? .routeFallback : .accountPlan
        if let onProxy {
            var mandatory = requireProxy
            var direct: [AccountRoutePlan.Route] = []
            var proxied: [AccountRoutePlan.Route] = []
            // Keep the kernel's boundary between direct attempts and mandatory proxy attempts.
            for route in candidates where route.relay.map({ $0.deviceID == identity.uuid }) ?? true {
                if Self.isProxied(route) {
                    mandatory = true
                    proxied.append(route)
                } else if !mandatory {
                    direct.append(route)
                }
            }
            let (first, directReason) = ranked(direct, device: identity.uuid, proxied: false)
            let (second, proxyReason) = ranked(proxied, device: identity.uuid, proxied: true)
            routes = first + second
            if let renewing, let index = routes.firstIndex(of: renewing) {
                routes.remove(at: index)
                routes.insert(renewing, at: 0)
            } else if !recovering {
                reason = first.isEmpty ? proxyReason : directReason
            }
            let attempt = DesktopAttempt(onProxy: onProxy, epoch: epoch, revocation: revocation, reason: reason,
                                         remainingAfterRefresh: remainingAfterRefresh)
            return try await select(from: routes[...], name: identity.name, authentication: .account(identity, reuse: reuse),
                                    membership: membership, offer: nil, requireProxy: requireProxy, desktop: attempt, unattendedPIN: unattendedPIN)
        }
        return try await select(from: routes[...], name: identity.name, authentication: .account(identity, reuse: reuse),
                                membership: membership, offer: nil)
    }

    private func ranked(_ routes: [AccountRoutePlan.Route], device: UUID, proxied: Bool)
        -> ([AccountRoutePlan.Route], DiagnosticRoute.SelectionReason) {
        let now = SessionClock.uptime
        // The kernel orders LAN, personal lines, public lines and relay. Compare measurements
        // only among endpoints at the same position in that transport policy.
        var group = 0
        let scores = routes.enumerated().map { index, route in
            if index > 0 {
                let previous = routes[index - 1]
                if previous.kind != route.kind || previous.owned != route.owned || previous.exchange?.platform != route.exchange?.platform { group += 1 }
            }
            let entry = quality[QualityKey(device: device, route: route, proxied: proxied)]
            let recent = entry.flatMap { now - $0.updated < 600 ? $0 : nil }
            let failed = recent?.failed.map { now - $0 < 60 } ?? false
            let score = recent?.connected.map { $0 + (recent?.roundTrip ?? 0) }
            let tier = failed ? 2 : (score == nil ? 1 : 0)
            return (route: route, index: index, failed: failed, rank: (group, tier, score ?? .infinity, index))
        }
        let sorted = scores.sorted { $0.rank < $1.rank }
        let reason: DiagnosticRoute.SelectionReason
        if let winner = sorted.first, winner.index != 0 {
            reason = scores[0].failed && !winner.failed ? .accountRecentFailure : .accountMeasuredQuality
        } else {
            reason = .accountPlan
        }
        return (sorted.map(\.route), reason)
    }

    private func record(_ observation: MobileAccountRoute.DesktopSelection.Observation,
                        key: QualityKey, started: TimeInterval) {
        let now = SessionClock.uptime
        quality = quality.filter { now - $0.value.updated < 600 }
        var entry = quality[key] ?? Quality(updated: now)
        switch observation {
        case .connected: entry.connected = (now - started) * 1_000; entry.failed = nil
        case .roundTrip(let ms): entry.roundTrip = ms
        case .failed: entry.failed = now
        }
        entry.updated = now
        quality[key] = entry
    }

    private func checkDesktop(_ attempt: DesktopAttempt, device: UUID, in bridge: MobileAccountManager) throws {
        guard attempt.epoch == epoch, (bridge.snapshot?.revocationCutoffs[device] ?? 0) == attempt.revocation,
              bridge.snapshot?.devices.contains(where: { $0.uuid == device }) == true else { throw CancellationError() }
    }

    static func canTryAlternate(after error: any Error) -> Bool {
        if let proxy = error as? OutboundProxy.Failure { return proxy.retryable }
        if let relay = error as? RelayTransportError { return relay.retryable && relay != .ticketUnavailable }
        if let relay = error as? RelayServiceError { return relay.retryable }
        if case .tls = error as? NWError { return false }
        if let kernel = error as? AccountKernelError { return kernel.code == "network" || kernel.code == "no_route" }
        return !(error is CancellationError)
    }

    private func select(from routes: ArraySlice<AccountRoutePlan.Route>, name: String, authentication: Authentication,
                        membership: MobileAccountMembership, offer: MobileIDOffer?,
                        onAwaitingHostResult: (@Sendable () async -> Void)? = nil,
                        requireProxy: Bool = false, desktop: DesktopAttempt? = nil, unattendedPIN: String? = nil) async throws -> MobileAccountRoute {
        guard let bridge else { throw CancellationError() }
        var failure: (any Error)?
        var allFailuresWereNetwork = true
        var stages: [AccountExchangeFailure] = []
        var requiresProxy = requireProxy
        var attempted = 0
        for index in routes.indices {
            try Task.checkCancellation()
            guard MobileAccountMembership(bridge.snapshot) == membership else { throw CancellationError() }
            let candidate = routes[index]
            if offer != nil && candidate.usesDirectSocket { continue }
            if candidate.exchange != nil {
                guard (desktop != nil || offer != nil || candidate.traffic != nil), candidate.exchange?.session == offer?.id, !requiresProxy, !Self.isProxied(candidate) else { continue }
            }
            if candidate.kind == .publicDirect {
                guard case .account = authentication, !Self.isProxied(candidate) else { continue }
            }
            if let relay = candidate.relay {
                switch authentication {
                case .account(let identity, _) where relay.deviceID != identity.uuid:
                    continue
                case .persistent(let approval) where relay.deviceID != approval.target.uuid:
                    throw MobileIDCodeRequired(previouslyAuthorized: true)
                default: break
                }
            }

            let proxied = Self.isProxied(candidate)
            if requiresProxy && !proxied { continue }
            requiresProxy = proxied
            attempted += 1
            let started = SessionClock.uptime
            let desktopIdentity: AccountDeviceIdentity?
            if desktop != nil, case .account(let identity, _) = authentication { desktopIdentity = identity }
            else { desktopIdentity = nil }
            if let desktop, let identity = desktopIdentity {
                try checkDesktop(desktop, device: identity.uuid, in: bridge)
                if proxied { desktop.onProxy(identity.uuid) }
            }
            let key = desktopIdentity.map { QualityKey(device: $0.uuid, route: candidate, proxied: proxied) }

            func noteFailure(_ error: any Error) throws {
                try Task.checkCancellation()
                if let desktop, let key {
                    try checkDesktop(desktop, device: key.device, in: bridge)
                    guard Self.canTryAlternate(after: error) else { throw error }
                    // Only confirmed transport outages can continue the existing session's backoff.
                    // A rejected identity, malformed reply or missing authorization must end the attempt.
                    let networkFailure = error is NWError || error is OutboundProxy.Failure || error is RelayTransportError
                        || error is RelayServiceError || (error as? AccountKernelError)?.code == "network"
                    allFailuresWereNetwork = allFailuresWereNetwork && networkFailure
                    record(.failed, key: key, started: started)
                }
                failure = error
            }

            var decision: AccountTrafficGrant?
            if let quote = candidate.traffic {
                decision = try await MobileTrafficConfirmation.approve(quote)
                try Task.checkCancellation()
                guard MobileAccountMembership(bridge.snapshot) == membership else { throw CancellationError() }
            }
            let endpoints: [MobileAccountRoute.Endpoint]
            let lease: @Sendable () -> Void
            var relay: RelayViewerBridge?
            var exchange: AccountExchangeRelay?
            do {
                switch candidate.kind {
                case .lan:
                    guard let host = candidate.host, !host.isEmpty, candidate.port != 0 else {
                        throw DeskError.invalid("账号线路地址无效")
                    }
                    endpoints = [.init(host: host, port: candidate.port)]
                    lease = {}
                case .publicDirect:
                    guard let host = candidate.host,
                          let publicEndpoint = AccountPublicDirectEndpoint(ip: host, port: candidate.port) else {
                        throw DeskError.invalid("账号线路地址无效")
                    }
                    let resolved = await publicEndpoint.resolvedTargets()
                    guard !resolved.isEmpty else {
                        throw DeskError.invalid("账号线路地址无效")
                    }
                    endpoints = resolved.map { .init(host: $0.host, port: $0.port) }
                    lease = {}
                case .relay:
                    if candidate.exchange != nil {
                        let link = try await AccountExchangeRelay.open(candidate, session: offer?.id, through: bridge, traffic: decision)
                        endpoints = [.init(host: "127.0.0.1", port: link.port)]
                        exchange = link
                        lease = { link.close() }
                        break
                    }
                    let opened = try await AccountIDConnection.openRelay(candidate, session: offer?.id, through: bridge, traffic: decision)
                    endpoints = [.init(host: "127.0.0.1", port: opened.port)]
                    relay = opened.bridge
                    lease = { opened.bridge.stop() }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try noteFailure(error)
                continue
            }

            let publicDirectDeadline = candidate.kind == .publicDirect ? SessionClock.uptime + 4.0 : nil
            for endpoint in endpoints {
                if let publicDirectDeadline, SessionClock.uptime >= publicDirectDeadline { break }
                do {
                    try Task.checkCancellation()
                    guard MobileAccountMembership(bridge.snapshot) == membership else { throw CancellationError() }
                    if let desktop, let key {
                        try checkDesktop(desktop, device: key.device, in: bridge)
                        guard !requiresProxy || Self.isProxied(candidate) else { throw OutboundProxy.Failure.configuration }
                    }
                    var title: String
                    switch candidate.kind {
                    case .lan: title = "局域网直连"
                    case .publicDirect: title = QuietDeskText.text("公网直连")
                    case .relay: title = candidate.owned != nil ? "自有中继 · 免费" : candidate.exchange?.mobileLabel ?? "平台中继线路"
                    }

                    if proxied { title += " · 出站代理 · 代理端 DNS" }

                    func selected(_ target: AccountDeviceIdentity, _ credential: AccountSessionCredential, reused: Bool,
                                  alternate: (@MainActor () async throws -> MobileAccountRoute)? = nil) -> MobileAccountRoute {
                        var next = alternate
                        var selection: MobileAccountRoute.DesktopSelection?
                        if let desktop, let key {
                            let remaining = Set(routes[routes.index(after: index)...]).union(desktop.remainingAfterRefresh).subtracting([candidate])
                            if !remaining.isEmpty {
                                next = { [self] in
                                    try await openAccount(device: target.uuid, membership: membership, reuse: true,
                                                          onProxy: desktop.onProxy, requireProxy: proxied, restrictedTo: remaining,
                                                          expectedNID: target.nid, previous: desktop)
                                }
                            }
                            let refresh: (@MainActor (Bool) async throws -> MobileAccountRoute)?
                            if reused {
                                refresh = { [self] allowNetworkFallback in
                                    try await openAccount(device: target.uuid, membership: membership, reuse: false,
                                                          onProxy: desktop.onProxy, requireProxy: proxied,
                                                          restrictedTo: allowNetworkFallback ? remaining.union([candidate]) : [candidate],
                                                          expectedNID: target.nid, previous: desktop, renewing: candidate,
                                                          remainingAfterRefresh: allowNetworkFallback ? [] : remaining)
                                }
                            } else {
                                refresh = nil
                            }
                            selection = .init(reason: attempted > 1 ? .routeFallback : desktop.reason,
                                              proxyScope: proxied ? Self.proxyScope(candidate) : nil,
                                              refreshCredential: refresh) { [weak self, weak bridge] observation in
                                guard let self, let bridge, (try? checkDesktop(desktop, device: key.device, in: bridge)) != nil else { return }
                                record(observation, key: key, started: started)
                            }
                        }
                        return MobileAccountRoute(target: target, credential: credential, endpoint: endpoint,
                                                  candidate: candidate, lineName: title, reusedCredential: reused,
                                                  relayBridge: relay, exchange: exchange, offer: offer, membership: membership,
                                                  alternate: next, desktop: selection, release: lease)
                    }

                    let exchange: AccountExchangeTarget
                    switch authentication {
                    case .account(let identity, let reuse):
                        if reuse, candidate.kind != .publicDirect, let cached = cache[identity.uuid], cached.account == membership.accountID,
                           desktop == nil || cached.route == candidate,
                           Double(cached.credential.exp) > Date().timeIntervalSince1970 {
                            return selected(identity, cached.credential, reused: true)
                        }
                        exchange = .account(identity.uuid)
                    case .code(let code):
                        guard let offer else { throw DeskError.invalid("连接已过期，请重新发起。") }
                        exchange = .code(nid: code.nid, secret: code.secret, session: offer.id)
                    case .persistent(let approval):
                        let value = approval.credential
                        let credential = try AccountSessionCredential(id: value.id, key: value.key.data, scope: .desktop,
                                                                      exp: 0, persistent: true)
                        let remaining = routes[routes.index(after: index)...]
                        let next: (@MainActor () async throws -> MobileAccountRoute)?
                        if remaining.isEmpty {
                            next = nil
                        } else {
                            next = { [self] in
                                do {
                                    return try await select(from: remaining, name: name, authentication: authentication,
                                                            membership: membership, offer: offer, requireProxy: proxied)
                                } catch {
                                    offer?.finish(.failed)
                                    throw error
                                }
                            }
                        }
                        return selected(approval.target, credential, reused: true, alternate: next)
                    }

                    let connection: NWConnection
                    do {
                        connection = try await readyConnection(endpoint, direct: candidate.usesDirectSocket)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        lease()
                        if candidate.kind == .publicDirect { continue }
                        try noteFailure(error)
                        break
                    }
                    let result = try await AccountExchange.request(connection: connection, bridge: bridge, target: exchange,
                                                                   publicDirectProbe: candidate.kind == .publicDirect,
                                                                   unattendedPIN: unattendedPIN,
                                                                   onAwaitingHostResult: onAwaitingHostResult)
                    switch result {
                    case .approved(let credential, let peer):
                        switch authentication {
                        case .account(let identity, _):
                            guard peer.uuid == identity.uuid, peer.nid == identity.nid, credential.scope == .full else {
                                if candidate.kind == .publicDirect {
                                    lease()
                                    continue
                                }
                                throw DeskError.invalid("对端返回的账号权限无效")
                            }
                        case .code(let code):
                            guard peer.nid == code.nid, credential.scope == .desktop,
                                  candidate.relay.map({ $0.deviceID == peer.uuid }) ?? true else {
                                throw DeskError.invalid("对端返回的设备身份或权限无效")
                            }
                        case .persistent: break
                        }
                        try Task.checkCancellation()
                        guard MobileAccountMembership(bridge.snapshot) == membership else { throw CancellationError() }
                        if let desktop, let key { try checkDesktop(desktop, device: key.device, in: bridge) }
                        if case .account = authentication {
                            cache[peer.uuid] = CacheEntry(account: membership.accountID, credential: credential, route: candidate)
                        }
                        return selected(peer, credential, reused: false)
                    case .rejected(let rejection):
                        if let desktop, let key {
                            switch rejection.reason {
                            case "unattended_pin_required", "unattended_pin_invalid":
                                try checkDesktop(desktop, device: key.device, in: bridge)
                                throw MobileUnattendedPINRequired(device: key.device, incorrect: rejection.reason == "unattended_pin_invalid")
                            case "unattended_pin_locked":
                                throw AccountKernelError(code: rejection.reason, message: QuietDeskText.text("无人值守尝试过多，请稍后再试"))
                            default: break
                            }
                        }
                        throw AccountKernelError(code: rejection.reason, message: AccountIDConnection.message(for: rejection))
                    }
                } catch let error as AccountExchangeFailure {
                    let relayFailure = relay?.setupFailure
                    lease()
                    if candidate.kind == .publicDirect {
                        try Task.checkCancellation()
                        continue
                    }
                    guard error.allowsAlternateRoute else { throw error.underlyingError }
                    if desktop != nil && error.stage == .invalidHostReply { throw error.underlyingError }
                    try noteFailure(relayFailure ?? error.underlyingError)
                    if relayFailure == nil { stages.append(error) }
                } catch {
                    lease()
                    throw error
                }
            }
        }
        try Task.checkCancellation()
        if !stages.isEmpty, stages.count == (desktop == nil ? routes.count : attempted), stages.allSatisfy(\.closedAfterPrefix) {
            throw DeskError.invalid(offer == nil
                ? "对端版本不支持账号直连，请升级对端或改用配对码连接。"
                : "对端版本过低。")
        }
        let message = "无法连接「\(name)」：\(failure?.localizedDescription ?? "没有可用线路")"
        if desktop != nil, failure != nil, allFailuresWereNetwork {
            throw AccountKernelError(code: "network", message: message)
        }
        throw DeskError.invalid(message)
    }

    private func readyConnection(_ endpoint: MobileAccountRoute.Endpoint, direct: Bool) async throws -> NWConnection {
        guard let port = NWEndpoint.Port(rawValue: endpoint.port) else { throw DeskError.invalid("端口无效") }
        let proxy = direct ? try OutboundProxyRouting.proxy(.direct) : nil
        let parameters = NWParameters.tcp
        let destination = try proxy?.endpoint(for: endpoint.host, port: port, using: parameters)
            ?? .hostPort(host: NWEndpoint.Host(endpoint.host), port: port)
        let dial = NWConnection(to: destination, using: parameters)
        do {
            let _: Void = try await CallbackOperation.run { finish in
                dial.stateUpdateHandler = { state in
                    switch state {
                    case .ready: finish(.success(()))
                    case .failed(let error):
                        if proxy != nil { finish(.failure(OutboundProxy.Failure(transportError: error))) }
                        else { finish(.failure(error)) }
                    case .waiting(let error) where proxy != nil && !OutboundProxy.Failure(transportError: error).retryable:
                        finish(.failure(OutboundProxy.Failure(transportError: error)))
                    case .cancelled: finish(.failure(DeskError.invalid("连接已关闭")))
                    default: break
                    }
                }
                dial.start(queue: queue)
                queue.asyncAfter(deadline: .now() + 1.5) {
                    finish(.failure(proxy == nil ? AccountKernelError(code: "network", message: "线路连接超时") : OutboundProxy.Failure.connection))
                }
            }
            dial.stateUpdateHandler = nil
            return dial
        } catch {
            dial.stateUpdateHandler = nil
            dial.cancel()
            throw error
        }
    }
}

@MainActor
enum MobileTrafficConfirmation {
    static func approve(_ quote: AccountTrafficQuote, bytes: UInt64? = nil) async throws -> AccountTrafficGrant {
        let second = bytes.map { quote.needsSecondConfirmation(for: $0) } ?? quote.second
        for again in (second ? [false, true] : [false]) {
            try Task.checkCancellation()
            guard await confirm(quote, bytes: bytes, again: again) else { throw CancellationError() }
        }
        try Task.checkCancellation()
        return try quote.approving(secondDecision: second)
    }

    private static func confirm(_ quote: AccountTrafficQuote, bytes: UInt64?, again: Bool) async -> Bool {
        #if os(iOS)
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive }),
              var host = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController else { return false }
        while let visible = host.presentedViewController, !visible.isBeingDismissed { host = visible }
        guard !(host is UIAlertController), !host.isBeingDismissed, host.viewIfLoaded?.window != nil else { return false }
        let title = QuietDeskText.text(again ? "确认大流量使用" : (quote.grant.purpose == .port ? "端口映射将使用中继" : "文件中心将使用中继"))
        let alert = UIAlertController(title: title, message: quote.message(estimated: bytes, secondDecision: again), preferredStyle: .alert)
        return await withCheckedContinuation { result in
            let resolve: @MainActor (Bool) -> Void = { [weak alert] accepted in
                // Wait for dismissal before presenting the second decision.
                if let transition = alert?.transitionCoordinator,
                   transition.animate(alongsideTransition: nil, completion: { _ in result.resume(returning: accepted) }) { return }
                if let alert, alert.presentingViewController != nil {
                    alert.dismiss(animated: true) { result.resume(returning: accepted) }
                } else { result.resume(returning: accepted) }
            }
            alert.addAction(UIAlertAction(title: QuietDeskText.text("取消"), style: .cancel) { _ in resolve(false) })
            alert.addAction(UIAlertAction(title: QuietDeskText.text(again ? "确认使用" : "继续"), style: again ? .destructive : .default) { _ in resolve(true) })
            host.present(alert, animated: true)
        }
        #else
        return false
        #endif
    }
}
