import Foundation
import Network
@_spi(MediaChecks) import QuietDeskCore

final class RelayBox<T>: @unchecked Sendable {
    private let lock = NSLock(); private var value: T
    init(_ value: T) { self.value = value }
    func read() -> T { lock.withLock { value } }
    func update(_ body: (inout T) -> Void) { lock.withLock { body(&value) } }
}
private struct RelayCheckFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
private func requireRelay(_ value: Bool, _ message: String) throws { if !value { throw RelayCheckFailure(message: message) } }
private func waitRelay(_ semaphore: DispatchSemaphore, _ message: @autoclosure () -> String, seconds: Double = 10) throws {
    if semaphore.wait(timeout: .now() + seconds) != .success {
        throw RelayCheckFailure(message: message())
    }
}
struct Fixture: Decodable {
    private enum CodingKeys: String, CodingKey { case address, accessKey }
    let address: String
    let accessKey: Data
    var authorities: [Data] = []
    var endpoint: RelayEndpoint { get throws { try RelayEndpoint(address: address) } }
}

// The host media UDP listener reuses the TCP port number on every interface. Keep the TCP listener the
// system assigned and retry only when that number is already taken for UDP, so an unrelated local
// socket cannot silently turn a check into TCP-only media.
private func startRelayHostListener(_ parameters: NWParameters, queue: DispatchQueue,
                                    accept: @escaping (NWConnection) -> Void) throws -> NWListener {
    for _ in 0..<20 {
        let listener = try NWListener(using: parameters), ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = accept
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 10) == .success, let port = listener.port else {
            listener.cancel(); throw RelayCheckFailure(message: "Synthetic desktop listener did not start")
        }
        if udpPortIsFree(port.rawValue) { return listener }
        listener.cancel()
    }
    throw RelayCheckFailure(message: "No synthetic desktop port was also free for UDP")
}

private func udpPortIsFree(_ port: UInt16) -> Bool {
    let ipv4 = socket(AF_INET, SOCK_DGRAM, 0), ipv6 = socket(AF_INET6, SOCK_DGRAM, 0)
    defer { close(ipv4); close(ipv6) }
    var any4 = sockaddr_in(), any6 = sockaddr_in6()
    any4.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); any4.sin_family = sa_family_t(AF_INET); any4.sin_port = port.bigEndian
    any6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size); any6.sin6_family = sa_family_t(AF_INET6); any6.sin6_port = port.bigEndian
    let free4 = withUnsafePointer(to: &any4) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(ipv4, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
    }
    let free6 = withUnsafePointer(to: &any6) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(ipv6, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) == 0 }
    }
    return ipv4 >= 0 && ipv6 >= 0 && free4 && free6
}

private func relayPacket(_ sequence: UInt32, idr: Bool, payloadBytes: Int = 2) -> VideoPacket {
    var size = UInt32(payloadBytes).bigEndian
    var avcc = withUnsafeBytes(of: &size) { Data($0) }
    avcc.append(contentsOf: [idr ? 0x65 : 0x41, 0x88])
    if payloadBytes > 2 { avcc.append(Data(repeating: 0xaa, count: payloadBytes - 2)) }
    return VideoPacket(sequence: sequence, sps: idr ? Data([0x67, 0x64]) : Data(), pps: idr ? Data([0x68]) : Data(), avcc: avcc)
}

private func exerciseNodeInspection(_ fixture: Fixture) throws {
    let certificate = try RelayNodeCertificate(data: fixture.authorities[0])
    let endpoint = try fixture.endpoint, deviceID = UUID()
    let expectedCapabilities: Set<String> = ["tcp", "info", "udp", "assist", "udp2", "retain", "mux1"]
    func inspect(target: UUID?, accessKey: Data) throws -> RelayNodeInspector.Info {
        let completed = DispatchSemaphore(value: 0)
        let result = RelayBox<Result<RelayNodeInspector.Info, Error>?>(nil)
        Task.detached {
            let response = await RelayNodeInspector.inspect(endpoint: endpoint, accessKey: accessKey,
                trustedCertificate: certificate, targetDeviceID: target, currentAppVersion: "0.7.56")
            result.update { $0 = response }
            completed.signal()
        }
        try waitRelay(completed, "Node inspection did not complete")
        guard let response = result.read() else { throw RelayCheckFailure(message: "Node inspection lost its response") }
        return try response.get()
    }
    let node = try inspect(target: nil, accessKey: fixture.accessKey)
    try requireRelay(node.serverVersion?.isEmpty == false && node.capabilities == expectedCapabilities && node.deviceOnline == nil,
                    "Node-only inspection lost version, capabilities or included the placeholder result")
    let before = try inspect(target: deviceID, accessKey: fixture.accessKey)
    try requireRelay(before.deviceOnline == false, "An unregistered target was treated as online")
    let registration = try RelayHostRegistration(endpoint: endpoint, accessKey: fixture.accessKey, deviceID: deviceID,
        ownerKey: PairingKey.generate().data, localPort: 9, trustedCertificate: certificate)
    let isOnline = DispatchSemaphore(value: 0)
    let registrationInfo = RelayBox<(String?, Set<String>)>((nil, []))
    registration.onServerInfo = { version, capabilities in registrationInfo.update { $0 = (version, Set(capabilities)) } }
    registration.onStatus = { if case .online = $0 { isOnline.signal() } }
    registration.start()
    defer { registration.stop() }
    try waitRelay(isOnline, "Synthetic registration never came online")
    let after = try inspect(target: deviceID, accessKey: fixture.accessKey)
    try requireRelay(after.deviceOnline == true, "An authenticated registration was treated as offline")
    let (registeredVersion, registeredCapabilities) = registrationInfo.read()
    try requireRelay(registeredVersion == node.serverVersion && registeredCapabilities == expectedCapabilities,
                    "Registration metadata differed from authenticated inspection")
    var wrongKey = fixture.accessKey
    wrongKey[wrongKey.startIndex] ^= 1
    do {
        _ = try inspect(target: deviceID, accessKey: wrongKey)
        throw RelayCheckFailure(message: "An invalid access key returned node or device metadata")
    } catch RelayServiceError.unauthorized {
        // The device lookup shares the node's access-key guard.
    }
}

enum RelayUDPCheck {
    case disabled, available, reconfigure, late, blocked, rejected
}

enum RelayLinkCheck { case enabled, legacy, unattached }

func exerciseRelay(_ fixture: Fixture, udp: RelayUDPCheck, wrongPairing: Bool = false,
                   pinned: Bool = false, testMapping: Bool = false, link: RelayLinkCheck = .enabled,
                   ticketCredentials: RelayAssistedCredentials? = nil, ticketKbps: Int? = nil) throws {
    let expectUDP = udp == .available || udp == .reconfigure || udp == .late
    let queue = DispatchQueue(label: "checks.relay.host-listener")
    let key = try PairingKey.generate(), device = ticketCredentials?.deviceID ?? UUID()
    let settings: StreamSettings
    if let ticketKbps {
        let budget = RelayTicketRateLimit.videoBudgetKbps(forTicketKbps: ticketKbps)
        let policy = try MediaQualityPolicy(hostDefault: .automaticDefault, appliedSize: (1920, 1080),
            initialRouteBitrateLimit: max(1, RelayTicketRateLimit.safeVideoMegabits(forTicketKbps: ticketKbps)),
            initialSubMegabitKbps: budget, now: 0)
        settings = policy.startingSettings(maximumMegabits: MediaQualityPolicy.relayStartingMegabits)
        try requireRelay(settings.videoKbps <= budget, "Synthetic relay settings exceeded the ticket")
    } else {
        settings = StreamSettings(longestEdge: 1920, framesPerSecond: 30, megabits: ticketCredentials == nil ? 8 : 1)
    }
    // At 195 kbps a real dense 720p IDR can take over six seconds.
    // The late case crosses the original UDP probe deadline while the
    // first TCP picture is in flight. Keep these slow cases opt-in.
    let largeFrames = ticketKbps == 250 && (udp == .reconfigure || udp == .disabled)
    let keyframeKiB = largeFrames ? 156 : (ticketKbps == 250 && udp == .late ? 96 : 32)
    let keyframeBytes = ticketCredentials == nil ? 2 : keyframeKiB * 1024
    let predictionBytes = largeFrames ? 53 * 1024 : 2
    let parameters = try MediaSecureTransport.tlsParameters(key: key, roles: MediaChannelRole.desktopRoles)
    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    let hostPort = RelayBox<UInt16>(0)
    let online = DispatchSemaphore(value: 0), localReady = DispatchSemaphore(value: 0)
    let committed = DispatchSemaphore(value: 0), predicted = DispatchSemaphore(value: 0), data = DispatchSemaphore(value: 0), closed = DispatchSemaphore(value: 0)
    let earlyData = DispatchSemaphore(value: 0), bulkBound = DispatchSemaphore(value: 0)
    let hostMedia = RelayBox<MediaSession?>(nil), viewerMedia = RelayBox<MediaSession?>(nil), peers = RelayBox<[Peer]>([])
    let errors = RelayBox<[String]>([]), states = RelayBox<[String]>([]), sequence = RelayBox<UInt32>(0), bridgePort = RelayBox<UInt16?>(nil)
    let switches = RelayBox<[MediaSwitchCause]>([])
    let bridgeInfo = RelayBox<(String?, Set<String>)>((nil, []))
    let hostAgent = RelayBox<RelayHostRegistration?>(nil), hostReady = RelayBox(false), verifiedSource = RelayBox(false)
    let shuttingDown = RelayBox(false)
    let allowed = RelayBox<PortMappingTarget?>(nil)
    let mappings = PortMappingHost { target, reply in reply(target == allowed.read()) }
    defer { mappings.stop() }
    let listener = try startRelayHostListener(parameters, queue: queue) { connection in
        let peer = Peer(connection: connection); peers.update { $0.append(peer) }
        peer.onReady = { [weak peer] in
            guard let peer else { return }
            if let role = MediaSecureTransport.negotiatedRole(on: connection), role != .control {
                if role == .portMapping { mappings.accept(peer) }
                else { hostMedia.read()?.acceptAuxiliary(peer, role: role) }
                return
            }
            hostReady.update { $0 = true }
            verifiedSource.update { $0 = hostAgent.read()?.ownsLocalEndpoint(connection.endpoint) == true }
            do {
                let media = try MediaSession.host(control: peer, key: key, port: hostPort.read(), settings: settings, relayRouting: true)
                hostMedia.update { $0 = media }
                if link != .legacy {
                    media.onRelayMediaLink = { if link == .enabled { hostAgent.read()?.attachMediaLink($0) } }
                }
                media.hostDatagramBinding = { hostAgent.read()?.datagramBinding(for: $0) }
                media.onPrepareRecovery = { $0(true) }
                media.onProduceRecoveryFrame = { [weak media] in
                    sequence.update { $0 += 1 }; media?.sendVideo(relayPacket(sequence.read(), idr: true, payloadBytes: keyframeBytes))
                }
                media.onResumeFrames = { [weak media] in
                    sequence.update { $0 += 1 }
                    media?.sendVideo(relayPacket(sequence.read(), idr: false, payloadBytes: predictionBytes))
                }
                media.onReliableData = { message in
                    if message.kind == .clipboardCancel && message.payload == Data([1, 7, 255]) { data.signal() }
                }
                peer.onMessageHandled = { message, resume in
                    if !media.receive(message), message.kind == .clipboardCancel {
                        if testMapping && message.payload == Data([0, 7, 255]) { earlyData.signal() }
                        else { errors.update { $0.append("Unexpected payload on control instead of bulk") } }
                    }
                    resume()
                }
                media.start()
            } catch { errors.update { $0.append("Host media setup failed") } }
        }
        peer.start()
    }
    hostPort.update { $0 = listener.port!.rawValue }
    let certificate = pinned ? try RelayNodeCertificate(data: fixture.authorities[0]) : nil
    let authorities = pinned ? [] : fixture.authorities
    let agent = try RelayHostRegistration(endpoint: fixture.endpoint,
        credential: ticketCredentials?.host ?? .accessKey(fixture.accessKey), deviceID: device,
        ownerKey: PairingKey.generate().data, localPort: listener.port!.rawValue, certificateAuthorities: authorities,
        trustedCertificate: certificate, leafPin: ticketCredentials?.leafPin)
    hostAgent.update { $0 = agent }
    agent.onStatus = { status in
        if case .online = status { online.signal() }
        if case .failed(let error) = status, !shuttingDown.read() { errors.update { $0.append("Registration failed: \(error.localizedDescription)") } }
    }
    agent.start()
    let bridge = try RelayViewerBridge(endpoint: fixture.endpoint,
        credential: ticketCredentials?.viewer ?? .accessKey(fixture.accessKey), deviceID: device,
        udpEnabled: udp != .disabled, certificateAuthorities: authorities, trustedCertificate: certificate, leafPin: ticketCredentials?.leafPin)
    bridge.onServerInfo = { version, capabilities in bridgeInfo.update { $0 = (version, Set(capabilities)) } }
    bridge.onReady = { port in bridgePort.update { $0 = port }; localReady.signal() }
    bridge.onClose = { error in if !shuttingDown.read() && !wrongPairing { errors.update { $0.append("Bridge failed: \(error.localizedDescription)") } } }
    bridge.onDatagramFailure = { error in
        viewerMedia.read()?.networkPathChanged()
        if !shuttingDown.read() && expectUDP { errors.update { $0.append("Datagram route failed: \(error.localizedDescription)") } }
    }
    defer {
        shuttingDown.update { $0 = true }; viewerMedia.read()?.stop(); hostMedia.read()?.stop()
        bridge.stop(); agent.stop(); peers.read().forEach { $0.close("relay synthetic check finished") }; listener.cancel()
    }
    try waitRelay(online, "Host registration did not authenticate")
    bridge.start(); try waitRelay(localReady, "Private viewer bridge did not bind")
    let viewerKey = wrongPairing ? try PairingKey.generate() : key
    let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: bridgePort.read()!)!,
        using: try MediaSecureTransport.tlsParameters(key: viewerKey, roles: [.control]))
    let client = Peer(connection: connection, handshakeTimeout: 20)
    defer { client.close("relay synthetic check finished") }
    client.onClose = { _ in closed.signal() }
    client.onReady = {
        do {
            let media = try MediaSession.viewer(control: client, key: key, host: "127.0.0.1", port: bridgePort.read()!,
                                                settings: settings, udpEnabled: udp != .disabled, relayRouting: true, relayedDatagram: true)
            media.onRelayMediaLink = { [weak bridge] in bridge?.attachMediaLink($0) }
            let started = ProcessInfo.processInfo.systemUptime
            media.onBulkChannelBound = { bulkBound.signal() }
            viewerMedia.update { $0 = media }
            media.onVideo = { frame, complete in
                if ticketCredentials != nil || (!frame.header.isIDR && frame.packet.avcc.count > 6) {
                    let bytes = frame.header.isIDR ? keyframeBytes : (ticketCredentials == nil ? 96 * 1024 : predictionBytes)
                    if frame.packet.avcc != relayPacket(frame.packet.sequence, idr: frame.header.isIDR, payloadBytes: bytes).avcc {
                        errors.update { $0.append("Relay frame payload changed") }
                    }
                }
                complete(true)
                if !frame.header.isIDR { predicted.signal() }
            }
            media.onCommitStream = { _, _ in
                if udp == .blocked && ProcessInfo.processInfo.systemUptime - started >= 3 {
                    errors.update { $0.append("First frame waited for the blocked five-second UDP probe") }
                }
                committed.signal()
            }
            media.onState = { state in states.update { $0.append(state) } }
            media.onDatagramPathRetired = { [weak bridge] in bridge?.retireDatagramPath() }
            media.onPathSwitch = { _, cause in switches.update { $0.append(cause) } }
            client.onMessageHandled = { message, resume in
                _ = media.receive(message)
                if udp == .reconfigure, message.kind == .mediaControl,
                   (try? MediaControl.read(message.payload).operation) == .offer {
                    media.suspendForConfiguration { media.resumeAfterConfiguration() }
                }
                resume()
            }
            // Before the media request, reliable data must take the control connection.
            if testMapping { media.sendReliableData(Message(.clipboardCancel, Data([0, 7, 255]))) }
            media.start()
        } catch { errors.update { $0.append("Viewer media setup failed") } }
    }
    client.start()
    if wrongPairing {
        try waitRelay(closed, "Wrong Mac pairing key was not rejected", seconds: 30)
        try requireRelay(!hostReady.read() && viewerMedia.read() == nil, "Node credentials bypassed desktop pairing")
        return
    }
    try waitRelay(committed, "Relay media never committed: \(states.read()), \(errors.read())", seconds: 12)
    try waitRelay(predicted, "Relay media did not resume its P-frame chain")
    if testMapping { try waitRelay(earlyData, "Pre-bind control payload was lost or changed") }
    // Video and bulk negotiate independently. Only the verified bulk acknowledgement
    // guarantees that the next payload exercises the auxiliary TLS connection.
    try waitRelay(bulkBound, "Relay bulk channel did not finish binding")
    viewerMedia.read()?.sendReliableData(Message(.clipboardCancel, Data([1, 7, 255])))
    try waitRelay(data, "Relay bulk channel did not preserve reliable payload")
    if let ticketKbps {
        try requireRelay(bridge.ticketRateLimitKbps == ticketKbps, "Active bridge lost the ticket ceiling")
    }
    try requireRelay(verifiedSource.read(), "Relayed host source was mistaken for an ordinary loopback client")
    let expected = expectUDP ? "中继 UDP 视频" : "TCP 视频"
    for _ in 0..<(udp == .late ? 500 : 100) where !states.read().contains(expected) { Thread.sleep(forTimeInterval: 0.01) }
    try requireRelay(states.read().contains(expected), "Wrong committed relay transport for \(udp): \(states.read()), \(switches.read())")
    let firstVideo = states.read().first { ["中继 UDP 视频", "TCP 视频", "TCP 兼容模式"].contains($0) }
    if udp == .late || udp == .blocked {
        try requireRelay(switches.read().first == .relayHandshakeTimeout,
                         "TCP started before the relay handshake timed out: \(switches.read())")
    }
    if udp == .rejected {
        try requireRelay(switches.read().first == .policy(.probeFailed),
                         "UDP lease refusal failed to trigger TCP fallback: \(switches.read())")
    } else if udp == .late {
        try requireRelay(firstVideo == "TCP 视频" && switches.read().dropFirst().first == .policy(.initialProbe),
                         "Late UDP did not replace the initial TCP fallback: \(states.read()), \(switches.read())")
    } else if expectUDP {
        try requireRelay(switches.read().first == .policy(.initialProbe) && firstVideo == expected,
                         "Healthy UDP lost the first frame to TCP: \(states.read()), \(switches.read())")
    }
    if expectUDP {
        let (version, capabilities) = bridgeInfo.read()
        try requireRelay(version?.isEmpty == false && capabilities.isSuperset(of: ["tcp", "info", "udp", "assist"]),
                         "Datagram readiness did not publish node metadata")
    }
    if udp == .available && ticketCredentials == nil {
        if link == .enabled {
            for _ in 0..<200 where bridge.peerTraffic.inProcessReceived == 0 || agent.peerTraffic.inProcessReceived == 0 {
                Thread.sleep(forTimeInterval: 0.01)
            }
            let received = bridge.peerTraffic.inProcessReceived
            let acked = agent.peerTraffic.inProcessReceived
            sequence.update { $0 += 1 }
            hostMedia.read()?.sendVideo(relayPacket(sequence.read(), idr: false, payloadBytes: 96 * 1024))
            try waitRelay(predicted, "Large in-process frame stalled")
            for _ in 0..<100 where agent.peerTraffic.inProcessReceived == acked { Thread.sleep(forTimeInterval: 0.01) }
            let count = bridge.peerTraffic.inProcessReceived - received
            try requireRelay(count >= 90 && agent.peerTraffic.inProcessReceived > acked,
                             "Frame or feedback used loopback instead of memory, received \(count) new records")
            print("RELAY memory authenticated viewer records for 96 KiB frame: \(count)")
        } else {
            if link == .unattached {
                Thread.sleep(forTimeInterval: 1.3)
                sequence.update { $0 += 1 }
                hostMedia.read()?.sendVideo(relayPacket(sequence.read(), idr: false))
                try waitRelay(predicted, "Unanswered memory probes interrupted the working DTLS channel")
            }
            try requireRelay(bridge.peerTraffic.inProcessReceived == 0 && agent.peerTraffic.inProcessReceived == 0,
                             "A legacy relay endpoint used unnegotiated records")
        }
    }
    try requireRelay(errors.read().isEmpty, "Relayed session failed: \(errors.read())")
    if testMapping {
        try exerciseIndependentMapping(fixture, device: device, key: key, allowed: allowed) {
            shuttingDown.update { $0 = true }
            client.close()
            bridge.stop()
        }
    }
}

// Run a second, mapping-only bridge against the same registered device, then close the desktop
// bridge before opening a local flow. The lease and application bytes must survive independently.
private func exerciseIndependentMapping(_ fixture: Fixture, device: UUID, key: PairingKey,
                                        allowed: RelayBox<PortMappingTarget?>, closeDesktop: () -> Void) throws {
    let queue = DispatchQueue(label: "checks.relay.mapped-service")
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    let request = Data("mapping request".utf8), reply = Data("approved service response".utf8)
    let service = try startRelayHostListener(parameters, queue: queue) { socket in
        socket.start(queue: queue)
        socket.receive(minimumIncompleteLength: request.count, maximumLength: request.count) { bytes, _, _, _ in
            guard bytes == request else { socket.cancel(); return }
            socket.send(content: reply, contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { _ in socket.cancel() })
        }
    }
    defer { service.cancel() }
    let target = try PortMappingTarget(host: "127.0.0.1", port: service.port!.rawValue)
    allowed.update { $0 = target }
    let bridge = try RelayViewerBridge(endpoint: fixture.endpoint, accessKey: fixture.accessKey, deviceID: device,
                                       udpEnabled: false, certificateAuthorities: fixture.authorities)
    let localReady = DispatchSemaphore(value: 0), bridgePort = RelayBox<UInt16>(0)
    bridge.onReady = { port in bridgePort.update { $0 = port }; localReady.signal() }
    bridge.start(); defer { bridge.stop() }
    try waitRelay(localReady, "Independent relay bridge did not bind")
    let mapping = try PortMappingViewer(host: "127.0.0.1", port: bridgePort.read(), key: key,
                                        target: target, localPort: 0, traffic: PortMappingTraffic())
    let listening = DispatchSemaphore(value: 0), localPort = RelayBox<UInt16>(0)
    mapping.onState = { state in
        if case .listening(let port, _) = state { localPort.update { $0 = port }; listening.signal() }
    }
    mapping.start(); defer { mapping.stop() }
    try waitRelay(listening, "Mapping lease failed through Go relay")
    closeDesktop()
    let socket = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: localPort.read())!, using: .tcp)
    let finished = DispatchSemaphore(value: 0), response = RelayBox<Data?>(nil)
    socket.start(queue: queue); defer { socket.cancel() }
    socket.send(content: request, completion: .contentProcessed { _ in })
    socket.receive(minimumIncompleteLength: reply.count, maximumLength: reply.count) { bytes, _, _, _ in
        response.update { $0 = bytes }; finished.signal()
    }
    try waitRelay(finished, "Independent mapped service did not respond after desktop disconnect")
    try requireRelay(response.read() == reply, "Relay mapping lost application data")
}

// Uses real inner TLS/DTLS and the real node, with fake video and no capture/input injection.
private func exerciseMixedRelay(_ fixture: Fixture, drop: Bool, blocked: Bool = false, cancelCandidate: Bool = false, decoderFailure: Bool = false) throws {
    let queue = DispatchQueue(label: "checks.relay.mixed-host")
    let key = try PairingKey.generate(), device = UUID()
    let settings = StreamSettings(longestEdge: 1920, framesPerSecond: 30, megabits: 8)
    let parameters = try MediaSecureTransport.tlsParameters(key: key, roles: MediaChannelRole.desktopRoles)
    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    let hostPort = RelayBox<UInt16>(0)
    let online = DispatchSemaphore(value: 0), proxyReady = DispatchSemaphore(value: 0)
    let committed = DispatchSemaphore(value: 0), relayed = DispatchSemaphore(value: 0), requested = DispatchSemaphore(value: 0)
    let hostCommitted = DispatchSemaphore(value: 0)
    let fallback = DispatchSemaphore(value: 0), inputDone = DispatchSemaphore(value: 0)
    let host = RelayBox<MediaSession?>(nil), viewer = RelayBox<MediaSession?>(nil), peers = RelayBox<[Peer]>([])
    let agentBox = RelayBox<RelayHostRegistration?>(nil), bridgeBox = RelayBox<RelayViewerBridge?>(nil)
    let controls = RelayBox(0), sequence = RelayBox<UInt32>(0), requests = RelayBox(0), commits = RelayBox(0)
    let inputs = RelayBox<[UInt8]>([]), states = RelayBox<[String]>([]), shuttingDown = RelayBox(false)
    let held = RelayBox<((MediaSession.DatagramEndpoint?) -> Void)?>(nil)
    let listener = try startRelayHostListener(parameters, queue: queue) { connection in
        let peer = Peer(connection: connection); peers.update { $0.append(peer) }
        peer.onReady = { [weak peer] in
            guard let peer else { return }
            if let role = MediaSecureTransport.negotiatedRole(on: connection), role != .control {
                host.read()?.acceptAuxiliary(peer, role: role); return
            }
            controls.update { $0 += 1 }
            do {
                let media = try MediaSession.host(control: peer, key: key, port: hostPort.read(), settings: settings, relayRouting: true)
                host.update { $0 = media }
                media.onRelayMediaLink = { agentBox.read()?.attachMediaLink($0) }
                media.hostDatagramBinding = { agentBox.read()?.datagramBinding(for: $0) }
                media.onPrepareRecovery = { $0(true) }
                media.onProduceRecoveryFrame = { [weak media] in
                    sequence.update { $0 += 1 }; media?.sendVideo(relayPacket(sequence.read(), idr: true))
                }
                media.onResumeFrames = { hostCommitted.signal() }
                peer.onMessageHandled = { message, resume in
                    if message.kind == .input, let value = message.payload.first {
                        inputs.update { $0.append(value) }; if inputs.read().count == 100 { inputDone.signal() }
                    } else { _ = media.receive(message) }
                    resume()
                }
                media.start()
            } catch { peer.close("Synthetic mixed media setup failed") }
        }
        peer.start()
    }
    hostPort.update { $0 = listener.port!.rawValue }
    let certificate = try RelayNodeCertificate(data: fixture.authorities[0])
    let agent = try RelayHostRegistration(endpoint: fixture.endpoint, accessKey: fixture.accessKey, deviceID: device,
        ownerKey: PairingKey.generate().data, localPort: listener.port!.rawValue, trustedCertificate: certificate)
    agentBox.update { $0 = agent }
    agent.onStatus = { if case .online = $0 { online.signal() } }
    agent.start()
    let proxy = try RelayOpaqueProxy(target: listener.port!.rawValue)
    proxy.onReady = { proxyReady.signal() }; proxy.start()
    defer {
        shuttingDown.update { $0 = true }; viewer.read()?.stop(); host.read()?.stop(); agent.stop()
        bridgeBox.read()?.stop(); proxy.stop(); peers.read().forEach { $0.close() }; listener.cancel()
    }
    try waitRelay(online, "Mixed host did not register")
    try waitRelay(proxyReady, "Mixed direct proxy did not bind")
    let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: proxy.port!)!,
        using: try MediaSecureTransport.tlsParameters(key: key, roles: [.control]))
    let client = Peer(connection: connection)
    defer { client.close() }
    client.onReady = {
        do {
            let media = try MediaSession.viewer(control: client, key: key, host: "127.0.0.1", port: proxy.port!, settings: settings, relayRouting: true)
            viewer.update { $0 = media }
            media.onVideo = { frame, complete in
                // A received frame whose decoder stalls is compute failure, not delivery failure.
                if decoderFailure, !frame.header.isIDR { return }
                complete(true)
            }
            media.onCommitStream = { _, _ in commits.update { $0 += 1 }; committed.signal() }
            media.onState = { state in
                states.update { $0.append(state) }
                if state == "中继 UDP 视频" { relayed.signal() }
            }
            media.onReliablePathFailure = { fallback.signal() }
            media.onRelayMediaLink = { bridgeBox.read()?.attachMediaLink($0) }
            media.prepareAlternateDatagramPath = { [weak media] complete in
                requests.update { $0 += 1 }; requested.signal()
                if cancelCandidate { held.update { $0 = complete }; return }
                do {
                    let bridge = try RelayViewerBridge(endpoint: fixture.endpoint, accessKey: fixture.accessKey, deviceID: device,
                        trustedCertificate: certificate)
                    bridgeBox.update { $0 = bridge }
                    bridge.onReady = { [weak bridge] port in
                        complete(MediaSession.DatagramEndpoint(host: "127.0.0.1", port: port, retire: { [weak bridge] in bridge?.retireDatagramPath() }))
                    }
                    bridge.onClose = { _ in complete(nil) }
                    bridge.onDatagramFailure = { [weak media] _ in if !shuttingDown.read() { media?.networkPathChanged() } }
                    bridge.start()
                } catch { complete(nil) }
            }
            client.onMessageHandled = { message, resume in _ = media.receive(message); resume() }
            media.start()
        } catch { client.close("Synthetic mixed viewer setup failed") }
    }
    client.start()
    try waitRelay(committed, "Direct TCP never committed before testing its failure", seconds: 12)
    try waitRelay(hostCommitted, "Host did not finish its direct TCP commit")
    try requireRelay(states.read().contains("TCP 视频") && requests.read() == 0, "Healthy direct fallback contacted relay")
    if drop {
        proxy.dropVideo()
        sequence.update { $0 += 1 }; host.read()?.sendVideo(relayPacket(sequence.read(), idr: false))
        try waitRelay(requested, "Actual reliable delivery failure did not request an alternate", seconds: 10)
        if cancelCandidate {
            viewer.read()?.stop()
            Thread.sleep(forTimeInterval: 0.2)
            let before = commits.read()
            held.read()?(MediaSession.DatagramEndpoint(host: "127.0.0.1", port: 9))
            Thread.sleep(forTimeInterval: 0.3)
            try requireRelay(commits.read() == before && requests.read() == 1, "Late candidate resurrected stopped media")
            return
        }
        if blocked {
            try waitRelay(fallback, "Failed direct and relay video never reached bounded reliable fallback", seconds: 25)
            try requireRelay(commits.read() == 1 && !states.read().contains("中继 UDP 视频"), "Unusable candidate replaced the old image")
        } else {
            try waitRelay(relayed, "Direct control did not migrate its video to relay UDP: \(states.read())", seconds: 20)
            try requireRelay(proxy.droppedRecords > 0 && requests.read() == 1, "Mixed test did not exercise a real bounded alternate")
            host.read()?.setPaused(true); viewer.read()?.setPaused(true)
            Thread.sleep(forTimeInterval: 1.3)
            host.read()?.setPaused(false); viewer.read()?.setPaused(false)
            try waitRelay(relayed, "Relay video did not recover after pause: \(states.read().suffix(6))", seconds: 10)
            // A closed alternate route is forgotten, so the next reliable failure can prepare a new one.
            bridgeBox.read()?.stop(); viewer.read()?.alternateDatagramPathClosed()
            try waitRelay(requested, "A closed relay route was never prepared again: \(states.read())", seconds: 15)
            try requireRelay(requests.read() == 2, "A closed relay route did not allow exactly one new preparation")
        }
    } else {
        if decoderFailure {
            sequence.update { $0 += 1 }; host.read()?.sendVideo(relayPacket(sequence.read(), idr: false))
            try waitRelay(committed, "A stalled decoder did not recover its reference chain", seconds: 10)
        }
        Thread.sleep(forTimeInterval: 6)
        try requireRelay(requests.read() == 0 && commits.read() == (decoderFailure ? 2 : 1), "Static or compute-limited media switched network routes")
    }
    for value in UInt8(0)..<UInt8(100) { client.send(Message(.input, Data([value]))) }
    try waitRelay(inputDone, "Direct control stopped responding while video was recovering")
    try requireRelay(inputs.read() == Array(UInt8(0)..<UInt8(100)) && controls.read() == 1,
                     "Video route change duplicated input or rebuilt the control peer")
}

private struct CandidateExchange: Equatable {
    let id: Data
    let candidates: [RelayCandidate]

    var advertisesDistinctPorts: Bool {
        Dictionary(grouping: candidates, by: \.address).values.contains { Set($0.map(\.port)).count > 1 }
    }
}

// The node-assisted case advertises only node-observed loopback mappings. The hot-enable case starts
// with assistance absent on the lease and exchanges real interface candidates over desktop TLS.
struct RelayAssistedCredentials {
    let host: RelayAccessCredential
    let viewer: RelayAccessCredential
    let deviceID: UUID
    let leafPin: RelayLeafPin?
}

func exerciseAssistedRelay(_ fixture: Fixture, hotEnable: Bool = false,
                           ticketCredentials: RelayAssistedCredentials? = nil) throws {
    let queue = DispatchQueue(label: "checks.relay.assisted-host")
    let key = try PairingKey.generate(), device = ticketCredentials?.deviceID ?? UUID()
    let settings = StreamSettings(longestEdge: 1920, framesPerSecond: 30, megabits: 8)
    let parameters = try MediaSecureTransport.tlsParameters(key: key, roles: MediaChannelRole.desktopRoles)
    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    let hostPort = RelayBox<UInt16>(0), bridgePort = RelayBox<UInt16?>(nil)
    let online = DispatchSemaphore(value: 0), localReady = DispatchSemaphore(value: 0), committed = DispatchSemaphore(value: 0)
    let frames = DispatchSemaphore(value: 0), viewerDirect = DispatchSemaphore(value: 0), hostDirect = DispatchSemaphore(value: 0)
    let viewerRelay = DispatchSemaphore(value: 0), hostRelay = DispatchSemaphore(value: 0)
    let receivedHostCandidates = DispatchSemaphore(value: 0), receivedViewerCandidates = DispatchSemaphore(value: 0)
    let hostRelayedTraffic = DispatchSemaphore(value: 0)
    let hostOffer = RelayBox<CandidateExchange?>(nil), viewerOffer = RelayBox<CandidateExchange?>(nil)
    let hostReceived = RelayBox<CandidateExchange?>(nil), viewerReceived = RelayBox<CandidateExchange?>(nil)
    let viewerPath = RelayBox(RelayPeerPathState.relay), hostPath = RelayBox(RelayPeerPathState.relay)
    let viewerPathDiagnostic = RelayBox<RelayPeerPathDiagnostic?>(nil)
    let hostPathDiagnostic = RelayBox<RelayPeerPathDiagnostic?>(nil)
    let onlineCount = RelayBox(0), bindingAttempts = RelayBox(0), recoveredBinding = RelayBox(false)
    let hostMedia = RelayBox<MediaSession?>(nil), viewerMedia = RelayBox<MediaSession?>(nil), peers = RelayBox<[Peer]>([])
    let errors = RelayBox<[String]>([]), states = RelayBox<[String]>([]), sequence = RelayBox<UInt32>(0), shuttingDown = RelayBox(false)
    let hostAgent = RelayBox<RelayHostRegistration?>(nil)
    let listener = try startRelayHostListener(parameters, queue: queue) { connection in
        let peer = Peer(connection: connection); peers.update { $0.append(peer) }
        peer.onReady = { [weak peer] in
            guard let peer else { return }
            if let role = MediaSecureTransport.negotiatedRole(on: connection), role != .control {
                hostMedia.read()?.acceptAuxiliary(peer, role: role); return
            }
            do {
                let media = try MediaSession.host(control: peer, key: key, port: hostPort.read(), settings: settings,
                                                  relayRouting: hotEnable)
                media.onRelayMediaLink = { hostAgent.read()?.attachMediaLink($0) }
                media.hostDatagramBinding = { endpoint in
                    if hotEnable {
                        bindingAttempts.update { $0 += 1 }
                        // Force the accepted DTLS peer to miss the first route lookup.
                        if bindingAttempts.read() == 1 { return nil }
                    }
                    let binding = hostAgent.read()?.datagramBinding(for: endpoint)
                    if hotEnable, binding != nil { recoveredBinding.update { $0 = true } }
                    return binding
                }
                if hotEnable {
                    media.onDatagramChannelTraffic = { relayed, _, received in
                        if relayed && received > 0 { hostRelayedTraffic.signal() }
                    }
                    media.onPeerAssistCapability = { endpoint, supported in
                        hostAgent.read()?.setPeerControlSupported(supported, for: endpoint)
                    }
                    media.onPeerAssistCandidates = { id, candidates in
                        let exchange = CandidateExchange(id: id, candidates: candidates)
                        hostReceived.update { $0 = exchange }
                        hostAgent.read()?.receiveDirectPeerCandidates(datagramID: id, candidates: candidates)
                        receivedViewerCandidates.signal()
                    }
                }
                media.onPrepareRecovery = { $0(true) }
                media.onProduceRecoveryFrame = { [weak media] in
                    sequence.update { $0 += 1 }; media?.sendVideo(relayPacket(sequence.read(), idr: true))
                }
                media.onResumeFrames = { [weak media] in
                    sequence.update { $0 += 1 }; media?.sendVideo(relayPacket(sequence.read(), idr: false))
                }
                hostMedia.update { $0 = media }
                peer.onMessageHandled = { message, resume in _ = media.receive(message); resume() }
                media.start()
            } catch { errors.update { $0.append("Host media setup failed") } }
        }
        peer.start()
    }
    hostPort.update { $0 = listener.port!.rawValue }
    let agent = try RelayHostRegistration(endpoint: fixture.endpoint, credential: ticketCredentials?.host ?? .accessKey(fixture.accessKey),
        deviceID: device, ownerKey: PairingKey.generate().data, localPort: listener.port!.rawValue,
        certificateAuthorities: fixture.authorities, leafPin: ticketCredentials?.leafPin,
        peerAssist: hotEnable ? .off : .on, peerInterfaceCandidates: hotEnable)
    hostAgent.update { $0 = agent }
    agent.onStatus = { status in
        if case .online = status {
            onlineCount.update { $0 += 1 }
            online.signal()
        }
        if case .failed(let error) = status, !shuttingDown.read() {
            errors.update { $0.append("Registration failed: \(error.localizedDescription)") }
        }
    }
    agent.onPeerPathDiagnostic = { value in hostPathDiagnostic.update { $0 = value } }
    agent.onPeerPath = { state in
        hostPath.update { $0 = state }
        if case .direct = state { hostDirect.signal() } else if state == .relay { hostRelay.signal() }
    }
    agent.start()
    let bridge = try RelayViewerBridge(endpoint: fixture.endpoint, credential: ticketCredentials?.viewer ?? .accessKey(fixture.accessKey),
        deviceID: device, certificateAuthorities: fixture.authorities, leafPin: ticketCredentials?.leafPin,
        peerAssist: .on, peerInterfaceCandidates: hotEnable)
    bridge.onReady = { port in bridgePort.update { $0 = port }; localReady.signal() }
    bridge.onClose = { error in if !shuttingDown.read() { errors.update { $0.append("Bridge failed: \(error.localizedDescription)") } } }
    bridge.onDatagramFailure = { error in
        if !shuttingDown.read() { errors.update { $0.append("Datagram route failed: \(error.localizedDescription)") } }
    }
    bridge.onPeerPathDiagnostic = { value in viewerPathDiagnostic.update { $0 = value } }
    bridge.onPeerPath = { state in
        viewerPath.update { $0 = state }
        if case .direct = state { viewerDirect.signal() } else if state == .relay { viewerRelay.signal() }
    }
    if hotEnable {
        agent.onDirectCandidates = { id, candidates in
            hostOffer.update { $0 = CandidateExchange(id: id, candidates: candidates) }
            hostMedia.read()?.sendPeerAssistCandidates(datagramID: id, candidates: candidates)
        }
        bridge.onDirectCandidates = { id, candidates in
            viewerOffer.update { $0 = CandidateExchange(id: id, candidates: candidates) }
            viewerMedia.read()?.sendPeerAssistCandidates(datagramID: id, candidates: candidates)
        }
    }
    defer {
        shuttingDown.update { $0 = true }; viewerMedia.read()?.stop(); hostMedia.read()?.stop()
        bridge.stop(); agent.stop(); peers.read().forEach { $0.close("relay synthetic check finished") }; listener.cancel()
    }
    try waitRelay(online, "Host registration did not authenticate")
    bridge.start(); try waitRelay(localReady, "Private viewer bridge did not bind")
    let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: bridgePort.read()!)!,
        using: try MediaSecureTransport.tlsParameters(key: key, roles: [.control]))
    let client = Peer(connection: connection, handshakeTimeout: 20)
    defer { client.close("relay synthetic check finished") }
    client.onReady = {
        do {
            let media = try MediaSession.viewer(control: client, key: key, host: "127.0.0.1", port: bridgePort.read()!,
                                                settings: settings, relayRouting: hotEnable, relayedDatagram: true)
            media.onVideo = { frame, complete in complete(true); if !frame.header.isIDR { frames.signal() } }
            media.onCommitStream = { _, _ in committed.signal() }
            media.onState = { state in states.update { $0.append(state) } }
            media.onRelayMediaLink = { [weak bridge] in bridge?.attachMediaLink($0) }
            media.onRelayedDatagramAuthenticated = { endpoint, secret in
                bridge.enablePeerAssist(secret: secret, for: endpoint)
            }
            if hotEnable {
                media.onPeerAssistCapability = { endpoint, supported in bridge.setPeerControlSupported(supported, for: endpoint) }
                media.onPeerAssistCandidates = { id, candidates in
                    let exchange = CandidateExchange(id: id, candidates: candidates)
                    viewerReceived.update { $0 = exchange }
                    bridge.receiveDirectPeerCandidates(datagramID: id, candidates: candidates)
                    receivedHostCandidates.signal()
                }
            }
            viewerMedia.update { $0 = media }
            client.onMessageHandled = { message, resume in _ = media.receive(message); resume() }
            media.start()
        } catch { errors.update { $0.append("Viewer media setup failed") } }
    }
    client.start()
    try waitRelay(committed, "Assisted relay media never committed: \(states.read()), \(errors.read())", seconds: 15)
    try waitRelay(frames, "Relay media did not resume its P-frame chain")
    if hotEnable {
        try requireRelay(bridge.peerTraffic.snapshot.relayed > 0 && states.read().contains("中继 UDP 视频"),
                         "The lease did not carry relayed UDP before hot-enabling assistance: \(states.read())")
        try requireRelay(recoveredBinding.read(), "DTLS verification did not recover the missed host route binding")
        try waitRelay(hostRelayedTraffic, "Host inbound UDP kept the direct classification after rebinding", seconds: 5)
        try waitRelay(receivedViewerCandidates, "The host did not receive the viewer's control-channel candidates")
        agent.setPeerAssistMode(.on)
        try waitRelay(receivedHostCandidates, "The viewer did not receive the host's control-channel candidates")
        guard let host = hostOffer.read(), let viewer = viewerOffer.read() else {
            throw RelayCheckFailure(message: "Local candidate exchange was incomplete")
        }
        try requireRelay(host.id.count == 16 && host.id == viewer.id && viewerReceived.read() == host && hostReceived.read() == viewer,
                         "Desktop control changed the authenticated lease or its candidates")
        try requireRelay(host.advertisesDistinctPorts && viewer.advertisesDistinctPorts,
                         "The physical interface did not advertise separate bound and main socket ports")
    }
    try waitRelay(viewerDirect, "Viewer never moved its relay lease onto the punched path. "
        + "Viewer \(viewerPath.read()) (\(String(describing: viewerPathDiagnostic.read()))), "
        + "host \(hostPath.read()) (\(String(describing: hostPathDiagnostic.read()))), media \(states.read()), errors \(errors.read())")
    try waitRelay(hostDirect, "Host never followed the viewer's nomination", seconds: 5)
    if hotEnable {
        try requireRelay(viewerPath.read() == .direct(.host) && hostPath.read() == .direct(.host),
                         "The lease without node assistance did not select a host candidate")
        try requireRelay(onlineCount.read() == 1, "Hot enable replaced the active host registration")
    }
    Thread.sleep(forTimeInterval: 0.3)
    func deliver(_ count: Int) throws {
        for _ in 0..<count {
            sequence.update { $0 += 1 }
            hostMedia.read()?.sendVideo(relayPacket(sequence.read(), idr: false))
            try waitRelay(frames, "Video stopped after the outer path changed: \(states.read())", seconds: 5)
        }
    }
    let mark = states.read().count, before = bridge.peerTraffic.snapshot
    let directRecords = bridge.peerTraffic.inProcessReceived
    try deliver(5)
    try requireRelay(bridge.peerTraffic.inProcessReceived >= directRecords + 5, "Punched video reverted to loopback")
    let after = bridge.peerTraffic.snapshot
    try requireRelay(after.direct > before.direct && after.relayed == before.relayed,
                     "Video still used the node after punching: \(before) -> \(after)")
    bridge.setPeerAssistMode(.off)
    try waitRelay(viewerRelay, "Turning assistance off did not return the viewer to the relay")
    try waitRelay(hostRelay, "The host kept sending directly after the viewer turned assistance off")
    let relayed = bridge.peerTraffic.snapshot.relayed
    let relayRecords = bridge.peerTraffic.inProcessReceived
    try deliver(3)
    try requireRelay(bridge.peerTraffic.inProcessReceived >= relayRecords + 3, "Return to relay lost the in-process binding")
    try requireRelay(bridge.peerTraffic.snapshot.relayed > relayed, "Video did not return to the node")
    try requireRelay(!states.read().dropFirst(mark).contains { $0.contains("TCP") }, "Path changes pushed media off UDP: \(states.read())")
    try requireRelay(errors.read().isEmpty, "Assisted session failed: \(errors.read())")
    if hotEnable {
        shuttingDown.update { $0 = true }
        client.close("relay synthetic check finished")
        bridge.stop()
        try waitRelay(online, "The pending host registration did not reconnect after the active tunnels closed")
        try requireRelay(onlineCount.read() == 2, "The host did not reconnect exactly once after its tunnels drained")
    }
}

private func rejectedRelay(_ fixture: Fixture, wrongKey: Bool) throws {
    let bridge = try RelayViewerBridge(endpoint: fixture.endpoint,
        accessKey: wrongKey ? PairingKey.generate().data : fixture.accessKey, deviceID: UUID(), certificateAuthorities: fixture.authorities)
    let ready = DispatchSemaphore(value: 0), rejected = DispatchSemaphore(value: 0), port = RelayBox<UInt16?>(nil), error = RelayBox<Error?>(nil)
    bridge.onReady = { value in port.update { $0 = value }; ready.signal() }
    bridge.onClose = { value in error.update { $0 = value }; rejected.signal() }
    bridge.start(); defer { bridge.stop() }
    try waitRelay(ready, "Rejected-node fixture could not bind its local bridge")
    let local = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port.read()!)!, using: .tcp)
    local.start(queue: DispatchQueue(label: "checks.relay.rejected-local")); defer { local.cancel() }
    try waitRelay(rejected, "Node authentication/offline failure had no explicit response")
    let expected: RelayServiceError = wrongKey ? .unauthorized : .offline
    try requireRelay(error.read() as? RelayServiceError == expected, "Node failure was misclassified")
}

/// The host reaches the node through a proxy that can cut its connections; the viewer connects directly.
private func exerciseSessionResume(_ fixture: Fixture) throws {
    let queue = DispatchQueue(label: "checks.relay.session-resume")
    let proxy = try RelayOpaqueProxy(target: fixture.endpoint.port)
    let listening = DispatchSemaphore(value: 0)
    proxy.onReady = { listening.signal() }
    proxy.start(); defer { proxy.stop() }
    try waitRelay(listening, "Session proxy did not start")
    let endpoint = try RelayEndpoint(address: "tls://127.0.0.1:\(proxy.port!)")
    let certificate = try RelayNodeCertificate(data: fixture.authorities[0])

    // The desktop side of each circuit keeps what it receives and answers once the payload is complete.
    let payload = Data((0..<600_000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 8) })
    let desktops = RelayBox<[NWConnection]>([]), arrived = RelayBox<[Data]>([])
    let greeted = DispatchSemaphore(value: 0), answered = DispatchSemaphore(value: 0)
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    let listener = try NWListener(using: parameters)
    let bound = DispatchSemaphore(value: 0)
    listener.stateUpdateHandler = { if case .ready = $0 { bound.signal() } }
    listener.newConnectionHandler = { connection in
        var slot = 0
        desktops.update { $0.append(connection) }
        arrived.update { $0.append(Data()); slot = $0.count - 1 }
        let index = slot
        func read() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, error in
                guard error == nil, let data, !data.isEmpty else { return }
                var total = 0
                arrived.update { $0[index].append(data); total = $0[index].count }
                if total == 6 { greeted.signal() }
                if total == 6 + payload.count {
                    connection.send(content: Data("after!".utf8), completion: .contentProcessed { _ in })
                }
                read()
            }
        }
        connection.start(queue: queue); read()
    }
    listener.start(queue: queue); defer { listener.cancel(); desktops.read().forEach { $0.cancel() } }
    try waitRelay(bound, "Session desktop listener did not bind")

    let device = UUID(), online = DispatchSemaphore(value: 0), ownerKey = try PairingKey.generate().data
    let host = try RelayHostRegistration(endpoint: endpoint, accessKey: fixture.accessKey, deviceID: device,
        ownerKey: ownerKey, localPort: listener.port!.rawValue, trustedCertificate: certificate)
    host.onStatus = { if case .online = $0 { online.signal() } }
    host.start(); defer { host.stop() }
    try waitRelay(online, "Session host did not register")

    let bridge = try RelayViewerBridge(endpoint: fixture.endpoint, accessKey: fixture.accessKey, deviceID: device,
        udpEnabled: false, trustedCertificate: certificate)
    let ready = DispatchSemaphore(value: 0), bridgePort = RelayBox<UInt16>(0)
    bridge.onReady = { port in bridgePort.update { $0 = port }; ready.signal() }
    bridge.start(); defer { bridge.stop() }
    try waitRelay(ready, "Session bridge did not bind")

    var viewers: [NWConnection] = []
    defer { viewers.forEach { $0.cancel() } }
    for _ in 0..<2 {
        let viewer = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: bridgePort.read())!, using: .tcp)
        viewer.start(queue: queue); viewers.append(viewer)
        viewer.send(content: Data("before".utf8), completion: .contentProcessed { _ in })
        try waitRelay(greeted, "A circuit accepted on the session carried no data")
    }
    // The registration's own connection, a session for the first circuit and one for the circuit hinted as bulk.
    try requireRelay(proxy.acceptedConnections == 3, "The bulk circuit did not get a session of its own: \(proxy.acceptedConnections)")

    proxy.cut()
    for viewer in viewers {
        // More than one window, written while the host has no connection to the node.
        viewer.send(content: payload, completion: .contentProcessed { _ in })
        var reply = Data()
        func read() {
            viewer.receive(minimumIncompleteLength: 1, maximumLength: 64) { data, _, _, error in
                guard error == nil, let data else { return }
                reply.append(data)
                if reply.count >= 6 { answered.signal() } else { read() }
            }
        }
        read()
    }
    for _ in viewers { try waitRelay(answered, "A circuit did not survive the cut connection", seconds: 20) }
    try requireRelay(arrived.read().allSatisfy { Data($0.dropFirst(6)) == payload }, "Bytes were lost, repeated or reordered across the resume")
    try waitRelay(online, "Session host did not register again", seconds: 20)
    // One connection resumed each session; the new registration is a stream on the first.
    try requireRelay(proxy.acceptedConnections == 5, "Recovery opened \(proxy.acceptedConnections - 3) connections instead of two")

    // Stopping releases the registration at once; the node would otherwise hold it for its grace.
    host.stop()
    let again = try RelayHostRegistration(endpoint: endpoint, accessKey: fixture.accessKey, deviceID: device,
        ownerKey: ownerKey, localPort: listener.port!.rawValue, trustedCertificate: certificate)
    let restarted = DispatchSemaphore(value: 0)
    again.onStatus = { if case .online = $0 { restarted.signal() } }
    again.start(); defer { again.stop() }
    try waitRelay(restarted, "A stopped host kept its registration on the node", seconds: 4)
}

#if !RELAY_TICKET_CHECKS
@main private struct RelayInteropChecks {
    static func main() {
        var passed = 0, failed = 0
        do {
            let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
            var fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: directory.appendingPathComponent("fixture.json")))
            fixture.authorities = [try Data(contentsOf: directory.appendingPathComponent("certificate.der"))]
            func run(_ name: String, _ body: () throws -> Void) {
                do { try body(); passed += 1; print("PASS \(name)") }
                catch { failed += 1; print("FAIL \(name): \(error)") }
            }
            run("Host prefers a consistently faster relay and ignores marginal or lossy samples") {
                let primary = RelayNodeProbe.Measurement(milliseconds: 100, attempts: 2, failures: 0)
                for (ms, failures, expected) in [(40.0, 0, true), (80.0, 0, false), (20.0, 1, false)] {
                    let sample = RelayNodeProbe.Measurement(milliseconds: ms, attempts: 2, failures: failures)
                    try requireRelay(RelayNodeProbe.prefersAlternative(to: primary, alternative: sample) == expected,
                                     "Unexpected host relay selection")
                }
            }
            run("Required and unavailable relay proxies publish only TCP, independent scopes preserve UDP") {
                defer { OutboundProxyRouting.configure { _ in nil } }
                let proxy = try OutboundProxy(kind: .connect, host: "127.0.0.1", port: 8080)
                for mode in [0, 1, 2] {
                    OutboundProxyRouting.configure { scope in
                        if mode == 2 && scope == .relay { throw OutboundProxy.Failure.configuration }
                        return scope == (mode == 0 ? .account : .relay) ? proxy : nil
                    }
                    let bridge = try RelayViewerBridge(endpoint: fixture.endpoint, accessKey: fixture.accessKey, deviceID: UUID())
                    defer { bridge.stop() }
                    let ready = DispatchSemaphore(value: 0)
                    bridge.onReady = { _ in ready.signal() }
                    bridge.start(); try waitRelay(ready, "Proxy test bridge did not bind")
                    try requireRelay(bridge.datagramsAvailable == (mode == 0), "Incorrect proxy datagram policy")
                }
            }
            if CommandLine.arguments.contains("--mixed") {
                run("Healthy direct TCP and static media never contact a configured relay") { try exerciseMixedRelay(fixture, drop: false) }
                run("Delivery failure migrates video to relay DTLS without rebuilding control or duplicating input") { try exerciseMixedRelay(fixture, drop: true) }
                run("A stalled decoder does not turn into a false network relay trial") { try exerciseMixedRelay(fixture, drop: false, decoderFailure: true) }
                run("Late alternate readiness cannot resurrect cancelled media") { try exerciseMixedRelay(fixture, drop: true, cancelCandidate: true) }
            } else if CommandLine.arguments.contains("--mixed-blocked") {
                run("Failed direct TCP and blocked relay UDP preserve the old frame and request bounded reliable fallback") { try exerciseMixedRelay(fixture, drop: true, blocked: true) }
            } else if CommandLine.arguments.contains("--udp-blocked") {
                run("Blocked relay UDP still commits independent end-to-end TCP video and reliable bulk") { try exerciseRelay(fixture, udp: .blocked, pinned: true) }
            } else if CommandLine.arguments.contains("--ipv6-udp") {
                run("An IPv4 UDP blackhole falls back to the IPv6 node for relayed DTLS and peer assistance") {
                    try exerciseAssistedRelay(fixture)
                }
            } else if CommandLine.arguments.contains("--private-udp-port") {
                run("A private node listen port cannot redirect public-endpoint DTLS forwarding") { try exerciseRelay(fixture, udp: .available, pinned: true) }
            } else {
            run("Authenticated relay inspection reads node version and capabilities and follows device registration") {
                try exerciseNodeInspection(fixture)
            }
            run("A host's requests share one session that resumes on a new connection without losing bytes") {
                try exerciseSessionResume(fixture)
            }
            run("A stalled relay reader gets bounded grace without losing its missing-response timeout") {
                let queue = DispatchQueue(label: "checks.relay.stalled-read")
                let channel = try RelayTLSChannel(endpoint: fixture.endpoint, queue: queue,
                    certificateAuthorities: fixture.authorities)
                let ready = DispatchSemaphore(value: 0), closed = DispatchSemaphore(value: 0)
                let failure = RelayBox<Error?>(nil)
                channel.onReady = { ready.signal() }
                channel.onClose = { error in failure.update { $0 = error }; closed.signal() }
                channel.start(); defer { channel.close() }
                try waitRelay(ready, "Relay TLS did not become ready")
                channel.readMessage(timeout: 0.5) { _ in }
                let resumed = DispatchSemaphore(value: 0)
                queue.async { Thread.sleep(forTimeInterval: 1.5); resumed.signal() }
                try waitRelay(resumed, "Reader queue did not resume")
                try requireRelay(closed.wait(timeout: .now() + 0.15) == .timedOut, "Reader expired immediately after local stall")
                try waitRelay(closed, "Reader grace masked a missing reply", seconds: 2)
                try requireRelay(failure.read() as? RelayTransportError == .timeout, "Missing reply lost timeout classification")
            }
            run("A TLS handshake interrupted by the network retries and registers the same host without restart") {
                let proxy = try RelayOpaqueProxy(target: fixture.endpoint.port, abortFirstHandshake: true)
                let listening = DispatchSemaphore(value: 0), online = DispatchSemaphore(value: 0)
                let attempts = RelayBox(0), failures = RelayBox<[RelayTransportError]>([])
                proxy.onReady = { listening.signal() }
                proxy.start(); defer { proxy.stop() }
                try waitRelay(listening, "Handshake interruption fixture did not start")
                guard let port = proxy.port else { throw RelayCheckFailure(message: "Proxy has no loopback port") }
                let endpoint = try RelayEndpoint(address: "tls://127.0.0.1:\(port)")
                let certificate = try RelayNodeCertificate(data: fixture.authorities[0])
                let host = try RelayHostRegistration(endpoint: endpoint, accessKey: fixture.accessKey, deviceID: UUID(),
                    ownerKey: PairingKey.generate().data, localPort: 9, trustedCertificate: certificate)
                host.onStatus = { status in
                    switch status {
                    case .connecting: attempts.update { $0 += 1 }
                    case .online: online.signal()
                    case .failed(let error):
                        if let error = error as? RelayTransportError { failures.update { $0.append(error) } }
                    }
                }
                host.start(); defer { host.stop() }
                try waitRelay(online, "Interrupted TLS registration never recovered: \(failures.read())", seconds: 15)
                try requireRelay(attempts.read() >= 2 && failures.read().contains(.network)
                                 && failures.read().allSatisfy(\.retryable),
                                 "Interrupted handshake bypassed failure or stopped retries: \(failures.read())")
            }
            run("Desktop TLS, video and bulk work through the Go relay; independent mapping survives desktop disconnect") {
                try exerciseRelay(fixture, udp: .disabled, testMapping: true)
            }
            run("A legacy host retains system DTLS for relay media") { try exerciseRelay(fixture, udp: .available, link: .legacy) }
            run("Unbound relay endpoints keep DTLS after unanswered memory probes") { try exerciseRelay(fixture, udp: .available, link: .unattached) }
            run("Native endpoints exchange DTLS-exported records in memory via the Go relay") { try exerciseRelay(fixture, udp: .available) }
            run("Assisted relay UDP punches a direct path, keeps DTLS video flowing and returns to the node when turned off") {
                try exerciseAssistedRelay(fixture)
            }
            run("Hot enabling assistance on a relay-only UDP lease advertises interface ports and punches using desktop control candidates") {
                try exerciseAssistedRelay(fixture, hotEnable: true)
            }
            run("A confirmed node certificate covers registration, control, TCP bulk and DTLS routes") { try exerciseRelay(fixture, udp: .available, pinned: true) }
            run("Relay access credentials cannot bypass a wrong desktop pairing key") { try exerciseRelay(fixture, udp: .disabled, wrongPairing: true) }
            run("Incorrect node access credentials are explicit and nonretryable") { try rejectedRelay(fixture, wrongKey: true) }
            run("An offline device is never advertised as a connected desktop") { try rejectedRelay(fixture, wrongKey: false) }
            run("System certificate validation rejects an untrusted synthetic node without installing trust") {
                let queue = DispatchQueue(label: "checks.relay.system-trust")
                let rejected = DispatchSemaphore(value: 0), ready = RelayBox(false), error = RelayBox<Error?>(nil)
                let channel = try RelayTLSChannel(endpoint: fixture.endpoint, queue: queue)
                channel.onReady = { ready.update { $0 = true } }
                channel.onClose = { value in error.update { $0 = value }; rejected.signal() }
                channel.start(); defer { channel.close() }
                try waitRelay(rejected, "Untrusted node certificate did not fail")
                try requireRelay(!ready.read() && (error.read() as? RelayTransportError) == .certificate, "System trust was bypassed")
            }
            run("Certificate discovery returns a matching candidate while rejecting its unauthenticated handshake") {
                let done = DispatchSemaphore(value: 0), found = RelayBox<RelayNodeCertificate?>(nil)
                let probe = RelayCertificateProbe(endpoint: try fixture.endpoint) { result in
                    if case .success(let certificate) = result { found.update { $0 = certificate } }
                    done.signal()
                }
                probe.start(); defer { probe.cancel() }
                try waitRelay(done, "Certificate discovery did not finish")
                try requireRelay(found.read()?.der == fixture.authorities[0], "Certificate discovery returned another identity")
            }
            run("A different valid certificate on the same address cannot replace a confirmed node") {
                let wrong = try RelayNodeCertificate(data: Data(contentsOf: directory.appendingPathComponent("alternate.der")))
                let endpoint = try fixture.endpoint
                try wrong.validate(for: endpoint)
                let done = DispatchSemaphore(value: 0), ready = RelayBox(false), failure = RelayBox<Error?>(nil)
                let channel = try RelayTLSChannel(endpoint: endpoint, queue: DispatchQueue(label: "checks.relay.wrong-pin"), trustedCertificate: wrong)
                channel.onReady = { ready.update { $0 = true }; done.signal() }
                channel.onClose = { value in failure.update { $0 = value }; done.signal() }
                channel.start(); defer { channel.close() }
                try waitRelay(done, "Replaced certificate did not fail")
                try requireRelay(!ready.read() && (failure.read() as? RelayTransportError) == .certificate, "A saved pin fell back to other trust")
            }
            run("Cancelling certificate discovery completes once without publishing trust") {
                let done = DispatchSemaphore(value: 0), callbacks = RelayBox(0), succeeded = RelayBox(false)
                let probe = RelayCertificateProbe(endpoint: try fixture.endpoint) { result in
                    callbacks.update { $0 += 1 }
                    if case .success = result { succeeded.update { $0 = true } }
                    done.signal()
                }
                probe.cancel(); probe.start()
                try waitRelay(done, "Cancelled discovery did not finish")
                Thread.sleep(forTimeInterval: 0.1)
                try requireRelay(callbacks.read() == 1 && !succeeded.read(), "Cancelled discovery published a late candidate")
            }
            run("Immediate cancellation cannot publish a late bridge or registration readiness") {
                let ready = RelayBox(0)
                let bridge = try RelayViewerBridge(endpoint: fixture.endpoint, accessKey: fixture.accessKey, deviceID: UUID(), certificateAuthorities: fixture.authorities)
                bridge.onReady = { _ in ready.update { $0 += 1 } }
                bridge.start(); bridge.stop()
                let host = try RelayHostRegistration(endpoint: fixture.endpoint, accessKey: fixture.accessKey, deviceID: UUID(),
                    ownerKey: PairingKey.generate().data, localPort: 9, certificateAuthorities: fixture.authorities)
                host.onStatus = { if case .online = $0 { ready.update { $0 += 1 } } }
                host.start(); host.stop()
                Thread.sleep(forTimeInterval: 0.2)
                try requireRelay(ready.read() == 0, "Cancelled bridge revived")
            }
            }
        } catch { failed += 1; print("FAIL Relay fixture setup") }
        print("Relay interoperability checks: \(passed) passed, \(failed) failed")
        if failed > 0 { exit(1) }
    }
}

#endif
