import Foundation
import Network
@testable import QuietDeskCore

private struct DialBackCheckFailure: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

private func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    guard try condition() else { throw DialBackCheckFailure(message) }
}

private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func read() -> Value { lock.withLock { value } }
    func update(_ body: (inout Value) -> Void) { lock.withLock { body(&value) } }
}

/// Plans one line route. `forward` stands in for the loopback port the kernel opens towards the host.
private actor DialBackBridge: AccountKernelBridge {
    enum Failure: Error { case unexpectedRequest }

    let peer: AccountPeerState
    let forward: UInt16
    private(set) var reports: [Data] = []
    private(set) var ended: [String] = []
    private(set) var operations: [String] = []

    init(peer: AccountPeerState, forward: UInt16) { self.peer = peer; self.forward = forward }

    static func line() -> [String: Any] { ["kind": "line", "line": "platform", "ip": "100.64.0.51", "port": 5908] }

    func request(_ json: Data) async throws -> Data {
        guard let request = try JSONSerialization.jsonObject(with: json) as? [String: Any],
              let id = request["id"], let operation = request["op"] as? String else { throw Failure.unexpectedRequest }
        operations.append(operation)
        let result: Any
        switch operation {
        case "account.routes":
            result = ["mode": "account", "routes": [Self.line()],
                      "target": ["uuid": peer.uuid.uuidString, "nid": peer.nid, "name": peer.name, "platform": peer.platform]]
        case "account.line.open": result = ["localPort": Int(forward)]
        case "account.line.close": result = ["ok": true]
        case "session.end":
            guard let params = request["params"] as? [String: Any],
                  let session = params["session"] as? String,
                  let outcome = params["result"] as? String else { throw Failure.unexpectedRequest }
            ended.append(session + "-" + outcome)
            result = ["ok": true]
        case "account.session.report":
            guard let params = request["params"] else { throw Failure.unexpectedRequest }
            reports.append(try JSONSerialization.data(withJSONObject: params))
            result = ["ok": true]
        default: throw Failure.unexpectedRequest
        }
        return try JSONSerialization.data(withJSONObject: ["id": id, "result": result])
    }
}

private func readyListener(_ parameters: NWParameters, accept: @escaping @Sendable (NWConnection) -> Void) async throws -> NWListener {
    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    let listener = try NWListener(using: parameters)
    listener.newConnectionHandler = accept
    let _: Void = try await CallbackOperation.run { finish in
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: finish(.success(()))
            case .failed(let error): finish(.failure(error))
            case .cancelled: finish(.failure(DialBackCheckFailure("A fixture listener was cancelled")))
            default: break
            }
        }
        listener.start(queue: DispatchQueue(label: "dial-back-check-listener"))
    }
    listener.stateUpdateHandler = nil
    return listener
}

private func eventually(_ message: String, seconds: Double = 3, _ condition: () async -> Bool) async throws {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(20))
    }
    throw DialBackCheckFailure(message)
}

/// Stands in for the host's desktop listener: answers offers and greets authenticated sessions.
private final class FixtureHost: @unchecked Sendable {
    enum Answer { case dial, refuse(ReverseDirectReply.Reason), silent, waitForDial(Locked<Bool>) }

    let hub = ReverseDirectHostHub(allowLoopback: true)
    let answer = Locked(Answer.dial)
    let offers = Locked<[ReverseDirectOffer]>([])
    let sessions = Locked<[NWEndpoint]>([])
    private let peers = Locked<[Peer]>([])
    private let port = Locked<UInt16>(0)
    private var listener: NWListener?
    var localPort: UInt16 { port.read() }

    func start(credential: AccountSessionCredential) async throws {
        let (hub, answer, offers, sessions, peers, port) = (hub, answer, offers, sessions, peers, port)
        let parameters = try ConnectionApproval.serverParameters(legacyKey: PairingKey.generate(), lookup: { id in
            id == credential.id ? credential.pairingKey : nil
        })
        listener = try await readyListener(parameters) { connection in
            let peer = Peer(connection: connection, handshakeTimeout: 6)
            peers.update { $0.append(peer) }
            peer.onClose = { [weak peer] _ in peers.update { $0.removeAll { $0 === peer } } }
            peer.onUnsecuredReady = { raw in
                Task {
                    guard let first = try? await TCPByteStream(raw).read(count: 1),
                          (try? await ReverseDirect.ingress(on: raw, firstByte: first[first.startIndex])) == .offer else { raw.cancel(); return }
                    if case .silent = answer.read() { raw.cancel(); return }
                    try? await ReverseDirect.serveOffer(on: raw, credentialKey: { $0 == credential.id ? credential.key : nil }) { offer, _ in
                        let reply = answer.read()
                        offers.update { $0.append(offer) }
                        switch reply {
                        case .dial: break
                        case .silent: return .refused(.invalid)
                        case .refuse(let reason): return .refused(reason)
                        case .waitForDial(let ready):
                            while !ready.read() { try? await Task.sleep(for: .milliseconds(10)) }
                        }
                        // The router in front of the viewer forwards its public port to the viewer's listener.
                        let forwarded = ReverseDirectOffer(link: offer.link, key: offer.key,
                                                           endpoint: .init(host: "127.0.0.1", port: offer.endpoint.port), udp: offer.udp)
                        return await hub.accept(forwarded, localPort: port.read())
                    }
                }
            }
            peer.onReady = { [weak peer] in
                sessions.update { $0.append(connection.endpoint) }
                if let hello = try? Wire.json(.hello, Hello(name: "dial-back fixture", width: 1440, height: 900, settings: .init(), canControl: true)) {
                    peer?.send(hello)
                }
            }
            peer.start()
        }
        port.update { $0 = listener?.port?.rawValue ?? 0 }
    }

    func stop() {
        listener?.cancel()
        for peer in peers.read() { peer.close() }
        hub.stopAll()
    }
}

@main
private struct AccountDialBackChecks {
    @MainActor
    static func main() async {
        do {
            try await run()
        } catch {
            print("FAIL account dial-back route: \(error.localizedDescription)")
            exit(1)
        }
    }

    @MainActor
    private static func run() async throws {
        let credential = try AccountSessionCredential(id: UUID(), key: PairingKey.generate().data, scope: .full,
                                                      exp: Int64(Date().timeIntervalSince1970) + 600, persistent: false)
        let host = FixtureHost()
        try await host.start(credential: credential)
        defer { host.stop() }

        // The viewer's published listener: dialled streams go to the hub, as the app's own listener routes them.
        let viewerHub = ReverseDirectViewerHub()
        let adopted = Locked(0)
        let pending = Locked<[Peer]>([])
        let published = try await readyListener(try ConnectionApproval.serverParameters(legacyKey: PairingKey.generate(), lookup: { _ in nil })) { connection in
            let peer = Peer(connection: connection, handshakeTimeout: 6)
            pending.update { $0.append(peer) }
            peer.onClose = { [weak peer] _ in pending.update { $0.removeAll { $0 === peer } } }
            peer.onUnsecuredReady = { raw in
                Task {
                    guard let first = try? await TCPByteStream(raw).read(count: 1),
                          (try? await ReverseDirect.ingress(on: raw, firstByte: first[first.startIndex])) == .link else { raw.cancel(); return }
                    await viewerHub.adopt(raw) { adopted.update { $0 += 1 } }
                    raw.cancel()
                }
            }
            peer.start()
        }
        defer { published.cancel() }
        let publicPort = published.port!.rawValue
        guard let endpoint = AccountPublicDirectEndpoint(ip: "93.184.216.34", port: publicPort) else {
            throw DialBackCheckFailure("The fixture endpoint is not a public address")
        }

        func peer(dialBack: Bool?) -> AccountPeerState {
            AccountPeerState(uuid: UUID(), nid: 123456789, name: "Fixture", platform: "macos", appVersion: "9.9.9",
                             online: true, status: .connectable, dialBack: dialBack)
        }
        func target(_ peer: AccountPeerState) -> AccountLaunchTarget {
            AccountLaunchTarget(peer: peer, nid: peer.nid, accountID: UUID(), installationID: UUID(), serverURL: "", recordID: nil, savesRecord: false)
        }
        let line = try JSONDecoder().decode(AccountRoutePlan.Route.self, from: JSONSerialization.data(withJSONObject: DialBackBridge.line()))
        func cache(_ peer: AccountPeerState) -> AccountRouteRunner.Cache {
            .init(route: line, credential: credential, host: .init(uuid: peer.uuid, nid: peer.nid, name: peer.name, platform: peer.platform))
        }
        var outcomes: [AccountRouteRunner.ReverseDirectOffering.Outcome] = []
        var mayOffer = true
        let offering = AccountRouteRunner.ReverseDirectOffering(endpoint: endpoint, localDatagramPort: publicPort, hub: viewerHub,
            mayOffer: { _ in mayOffer }, record: { _, outcome in outcomes.append(outcome) })

        // 1. A capable device reached over a line dials back; the session then runs over the link.
        let capable = peer(dialBack: true)
        let bridge = DialBackBridge(peer: capable, forward: host.localPort)
        let runner = AccountRouteRunner(bridge: bridge)
        var bytes = DiagnosticTrafficBreakdown()
        bytes.directTCP.add(sent: 3, received: 4)
        bytes.relayUDP.add(sent: 10, received: 20)
        runner.report(target: target(capable), route: line, startedAt: Date(), success: true,
                      traffic: SessionTrafficReport(bytes))
        try await eventually("Missing viewer traffic report") { await bridge.reports.count == 1 }
        runner.report(target: target(capable), route: line, startedAt: Date(), success: false)
        try await eventually("Missing legacy viewer report") { await bridge.reports.count == 2 }
        let reports = try await bridge.reports.compactMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        try require(reports.count == 2 && reports[0]["traffic"] as? [String: Int] ==
                    ["sent": 13, "received": 24, "directSent": 3, "directReceived": 4] && reports[1]["traffic"] == nil,
                    "Viewer audit traffic was malformed or nil was encoded")
        print("PASS viewer session reports include optional directional traffic")

        let resolved = try await runner.connect(target(capable), cached: cache(capable), reverseDirect: offering)
        guard let link = resolved.lease.reverse else { throw DialBackCheckFailure("A capable device was not asked to dial back") }
        try require(resolved.lease.host == "127.0.0.1" && resolved.lease.port == link.port && resolved.lease.port != host.localPort &&
                    resolved.lease.route.kind == .publicDirect && resolved.lease.route.host == "93.184.216.34" &&
                    resolved.lease.route.port == publicPort && resolved.lease.relay == nil && resolved.lease.forwardPort == nil,
                    "The dial-back lease does not end at the link's loopback port")
        try require(resolved.cache.route == line && resolved.cache.credential == credential && resolved.reusedCredential,
                    "Dial-back replaced the cached route a reconnect resolves first")
        try require(outcomes == [.established] && host.offers.read().count == 1 && host.offers.read()[0].endpoint == .init(host: "93.184.216.34", port: publicPort)
                    && host.offers.read()[0].link == link.id && adopted.read() == 1, "The offer did not carry the published endpoint and this link")
        try require(AccountRouteRunner.label(resolved.lease) == QuietDeskText.text("公网直连（回拨）") &&
                    AccountRouteRunner.label(resolved.lease.route) == QuietDeskText.text("公网直连"), "The dial-back route has no label of its own")
        try require(AccountRouteRunner.dialBackMediaLabel("UDP 视频") == QuietDeskText.text("UDP 回拨") &&
                    AccountRouteRunner.dialBackMediaLabel("TCP 视频") == QuietDeskText.text("TCP 回拨") &&
                    AccountRouteRunner.dialBackMediaLabel("TCP 兼容模式") == QuietDeskText.text("TCP 回拨（兼容模式）") &&
                    AccountRouteRunner.dialBackMediaLabel("正在准备视频") == "正在准备视频" &&
                    AccountRouteRunner.dialBackMediaLabel("中继 UDP 视频") == "中继 UDP 视频",
                    "Dial-back media labels lost the selected path or masked a separate relay")
        let tcp = SessionMediaRoute(path: .committed(.tcp, relayedUDP: false), relayed: true, dialBack: false)
        let assisted = SessionMediaRoute(path: .committed(.udp, relayedUDP: true), relayed: true, dialBack: false)
        let dialing = SessionMediaRoute(path: .committed(.udp, relayedUDP: false), relayed: false, dialBack: true)
        let lineTCP = SessionMediaRoute(path: .committed(.tcp, relayedUDP: false), relayed: false, dialBack: false, line: "VPN")
        try require(tcp.label(peer: .direct(.host)) == "中继 TCP 视频" &&
                    assisted.label(peer: .direct(.srflx)) == "P2P UDP 视频" &&
                    assisted.label(peer: .relay) == "中继 UDP 视频" &&
                    dialing.label(peer: .relay) == QuietDeskText.text("UDP 回拨") &&
                    lineTCP.label(peer: .relay) == "VPN TCP 视频", "Peer assist masked the committed video transport")
        try await eventually("The line the offer travelled over was not released") { await bridge.operations.contains("account.line.close") }

        let greeted = Locked("")
        let session = Peer(connection: NWConnection(host: NWEndpoint.Host(resolved.lease.host), port: NWEndpoint.Port(rawValue: resolved.lease.port)!,
                                                    using: SecureTransport.parameters(key: resolved.cache.credential.pairingKey, responsiveAcknowledgements: true)),
                           handshakeTimeout: 6)
        session.onMessage = { message in
            if message.kind == .hello, let hello = try? Wire.readJSON(Hello.self, message.payload) { greeted.update { $0 = hello.name } }
        }
        session.start()
        try await eventually("The desktop session did not come up over the dial-back lease", seconds: 8) { greeted.read() == "dial-back fixture" }
        try require(host.sessions.read().count == 1 && host.sessions.read().allSatisfy { host.hub.ownsLocalEndpoint($0) } && adopted.read() == 2,
                    "The session did not reach the host through the link")
        if link.offersDatagrams {
            try await eventually("The host's datagrams never reached the published UDP port") { link.datagramsAvailable }
        } else {
            print("NOTE the UDP twin of the fixture's published port is taken; the datagram binding was not exercised")
        }
        session.close()
        resolved.lease.close()
        try await eventually("Closing the lease left the link alive") { viewerHub.linkCount == 0 && host.hub.linkCount == 0 }
        print("PASS a capable device dials back and the session runs over the link")

        // 2. A device that does not advertise the capability is never asked.
        let legacy = peer(dialBack: nil)
        let legacyBridge = DialBackBridge(peer: legacy, forward: host.localPort)
        let plain = try await AccountRouteRunner(bridge: legacyBridge).connect(target(legacy), cached: cache(legacy), reverseDirect: offering)
        try require(plain.lease.reverse == nil && plain.lease.route == line && plain.lease.port == host.localPort && plain.lease.forwardPort == host.localPort &&
                    host.offers.read().count == 1 && outcomes.count == 1 && viewerHub.linkCount == 0, "A device without the capability was offered a dial-back")
        let operations = await legacyBridge.operations
        try require(!operations.contains("account.line.close"), "The plain route was released although no dial-back replaced it")
        plain.lease.close()
        print("PASS a device without the capability keeps its planned route untouched")

        // 3. Refusals and silence keep the resolved route, stop the link and are told apart.
        func attempt(_ answer: FixtureHost.Answer, reused: Bool, session: String? = nil, peer: AccountPeerState? = nil) async throws -> AccountRouteRunner.Resolved? {
            host.answer.update { $0 = answer }
            let peer = peer ?? capable
            let lease = AccountRouteLease(host: "127.0.0.1", port: host.localPort, route: line, bridge: bridge)
            let resolved = AccountRouteRunner.Resolved(lease: lease, cache: cache(peer), reusedCredential: reused, session: session,
                                                      selectionReason: .accountPlan)
            let upgraded = await runner.dialBack(resolved, target: target(peer), offering: offering)
            try await eventually("A failed dial-back left its link registered") { viewerHub.linkCount == (upgraded == nil ? 0 : 1) }
            return upgraded
        }
        var kept = try await attempt(.refuse(.disabled), reused: false) == nil
        try require(kept && outcomes.last == .refused(.disabled), "A refusal was not kept as the host gave it")
        kept = try await attempt(.refuse(.unreachable), reused: true) == nil
        try require(kept && outcomes.last == .refused(.unreachable), "An unreachable endpoint was not reported")
        kept = try await attempt(.silent, reused: false) == nil
        try require(kept && outcomes.last == .unsupported, "A host that closed the request was not read as unsupported")
        kept = try await attempt(.silent, reused: true) == nil
        try require(kept && outcomes.last == .failed, "A dropped reused credential was read as a missing feature")
        let before = (outcomes.count, host.offers.read().count)
        mayOffer = false
        kept = try await attempt(.dial, reused: false) == nil
        try require(kept, "A resting device was offered again")
        mayOffer = true
        kept = try await attempt(.dial, reused: false, session: "id-session") == nil
        try require(kept, "An ID session was offered a dial-back")
        kept = try await attempt(.dial, reused: false, peer: peer(dialBack: false)) == nil
        try require(kept, "A device that withdrew the capability was offered")
        OutboundProxyRouting.configure { scope in
            if scope == .direct { throw OutboundProxy.Failure.configuration }
            return nil
        }
        kept = try await attempt(.dial, reused: false) == nil
        OutboundProxyRouting.configure { _ in nil }
        try require(kept, "A mandatory direct proxy did not stop the dial-back offer")
        try require(before.0 == outcomes.count && before.1 == host.offers.read().count, "A gated attempt still reached the host or recorded an outcome")

        // A connection the user gave up neither keeps its link nor counts against the device.
        host.answer.update { $0 = .dial }
        let abandoned = Task { @MainActor in
            await runner.dialBack(.init(lease: AccountRouteLease(host: "127.0.0.1", port: host.localPort, route: line, bridge: bridge),
                                        cache: cache(capable), reusedCredential: false, selectionReason: .accountPlan),
                                  target: target(capable), offering: offering)
        }
        abandoned.cancel()
        let late = await abandoned.value
        try await eventually("A cancelled dial-back kept its link") { viewerHub.linkCount == 0 && host.hub.linkCount == 0 }
        try require(late == nil && outcomes.count == before.0, "A cancelled dial-back was returned or counted against the device")
        // Withdrawing publication while the host is answering must preserve the original route.
        let proceed = Locked(false)
        defer { proceed.update { $0 = true } }
        host.answer.update { $0 = .waitForDial(proceed) }
        let pendingOffer = Task { @MainActor in
            try await runner.connect(target(capable), cached: cache(capable), reverseDirect: offering)
        }
        try await eventually("The pending offer never reached the host") { host.offers.read().count > before.1 }
        mayOffer = false
        proceed.update { $0 = true }
        let fallback = try await pendingOffer.value
        try require(fallback.lease.reverse == nil && fallback.lease.forwardPort == host.localPort && outcomes.count == before.0,
                    "An offer outlived its published endpoint or affected the next attempt")
        fallback.lease.close()
        try await eventually("The withdrawn offer left a link behind") { viewerHub.linkCount == 0 && host.hub.linkCount == 0 }
        mayOffer = true
        guard let again = try await attempt(.dial, reused: false), again.lease.reverse != nil, outcomes.last == .established else {
            throw DialBackCheckFailure("A later attempt did not dial back after refusals")
        }
        again.lease.close()
        try await eventually("Closing the second lease left the link alive") { viewerHub.linkCount == 0 && host.hub.linkCount == 0 }
        print("PASS refusals, silence, gating and cancellation keep the resolved route and leave no link behind")

        // A user's own device can be opened from a numeric ID and from a saved qd: record.
        let tcpOnly = AccountRouteRunner.ReverseDirectOffering(endpoint: endpoint, localDatagramPort: nil, hub: viewerHub,
                                                               mayOffer: offering.mayOffer, record: offering.record)
        for record in [nil, UUID()] {
            let destination = AccountLaunchTarget(peer: capable, nid: capable.nid, accountID: UUID(), installationID: UUID(),
                                                  serverURL: "", recordID: record, savesRecord: true, discoversByID: true)
            let byID = try await runner.connect(destination, cached: cache(capable), reverseDirect: tcpOnly)
            try require(byID.lease.reverse != nil && byID.cache.route == line && byID.session == nil,
                        "A same-account ID was treated as a cross-account session")
            try require(byID.lease.reverse?.offersDatagrams == false && host.offers.read().last?.udp == false,
                        "A TCP-only session requested a UDP binding")
            byID.lease.close()
            try await eventually("A saved or typed ID left a link behind") { viewerHub.linkCount == 0 && host.hub.linkCount == 0 }
        }
        print("PASS same-account typed IDs and saved records both dial back")

        for flags in 0..<64 {
            let connected = flags & 1 != 0, hello = flags & 2 != 0, reused = flags & 4 != 0
            let cross = flags & 8 != 0, reverse = flags & 16 != 0, direct = flags & 32 != 0
            for duration: Double? in [nil, 0, 59.999, 60, 120] {
                let loss = AccountViewerAttempt.Disconnect(connected: connected, helloReceived: hello, reused: reused,
                    crossAccount: cross, reverse: reverse, publicDirect: direct, elapsed: duration)
                let early = !connected && !hello
                try require(loss.beforeHello == early && loss.crossAccount == cross && loss.rejectedCache == (early && reused),
                            "Account recovery credential classification")
                try require(loss.failedDialBack == (early && reverse) && loss.failedPublicDirect == (early && direct),
                            "Account recovery route classification")
                try require(loss.restDialBack == (reverse && (!connected || duration.map { $0 < 60 } != false)),
                            "Dial-back rest window")
            }
        }
        print("PASS 320 account disconnect combinations share route and dial-back recovery decisions")

        let settlement = DialBackBridge(peer: capable, forward: host.localPort)
        let viewer = AccountViewerAttempt(target(capable), secret: "once", bridge: settlement)
        try require(viewer.takeSecret() == "once" && viewer.takeSecret() == nil, "Reused login secret")
        func route(_ session: String?, address: String = "127.0.0.1") -> AccountRouteRunner.Resolved {
            let lease = AccountRouteLease(host: address, port: host.localPort, route: line,
                                          bridge: settlement, localPort: host.localPort)
            return .init(lease: lease, cache: cache(capable), reusedCredential: false,
                         session: session, selectionReason: .accountPlan)
        }
        let invalid = route("invalid", address: "")
        do {
            _ = try viewer.trafficEndpoint(for: invalid)
            throw DialBackCheckFailure("Invalid route became active")
        } catch is DeskError {}
        try require(invalid.lease.forwardPort == nil, "Invalid route retained a forward")
        viewer.discard(route("stale"))
        let valid = route("current")
        viewer.adopt(valid, snapshot: nil, baseline: nil)
        try require(viewer.lease === valid.lease && viewer.serviceSession == "current", "Lost valid lease")
        viewer.finish(connected: true, current: nil)
        viewer.finish(connected: false, current: nil)
        try require(viewer.lease == nil && viewer.serviceSession == nil && viewer.cache != nil,
                    "Attempt did not preserve its retry credential")
        viewer.adopt(route(nil), snapshot: nil, baseline: nil)
        viewer.finish(connected: false, current: nil)
        try await eventually("Not all viewer leases were settled") {
            let ops = await settlement.operations
            return ops.filter { $0 == "account.line.close" }.count == 4 &&
                ops.filter { $0 == "account.session.report" }.count == 1 && ops.filter { $0 == "session.end" }.count == 3
        }
        let ended = await settlement.ended.sorted()
        try require(ended == ["current-ok", "invalid-failed", "stale-failed"], "Unexpected session results")
        print("PASS rejected, invalid and active routes close their leases and settle sessions once")
    }
}
