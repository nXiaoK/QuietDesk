import CryptoKit
import Foundation
import Network
@preconcurrency import QuietDeskCore

private struct TicketCheckError: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

private func requireTicket(_ predicate: Bool, _ message: String) throws {
    guard predicate else { throw TicketCheckError(message) }
}

private struct TicketRelayFixture: Decodable {
    let address: String
    let certificate: Data
    let legacyAddress: String
    let legacyCertificate: Data
    let start: Int64

    var endpoint: RelayEndpoint { get throws { try RelayEndpoint(address: address) } }
    var legacyEndpoint: RelayEndpoint { get throws { try RelayEndpoint(address: legacyAddress) } }

    func pin(for data: Data) throws -> RelayLeafPin? {
        try RelayLeafPin(sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
    }
}

private struct ScopedFixtureTickets: Decodable {
    let host: String
    let viewer: String
    let fresh: String
    let wrongTarget: String
}

private final class TicketSources: @unchecked Sendable {
    let tickets: ScopedFixtureTickets
    private let lock = NSLock()
    private var hostCount = 0
    private var viewerCount = 0
    private var viewerTicket: String

    init(_ tickets: ScopedFixtureTickets) {
        self.tickets = tickets
        viewerTicket = tickets.viewer
    }

    var host: RelayAccessCredential {
        .ticket { [self] in
            lock.withLock {
                hostCount += 1
                return tickets.host
            }
        }
    }

    var viewer: RelayAccessCredential {
        .ticket { [self] in
            lock.withLock {
                viewerCount += 1
                return viewerTicket
            }
        }
    }

    func refreshViewer() { lock.withLock { viewerTicket = tickets.fresh } }
    func useWrongTarget() { lock.withLock { viewerTicket = tickets.wrongTarget } }
    var counts: (host: Int, viewer: Int) { lock.withLock { (hostCount, viewerCount) } }
}

private final class TicketLocalHost: @unchecked Sendable {
    private let listener: NWListener
    private let credentials = RelayBox<[UUID: PairingKey]>([:])
    private let peers = RelayBox<[UUID: Peer]>([:])
    let roles = RelayBox<Set<MediaChannelRole>>([])

    init(bridge: AccountKernelProcess) throws {
        let keys = credentials
        let parameters = try ConnectionApproval.serverParameters(legacyKey: PairingKey.generate()) { keys.read()[$0] }
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            let id = UUID(), peer = Peer(connection: connection)
            self.peers.update { $0[id] = peer }
            peer.onUnsecuredReady = { connection in
                Task {
                    let issued = RelayBox<UUID?>(nil)
                    var completed = false
                    defer {
                        if !completed, let key = issued.read() { keys.update { $0.removeValue(forKey: key) } }
                    }
                    do {
                        let result = try await AccountExchange.serve(connection: connection, bridge: bridge) { decision in
                            guard let secret = try? PairingKey.generate(),
                                  let token = try? AccountSessionCredential(id: UUID(), key: secret.data,
                                      scope: decision.scope, exp: decision.exp, persistent: false) else { return .deny }
                            keys.update { $0[token.id] = token.pairingKey }
                            issued.update { $0 = token.id }
                            return .allow(token)
                        }
                        if case .approved = result { completed = true }
                    } catch { connection.cancel() }
                }
            }
            peer.onReady = { [weak self, weak peer] in
                guard let self, let peer, let role = MediaSecureTransport.negotiatedRole(on: connection),
                      let source = ConnectionApproval.authenticatedCredential(on: connection),
                      source.scope == .full, keys.read()[source.id] != nil else {
                    peer?.close("Fixture credential rejected")
                    return
                }
                self.roles.update { $0.insert(role) }
                peer.onMessage = { [weak peer] message in
                    if message.kind == .clipboardCancel { peer?.send(message) }
                }
            }
            peer.onClose = { [weak self] _ in self?.peers.update { $0.removeValue(forKey: id) } }
            peer.start()
        }
    }

    func start() async throws -> UInt16 {
        let queue = DispatchQueue(label: "quietdesk.ticket-check.host")
        return try await CallbackOperation.run { finish in
            listener.stateUpdateHandler = { [weak listener] state in
                switch state {
                case .ready:
                    if let port = listener?.port?.rawValue { finish(.success(port)) }
                    else { finish(.failure(TicketCheckError("Fixture listener missing port"))) }
                case .failed(let error): finish(.failure(error))
                default: break
                }
            }
            listener.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 8) { finish(.failure(TicketCheckError("Fixture host listener timed out"))) }
        }
    }

    func stop() {
        listener.cancel()
        peers.read().values.forEach { $0.close() }
    }
}

@main
private enum RelayTicketChecks {
    private struct Acknowledgement: Decodable {}

    static func main() async {
        do {
            try await run()
            let count = ProcessInfo.processInfo.environment["QUIETDESK_RELAY_QUOTA_INTEROP"] == "1" ? 6 : 5
            print("Relay ticket checks: \(count) groups passed")
        } catch {
            print("FAIL Relay ticket checks: \(error.localizedDescription)")
            exit(1)
        }
    }

    private static func run() async throws {
        let args = CommandLine.arguments
        let env = ProcessInfo.processInfo.environment
        guard args.count == 3, let server = env["QUIETDESK_MOBILE_ACCOUNT_URL"],
              let fingerprint = env["QUIETDESK_MOBILE_ACCOUNT_FINGERPRINT"],
              let name = env["QUIETDESK_MOBILE_ACCOUNT_USERNAME"],
              let password = env["QUIETDESK_MOBILE_ACCOUNT_PASSWORD"] else {
            throw TicketCheckError("Missing disposable account relay fixture")
        }
        let dir = URL(fileURLWithPath: args[1], isDirectory: true)
        let helper = URL(fileURLWithPath: args[2])
        let fixture = try JSONDecoder().decode(TicketRelayFixture.self, from: Data(contentsOf: dir.appendingPathComponent("ticket-fixture.json")))
        let host = try process(name: "ticket host", directory: dir, helper: helper)
        let viewer = try process(name: "ticket viewer", directory: dir, helper: helper)
        do {
            let hostID = try await login(host, server: server, fingerprint: fingerprint, name: name, password: password)
            let viewerID = try await login(viewer, server: server, fingerprint: fingerprint, name: name, password: password)
            let tickets = try issueTickets(directory: dir, host: hostID, viewer: viewerID)
            let sources = TicketSources(tickets)
            let endpoint = try fixture.endpoint, pin = try fixture.pin(for: fixture.certificate)
            try await checkRelayCircuits(directory: dir, start: fixture.start, endpoint: endpoint, pin: pin,
                                         host: host, viewer: viewer, hostID: hostID, sources: sources)
            try await checkRejections(fixture, hostID: hostID, sources: sources)
            try await checkCancelledFetch(endpoint: endpoint, hostID: hostID, pin: pin)
            // The same real node serves the existing assisted DTLS exercise with freshly scoped tickets.
            let assist = RelayAssistedCredentials(host: sources.host, viewer: sources.viewer, deviceID: hostID, leafPin: pin)
            let mediaFixture = Fixture(address: fixture.address, accessKey: Data(), authorities: [])
            try exerciseAssistedRelay(mediaFixture, ticketCredentials: assist)
            print("PASS actual ticket UDP lease and authenticated peer assistance")
            if env["QUIETDESK_RELAY_QUOTA_INTEROP"] == "1" {
                try await waitUnregistered(endpoint: endpoint, pin: pin, hostID: hostID, credential: sources.viewer)
                try exerciseRelay(mediaFixture, udp: false, ticketCredentials: assist)
                print("PASS 1000 kbps ticket carried synthetic TCP video and reliable data")
            }
        } catch {
            await host.stop()
            await viewer.stop()
            throw error
        }
        await host.stop()
        await viewer.stop()
    }

    private static func process(name: String, directory: URL, helper: URL) throws -> AccountKernelProcess {
        let key = try PairingKey.generate().data
        return AccountKernelProcess(executable: helper, stateDirectory: directory.appendingPathComponent(name)) {
            AccountKernelStart(storageKey: key, device: .init(name: name, platform: "macos", model: "Synthetic",
                appVersion: "0.8.0", osVersion: "14", caps: ["host", "viewer", "qdax1", "scope-full1"]),
                defaultServer: "", foreground: true)
        }
    }

    private static func login(_ process: AccountKernelProcess, server: String, fingerprint: String,
                              name: String, password: String) async throws -> UUID {
        let _: Acknowledgement = try await process.call("account.server.set", params: ["url": server, "fingerprint": fingerprint])
        let _: Acknowledgement = try await process.call("account.login.password", params: ["username": name, "password": password])
        let deadline = ContinuousClock.now + .seconds(15)
        repeat {
            let state: AccountStateSnapshot = try await process.call("account.state", params: AccountStateParameters())
            if let error = state.login.error { throw error }
            if state.phase == .loggedIn { return state.device.uuid }
            try await Task.sleep(for: .milliseconds(35))
        } while ContinuousClock.now < deadline
        throw TicketCheckError("Disposable relay account did not log in")
    }

    private static func issueTickets(directory: URL, host: UUID, viewer: UUID) throws -> ScopedFixtureTickets {
        let command = Process()
        command.executableURL = directory.appendingPathComponent("relay-ticket-signer")
        command.arguments = ["-test.run", "^TestIssueSwiftRelayFixtureTickets$"]
        var env = ProcessInfo.processInfo.environment
        env["QUIETDESK_SWIFT_RELAY_FIXTURE_DIR"] = directory.path
        env["QUIETDESK_SWIFT_RELAY_HOST_ID"] = host.uuidString.lowercased()
        env["QUIETDESK_SWIFT_RELAY_VIEWER_ID"] = viewer.uuidString.lowercased()
        env["QUIETDESK_SWIFT_RELAY_OTHER_ID"] = UUID().uuidString.lowercased()
        command.environment = env
        command.standardOutput = FileHandle.nullDevice
        command.standardError = FileHandle.nullDevice
        try command.run()
        command.waitUntilExit()
        try requireTicket(command.terminationStatus == 0, "Synthetic relay ticket signing failed")
        return try JSONDecoder().decode(ScopedFixtureTickets.self, from: Data(contentsOf: directory.appendingPathComponent("tickets.json")))
    }

    private static func checkRelayCircuits(directory: URL, start: Int64, endpoint: RelayEndpoint, pin: RelayLeafPin?,
                                           host: AccountKernelProcess, viewer: AccountKernelProcess, hostID: UUID,
                                           sources: TicketSources) async throws {
        let localHost = try TicketLocalHost(bridge: host)
        defer { localHost.stop() }
        let localPort = try await localHost.start()
        try await host.setHost(AccountHostPublication(sharing: true, port: localPort, udp: false, lan: []))
        let registration = try RelayHostRegistration(endpoint: endpoint, credential: sources.host, deviceID: hostID,
            ownerKey: PairingKey.generate().data, localPort: localPort, leafPin: pin)
        defer { registration.stop() }
        try await registered(registration)
        let bridge = try RelayViewerBridge(endpoint: endpoint, credential: sources.viewer, deviceID: hostID, udpEnabled: false, leafPin: pin)
        defer { bridge.stop() }
        let bridgePort = try await startBridge(bridge)
        let plain = NWConnection(host: "127.0.0.1", port: bridgePort, using: .tcp)
        let queue = DispatchQueue(label: "quietdesk.ticket-check.exchange")
        try await waitReady(plain, queue: queue)
        let exchange = try await AccountExchange.request(connection: plain, bridge: viewer, target: .account(hostID))
        guard case .approved(let token, let target) = exchange,
              token.scope == .full, target.uuid == hostID else { throw TicketCheckError("Real QDAX relay handshake did not issue a trusted credential") }

        let control = try await connect(bridgePort, key: token.pairingKey, role: .control)
        defer { control.close() }
        try await echo(control, payload: [17, 88])
        try requireTicket(localHost.roles.read().contains(.control), "After QDPX EOF, QDPT did not reach account control on the same bridge")
        let first = sources.counts
        try requireTicket(first.host == 4 && first.viewer == 4,
                          "Ticket providers were not invoked for each registration, inspection, session and initial circuit: \(first)")
        print("PASS ticket registration, accept, real QDAX EOF and QDPT control survive on one bridge")

        try Data(String(start + 16).utf8).write(to: directory.appendingPathComponent("ticket-clock"), options: .atomic)
        let stale = await RelayNodeInspector.inspect(endpoint: endpoint, credential: .ticket { sources.tickets.viewer },
                                                     leafPin: pin, targetDeviceID: hostID, currentAppVersion: "0.8.0")
        guard case .failure(RelayTransportError.ticketRejected) = stale else {
            throw TicketCheckError("An expired ticket was not rejected on a new TLS connection")
        }
        try await echo(control, payload: [22, 67])
        sources.refreshViewer()
        let extra = try await connect(bridgePort, key: token.pairingKey, role: .bulk)
        defer { extra.close() }
        try await echo(extra, payload: [39, 91])
        let fresh = sources.counts
        // Opened beside control, the circuit rides a second session on each side, which takes a ticket too.
        try requireTicket(fresh.host == first.host + 2 && fresh.viewer == first.viewer + 2
                          && localHost.roles.read().contains(.bulk),
                          "Fresh viewer and host tickets were not acquired for the new bulk circuit and its session: \(fresh)")
        sources.useWrongTarget()
        let rejected = try? await connect(bridgePort, key: token.pairingKey, role: .video)
        rejected?.close()
        try requireTicket(rejected == nil && (bridge.setupFailure as? RelayTransportError) == .ticketRejected,
                          "An auxiliary circuit with an unrelated ticket did not report rejection")
        try await echo(control, payload: [63, 19])

        sources.refreshViewer()
        let recovered = try await connect(bridgePort, key: token.pairingKey, role: .video)
        defer { recovered.close() }
        try await echo(recovered, payload: [51, 44])
        try requireTicket(bridge.setupFailure == nil, "A healthy auxiliary circuit did not clear the setup error")
        print("PASS expired and wrong-target tickets rejected, live control preserved, fresh auxiliary circuit clears setup failure")
    }

    private static func checkRejections(_ fixture: TicketRelayFixture, hostID: UUID, sources: TicketSources) async throws {
        let endpoint = try fixture.endpoint
        let bounds = sources.counts
        let wrongPin = try RelayLeafPin(sha256: String(repeating: "a", count: 64))
        let badTLS = await RelayNodeInspector.inspect(endpoint: endpoint, credential: sources.viewer,
                                                      leafPin: wrongPin, targetDeviceID: hostID, currentAppVersion: "0.8.0")
        guard case .failure(RelayTransportError.certificate) = badTLS, sources.counts.viewer == bounds.viewer else {
            throw TicketCheckError("Incorrect leaf pin either authenticated or reached the ticket provider")
        }
        let systemTrust = await RelayNodeInspector.inspect(endpoint: endpoint, credential: sources.viewer,
            leafPin: try RelayLeafPin(sha256: ""), targetDeviceID: hostID, currentAppVersion: "0.8.0")
        guard case .failure(RelayTransportError.certificate) = systemTrust, sources.counts.viewer == bounds.viewer else {
            throw TicketCheckError("An empty fingerprint trusted an unknown self-signed leaf or invoked the provider")
        }
        let legacy = try RelayViewerBridge(endpoint: fixture.legacyEndpoint, credential: sources.viewer, deviceID: hostID,
                                          leafPin: fixture.pin(for: fixture.legacyCertificate))
        defer { legacy.stop() }
        do {
            _ = try await startBridge(legacy)
            throw TicketCheckError("Access-key-only node published a ticket viewer bridge")
        } catch RelayTransportError.ticketRejected {
            // Unauthorized replies carry no authenticated capabilities on either node configuration.
        }

        print("PASS wrong leaf, empty pin with untrusted leaf and access-key-only node fail closed")
    }

    private static func checkCancelledFetch(endpoint: RelayEndpoint, hostID: UUID, pin: RelayLeafPin?) async throws {
        let started = RelayBox(false), cancelled = RelayBox(false)
        let credential = RelayAccessCredential.ticket {
            started.update { $0 = true }
            do { try await Task.sleep(for: .seconds(60)) }
            catch {
                cancelled.update { $0 = true }
                throw error
            }
            throw TicketCheckError("Cancelled fixture provider completed")
        }
        let inspection = Task {
            await RelayNodeInspector.inspect(endpoint: endpoint, credential: credential, leafPin: pin,
                                             targetDeviceID: hostID, currentAppVersion: "0.8.0")
        }
        defer { inspection.cancel() }
        let startDeadline = ContinuousClock.now + .seconds(4)
        while !started.read() && ContinuousClock.now < startDeadline { try await Task.sleep(for: .milliseconds(20)) }
        try requireTicket(started.read(), "Ticket provider did not start on trusted TLS")
        inspection.cancel()
        let result = await inspection.value
        guard case .failure(is CancellationError) = result else { throw TicketCheckError("Cancelled ticket query did not propagate cancellation") }
        let cancellationDeadline = ContinuousClock.now + .seconds(3)
        while !cancelled.read() && ContinuousClock.now < cancellationDeadline { try await Task.sleep(for: .milliseconds(20)) }
        try requireTicket(cancelled.read(), "Closing a ticket query did not cancel the pending provider")
        print("PASS cancelled ticket query promptly cancelled its credential fetch")
    }

    private static func waitUnregistered(endpoint: RelayEndpoint, pin: RelayLeafPin?, hostID: UUID,
                                         credential: RelayAccessCredential) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        repeat {
            let info = try await RelayNodeInspector.inspect(endpoint: endpoint, credential: credential, leafPin: pin,
                                                            targetDeviceID: hostID, currentAppVersion: "0.8.0").get()
            if info.deviceOnline == false { return }
            try await Task.sleep(for: .milliseconds(25))
        } while ContinuousClock.now < deadline
        throw TicketCheckError("Previous relay fixture registration did not close")
    }

    private static func registered(_ host: RelayHostRegistration) async throws {
        let _: Void = try await CallbackOperation.run { finish in
            host.onStatus = { status in
                switch status {
                case .online: finish(.success(()))
                case .failed(let error): finish(.failure(error))
                case .connecting: break
                }
            }
            host.start()
            DispatchQueue.global().asyncAfter(deadline: .now() + 15) {
                finish(.failure(TicketCheckError("Ticket host registration timed out")))
            }
        }
    }

    private static func startBridge(_ bridge: RelayViewerBridge) async throws -> NWEndpoint.Port {
        try await CallbackOperation.run { finish in
            bridge.onReady = { port in
                if let port = NWEndpoint.Port(rawValue: port) { finish(.success(port)) }
                else { finish(.failure(TicketCheckError("Invalid ticket bridge port"))) }
            }
            bridge.onClose = { finish(.failure($0)) }
            bridge.start()
            DispatchQueue.global().asyncAfter(deadline: .now() + 15) {
                finish(.failure(TicketCheckError("Ticket bridge setup timed out")))
            }
        }
    }

    private static func waitReady(_ connection: NWConnection, queue: DispatchQueue) async throws {
        let _: Void = try await CallbackOperation.run { finish in
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(.success(()))
                case .failed(let error): finish(.failure(error))
                case .cancelled: finish(.failure(CancellationError()))
                default: break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 10) { finish(.failure(TicketCheckError("Ticket loopback connection timed out"))) }
        }
        connection.stateUpdateHandler = nil
    }

    private static func connect(_ port: NWEndpoint.Port, key: PairingKey, role: MediaChannelRole) async throws -> Peer {
        let parameters = try MediaSecureTransport.tlsParameters(key: key, roles: [role])
        let peer = Peer(connection: NWConnection(host: "127.0.0.1", port: port, using: parameters), handshakeTimeout: 12)
        do {
            let _: Void = try await CallbackOperation.run { finish in
                peer.onReady = { finish(.success(())) }
                peer.onClose = { finish(.failure(TicketCheckError($0))) }
                peer.start()
                peer.queue.asyncAfter(deadline: .now() + 15) { finish(.failure(TicketCheckError("Relayed QDPT timed out"))) }
            }
            return peer
        } catch {
            peer.close()
            throw error
        }
    }

    private static func echo(_ peer: Peer, payload: [UInt8]) async throws {
        let body = Data(payload)
        let _: Void = try await CallbackOperation.run { finish in
            peer.queue.async {
                peer.onMessage = { message in
                    if message.kind == .clipboardCancel && message.payload == body { finish(.success(())) }
                }
                peer.send(Message(.clipboardCancel, body))
            }
            peer.queue.asyncAfter(deadline: .now() + 5) { finish(.failure(TicketCheckError("Relayed inner TLS echo failed"))) }
        }
    }
}
