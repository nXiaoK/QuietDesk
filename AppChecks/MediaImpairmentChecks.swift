import Darwin
import Foundation
import Network
@_spi(MediaChecks) import QuietDeskCore

// Parameterized weak-network checks: real MediaSession endpoints over loopback TLS/DTLS, with a
// ciphertext proxy that drops, delays and rate-limits datagrams. The proxy never holds session keys.

private struct ImpairmentFailure: Error, CustomStringConvertible { let description: String }
// The loopback fixture itself could not be set up; the scenario did not run and may be tried again.
private struct FixtureUnavailable: Error, CustomStringConvertible { let description: String }

private final class Shared<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func get() -> Value { lock.withLock { value } }
    func update(_ body: (inout Value) -> Void) { lock.withLock { body(&value) } }
}

private func expect(_ condition: Bool, _ message: @autoclosure () -> String) throws {
    if !condition { throw ImpairmentFailure(description: message()) }
}

// Deterministic per-direction randomness, so a failing scenario replays the same drop decisions.
private struct SplitMix64 {
    var state: UInt64
    mutating func unit() -> Double {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return Double((z ^ (z >> 31)) >> 11) / Double(1 << 53)
    }
}

private struct Impairment {
    var loss = 0.0
    // Gilbert-Elliott bursts: probability of entering and of leaving the state that drops everything.
    var burst: (enter: Double, exit: Double)?
    var delay: TimeInterval = 0
    var jitter: TimeInterval = 0
    var bytesPerSecond: Double?
    var queueBytes = 64 * 1_024
    // Seconds after arming during which the link drops everything.
    var outage: ClosedRange<TimeInterval>?
    var dropAfter: TimeInterval = 0
    // Deterministic rule on (ciphertext size, index among datagrams of this direction since arming).
    var drop: (@Sendable (Int, Int) -> Bool)?
    // Each selected ciphertext length identifies one fixture frame. Drop its first datagram only.
    var firstCopyLoss: (sizes: Range<Int>, promptWithin: TimeInterval)?
}

private func reservePort() throws -> (descriptor: Int32, port: NWEndpoint.Port) {
    for _ in 0..<20 {
        let udp = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP), tcp = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard udp >= 0, tcp >= 0 else {
            if udp >= 0 { close(udp) }; if tcp >= 0 { close(tcp) }
            throw ImpairmentFailure(description: "Could not create fixture port reservations")
        }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let reserved = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { raw in
                bind(udp, raw, length) == 0 && getsockname(udp, raw, &length) == 0 && bind(tcp, raw, length) == 0
            }
        }
        close(tcp)
        if reserved, let port = NWEndpoint.Port(rawValue: UInt16(bigEndian: address.sin_port)) { return (udp, port) }
        close(udp)
    }
    throw ImpairmentFailure(description: "No paired TCP/UDP fixture port was available")
}

private func plainTCP() -> NWParameters {
    let tcp = NWProtocolTCP.Options()
    tcp.noDelay = true
    return NWParameters(tls: nil, tcp: tcp)
}

private func waitUntilListening(_ listener: NWListener, queue: DispatchQueue) -> Bool {
    let settled = DispatchSemaphore(value: 0), ready = Shared(false)
    listener.stateUpdateHandler = { state in
        switch state {
        case .ready: ready.update { $0 = true }; settled.signal()
        case .failed, .cancelled: settled.signal()
        default: break
        }
    }
    listener.start(queue: queue)
    let listening = settled.wait(timeout: .now() + 5) == .success && ready.get()
    listener.stateUpdateHandler = nil
    if !listening { listener.cancel() }
    return listening
}

// Network.framework can refuse a loopback number that raw sockets just bound, for instance while many
// outbound connections hold it. Move to a fresh TCP/UDP pair instead of failing the scenario; the
// returned descriptor keeps the UDP number reserved until the caller closes it.
private func listenOnFreePair(queue: DispatchQueue, parameters: () throws -> NWParameters,
                              accept: @escaping (NWConnection, NWEndpoint.Port) -> Void)
    throws -> (listener: NWListener, port: NWEndpoint.Port, udpReservation: Int32) {
    for _ in 0..<40 {
        let reservation = try reservePort()
        let configured = try parameters()
        configured.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: reservation.port)
        let listener = try NWListener(using: configured)
        let port = reservation.port
        listener.newConnectionHandler = { accept($0, port) }
        if waitUntilListening(listener, queue: queue) { return (listener, port, reservation.descriptor) }
        close(reservation.descriptor)
    }
    throw FixtureUnavailable(description: "No loopback TCP/UDP port pair could be bound")
}

// Forwards TLS and DTLS ciphertext between the viewer and the host. Each UDP direction applies
// its armed impairment in arrival order; TCP can share the downlink's serialization rate.
private final class ImpairmentProxy: @unchecked Sendable {
    struct Counts {
        var forwarded = 0, dropped = 0, bytes = 0, promptCopies = 0
        var reliableBytes = 0
        var maxReleaseLag: TimeInterval = 0
        var reliableMaxReleaseLag: TimeInterval = 0
    }
    private enum CopyReceipt { case dropped(at: TimeInterval), repeated }
    private struct Direction {
        var random: SplitMix64
        var dropping = false
        var index = 0
        var busyUntil: TimeInterval = 0
        var lastRelease: TimeInterval = 0
        var counts = Counts()
        var copiesBySize: [Int: CopyReceipt] = [:]

        mutating func serialize(bytes: Int, arrivedAt now: TimeInterval, rate: Double) -> TimeInterval {
            busyUntil = max(now, busyUntil) + Double(bytes) / rate
            return busyUntil
        }
    }
    private let queue = DispatchQueue(label: "checks.media-impairment.proxy", qos: .userInteractive)
    private let hostPort: NWEndpoint.Port
    private var listeners: [NWListener] = []
    private var connections: [NWConnection] = []
    private var toViewer: Direction, toHost: Direction
    private var downlink: Impairment?, uplink: Impairment?
    private var armedAt: TimeInterval = 0
    private var measurementEndsAt: TimeInterval = 0
    private var stopped = false
    // One-way delay of the TCP legs, which carry the control connection.
    private var controlDelay: TimeInterval = 0
    private var limitTCPDownlink = false

    init(hostPort: NWEndpoint.Port, seed: UInt64) {
        self.hostPort = hostPort
        toViewer = Direction(random: SplitMix64(state: seed))
        toHost = Direction(random: SplitMix64(state: seed ^ 0xA5A5_5A5A_DEAD_BEEF))
    }

    func start() throws -> NWEndpoint.Port {
        for _ in 0..<10 {
            let bound = try listenOnFreePair(queue: queue, parameters: plainTCP) { [weak self] connection, _ in
                self?.relayTCP(connection)
            }
            close(bound.udpReservation)
            let udpParameters = NWParameters.udp
            udpParameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: bound.port)
            let udp = try NWListener(using: udpParameters)
            udp.newConnectionHandler = { [weak self] in self?.relayUDP($0) }
            if waitUntilListening(udp, queue: queue) {
                queue.sync { listeners = [bound.listener, udp] }
                return bound.port
            }
            bound.listener.cancel()
        }
        throw FixtureUnavailable(description: "Impairment proxy could not bind a TCP/UDP port pair")
    }

    /// `downlink` shapes host-to-viewer datagrams (video), `uplink` the viewer's feedback.
    func arm(downlink: Impairment?, uplink: Impairment?, controlDelay: TimeInterval,
             limitTCPDownlink: Bool, measurementDuration: TimeInterval) {
        queue.sync {
            self.controlDelay = controlDelay
            self.limitTCPDownlink = limitTCPDownlink
            self.downlink = downlink; self.uplink = uplink
            armedAt = SessionClock.uptime
            measurementEndsAt = armedAt + measurementDuration
            toViewer.index = 0; toHost.index = 0
            toViewer.counts = Counts(); toHost.counts = Counts()
            toViewer.copiesBySize.removeAll(); toHost.copiesBySize.removeAll()
        }
    }

    func counts() -> (toViewer: Counts, toHost: Counts) { queue.sync { (toViewer.counts, toHost.counts) } }

    func stop() {
        queue.sync {
            stopped = true
            listeners.forEach { $0.cancel() }
            connections.forEach { $0.cancel() }
            listeners.removeAll(); connections.removeAll()
        }
    }

    private func pair(_ incoming: NWConnection, _ upstream: NWConnection, ready: @escaping () -> Void) {
        connections += [incoming, upstream]
        var pending = 2
        for connection in [incoming, upstream] {
            connection.stateUpdateHandler = { [weak self] state in
                guard let self, !self.stopped else { return }
                switch state {
                case .ready: pending -= 1; if pending == 0 { ready() }
                case .failed, .cancelled: incoming.cancel(); upstream.cancel()
                default: break
                }
            }
            connection.start(queue: queue)
        }
    }

    private func relayTCP(_ incoming: NWConnection) {
        let upstream = NWConnection(host: "127.0.0.1", port: hostPort, using: plainTCP())
        pair(incoming, upstream) { [weak self] in
            self?.copyStream(from: incoming, lane: Lane(upstream))
            self?.copyStream(from: upstream, lane: Lane(incoming, reliableDownlink: true))
        }
    }

    static let maximumTCPChunk = 64 * 1_024

    private func copyStream(from source: NWConnection, lane: Lane) {
        source.receive(minimumIncompleteLength: 1, maximumLength: Self.maximumTCPChunk) { [weak self] data, _, complete, error in
            guard let self, !self.stopped, error == nil, let data, !data.isEmpty, !complete else {
                source.cancel(); lane.destination.cancel()
                return
            }
            let now = SessionClock.uptime
            let serializedAt = if lane.reliableDownlink, self.limitTCPDownlink, let rate = self.downlink?.bytesPerSecond {
                self.toViewer.serialize(bytes: data.count, arrivedAt: now, rate: rate)
            } else { now }
            lane.pending.append((serializedAt + self.controlDelay, data))
            self.drain(lane)
            if serializedAt > now {
                // Let TCP backpressure the source rather than queuing its unserved bytes in the proxy.
                self.queue.asyncAfter(deadline: .now() + (serializedAt - now)) { [weak self] in
                    self?.copyStream(from: source, lane: lane)
                }
            } else {
                self.copyStream(from: source, lane: lane)
            }
        }
    }

    // One lane per relayed direction: data leaves in arrival order even when its timers are late.
    private final class Lane {
        let destination: NWConnection
        let reliableDownlink: Bool
        var pending: [(release: TimeInterval, data: Data)] = []
        var head = 0
        var scheduled = false
        init(_ destination: NWConnection, reliableDownlink: Bool = false) {
            self.destination = destination; self.reliableDownlink = reliableDownlink
        }
    }

    private func relayUDP(_ incoming: NWConnection) {
        let upstream = NWConnection(host: "127.0.0.1", port: hostPort, using: .udp)
        pair(incoming, upstream) { [weak self] in
            self?.copyDatagrams(from: incoming, lane: Lane(upstream), towardViewer: false)
            self?.copyDatagrams(from: upstream, lane: Lane(incoming), towardViewer: true)
        }
    }

    private func copyDatagrams(from source: NWConnection, lane: Lane, towardViewer: Bool) {
        source.receiveMessage { [weak self] data, _, _, error in
            guard let self, !self.stopped, error == nil, let data, !data.isEmpty else { return }
            if let release = self.schedule(bytes: data.count, towardViewer: towardViewer) {
                lane.pending.append((release, data))
                self.drain(lane, udpTowardViewer: towardViewer)
            }
            self.copyDatagrams(from: source, lane: lane, towardViewer: towardViewer)
        }
    }

    private func drain(_ lane: Lane, udpTowardViewer: Bool? = nil) {
        guard !stopped else { return }
        let now = SessionClock.uptime
        while lane.head < lane.pending.count, lane.pending[lane.head].release <= now + 0.000_2 {
            let (release, data) = lane.pending[lane.head]
            if now < measurementEndsAt, let udpTowardViewer {
                if udpTowardViewer { toViewer.counts.maxReleaseLag = max(toViewer.counts.maxReleaseLag, now - release) }
                else { toHost.counts.maxReleaseLag = max(toHost.counts.maxReleaseLag, now - release) }
            }
            lane.destination.send(content: data, completion: .idempotent)
            if lane.reliableDownlink, now < measurementEndsAt {
                toViewer.counts.reliableBytes += data.count
                toViewer.counts.reliableMaxReleaseLag = max(toViewer.counts.reliableMaxReleaseLag, now - release)
            }
            lane.head += 1
        }
        if lane.head == lane.pending.count { lane.pending.removeAll(keepingCapacity: true); lane.head = 0; return }
        if lane.head >= 512 { lane.pending.removeFirst(lane.head); lane.head = 0 }
        guard !lane.scheduled else { return }
        lane.scheduled = true
        queue.asyncAfter(deadline: .now() + max(0.000_2, lane.pending[lane.head].release - now)) { [weak self] in
            lane.scheduled = false
            self?.drain(lane, udpTowardViewer: udpTowardViewer)
        }
    }

    // Returns when the datagram leaves the impaired link, or nil when the link drops it.
    private func schedule(bytes: Int, towardViewer: Bool) -> TimeInterval? {
        let now = SessionClock.uptime
        let model = towardViewer ? downlink : uplink
        var state = towardViewer ? toViewer : toHost
        defer { if towardViewer { toViewer = state } else { toHost = state } }
        func dropped() -> TimeInterval? { state.counts.dropped += 1; return nil }
        guard let model else { state.counts.forwarded += 1; state.counts.bytes += bytes; return now }
        let index = state.index
        state.index += 1
        var promptCopy = false
        if let rule = model.firstCopyLoss, rule.sizes.contains(bytes) {
            switch state.copiesBySize[bytes] {
            case nil:
                state.copiesBySize[bytes] = .dropped(at: now)
                return dropped()
            case .dropped(let first):
                state.copiesBySize[bytes] = .repeated
                promptCopy = now - first < rule.promptWithin
            case .repeated:
                break
            }
        }
        if now - armedAt >= model.dropAfter, model.drop?(bytes, index) == true { return dropped() }
        if let outage = model.outage, outage.contains(now - armedAt) { return dropped() }
        if let burst = model.burst {
            if state.dropping { if state.random.unit() < burst.exit { state.dropping = false } }
            else if state.random.unit() < burst.enter { state.dropping = true }
            if state.dropping { return dropped() }
        }
        if model.loss > 0, state.random.unit() < model.loss { return dropped() }
        var release = now
        if let rate = model.bytesPerSecond {
            // A serializing bottleneck with a tail-drop queue.
            let queued = max(0, state.busyUntil - now) * rate
            guard queued + Double(bytes) <= Double(model.queueBytes) else { return dropped() }
            release = state.serialize(bytes: bytes, arrivedAt: now, rate: rate)
        }
        release += model.delay + (model.jitter > 0 ? state.random.unit() * model.jitter : 0)
        release = max(release, state.lastRelease)
        state.lastRelease = release
        state.counts.forwarded += 1; state.counts.bytes += bytes
        if promptCopy { state.counts.promptCopies += 1 }
        return release
    }
}

private func fixturePacket(sequence: UInt32, idr: Bool, bytes: Int) -> VideoPacket {
    let filler = UInt8(truncatingIfNeeded: sequence &* 31 &+ 7)
    let nal = Data([idr ? 0x65 : 0x41]) + Data(repeating: filler, count: max(1, bytes - 1))
    var avcc = Data()
    avcc.put(UInt32(nal.count))
    avcc.append(nal)
    return VideoPacket(sequence: sequence, sps: idr ? Data([0x67, 0x42, 0x00, 0x1F]) : Data(),
                       pps: idr ? Data([0x68, 0xCE, 0x06]) : Data(), avcc: avcc)
}

private struct Scenario {
    var name: String
    // Use the relay media policy over the transparent ciphertext proxy.
    var relayed = false
    var settings = StreamSettings(longestEdge: 1920, framesPerSecond: 60, megabits: 12)
    var seconds: TimeInterval = 4
    var idrBytes = 96 * 1_024
    // Bytes of predicted frame `index` at the currently applied settings; nil leaves the screen still.
    var frameBytes: @Sendable (StreamSettings, Int) -> Int? = { settings, _ in
        settings.megabits * 125_000 / settings.framesPerSecond * 6 / 10
    }
    var restartFramePatternAfterKeyframe = false
    var initialHostSchedulingStall: TimeInterval?
    var downlink: Impairment?
    var uplink: Impairment?
    var controlDelay: TimeInterval = 0
    var recordHostRecoveryControls = false
    var limitTCPDownlink = false
    var seed: UInt64 = 20_261_121
}

private struct Outcome {
    var decoded = 0
    var decodedBytes = 0
    var submitted = 0
    // Fixture frame sizes submitted but never decoded.
    var undecodedFrameBytes: [Int] = []
    var creditBlocked = 0
    var returnedCredits = 0
    var hostSchedulingGap: TimeInterval = 0
    var viewerSchedulingGap: TimeInterval = 0
    var missedCaptureTicks: UInt = 0
    var recoveries = 0
    var states: [String] = []
    var reductions = 0
    var finalSettings: StreamSettings
    var longestGap: TimeInterval = 0
    var highestLoss = 0.0
    var errors: [String] = []
    // Seconds from handing a frame to the host session until the viewer decoded it.
    var latencies: [TimeInterval] = []
    // Seconds each recovery took on the viewer, from "recovering" to a committed path.
    var recoveryTimes: [TimeInterval] = []
    var hostRecoveryControls: [MediaControl] = []
    // Applied settings over time, as seconds after arming and megabits@fps.
    var timeline: [String] = []
    // Diagnostic codes of the causes that moved video to another path (see MediaSwitchCause).
    var switches: [Int] = []
    var toViewer = ImpairmentProxy.Counts()
    var toHost = ImpairmentProxy.Counts()
    var usedTCP: Bool { states.contains { $0 != "UDP 视频" && $0.contains("TCP") } }
    /// Frame latency in milliseconds at a share of the decoded frames, 0 without frames.
    func latency(_ share: Double) -> Int {
        guard !latencies.isEmpty else { return 0 }
        let sorted = latencies.sorted()
        return Int(sorted[min(sorted.count - 1, Int(Double(sorted.count) * share))] * 1_000)
    }
    var summary: String {
        "decoded=\(decoded)/\(submitted) blocked=\(creditBlocked) recoveries=\(recoveries) reductions=\(reductions) "
            + "final=\(finalSettings.summary) latency p50/p95/max=\(latency(0.5))/\(latency(0.95))/\(latency(1))ms "
            + "longestGap=\(Int(longestGap * 1_000))ms loss=\(String(format: "%.3f", highestLoss)) "
            + "linkDropped=\(toViewer.dropped)/\(toViewer.dropped + toViewer.forwarded) tcp=\(usedTCP) tcpBytes=\(toViewer.reliableBytes) switches=\(switches) "
            + "captureTicksCoalesced=\(missedCaptureTicks) proxyReleaseLagDown/Up=\(Int(toViewer.maxReleaseLag * 1_000))/\(Int(toHost.maxReleaseLag * 1_000))ms "
            + "tcpReleaseLag=\(Int(toViewer.reliableMaxReleaseLag * 1_000))ms credits=\(returnedCredits) "
            + "mediaSchedulingGapHost/Viewer=\(Int(hostSchedulingGap * 1_000))/\(Int(viewerSchedulingGap * 1_000))ms "
            + "recoveryMs=\(recoveryTimes.map { Int($0 * 1_000) }) timeline=\(timeline.joined(separator: " "))"
    }
}

// The host stands in for capture and encoder: one frame per tick while the receiver grants credit,
// a keyframe when the session asks to recover. The viewer runs the app's quality policy on real samples.
private func play(_ scenario: Scenario) throws -> Outcome {
    let key = try PairingKey.generate()
    let work = DispatchQueue(label: "checks.media-impairment.work", qos: .userInteractive)
    let streaming = DispatchSemaphore(value: 0)
    let outcome = Shared(Outcome(finalSettings: scenario.settings))
    let hostMedia = Shared<MediaSession?>(nil), viewerMedia = Shared<MediaSession?>(nil), hostPeers = Shared<[Peer]>([])
    let finished = Shared(false)
    func fail(_ message: String) {
        guard !finished.get() else { return }
        outcome.update { if $0.errors.count < 8 { $0.errors.append(message) } }
    }
    let armedAt = Shared<TimeInterval?>(nil)
    // `--trace` prints states, switch transactions and settings with the time since the link was armed.
    let tracing = CommandLine.arguments.contains("--trace")
    func trace(_ text: @autoclosure () -> String) {
        guard tracing, let armed = armedAt.get() else { return }
        print(String(format: "TRACE %7.3f ", SessionClock.now - armed) + text())
    }
    func traceControl(_ side: String, _ message: Message) {
        guard tracing, message.kind == .mediaControl, let value = try? MediaControl.read(message.payload),
              value.operation != .stats else { return }
        // Read from the encoded message, so the harness also builds against revisions without the field.
        let fast = String(decoding: message.payload, as: UTF8.self).contains("\"fast\":true")
        trace("\(side) received \(value.operation.rawValue) \(value.path ?? "") epoch \(value.transportEpoch.map(String.init) ?? "-")"
              + (fast ? " fast" : "") + (value.mediaFailure == true ? " mediaFailure" : ""))
    }

    // Synthetic encoder state, owned by `work`.
    var applied = scenario.settings, sequence: UInt32 = 0, frameIndex = 0
    var outstanding = Set<UInt32>(), window = MediaBufferLimits.legacyFrameWindow
    var producing = false, held = true, timer: DispatchSourceTimer?
    let submitted = Shared<[UInt32: (idr: Bool, packet: VideoPacket, at: TimeInterval)]>([:])
    func submit(idr: Bool, bytes: Int, to media: MediaSession) {
        sequence &+= 1
        outstanding.insert(sequence)
        let packet = fixturePacket(sequence: sequence, idr: idr, bytes: bytes)
        submitted.update { $0[sequence] = (idr, packet, SessionClock.uptime) }
        outcome.update { $0.submitted += 1 }
        media.sendVideo(packet)
    }
    func tick() {
        guard producing, !held, let media = hostMedia.get() else { return }
        defer { frameIndex += 1 }
        guard let bytes = scenario.frameBytes(applied, frameIndex) else { return }
        guard outstanding.count < window else { outcome.update { $0.creditBlocked += 1 }; return }
        submit(idr: false, bytes: bytes, to: media)
    }
    func schedule() {
        timer?.cancel()
        let source = DispatchSource.makeTimerSource(flags: .strict, queue: work)
        let interval = 1 / Double(applied.framesPerSecond)
        source.schedule(deadline: .now() + interval, repeating: interval, leeway: .microseconds(500))
        source.setEventHandler {
            if let expirations = timer?.data, expirations > 1 {
                outcome.update { $0.missedCaptureTicks += expirations - 1 }
            }
            tick()
        }
        timer = source
        source.resume()
    }

    let bound = try listenOnFreePair(queue: DispatchQueue(label: "checks.media-impairment.host"), parameters: {
        try MediaSecureTransport.tlsParameters(key: key, roles: MediaChannelRole.desktopRoles)
    }) { connection, port in
        let peer = Peer(connection: connection)
        hostPeers.update { $0.append(peer) }
        peer.onClose = { fail("host peer: \($0)") }
        peer.onReady = { [weak peer] in
            guard let peer else { return }
            if let role = MediaSecureTransport.negotiatedRole(on: connection), role != .control {
                hostMedia.get()?.acceptAuxiliary(peer, role: role)
                return
            }
            do {
                let media = try MediaSession.host(control: peer, key: key, port: port.rawValue, settings: scenario.settings)
                hostMedia.update { $0 = media }
                media.onReceiveFrameWindow = { limit in work.async { window = limit ?? MediaBufferLimits.legacyFrameWindow } }
                media.onAcknowledged = { number in
                    work.async {
                        if outstanding.remove(number) != nil { outcome.update { $0.returnedCredits += 1 } }
                    }
                }
                media.onMediaSchedulingGap = { gap in
                    outcome.update { $0.hostSchedulingGap = max($0.hostSchedulingGap, gap) }
                    trace("host media queue gap \(gap)s")
                }
                if let stall = scenario.initialHostSchedulingStall {
                    media.onHostStreamPrepared = { [weak media] _ in
                        media?.onHostStreamPrepared = nil
                        Thread.sleep(forTimeInterval: stall)
                    }
                }
                media.onPrepareRecovery = { complete in work.async { held = true; outstanding.removeAll(); complete(true) } }
                media.onProduceRecoveryFrame = { [weak media] in
                    work.async {
                        guard let media else { return }
                        if producing { outcome.update { $0.recoveries += 1 } }
                        if scenario.restartFramePatternAfterKeyframe { frameIndex = 0 }
                        trace("host produces keyframe")
                        submit(idr: true, bytes: scenario.idrBytes, to: media)
                    }
                }
                media.onResumeFrames = { work.async { held = false; if !producing { producing = true; schedule(); streaming.signal() } } }
                peer.onMessageHandled = { message, resume in
                    // A recovery transcript starts after the host confirms the initial stream.
                    if scenario.recordHostRecoveryControls, armedAt.get() != nil, message.kind == .mediaControl,
                       let control = try? MediaControl.read(message.payload), control.transactionID != nil {
                        outcome.update { $0.hostRecoveryControls.append(control) }
                    }
                    traceControl("host", message)
                    _ = media.receive(message)
                    resume()
                }
                media.start()
            } catch { fail("host setup: \(error)") }
        }
        peer.start()
    }
    let listener = bound.listener, hostPort = bound.port
    close(bound.udpReservation)
    let proxy = ImpairmentProxy(hostPort: hostPort, seed: scenario.seed)
    let proxyPort = try proxy.start()
    let client = Peer(connection: NWConnection(host: "127.0.0.1", port: proxyPort,
                                               using: try MediaSecureTransport.tlsParameters(key: key, roles: [.control])))
    defer {
        finished.update { $0 = true }
        work.sync { timer?.cancel(); timer = nil; producing = false }
        viewerMedia.get()?.stop(); hostMedia.get()?.stop()
        client.close("impairment fixture finished")
        hostPeers.get().forEach { $0.close("impairment fixture finished") }
        proxy.stop(); listener.cancel()
    }
    client.onClose = { fail("viewer control: \($0)") }
    var quality = try MediaQualityPolicy(hostDefault: scenario.settings, preferred: scenario.settings, applied: scenario.settings,
                                         bitRates: StreamSettings.adaptiveBitRates, appliedSize: (1920, 1200), now: SessionClock.now)
    var lastDecodedAt: TimeInterval?
    // Stands in for the settings request and its confirmation over the control connection.
    func apply(_ next: StreamSettings) {
        let inPlace = next.framesPerSecond == applied.framesPerSecond && next.longestEdge == applied.longestEdge
        work.asyncAfter(deadline: .now() + 0.02) {
            guard !finished.get() else { return }
            applied = next
            hostMedia.get()?.updateSettings(next, restartsStream: !inPlace)
            viewerMedia.get()?.updateSettings(next, restartsStream: !inPlace)
            _ = quality.confirmApplied(next, now: SessionClock.now)
            let elapsed = armedAt.get().map { SessionClock.now - $0 } ?? 0
            trace("settings \(next.summary)")
            outcome.update {
                $0.finalSettings = next
                if $0.timeline.count < 24 { $0.timeline.append(String(format: "%.1fs:%d@%d", elapsed, next.megabits, next.framesPerSecond)) }
            }
            if !inPlace { schedule() }
        }
    }
    client.onReady = {
        do {
            let media = try MediaSession.viewer(control: client, key: key, host: "127.0.0.1", port: proxyPort.rawValue,
                                                settings: scenario.settings, udpEnabled: true, relayedDatagram: scenario.relayed)
            viewerMedia.update { $0 = media }
            media.onMediaSchedulingGap = { gap in
                outcome.update { $0.viewerSchedulingGap = max($0.viewerSchedulingGap, gap) }
                trace("viewer media queue gap \(gap)s")
            }
            let recoveringSince = Shared<TimeInterval?>(nil)
            media.onState = { state in
                outcome.update { if $0.states.last != state, $0.states.count < 64 { $0.states.append(state) } }
                trace("viewer state \(state)")
                if state == "正在恢复画面" { recoveringSince.update { $0 = $0 ?? SessionClock.now } }
                else if state.hasSuffix("视频"), let since = recoveringSince.get() {
                    recoveringSince.update { $0 = nil }
                    outcome.update { if $0.recoveryTimes.count < 32 { $0.recoveryTimes.append(SessionClock.now - since) } }
                }
            }
            media.onPathSwitch = { _, cause in outcome.update { if $0.switches.count < 16 { $0.switches.append(cause.diagnosticCode) } } }
            media.onDatagramLoss = { fraction in if let fraction { outcome.update { $0.highestLoss = max($0.highestLoss, fraction) } } }
            media.onLocalNetwork = { local in work.async { quality.setLocalNetwork(local, now: SessionClock.now) } }
            media.onReduceLoad = { cause in
                work.async {
                    outcome.update { $0.reductions += 1 }
                    if let next = quality.reduceLoad(for: cause, severe: cause == .network, now: SessionClock.now) { apply(next) }
                }
            }
            media.onSample = { sample in
                trace(String(format: "viewer sample %.2fs: %d decoded, %.2f Mbps received",
                             sample.duration, sample.decodedFrames, sample.receivedMegabits ?? 0))
                work.async { if let next = quality.observe(sample, now: SessionClock.now) { apply(next) } }
            }
            media.onVideo = { frame, complete in
                var expected: (idr: Bool, packet: VideoPacket, at: TimeInterval)?
                submitted.update { expected = $0.removeValue(forKey: frame.packet.sequence) }
                guard let expected, expected.idr == frame.header.isIDR,
                      frame.packet.avcc == expected.packet.avcc, frame.packet.sps == expected.packet.sps,
                      frame.packet.pps == expected.packet.pps else {
                    fail("frame \(frame.packet.sequence) changed in transit")
                    complete(false)
                    return
                }
                let now = SessionClock.uptime
                work.async {
                    if producing, let last = lastDecodedAt { outcome.update { $0.longestGap = max($0.longestGap, now - last) } }
                    lastDecodedAt = now
                }
                outcome.update { $0.decoded += 1; $0.decodedBytes += frame.packet.avcc.count; $0.latencies.append(now - expected.at) }
                if expected.idr { trace("viewer decoded keyframe sequence \(frame.packet.sequence)") }
                complete(true)
            }
            client.onMessageHandled = { message, resume in traceControl("viewer", message); _ = media.receive(message); resume() }
            media.start()
        } catch { fail("viewer setup: \(error)") }
    }
    client.start()
    guard streaming.wait(timeout: .now() + 10) == .success else {
        throw ImpairmentFailure(description: "Video never started: \(outcome.get().states) \(outcome.get().errors)")
    }
    // Another process holding the UDP number leaves the unimpaired session on TCP: nothing to measure.
    let udpLabel = scenario.relayed ? "中继 UDP 视频" : "UDP 视频"
    if scenario.relayed {
        let deadline = SessionClock.now + 5
        while outcome.get().states.last != udpLabel && SessionClock.now < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        if outcome.get().states.last == udpLabel {
            outcome.update { $0.states = [udpLabel]; $0.switches.removeAll() }
        }
    }
    guard outcome.get().states.last == udpLabel else {
        throw FixtureUnavailable(description: "Clean loopback did not start on UDP: \(outcome.get().states)")
    }
    proxy.arm(downlink: scenario.downlink, uplink: scenario.uplink, controlDelay: scenario.controlDelay,
              limitTCPDownlink: scenario.limitTCPDownlink, measurementDuration: scenario.seconds)
    armedAt.update { $0 = SessionClock.now }
    Thread.sleep(forTimeInterval: scenario.seconds)
    let counts = proxy.counts()
    var result = outcome.get()
    result.toViewer = counts.toViewer
    result.toHost = counts.toHost
    // `fixturePacket` adds a 4-byte length to a NAL one byte shorter than the frame size.
    result.undecodedFrameBytes = submitted.get().values.map { $0.packet.avcc.count - 3 }
    return result
}

@main
private struct MediaImpairmentChecks {
    static func main() {
        var failures = 0
        // `--only <text>` plays just the scenarios whose name contains the text.
        let only = CommandLine.arguments.firstIndex(of: "--only").flatMap { index in
            CommandLine.arguments.indices.contains(index + 1) ? CommandLine.arguments[index + 1] : nil
        }
        func run(_ scenario: Scenario, _ verify: ((Outcome) throws -> Void)?) {
            if let only, !scenario.name.contains(only) { return }
            do {
                var attempt = 1
                var played: Outcome?
                while played == nil {
                    do { played = try play(scenario) }
                    catch let unavailable as FixtureUnavailable {
                        guard attempt < 3 else { throw unavailable }
                        attempt += 1
                        print("RETRY \(scenario.name): \(unavailable)")
                    }
                }
                guard let outcome = played else { return }
                print("IMPAIRMENT \(scenario.name): \(outcome.summary)")
                guard let verify else { return }
                try expect(outcome.errors.isEmpty, "session errors: \(outcome.errors)")
                try verify(outcome)
                print("PASS \(scenario.name)")
            } catch {
                failures += 1
                print("FAIL \(scenario.name): \(error)")
            }
        }

        // `--matrix` prints the measurements of a wider set of links without asserting on them, for
        // comparing transport changes; the default run is the pass/fail subset below.
        if CommandLine.arguments.contains("--matrix") {
            for scenario in matrix() { run(scenario, nil) }
            exit(failures > 0 ? 1 : 0)
        }

        run(Scenario(name: "A clean link keeps UDP, the chosen bitrate and an unbroken reference chain")) { outcome in
            try expect(!outcome.usedTCP && outcome.recoveries == 0, "A clean link recovered or left UDP: \(outcome.states)")
            try expect(outcome.finalSettings.megabits == 12, "A clean link lowered the bitrate")
            try expect(outcome.decoded >= 180, "A clean link delivered too few frames")
        }

        var selective = Scenario(name: "Relay UDP tolerates loss of the usual challenge size", relayed: true)
        // Drop every record whose ciphertext length matches a 1024-byte challenge here.
        // This may also catch ordinary video fragments of the same size.
        selective.downlink = Impairment(drop: { bytes, _ in bytes == 1_061 })
        run(selective) { outcome in
            try expect(outcome.toViewer.dropped >= 5, "No sustained challenge-sized loss")
            try expect(!outcome.usedTCP && outcome.states.last == "中继 UDP 视频" && outcome.decoded >= 150,
                       "Video with a working large datagram path fell back: \(outcome.states)")
        }

        var recovery = Scenario(name: "Relay recovery rechecks a previously usable UDP route after a short outage",
                                relayed: true, seconds: 15)
        recovery.downlink = Impairment(outage: 5.5...6.8)
        recovery.uplink = recovery.downlink
        run(recovery) { outcome in
            try expect(outcome.usedTCP && outcome.switches.filter { $0 == 14 }.count == 1,
                       "Sustained outage did not cause one liveness fallback: \(outcome.states)")
            try expect(outcome.states.last == "中继 UDP 视频" && outcome.switches.last == MediaSwitchCause.policy(.recoveryProbe).diagnosticCode,
                       "Restored relay path did not resume after verified echoes and a keyframe: \(outcome.states)")
            try expect(outcome.longestGap < 2.5 && outcome.decoded > 600, "Recovery stalled playback")
        }
        recovery.name = "Relay recovery holds reliable video when only smaller challenges return"
        recovery.downlink = Impairment(outage: 5.5...6.8, dropAfter: 5.5, drop: { bytes, _ in bytes > 1_100 })
        run(recovery) { outcome in
            try expect(outcome.usedTCP && outcome.states.last == "TCP 视频" &&
                       !outcome.switches.contains(MediaSwitchCause.policy(.recoveryProbe).diagnosticCode),
                       "Small probes displaced reliable playback: \(outcome.states)")
            try expect(outcome.longestGap < 2.5 && outcome.decoded > 600, "Failed UDP probe stalled reliable video")
        }

        var light = Scenario(name: "Two percent random loss in both directions is repaired on UDP without lowering quality")
        light.downlink = Impairment(loss: 0.02)
        light.uplink = Impairment(loss: 0.02)
        run(light) { outcome in
            try expect(outcome.toViewer.dropped >= 20, "The proxy dropped too little to exercise repair")
            try expect(!outcome.usedTCP, "Light loss moved video off UDP: \(outcome.states)")
            try expect(outcome.finalSettings.megabits == 12, "Light loss lowered the bitrate")
            try expect(outcome.decoded >= 150 && outcome.recoveries <= 1, "Light loss broke playback")
        }

        var lossy = Scenario(name: "Five percent random loss without delay growth keeps the chosen bitrate")
        lossy.seconds = 6
        lossy.downlink = Impairment(loss: 0.05)
        lossy.uplink = Impairment(loss: 0.05)
        run(lossy) { outcome in
            try expect(outcome.toViewer.dropped >= 150, "The proxy dropped too little to look like a lossy path")
            try expect(outcome.finalSettings == lossy.settings, "Loss the transport repaired lowered the quality")
            try expect(!outcome.usedTCP && outcome.decoded >= 300, "A lossy but uncongested path broke playback: \(outcome.states)")
        }

        var jittery = Scenario(name: "Delay jitter without loss keeps the chosen bitrate")
        jittery.seconds = 6
        jittery.downlink = Impairment(delay: 0.02, jitter: 0.04)
        jittery.uplink = Impairment(delay: 0.02, jitter: 0.04)
        run(jittery) { outcome in
            try expect(outcome.finalSettings == jittery.settings, "Jitter alone lowered the quality")
            try expect(!outcome.usedTCP && outcome.recoveries == 0 && outcome.decoded >= 250, "Jitter alone broke playback")
        }

        var feedbackLoss = Scenario(name: "Lost UDP receipts do not restart video the viewer already decoded")
        // Keep the 1024-byte challenge traffic and drop small DTLS feedback on the uplink.
        feedbackLoss.uplink = Impairment(drop: { bytes, _ in bytes < 512 })
        run(feedbackLoss) { outcome in
            try expect(outcome.toHost.dropped >= 100, "The proxy did not suppress UDP feedback")
            try expect(outcome.finalSettings == feedbackLoss.settings, "Feedback-only loss lowered the quality")
            try expect(!outcome.usedTCP && outcome.recoveries == 0 && outcome.decoded >= 180,
                       "Feedback-only loss restarted the UDP stream or broke playback")
        }

        var stalledHost = Scenario(name: "A host scheduling stall during UDP preparation preserves playback")
        stalledHost.seconds = 6
        stalledHost.initialHostSchedulingStall = 0.5
        run(stalledHost) { outcome in
            try expect(outcome.hostSchedulingGap >= 0.5, "The host media queue did not observe the injected stall")
            try expect(outcome.finalSettings == stalledHost.settings, "The host stall lowered the quality")
            try expect(!outcome.usedTCP && outcome.decoded >= 250, "The host stall broke sustained UDP playback")
        }

        var narrow = Scenario(name: "A bottleneck a third of the stream still lowers the bitrate to what it carries")
        let bottleneckRate = 500_000.0
        narrow.seconds = 12
        // A new path needs some low-queue frames to measure its baseline before full-motion video.
        narrow.restartFramePatternAfterKeyframe = true
        narrow.frameBytes = { settings, index in
            index < 12 ? 256 : settings.megabits * 125_000 / settings.framesPerSecond
        }
        narrow.downlink = Impairment(delay: 0.015, bytesPerSecond: bottleneckRate)
        narrow.uplink = Impairment(delay: 0.015)
        narrow.limitTCPDownlink = true
        run(narrow) { outcome in
            try expect(outcome.finalSettings.megabits <= 6, "Real congestion did not lower the bitrate")
            try expect(outcome.decoded >= 150, "Video stopped flowing through the bottleneck")
        }

        var fallback = narrow
        fallback.name = "The shared bottleneck remains after UDP video falls back to TCP"
        fallback.downlink?.outage = 0...5
        run(fallback) { outcome in
            try expect(outcome.usedTCP, "The UDP outage did not exercise TCP fallback")
            try expect(outcome.decoded >= 150, "Video stopped flowing after TCP fallback")
            // Allow one chunk at the measurement boundary for the proxy's scheduled sends.
            let budget = Int(bottleneckRate * fallback.seconds) + ImpairmentProxy.maximumTCPChunk
            try expect((1...budget).contains(outcome.toViewer.reliableBytes),
                       "TCP forwarded \(outcome.toViewer.reliableBytes) bytes under a \(budget)-byte bottleneck budget")
        }

        // Mark every sixth frame with a unique payload length. DTLS-GCM preserves the size difference,
        // so even interleaved copies can be paired in the proxy without inspecting the encrypted video.
        var typing = Scenario(name: "Single-fragment frames on a lossy path arrive from their second copy, not a repair round trip")
        typing.seconds = 8
        typing.idrBytes = 256
        typing.frameBytes = { _, index in index.isMultiple(of: 6) ? 600 + index / 6 : 256 }
        let oneWayDelay: TimeInterval = 0.08
        typing.downlink = Impairment(delay: oneWayDelay, firstCopyLoss: (600..<1_000, oneWayDelay))
        typing.uplink = Impairment(delay: oneWayDelay)
        run(typing) { outcome in
            let dropped = outcome.toViewer.dropped
            let prompt = outcome.toViewer.promptCopies
            // Count the next datagram of the same size only if it beat even one leg of the feedback
            // round trip. Deduct every undecoded marked frame, including those still in flight at
            // shutdown; an unmarked frame is never dropped here, so losing one says nothing about copies.
            let undecodedMarked = outcome.undecodedFrameBytes.filter { (600..<1_000).contains($0) }.count
            let promptAndDecoded = max(0, prompt - undecodedMarked)
            print("SMALL-FRAME first copies dropped=\(dropped) prompt second copies=\(prompt) "
                  + "undecoded marked=\(undecodedMarked) of \(outcome.undecodedFrameBytes.count) undecoded "
                  + "prompt and decoded at least=\(promptAndDecoded) latency p90=\(outcome.latency(0.9)) ms")
            try expect(dropped >= 40, "The proxy dropped too little to exercise small-frame loss")
            try expect(promptAndDecoded * 5 >= dropped * 4,
                       "Fewer than 80% of dropped small frames arrived promptly from a second copy")
            try expect(!outcome.usedTCP && outcome.decoded >= 380, "Small-frame loss broke playback")
        }

        // The last small frame before the screen goes still: lost whole, with nothing after it to reveal
        // the gap. The proxy drops the first copy of every such frame and lets later copies through.
        var tail = Scenario(name: "A lone small frame lost whole is sent again instead of replacing the reference chain")
        tail.seconds = 8
        tail.frameBytes = { _, index in index % 60 == 0 ? 600 : nil }
        let copies = Shared(0)
        tail.downlink = Impairment(delay: 0.01, drop: { bytes, _ in
            guard (640...760).contains(bytes) else { return false }
            copies.update { $0 += 1 }
            return copies.get() % 2 == 1
        })
        tail.uplink = Impairment(delay: 0.01)
        run(tail) { outcome in
            try expect(outcome.toViewer.dropped >= 6, "The proxy did not drop the lone frames")
            try expect(outcome.recoveries == 0 && !outcome.usedTCP, "A lost lone frame still forced a keyframe: \(outcome.recoveries)")
            try expect(outcome.decoded >= outcome.submitted - 1 && outcome.latency(1) <= 200,
                       "A lost lone frame was not delivered promptly: \(outcome.decoded)/\(outcome.submitted), \(outcome.latency(1)) ms")
        }

        // An outage breaks the reference chain. Verify the short exchange on the wire so
        // scheduling delay does not change which handshake the fixture observed.
        var outage = Scenario(name: "Recovery on the same path does not wait for extra control round trips")
        outage.seconds = 6
        outage.idrBytes = 24 * 1_024
        outage.downlink = Impairment(delay: 0.02, outage: 1.0...1.4)
        outage.uplink = Impairment(delay: 0.02, outage: 1.0...1.4)
        outage.controlDelay = 0.06
        outage.recordHostRecoveryControls = true
        run(outage) { outcome in
            try expect(outcome.recoveries >= 1 && !outcome.usedTCP, "The outage did not force a recovery on UDP: \(outcome.states)")
            let committed = outcome.hostRecoveryControls.filter { $0.operation == .committed }
            try expect(!committed.isEmpty, "The host did not receive a recovery commit")
            for confirmation in committed {
                let transaction = outcome.hostRecoveryControls.filter { $0.transactionID == confirmation.transactionID }
                let operations = transaction.map(\.operation.rawValue)
                guard let prepare = transaction.first, prepare.operation == .prepare, prepare.fast == true else {
                    throw ImpairmentFailure(description: "A committed recovery did not begin with fast prepare: \(operations)")
                }
                try expect(prepare.sessionID == confirmation.sessionID && prepare.transportEpoch == confirmation.transportEpoch &&
                           prepare.codecEpoch == confirmation.codecEpoch && prepare.path == "udp" && confirmation.path == prepare.path,
                           "Fast prepare and commit described different UDP streams: \(operations)")
                try expect(!transaction.contains { $0.operation == .ready || $0.operation == .decodedReady },
                           "The host received extra round-trip messages for a fast recovery: \(operations)")
            }
            guard let slowest = outcome.recoveryTimes.max() else { throw ImpairmentFailure(description: "No recovery was timed") }
            let recoveryLivenessLimit: TimeInterval = 0.5
            try expect(slowest <= recoveryLivenessLimit,
                       "Same-path recovery exceeded the \(Int(recoveryLivenessLimit * 1_000)) ms liveness bound: \(Int(slowest * 1_000)) ms")
            try expect(outcome.decoded >= 200, "Video did not resume after the recovery")
        }

        if failures > 0 { exit(1) }
    }

    static func matrix() -> [Scenario] {
        var scenarios: [Scenario] = []
        for loss in [0.05, 0.10, 0.15] {
            var scenario = Scenario(name: "random loss \(Int(loss * 100))% both directions")
            scenario.seconds = 10
            scenario.downlink = Impairment(loss: loss); scenario.uplink = Impairment(loss: loss)
            scenarios.append(scenario)
        }
        var bursts = Scenario(name: "burst loss, mean five datagrams, about 5%")
        bursts.seconds = 10
        bursts.downlink = Impairment(burst: (0.01, 0.2)); bursts.uplink = Impairment(loss: 0.02)
        scenarios.append(bursts)
        var jitter = Scenario(name: "20 ms delay plus 40 ms jitter, no loss")
        jitter.seconds = 8
        jitter.downlink = Impairment(delay: 0.02, jitter: 0.04); jitter.uplink = Impairment(delay: 0.02, jitter: 0.04)
        scenarios.append(jitter)
        var narrow = Scenario(name: "4 Mbps bottleneck under a 12 Mbps stream")
        narrow.seconds = 12
        narrow.downlink = Impairment(delay: 0.015, bytesPerSecond: 500_000); narrow.uplink = Impairment(delay: 0.015)
        scenarios.append(narrow)
        // A deep queue delays instead of dropping: delay grows for seconds before anything is lost.
        var bloated = Scenario(name: "4 Mbps bottleneck with a two-second queue under a 12 Mbps stream")
        bloated.seconds = 14
        bloated.downlink = Impairment(delay: 0.015, bytesPerSecond: 500_000, queueBytes: 1_000_000); bloated.uplink = Impairment(delay: 0.015)
        scenarios.append(bloated)
        var marginal = Scenario(name: "10 Mbps bottleneck with a one-second queue under a 12 Mbps stream")
        marginal.seconds = 14
        marginal.downlink = Impairment(delay: 0.015, bytesPerSecond: 1_250_000, queueBytes: 1_250_000); marginal.uplink = Impairment(delay: 0.015)
        scenarios.append(marginal)
        var bursty = Scenario(name: "six-frame bursts of 4x-budget frames, clean link with 10 ms delay")
        bursty.seconds = 8
        bursty.frameBytes = { settings, index in
            let budget = settings.megabits * 125_000 / settings.framesPerSecond
            return index % 60 < 6 ? budget * 4 : budget / 4
        }
        bursty.downlink = Impairment(delay: 0.01); bursty.uplink = Impairment(delay: 0.01)
        scenarios.append(bursty)
        var small = Scenario(name: "single-fragment frames with 5% loss")
        small.seconds = 8
        small.frameBytes = { _, _ in 600 }
        small.downlink = Impairment(loss: 0.05); small.uplink = Impairment(loss: 0.05)
        scenarios.append(small)
        var tail = Scenario(name: "one small frame a second, every second one lost whole")
        tail.seconds = 10
        tail.frameBytes = { _, index in index % 60 == 0 ? 600 : nil }
        let seen = Shared(0)
        tail.downlink = Impairment(delay: 0.01, drop: { bytes, _ in
            guard (640...760).contains(bytes) else { return false }
            seen.update { $0 += 1 }
            return seen.get() % 2 == 0
        })
        tail.uplink = Impairment(delay: 0.01)
        scenarios.append(tail)
        var outage = Scenario(name: "400 ms outage, then a 1 MB keyframe across 8% loss")
        outage.settings = StreamSettings(longestEdge: 1920, framesPerSecond: 60, megabits: 20)
        outage.seconds = 12
        outage.idrBytes = 1_024 * 1_024
        outage.downlink = Impairment(loss: 0.08, delay: 0.02, outage: 1.0...1.4)
        outage.uplink = Impairment(loss: 0.08, delay: 0.02, outage: 1.0...1.4)
        scenarios.append(outage)
        return scenarios
    }
}
