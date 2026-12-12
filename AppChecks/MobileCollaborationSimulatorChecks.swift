import AVFoundation
import Network
import QuietDeskCore
import UIKit
@testable import QuietDeskMobile

@main
enum CollaborationFixtureEntry {
    @MainActor
    static func main() {
        if CommandLine.arguments.contains("--headless") {
            Task {
                let fixture = MobileCollaborationSimulatorChecks()
                do {
                    try await fixture.run(in: nil)
                    print("PASS: iOS synthetic TLS, injected presentation identity, surfaces, voice mute and RWP78 input routes")
                    exit(0)
                } catch {
                    print("FAIL: \(error)")
                    exit(1)
                }
            }
            RunLoop.main.run()
            return
        }
        UIApplicationMain(CommandLine.argc, CommandLine.unsafeArgv, nil,
                          NSStringFromClass(MobileCollaborationSimulatorChecks.self))
    }
}

@MainActor
final class MobileCollaborationSimulatorChecks: UIResponder, UIApplicationDelegate {
    var window: UIWindow?
    private var hostPeer: Peer?
    private var listenerReady = false
    private var hostCloseReason: String?
    private var hostCapabilities = SessionCapabilities.host(local: [.sessionPermissions, .annotation, .penInput,
                                                                    .touchInput, .talkToHost, .talkToViewer])
    private let gate = SessionPermissionGate(binding: .init(actorID: "synthetic-ios", targetID: "synthetic-host"),
                                             permissions: [.view, .annotate, .talkToHost, .talkToViewer])
    private var hostReceiver: CollaborationReceiver?
    private var hostEffects: [CollaborationEffect] = []
    private var inputs: [RemoteInput] = []
    private var textRequests: [String] = []
    private var inputReleases = 0
    private let display = RemoteDisplayInfo(id: 1, name: "SYNTHETIC iOS loopback", width: 320, height: 240, isMain: true)

    func start(in scene: UIWindowScene) {
        guard window == nil else { return }
        let fixtureWindow = UIWindow(windowScene: scene)
        window = fixtureWindow
        NSLog("RWP36 synthetic fixture starting")
        Task {
            let outcome: String
            do {
                try await run(in: fixtureWindow)
                outcome = "PASS: synthetic Swift TLS loopback, iOS stage, canvas, annotation, contacts, voice mute and RWP78 input routes"
            } catch {
                outcome = "FAIL: \(error)"
            }
            NSLog("%@", outcome)
            try? Data(outcome.utf8).write(to: URL.documentsDirectory.appending(path: "rwp36-result.txt"), options: .atomic)
        }
    }

    fileprivate func run(in window: UIWindow?) async throws {
        let key = try PairingKey(code: String(repeating: "36", count: 32))
        let parameters = try MediaSecureTransport.tlsParameters(key: key, roles: [.control])
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        listener.stateUpdateHandler = { [weak self] state in
            if case .ready = state {
                Task { @MainActor in self?.listenerReady = true }
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in self?.accept(connection) }
        }
        listener.start(queue: DispatchQueue(label: "rwp36.synthetic.host"))
        defer { listener.cancel(); hostPeer?.close() }
        try await until("host listen") { listenerReady && listener.port != nil }
        guard let port = listener.port?.rawValue else { throw Failure("port") }

        let viewer = MobileViewerSession(enableHardwareAudioOutput: false)
        let stage = window.map { _ in MobileStageViewController(session: viewer) }
        window?.rootViewController = stage
        window?.makeKeyAndVisible()
        viewer.start(.init(displayTitle: display.name, host: "127.0.0.1", port: port,
                           key: key, udpEnabled: false, autoReconnect: false, handshakeTimeout: 15))
        defer { viewer.disconnect() }
        do {
            try await until("connected") { viewer.phase == .connected && viewer.collaboration.revision != nil }
        } catch {
            throw Failure("connection did not negotiate: viewer=\(viewer.phase), hostClose=\(hostCloseReason ?? "none")")
        }
        try require(viewer.collaboration.mode == .mouse && !viewer.collaboration.allows(.annotation),
                    "legacy display state enabled surface")
        try require(viewer.collaboration.outboundTalkRevision() != nil, "voice depends on canvas")
        try require(!viewer.effectiveCanControl, "view-only grant injected input")
        try await verifyVoiceRelease(revision: gate.snapshot.revision, viewer: viewer)

        try announceCanvas(1)
        try await until("canvas metadata") { viewer.declaredCollaborationCanvas == 1 }
        try require(!viewer.collaboration.allows(.annotation), "opened before presentation")
        try offerFrame(viewer, stream: nil)
        try await Task.sleep(for: .milliseconds(100))
        try require(!viewer.collaboration.allows(.annotation), "obsolete frame opened canvas")
        try offerFrame(viewer, stream: stream(1))
        try await until("matching frame displayed") { viewer.collaboration.allows(.annotation) }

        if let stage {
            for size in [CGSize(width: 300, height: 500), CGSize(width: 500, height: 300)] {
                stage.view.frame.size = size
                stage.view.setNeedsLayout()
                stage.view.layoutIfNeeded()
                let scale = min(size.width / 320, size.height / 240)
                let location = CGPoint(x: size.width / 2 - 80 * scale, y: size.height / 2 + 60 * scale)
                let point = stage.normalizedPoint(for: location)
                try require(point?.0 == 0.25 && point?.1 == 0.75, "rotated geometry drift")
            }
        }
        viewer.selectCollaborationMode(.annotation)
        try require(!viewer.collaboration.allows(.pen), "view-only grant enabled pen")
        let point = CollaborationPoint(id: 0, x: 2500, y: 7500)
        try require(viewer.collaboration.mark([point]), "local annotation blocked")
        try await until("host drew") { self.hostEffects.contains { if case .draw(let points) = $0 { return points == [point] }; return false } }

        let allGrants: SessionPermission = [.view, .input, .annotate, .touch, .pen, .talkToHost, .talkToViewer]
        _ = gate.replace(allGrants)
        try hostPeer?.send(gate.snapshot.message(using: hostCapabilities)!)
        try await until("native mode grant") { viewer.collaboration.allows(.pen) && viewer.collaboration.allows(.touch) }
        viewer.selectCollaborationMode(.pen)
        let pen = CollaborationPoint(id: 0, x: 2500, y: 7500, pressure: 8000, tiltX: -3000, tiltY: 2000)
        viewer.collaboration.contacts(.pen, points: [pen])
        try await until("host received precision pen") {
            self.hostEffects.contains { if case .contacts(.pen, let points) = $0 { return points == [pen] }; return false }
        }
        viewer.selectCollaborationMode(.touch)
        try await until("switch released pen") {
            self.hostEffects.contains { if case .contacts(.pen, let points) = $0 { return points.isEmpty }; return false }
        }
        viewer.collaboration.contacts(.touch, points: [point, .init(id: 1, x: 5000, y: 3000)])
        try await until("host received two contacts") {
            self.hostEffects.contains { if case .contacts(.touch, let points) = $0 { return points.count == 2 }; return false }
        }
        viewer.setSceneBackgrounded(true)
        try await until("host released contacts") {
            self.hostEffects.contains { if case .contacts(.touch, let points) = $0 { return points.isEmpty }; return false }
        }
        viewer.setSceneBackgrounded(false)
        try require(viewer.collaboration.mode == .mouse, "touch resumed after interruption")

        try announceCanvas(2)
        try await until("next canvas metadata") { viewer.declaredCollaborationCanvas == 2 }
        try require(!viewer.collaboration.allows(.annotation) && viewer.collaboration.localInk.isEmpty,
                    "old canvas still active")
        try offerFrame(viewer, stream: stream(1))
        try await Task.sleep(for: .milliseconds(100))
        try require(!viewer.collaboration.allows(.annotation), "same-size late frame activated new canvas")
        try offerFrame(viewer, stream: stream(2))
        try await until("next canvas ready") { viewer.collaboration.canvas == 2 }
        try sendDraw(sequence: 1, canvas: 1, point: point)
        try sendDraw(sequence: 2, canvas: 2, point: point)
        try await until("remote ink") { viewer.collaboration.remoteInk.count == 1 }
        try require(viewer.collaboration.remoteInk == [[point]], "old drawing crossed canvases")
        try await verifyInputRoutes(viewer: viewer, stage: stage)
        let retired = viewer.mailbox.activeConnectionToken
        viewer.disconnect()
        let lateFrame = try makeFrame()
        try require(!viewer.mailbox.offer(lateFrame, stream: stream(2), connectionToken: retired),
                    "old decoder published after disconnect")
    }

    private func accept(_ connection: NWConnection) {
        let peer = Peer(connection: connection, handshakeTimeout: 15)
        hostPeer = peer
        peer.onReady = { [weak self, weak peer] in
            Task { @MainActor in
                guard let self else { return }
                let hello = Hello(name: self.display.name, width: 320, height: 240, settings: .automaticDefault,
                                  canControl: true, inputActions: false, clipboardSync: false, liveSettings: false,
                                  controlStatusUpdates: false, displaySwitchingV1: true,
                                  displays: [self.display], selectedDisplayID: 1, typeTextV1: true, capabilityNegotiationV1: true)
                peer?.send(try! Wire.json(.hello, hello))
            }
        }
        peer.onClose = { [weak self] reason in
            Task { @MainActor in self?.hostCloseReason = reason }
        }
        peer.onMessage = { [weak self] message in
            Task { @MainActor in try self?.receive(message) }
        }
        peer.start()
    }

    private func receive(_ message: Message) throws {
        if message.kind == .capabilityOffer {
            if let reply = try hostCapabilities.receive(message.payload) { hostPeer?.send(reply) }
            if let snapshot = try gate.snapshot.message(using: hostCapabilities) { hostPeer?.send(snapshot) }
            hostReceiver = CollaborationReceiver(access: .init(hostCapabilities))
        } else if message.kind == .input {
            inputs.append(try Wire.readJSON(RemoteInput.self, message.payload))
        } else if message.kind == .typeTextRequest {
            let request = try Wire.readJSON(TypeTextRequest.self, message.payload)
            if !request.cancel { textRequests.append(request.text) }
            let result = try TypeTextResult(id: request.id, typedCount: request.text.count, cancelled: request.cancel)
            hostPeer?.send(try Wire.json(.typeTextResult, result))
        } else if message.kind == .releaseInput {
            inputReleases += 1
        } else if [.annotationUpdate, .penUpdate, .touchUpdate, .talkControl, .talkFrame].contains(message.kind) {
            let permissions = gate.snapshot
            let canvas = currentCanvas
            let now = UInt64(CACurrentMediaTime() * 1_000)
            hostEffects += hostReceiver?.configure(snapshot: permissions, local: permissions.permissions, canvas: canvas) ?? []
            hostEffects += hostReceiver?.expire(now: now) ?? []
            hostEffects += try hostReceiver?.receive(message, now: now) ?? []
        }
    }

    private func verifyInputRoutes(viewer: MobileViewerSession, stage: MobileStageViewController?) async throws {
        try require(MobileGameKeyProfile.defaults.codes == [0x0D, 0, 1, 2, 0x7B, 0x7C], "default game profile")
        try require(MobileGameKeyProfile("z q s d j l")?.labels == ["Z", "Q", "S", "D", "J", "L"], "alternate game profile")
        try require(MobileGameKeyProfile("W W S D LEFT RIGHT") == nil &&
                    MobileGameKeyProfile("W A S D A+B RIGHT") == nil, "invalid game profile")

        let forward = MobileGameKeyProfile.defaults.codes[0]
        let turn = MobileGameKeyProfile.defaults.codes[5]
        viewer.sendGameKey(forward, down: true)
        viewer.sendGameKey(turn, down: true)
        viewer.sendGameKey(turn, down: false)
        try await Task.sleep(for: .milliseconds(200))
        viewer.sendGameKey(forward, down: false)
        try await until("game key edges") { self.inputs.count >= 4 }
        let keys = inputs.suffix(4)
        try require(keys.map(\.keyCode) == [forward, turn, turn, forward] &&
                    keys.map(\.kind) == [.keyDown, .keyDown, .keyUp, .keyUp], "short and long game key edges")

        if let stage {
            stage.setKeyboardPresented(true)
            guard let field = stage.view.subviews.compactMap({ $0 as? UITextField }).first else {
                throw Failure("missing native composition field")
            }
            try await until("composition field focused") { field.isFirstResponder }
            field.insertText("x")
            try await until("plain text commit") { self.textRequests == ["x"] }
            field.setMarkedText("nihon", selectedRange: NSRange(location: 5, length: 0))
            try await Task.sleep(for: .milliseconds(100))
            try require(textRequests == ["x"], "pre-edit crossed the wire")
            field.setMarkedText("日本", selectedRange: NSRange(location: 2, length: 0))
            field.unmarkText()
            try await until("IME candidate commit") { self.textRequests == ["x", "日本"] }
            field.setMarkedText("cancel", selectedRange: NSRange(location: 6, length: 0))
            stage.setKeyboardPresented(false)
            try await Task.sleep(for: .milliseconds(100))
            try require(textRequests == ["x", "日本"], "resigning editor committed pre-edit")
        } else {
            viewer.stickyModifiers.control = .oneShot
            viewer.sendCommittedText("x", composed: true)
            try await until("composed ASCII text routing") { self.textRequests == ["x"] }
        }

        viewer.sendGameKey(forward, down: true)
        try await until("held key") { self.inputs.count == 5 }
        let releases = inputReleases
        _ = gate.replace([.view, .annotate])
        try hostPeer?.send(gate.snapshot.message(using: hostCapabilities)!)
        try await until("revoked input released") { !viewer.effectiveCanControl && self.inputReleases > releases }
        viewer.sendGameKey(turn, down: true)
        viewer.sendCommittedText("revoked", composed: true)
        let textCount = textRequests.count
        try await Task.sleep(for: .milliseconds(75))
        try require(inputs.count == 5 && textRequests.count == textCount, "revoked key or text reached host")
    }

    private var currentCanvas: UInt32 = 0
    private let streamSession = UUID()

    private func stream(_ codecEpoch: UInt32) -> MediaStreamID {
        .init(sessionID: streamSession, transportEpoch: 1, codecEpoch: codecEpoch)
    }

    private func announceCanvas(_ canvas: UInt32) throws {
        currentCanvas = canvas
        let state = VideoStreamState(settings: .automaticDefault, width: 320, height: 240, canvasGeneration: canvas,
                                     canvasBinding: CursorStreamBinding(stream(canvas)))
        try hostPeer?.send(DisplayControl.state(displays: [display], selectedDisplayID: 1, videoState: state).message())
    }

    private func offerFrame(_ viewer: MobileViewerSession, stream: MediaStreamID?) throws {
        let pixel = try makeFrame()
        try require(viewer.mailbox.offer(pixel, stream: stream), "synthetic sample creation")
        if window == nil, let item = viewer.mailbox.takeLatest() {
            // The headless fixture supplies a synthetic confirmation at the stage boundary.
            viewer.presentedCollaborationFrame(width: item.width, height: item.height, stream: item.stream)
        }
    }

    private func makeFrame() throws -> CVPixelBuffer {
        var pixel: CVPixelBuffer?
        let result = CVPixelBufferCreate(nil, 320, 240, kCVPixelFormatType_32BGRA,
                                        [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pixel)
        guard result == kCVReturnSuccess, let pixel else { throw Failure("synthetic pixel allocation") }
        return pixel
    }

    private func sendDraw(sequence: UInt64, canvas: UInt32, point: CollaborationPoint) throws {
        try hostPeer?.send(CollaborationPacket.surface(.annotation, .init(revision: gate.snapshot.revision,
                            sequence: sequence, canvas: canvas, action: .points, points: [point])).message())
    }

    private func verifyVoiceRelease(revision: UInt64, viewer: MobileViewerSession) async throws {
        var messages: [Message] = []
        var captureStarts = 0
        var captureStops = 0
        var deliver: MobilePushToTalk.CapturedPacket?
        let talk = MobilePushToTalk(enableHardwareOutput: false, recordPermission: { .granted }) { handler in
            captureStarts += 1
            deliver = handler
            return { captureStops += 1 }
        }
        talk.connect(revision: { revision }, send: { message, reply in
            messages.append(message)
            reply?(true)
        }, onAudioLoss: {})
        defer { talk.disconnect() }
        let rustFrame = try rustFixtureFrame()
        guard case .talkFrame(_, let rustPacket) = try CollaborationPacket.decode(rustFrame) else {
            throw Failure("missing Rust Opus fixture")
        }
        let syntheticSilence = rustPacket.opusPayload
        talk.hold()
        deliver?([syntheticSilence], CACurrentMediaTime(), {})
        try await until("voice frame") { messages.contains { $0.kind == .talkFrame } }
        talk.release()
        deliver?([syntheticSilence], CACurrentMediaTime(), {})
        try await Task.sleep(for: .milliseconds(75))
        try require(!talk.transmitting && messages.map(\.kind) == [.talkControl, .talkFrame, .talkControl],
                    "frame crossed release")
        talk.hold()
        let session = AVAudioSession.sharedInstance()
        NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: session,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue])
        NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: session,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue])
        try require(!talk.transmitting && captureStarts == 2 && captureStops == 2, "interruption reactivated capture")
        try await Task.sleep(for: .milliseconds(75))
        talk.hold()
        NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: session,
            userInfo: [AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue])
        try require(!talk.transmitting && captureStarts == 3 && captureStops == 3, "device loss left capture active")

        viewer.toggleCollaborationListening()
        try hostPeer?.send(CollaborationPacket.talkControl(.init(revision: revision, epoch: 1, action: .start)).message())
        hostPeer?.send(rustFrame)
        for sequence in 2...3 {
            try await Task.sleep(for: .milliseconds(30))
            try hostPeer?.send(CollaborationPacket.talkFrame(revision: revision, .init(epoch: 1, sequence: UInt64(sequence),
                                                               opusPayload: syntheticSilence)).message())
        }
        try await until("decoded synthetic remote voice") { viewer.pushToTalk.decodedChunks > 0 }
        try hostPeer?.send(CollaborationPacket.talkControl(.init(revision: revision, epoch: 1, action: .stop)).message())
    }

    private func rustFixtureFrame() throws -> Message {
        guard let url = Bundle.main.url(forResource: "rust", withExtension: "json"),
              let bytes = try JSONDecoder().decode([String: [UInt8]].self, from: Data(contentsOf: url))["frame"]
        else { throw Failure("Rust fixture resource") }
        var reader = ByteReader(Data(bytes))
        let size: UInt32 = try reader.take()
        return try Wire.decodeBody(reader.bytes(Int(size)))
    }

    private struct Failure: Error, CustomStringConvertible {
        var description: String { message }
        let message: String
        init(_ message: String) { self.message = message }
    }

    private func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw Failure(message) }
    }

    private func until(_ description: String, _ condition: () -> Bool) async throws {
        for _ in 0..<800 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw Failure("timed out: \(description)")
    }
}


@objc(RWP36FixtureSceneDelegate)
final class CollaborationFixtureSceneDelegate: UIResponder, UIWindowSceneDelegate {
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene,
              let delegate = UIApplication.shared.delegate as? MobileCollaborationSimulatorChecks else { return }
        delegate.start(in: scene)
    }
}
