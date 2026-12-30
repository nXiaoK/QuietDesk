import Foundation
import Network
import QuietDeskCore

private struct CheckFailure: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

private func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw CheckFailure(message) }
}

private final class TestContinuation<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, any Error>?

    init(_ continuation: CheckedContinuation<Value, any Error>) { self.continuation = continuation }

    func finish(_ result: Result<Value, any Error>) {
        let pending = lock.withLock {
            let pending = continuation
            continuation = nil
            return pending
        }
        pending?.resume(with: result)
    }
}

private final class TestTrust: @unchecked Sendable {
    private let lock = NSLock()
    private var keys: [UUID: PairingKey] = [:]
    func read(_ id: UUID) -> PairingKey? { lock.withLock { keys[id] } }
    func save(_ key: PairingKey, for id: UUID) { lock.withLock { keys[id] = key } }
    func remove(_ id: UUID) { _ = lock.withLock { keys.removeValue(forKey: id) } }
}

private final class ApprovalFixture: @unchecked Sendable {
    private let lock = NSLock()
    private let trust: TestTrust
    private var peers: [UUID: Peer] = [:]
    private var allow = true
    private var received: [(String, String)] = []
    private let listener: NWListener

    init(legacy: PairingKey) throws {
        let trust = TestTrust()
        self.trust = trust
        let parameters = try ConnectionApproval.serverParameters(legacyKey: legacy) { id in
            trust.read(id)
        }
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    var requestedComparisons: [(String, String)] { lock.withLock { received } }

    func rejectNext() { lock.withLock { allow = false } }
    func revoke(_ id: UUID) { trust.remove(id) }

    func start() async throws -> NWEndpoint.Port {
        listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
        return try await withCheckedThrowingContinuation { continuation in
            let pending = TestContinuation(continuation)
            listener.stateUpdateHandler = { state in
                let result: Result<NWEndpoint.Port, any Error>
                switch state {
                case .ready:
                    guard let port = self.listener.port else { return }
                    result = .success(port)
                case .failed(let error): result = .failure(error)
                default: return
                }
                pending.finish(result)
            }
            listener.start(queue: DispatchQueue(label: "approval.check.listener"))
        }
    }

    func stop() {
        listener.stateUpdateHandler = nil
        listener.cancel()
        let open = lock.withLock {
            let open = Array(peers.values)
            peers.removeAll()
            return open
        }
        for peer in open { peer.close() }
    }

    private func serve(_ connection: NWConnection) {
        let id = UUID()
        let peer = Peer(connection: connection, handshakeTimeout: 3, heartbeatInterval: 1)
        lock.withLock { peers[id] = peer }
        peer.onClose = { [weak self] _ in
            _ = self?.lock.withLock { self?.peers.removeValue(forKey: id) }
        }
        peer.onUnsecuredReady = { [weak self, weak peer] raw in
            guard let self else { raw.cancel(); return }
            Task {
                defer { peer?.close() }
                try await ConnectionApproval.serve(connection: raw, name: "Approval fixture") { name, code in
                    self.decide(name: name, code: code)
                }
            }
        }
        peer.onReady = { [weak peer] in
            guard let key = ConnectionApproval.authenticatedKey(on: connection) else {
                peer?.close("No authenticated desktop key")
                return
            }
            let identity = key.approvedConnectionID?.uuidString ?? "legacy"
            peer?.send(Message(.clipboard, Data(identity.utf8)))
        }
        peer.start()
    }

    private func decide(name: String, code: String) -> ApprovedConnectionCredential? {
        if CommandLine.arguments.contains("--interop-server") {
            FileHandle.standardError.write(Data((code + "\n").utf8))
        }
        return lock.withLock {
            received.append((name, code))
            guard allow, let key = try? PairingKey.generate() else { return nil }
            let id = UUID()
            trust.save(key, for: id)
            return ApprovedConnectionCredential(id: id, key: key)
        }
    }
}

private final class Comparison: @unchecked Sendable {
    private let lock = NSLock()
    private var current = ""
    func set(_ text: String) { lock.withLock { current = text } }
    var value: String { lock.withLock { current } }
}

@main
struct ConnectionApprovalChecks {
    static func main() async throws {
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--interop-client",
           let value = UInt16(CommandLine.arguments[2]), let port = NWEndpoint.Port(rawValue: value) {
            let endpoint: NWEndpoint = .hostPort(host: "127.0.0.1", port: port)
            let comparison = Comparison()
            let grant = try await ConnectionApproval.request(endpoint: endpoint, name: "Swift interop", onComparison: { comparison.set($0) })
            for _ in 0..<2 {
                let identity = try await connectedIdentity(endpoint: endpoint, key: grant.pairingKey)
                try require(identity == grant.id.uuidString, "Rust host did not trust the grant")
            }
            print(comparison.value)
            return
        }
        let legacy = try PairingKey.generate()
        let host = try ApprovalFixture(legacy: legacy)
        let port = try await host.start()
        defer { host.stop() }

        if CommandLine.arguments.contains("--interop-server") {
            print(port.rawValue)
            fflush(stdout)
            try await Task.sleep(for: .seconds(45))
            return
        }
        let endpoint: NWEndpoint = .hostPort(host: "127.0.0.1", port: port)
        let first = try await connectedIdentity(endpoint: endpoint, key: legacy)
        try require(first == "legacy", "Legacy TLS did not keep its existing identity")
        print("PASS original TLS connection on the same port")

        let comparison = Comparison()
        let grant = try await ConnectionApproval.request(endpoint: endpoint, name: "查看端 📱", onComparison: { comparison.set($0) })
        try require(comparison.value.count == 8 && comparison.value == host.requestedComparisons.first?.1,
                    "Peers did not display the same number")
        try require(host.requestedComparisons.first?.0 == "查看端 📱", "Approval request did not preserve its display name")
        try require(grant.key.data != legacy.data, "Approval disclosed the host's legacy code")
        let trusted = try await connectedIdentity(endpoint: endpoint, key: grant.pairingKey)
        try require(trusted == grant.id.uuidString, "Saved grant was not recognized")
        let resumed = try await connectedIdentity(endpoint: endpoint, key: grant.pairingKey)
        try require(resumed == trusted && host.requestedComparisons.count == 1, "Trusted reconnect prompted again")
        print("PASS key agreement, independent grant, and reconnect without a prompt")

        let incorrect = ApprovedConnectionCredential(id: grant.id, key: try PairingKey.generate())
        try await requireDenied { _ = try await connectedIdentity(endpoint: endpoint, key: incorrect.pairingKey) }
        host.revoke(grant.id)
        try await requireDenied { _ = try await connectedIdentity(endpoint: endpoint, key: grant.pairingKey) }
        try require(host.requestedComparisons.count == 1, "Revoked reconnect opened a new prompt")
        print("PASS incorrect secret and revoked grant denied")

        host.rejectNext()
        try await requireDenied {
            _ = try await ConnectionApproval.request(endpoint: endpoint, name: "不授权", onComparison: { _ in })
        }
        try require(host.requestedComparisons.count == 2, "The denial test did not reach the approval decision")
        print("PASS denial never returns a credential")
    }

    private static func requireDenied(_ body: () async throws -> Void) async throws {
        do { try await body() }
        catch { return }
        throw CheckFailure("A denied connection succeeded")
    }

    private static func connectedIdentity(endpoint: NWEndpoint, key: PairingKey) async throws -> String {
        let parameters = try MediaSecureTransport.tlsParameters(key: key, roles: [.control])
        let peer = Peer(connection: NWConnection(to: endpoint, using: parameters), handshakeTimeout: 3, heartbeatInterval: 1)
        defer { peer.close() }
        return try await withCheckedThrowingContinuation { continuation in
            let pending = TestContinuation(continuation)
            peer.onClose = { reason in
                pending.finish(.failure(CheckFailure(reason)))
            }
            peer.onMessage = { message in
                guard message.kind == .clipboard, !message.payload.isEmpty else { return }
                pending.finish(.success(String(decoding: message.payload, as: UTF8.self)))
            }
            peer.start()
            peer.queue.asyncAfter(deadline: .now() + 7) { pending.finish(.failure(CheckFailure("Test host sent no desktop handshake status"))) }
        }
    }
}
