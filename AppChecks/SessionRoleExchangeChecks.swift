import CoreMedia
import Foundation
import Network
import QuietDeskCore

@MainActor
enum SessionRoleExchangeChecks {
    @MainActor
    private final class Endpoint {
        let extensions = AppleSessionExtensions()
        let peer: Peer
        var consent: ReverseShareConsent
        var negotiated = false
        var reverseFrames: [VideoPacket] = []
        var forwardFrames: [VideoPacket] = []
        var failure: Error?
        var closeReason: String?
        var heldFrame: (() -> Void)?
        var holdNextFrame = false
        var presentationState: PresentationSignal?

        init(peer: Peer, role: ReverseShareConsent.Role, supportsReverse: Bool,
             presentation: ((PresentationSignal) throws -> Void)? = nil) {
            self.peer = peer
            consent = .init(role: role)
            extensions.registerOutbound(.sessionPermissions)
            if supportsReverse {
                extensions.register(.reverseShareControl, requiring: .reverseShare, consent: {
                    .init(hostAllows: true, viewerAllows: true)
                }) { [weak self] message in
                    guard let self else { return }
                    consent.apply(try ReverseShareSignal.read(message), outgoing: false)
                }
                extensions.register(.reverseShareVideo, requiring: .reverseShare, consent: { [weak self] in
                    .init(hostAllows: role == .originalHost && self?.consent.phase == .active, viewerAllows: true)
                }) { [weak self] message in
                    guard let self, let id = consent.id,
                          let packet = try ReverseShareSignal.readVideo(message, id: id) else { return }
                    reverseFrames.append(packet)
                }
            }
            if let presentation {
                extensions.register(.presentation, requiring: .presentation, consent: {
                    .init(hostAllows: true, viewerAllows: true)
                }) { [weak self] message in
                    let signal = try PresentationSignal.read(message)
                    try presentation(signal)
                    self?.presentationState = signal
                }
            }
            if role == .originalHost { extensions.beginHost(advertised: true) }
        }

        func start(viewer: Bool) {
            peer.onMessageHandled = { [weak self] message, resume in
                DispatchQueue.main.async {
                    guard let self else { resume(); return }
                    defer { if self.heldFrame == nil { resume() } }
                    do {
                        if try self.extensions.receive(message, reply: { self.peer.send($0) }) {
                            if message.kind == .capabilityOffer { self.negotiated = true }
                        } else if message.kind == .video {
                            self.forwardFrames.append(try VideoPacket.decode(message.payload))
                            if self.holdNextFrame {
                                self.holdNextFrame = false
                                self.heldFrame = resume
                            }
                        }
                    } catch { self.failure = error }
                }
            }
            peer.onClose = { [weak self] reason in
                DispatchQueue.main.async { self?.closeReason = reason }
            }
            if viewer {
                let offer = extensions.beginViewer(hostAdvertised: true)
                peer.onReady = { [weak peer] in if let offer { peer?.send(offer) } }
            }
            peer.start()
        }

        func send(_ signal: ReverseShareSignal) throws {
            precondition(consent.apply(signal, outgoing: true))
            peer.send(try signal.message())
        }
    }

    static func run() async throws {
        var captureGate = ReversePlaybackCaptureGate()
        precondition(captureGate.permitsFrame(displayTime: nil))
        captureGate.setPlaybackVisible(true, at: 100)
        precondition(!captureGate.permitsFrame(displayTime: 140))
        captureGate.setPlaybackVisible(false, at: 200)
        precondition(!captureGate.permitsFrame(displayTime: nil))
        precondition(!captureGate.permitsFrame(displayTime: 199))
        precondition(captureGate.permitsFrame(displayTime: 201))

        let primary = try await openLink(code: "17", supportsReverse: true)
        let secondary = try await openLink(code: "2a", supportsReverse: false)
        let (host, viewer) = primary
        let (otherHost, olderViewer) = secondary
        defer { for endpoint in [host, viewer, otherHost, olderViewer] { endpoint.peer.close() } }

        precondition(host.extensions.capabilities?.negotiated.contains(.reverseShare) == true)
        precondition(otherHost.extensions.capabilities?.negotiated.contains(.reverseShare) == false)

        let packet = try await syntheticVideo()
        let normalFrame = Message(.video, try packet.encode())
        host.peer.send(normalFrame)
        otherHost.peer.send(normalFrame)
        try await until { viewer.forwardFrames.count == 1 && olderViewer.forwardFrames.count == 1 }
        let id = UUID()
        try host.send(.init(.invite, id: id))
        try await until { viewer.consent.phase == .invited }
        precondition(!host.consent.apply(.init(.accept, id: id), outgoing: true))

        // Inject a synthetic frame onto the authenticated lane before both parties consent.
        viewer.peer.send(try ReverseShareSignal.video(packet, id: id))
        try viewer.send(.init(.offer, id: id))
        try await until { host.consent.phase == .offered }
        precondition(host.reverseFrames.isEmpty)
        try host.send(.init(.accept, id: id))
        try await until { viewer.consent.phase == .active }
        viewer.peer.send(try ReverseShareSignal.video(packet, id: UUID()))
        viewer.peer.send(try ReverseShareSignal.video(packet, id: id))
        try await until { host.reverseFrames.count == 1 }
        try await decode(host.reverseFrames[0])
        precondition(olderViewer.reverseFrames.isEmpty)

        try viewer.send(.init(.stop, id: id))
        viewer.peer.send(try ReverseShareSignal.video(packet, id: id))
        try await until { host.consent.phase == .idle }
        precondition(!host.consent.apply(.init(.offer, id: id), outgoing: false))

        otherHost.peer.closeAfterSessionTermination(notify: true)
        try await until { olderViewer.closeReason != nil }
        otherHost.peer.send(normalFrame)
        host.peer.send(normalFrame)
        try await until { viewer.forwardFrames.count == 2 }
        precondition(host.reverseFrames.count == 1 && olderViewer.forwardFrames.count == 1)
        for endpoint in [host, viewer, otherHost, olderViewer] {
            if let failure = endpoint.failure { throw failure }
        }
        print("RWP-71 loopback passed: two independently authenticated peers, bilateral consent, decoded synthetic reverse image, stale and withdrawn frames dropped, legacy negotiation and removal isolation")
    }

    static func runPresentation() async throws {
        let maximum = PresentationRoom.maximumViewers
        precondition(InboundControlPolicy.maximumSessions == 3)
        var room = PresentationRoom(displayID: 42)
        let roomID = room.id
        let key = try PairingKey.generate()
        let parameters = SecureTransport.parameters(key: key)
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        var hosts: [(id: UUID, endpoint: Endpoint, media: MediaSession)] = []
        var viewers: [Endpoint] = []
        var ready = false
        var rejected: Peer?
        var failures: [Error] = []
        listener.stateUpdateHandler = { state in
            if case .ready = state { DispatchQueue.main.async { ready = true } }
        }
        listener.newConnectionHandler = { connection in
            DispatchQueue.main.async {
                let peer = Peer(connection: connection)
                let participant = UUID()
                guard room.admit(participant), let port = listener.port else {
                    peer.onReady = { [weak peer] in peer?.close("fixture capacity", retryable: false) }
                    rejected = peer
                    peer.start()
                    return
                }
                do {
                    let endpoint = Endpoint(peer: peer, role: .originalHost, supportsReverse: false) { signal in
                        if room.setHand(signal, from: participant) { peer.send(try signal.message()) }
                    }
                    let media = try MediaSession.host(control: peer, key: key, port: port.rawValue,
                                                     settings: .init(), udpEnabled: false)
                    hosts.append((participant, endpoint, media))
                    endpoint.start(viewer: false)
                    media.start()
                } catch { failures.append(error) }
            }
        }
        listener.start(queue: DispatchQueue(label: "checks.presentation.listener"))
        defer {
            listener.cancel()
            rejected?.close()
            for host in hosts { host.media.stop(); host.endpoint.peer.close() }
            for viewer in viewers { viewer.peer.close() }
        }
        try await until { ready }
        guard let port = listener.port else { throw DeskError.invalid("Missing presentation loopback port") }
        for index in 0...maximum {
            let conn = NWConnection(host: "127.0.0.1", port: port, using: SecureTransport.parameters(key: key))
            let endpoint = Endpoint(peer: Peer(connection: conn), role: .originalViewer, supportsReverse: false) { _ in }
            viewers.append(endpoint)
            endpoint.start(viewer: true)
            if index < maximum {
                try await until { endpoint.negotiated && hosts.count == index + 1 }
            } else {
                try await until { endpoint.closeReason != nil }
            }
        }
        precondition(room.viewers.count == 4 && viewers[maximum].forwardFrames.isEmpty)
        if let error = failures.first { throw error }

        let packet = try await syntheticVideo()
        viewers[0].holdNextFrame = true
        let initialStarted = SessionClock.uptime
        for host in hosts { host.media.sendVideo(packet) }
        try await until { viewers.prefix(maximum).allSatisfy { $0.forwardFrames.count == 1 } && viewers[0].heldFrame != nil }
        let initialMilliseconds = Int((SessionClock.uptime - initialStarted) * 1_000)
        try await decode(viewers[1].forwardFrames[0])
        let isolatedStarted = SessionClock.uptime
        for host in hosts { host.media.sendVideo(packet) }
        try await until { viewers[1..<maximum].allSatisfy { $0.forwardFrames.count == 2 } }
        let isolatedMilliseconds = Int((SessionClock.uptime - isolatedStarted) * 1_000)
        precondition(viewers[0].forwardFrames.count == 1)

        let participant = hosts[1].id
        let accepted = PresentationSignal(room: roomID, participant: participant, raised: true)
        viewers[1].peer.send(try PresentationSignal(room: UUID(), participant: participant, raised: true).message())
        viewers[1].peer.send(try PresentationSignal(room: roomID, participant: hosts[2].id, raised: true).message())
        viewers[1].peer.send(try accepted.message())
        try await until { viewers[1].presentationState == accepted }
        precondition(room.viewers.values.filter { $0 }.count == 1)

        // Close one approved viewer while another viewer is still holding its receive queue.
        room.remove(participant)
        hosts[1].media.stop()
        hosts[1].endpoint.peer.close(SessionTermination.hostEndedReason, retryable: false)
        try await until { viewers[1].closeReason != nil }
        let held = viewers[0].heldFrame
        viewers[0].heldFrame = nil
        held?()
        try await until { viewers[0].forwardFrames.count == 2 }
        let remaining = [0, 2, 3]
        for host in hosts { host.media.sendVideo(packet) }
        try await until { remaining.allSatisfy { viewers[$0].forwardFrames.count == 3 } }
        precondition(viewers[1].forwardFrames.count == 2)
        precondition(!room.setHand(accepted, from: participant))

        // An identical participant ID in the next room still cannot apply a previous signal.
        room = PresentationRoom(displayID: 42)
        precondition(room.admit(participant) && !room.setHand(accepted, from: participant))
        for index in remaining {
            hosts[index].media.stop()
            hosts[index].endpoint.peer.close(SessionTermination.hostEndedReason, retryable: false)
        }
        try await until { remaining.allSatisfy { viewers[$0].closeReason != nil } }
        for host in hosts { host.media.sendVideo(packet) }
        precondition(remaining.allSatisfy { viewers[$0].forwardFrames.count == 3 })
        print("RWP-97 loopback delivery including polling: four viewers \(initialMilliseconds) ms, three while one stalls \(isolatedMilliseconds) ms")
        print("RWP-97 TLS loopback passed: four distinct viewers, fifth refused, delayed consumer isolated, synthetic H.264 decoded, late hand data rejected, removal and host stop closed old links")
    }

    private static func openLink(code: String, supportsReverse: Bool) async throws -> (Endpoint, Endpoint) {
        let key = try PairingKey(code: String(repeating: code, count: 32))
        let parameters = SecureTransport.parameters(key: key)
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        var host: Endpoint?
        var listenerReady = false
        listener.newConnectionHandler = { connection in
            DispatchQueue.main.async {
                let endpoint = Endpoint(peer: Peer(connection: connection, handshakeTimeout: 4), role: .originalHost, supportsReverse: true)
                host = endpoint
                endpoint.start(viewer: false)
            }
        }
        listener.stateUpdateHandler = { state in
            if case .ready = state { DispatchQueue.main.async { listenerReady = true } }
        }
        listener.start(queue: DispatchQueue(label: "checks.role-exchange.listener"))
        defer { listener.cancel() }
        try await until { listenerReady }
        guard let port = listener.port else { throw DeskError.invalid("Missing loopback port") }
        let connection = NWConnection(host: "127.0.0.1", port: port, using: SecureTransport.parameters(key: key))
        let viewer = Endpoint(peer: Peer(connection: connection, handshakeTimeout: 4), role: .originalViewer, supportsReverse: supportsReverse)
        viewer.start(viewer: true)
        do {
            try await until {
                (host?.negotiated == true && viewer.negotiated)
                    || viewer.closeReason != nil || host?.closeReason != nil
                    || viewer.failure != nil || host?.failure != nil
            }
        } catch {
            throw DeskError.invalid("Negotiation timed out (host accepted: \(host != nil), host offer received: \(host?.negotiated == true), viewer offer received: \(viewer.negotiated))")
        }
        if let error = host?.failure ?? viewer.failure { throw error }
        if let reason = host?.closeReason ?? viewer.closeReason {
            throw DeskError.invalid("Loopback closed (host accepted: \(host != nil), host offered: \(host?.negotiated == true)): \(reason)")
        }
        guard let host else { throw DeskError.invalid("Missing loopback host") }
        return (host, viewer)
    }

    private static func syntheticVideo() async throws -> VideoPacket {
        let encoder = try VideoEncoder(width: 64, height: 64, settings: .init())
        defer { encoder.stop() }
        var raw: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &raw) == kCVReturnSuccess,
              let image = raw else { throw DeskError.invalid("Missing generated frame") }
        CVPixelBufferLockBaseAddress(image, [])
        if let base = CVPixelBufferGetBaseAddress(image) {
            memset(base, 0x4e, CVPixelBufferGetBytesPerRow(image) * 64)
        }
        CVPixelBufferUnlockBaseAddress(image, [])
        var encoded: Result<VideoPacket, Error>?
        encoder.onOutput = { value in DispatchQueue.main.async { encoded = value } }
        try encoder.encode(image, time: .zero, sequence: 1, forceKeyFrame: true)
        try await until { encoded != nil }
        guard let encoded else { throw DeskError.invalid("Missing encoded frame") }
        return try encoded.get()
    }

    private static func decode(_ packet: VideoPacket) async throws {
        let decoder = VideoDecoder()
        defer { decoder.stop() }
        var decoded: Result<CVPixelBuffer, Error>?
        decoder.decode(packet) { result in DispatchQueue.main.async { decoded = result } }
        try await until { decoded != nil }
        guard let image = try decoded?.get() else { throw DeskError.invalid("Missing decoded reverse frame") }
        precondition(CVPixelBufferGetWidth(image) == 64 && CVPixelBufferGetHeight(image) == 64)
    }

    private static func until(line: Int = #line, _ predicate: () -> Bool) async throws {
        for _ in 0..<250 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw DeskError.invalid("Timed out waiting for session-role fixture at line \(line)")
    }
}
