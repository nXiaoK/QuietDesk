import CryptoKit
import Foundation
import Network
import Security
@testable import QuietDeskCore

private struct CheckFailure: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

private func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !condition() { throw CheckFailure(message) }
}

private final class Pending<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, any Error>?

    init(_ continuation: CheckedContinuation<Value, any Error>) { self.continuation = continuation }

    func complete(_ result: Result<Value, any Error>) {
        let pending = lock.withLock {
            defer { continuation = nil }
            return continuation
        }
        pending?.resume(with: result)
    }
}

private struct Loopback {
    let listener: NWListener
    let connections: AsyncStream<NWConnection>
    let port: NWEndpoint.Port

    static func open(parameters: NWParameters = .tcp) async throws -> Loopback {
        let listener = try NWListener(using: parameters, on: .any)
        let (connections, incoming) = AsyncStream.makeStream(of: NWConnection.self)
        listener.newConnectionHandler = { incoming.yield($0) }
        let port = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<NWEndpoint.Port, any Error>) in
            let pending = Pending(continuation)
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if let port = listener.port { pending.complete(.success(port)) }
                case .failed(let error):
                    pending.complete(.failure(error))
                    incoming.finish()
                case .cancelled:
                    incoming.finish()
                default: break
                }
            }
            listener.start(queue: DispatchQueue(label: "account-check.listener"))
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
                pending.complete(.failure(CheckFailure("Listener didn't start")))
            }
        }
        return Loopback(listener: listener, connections: connections, port: port)
    }

    func next() async throws -> NWConnection {
        var iterator = connections.makeAsyncIterator()
        guard let connection = await iterator.next() else { throw CheckFailure("Listener stopped before a connection arrived") }
        try await Self.start(connection)
        return connection
    }

    func connect(parameters: NWParameters = .tcp) async throws -> NWConnection {
        let connection = NWConnection(host: "127.0.0.1", port: port, using: parameters)
        try await Self.start(connection)
        return connection
    }

    private static func start(_ connection: NWConnection) async throws {
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let pending = Pending(continuation)
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready: pending.complete(.success(()))
                    case .failed(let error): pending.complete(.failure(error))
                    default: break
                    }
                }
                connection.start(queue: DispatchQueue(label: "account-check.connection"))
                DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
                    pending.complete(.failure(CheckFailure("Connection didn't become ready")))
                }
            }
        } catch {
            connection.cancel()
            throw error
        }
    }
}

private enum Frames {
    static let v1 = Data(repeating: 0xa1, count: 8192)
    static let h1 = Data([0xb1])
    static let v2 = Data([0xa2, 0xab])
    static let h2 = Data([0xb2, 0xba, 0xbb])

    static func receive(_ wire: TCPByteStream, _ expected: Data, withPrefix: Bool = false) async throws {
        let frame = try AccountExchange.frame(expected)
        let expected = withPrefix ? AccountExchange.prefix + frame : frame
        let received = try await wire.read(count: expected.count)
        try require(received == expected, "Wrong prefix, frame length or payload")
    }
}

private let hostUUID = UUID()
private let viewerUUID = UUID()

private actor ScriptedBridge: AccountKernelBridge {
    struct Step: Sendable {
        let op: String
        var recv: Data? = nil
        var result: Data
        var error = false
        var allow: Bool? = nil
        var codeMode = false
    }

    private var steps: [Step]
    private var cancelled = false
    private var awaitingCount = 0

    init(_ steps: [Step]) { self.steps = steps }

    var completed: Bool { steps.isEmpty }
    var didCancel: Bool { cancelled }
    var waiting: Int { awaitingCount }
    func markWaiting() { awaitingCount += 1 }

    func request(_ json: Data) async throws -> Data {
        guard let request = try JSONSerialization.jsonObject(with: json) as? [String: Any],
              let id = request["id"] as? NSNumber, id.uint64Value > 0,
              let op = request["op"] as? String, let params = request["params"] as? [String: Any]
        else { throw CheckFailure("Invalid request envelope") }
        if op == "qdax.cancel" {
            try require(params["session"] as? String == "fixture", "Cancel lost the session ID")
            cancelled = true
            return try JSONSerialization.data(withJSONObject: ["id": id, "result": [:]])
        }
        guard !steps.isEmpty else { throw CheckFailure("Unexpected operation \(op)") }
        let step = steps.removeFirst()
        try require(op == step.op, "Wrong kernel operation \(op), expected \(step.op)")
        if op == "relay.ownedHostTicket" || op == "relay.ownedHostStatus" {
            let ref = params["ref"] as? [String: Any]
            try require(ref?["node"] as? String == "rprivate" && ref?["generation"] as? Int == 2 &&
                        params["relayEpoch"] as? Int == 7 && params["accessKey"] == nil,
                        "Private registration lost its binding")
            try require(op == "relay.ownedHostTicket" ? params["online"] == nil : params["online"] as? Bool == true,
                        "Wrong private registration state")
        }
        if op == "qdax.viewer.start" {
            if step.codeMode {
                try require(params["mode"] as? String == "code" && params["uuid"] == nil &&
                            params["nid"] as? Int == 987654321 && params["secret"] as? String == "synthetic" &&
                            params["session"] as? String == "s_fixture",
                            "Code start lost the offer binding")
            } else {
                try require(params["mode"] as? String == "account" && params["uuid"] as? String == hostUUID.uuidString.lowercased(),
                            "Viewer start used the wrong target or mode")
            }
        }
        if op == "session.flushEnd" {
            try require(params["session"] as? String == "s_fixture", "H2 completion used the wrong account session")
        }
        if let recv = step.recv {
            try require(params["session"] as? String == "fixture" && params["recv"] as? String == recv.base64EncodedString(),
                        "Kernel received wrong session or altered payload")
        }
        if let allow = step.allow {
            try require(params["allow"] as? Bool == allow && (params["cred"] != nil) == allow,
                        "Host finish used the wrong authorization or credential")
        }
        return try JSONSerialization.data(withJSONObject: ["id": id, step.error ? "error" : "result":
                                                            JSONSerialization.jsonObject(with: step.result)])
    }
}

private func reply(_ fields: [String: Any]) throws -> Data {
    try JSONSerialization.data(withJSONObject: fields)
}

@main
private struct AccountExchangeChecks {
    private static func checkOwnedRelay() async throws {
        let features = try JSONDecoder().decode(AccountServerFeatures.self, from: reply([
            "platformRelay": false, "idConnect": false, "ownedRelay": true]))
        try require(features.supportsPersonalRoutes && features.exchangeRelay == nil, "Private route incorrectly gated")
        let ref = try JSONDecoder().decode(AccountOwnedRelayRef.self, from: reply([
            "node": "rprivate", "config": "rc_AAAAAAAAAAAAAAAAAAAAAA", "generation": 2, "boot": "AAAAAAAAAAAAAAAAAAAAAA"]))
        let fields: [String: Any] = ["node": ref.node, "endpoint": "tls://relay.example.test:7443",
            "certSHA256": String(repeating: "ab", count: 32), "deviceID": hostUUID.uuidString,
            "ownerKey": Data(repeating: 6, count: 32).base64EncodedString()]
        let bridge = try ScriptedBridge([.init(op: "relay.ownedHostTicket", result: reply(fields)),
                                         .init(op: "relay.ownedHostStatus", result: reply(["ok": true]))])
        let ticket = try await AccountIDConnection.ownedHostTicket(ref, epoch: 7, through: bridge)
        try require(ticket.route.deviceID == hostUUID, "Private relay registered another installation")
        try await AccountIDConnection.ownedHostStatus(ref, epoch: 7, online: true, through: bridge)
        let complete = await bridge.completed
        try require(complete, "Missing registration report")
        print("PASS Private account relay without platform or exchange")
    }

    static func main() async throws {
        try await checkOwnedRelay()
        try require(AccountExchange.prefix == Data([0x51, 0x44, 0x50, 0x58, 0x01]), "Wrong QDPX version or prefix")
        try require(try AccountExchange.frame(Frames.v1).prefix(2) == Data([0x20, 0x00]), "Length 8192 did not encode big endian")
        try requireRejected { _ = try AccountExchange.frame(Data()) }
        try requireRejected { _ = try AccountExchange.frame(Data(count: 8193)) }
        for length: UInt16 in [0, 8193] { try await checkInvalidLength(length) }
        print("PASS QDPX and frame boundaries")

        typealias Draft = AccountPublicDirectEndpoint.Draft
        try require(Draft(ip: "", port: "") == .missingIP, "Missing address did not produce a useful hint")
        for invalid in ["192.168.1.1", "localhost", "nas.local", "example.com:5908"] {
            try require(Draft(ip: invalid, port: "5908") == .invalidIP, "Non-public address or invalid domain was accepted: \(invalid)")
        }
        try require(Draft(ip: "8.8.8.8", port: " ") == .missingPort &&
                    Draft(ip: "example.com", port: " ") == .missingPort, "Missing port did not produce a useful hint")
        for invalid in ["0", "65536", "5.5", "+5908"] {
            try require(Draft(ip: "8.8.8.8", port: invalid) == .invalidPort, "Invalid port was accepted")
        }
        for (address, expected) in [("8.8.8.8", "8.8.8.8"), ("2606:4700:4700::1111", "2606:4700:4700::1111"), ("Example.COM", "example.com")] {
            let endpoint = AccountPublicDirectEndpoint(ip: expected, port: 5908)!
            try require(endpoint.ip == expected && Draft(ip: " \(address) ", port: " 5908 ") == .valid(endpoint),
                        "Public address or domain draft did not validate")
        }
        try require(AccountPublicDirectEndpoint(ip: "198.18.0.42", port: 5908) == nil,
                    "Literal Fake-IP address must stay rejected")
        let interleaved = AccountPublicDirectEndpoint.selectResolvedTargets(
            from: ["240e:3b7:1::1", "240e:3b7:1::1", "192.168.1.5", "93.184.216.34", "198.18.0.42", "240e:3b7:1::2", "1.1.1.1", "8.8.8.8"],
            port: 15908, allowFakeIP: true)
        try require(interleaved == [
            .init(host: "93.184.216.34", port: 15908),
            .init(host: "240e:3b7:1::1", port: 15908),
            .init(host: "1.1.1.1", port: 15908),
            .init(host: "240e:3b7:1::2", port: 15908),
        ], "Dual-stack resolution did not deduplicate, interleave IPv4/IPv6, cap to 4, and prefer genuine public IPs: \(interleaved)")
        let nat64 = AccountPublicDirectEndpoint.selectResolvedTargets(
            from: ["64:ff9b::127.0.0.1", "64:ff9b::192.168.1.1", "64:ff9b::100.64.0.1", "64:ff9b::93.184.216.34"],
            port: 15908, allowFakeIP: true)
        try require(nat64.count == 1 && nat64[0].host.hasPrefix("64:ff9b::") && !nat64[0].isFakeIP,
                    "NAT64 selection did not accept public embedded IPv4 while rejecting private embedded IPv4: \(nat64)")
        let fakeFallback = AccountPublicDirectEndpoint.selectResolvedTargets(
            from: ["fc00::1", "192.168.1.2", "198.18.0.42", "198.18.0.42"],
            port: 15908, allowFakeIP: true)
        try require(fakeFallback == [.init(host: "198.18.0.42", port: 15908, isFakeIP: true)],
                    "Fake-IP fallback did not accept 198.18.0.0/15 for resolved domains: \(fakeFallback)")
        let fakeRefused = AccountPublicDirectEndpoint.selectResolvedTargets(
            from: ["198.18.0.42", "127.0.0.1", "10.0.0.1", "100.64.0.1", "fe80::1"],
            port: 15908, allowFakeIP: false)
        try require(fakeRefused.isEmpty, "Private or Fake-IP targets were accepted when Fake-IP fallback is disabled")
        let privateOnly = AccountPublicDirectEndpoint.selectResolvedTargets(
            from: ["127.0.0.1", "10.0.0.1", "172.16.0.1", "192.168.1.1", "100.64.0.1", "169.254.1.1", "::1", "fe80::1", "fc00::1", "2001:db8::1"],
            port: 15908, allowFakeIP: true)
        try require(privateOnly.isEmpty, "Private or reserved addresses were accepted during domain resolution: \(privateOnly)")
        print("PASS Public IPv4/IPv6, dual-stack, NAT64, Fake-IP fallback and domain publication validation")

        try await checkExchange(allow: true)
        try await checkExchange(allow: false)
        try await checkExchange(allow: false, rejectedByKernel: true)
        try await checkExchange(allow: false, confirmationTimeout: true)
        print("PASS four-frame exchange, explicit host approval and denial, kernel denial and confirmation timeout")

        try checkIDRoutePlans()
        try await checkExchange(allow: true, code: true)
        try await checkExchange(allow: false, rejectedByKernel: true, code: true)
        try await checkExchange(allow: false, code: true, rejectedOnFinish: true)
        print("PASS native ID plan compatibility, persistent desktop credentials, confirmation stage and encrypted rejection completion")

        try await checkViewerFailure(stage: .beforeHostReply, stall: false)
        try await checkViewerFailure(stage: .beforeHostReply, stall: true)
        try await checkViewerFailure(stage: .invalidHostReply, stall: false)
        try await checkViewerFailure(stage: .afterHostReply, stall: true)
        try await checkHostTimeout(second: false)
        try await checkHostTimeout(second: true)
        print("PASS viewer and host frame deadlines, alternate-line classification")

        try await checkSecureChannels()
        print("PASS full credential across all ALPNs, all three baseline routes, unknown ID and isolated file PSK")
    }

    private static var fixtureDeadlines: AccountExchange.Deadlines {
        .init(hostFirstFrame: .milliseconds(250), hostSecondFrame: .milliseconds(250),
              viewerFirstFrame: .milliseconds(250), viewerSecondFrame: .milliseconds(250), confirmation: .milliseconds(50))
    }

    private static func checkExchange(allow: Bool, rejectedByKernel: Bool = false,
                                      confirmationTimeout: Bool = false, code: Bool = false,
                                      rejectedOnFinish: Bool = false) async throws {
        let hostIdentity: [String: Any] = ["uuid": hostUUID.uuidString.lowercased(), "nid": 987654321,
                                           "name": "fixture host", "platform": "macos"]
        var peer: [String: Any] = ["uuid": viewerUUID.uuidString.lowercased(), "nid": 123456789, "name": "fixture viewer",
                                   "platform": "ios", "account": "fixture account", "sameAccount": !code]
        let viewerAccount = UUID()
        if code { peer["accountID"] = viewerAccount.uuidString.lowercased() }
        let expires: Int64 = 2_000_000_000
        let scope: ConnectionCredentialScope = code ? .desktop : .full
        let credential = try AccountSessionCredential(id: UUID(), key: Data(repeating: 0xb7, count: 32), scope: scope,
                                                     exp: code ? 0 : expires, persistent: code)
        let grant = try JSONSerialization.jsonObject(with: JSONEncoder().encode(credential))
        let reason = rejectedOnFinish ? "not_allowed" : (rejectedByKernel ? (code ? "locked" : "not_allowed") : "denied")
        var rejection: [String: Any] = ["ok": false, "reason": reason]
        if reason == "locked" { rejection["retryAfter"] = 300 }
        let viewerResult: [String: Any] = allow ? ["ok": true, "host": hostIdentity, "cred": grant] : rejection
        var decision: [String: Any] = ["mode": code ? "code" : "account", "scope": scope.rawValue, "exp": expires, "peer": peer,
                                       "action": confirmationTimeout || code ? "confirm" : "approve"]
        if code { decision["session"] = "s_fixture" }
        let hostDecision: [String: Any] = ["done": false, "decision": decision]
        var hostReject: [String: Any] = ["done": true, "send": Frames.h2.base64EncodedString(), "rejected": rejection]
        if code { hostReject["endSession"] = "s_fixture" }
        var hostSteps: [ScriptedBridge.Step] = [
            .init(op: "qdax.host.start", result: try reply(["session": "fixture"])),
            .init(op: "qdax.host.step", recv: Frames.v1, result: try reply(["send": Frames.h1.base64EncodedString(), "done": false])),
            .init(op: "qdax.host.step", recv: Frames.v2, result: try reply(rejectedByKernel ? hostReject : hostDecision))
        ]
        if !rejectedByKernel {
            hostSteps.append(.init(op: "qdax.host.finish",
                result: try reply(rejectedOnFinish ? hostReject : ["send": Frames.h2.base64EncodedString(), "done": true]),
                allow: allow || rejectedOnFinish))
        }
        if code && (rejectedByKernel || rejectedOnFinish) {
            hostSteps.append(.init(op: "session.flushEnd", result: try reply(["ok": true])))
        }
        let hostBridge = ScriptedBridge(hostSteps)
        let viewerBridge = ScriptedBridge(try viewerStart(code: code) + [
            .init(op: "qdax.viewer.step", recv: Frames.h1, result: try reply(["send": Frames.v2.base64EncodedString(), "done": false])),
            .init(op: "qdax.viewer.step", recv: Frames.h2, result: try reply(["done": true, "result": viewerResult]))
        ])
        let ingress = try ConnectionApproval.serverParameters(legacyKey: PairingKey.generate(), lookup: { _ in nil })
        let loopback = try await Loopback.open(parameters: ingress)
        defer { loopback.listener.cancel() }
        let host = Task {
            let connection = try await loopback.next()
            let first = try await TCPByteStream(connection).read(count: 1).first
            return try await AccountExchange.serve(connection: connection, bridge: hostBridge, firstByte: first, deadlines: fixtureDeadlines) { _ in
                if confirmationTimeout {
                    try? await Task.sleep(for: .seconds(10))
                    return .allow(credential)
                }
                return allow || rejectedOnFinish ? .allow(credential) : .deny
            }
        }
        let connection = try await loopback.connect()
        let target: AccountExchangeTarget = code ? .code(nid: 987654321, secret: "synthetic", session: "s_fixture") : .account(hostUUID)
        let result = try await AccountExchange.request(connection: connection, bridge: viewerBridge, target: target,
                                                       onAwaitingHostResult: { await viewerBridge.markWaiting() })
        let hostResult = try await host.value
        switch (result, hostResult) {
        case (.approved(let parsed, let device), .approved(let registered, let peer)):
            try require(allow && parsed == credential && registered == credential && device.uuid == hostUUID && peer.uuid == viewerUUID,
                        "Approval lost its peer or issued credential")
            if code { try require(peer.accountID == viewerAccount && !peer.sameAccount, "Code approval lost the certified source account") }
        case (.rejected(let viewer), .rejected(let host)):
            try require(!allow && viewer.reason == reason && host.reason == reason, "Rejection lost its reason")
            if reason == "locked" { try require(viewer.retryAfter == 300 && host.retryAfter == 300, "Locked rejection lost its retry time") }
        default: throw CheckFailure("Peers disagreed on approval")
        }
        if code && (rejectedByKernel || rejectedOnFinish) {
            for _ in 0..<20 {
                if await hostBridge.completed { break }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        let waiting = await viewerBridge.waiting
        try require(waiting == 1, "V2 did not report the waiting stage")
        let complete = await (hostBridge.completed, viewerBridge.completed)
        try require(complete.0 && complete.1, "A bridge did not complete the four-frame exchange")
    }

    private static func checkIDRoutePlans() throws {
        let decoder = JSONDecoder()
        let target: [String: Any] = ["uuid": "", "nid": 987654321, "name": "synthetic", "platform": "macos"]
        let pin = String(repeating: "a", count: 64)
        let plan = try decoder.decode(AccountRoutePlan.self, from: reply(["mode": "code", "session": "s_fixture",
            "target": target, "routes": [["kind": "relay", "node": "rfixture", "endpoint": "tls://relay.example.test:8443", "certSHA256": pin,
             "deviceID": hostUUID.uuidString, "ticket": "fixture", "udp": true]]]))
        try require(plan.mode == .code && plan.target.identity == nil && plan.session == "s_fixture" &&
                    plan.routes.count == 1 && plan.routes.first?.kind == .relay && plan.routes.last?.relay?.deviceID == hostUUID &&
                    plan.routes.last?.relay?.certSHA256 == pin && plan.routes.last?.udp == true,
                    "Code offer lost its relay identity or exposed a direct address")
        var own = target
        own["uuid"] = hostUUID.uuidString
        let direct = try decoder.decode(AccountRoutePlan.self, from: reply(["mode": "account", "target": own,
            "routes": [["kind": "lan", "host": "192.168.1.8", "port": 5908],
                       ["kind": "publicDirect", "host": "host.example.test", "port": 15908]]]))
        try require(direct.target.identity?.uuid == hostUUID && direct.routes.map(\.kind) == [.lan, .publicDirect] &&
                    direct.routes.allSatisfy(\.usesDirectSocket) && direct.routes.map(\.port) == [5908, 15908] &&
                    direct.routes.map(\.host) == ["192.168.1.8", "host.example.test"],
                    "Same-account plan lost its LAN or public direct endpoint")
        try require(try decoder.decode(AccountRoutePlan.self, from: JSONEncoder().encode(direct)) == direct,
                    "Direct route plan did not round trip")
        let encoded = try JSONEncoder().encode(plan)
        try require(try decoder.decode(AccountRoutePlan.self, from: encoded) == plan, "Route plan did not round trip")
        try require(try AccountIDConnection.parseAddress("987 654-321").nid == 987654321, "ID entry rejected grouping")
    }

    private static func checkInvalidLength(_ length: UInt16) async throws {
        let loopback = try await Loopback.open()
        defer { loopback.listener.cancel() }
        let bridge = ScriptedBridge([])
        let host = Task {
            try await AccountExchange.serve(connection: loopback.next(), bridge: bridge, deadlines: fixtureDeadlines) { _ in .deny }
        }
        let viewer = try await loopback.connect()
        defer { viewer.cancel() }
        let header = Data([UInt8(length >> 8), UInt8(truncatingIfNeeded: length)])
        try await TCPByteStream(viewer).send(AccountExchange.prefix + header)
        do {
            _ = try await host.value
        } catch {
            try require(error.localizedDescription == "账号握手数据长度无效", "Malformed frame failed for another reason")
            return
        }
        throw CheckFailure("Accepted invalid incoming length \(length)")
    }

    private static func viewerStart(code: Bool = false) throws -> [ScriptedBridge.Step] {
        [.init(op: "qdax.viewer.start", result: try reply(["send": Frames.v1.base64EncodedString(), "session": "fixture"]), codeMode: code)]
    }

    private static func checkViewerFailure(stage: AccountExchangeFailure.Stage, stall: Bool) async throws {
        let loopback = try await Loopback.open()
        defer { loopback.listener.cancel() }
        var steps = try viewerStart()
        if stage == .invalidHostReply {
            steps.append(.init(op: "qdax.viewer.step", recv: Frames.h1,
                               result: try reply(["code": "handshake", "message": "验签失败"]), error: true))
        } else if stage == .afterHostReply {
            steps.append(.init(op: "qdax.viewer.step", recv: Frames.h1,
                               result: try reply(["send": Frames.v2.base64EncodedString(), "done": false])))
        }
        let bridge = ScriptedBridge(steps)
        let host = Task {
            let connection = try await loopback.next()
            defer { connection.cancel() }
            let wire = TCPByteStream(connection)
            try await Frames.receive(wire, Frames.v1, withPrefix: true)
            if stage != .beforeHostReply { try await wire.send(AccountExchange.frame(Frames.h1)) }
            if stage == .afterHostReply { try await Frames.receive(wire, Frames.v2) }
            if stall { _ = try? await wire.read(count: 1) }
        }
        let connection = try await loopback.connect()
        do {
            _ = try await AccountExchange.request(connection: connection, bridge: bridge, target: .account(hostUUID), deadlines: fixtureDeadlines)
            throw CheckFailure("Viewer succeeded on a failed handshake")
        } catch let error as AccountExchangeFailure {
            try require(error.stage == stage && error.sentPrefix && error.allowsAlternateRoute == (stage != .afterHostReply),
                        "Viewer assigned the wrong fallback classification")
            try require(error.closedAfterPrefix == (stage == .beforeHostReply && !stall),
                        "Only a closed peer after the prefix can suggest a legacy host")
            if stall { try require(error.localizedDescription == "账号握手超时", "Viewer stall didn't reach its deadline") }
        }
        try await host.value
        let waitUntil = ContinuousClock.now + .seconds(1)
        while await !bridge.didCancel && ContinuousClock.now < waitUntil { try await Task.sleep(for: .milliseconds(10)) }
        let cancelled = await bridge.didCancel
        try require(cancelled, "Viewer did not cancel the partial kernel exchange")
    }

    private static func checkHostTimeout(second: Bool) async throws {
        let loopback = try await Loopback.open()
        defer { loopback.listener.cancel() }
        let bridge = ScriptedBridge(second ? [
            .init(op: "qdax.host.start", result: try reply(["session": "fixture"])),
            .init(op: "qdax.host.step", recv: Frames.v1, result: try reply(["send": Frames.h1.base64EncodedString(), "done": false]))
        ] : [])
        let host = Task {
            try await AccountExchange.serve(connection: loopback.next(), bridge: bridge, deadlines: fixtureDeadlines) { _ in .deny }
        }
        let connection = try await loopback.connect()
        defer { connection.cancel() }
        let wire = TCPByteStream(connection)
        if second {
            try await wire.send(AccountExchange.prefix + AccountExchange.frame(Frames.v1))
            try await Frames.receive(wire, Frames.h1)
        } else {
            try await wire.send(AccountExchange.prefix + Data([0x00]))
        }
        do {
            _ = try await host.value
        } catch {
            try require(error.localizedDescription == "账号握手超时", "Host stall didn't reach the expected deadline")
            return
        }
        throw CheckFailure("Host accepted a stalled viewer")
    }

    private static func checkSecureChannels() async throws {
        let legacy = try PairingKey.generate()
        let full = ApprovedConnectionCredential(id: UUID(), key: try PairingKey.generate(), scope: .full)
        let desktop = ApprovedConnectionCredential(id: UUID(), key: try PairingKey.generate())
        let ingress = try ConnectionApproval.serverParameters(legacyKey: legacy) { id in
            if id == full.id { return full.key }
            if id == desktop.id { return desktop.key }
            return nil
        }
        let loopback = try await Loopback.open(parameters: ingress)
        defer { loopback.listener.cancel() }

        for role in MediaChannelRole.allCases {
            let accepted = Task { try await loopback.next() }
            let viewer = try await loopback.connect(parameters: MediaSecureTransport.tlsParameters(key: full.key, roles: [role]))
            let host = try await accepted.value
            defer { viewer.cancel(); host.cancel() }
            try require(MediaSecureTransport.negotiatedRole(on: viewer) == role && MediaSecureTransport.negotiatedRole(on: host) == role,
                        "Full scope did not negotiate \(role)")
            let credential = ConnectionApproval.authenticatedCredential(on: host)
            if role == .screenWall {
                let derived = ConnectionApproval.authenticatedKey(on: host)
                let expected = Data(HMAC<SHA256>.authenticationCode(for: Data(role.applicationProtocol.utf8),
                                                                   using: SymmetricKey(data: full.key.data)))
                try require(credential?.id == full.id && credential?.scope == .desktop && derived?.scope == .desktop
                            && derived?.data == expected && derived?.data != full.key.data,
                            "Screen wall did not retain the issuer's ID and isolate the read-only channel key")
                continue
            }
            try require(credential?.id == full.id && credential?.scope == .full, "Host lost full credential attribution for \(role)")
            if role == .fileTransfer || role == .portMapping {
                try require(ConnectionApproval.authenticatedKey(on: host) == nil, "Standalone channel exposed a desktop PSK")
            } else {
                try require(ConnectionApproval.authenticatedKey(on: host)?.scope == .full, "Desktop key lost full credential scope")
            }
        }

        for key in [legacy, desktop.key] {
            for role in [MediaChannelRole.control, .applicationOnly] {
                let accepted = Task { try await loopback.next() }
                let viewer = try await loopback.connect(parameters: MediaSecureTransport.tlsParameters(key: key, roles: [role]))
                let host = try await accepted.value
                defer { viewer.cancel(); host.cancel() }
                try require(MediaSecureTransport.negotiatedRole(on: viewer) == role && MediaSecureTransport.negotiatedRole(on: host) == role,
                            "Unexpected application or desktop role")
                try require(ConnectionApproval.authenticatedKey(on: host)?.data == key.data, "Legacy or trusted desktop route changed")
                try require(ConnectionApproval.authenticatedCredential(on: host)?.id == key.approvedConnectionID, "Wrong desktop route attribution")
            }
        }

        let approval = Task {
            let connection = try await loopback.next()
            let first = try await TCPByteStream(connection).read(count: 1).first
            try await ConnectionApproval.serve(connection: connection, name: "fixture host", firstByte: first) { _, _ in desktop }
        }
        let grant = try await ConnectionApproval.request(endpoint: .hostPort(host: "127.0.0.1", port: loopback.port),
                                                         name: "fixture viewer", onComparison: { _ in })
        try await approval.value
        try require(grant.id == desktop.id && grant.key.data == desktop.key.data && grant.scope == .desktop,
                    "Approval route changed after reading its first length byte")

        for role in [MediaChannelRole.portMapping, .fileTransfer] {
            try requireRejected { _ = try MediaSecureTransport.tlsParameters(key: desktop.key, roles: [role]) }
            let identity = Data((role == .fileTransfer ? "quietdesk-files-v1" : "quietdesk-mapping-v1").utf8)
            let derived = Data(HMAC<SHA256>.authenticationCode(for: identity, using: SymmetricKey(data: desktop.key.data)))
            let attempted = SecureTransport.parameters(psk: derived, identity: identity, responsiveAcknowledgements: false,
                                                       approvedConnectionID: desktop.id)
            try setALPN(role, on: attempted)
            try await requireDenied(loopback, attempted)
        }
        let unknown = ApprovedConnectionCredential(id: UUID(), key: full.key, scope: .full)
        try await requireDenied(loopback, MediaSecureTransport.tlsParameters(key: unknown.key, roles: [.control]))

        let desktopPSK = SecureTransport.parameters(key: full.key)
        try setALPN(.fileTransfer, on: desktopPSK)
        try await requireDenied(loopback, desktopPSK)
    }

    private static func setALPN(_ role: MediaChannelRole, on parameters: NWParameters) throws {
        guard let options = parameters.defaultProtocolStack.applicationProtocols.first as? NWProtocolTLS.Options else {
            throw CheckFailure("Missing TLS")
        }
        sec_protocol_options_add_tls_application_protocol(options.securityProtocolOptions, role.applicationProtocol)
    }

    private static func requireDenied(_ loopback: Loopback, _ parameters: NWParameters) async throws {
        let accepted = Task { try await loopback.next() }
        do {
            let viewer = try await loopback.connect(parameters: parameters)
            viewer.cancel()
        } catch {
            _ = try? await accepted.value
            return
        }
        _ = try? await accepted.value
        throw CheckFailure("Ineligible PSK completed a TLS handshake")
    }

    private static func requireRejected(_ operation: () throws -> Void) throws {
        do { try operation() }
        catch { return }
        throw CheckFailure("An invalid input was accepted")
    }
}
