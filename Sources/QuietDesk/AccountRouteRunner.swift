import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Network
import QuietDeskCore

struct AccountLaunchTarget: Sendable {
    let peer: AccountPeerState?
    let nid: Int
    let accountID: UUID
    let installationID: UUID
    let serverURL: String
    let recordID: UUID?
    let savesRecord: Bool
    var discoversByID = false

    var address: String { "qd:\(nid)" }
    var name: String { peer?.name ?? (try? AccountAddress(nid: nid).displayName) ?? address }
    var identity: RemoteSessionTargetIdentity {
        .init(recordID: peer?.uuid ?? recordID, address: address)
    }
    var videoPreferenceKey: String? {
        if let peer {
            return AccountVideoPreferenceStore.personalKey(
                serverURL: serverURL, accountID: accountID, deviceID: peer.uuid)
        }
        return nil
    }

    func matches(_ snapshot: AccountStateSnapshot?) -> Bool {
        guard let snapshot else { return false }
        return snapshot.phase == .loggedIn && snapshot.account?.id == accountID
            && snapshot.device.uuid == installationID && snapshot.server.url == serverURL
    }
}

@MainActor
final class AccountRouteLease {
    let host: String
    let port: UInt16
    let route: AccountRoutePlan.Route
    private let bridge: any AccountKernelBridge
    let relay: RelayViewerBridge?
    let exchange: AccountExchangeRelay?
    /// The host dialled this viewer's public endpoint; `host` and `port` are the loopback end of that link.
    let reverse: ReverseDirectViewerLink?

    init(host: String, port: UInt16, route: AccountRoutePlan.Route, bridge: any AccountKernelBridge,
         relay: RelayViewerBridge? = nil, exchange: AccountExchangeRelay? = nil, reverse: ReverseDirectViewerLink? = nil) {
        self.host = host
        self.port = port
        self.route = route
        self.bridge = bridge
        self.relay = relay
        self.exchange = exchange
        self.reverse = reverse
    }

    func close() {
        relay?.stop()
        exchange?.close()
        reverse?.stop()
    }
}

@MainActor
struct AccountRouteRunner {
    struct RelaySelection {
        let device: UUID
        let node: String
    }

    struct Cache: Sendable {
        let route: AccountRoutePlan.Route
        let credential: AccountSessionCredential
        let host: AccountDeviceIdentity

        var valid: Bool { credential.exp > Int64(Date().timeIntervalSince1970) }
    }

    /// What a viewer with a published public endpoint can offer a host that it only reached indirectly.
    struct ReverseDirectOffering {
        /// `refused` carries the host's answer, `unsupported` a request the host closed without one.
        enum Outcome: Equatable { case established, refused(ReverseDirectReply.Reason?), unsupported, failed }
        let endpoint: AccountPublicDirectEndpoint
        let localDatagramPort: UInt16?
        let hub: ReverseDirectViewerHub
        let mayOffer: @MainActor (AccountPeerState) -> Bool
        let record: @MainActor (AccountPeerState, Outcome) -> Void
    }

    struct Resolved {
        let lease: AccountRouteLease
        let cache: Cache
        let reusedCredential: Bool
        var session: String? = nil
        var idSwitch = false
        let selectionReason: DiagnosticRoute.SelectionReason
    }

    private struct OK: Decodable { let ok: Bool }
    private struct Report: Encodable {
        let peer: String
        let role = "viewer"
        let mode = "account"
        let route: String
        let startedAt: Int64
        let endedAt: Int64
        let result: String
        let reason: String
        let traffic: SessionTrafficReport?
    }

    let bridge: any AccountKernelBridge

    // Reuse only the authenticated desktop credential of this live ID
    // session. A failed selection never ends the original session.
    func switchID(_ selection: RelaySelection, session: String, cache: Cache,
                  requiresProxy: Bool, peerAssist: RelayPeerAssistMode) async throws -> Resolved {
        guard cache.host.uuid == selection.device, cache.credential.scope == .desktop,
              cache.valid || cache.credential.persistent else { throw invalidRoute }
        let plan = try await AccountIDConnection.switchRelay(for: selection.device, node: selection.node,
                                                              session: session, through: bridge)
        guard plan.target.nid == cache.host.nid, let route = plan.routes.first,
              !requiresProxy || Self.requiresProxy(route) else { throw invalidRoute }
        try Task.checkCancellation()
        let lease = try await open(route, session: session, peerAssist: peerAssist)
        let refreshed = Cache(route: route, credential: cache.credential, host: cache.host)
        return Resolved(lease: lease, cache: refreshed, reusedCredential: true, session: session,
                        idSwitch: true, selectionReason: .accountPlan)
    }

    func connect(_ target: AccountLaunchTarget, cached: Cache?, secret: String? = nil, trusted: TrustedIDHost? = nil,
                 peerAssist: RelayPeerAssistMode = .off, requireProxy: Bool = false, allowPublicDirect: Bool = true, allowExchange: Bool = false,
                 selectedRelay: RelaySelection? = nil, reverseDirect: ReverseDirectOffering? = nil, tool: ToolTrafficApproval? = nil,
                 onMandatoryProxyAttempt: (() -> Void)? = nil,
                 onAwaitingHostResult: (@Sendable () async -> Void)? = nil) async throws -> Resolved {
        var pin = ""
        var mandatoryProxy = requireProxy
        while true {
            do {
                let resolved = try await connect(target, cached: pin.isEmpty ? cached : nil, secret: secret, trusted: trusted,
                    peerAssist: peerAssist, requireProxy: mandatoryProxy, allowPublicDirect: allowPublicDirect, allowExchange: allowExchange, selectedRelay: selectedRelay, tool: tool,
                    onMandatoryProxyAttempt: {
                        mandatoryProxy = true
                        onMandatoryProxyAttempt?()
                    }, onAwaitingHostResult: onAwaitingHostResult, unattendedPIN: pin)
                guard let reverseDirect, selectedRelay == nil, !mandatoryProxy,
                      let direct = await dialBack(resolved, target: target, offering: reverseDirect) else { return resolved }
                return direct
            } catch let error as AccountKernelError {
                try Task.checkCancellation()
                switch error.code {
                case "unattended_pin_required", "unattended_pin_invalid":
                    guard let entered = await UnattendedPasswordPrompt.request(device: target.name, incorrect: error.code == "unattended_pin_invalid") else {
                        throw AccountKernelError(code: "denied", message: QuietDeskText.text("已取消无人值守连接"))
                    }
                    pin = entered
                case "unattended_pin_locked":
                    await UnattendedPasswordPrompt.showLockout(device: target.name)
                    throw AccountKernelError(code: error.code, message: QuietDeskText.text("无人值守尝试过多，请稍后再试"))
                default: throw error
                }
            }
        }
    }

    private func connect(_ target: AccountLaunchTarget, cached: Cache?, secret: String?, trusted: TrustedIDHost?,
                         peerAssist: RelayPeerAssistMode, requireProxy: Bool, allowPublicDirect: Bool, allowExchange: Bool,
                         selectedRelay: RelaySelection?, tool: ToolTrafficApproval?,
                         onMandatoryProxyAttempt: (() -> Void)?,
                         onAwaitingHostResult: (@Sendable () async -> Void)?, unattendedPIN: String) async throws -> Resolved {
        if selectedRelay == nil && target.peer == nil && (secret?.isEmpty ?? true) && trusted == nil {
            throw AccountKernelError(code: "id_code_required", message: "请输入对方的验证码或固定密码。")
        }
        let plan: AccountRoutePlan
        let exchange = allowExchange && !requireProxy && !OutboundProxyRouting.required(.relay)
        let probePublicDirect = allowPublicDirect && !requireProxy && !OutboundProxyRouting.required(.direct)
        if let selectedRelay {
            guard exchange || !selectedRelay.node.hasPrefix("exchange/") else { throw invalidRoute }
            guard target.peer == nil || target.peer?.uuid == selectedRelay.device else { throw invalidRoute }
            plan = try await AccountIDConnection.switchRelay(for: selectedRelay.device, node: selectedRelay.node, through: bridge)
            guard plan.target.nid == target.nid else { throw invalidRoute }
        } else if let peer = target.peer, !target.discoversByID || tool != nil {
            plan = try await AccountIDConnection.routes(for: peer.uuid, through: bridge, stage: .preferred,
                                                        publicDirect: probePublicDirect, exchange: exchange, tool: tool?.intent)
        }
        else { plan = try await AccountIDConnection.routes(for: AccountAddress(nid: target.nid), through: bridge, staged: true,
                                                            publicDirect: probePublicDirect, exchange: exchange) }
        let exchangeTarget: AccountExchangeTarget?
        let session = plan.session
        var succeeded = false
        defer {
            if !succeeded, let session {
                let bridge = bridge
                Task.detached { try? await AccountIDConnection.end(session, result: .failed, through: bridge) }
            }
        }
        switch plan.mode {
        case .account:
            guard session == nil, let id = plan.target.uuid, target.peer == nil || id == target.peer?.uuid else {
                throw invalidRoute
            }
            exchangeTarget = .account(id)
        case .code:
            guard let session, target.peer == nil, plan.target.nid == target.nid else { throw invalidRoute }
            if let secret, !secret.isEmpty { exchangeTarget = .code(nid: target.nid, secret: secret, session: session) }
            else if trusted != nil { exchangeTarget = nil }
            else { throw AccountKernelError(code: "id_code_required", message: "请输入对方的验证码或固定密码。") }
        }
        var lastFailure: Error?
        var proxyFailure: OutboundProxy.Failure?
        func noteFailure(_ error: Error) {
            lastFailure = error
            if let failure = error as? OutboundProxy.Failure, proxyFailure?.retryable != false {
                proxyFailure = failure
            }
        }
        var closedAfterPrefix = 0
        var preferred = plan.routes
        let reusable = cached.flatMap { entry in
            plan.mode == .account && entry.host.uuid == target.peer?.uuid && entry.host.nid == target.nid ? entry : nil
        }
        if let cached = reusable, cached.valid, !preferred.contains(where: { $0.exchange != nil || $0.owned != nil }),
           let index = preferred.prefix(while: { $0.kind == cached.route.kind }).firstIndex(of: cached.route) {
            let previous = preferred.remove(at: index)
            preferred.insert(previous, at: 0)
        }
        var candidates = preferred.makeIterator()
        var nextStage = plan.nextStage
        var attempted = 0
        var requiresProxy = requireProxy
        while true {
            try Task.checkCancellation()
            guard let route = candidates.next() else {
                guard let pendingStage = nextStage else { break }
                guard plan.mode == .account, let uuid = plan.target.uuid else { throw invalidRoute }
                let fallback = try await nextRoutes(pendingStage, uuid: uuid, nid: target.nid,
                                                    exchange: exchange && !requiresProxy, tool: tool?.intent)
                nextStage = fallback.nextStage
                candidates = fallback.routes.makeIterator()
                continue
            }
            let proxied = Self.requiresProxy(route)
            if route.exchange != nil && (!exchange || route.exchange?.session != session || requiresProxy || proxied) { continue }
            if route.kind == .publicDirect && (plan.mode != .account || !probePublicDirect || proxied) { continue }
            if requiresProxy, !proxied { continue }
            requiresProxy = proxied
            attempted += 1
            if let relay = route.relay, let expected = plan.target.uuid ?? trusted?.peer.uuid, relay.deviceID != expected {
                lastFailure = invalidRoute
                continue
            }
            if proxied { onMandatoryProxyAttempt?() }
            let leases: [AccountRouteLease]
            let decision = try tool?.select(route)
            try Task.checkCancellation()
            do { leases = try await openLeases(route, session: session, peerAssist: peerAssist, traffic: decision) }
            catch {
                noteFailure(error)
                continue
            }
            let publicDirectDeadline = route.kind == .publicDirect ? ContinuousClock.now.advanced(by: .seconds(4)) : nil
            for lease in leases {
                if let publicDirectDeadline, ContinuousClock.now >= publicDirectDeadline {
                    lease.close()
                    break
                }
                do {
                    if let cached = reusable, cached.route == route, cached.valid, route.kind != .publicDirect {
                        try Task.checkCancellation()
                        succeeded = true
                        return Resolved(lease: lease, cache: cached, reusedCredential: true,
                                        selectionReason: attempted > 1 ? .routeFallback : .accountCachedRoute)
                    }
                    guard let exchangeTarget else {
                        guard let trusted else { throw invalidRoute }
                        succeeded = true
                        return Resolved(lease: lease, cache: Cache(route: route, credential: trusted.credential, host: trusted.peer),
                                        reusedCredential: true, session: session, idSwitch: plan.idSwitch == true,
                                        selectionReason: attempted > 1 ? .routeFallback : .accountPlan)
                    }
                    let connectTimeout: Duration
                    if let publicDirectDeadline {
                        let remaining = ContinuousClock.now.duration(to: publicDirectDeadline)
                        connectTimeout = min(.milliseconds(1500), max(.milliseconds(200), remaining))
                    } else {
                        connectTimeout = route.usesDirectSocket && !proxied ? .milliseconds(1500) : .seconds(5)
                    }
                    let socket = try await readyConnection(host: lease.host, port: lease.port,
                        direct: route.usesDirectSocket, timeout: connectTimeout)
                    let outcome = try await AccountExchange.request(connection: socket, bridge: bridge, target: exchangeTarget,
                        publicDirectProbe: route.kind == .publicDirect,
                        unattendedPIN: plan.mode == .account ? unattendedPIN : nil,
                        onAwaitingHostResult: plan.mode == .account ? nil : onAwaitingHostResult)
                    switch outcome {
                    case .approved(let credential, let host):
                        let expectedScope: ConnectionCredentialScope = plan.mode == .account ? .full : .desktop
                        guard credential.scope == expectedScope, host.nid == target.nid,
                              plan.target.uuid.map({ $0 == host.uuid }) ?? true,
                              route.relay.map({ $0.deviceID == host.uuid }) ?? true else {
                            throw AccountKernelError(code: "handshake", message: "对方返回的账号凭据不适用于此设备")
                        }
                        try Task.checkCancellation()
                        succeeded = true
                        return Resolved(lease: lease, cache: Cache(route: route, credential: credential, host: host),
                                        reusedCredential: false, session: session, idSwitch: plan.idSwitch == true,
                                        selectionReason: attempted > 1 ? .routeFallback : .accountPlan)
                    case .rejected(let rejection):
                        throw AccountKernelError(code: rejection.reason,
                            message: plan.mode == .code ? AccountIDConnection.message(for: rejection)
                                : rejection.message ?? "对方拒绝了账号连接")
                    }
                } catch let failure as AccountExchangeFailure {
                    let relayFailure = lease.relay?.setupFailure
                    lease.close()
                    if route.kind == .publicDirect {
                        try Task.checkCancellation()
                        continue
                    }
                    if !failure.allowsAlternateRoute { throw failure }
                    noteFailure(relayFailure ?? failure)
                    if relayFailure == nil, failure.closedAfterPrefix { closedAfterPrefix += 1 }
                } catch let refusal as AccountKernelError where refusal.code != "no_route" {
                    lease.close()
                    if route.kind == .publicDirect && refusal.code == "handshake" {
                        try Task.checkCancellation()
                        continue
                    }
                    throw refusal
                } catch {
                    lease.close()
                    try Task.checkCancellation()
                    if route.kind == .publicDirect { continue }
                    noteFailure(error)
                }
            }
        }
        try Task.checkCancellation()
        if let proxyFailure, !proxyFailure.retryable { throw proxyFailure }
        if let quota = lastFailure as? AccountKernelError, quota.code == "quota_exceeded" { throw quota }
        if let proxyFailure {
            throw AccountKernelError(code: "no_route", message: proxyFailure.localizedDescription)
        }
        if closedAfterPrefix > 0, closedAfterPrefix == attempted {
            throw AccountKernelError(code: "unsupported", message: "对端版本不支持账号直连，请升级对端或改用配对码连接。")
        }
        throw AccountKernelError(code: "no_route", message: lastFailure?.localizedDescription
            ?? (requiresProxy ? "没有可用的必经代理线路" : "没有可达线路"))
    }

    /// Asks a same-account device that was reached through a relay or a line to dial this viewer's public
    /// endpoint. Any refusal or failure keeps the route that was already resolved.
    func dialBack(_ resolved: Resolved, target: AccountLaunchTarget, offering: ReverseDirectOffering) async -> Resolved? {
        let credential = resolved.cache.credential
        // A typed ID or saved record can also resolve to a device in this account's directory.
        guard let peer = target.peer, !peer.isSelf, resolved.session == nil,
              credential.scope == .full, !credential.persistent, resolved.cache.host.uuid == peer.uuid,
              resolved.cache.host.nid == target.nid, peer.nid == target.nid, peer.dialBack == true,
              resolved.lease.route.kind == .relay else { return nil }
        func stillAllowed() -> Bool {
            !Task.isCancelled && resolved.cache.valid && !OutboundProxyRouting.required(.direct) && offering.mayOffer(peer)
        }
        guard stillAllowed(), let link = try? await offering.hub.makeLink(publicDatagramPort: offering.localDatagramPort) else { return nil }
        var outcome: ReverseDirectOffering.Outcome = .failed
        defer {
            if outcome != .established { link.stop() }
            if stillAllowed() { offering.record(peer, outcome) }
        }
        do {
            let socket = try await readyConnection(host: resolved.lease.host, port: resolved.lease.port, direct: false, timeout: .seconds(3))
            guard stillAllowed() else { socket.cancel(); return nil }
            let offer = ReverseDirectOffer(link: link.id, key: link.key,
                                           endpoint: .init(host: offering.endpoint.ip, port: offering.endpoint.port),
                                           udp: link.offersDatagrams)
            let reply = try await withTaskCancellationHandler {
                try await ReverseDirect.request(offer, over: socket, credential: credential, timeout: 4)
            } onCancel: { socket.cancel() }
            guard reply.ok else {
                outcome = .refused(reply.reason.flatMap(ReverseDirectReply.Reason.init(rawValue:)))
                return nil
            }
            try await link.waitForControl(timeout: 2)
            guard stillAllowed() else { return nil }
        } catch ReverseDirectError.unsupported {
            // A reused credential the host no longer holds is closed the same way; only a fresh one tells.
            if !resolved.reusedCredential { outcome = .unsupported }
            return nil
        } catch { return nil }
        outcome = .established
        let lease = AccountRouteLease(host: "127.0.0.1", port: link.port,
                                      route: .reverseDirect(host: offering.endpoint.ip, port: offering.endpoint.port),
                                      bridge: bridge, reverse: link)
        resolved.lease.close()
        return Resolved(lease: lease, cache: resolved.cache, reusedCredential: resolved.reusedCredential,
                        session: resolved.session, selectionReason: resolved.selectionReason)
    }

    private func nextRoutes(_ stage: AccountRoutePlan.Stage, uuid: UUID, nid: Int,
                            exchange: Bool = false, tool: AccountTrafficIntent? = nil) async throws -> AccountRoutePlan {
        guard stage != .preferred, stage != .exchange || exchange else { throw invalidRoute }
        let plan = try await AccountIDConnection.routes(for: uuid, through: bridge, stage: stage, exchange: exchange, tool: tool)
        guard plan.mode == .account, plan.session == nil, plan.target.uuid == uuid, plan.target.nid == nid,
              plan.nextStage == nil ||
                (exchange && stage == .relay && plan.nextStage == .platform) ||
                (exchange && stage != .exchange && plan.nextStage == .exchange) else { throw invalidRoute }
        return plan
    }

    /// Acquires one image without claiming a desktop session or invoking its interactive authorization flow.
    func preview(_ target: AccountLaunchTarget) async throws -> CGImage {
        guard let device = target.peer, !device.isSelf else { throw invalidRoute }
        let publicDirect = !OutboundProxyRouting.required(.direct)
        let deadline = ContinuousClock.now.advanced(by: .seconds(6))
        let plan = try await AccountIDConnection.routes(for: device.uuid, through: bridge, stage: .preferred, publicDirect: publicDirect)
        guard plan.mode == .account, plan.session == nil, plan.target.uuid == device.uuid, plan.target.nid == device.nid else {
            throw invalidRoute
        }
        var routes = plan.routes.makeIterator()
        var nextStage = plan.nextStage
        var requiresProxy = false
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            guard let route = routes.next() else {
                guard let stage = nextStage else { break }
                let fallback = try await nextRoutes(stage, uuid: device.uuid, nid: device.nid)
                routes = fallback.routes.makeIterator()
                nextStage = fallback.nextStage
                continue
            }
            let proxied = Self.requiresProxy(route)
            if route.exchange != nil || requiresProxy && !proxied || route.kind == .publicDirect && !publicDirect { continue }
            requiresProxy = proxied
            if let relay = route.relay, relay.deviceID != device.uuid { throw invalidRoute }
            let leases: [AccountRouteLease]
            do { leases = try await openLeases(route) }
            catch { try Task.checkCancellation(); continue }
            for lease in leases {
                guard ContinuousClock.now < deadline else { lease.close(); break }
                defer { lease.close() }
                let socket: NWConnection
                do {
                    socket = try await readyConnection(host: lease.host, port: lease.port, direct: route.usesDirectSocket,
                        timeout: min(.milliseconds(1500), ContinuousClock.now.duration(to: deadline)))
                } catch { try Task.checkCancellation(); continue }
                do {
                    let jpeg = try await AccountExchange.requestPreview(connection: socket, bridge: bridge, device: device.uuid)
                    return try Self.decodePreview(jpeg)
                } catch let error as AccountExchangeFailure where error.allowsAlternateRoute {
                    continue
                }
            }
        }
        throw AccountKernelError(code: "no_route", message: "设备预览暂不可用")
    }

    nonisolated static let previewLongestEdge = 960

    nonisolated static func decodePreview(_ jpeg: Data) throws -> CGImage {
        guard jpeg.count <= AccountExchange.maximumPreviewBytes,
              let source = CGImageSourceCreateWithData(jpeg as CFData, nil), CGImageSourceGetType(source) == UTType.jpeg.identifier as CFString,
              CGImageSourceGetCount(source) == 1, CGImageSourceGetStatus(source) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...previewLongestEdge).contains(width), (1...previewLongestEdge).contains(height),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else {
            throw DeskError.invalid("设备预览图片无效")
        }
        return image
    }

    private func openLeases(_ route: AccountRoutePlan.Route, session: String? = nil,
                            peerAssist: RelayPeerAssistMode = .off, traffic: AccountTrafficGrant? = nil) async throws -> [AccountRouteLease] {
        guard route.kind == .publicDirect else {
            return [try await open(route, session: session, peerAssist: peerAssist, traffic: traffic)]
        }
        guard session == nil, let host = route.host,
              let endpoint = AccountPublicDirectEndpoint(ip: host, port: route.port) else { throw invalidRoute }
        let targets = await endpoint.resolvedTargets()
        guard !targets.isEmpty else { throw invalidRoute }
        return targets.map { AccountRouteLease(host: $0.host, port: $0.port, route: route, bridge: bridge) }
    }

    func open(_ route: AccountRoutePlan.Route, session: String? = nil,
              peerAssist: RelayPeerAssistMode = .off, traffic: AccountTrafficGrant? = nil) async throws -> AccountRouteLease {
        switch route.kind {
        case .lan:
            guard session == nil, let host = route.host, !host.isEmpty, route.port > 0 else { throw invalidRoute }
            return AccountRouteLease(host: host, port: route.port, route: route, bridge: bridge)
        case .publicDirect:
            guard session == nil, let host = route.host,
                  let target = await AccountPublicDirectEndpoint(ip: host, port: route.port)?.resolvedTargets().first else { throw invalidRoute }
            return AccountRouteLease(host: target.host, port: target.port, route: route, bridge: bridge)
        case .relay:
            if route.exchange != nil {
                let link = try await AccountExchangeRelay.open(route, session: session, through: bridge, traffic: traffic)
                return AccountRouteLease(host: "127.0.0.1", port: link.port, route: route, bridge: bridge, exchange: link)
            }
            let opened = try await AccountIDConnection.openRelay(route, session: session, through: bridge, peerAssist: peerAssist, traffic: traffic)
            return AccountRouteLease(host: "127.0.0.1", port: opened.port, route: route, bridge: bridge, relay: opened.bridge)
        }
    }

    static func requiresProxy(_ route: AccountRoutePlan.Route) -> Bool {
        switch route.kind {
        case .lan, .publicDirect: return OutboundProxyRouting.required(.direct)
        case .relay: return OutboundProxyRouting.required(.relay)
        }
    }

    static func label(_ lease: AccountRouteLease) -> String {
        lease.reverse == nil ? label(lease.route) : QuietDeskText.text("公网直连（回拨）")
    }

    /// Only label the selected media transport. A dial-back control connection can
    /// still be preparing video, recovering, or carrying video over a separate relay.
    static func dialBackMediaLabel(_ value: String) -> String {
        switch value {
        case "UDP 视频": return QuietDeskText.text("UDP 回拨")
        case "TCP 视频": return QuietDeskText.text("TCP 回拨")
        case "TCP 兼容模式": return QuietDeskText.text("TCP 回拨（兼容模式）")
        default: return value
        }
    }

    static func label(_ route: AccountRoutePlan.Route) -> String {
        switch route.kind {
        case .lan: return "局域网直连"
        case .publicDirect: return QuietDeskText.text("公网直连")
        case .relay: return route.owned != nil ? QuietDeskText.text("自有中继 · 免费") : route.exchange?.label ?? "平台中继"
        }
    }

    func report(target: AccountLaunchTarget, route: AccountRoutePlan.Route, startedAt: Date, success: Bool,
                traffic: SessionTrafficReport? = nil) {
        guard let peer = target.peer else { return }
        let end = Int64(Date().timeIntervalSince1970)
        let start = min(end, Int64(startedAt.timeIntervalSince1970))
        let report = Report(peer: peer.uuid.uuidString.lowercased(), route: route.kind.rawValue,
            startedAt: start, endedAt: end, result: success ? "ok" : "failed", reason: "", traffic: traffic)
        let bridge = bridge
        Task { let _: OK? = try? await bridge.call("account.session.report", params: report) }
    }

    private var invalidRoute: AccountKernelError {
        AccountKernelError(code: "no_route", message: "账号服务返回的线路不可用")
    }

    private func readyConnection(host: String, port: UInt16, direct: Bool, timeout: Duration) async throws -> NWConnection {
        let parameters = NWParameters.tcp
        let proxy = direct ? try OutboundProxyRouting.proxy(.direct) : nil
        let port = NWEndpoint.Port(rawValue: port)!
        let endpoint = try proxy?.endpoint(for: host, port: port, using: parameters)
            ?? .hostPort(host: NWEndpoint.Host(host), port: port)
        let socket = NWConnection(to: endpoint, using: parameters)
        do {
            let _: Void = try await withTaskCancellationHandler {
                try await CallbackOperation.run { finish in
                    socket.stateUpdateHandler = { state in
                        switch state {
                        case .ready: finish(.success(()))
                        case .failed(let error): finish(.failure(error))
                        case .waiting(let error):
                            if proxy != nil, !OutboundProxy.Failure(transportError: error).retryable {
                                finish(.failure(error))
                            }
                        case .cancelled: finish(.failure(CancellationError()))
                        default: break
                        }
                    }
                    socket.start(queue: DispatchQueue.global(qos: .userInitiated))
                    Task {
                        try? await Task.sleep(for: timeout)
                        finish(.failure(AccountKernelError(code: "no_route", message: "线路连接超时")))
                    }
                }
            } onCancel: { socket.cancel() }
            socket.stateUpdateHandler = nil
            return socket
        } catch {
            socket.cancel()
            try Task.checkCancellation()
            if proxy != nil {
                if let transport = error as? NWError { throw OutboundProxy.Failure(transportError: transport) }
                throw OutboundProxy.Failure.connection
            }
            throw error
        }
    }
}

@MainActor
final class ToolTrafficApproval: ToolTrafficConsent {
    let intent: AccountTrafficIntent
    private let bridge: any AccountKernelBridge
    private(set) var quote: AccountTrafficQuote?
    private(set) var routeLabel: String?

    init(_ purpose: AccountTrafficIntent.Purpose, bridge: any AccountKernelBridge) {
        self.bridge = bridge
        intent = .init(purpose, bytes: purpose == .files ? 0 : nil)
    }

    func select(_ route: AccountRoutePlan.Route) throws -> AccountTrafficGrant? {
        quote = nil
        routeLabel = AccountRouteRunner.label(route)
        if route.usesDirectSocket || route.owned != nil { return nil }
        guard let offer = route.traffic, offer.matches(intent, route: route) else {
            throw AccountKernelError(code: "traffic_denied", message: QuietDeskText.text("缺少有效的流量确认信息"))
        }
        guard Self.confirm(offer, bytes: nil, again: false),
              !offer.second || Self.confirm(offer, bytes: nil, again: true) else {
            throw AccountKernelError(code: "traffic_denied", message: QuietDeskText.text("已取消使用中继流量"))
        }
        quote = offer
        return try offer.approving(secondDecision: offer.second)
    }

    func confirmBatch(bytes: UInt64) async throws -> Bool {
        guard let quote else { return true }
        let current = try await quote.refreshed(through: bridge)
        try Task.checkCancellation()
        self.quote = current
        return Self.confirm(current, bytes: bytes, again: false)
            && (!current.needsSecondConfirmation(for: bytes) || Self.confirm(current, bytes: bytes, again: true))
    }

    private static func confirm(_ quote: AccountTrafficQuote, bytes: UInt64?, again: Bool) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = again ? .warning : .informational
        alert.messageText = QuietDeskText.text(again ? "确认大流量使用" : (quote.grant.purpose == .port ? "端口映射将使用中继" : "文件中心将使用中继"))
        alert.informativeText = quote.message(estimated: bytes, secondDecision: again)
        alert.addButton(withTitle: QuietDeskText.text("取消")).keyEquivalent = "\r"
        alert.addButton(withTitle: QuietDeskText.text(again ? "确认使用" : "继续")).keyEquivalent = ""
        return alert.runModal() == .alertSecondButtonReturn
    }
}
