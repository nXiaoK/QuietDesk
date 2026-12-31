import Darwin
import Foundation
import Network
import QuietDeskCore

/// A test-only extension of media control. The production clients never
/// advertise, parse or send this field. SDP contains only local candidates.
struct Trial: Codable, Equatable {
    var kind: String
    let session: String
    let trial: String
    let mode: String
    let revision: UInt64
    var hostV1: Bool?
    var viewerV1: Bool?
    var allowed: Bool?
    var forceRelay: Bool?
    var privateRelay: Bool?
    var needsBilling: Bool?
    var sdp: String?
    var frame: Data?
    var sequence: UInt32?
    var decoded: Bool?
    var deliveryUS: Int64?
    var turnIngress: UInt64?
    var turnEgress: UInt64?
    var reason: String?

    func addressed(to binding: Trial) -> Bool {
        session == binding.session && trial == binding.trial && mode == binding.mode && revision == binding.revision
    }
    func next(_ operation: String) -> Trial {
        Trial(kind: operation, session: session, trial: trial, mode: mode, revision: revision)
    }
}

private struct Signal: Codable {
    let operation: String
    let webRTCVideoLabV1: Trial
}

/// One real authenticated control connection retains the normal QuietDesk
/// media route. For a relay-only trial, that route and all native auxiliary
/// streams use the opaque TCP fixture and UDP is disabled.
final class DesktopFixture: @unchecked Sendable {
    private struct State {
        var peers: [Peer] = []
        var control: Peer?
        var host: MediaSession?
        var viewer: MediaSession?
        var expected: VideoPacket?
        var submitted = 0.0
        var arrival = 0.0
        var decoded = false
        var active: MediaStreamID?
        var path: MediaSession.Path?
        var pending: Trial?
        var delivered: Trial?
    }
    private let state = Locked(State())
    private let committed = DispatchSemaphore(value: 0)
    private let resumed = DispatchSemaphore(value: 0)
    private let frameReady = DispatchSemaphore(value: 0)
    private let signalReady = DispatchSemaphore(value: 0)
    private let decoder = VideoDecoder()
    private let key: PairingKey
    private var listener: NWListener?
    private var client: Peer?
    private var proxy: RelayOpaqueProxy?
    private let relay: Bool
    private var nextSequence: UInt32 = 1
    private(set) var firstDecoded = 0.0
    private(set) var sessionID = UUID()
    let gate = SessionPermissionGate(binding: .init(actorID: "loopback-viewer", targetID: "loopback-host"), permissions: [.view])

    init(relay: Bool) throws {
        self.relay = relay
        key = try PairingKey.generate()
    }

    func open(_ first: AccessUnit) throws {
        let opener = try first.packet(nextSequence)
        state.update { $0.expected = opener }
        let queue = DispatchQueue(label: "checks.media-path.legacy")
        let (listener, port) = try MediaFixturePort.desktop(key: key, queue: queue) { [weak self] connection, port in
            guard let self else { connection.cancel(); return }
            let peer = Peer(connection: connection)
            self.state.update { $0.peers.append(peer) }
            peer.onReady = { [weak self, weak peer] in
                guard let self, let peer else { return }
                if let role = MediaSecureTransport.negotiatedRole(on: connection), role != .control {
                    self.state.read().host?.acceptAuxiliary(peer, role: role)
                    return
                }
                guard self.state.read().control == nil,
                      let media = try? MediaSession.host(control: peer, key: self.key, port: port.rawValue, settings: FixtureVideo.settings,
                            udpEnabled: !self.relay, hostAllowsSensitiveTraffic: { [weak self] in self?.gate.snapshot.permissions.contains(.view) == true })
                else { peer.close("fixture closed"); return }
                self.state.update { $0.host = media; $0.control = peer }
                media.onPrepareRecovery = { $0(true) }
                media.onProduceRecoveryFrame = { [weak self, weak media] in
                    guard let self, self.gate.snapshot.permissions.contains(.view) else { return }
                    self.state.update { $0.submitted = SessionClock.uptime }
                    media?.sendVideo(opener)
                }
                media.onResumeFrames = { [weak self] in self?.resumed.signal() }
                self.install(peer, media, viewer: false)
                media.start()
            }
            peer.start()
        }
        self.listener = listener
        var endpoint = port
        if relay {
            let forwarder = try RelayOpaqueProxy(target: port.rawValue)
            proxy = forwarder
            let ready = DispatchSemaphore(value: 0)
            forwarder.onReady = { ready.signal() }
            forwarder.start()
            try wait(ready, "opaque control proxy")
            guard let raw = forwarder.port, let bound = NWEndpoint.Port(rawValue: raw) else { throw LabFailure("No relay port") }
            endpoint = bound
        }
        let target = endpoint
        let client = Peer(connection: NWConnection(host: "127.0.0.1", port: target,
                                     using: try MediaSecureTransport.tlsParameters(key: key, roles: [.control])))
        self.client = client
        let connected = Locked(0.0)
        client.onReady = { [weak self, weak client] in
            guard let self, let client else { return }
            connected.update { $0 = SessionClock.uptime }
            guard let viewer = try? MediaSession.viewer(control: client, key: self.key, host: "127.0.0.1", port: target.rawValue,
                                                        settings: FixtureVideo.settings, udpEnabled: !self.relay) else { return }
            self.state.update { $0.viewer = viewer }
            viewer.onDiagnosticVideoPath = { [weak self] value in
                if case .committed(let path, _) = value { self?.state.update { $0.path = path } }
            }
            viewer.onVideo = { [weak self] frame, done in
                guard let self, let expected = self.state.read().expected, self.gate.snapshot.permissions.contains(.view),
                      frame.packet.sequence == expected.sequence, expected.sps == frame.packet.sps,
                      expected.pps == frame.packet.pps, expected.avcc == frame.packet.avcc else { done(false); return }
                let arrived = SessionClock.uptime
                self.decoder.decode(frame.packet) { [weak self] result in
                    guard let self else { done(false); return }
                    let ok = FixtureVideo.verify(result)
                    self.state.update { $0.arrival = arrived; $0.decoded = ok }
                    done(ok)
                    self.frameReady.signal()
                }
            }
            viewer.onCommitStream = { [weak self] stream, _ in
                self?.state.update { $0.active = stream }
                self?.committed.signal()
            }
            self.install(client, viewer, viewer: true)
            viewer.start()
        }
        client.start()
        try wait(frameReady, "native keyframe", seconds: 12)
        firstDecoded = (SessionClock.uptime - connected.read()) * 1000
        try wait(committed, "native commit")
        try wait(resumed, "native resume")
        let current = state.read()
        guard let stream = current.active, current.decoded, let path = current.path else { throw LabFailure("Missing native stream") }
        sessionID = stream.sessionID
        try require(relay ? (path != .udp && (proxy?.acceptedConnections ?? 0) >= 2) : path == .udp, "Native trial used an unexpected path")
    }

    private func install(_ peer: Peer, _ media: MediaSession, viewer: Bool) {
        peer.onMessageHandled = { [weak self, weak media] message, resume in
            defer { resume() }
            guard let self, let media else { return }
            if message.kind == .mediaControl, let envelope = try? Wire.readJSON(Signal.self, message.payload) {
                let received = envelope.webRTCVideoLabV1
                let expectedViewer = ["offer", "capable", "withdraw"].contains(received.kind)
                let accepted = self.state.update { state -> Bool in
                    guard expectedViewer == viewer, envelope.operation == "request",
                          state.active?.sessionID.uuidString == received.session, state.pending == received,
                          received.frame == nil, state.delivered == nil else { return false }
                    state.delivered = received
                    return true
                }
                if accepted { self.signalReady.signal() }
            } else {
                _ = media.receive(message)
            }
        }
    }

    /// Only bounded, matching, authorized signaling passes between the agents.
    func exchange(_ command: Trial, ticket: SessionPermissionTicket) throws -> Trial {
        let sendByHost = ["offer", "capable", "withdraw"].contains(command.kind)
        guard ["offer","answer","request","capable","withdraw","decoded"].contains(command.kind),
              let endpoint = sendByHost ? state.read().control : client,
              command.session == sessionID.uuidString, command.frame == nil,
              command.revision == ticket.revision else { throw LabFailure("Trial scope mismatch") }
        let payload = try Wire.json(.mediaControl, Signal(operation: "request", webRTCVideoLabV1: command))
        try require(payload.payload.count <= Wire.maximumControlBytes, "Signal exceeds control limit")
        state.update { $0.pending = command; $0.delivered = nil }
        defer { state.update { $0.pending = nil; $0.delivered = nil } }
        try require(gate.perform(ticket, requiring: .view) { endpoint.send(payload) }, "No signaling permission")
        try wait(signalReady, "authenticated signaling")
        guard let result = state.read().delivered, result == command,
              gate.perform(ticket, requiring: .view, {}) else { throw LabFailure("Missing or stale signal") }
        return result
    }

    func native(_ unit: AccessUnit, ticket: SessionPermissionTicket) throws -> Double {
        guard let host = state.read().host else { throw LabFailure("Native transport not ready") }
        nextSequence += 1
        let packet = try unit.packet(nextSequence)
        state.update { $0.expected = packet; $0.decoded = false; $0.submitted = SessionClock.uptime }
        try require(gate.perform(ticket, requiring: .view) { host.sendVideo(packet) }, "View permission revoked")
        try wait(frameReady, "native frame", seconds: 3)
        let current = state.read()
        try require(current.decoded && current.active?.sessionID == sessionID && (relay ? current.path != .udp : current.path == .udp),
                    "Native route changed or decode failed")
        return (current.arrival - current.submitted) * 1000
    }

    func close() {
        _ = gate.end()
        let last = state.update { value in let copy = value; value = State(); return copy }
        last.viewer?.stop()
        last.host?.stop()
        client?.close("end of test")
        last.peers.forEach { $0.close("end of test") }
        proxy?.stop()
        listener?.cancel()
        decoder.stop()
    }
}
