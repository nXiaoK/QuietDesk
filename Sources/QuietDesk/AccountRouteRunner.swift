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
    var teamDevice: AccountTeamDevice?

    var address: String { teamDevice?.reference ?? "qd:\(nid)" }
    var name: String { teamDevice?.name ?? peer?.name ?? (try? AccountAddress(nid: nid).displayName) ?? address }
    var identity: RemoteSessionTargetIdentity {
        .init(recordID: peer?.uuid ?? recordID, address: address)
    }
    var videoPreferenceKey: String? {
        if let teamDevice {
            return AccountVideoPreferenceStore.organizationKey(
                serverURL: serverURL, accountID: accountID,
                organizationID: teamDevice.organizationId, machineID: teamDevice.machineId)
        }
        if let peer {
            return AccountVideoPreferenceStore.personalKey(
                serverURL: serverURL, accountID: accountID, deviceID: peer.uuid)
        }
        return nil
    }

    func matches(_ snapshot: AccountStateSnapshot?) -> Bool {
        if let teamDevice { return teamDevice.scope == AccountTeamScope(snapshot) }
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
    private var localPort: UInt16?
    let relay: RelayViewerBridge?

    init(host: String, port: UInt16, route: AccountRoutePlan.Route, bridge: any AccountKernelBridge, localPort: UInt16? = nil,
         relay: RelayViewerBridge? = nil) {
        self.host = host
        self.port = port
        self.route = route
        self.bridge = bridge
        self.localPort = localPort
        self.relay = relay
    }

    func close() {
        relay?.stop()
        guard let localPort else { return }
        self.localPort = nil
        let bridge = bridge
        Task { await AccountRouteRunner.close(localPort, through: bridge) }
    }

    var forwardPort: UInt16? { localPort }
}

@MainActor
struct AccountRouteRunner {
    struct Cache: Sendable {
        let route: AccountRoutePlan.Route
        let credential: AccountSessionCredential
        let host: AccountDeviceIdentity

        var valid: Bool { credential.exp > Int64(Date().timeIntervalSince1970) }
    }

    struct Resolved {
        let lease: AccountRouteLease
        let cache: Cache
        let reusedCredential: Bool
        var session: String? = nil
        let selectionReason: DiagnosticRoute.SelectionReason
    }

    private struct Open: Encodable { let line: String; let ip: String; let port: UInt16; let session: String? }
    private struct Opened: Decodable { let localPort: UInt16 }
    private struct Port: Encodable { let localPort: UInt16 }
    private struct OK: Decodable { let ok: Bool }
    private struct Path: Decodable { let path: String? }
    private struct Report: Encodable {
        let peer: String
        let role = "viewer"
        let mode = "account"
        let route: String
        let startedAt: Int64
        let endedAt: Int64
        let result: String
        let reason: String
    }

    let bridge: any AccountKernelBridge

    func connect(_ target: AccountLaunchTarget, cached: Cache?, secret: String? = nil, trusted: TrustedIDHost? = nil,
                 peerAssist: RelayPeerAssistMode = .off, requireProxy: Bool = false, allowPublicDirect: Bool = true,
                 onMandatoryProxyAttempt: (() -> Void)? = nil,
                 onAwaitingHostResult: (@Sendable () async -> Void)? = nil) async throws -> Resolved {
        var pin = ""
        var mandatoryProxy = requireProxy
        while true {
            do {
                return try await connect(target, cached: pin.isEmpty ? cached : nil, secret: secret, trusted: trusted,
                    peerAssist: peerAssist, requireProxy: mandatoryProxy, allowPublicDirect: allowPublicDirect,
                    onMandatoryProxyAttempt: {
                        mandatoryProxy = true
                        onMandatoryProxyAttempt?()
                    }, onAwaitingHostResult: onAwaitingHostResult, unattendedPIN: pin)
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
                         peerAssist: RelayPeerAssistMode, requireProxy: Bool, allowPublicDirect: Bool,
                         onMandatoryProxyAttempt: (() -> Void)?,
                         onAwaitingHostResult: (@Sendable () async -> Void)?, unattendedPIN: String) async throws -> Resolved {
        if target.teamDevice == nil && target.peer == nil && (secret?.isEmpty ?? true) && trusted == nil {
            throw AccountKernelError(code: "id_code_required", message: "请输入对方的验证码或固定密码。")
        }
        let plan: AccountRoutePlan
        let probePublicDirect = allowPublicDirect && !requireProxy && !OutboundProxyRouting.required(.direct)
        if let device = target.teamDevice {
            plan = try await device.routes(through: bridge)
            guard plan.mode == .organization else { throw invalidRoute }
        } else if let peer = target.peer, !target.discoversByID {
            plan = try await AccountIDConnection.routes(for: peer.uuid, through: bridge, stage: .preferred,
                                                        publicDirect: probePublicDirect)
        }
        else { plan = try await AccountIDConnection.routes(for: AccountAddress(nid: target.nid), through: bridge, staged: true,
                                                            publicDirect: probePublicDirect) }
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
        case .organization:
            guard let team = target.teamDevice, session == nil, let uuid = plan.target.uuid else { throw invalidRoute }
            exchangeTarget = team.exchangeTarget(audience: uuid)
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
        if let cached = reusable, cached.valid,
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
                let fallback = try await nextRoutes(pendingStage, uuid: uuid, nid: target.nid, requiresProxy: requiresProxy)
                nextStage = fallback.nextStage
                candidates = fallback.routes.makeIterator()
                continue
            }
            let proxied = Self.requiresProxy(route)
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
            do { leases = try await openLeases(route, session: session, peerAssist: peerAssist) }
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
                                        reusedCredential: true, session: session,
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
                        let expectedNID = plan.mode == .organization ? plan.target.nid : target.nid
                        guard credential.scope == expectedScope, host.nid == expectedNID,
                              plan.mode != .organization || !credential.persistent,
                              plan.target.uuid.map({ $0 == host.uuid }) ?? true,
                              route.relay.map({ $0.deviceID == host.uuid }) ?? true else {
                            throw AccountKernelError(code: "handshake", message: "对方返回的账号凭据不适用于此设备")
                        }
                        try Task.checkCancellation()
                        succeeded = true
                        return Resolved(lease: lease, cache: Cache(route: route, credential: credential, host: host),
                                        reusedCredential: false, session: session,
                                        selectionReason: attempted > 1 ? .routeFallback : .accountPlan)
                    case .rejected(let rejection):
                        throw AccountKernelError(code: rejection.reason,
                            message: plan.mode == .code ? AccountIDConnection.message(for: rejection)
                                : rejection.message ?? "对方拒绝了账号连接")
                    }
                } catch let failure as AccountExchangeFailure {
                    if plan.mode == .organization, !failure.sentPrefix, failure.underlyingError is AccountKernelError {
                        lease.close()
                        throw failure.underlyingError
                    }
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
        if plan.mode != .organization, closedAfterPrefix > 0, closedAfterPrefix == attempted {
            throw AccountKernelError(code: "unsupported", message: "对端版本不支持账号直连，请升级对端或改用配对码连接。")
        }
        throw AccountKernelError(code: "no_route", message: lastFailure?.localizedDescription
            ?? (requiresProxy ? "没有可用的必经代理线路" : "没有可达线路"))
    }

    private func nextRoutes(_ requested: AccountRoutePlan.Stage, uuid: UUID, nid: Int,
                            requiresProxy: Bool) async throws -> AccountRoutePlan {
        let stage = requiresProxy && requested == .lines ? .relay : requested
        guard stage != .preferred else { throw invalidRoute }
        let plan = try await AccountIDConnection.routes(for: uuid, through: bridge, stage: stage)
        guard plan.mode == .account, plan.session == nil, plan.target.uuid == uuid, plan.target.nid == nid,
              plan.nextStage == nil || (stage == .lines && plan.nextStage == .relay) else { throw invalidRoute }
        return plan
    }

    /// Acquires one image without claiming a desktop session or invoking its interactive authorization flow.
    func preview(_ target: AccountLaunchTarget) async throws -> CGImage {
        guard let device = target.peer, target.teamDevice == nil, !device.isSelf else { throw invalidRoute }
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
                let fallback = try await nextRoutes(stage, uuid: device.uuid, nid: device.nid, requiresProxy: requiresProxy)
                routes = fallback.routes.makeIterator()
                nextStage = fallback.nextStage
                continue
            }
            let proxied = Self.requiresProxy(route)
            if requiresProxy && !proxied || route.kind == .publicDirect && !publicDirect { continue }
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
                            peerAssist: RelayPeerAssistMode = .off) async throws -> [AccountRouteLease] {
        guard route.kind == .publicDirect else {
            return [try await open(route, session: session, peerAssist: peerAssist)]
        }
        guard session == nil, let host = route.host,
              let endpoint = AccountPublicDirectEndpoint(ip: host, port: route.port) else { throw invalidRoute }
        let targets = await endpoint.resolvedTargets()
        guard !targets.isEmpty else { throw invalidRoute }
        return targets.map { AccountRouteLease(host: $0.host, port: $0.port, route: route, bridge: bridge) }
    }

    func open(_ route: AccountRoutePlan.Route, session: String? = nil,
              peerAssist: RelayPeerAssistMode = .off) async throws -> AccountRouteLease {
        switch route.kind {
        case .lan:
            guard session == nil, let host = route.host, !host.isEmpty, route.port > 0 else { throw invalidRoute }
            return AccountRouteLease(host: host, port: route.port, route: route, bridge: bridge)
        case .publicDirect:
            guard session == nil, let host = route.host,
                  let target = await AccountPublicDirectEndpoint(ip: host, port: route.port)?.resolvedTargets().first else { throw invalidRoute }
            return AccountRouteLease(host: target.host, port: target.port, route: route, bridge: bridge)
        case .line:
            guard let id = route.line, let ip = route.ip, !id.isEmpty, !ip.isEmpty, route.port > 0 else { throw invalidRoute }
            let bridge = bridge
            let request = Open(line: id, ip: ip, port: route.port, session: session)
            // Await ownership even if the UI has canceled, so a late allocated bridge can be closed.
            let opening = Task.detached {
                try await bridge.call("account.line.open", params: request, as: Opened.self)
            }
            let opened = try await opening.value
            guard opened.localPort > 0 else { throw invalidRoute }
            if Task.isCancelled {
                await Self.close(opened.localPort, through: bridge)
                throw CancellationError()
            }
            return AccountRouteLease(host: "127.0.0.1", port: opened.localPort, route: route,
                                     bridge: bridge, localPort: opened.localPort)
        case .relay:
            let opened = try await AccountIDConnection.openRelay(route, session: session, through: bridge, peerAssist: peerAssist)
            return AccountRouteLease(host: "127.0.0.1", port: opened.port, route: route, bridge: bridge, relay: opened.bridge)
        }
    }

    func actualPath(for lease: AccountRouteLease) async -> String? {
        guard let localPort = lease.forwardPort else { return nil }
        let path: Path? = try? await bridge.call("account.line.path", params: Port(localPort: localPort))
        return path?.path
    }

    static func requiresProxy(_ route: AccountRoutePlan.Route) -> Bool {
        switch route.kind {
        case .lan, .publicDirect: return OutboundProxyRouting.required(.direct)
        case .relay: return OutboundProxyRouting.required(.relay)
        case .line: return false
        }
    }

    static func label(_ route: AccountRoutePlan.Route, path: String? = nil, lines: [AccountLineState] = []) -> String {
        if route.kind == .lan { return "局域网直连" }
        if route.kind == .publicDirect { return QuietDeskText.text("公网直连") }
        if route.kind == .relay { return "平台中继" }
        let name = lines.first(where: { $0.id == route.line })?.name
        let title = name ?? (AccountLinePresentation.isPlatformLineID(route.line) ? "公共网络" : "个人线路")
        if path == "p2p" { return title + " · P2P" }
        if path == "derp" { return title + " · DERP" }
        return title
    }

    func report(target: AccountLaunchTarget, route: AccountRoutePlan.Route, startedAt: Date, success: Bool) {
        guard let peer = target.peer else { return }
        let end = Int64(Date().timeIntervalSince1970)
        let start = min(end, Int64(startedAt.timeIntervalSince1970))
        let routeName = route.line.map { "line:\($0)" } ?? route.kind.rawValue
        let report = Report(peer: peer.uuid.uuidString.lowercased(), route: routeName,
            startedAt: start, endedAt: end, result: success ? "ok" : "failed", reason: "")
        let bridge = bridge
        Task { let _: OK? = try? await bridge.call("account.session.report", params: report) }
    }

    static func close(_ port: UInt16, through bridge: any AccountKernelBridge) async {
        let _: OK? = try? await bridge.call("account.line.close", params: Port(localPort: port))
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
