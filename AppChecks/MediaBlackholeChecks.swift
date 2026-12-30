import Darwin
import Foundation
import Network
@_spi(MediaChecks) import QuietDeskCore

private struct BlackholeCheckFailure: Error, CustomStringConvertible {
    let description: String
}

private final class BlackholeBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func get() -> Value { lock.withLock { value } }
    func update(_ body: (inout Value) -> Void) { lock.withLock { body(&value) } }
}

private func requireBlackhole(_ condition: Bool, _ message: String) throws {
    if !condition { throw BlackholeCheckFailure(description: message) }
}

private func waitBlackhole(_ semaphore: DispatchSemaphore, _ message: @autoclosure () -> String, seconds: Double = 8) throws {
    if semaphore.wait(timeout: .now() + seconds) != .success { throw BlackholeCheckFailure(description: message()) }
}

private func blackholeTCPParameters() -> NWParameters {
    let tcp = NWProtocolTCP.Options()
    tcp.noDelay = true
    tcp.disableAckStretching = true
    return NWParameters(tls: nil, tcp: tcp)
}

// Both legs remain plain TCP. Only the real endpoints terminate TLS and negotiate their ALPN roles.
private final class CiphertextTCPRelay {
    private let incoming: NWConnection
    private let upstream: NWConnection
    private let queue: DispatchQueue
    private var incomingReady = false
    private var upstreamReady = false
    private var startedReads = false
    private var closed = false
    var onClosed: (() -> Void)?

    init(incoming: NWConnection, hostPort: NWEndpoint.Port, queue: DispatchQueue) {
        self.incoming = incoming
        upstream = NWConnection(host: "127.0.0.1", port: hostPort, using: blackholeTCPParameters())
        self.queue = queue
    }

    func start() {
        incoming.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            if case .ready = state { self.incomingReady = true; self.startReads() }
            if case .failed = state { self.stop() }
        }
        upstream.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            if case .ready = state { self.upstreamReady = true; self.startReads() }
            if case .failed = state { self.stop() }
        }
        incoming.start(queue: queue)
        upstream.start(queue: queue)
    }

    func stop() {
        guard !closed else { return }
        closed = true
        incoming.stateUpdateHandler = nil
        upstream.stateUpdateHandler = nil
        incoming.cancel()
        upstream.cancel()
        onClosed?()
    }

    private func startReads() {
        guard !closed, incomingReady, upstreamReady, !startedReads else { return }
        startedReads = true
        forward(from: incoming, to: upstream)
        forward(from: upstream, to: incoming)
    }

    private func forward(from source: NWConnection, to destination: NWConnection) {
        // At most one 64 KiB chunk per direction is awaiting send completion.
        source.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1_024) { [weak self] data, _, complete, error in
            guard let self, !self.closed else { return }
            guard error == nil, let data, !data.isEmpty else { self.stop(); return }
            destination.send(content: data, completion: .contentProcessed { [weak self] sendError in
                guard let self, !self.closed else { return }
                guard sendError == nil, !complete else { self.stop(); return }
                self.forward(from: source, to: destination)
            })
        }
    }
}

// A separate upstream socket for each client preserves DTLS peer identity and UDP message boundaries.
private final class CiphertextUDPRelay {
    private let incoming: NWConnection
    private let upstream: NWConnection
    private let queue: DispatchQueue
    private var incomingReady = false
    private var upstreamReady = false
    private var startedReads = false
    private var closed = false
    var shouldForwardHostDatagram: ((Data) -> Bool)?
    var shouldForwardClientDatagram: ((Data) -> Bool)?
    var hostApplicationDelay: TimeInterval = 0
    var canForwardDelayedDatagram: (() -> Bool)?
    var onForwardedHostApplication: ((Int, TimeInterval) -> Void)?
    private struct DelayedDatagram {
        let data: Data
        let receivedAt: TimeInterval
        let deadline: DispatchTime
    }
    private var delayedHostDatagrams: [DelayedDatagram] = []
    var onClosed: (() -> Void)?

    init(incoming: NWConnection, hostPort: NWEndpoint.Port, queue: DispatchQueue) {
        self.incoming = incoming
        upstream = NWConnection(host: "127.0.0.1", port: hostPort, using: .udp)
        self.queue = queue
    }

    func start() {
        incoming.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            if case .ready = state { self.incomingReady = true; self.startReads() }
            if case .failed = state { self.stop() }
        }
        upstream.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            if case .ready = state { self.upstreamReady = true; self.startReads() }
            if case .failed = state { self.stop() }
        }
        incoming.start(queue: queue)
        upstream.start(queue: queue)
    }

    func stop() {
        guard !closed else { return }
        closed = true
        delayedHostDatagrams.removeAll()
        incoming.stateUpdateHandler = nil
        upstream.stateUpdateHandler = nil
        incoming.cancel()
        upstream.cancel()
        onClosed?()
    }

    private func startReads() {
        guard !closed, incomingReady, upstreamReady, !startedReads else { return }
        startedReads = true
        forward(from: incoming, to: upstream, fromHost: false)
        forward(from: upstream, to: incoming, fromHost: true)
    }

    private func forward(from source: NWConnection, to destination: NWConnection, fromHost: Bool) {
        source.receiveMessage { [weak self] data, _, complete, error in
            guard let self, !self.closed else { return }
            guard error == nil, complete, let data, !data.isEmpty, data.count <= 65_507 else { self.stop(); return }
            if fromHost {
                if self.shouldForwardHostDatagram?(data) == false {
                    self.forward(from: source, to: destination, fromHost: fromHost)
                    return
                }
            } else if self.shouldForwardClientDatagram?(data) == false {
                self.forward(from: source, to: destination, fromHost: fromHost)
                return
            }
            if fromHost, data.first == 23 {
                if self.hostApplicationDelay > 0 {
                    self.delayHostDatagram(data)
                    self.forward(from: source, to: destination, fromHost: fromHost)
                    return
                }
                self.onForwardedHostApplication?(data.count, 0)
            }
            destination.send(content: data, completion: .contentProcessed { [weak self] sendError in
                guard let self, !self.closed else { return }
                guard sendError == nil else { self.stop(); return }
                self.forward(from: source, to: destination, fromHost: fromHost)
            })
        }
    }

    private func delayHostDatagram(_ data: Data) {
        delayedHostDatagrams.append(DelayedDatagram(data: data, receivedAt: SessionClock.now,
                                                    deadline: .now() + hostApplicationDelay))
        if delayedHostDatagrams.count == 1 { scheduleDelayedHostDatagrams() }
    }

    private func scheduleDelayedHostDatagrams() {
        guard let first = delayedHostDatagrams.first else { return }
        // A late timer drains due records in receive order to stay inside the DTLS replay window.
        queue.asyncAfter(deadline: first.deadline) { [weak self] in
            guard let self, !self.closed else { return }
            if self.canForwardDelayedDatagram?() == false {
                self.delayedHostDatagrams.removeAll()
                return
            }
            let now = DispatchTime.now()
            let due = self.delayedHostDatagrams.prefix { $0.deadline <= now }
            for datagram in due {
                self.onForwardedHostApplication?(datagram.data.count, SessionClock.now - datagram.receivedAt)
                self.incoming.send(content: datagram.data, completion: .contentProcessed { [weak self] error in
                    if error != nil { self?.stop() }
                })
            }
            self.delayedHostDatagrams.removeFirst(due.count)
            self.scheduleDelayedHostDatagrams()
        }
    }

}

private final class LoopbackMediaBlackhole {
    struct Statistics {
        var udpClients = 0
        var clientDatagrams = 0
        var blockedClientDatagrams = 0
        var droppedHostDatagrams = 0
        var droppedHostBytes = 0
        var forwardedProbeSizedAfterDrop = 0
        var droppedSizes: Set<Int> = []
        var allowedProbeSizes: Set<Int> = []
        var firstDropAt: TimeInterval?
        var firstBlockedClientAt: TimeInterval?
        var blockArmedAt: TimeInterval?
        var firstProbeForwardAt: TimeInterval?
        var lastProbeForwardAt: TimeInterval?
        var maxProbeForwardGap: TimeInterval = 0
        var maxProbeDelay: TimeInterval = 0
    }

    let firstDrop = DispatchSemaphore(value: 0)
    private let queue = DispatchQueue(label: "checks.media-blackhole.udp-proxy", qos: .userInteractive)
    private let tcpQueue = DispatchQueue(label: "checks.media-blackhole.tcp-proxy", qos: .userInteractive)
    private let hostPort: NWEndpoint.Port
    private var blockAllUDP: Bool
    private let probeDelay: TimeInterval
    private var tcpConnections = 0
    private var tcpStopped = false
    private var tcpListener: NWListener?
    private var udpListener: NWListener?
    private var tcpRelays: [UUID: CiphertextTCPRelay] = [:]
    private var udpRelays: [UUID: CiphertextUDPRelay] = [:]
    private var statistics = Statistics()
    private var stopped = false

    init(hostPort: NWEndpoint.Port, blockAllUDP: Bool = false, probeDelay: TimeInterval = 0) {
        self.hostPort = hostPort
        self.blockAllUDP = blockAllUDP
        self.probeDelay = probeDelay
    }

    func start() throws -> NWEndpoint.Port {
        let bound = try MediaFixturePort.listen(queue: tcpQueue, parameters: blackholeTCPParameters) { [weak self] connection, _ in
            self?.acceptTCP(connection)
        }
        tcpListener = bound.listener
        let parameters = NWParameters.udp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: bound.port)
        let udp = try NWListener(using: parameters)
        udp.newConnectionHandler = { [weak self] connection in self?.acceptUDP(connection) }
        udpListener = udp
        bound.reservation.releaseUDP()
        try MediaFixturePort.start(udp, on: queue, timeout: .seconds(8))
        return bound.port
    }

    func snapshot() -> Statistics { queue.sync { statistics } }

    func tcpConnectionCount() -> Int { tcpQueue.sync { tcpConnections } }

    func blockRemainingUDP() {
        queue.sync {
            blockAllUDP = true
            statistics.blockArmedAt = SessionClock.now
        }
    }

    func stop() {
        tcpQueue.sync {
            guard !tcpStopped else { return }
            tcpStopped = true
            tcpListener?.cancel()
            let relays = Array(tcpRelays.values)
            tcpRelays.removeAll()
            relays.forEach { $0.stop() }
        }
        queue.sync {
            guard !stopped else { return }
            stopped = true
            udpListener?.cancel()
            let relays = Array(udpRelays.values)
            udpRelays.removeAll()
            relays.forEach { $0.stop() }
        }
    }

    private func acceptTCP(_ connection: NWConnection) {
        guard !tcpStopped, tcpRelays.count < 4 else { connection.cancel(); return }
        let id = UUID()
        let relay = CiphertextTCPRelay(incoming: connection, hostPort: hostPort, queue: tcpQueue)
        relay.onClosed = { [weak self] in self?.tcpRelays.removeValue(forKey: id) }
        tcpRelays[id] = relay
        tcpConnections += 1
        relay.start()
    }

    private func acceptUDP(_ connection: NWConnection) {
        guard !stopped, udpRelays.count < 2 else { connection.cancel(); return }
        let id = UUID()
        let relay = CiphertextUDPRelay(incoming: connection, hostPort: hostPort, queue: queue)
        relay.hostApplicationDelay = probeDelay
        relay.canForwardDelayedDatagram = { [weak self] in self?.blockAllUDP == false }
        relay.onForwardedHostApplication = { [weak self] size, delay in
            guard let self, (1_024...1_080).contains(size) else { return }
            let now = SessionClock.now
            if let previous = self.statistics.lastProbeForwardAt {
                self.statistics.maxProbeForwardGap = max(self.statistics.maxProbeForwardGap, now - previous)
            }
            self.statistics.firstProbeForwardAt = self.statistics.firstProbeForwardAt ?? now
            self.statistics.lastProbeForwardAt = now
            self.statistics.maxProbeDelay = max(self.statistics.maxProbeDelay, delay)
            if self.statistics.firstDropAt != nil { self.statistics.forwardedProbeSizedAfterDrop += 1 }
        }
        relay.shouldForwardHostDatagram = { [weak self] data in
            guard let self, !self.stopped else { return false }
            if self.blockAllUDP || data.count > 1_080 {
                self.statistics.droppedHostDatagrams += 1
                self.statistics.droppedHostBytes += data.count
                if self.statistics.droppedSizes.count < 16 { self.statistics.droppedSizes.insert(data.count) }
                if self.statistics.firstDropAt == nil {
                    self.statistics.firstDropAt = SessionClock.now
                    self.firstDrop.signal()
                }
                return false
            }
            if data.count >= 1_024 {
                if self.statistics.allowedProbeSizes.count < 16 { self.statistics.allowedProbeSizes.insert(data.count) }
            }
            return true
        }
        relay.shouldForwardClientDatagram = { [weak self] _ in
            guard let self, !self.stopped else { return false }
            self.statistics.clientDatagrams += 1
            guard self.blockAllUDP else { return true }
            self.statistics.blockedClientDatagrams += 1
            self.statistics.firstBlockedClientAt = self.statistics.firstBlockedClientAt ?? SessionClock.now
            if self.statistics.firstDropAt == nil {
                self.statistics.firstDropAt = SessionClock.now
                self.firstDrop.signal()
            }
            return false
        }
        relay.onClosed = { [weak self] in self?.udpRelays.removeValue(forKey: id) }
        udpRelays[id] = relay
        statistics.udpClients += 1
        relay.start()
    }
}

private let blackholeFillerBytes = 512 * 1_024

// Two synthetic 32×32 H.264 pictures. The IDR carries a filler NAL to exercise fragmentation.
private func decodableBlackholePacket(sequence: UInt32, idr: Bool) -> VideoPacket {
    let picture: [UInt8] = idr ? [101, 136, 132, 58, 38, 40, 0, 9, 2, 201, 215, 94] : [65, 154, 32, 18, 162, 192]
    var avcc = Data()
    avcc.put(UInt32(picture.count))
    avcc.append(contentsOf: picture)
    if idr {
        avcc.put(UInt32(blackholeFillerBytes))
        avcc.append(12)
        avcc.append(Data(repeating: 255, count: blackholeFillerBytes - 2))
        avcc.append(128)
    }
    return VideoPacket(sequence: sequence,
                       sps: idr ? Data([103, 66, 192, 10, 218, 37, 176, 17, 0, 0, 3, 0, 1, 0, 0, 3, 0, 4, 143, 18, 38, 160]) : Data(),
                       pps: idr ? Data([104, 206, 15, 200]) : Data(), avcc: avcc)
}

private func blackholePacket(sequence: UInt32, idr: Bool, interruptedStream: Bool = false, wholeFrameLoss: Bool = false) -> VideoPacket {
    var avcc = Data()
    // Make every P-frame fragment full-sized when testing sender-only failure evidence.
    let predictedBytes = wholeFrameLoss ? 8 * MediaFragment.maximumPayloadBytes - 12 : 8 * 1_024
    let bytes = interruptedStream ? (idr ? 32 : predictedBytes) : (idr ? 512 * 1_024 : 32)
    let nal = Data([idr ? 0x65 : 0x41]) + Data(repeating: 0x7D, count: bytes - 1)
    avcc.put(UInt32(nal.count))
    avcc.append(nal)
    return VideoPacket(sequence: sequence, sps: idr ? Data([0x67, 0x42, 0x00, 0x1F]) : Data(),
                       pps: idr ? Data([0x68, 0xCE, 0x06]) : Data(), avcc: avcc)
}

private func exerciseMediaBlackhole(blockAllUDP: Bool = false, probeDelay: TimeInterval = 0, interruptedStream: Bool = false,
                                    wholeFrameLoss: Bool = false, loseProbesOnRetry: Bool = false,
                                    schedulingStalls: Bool = false, rejectUDPPreparation: Bool = false,
                                    videoBindDelay: TimeInterval = 0, referenceRefresh: Bool = false) throws {
    let confirmed = BlackholeBox<[UInt32]>([]), refreshCount = BlackholeBox(0)
    let key = try PairingKey.generate()
    let settings = StreamSettings(longestEdge: 1920, framesPerSecond: 60, megabits: 12)
    let diagnostics = PerformanceDiagnostics(enabled: true)
    let hostQueue = DispatchQueue(label: "checks.media-blackhole.host", qos: .userInteractive)
    let committedTCP = DispatchSemaphore(value: 0)
    let predictedFrame = DispatchSemaphore(value: 0), controlPong = DispatchSemaphore(value: 0)
    let hostSession = BlackholeBox<MediaSession?>(nil), viewerSession = BlackholeBox<MediaSession?>(nil)
    let hostPeers = BlackholeBox<[Peer]>([]), errors = BlackholeBox<[String]>([]), states = BlackholeBox<[String]>([])
    let lossReports = BlackholeBox<[Double?]>([]), highestLoss = BlackholeBox<Double>(0)
    let reportFragments = BlackholeBox((settled: 0, lost: 0)), reportPongs = BlackholeBox(0)
    let reportPaths = BlackholeBox<[MediaSession.DiagnosticVideoPath]>([])
    let sequence = BlackholeBox<UInt32>(100), udpPreparations = BlackholeBox(0), tcpPreparations = BlackholeBox(0)
    let udpReceiversReady = BlackholeBox(0)
    let videoConnections = BlackholeBox(0), committed = BlackholeBox<[MediaStreamID]>([])
    let teardown = BlackholeBox(false), decodedFrames = BlackholeBox(0)
    let firstUDPPrepare = DispatchSemaphore(value: 0)
    let decoder = VideoDecoder()
    defer { decoder.stop() }
    let firstDecodedAt = BlackholeBox<TimeInterval?>(nil)
    let authenticatedPongs = BlackholeBox<[TimeInterval]>([])
    let schedulingGaps = BlackholeBox<[TimeInterval]>([])
    let stallTrial = BlackholeBox((dropsAtReady: 0, pending: false, injected: 0))
    let events = BlackholeBox<[(TimeInterval, String)]>([])
    func trace(_ event: String) {
        events.update { if $0.count < 100 { $0.append((SessionClock.now, event)) } }
    }
    func traceControl(_ endpoint: String, _ control: MediaControl) {
        guard let path = control.path, let epoch = control.transportEpoch else { return }
        trace("\(endpoint).\(control.operation)[\(path):\(epoch),failure=\(control.mediaFailure == true)]")
    }
    let tcpCommittedAt = BlackholeBox<TimeInterval?>(nil)
    let requireNewControlPong = BlackholeBox(false)
    let deliveryHints = BlackholeBox(0)
    let switches = BlackholeBox<[(cause: MediaSwitchCause, networkReductions: Int)]>([])
    if wholeFrameLoss {
        let stream = MediaStreamID(sessionID: UUID(), transportEpoch: 1, codecEpoch: 1)
        let frame = try MediaFrame(header: MediaFrameHeader(stream: stream, frameID: 1, isIDR: false),
                                   packet: blackholePacket(sequence: 1, idr: false, interruptedStream: true, wholeFrameLoss: true))
        let fragments = try MediaFragment.fragment(frame: frame)
        try requireBlackhole(fragments.count == 8 && fragments.allSatisfy { $0.encode().count == MediaFragment.maximumDatagramBytes },
                             "Sender-only fixture left a partial fragment visible to the viewer")
    }

    func recordError(_ message: String) {
        guard !teardown.get() else { return }
        errors.update { if $0.count < 16 { $0.append(message) } }
    }
    func packet(_ sequence: UInt32, idr: Bool) -> VideoPacket {
        if referenceRefresh, sequence > 102 { return blackholePacket(sequence: sequence, idr: false) }
        if !interruptedStream { return decodableBlackholePacket(sequence: sequence, idr: idr) }
        return blackholePacket(sequence: sequence, idr: idr, interruptedStream: true, wholeFrameLoss: wholeFrameLoss)
    }

    func nextPacket(_ idr: Bool) -> VideoPacket {
        sequence.update { $0 += 1 }
        return packet(sequence.get(), idr: idr)
    }

    let (listener, hostPort) = try MediaFixturePort.desktop(key: key, queue: hostQueue) { connection, port in
        guard hostPeers.get().count < 8 else { recordError("Fixture host connection bound exceeded"); connection.cancel(); return }
        let peer = Peer(connection: connection, heartbeatInterval: 0.25)
        hostPeers.update { $0.append(peer) }
        peer.onClose = { recordError("host: \($0)") }
        peer.onReady = { [weak peer] in
            guard let peer else { return }
            if let role = MediaSecureTransport.negotiatedRole(on: connection), role != .control {
                if role == .video { videoConnections.update { $0 += 1 } }
                if role == .video, videoBindDelay > 0 { Thread.sleep(forTimeInterval: videoBindDelay) }
                hostSession.get()?.acceptAuxiliary(peer, role: role)
                return
            }
            do {
                let media = try MediaSession.host(control: peer, key: key, port: port.rawValue, settings: settings, relayRouting: wholeFrameLoss)
                hostSession.update { $0 = media }
                if referenceRefresh {
                    media.onReferencesNegotiated = { trace("reference negotiated") }
                    media.onDecodedReference = { number in confirmed.update { $0.append(number) } }
                    media.onRefreshReference = { [weak media] submitted in
                        refreshCount.update { $0 += 1 }
                        let picture = nextPacket(false)
                        submitted(picture.sequence)
                        media?.sendVideo(picture)
                    }
                }
                media.onPrepareRecovery = { complete in
                    if !rejectUDPPreparation || tcpPreparations.get() > 0 { complete(true) }
                    else if udpPreparations.get() < 3 { complete(false) }
                }
                media.onProduceRecoveryFrame = { [weak media] in
                    trace("host.produceIDR")
                    media?.sendVideo(nextPacket(true))
                }
                media.onResumeFrames = { [weak media] in media?.sendVideo(nextPacket(false)) }
                peer.onMessageHandled = { message, resume in
                    if message.kind == .mediaControl, let value = try? MediaControl.read(message.payload) {
                        traceControl("host", value)
                        if value.operation == .prepare {
                            if value.path == "udp" {
                                udpPreparations.update { $0 += 1 }
                                firstUDPPrepare.signal()
                            }
                            if value.path == "tcp" { tcpPreparations.update { $0 += 1 } }
                        } else if value.operation == .ready, value.path == "udp" {
                            udpReceiversReady.update { $0 += 1 }
                        }
                    }
                    _ = media.receive(message)
                    resume()
                }
                media.start()
            } catch { recordError("Host setup: \(error)") }
        }
        peer.start()
    }
    let proxy = LoopbackMediaBlackhole(hostPort: hostPort, blockAllUDP: blockAllUDP, probeDelay: probeDelay)
    defer {
        teardown.update { $0 = true }
        viewerSession.get()?.stop()
        hostSession.get()?.stop()
        hostPeers.get().forEach { $0.close("blackhole fixture finished") }
        proxy.stop()
        listener.cancel()
    }
    let proxyPort = try proxy.start()
    let connection = NWConnection(host: "127.0.0.1", port: proxyPort,
                                  using: try MediaSecureTransport.tlsParameters(key: key, roles: [.control]))
    let client = Peer(connection: connection, heartbeatInterval: 0.25)
    defer { teardown.update { $0 = true }; client.close("blackhole fixture finished") }
    client.onClose = { recordError("viewer control: \($0)") }
    client.onRoundTripMilliseconds = { _ in if requireNewControlPong.get() { controlPong.signal() } }
    client.onReady = {
        do {
            let media = try MediaSession.viewer(control: client, key: key, host: "127.0.0.1", port: proxyPort.rawValue,
                                                settings: settings, udpEnabled: true, relayRouting: wholeFrameLoss)
            media.acceptsReferenceRefresh = referenceRefresh
            viewerSession.update { $0 = media }
            media.diagnostics = diagnostics
            media.onReduceLoad = { cause in
                guard cause == .network else { return }
                switches.update { if let index = $0.indices.last { $0[index].networkReductions += 1 } }
                trace("viewer.reduceLoad")
                if loseProbesOnRetry { proxy.blockRemainingUDP() }
            }
            media.onPathSwitch = { _, cause in
                switches.update { $0.append((cause, 0)) }
                trace("viewer.switch[\(cause)]")
            }
            media.onDatagramLoss = { fraction in
                lossReports.update { $0.append(fraction) }
                if let fraction { highestLoss.update { $0 = max($0, fraction) } }
            }
            media.onDiagnosticVideoPath = { path in
                reportPaths.update { $0.append(path) }
                if schedulingStalls, path == .trialUDP(relayed: false) {
                    let dropped = proxy.snapshot().droppedHostDatagrams
                    stallTrial.update { $0.dropsAtReady = dropped; $0.pending = true }
                }
            }
            media.onDiagnosticUDPLoss = { settled, lost in
                let path = reportPaths.get().last
                if path != .trialUDP(relayed: false) && !(interruptedStream && path == .committed(.udp, relayedUDP: false)) {
                    recordError("UDP loss was settled outside its current trial or committed path")
                }
                reportFragments.update { $0.settled += settled; $0.lost += lost }
            }
            media.onMediaSchedulingGap = { gap in schedulingGaps.update { $0.append(gap) } }
            media.onAuthenticatedUDPPong = { at in
                authenticatedPongs.update { $0.append(at) }
                if schedulingStalls, reportPaths.get().last == .trialUDP(relayed: false) {
                    let trial = stallTrial.get()
                    if trial.pending, proxy.snapshot().droppedHostDatagrams - trial.dropsAtReady >= 100 {
                        // Inject once per ready trial, after the filter is already dropping its encrypted IDR.
                        stallTrial.update { $0.pending = false; $0.injected += 1 }
                        trace("viewer.stall")
                        Thread.sleep(forTimeInterval: 0.28)
                    }
                }
            }
            media.onDiagnosticUDPRoundTrip = { _ in reportPongs.update { $0 += 1 } }
            media.onVideo = { frame, complete in
                let expected = packet(frame.packet.sequence, idr: frame.header.isIDR)
                guard frame.packet.sps == expected.sps, frame.packet.pps == expected.pps, frame.packet.avcc == expected.avcc else {
                    recordError("Reassembled media changed bytes")
                    complete(false)
                    return
                }
                func finish(_ success: Bool) {
                    if success {
                        decodedFrames.update { $0 += 1 }
                        if !interruptedStream { firstDecodedAt.update { $0 = $0 ?? SessionClock.now } }
                    } else { recordError("VideoToolbox rejected the recovery frame") }
                    complete(success)
                    if success, !frame.header.isIDR { predictedFrame.signal() }
                }
                if interruptedStream { finish(true) }
                else {
                    // The transport comparison above includes the filler. Give VideoToolbox only the picture NAL.
                    let video = frame.packet
                    let pictureBytes = frame.header.isIDR ? video.avcc.dropLast(4 + blackholeFillerBytes) : video.avcc
                    let picture = VideoPacket(sequence: video.sequence, sps: video.sps, pps: video.pps, avcc: pictureBytes)
                    decoder.decode(picture) { result in
                        if case .failure(let error) = result {
                            recordError("Decoder: \(error)")
                            finish(false)
                        } else { finish(true) }
                    }
                }
            }
            media.onCommitStream = { stream, committedPacket in
                if committedPacket.avcc != packet(committedPacket.sequence, idr: true).avcc {
                    recordError("Committed IDR payload changed from the fixture")
                }
                committed.update { $0.append(stream) }
            }
            media.onState = { state in
                states.update {
                    if $0.count == 32 { $0.removeFirst() }
                    $0.append(state)
                }
                print("BLACKHOLE STATE", state)
                if state == "TCP 视频" {
                    tcpCommittedAt.update { $0 = $0 ?? SessionClock.now }
                    committedTCP.signal()
                }
            }
            client.onMessageHandled = { message, resume in
                if message.kind == .mediaControl, let value = try? MediaControl.read(message.payload) {
                    traceControl("viewer", value)
                    if value.operation == .recover, value.mediaFailure == true { deliveryHints.update { $0 += 1 } }
                }
                _ = media.receive(message)
                resume()
            }
            media.start()
        } catch { recordError("Viewer setup: \(error)") }
    }
    client.start()
    if rejectUDPPreparation {
        try waitBlackhole(firstUDPPrepare, "UDP preparation was never attempted")
    } else {
        try waitBlackhole(proxy.firstDrop, "No encrypted UDP traffic reached the filter; states \(states.get()), errors \(errors.get())")
    }
    _ = diagnostics.drain()
    let droppedAt = proxy.snapshot().firstDropAt ?? SessionClock.now
    defer {
        let until = tcpCommittedAt.get() ?? SessionClock.now
        let pongs = authenticatedPongs.get()
        let origin = pongs.last(where: { $0 < droppedAt }) ?? droppedAt
        let arrivals = [origin] + pongs.filter { $0 >= droppedAt && $0 <= until } + [until]
        let largestGap = zip(arrivals.dropFirst(), arrivals).map(-).max() ?? 0
        let stalls = schedulingGaps.get()
        let firstDecode = firstDecodedAt.get().map { String(format: "%.3fs", $0 - droppedAt) } ?? "none"
        let stats = proxy.snapshot()
        func relative(_ at: TimeInterval?) -> String {
            at.map { String(format: "%+.3fs", $0 - droppedAt) } ?? "none"
        }
        let transactionTrace = events.get().map { "\(relative($0.0)) \($0.1)" }.joined(separator: " | ")
        print("BLACKHOLE TRACE \(transactionTrace)")
        print("BLACKHOLE PROXY firstProbe=\(relative(stats.firstProbeForwardAt)) lastProbe=\(relative(stats.lastProbeForwardAt)) maxProbeForwardGap=\(String(format: "%.3fs", stats.maxProbeForwardGap)) maxProbeDelay=\(String(format: "%.3fs", stats.maxProbeDelay)) blockArmed=\(relative(stats.blockArmedAt)) firstBlockedClient=\(relative(stats.firstBlockedClientAt))")
        print("BLACKHOLE TIMING authenticatedPongsDuringFailure=\(arrivals.count - 2) maxPongGap=\(String(format: "%.3fs", largestGap)) schedulingGaps=\(stalls.count) maxSchedulingGap=\(String(format: "%.3fs", stalls.max() ?? 0)) firstDecode=\(firstDecode) switches=\(switches.get())")
    }
    if referenceRefresh {
        try waitBlackhole(predictedFrame, "No reference refresh arrived", seconds: 4)
        hostSession.get()?.sendVideo(nextPacket(false))
        try waitBlackhole(predictedFrame, "No predictive frame after refresh", seconds: 2)
        for _ in 0..<40 where confirmed.get().last != 104 { Thread.sleep(forTimeInterval: 0.01) }
        try requireBlackhole(confirmed.get() == [101, 103, 104] && refreshCount.get() == 1 && committed.get().count == 1
                             && udpPreparations.get() == 1 && tcpPreparations.get() == 0 && errors.get().isEmpty,
                             "Unexpected decoded receipts, handshake or transition: \(confirmed.get()), \(errors.get())")
        return
    }
    // UDP gets udpMediaFailureLimit attempts at decreasing quality before a blackholed media path moves to TCP.
    try waitBlackhole(committedTCP, "Live UDP probes with blackholed media never committed independent TCP; states \(states.get()), errors \(errors.get())", seconds: 15)
    try waitBlackhole(predictedFrame, "TCP committed an IDR but did not resume its P-frame chain", seconds: 3)
    requireNewControlPong.update { $0 = true }
    try waitBlackhole(controlPong, "TLS control stopped responding during media fallback", seconds: 2)
    if interruptedStream {
        let stats = proxy.snapshot()
        let paths = reportPaths.get()
        let summaries = diagnostics.drain()
        let pongs = summaries.filter { $0.metric == .mediaRoundTrip }.reduce(0) { $0 + $1.count }
        try requireBlackhole(stats.droppedHostDatagrams > 0 && stats.forwardedProbeSizedAfterDrop > 0 && pongs > 0,
                             "Interrupted video did not retain authenticated UDP liveness")
        try requireBlackhole(paths.contains(.committed(.udp, relayedUDP: false))
                             && paths.last == .committed(.tcp, relayedUDP: false),
                             "Intermittently working UDP did not move its broken P-frame chain to TCP: \(paths)")
        try requireBlackhole(udpPreparations.get() >= 3 && udpPreparations.get() <= 6 && tcpPreparations.get() == 1,
                             "Successful UDP IDRs bypassed the bounded interruption budget: \(udpPreparations.get())")
        if wholeFrameLoss {
            let fragments = reportFragments.get()
            // Each committed UDP IDR has one fragment; no dropped P-frame fragment can settle here.
            try requireBlackhole(fragments.settled == committed.get().count - 1 && fragments.lost == 0 && deliveryHints.get() >= 3,
                                 "Whole-frame loss lacked sender evidence or exposed P-frame fragments: settled \(fragments), hints \(deliveryHints.get())")
        }
        try requireBlackhole(errors.get().isEmpty, "Interrupted video damaged its control connection: \(errors.get())")
        print("INTERRUPTED UDP wholeFrameLoss=\(wholeFrameLoss) committedIDRs=\(committed.get().count - 1) udpPrepare=\(udpPreparations.get()) tcpPrepare=\(tcpPreparations.get()) authenticatedPongs=\(pongs) deliveryHints=\(deliveryHints.get()) elapsed=\(SessionClock.now - droppedAt)s")
        return
    }
    // One more sample window on TCP must clear the UDP loss figure.
    let reportsBeforeSettling = lossReports.get().count
    for _ in 0..<40 where lossReports.get().count < reportsBeforeSettling + 2 { Thread.sleep(forTimeInterval: 0.05) }

    let stats = proxy.snapshot()
    let pongSamples = diagnostics.drain().filter { $0.metric == .mediaRoundTrip }.reduce(0) { $0 + $1.count }
    let elapsed = (tcpCommittedAt.get() ?? SessionClock.now) - droppedAt
    let attempts = switches.get()
    let reductions = attempts.reduce(0) { $0 + $1.networkReductions }
    let mode = blockAllUDP ? "all-udp" : loseProbesOnRetry ? "large-media-then-all-udp" : "large-media"
    print("BLACKHOLE FILTER mode=\(mode) dropped=\(stats.droppedHostDatagrams) bytes=\(stats.droppedHostBytes) ciphertextSizes=\(stats.droppedSizes.sorted()) blockedClientDatagrams=\(stats.blockedClientDatagrams)")
    print("BLACKHOLE PROBES forwardedAfterDrop=\(stats.forwardedProbeSizedAfterDrop) ciphertextSizes=\(stats.allowedProbeSizes.sorted()) authenticatedRTTSamples=\(pongSamples)")
    print("BLACKHOLE LOSS highest=\(String(format: "%.3f", highestLoss.get())) last=\(String(describing: lossReports.get().last ?? nil))")
    print("BLACKHOLE COMMIT path=TCP 视频 elapsed=\(String(format: "%.3f", elapsed))s udpPrepare=\(udpPreparations.get()) tcpPrepare=\(tcpPreparations.get()) videoTLSConnections=\(videoConnections.get()) tcpRelays=\(proxy.tcpConnectionCount()) networkLoadReductions=\(reductions)")
    print("BLACKHOLE SWITCHES \(attempts)")

    let fragments = reportFragments.get()
    let paths = reportPaths.get(), trial = MediaSession.DiagnosticVideoPath.trialUDP(relayed: false)
    try requireBlackhole(paths.first == .preparing && paths.last == .committed(.tcp, relayedUDP: false),
                         "Report missed preparation or the final independent TCP path: \(paths)")
    try requireBlackhole(paths.filter { $0 == trial }.count == udpReceiversReady.get()
                         && zip(paths, paths.dropFirst()).allSatisfy { $0 != trial || $1 == .preparing },
                         "Failed UDP trials were omitted, committed, or lost their individual boundaries: \(paths)")
    try requireBlackhole(reportPongs.get() == 0, "Uncommitted UDP probe pongs reached the video RTT report")
    if rejectUDPPreparation {
        try requireBlackhole(udpPreparations.get() >= 3 && tcpPreparations.get() == 1
                             && reductions == 0 && attempts.last?.cause == .policy(.mediaTimeout),
                             "Unconfirmed preparations spent the delivery budget or failed to reach independent TCP")
    } else if blockAllUDP {
        try requireBlackhole(stats.blockedClientDatagrams > 0, "Default UDP mode never attempted a real datagram")
        try requireBlackhole(udpPreparations.get() == 0 && tcpPreparations.get() == 1,
                             "A fully blocked UDP path prepared video or failed to choose one independent TCP stream")
        try requireBlackhole(elapsed >= 1 && elapsed < 4,
                             "Fully blocked UDP did not fall back within the probe budget plus TCP IDR delivery margin")
        try requireBlackhole(highestLoss.get() == 0, "UDP loss was reported although no UDP video was ever received")
        try requireBlackhole(fragments.settled == 0, "A completely blocked probe produced video fragment observations")
    } else if loseProbesOnRetry {
        try requireBlackhole(stats.droppedHostDatagrams >= 100 && stats.blockedClientDatagrams > 0
                             && reductions == 1 && attempts.last?.cause == .policy(.noPong),
                             "Fixture did not lose UDP liveness during the retry after a media failure")
        try requireBlackhole(tcpPreparations.get() == 1, "A queued UDP retry restarted the independent TCP stream")
    } else {
        try requireBlackhole(stats.droppedHostDatagrams >= 100, "Fixture did not blackhole most large IDR fragments")
        try requireBlackhole(stats.forwardedProbeSizedAfterDrop >= 2 && pongSamples >= 2,
                             "Media fallback coincided with lost UDP liveness instead of surviving authenticated pongs")
        try requireBlackhole(highestLoss.get() >= 0.5, "Dropped IDR fragments were not reported as UDP loss: \(highestLoss.get())")
        try requireBlackhole(fragments.lost > 0 && fragments.lost <= fragments.settled,
                             "Dropped IDR fragments did not reach session diagnostic counters: \(fragments)")
        // An inconclusive attempt can retry without consuming the failure budget after a local stall.
        let udpAttempts = attempts.dropLast()
        try requireBlackhole(udpAttempts.count == udpPreparations.get() && tcpPreparations.get() == 1
                             && attempts.last?.cause == .policy(.mediaTimeout) && attempts.last?.networkReductions == 0,
                             "The video failure budget did not select one independent TCP stream")
        try requireBlackhole(reductions == MediaPathPolicy.udpMediaFailureLimit && udpAttempts.last?.networkReductions == 1
                             && udpAttempts.allSatisfy { $0.networkReductions <= 1 },
                             "A classified failure must request one load reduction before retrying or leaving UDP")
    }
    try requireBlackhole(lossReports.get().last == .some(nil), "The TCP sample did not clear UDP loss")
    try requireBlackhole(videoConnections.get() >= 1 && committed.get().count == 1 && states.get().last == "TCP 视频",
                         "Fallback did not commit exactly one independent TCP stream")
    try requireBlackhole(!states.get().contains("UDP 视频") && !states.get().contains("TCP 兼容模式"),
                         "Fixture selected an unexpected path")
    if schedulingStalls {
        try requireBlackhole(stallTrial.get().injected >= 2 && schedulingGaps.get().count >= 2 && authenticatedPongs.get().count >= 3,
                             "Injected scheduling stalls or authenticated pongs did not reach the media queue")
    }
    try requireBlackhole(decodedFrames.get() >= 2 && errors.get().isEmpty,
                         "Control or media failed during the blackhole: \(errors.get())")
}

@main
private struct MediaBlackholeChecks {
    static func main() {
        var failures = 0
        func checkRetryLoss() {
            do {
                try exerciseMediaBlackhole(loseProbesOnRetry: true)
                print("PASS Losing UDP liveness while a media retry is pending commits only one independent TCP stream")
            } catch {
                failures += 1
                print("FAIL Losing UDP liveness while a media retry is pending: \(error)")
            }
        }
        if CommandLine.arguments.contains("--retry-loss-only") {
            checkRetryLoss()
            if failures > 0 { exit(1) }
            return
        }
        for wholeFrameLoss in [false, true] {
            do {
                try exerciseMediaBlackhole(interruptedStream: true, wholeFrameLoss: wholeFrameLoss, referenceRefresh: true)
                print("PASS Negotiated reference refresh after UDP loss keeps the same stream, whole-frame loss \(wholeFrameLoss)")
            } catch {
                failures += 1
                print("FAIL Reference refresh, whole-frame loss \(wholeFrameLoss): \(error)")
            }
        }
        if CommandLine.arguments.contains("--reference-only") { exit(failures > 0 ? 1 : 0) }
        for wholeFrameLoss in [false, true] {
            do {
                try exerciseMediaBlackhole(interruptedStream: true, wholeFrameLoss: wholeFrameLoss)
                print("PASS Repeated successful UDP IDRs cannot hide a broken predicted-frame chain, whole-frame loss \(wholeFrameLoss)")
            } catch {
                failures += 1
                print("FAIL Interrupted UDP playback, whole-frame loss \(wholeFrameLoss): \(error)")
            }
        }
        if CommandLine.arguments.contains("--unstable-only") { exit(failures > 0 ? 1 : 0) }
        for (blockAllUDP, probeDelay) in [(false, 0.0), (true, 0.0), (false, 0.3)] {
            let name = blockAllUDP ? "Fully blocked UDP probes fall back to independent TCP without preparing UDP video"
                : "Live UDP pongs with dropped large media fall back to independent TCP"
            do {
                try exerciseMediaBlackhole(blockAllUDP: blockAllUDP, probeDelay: probeDelay)
                print("PASS \(name), probe delay \(probeDelay)s")
            } catch {
                failures += 1
                print("FAIL \(name): \(error)")
            }
        }
        checkRetryLoss()
        for probeDelay in [0.0, 0.3] {
            do {
                try exerciseMediaBlackhole(probeDelay: probeDelay, schedulingStalls: true)
                print("PASS Media blackhole survives recurring local stalls, probe delay \(probeDelay)s")
            } catch {
                failures += 1
                print("FAIL Blackhole under recurring local stalls, probe delay \(probeDelay)s: \(error)")
            }
        }
        do {
            try exerciseMediaBlackhole(rejectUDPPreparation: true)
            print("PASS Unconfirmed UDP preparations reach independent TCP without classifying a delivery loss")
        } catch {
            failures += 1
            print("FAIL Repeated unconfirmed UDP preparations: \(error)")
        }
        do {
            try exerciseMediaBlackhole(blockAllUDP: true, videoBindDelay: 2.2)
            print("PASS A fallback selected before video binding waits for independent TCP")
        } catch {
            failures += 1
            print("FAIL Fallback with video binding pending: \(error)")
        }
        if failures > 0 { exit(1) }
    }
}
