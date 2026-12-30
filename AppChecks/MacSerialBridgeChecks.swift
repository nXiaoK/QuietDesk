import Darwin
import Foundation
import Network
import QuietDeskCore

private struct Failure: Error, CustomStringConvertible {
    var description: String
    init(_ description: String) { self.description = description }
}

private func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw Failure(message) }
}

@MainActor
private func waitFor(_ label: String, _ condition: () throws -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(4))
    while try !condition() {
        guard ContinuousClock.now < deadline else { throw Failure(label) }
        try await Task.sleep(for: .milliseconds(10))
    }
}

private final class PTY {
    private var master: Int32
    private let slave: Int32
    let device: SessionSerialDevice

    init() throws {
        var master: Int32 = -1, slave: Int32 = -1
        var name = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard openpty(&master, &slave, &name, nil, nil) == 0 else { throw Failure("openpty failed") }
        guard fcntl(master, F_SETFL, O_NONBLOCK) == 0, let device = SessionSerialDevice(path: String(cString: name)) else {
            close(master)
            close(slave)
            throw Failure("cannot configure PTY fixture")
        }
        self.master = master
        self.slave = slave
        self.device = device
    }

    deinit { if master >= 0 { close(master) }; close(slave) }

    func unplug() {
        close(master)
        master = -1
    }

    func write(_ data: Data) throws -> Int {
        let count = data.withUnsafeBytes { Darwin.write(master, $0.baseAddress!, data.count) }
        if count == -1, errno == EAGAIN { return 0 }
        guard count >= 0 else { throw Failure("cannot send synthetic input") }
        return count
    }

    func read() throws -> Data {
        var bytes = Data(count: 8192)
        let count = bytes.withUnsafeMutableBytes { Darwin.read(master, $0.baseAddress!, $0.count) }
        if count == -1, errno == EAGAIN { return Data() }
        guard count >= 0 else { throw Failure("cannot read PTY") }
        return bytes.prefix(count)
    }

    var canReopen: Bool {
        let descriptor = open(device.path, O_RDONLY | O_NONBLOCK | O_NOCTTY)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        return flock(descriptor, LOCK_EX | LOCK_NB) == 0
    }
}

@MainActor
private final class Loopback {
    let host = MacSerialBridge(host: true, idleLimit: .seconds(1))
    let viewer = MacSerialBridge(host: false, idleLimit: .seconds(1))
    let hostExtensions = AppleSessionExtensions()
    let viewerExtensions = AppleSessionExtensions()
    var hostAllowed = true
    var hostPeer: Peer?
    var viewerPeer: Peer?
    var lastOffer: Data?
    var hostClosed = false
    var viewerClosed = false
    private let listener: NWListener
    private let key: PairingKey
    private var listening = false

    init(legacy: Bool = false) throws {
        key = try PairingKey.generate()
        let parameters = SecureTransport.parameters(key: key)
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        hostExtensions.registerOutbound(.sessionPermissions)
        viewerExtensions.registerOutbound(.sessionPermissions)
        host.register(in: hostExtensions, allowed: { [weak self] in self?.hostAllowed == true }) { [weak self] in
            if $0.payload.first == MacSerialBridge.Action.offer.rawValue { self?.lastOffer = $0.payload }
            self?.hostPeer?.send($0)
        }
        if !legacy {
            viewer.register(in: viewerExtensions, allowed: { true }) { [weak self] in self?.viewerPeer?.send($0) }
        }
        hostExtensions.beginHost(advertised: true)
        listener.stateUpdateHandler = { [weak self] state in
            if case .ready = state { DispatchQueue.main.async { self?.listening = true } }
        }
        listener.newConnectionHandler = { [weak self] connection in
            DispatchQueue.main.async {
                guard let self else { connection.cancel(); return }
                let peer = Peer(connection: connection)
                self.hostPeer = peer
                self.attach(peer, extensions: self.hostExtensions, hostSide: true)
                peer.start()
            }
        }
        listener.start(queue: DispatchQueue(label: "rwp77.loopback"))
    }

    func start() async throws {
        try await waitFor("listener ready") { listening }
        guard let port = listener.port else { throw Failure("no loopback port") }
        let peer = Peer(connection: NWConnection(host: "127.0.0.1", port: port, using: SecureTransport.parameters(key: key)))
        viewerPeer = peer
        attach(peer, extensions: viewerExtensions, hostSide: false)
        let offer = viewerExtensions.beginViewer(hostAdvertised: true)
        peer.onReady = { [weak peer] in if let offer { peer?.send(offer) } }
        peer.start()
        try await waitFor("capability negotiation") {
            hostExtensions.capabilities?.negotiated.contains(.sessionPermissions) == true
                && viewerExtensions.capabilities?.negotiated.contains(.sessionPermissions) == true
        }
    }

    private func attach(_ peer: Peer, extensions: AppleSessionExtensions, hostSide: Bool) {
        peer.onMessage = { [weak peer, weak extensions] message in
            DispatchQueue.main.async {
                do { _ = try extensions?.receive(message, reply: { peer?.send($0) }) }
                catch { peer?.close() }
            }
        }
        peer.onClose = { [weak self, weak extensions] _ in
            DispatchQueue.main.async {
                extensions?.end()
                if hostSide { self?.hostClosed = true } else { self?.viewerClosed = true }
            }
        }
    }

    func close() {
        hostPeer?.close()
        viewerPeer?.close()
        listener.cancel()
    }
}

@main
struct MacSerialBridgeChecks {
    @MainActor
    static func main() async throws {
        let link = try Loopback()
        defer { link.close() }
        try await link.start()
        let source = try PTY(), target = try PTY(), unselected = try PTY()
        let payload = Data((0..<3500).map { UInt8(truncatingIfNeeded: $0) })

        func offer() async throws {
            link.host.approve(source.device)
            try await waitFor("viewer offer") { link.viewer.phase == .offered }
        }

        func ended() async throws {
            try await waitFor("both sides release") { link.host.phase == .idle && link.viewer.phase == .idle }
        }

        try await offer()
        try require(!source.canReopen, "source should be exclusive")
        try require(target.canReopen, "target opened before local consent")
        if let header = link.lastOffer?.dropFirst() {
            link.hostPeer?.send(Message(.serialBridge, Data([MacSerialBridge.Action.data.rawValue]) + header + Data([0x42])))
        }
        try await Task.sleep(for: .milliseconds(100))
        link.viewer.stop()
        try await ended()
        try require(source.canReopen, "denial should release source")
        let beforeApproval = try target.read()
        try require(beforeApproval.isEmpty, "data before target approval")

        let exclusive = try SessionSerialPort(device: target.device, reading: false)
        try await offer()
        withExtendedLifetime(exclusive) { link.viewer.approve(target.device) }
        try require(link.viewer.status == "串口已占用", "busy target should report occupancy")
        try await ended()

        try await transfer()

        func transfer() async throws {
            let receiving = try PTY()
            try await offer()
            link.viewer.approve(receiving.device)
            try await waitFor("host accepted") { link.host.phase == .forwarding }
            link.hostPeer?.send(MacSerialBridge.message(.data, id: UUID(), bytes: Data([0x42])))
            var remaining = payload
            var received = Data()
            try await waitFor("complete multi-frame transaction") {
                if !remaining.isEmpty { remaining.removeFirst(try source.write(remaining)) }
                received.append(try receiving.read())
                return received.count >= payload.count
            }
            try require(received == payload, "byte-exact payload")
            let other = try unselected.read()
            try require(other.isEmpty && unselected.canReopen, "untouched unselected device")
            let reverseBytes = try receiving.write(Data([0x41]))
            try require(reverseBytes == 1, "reverse test fixture failed")
            try await Task.sleep(for: .milliseconds(100))
            let reverse = try source.read()
            try require(reverse.isEmpty, "no reverse transfer")
            link.viewer.stop()
            try await ended()
            try require(receiving.canReopen && source.canReopen, "manual stop releases both devices")
        }

        // This fixture is distinct from the held busy target.
        let teardownTarget = try PTY()
        func startTeardownCase() async throws {
            try await offer()
            link.viewer.approve(teardownTarget.device)
            try await waitFor("host accepted teardown case") { link.host.phase == .forwarding }
        }
        try await startTeardownCase()
        try await ended()
        try require(link.host.status?.contains("超时") == true || link.viewer.status?.contains("超时") == true,
                    "idle timeout must terminate the bridge")
        try require(source.canReopen && teardownTarget.canReopen, "timeout releases both devices")

        try await startTeardownCase()
        link.hostAllowed = false
        try await ended()
        try require(source.canReopen && teardownTarget.canReopen, "permission revocation releases both devices")
        link.hostAllowed = true

        try await startTeardownCase()
        teardownTarget.unplug()
        try await ended()
        try require(link.viewer.status?.contains("已拔出") == true && source.canReopen, "hot unplug releases peer")

        let disconnectTarget = try PTY()
        try await offer()
        link.viewer.approve(disconnectTarget.device)
        try await waitFor("host accepted disconnect case") { link.host.phase == .forwarding }
        link.viewerPeer?.close()
        try await waitFor("desktop disconnect") { link.hostClosed && link.viewerClosed }
        try require(source.canReopen && disconnectTarget.canReopen, "disconnect releases both devices")

        let legacy = try Loopback(legacy: true)
        defer { legacy.close() }
        try await legacy.start()
        legacy.host.approve(source.device)
        try require(legacy.host.phase == .idle && source.canReopen, "legacy peer cannot open serial device")
        print("macOS serial bridge: loopback TLS, bilateral approval, binary transfer, isolation, denial, busy, timeout, revocation, unplug, stop and disconnect passed")
    }
}
