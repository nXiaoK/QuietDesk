import AppKit
import Foundation
import QuietDeskCore

@main
struct MacCollaborationChecks {
    @MainActor
    static func main() async throws {
        guard #available(macOS 14.4, *) else { return }
        if let portFile = ProcessInfo.processInfo.environment["RWP34_PORT_FILE"] {
            try await MacCollaborationTLS.run(portFile: portFile)
            return
        }
        try await SessionRoleExchangeChecks.run()
        try await SessionRoleExchangeChecks.runPresentation()
        try checkControlHandoff()
        let first = try Participants()
        let second = try Participants()
        let point = CollaborationPoint(id: 0, x: 1234, y: 5678)
        try checkPointers(first, second, point: point)

        first.viewer.draw([point])
        second.viewer.draw([.init(id: 0, x: 9876, y: 5432)])
        try first.toHost()
        try second.toHost()
        precondition(first.host.remoteLayer == [[point]])
        precondition(second.host.remoteLayer.first?.first?.x == 9876)
        precondition(!first.tools.gate.snapshot.permissions.contains(.input))

        first.host.draw([point])
        try first.toViewer()
        precondition(first.viewer.remoteLayer == [[point]] && first.viewer.localLayer == [[point]])
        precondition(second.viewer.remoteLayer.isEmpty)
        first.viewer.clear()
        try first.toHost()
        precondition(first.host.remoteLayer.isEmpty && first.host.localLayer == [[point]])
        precondition(second.host.remoteLayer.count == 1)

        try await Task.sleep(for: .milliseconds(20))
        first.viewer.draw([point])
        let previousGeneration = first.host.declaration?.canvasGeneration
        first.bind(codecEpoch: 2)
        precondition(first.host.declaration?.canvasGeneration != previousGeneration)
        try first.toHost()
        precondition(first.host.remoteLayer.isEmpty && first.host.localLayer.isEmpty)

        let retired = MediaStreamID(sessionID: first.stream, transportEpoch: 1, codecEpoch: 3)
        first.host.prepareHostBinding(.init(settings: .init(), width: 1920, height: 1080), stream: retired)
        first.host.invalidateHostBinding()
        precondition(!first.host.commitHostBinding(stream: retired))
        first.bind(codecEpoch: 4)
        first.viewer.annotationConsent = false
        first.viewer.annotationConsent = true
        precondition(!first.viewer.drawable)
        first.host.speakConsent = true
        try first.toViewer()
        precondition(!first.viewer.drawable)
        first.host.annotationConsent = false
        first.host.annotationConsent = true
        try first.toViewer()
        precondition(first.viewer.drawable)

        second.host.annotationConsent = false
        try second.toViewer()
        precondition(second.host.remoteLayer.isEmpty && second.viewer.localLayer.isEmpty)
        precondition(!second.viewer.drawable)
        let penPair = try Participants(syntheticPenHost: true)
        let pen = CollaborationPoint(id: 0, x: 1234, y: 5678, pressure: 6500, tiltX: -850, tiltY: 1200)
        penPair.viewer.penConsent = true
        precondition(!penPair.viewer.beginPen(pen))
        penPair.hostPenGrant = [.input, .pen]
        penPair.updatePermissions()
        try penPair.toViewer()
        precondition(penPair.viewer.beginPen(pen))
        try penPair.toHost()
        precondition(penPair.penSnapshots == [[pen]])
        try await Task.sleep(for: .milliseconds(45))
        try penPair.toHost()
        precondition(penPair.penSnapshots.count >= 2)
        penPair.viewer.endPen()
        try penPair.toHost()
        precondition(penPair.penSnapshots.last == [])
        penPair.hostExtensions.end()
        penPair.viewerExtensions.end()

        let voicePair = try Participants()
        voicePair.host.speakConsent = true
        voicePair.host.listenConsent = true
        voicePair.viewer.speakConsent = true
        voicePair.viewer.listenConsent = true
        try voicePair.toViewer()
        try await verifySpeech(sender: voicePair.viewer, listener: voicePair.host,
                               sink: voicePair.hostSink, pump: voicePair.toHost, loseFocus: false)
        try await verifySpeech(sender: voicePair.host, listener: voicePair.viewer,
                               sink: voicePair.viewerSink, pump: voicePair.toViewer, loseFocus: true)
        voicePair.viewer.voice.hold()
        try voicePair.toHost()
        precondition(voicePair.host.voice.receiving)
        for _ in 0..<30 where !voicePair.hostMessages.contains(where: { $0.kind == .talkFrame }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        let lateAudio = voicePair.hostMessages.filter { $0.kind == .talkFrame }
        precondition(!lateAudio.isEmpty)
        voicePair.hostMessages.removeAll()
        let deliveredBeforeRevoke = voicePair.hostSink.played
        voicePair.host.listenConsent = false
        precondition(!voicePair.host.voice.receiving)
        try voicePair.toViewer()
        voicePair.hostMessages.append(contentsOf: lateAudio)
        try voicePair.toHost()
        precondition(voicePair.hostSink.played == deliveredBeforeRevoke)
        precondition(!voicePair.viewer.voice.transmitting)
        voicePair.hostExtensions.end()
        voicePair.viewerExtensions.end()

        first.hostExtensions.end()
        first.viewerExtensions.end()
        precondition(!first.host.drawable && !first.viewer.drawable)
        print("Mac collaboration passed: independent viewers and directions, view-only drawing, clear, rebind, revoke, teardown, synthetic pen snapshots, and bidirectional decoded push-to-talk with release and focus loss")
    }

    @MainActor
    private static func checkControlHandoff() throws {
        let hostExtensions = AppleSessionExtensions(), viewerExtensions = AppleSessionExtensions()
        let host = MacControlHandoff(), viewer = MacControlHandoff()
        var fromHost: [Message] = [], fromViewer: [Message] = []
        var released = 0
        host.register(in: hostExtensions, viewer: false, changed: {}, withdrawn: { released += 1 }) { fromHost.append($0) }
        viewer.register(in: viewerExtensions, viewer: true, changed: {}, withdrawn: {}) { fromViewer.append($0) }
        hostExtensions.registerOutbound(.sessionPermissions)
        viewerExtensions.registerOutbound(.sessionPermissions)
        hostExtensions.beginHost(advertised: true)
        guard let offer = viewerExtensions.beginViewer(hostAdvertised: true) else { preconditionFailure() }
        _ = try hostExtensions.receive(offer) { fromHost.append($0) }
        _ = try viewerExtensions.receive(fromHost.removeFirst()) { _ in }
        host.negotiated()
        viewer.negotiated()

        let current = UUID(), candidate = UUID(), other = UUID()
        var policy = InboundControlPolicy()
        precondition(policy.join(current) && policy.join(candidate) && policy.join(other))
        viewer.request()
        _ = try hostExtensions.receive(fromViewer.removeFirst()) { _ in }
        precondition(host.requested && policy.holder == current && !policy.grant(other))
        policy.revoke()
        precondition(policy.grant(candidate) && !policy.grant(other))
        host.grant()
        _ = try viewerExtensions.receive(fromHost.removeFirst()) { _ in }
        precondition(!viewer.requested && !viewer.locallyWithdrawn)
        viewer.withdraw()
        _ = try hostExtensions.receive(fromViewer.removeFirst()) { _ in }
        precondition(released == 1 && viewer.locallyWithdrawn && !host.requested)
        viewer.request()
        precondition(viewer.locallyWithdrawn)
    }

    @MainActor
    private static func checkPointers(_ first: Participants, _ second: Participants,
                                      point: CollaborationPoint) throws {
        let firstID = UUID(), secondID = UUID()
        func connect(_ sender: Participants, id: UUID, label: String) {
            sender.host.forwardPointer = { [weak first, weak second] point in
                first?.host.publishPointer(point, participant: id, label: label)
                second?.host.publishPointer(point, participant: id, label: label)
            }
        }
        connect(first, id: firstID, label: "First viewer")
        connect(second, id: secondID, label: "Second viewer")
        first.viewer.pointerCaption = "First synthetic caption"
        first.viewer.point(point)
        second.viewer.point(.init(id: 0, x: 8000, y: 2000))
        try first.toHost()
        try second.toHost()
        try first.toViewer()
        try second.toViewer()
        precondition(first.viewer.participantPointers.count == 2)
        precondition(second.viewer.participantPointers[firstID]?.point.caption == "First synthetic caption")
        precondition(second.viewer.participantPointers[secondID]?.point.x == 8000)
        precondition(!first.tools.gate.snapshot.permissions.contains(.input))
        first.host.updateSnapshot(nil)
        try second.toViewer()
        precondition(second.viewer.participantPointers[firstID] == nil)
        precondition(second.viewer.participantPointers[secondID] != nil)
        first.host.forwardPointer = nil
        second.host.forwardPointer = nil
        first.host.updateSnapshot(first.tools.gate.snapshot)
    }

    @MainActor
    private static func verifySpeech(sender: MacCollaboration, listener: MacCollaboration,
                                     sink: SynthesizedOutput, pump: () throws -> Void, loseFocus: Bool) async throws {
        sender.voice.hold()
        try pump()
        precondition(sender.voice.transmitting && listener.voice.receiving)
        for _ in 0..<25 where sink.played == 0 {
            try await Task.sleep(for: .milliseconds(20))
            try pump()
        }
        precondition(sink.played > 0)
        if loseFocus {
            NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: nil)
        } else {
            sender.voice.release()
        }
        try pump()
        precondition(!sender.voice.transmitting && !listener.voice.receiving && sink.stopped)
    }

    final class SynthesizedOutput: AudioPlayoutBackend {
        private let lock = NSLock()
        private var count = 0
        private var didStop = false
        var played: Int { lock.withLock { count } }
        var stopped: Bool { lock.withLock { didStop } }

        func scheduleInterleavedStereo48k(_ samples: [Float], onConsumed: @escaping @Sendable () -> Void) throws {
            precondition(samples.count == 1920)
            lock.withLock { count += 1 }
            onConsumed()
        }
        func resetPlayout() {}
        func stop() { lock.withLock { didStop = true } }
    }

    @MainActor
    static func makeVoice(_ sink: SynthesizedOutput) -> MacPushToTalk {
        MacPushToTalk(makePlaybackBackend: { _ in sink }, recordPermission: { .granted },
                      startCapture: { _, deliver in
            deliver(Array(repeating: Data([0xfc, 0xff, 0xfe]), count: 3), SessionClock.uptime, {})
            return {}
        })
    }

    @MainActor
    private final class Participants {
        let hostSink = SynthesizedOutput()
        let viewerSink = SynthesizedOutput()
        let host: MacCollaboration
        let viewer: MacCollaboration
        let hostExtensions = AppleSessionExtensions()
        let viewerExtensions = AppleSessionExtensions()
        let tools = MacHostSessionTools(binding: .init(actorID: "synthetic viewer", targetID: "synthetic host"))
        let mirror = ViewerSessionTools()
        let stream = UUID()
        var hostMessages: [Message] = []
        var viewerMessages: [Message] = []
        var hostPenGrant: SessionPermission = []
        var penSnapshots: [[CollaborationPoint]] = []

        func updatePermissions() {
            let grants: SessionPermission = host.annotationConsent ? [.view, .annotate] : [.view]
            tools.setPermissions(grants.union(host.hostVoiceGrants).union(hostPenGrant))
        }

        init(syntheticPenHost: Bool = false) throws {
            host = MacCollaboration(voice: makeVoice(hostSink))
            viewer = MacCollaboration(voice: makeVoice(viewerSink))
            tools.register(in: hostExtensions) { [unowned self] in viewerMessages.append($0) }
            tools.onSnapshot = { [unowned self] in host.updateSnapshot($0) }
            host.register(in: hostExtensions) { [unowned self] message, done in
                viewerMessages.append(message)
                done?(true)
            }
            if syntheticPenHost {
                hostExtensions.register(.penUpdate, requiring: .penInput, consent: {
                    .init(hostAllows: true, viewerAllows: true)
                }) { [unowned self] message in
                    if case .surface(.pen, let update) = try CollaborationPacket.decode(message) {
                        penSnapshots.append(update.points)
                    }
                }
            }
            host.consentChanged = { [unowned self] in updatePermissions() }
            mirror.register(in: viewerExtensions, send: { _ in }) { [unowned self] _ in
                viewer.updateSnapshot(mirror.snapshot)
            }
            viewer.register(in: viewerExtensions, viewer: true) { [unowned self] message, done in
                hostMessages.append(message)
                done?(true)
            }
            hostExtensions.beginHost(advertised: true)
            let offer = viewerExtensions.beginViewer(hostAdvertised: true)!
            _ = try hostExtensions.receive(offer) { viewerMessages.append($0) }
            host.negotiated()
            try tools.negotiated()
            try toViewer()
            precondition(!host.drawable && !viewer.drawable)
            host.annotationConsent = true
            viewer.annotationConsent = true
            bind(codecEpoch: 1)
            try toViewer()
            precondition(host.drawable && viewer.drawable)
        }

        func bind(codecEpoch: UInt32) {
            let state = VideoStreamState(settings: .init(), width: 1920, height: 1080)
            let identity = MediaStreamID(sessionID: stream, transportEpoch: 1, codecEpoch: codecEpoch)
            host.prepareHostBinding(state, stream: identity)
            precondition(host.commitHostBinding(stream: identity))
            viewer.setCanvas(host.declaration!.canvasGeneration!)
        }

        func toHost() throws {
            while !hostMessages.isEmpty { _ = try hostExtensions.receive(hostMessages.removeFirst()) { _ in } }
        }

        func toViewer() throws {
            while !viewerMessages.isEmpty {
                let message = viewerMessages.removeFirst()
                _ = try viewerExtensions.receive(message) { _ in }
                if message.kind == .capabilityOffer { viewer.negotiated() }
            }
        }
    }
}
