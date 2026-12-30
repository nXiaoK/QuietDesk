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
                                                                    .touchInput, .talkToHost, .talkToViewer,
                                                                    .interactiveTerminal, .unattendedTerminal])
    private enum TerminalOperation: Codable, Equatable {
        case request, approve(Int), connect, end(String)
    }
    private struct TerminalFrame: Codable {
        let id: UUID
        let operation: TerminalOperation
    }
    private var terminalFrames: [TerminalFrame] = []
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

        let local = AccountLocalDeviceState(uuid: UUID(), name: "SYNTHETIC iPad")
        let remote = AccountPeerState(uuid: UUID(), nid: 123456789, name: "SYNTHETIC Mac", platform: "macos", online: true, status: .connectable)
        func directory(epoch: UInt64 = 1, revoked: [UUID] = [], peers: [AccountPeerState]) -> AccountStateSnapshot {
            .init(rev: 1, phase: .loggedIn, device: local, devices: peers, revoked: revoked, directoryEpoch: epoch)
        }
        let state = directory(peers: [remote])
        let route = MobileDeviceRoute(state, remote)
        try require(route.available(state), "online device hidden")
        try require(!route.available(directory(epoch: 2, peers: [remote])) &&
                    !route.available(directory(revoked: [remote.uuid], peers: [remote])) &&
                    !route.available(directory(peers: [])), "stale detail opened a session")
        let viewer = MobileViewerSession(enableHardwareAudioOutput: false)
        viewer.viewOnly = true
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
        var notices = SessionNotices()
        notices.add(.cellular, text: "mobile", seconds: 3)
        let stale = notices.current!.id
        notices.add(.privacy, text: "confirmed", seconds: 7)
        notices.add(.privacy, text: "confirmed", seconds: 7)
        notices.finish(stale)
        try require(notices.current?.kind == .privacy && notices.pending.count == 2, "notice priority and stale timeout")
        notices.remove(.privacy)
        try require(notices.current?.kind == .cellular, "network reminder did not resume")
        notices.remove(.cellular)
        try require(notices.current == nil, "network reminder survived a switch")
        let meter = LatestMobileFrameMailbox()
        let packet = VideoPacket(sequence: 1, codec: .hevc, vps: Data(count: 2), sps: Data(count: 3),
                                 pps: Data(count: 4), avcc: Data(count: 5))
        let original = meter.activeConnectionToken
        meter.received(packet, connection: original)
        meter.retireConnection()
        meter.received(packet, connection: original)
        try require(meter.receivedPictureBytes == 14, "stale frame counted after reconnect")
        meter.received(packet, connection: meter.activeConnectionToken)
        try require(meter.receivedPictureBytes == 28, "reconnect lost the original payload")
        meter.beginUsage()
        try require(meter.receivedPictureBytes == 0, "a new viewer inherited traffic")
        viewer.presentedFirstPicture(connection: viewer.mailbox.activeConnectionToken &- 1)
        try require(!viewer.hasPresentedDesktop && !viewer.effectiveCanControl, "handshake or stale frame opened the desktop")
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
        try await until("matching frame displayed") { viewer.hasPresentedDesktop && viewer.collaboration.allows(.annotation) }
        if #available(iOS 17.4, *) { try await verifyScreenshots(viewer: viewer, stage: stage) }

        if let stage {
            for size in [CGSize(width: 300, height: 500), CGSize(width: 500, height: 300)] {
                stage.view.frame.size = size
                stage.view.setNeedsLayout()
                stage.view.layoutIfNeeded()
                let scale = min(size.width / 320, size.height / 240)
                let location = CGPoint(x: size.width / 2 - 80 * scale, y: size.height / 2 + 60 * scale)
                let point = stage.normalizedPoint(for: location)
                try require(point?.0 == 0.25 && point?.1 == 0.75, "rotated geometry drift")
                let tip = stage.stagePoint(x: 0.25, y: 0.75)
                try require(abs(tip.x - location.x) < 0.1 && abs(tip.y - location.y) < 0.1, "cursor projection drift")
                let shell = CGRect(origin: MobileMouseGeometry.corner(for: tip, in: size), size: MobileMouseGeometry.shell)
                try require(CGRect(origin: .zero, size: size).contains(shell) && !shell.contains(tip), "rotated shell covers cursor")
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
        try await until("control grant received") { viewer.canControl && viewer.sessionTools.allows(.input) }
        viewer.click()
        viewer.sendScroll(deltaX: 0, deltaY: 24)
        try await Task.sleep(for: .milliseconds(75))
        try require(viewer.viewOnly && !viewer.effectiveCanControl && inputs.isEmpty && !viewer.collaboration.allows(.touch),
                    "watch-only startup forwarded input after a host permission change")
        try require(!viewer.canUseTerminal && !viewer.terminal.open(login: "fixture"), "watch-only opened terminal")
        viewer.viewOnly = false
        try await until("native mode grant") { viewer.collaboration.allows(.pen) && viewer.collaboration.allows(.touch) }
        try require(viewer.canUseTerminal && !hostCapabilities.negotiated.contains(.unattendedTerminal),
                    "missing negotiated terminal or unattended mobile approval")
        let power: [RemoteDesktopAction] = [.lockScreen, .restartSystem, .shutDownSystem]
        try require(!viewer.supportsAnySystemQuickAction && power.allSatisfy { !viewer.sendDesktopAction($0) }
                    && viewer.supportsDesktopAction(.missionControl), "keyboard access escalated to power")
        _ = gate.replace(allGrants.union(.power))
        try hostPeer?.send(gate.snapshot.message(using: hostCapabilities)!)
        try await until("power authorized") { power.allSatisfy(viewer.supportsDesktopAction) }
        _ = gate.replace(allGrants)
        try hostPeer?.send(gate.snapshot.message(using: hostCapabilities)!)
        try await until("power revoked") { !viewer.supportsAnySystemQuickAction }
        try require(power.allSatisfy { !viewer.sendDesktopAction($0) }, "power sent after revocation")
        let terminal = viewer.terminal
        try require(!terminal.open(login: "-bad") && terminal.open(login: "fixture"), "terminal login gate")
        try await until("terminal approval request") { self.terminalFrames.last?.operation == .request }
        let firstID = terminalFrames.last!.id
        try require(!terminal.authenticate("unused") && !terminal.input("unused"), "input before approval")
        terminal.rename("  合成测试  ")
        try require(terminal.title == "合成测试", "local rename")
        hostPeer?.send(try Wire.json(.terminalSession, TerminalFrame(id: firstID, operation: .approve(5))))
        try await until("approval connects") { self.terminalFrames.last?.operation == .connect }
        try require(terminal.remaining > 0 && terminal.remaining <= 300, "missing terminal lease")
        hostPeer?.send(try Wire.json(.terminalSession, TerminalFrame(id: firstID, operation: .end("revoked"))))
        try await until("host revoked terminal") { !terminal.running && terminal.screen.isEmpty }
        try require(terminal.open(login: "fixture"), "second desktop terminal request")
        hostPeer?.send(try Wire.json(.terminalSession, TerminalFrame(id: firstID, operation: .approve(15))))
        try await until("fresh approval request") { self.terminalFrames.last?.operation == .request }
        try require(terminalFrames.last?.id != firstID && terminal.phase == "requested", "old approval reopened terminal")
        terminal.stop()
        try await until("terminate keeps desktop") { self.terminalFrames.last?.operation == .end("closed") && viewer.effectiveCanControl }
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
        try require(!viewer.terminal.running && !viewer.canUseTerminal, "disconnect kept terminal")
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
                                  controlStatusUpdates: false, desktopActionsV1: true, displaySwitchingV1: true,
                                  displays: [self.display], selectedDisplayID: 1, typeTextV1: true,
                                  lockScreenActionV1: true, restartSystemV1: true, shutDownSystemV1: true,
                                  hostPlatform: "macos", capabilityNegotiationV1: true)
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
        } else if message.kind == .terminalSession {
            terminalFrames.append(try Wire.readJSON(TerminalFrame.self, message.payload))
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

    private func verifyCursorOverlay() throws {
        let overlay = MobileCursorOverlay(frame: .zero)
        let tip = CGPoint(x: 120, y: 100)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 24), format: format)
        func png(_ color: UIColor) -> Data {
            renderer.pngData { context in
                color.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 16, height: 24))
            }
        }
        var red = png(.red), blue = png(.blue)
        let length = max(red.count, blue.count)
        red.append(Data(count: length - red.count))
        blue.append(Data(count: length - blue.count))
        func cursor(_ data: Data) throws -> CursorImage {
            try CursorImage(png: data, pixelWidth: 16, pixelHeight: 24, logicalWidth: 16, logicalHeight: 24,
                            hotSpotX: 4, hotSpotY: 6)
        }
        let first = try cursor(red)
        overlay.display(first, at: tip, scale: 0.65, virtualZoom: 1)
        guard let original = overlay.image else { throw Failure("missing cursor") }
        for zoom: CGFloat in [1, 2, 5] {
            overlay.display(first, at: tip, scale: 0.65, virtualZoom: zoom)
            let frame = overlay.frame
            try require(overlay.image === original && abs(frame.height * zoom - 28) < 0.01 &&
                        abs(frame.minX + frame.width / 4 - tip.x) < 0.01 &&
                        abs(frame.minY + frame.height / 4 - tip.y) < 0.01, "zoom displaced the cursor hot spot")
        }
        overlay.display(try cursor(blue), at: tip, scale: 0.65, virtualZoom: nil)
        try require(overlay.image != nil && overlay.image !== original && abs(overlay.frame.width - 16 * 0.65) < 0.01,
                    "equal-length cursor change missed or trackpad scale changed")
        overlay.display(nil, at: tip, scale: 0.65, virtualZoom: 5)
        try require(overlay.image == nil && abs(overlay.frame.height * 5 - 24) < 0.01 &&
                    abs(overlay.frame.minX - tip.x) < 0.01, "fallback cursor scaled with the desktop")
    }

    private func verifyVirtualMouse(_ stage: MobileStageViewController) async throws {
        try verifyCursorOverlay()
        stage.syncSessionState(virtualMouseExpanded: true, surfaceBlocked: false, gameKeysActive: false)
        let size = stage.view.bounds.size
        let target = CGPoint(x: size.width, y: size.height)
        let before = inputs.count
        try require(stage.moveVirtualPointer(to: target, dragging: false), "virtual mouse failed to reach lower right")
        try await until("virtual mouse move") { self.inputs.count == before + 1 }
        try require(inputs.last?.kind == .move && inputs.last?.x == 1 && inputs.last?.y == 1, "host received a clipped point")
        guard let tip = stage.mouseTip, let mapped = stage.normalizedPoint(for: tip, clamp: true) else {
            throw Failure("missing virtual mouse projection")
        }
        let limits = MobileMouseGeometry.tipBounds(in: size)
        try require(tip.x <= limits.maxX + 0.01 && tip.y <= limits.maxY + 0.01 &&
                    mapped.0 > 0.9999 && mapped.1 > 0.9999, "pointer moved away from the host point")
        try require(!stage.moveVirtualPointer(to: target, dragging: false), "repeated a clamped move")
        stage.syncSessionState(virtualMouseExpanded: true, surfaceBlocked: true, gameKeysActive: false)
        try require(!stage.moveVirtualPointer(to: .zero, dragging: false), "modal accepted pointer input")
        stage.syncSessionState(virtualMouseExpanded: true, surfaceBlocked: false, gameKeysActive: false)
        try require(stage.mouseTip == tip, "menu changed virtual mouse placement")
        stage.syncSessionState(virtualMouseExpanded: false, surfaceBlocked: false, gameKeysActive: false)
        let restored = stage.stagePoint(x: 1, y: 1)
        try await Task.sleep(for: .milliseconds(60))
        try require(stage.mouseTip == nil && restored.x >= tip.x && restored.y >= tip.y &&
                    inputs.count == before + 1, "collapse changed the remote pointer or lost the viewport")
    }

    private func verifyScreenshots(viewer: MobileViewerSession, stage: MobileStageViewController?) async throws {
        try require(viewer.screenshotContext == nil, "screenshot offered without a grant")
        let original = gate.snapshot.permissions
        _ = gate.replace(original.union(.screenshot))
        try hostPeer?.send(gate.snapshot.message(using: hostCapabilities)!)
        try await until("screenshot grant") { viewer.screenshotContext != nil }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let actual = viewer.hostPlatform
        defer { viewer.hostPlatform = actual }
        var pending: MobileSessionScreenshot?
        for platform in ["macos", "windows", "linux"] {
            viewer.hostPlatform = platform
            guard let context = viewer.screenshotContext else { throw Failure("missing \(platform) screenshot context") }
            try require(context.stream == stream(1) && context.canvas == 1 && context.display == 1,
                        "mismatched display or stream")
            let pixel: CVPixelBuffer
            if let stage {
                // Installation can leave this scene inactive for a few display ticks. Supply a fresh
                // sample on the bound stream and wait for the renderer, as a live host would.
                try await until("foreground screenshot scene") {
                    stage.view.window?.windowScene?.activationState == .foregroundActive
                }
                try offerFrame(viewer, stream: stream(1))
                var displayed: CVPixelBuffer?
                try await until("renderer confirmation for " + platform) {
                    displayed = stage.screenshotFrame(for: context)
                    return displayed != nil
                }
                guard let displayed else { throw Failure("unconfirmed frame") }
                pixel = displayed
            } else {
                pixel = try makeFrame()
            }
            let shot = MobileSessionScreenshot(context: context, frame: pixel)
            guard let png = shot.pngData(), let bitmap = UIImage(data: png)?.cgImage else { throw Failure("no PNG") }
            try require(bitmap.width == 320 && bitmap.height == 240, "incorrect screenshot size")
            let file = try await shot.save(png, in: directory) { viewer.screenshotContext }
            let saved = try Data(contentsOf: directory.appendingPathComponent(file))
            try require(saved == png, "incomplete PNG")
            pending = MobileSessionScreenshot(context: context, frame: pixel)
        }
        viewer.hostPlatform = "unknown"
        try require(viewer.screenshotContext == nil, "unknown platform allowed a screenshot")
        viewer.hostPlatform = actual
        let beforeLock = viewer.screenshotContext
        viewer.remoteScreenLocked = true
        try require(viewer.screenshotContext == nil, "locked screen shot")
        viewer.remoteScreenLocked = false
        guard let afterLock = viewer.screenshotContext, afterLock != beforeLock, let pixel = pending?.frame else {
            throw Failure("lock did not invalidate old capture")
        }
        pending = MobileSessionScreenshot(context: afterLock, frame: pixel)
        _ = gate.replace(original)
        try hostPeer?.send(gate.snapshot.message(using: hostCapabilities)!)
        try await until("screenshot revoked") { viewer.screenshotContext == nil }
        guard let pending, let png = pending.pngData() else { throw Failure("missing pending frame") }
        let saved = try? await pending.save(png, in: directory) { viewer.screenshotContext }
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        try require(saved == nil && files.count == 3 && files.allSatisfy { $0.hasSuffix(".png") },
                    "permission revocation allowed pending write or left a staging file")
    }

    private func verifyInputRoutes(viewer: MobileViewerSession, stage: MobileStageViewController?) async throws {
        try require(MobileGameKeyProfile.defaults.codes == [0x0D, 0, 1, 2, 0x7B, 0x7C], "default game profile")
        try require(MobileGameKeyProfile("z q s d j l")?.labels == ["Z", "Q", "S", "D", "J", "L"], "alternate game profile")
        try require(MobileGameKeyProfile("W W S D LEFT RIGHT") == nil &&
                    MobileGameKeyProfile("W A S D A+B RIGHT") == nil, "invalid game profile")

        var draft = MobileGameKeyDraft(profile: .defaults)
        draft.assign("LEFT")
        draft.role = 5
        draft.assign("SPACE")
        try require(inputs.isEmpty && draft.profile.codes == [0x7B, 0, 1, 2, 0x0D, 0x31], "draft sent events or changed key codes")
        let forward = draft.profile.codes[0]
        let turn = draft.profile.codes[5]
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
            try await verifyVirtualMouse(stage)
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

        for direction in [CGSize(width: -29, height: 1), CGSize(width: 29, height: 0),
                          CGSize(width: 2, height: -26), CGSize(width: 0, height: 26)] {
            let wheel = MobileWheelPosition(direction)
            let next = inputs.count + 1
            viewer.sendScroll(deltaX: wheel.delta.width, deltaY: wheel.delta.height)
            try await until("virtual wheel reached host") { self.inputs.count == next }
            try require(inputs.last?.kind == .scroll && inputs.last?.deltaX == wheel.delta.width &&
                        inputs.last?.deltaY == wheel.delta.height, "virtual wheel changed axes in transit")
        }
        let originalConnection = viewer.mailbox.activeConnectionToken
        let beforeSmall = inputs.count
        try require(viewer.terminal.open(login: "fixture"), "request before compact")
        viewer.setCompactViewing(true)
        try require(!viewer.terminal.running && !viewer.canUseTerminal, "compact retained terminal")
        viewer.click()
        viewer.sendGameKey(turn, down: true)
        viewer.sendScroll(deltaX: 12, deltaY: 0)
        try await Task.sleep(for: .milliseconds(80))
        try require(viewer.compactViewing && !viewer.effectiveCanControl && !viewer.collaboration.allows(.pen) &&
                    !viewer.collaboration.allows(.touch) && inputs.count == beforeSmall, "compact window forwarded input")
        viewer.setCompactViewing(false)
        try require(viewer.effectiveCanControl && viewer.mailbox.activeConnectionToken == originalConnection,
                    "restore reconnected or retained local input lock")
        var placement = SessionWindowPlacement()
        for size in [CGSize(width: 320, height: 720), CGSize(width: 720, height: 320), CGSize(width: 210, height: 130)] {
            for scale in [0.1, 1.0, 4.0] {
                let rect = placement.rect(in: size, aspect: 1.6, delta: CGSize(width: -999, height: 999), scale: scale)
                try require(CGRect(origin: .zero, size: size).contains(rect), "small window escaped bounds")
                placement.commit(rect, in: size)
            }
        }
        let originalGrants = gate.snapshot.permissions
        viewer.setCompactViewing(true)
        _ = gate.replace([.view, .annotate])
        try hostPeer?.send(gate.snapshot.message(using: hostCapabilities)!)
        try await until("revocation during compact viewing") { !viewer.sessionTools.allows(.input) }
        viewer.setCompactViewing(false)
        try require(!viewer.effectiveCanControl, "restoring the window overrode host revocation")
        _ = gate.replace(originalGrants)
        try hostPeer?.send(gate.snapshot.message(using: hostCapabilities)!)
        try await until("re-grant while full screen") { viewer.effectiveCanControl }
        try require(viewer.terminal.open(login: "fixture"), "request before revocation")
        let heldCount = inputs.count + 1
        viewer.sendGameKey(forward, down: true)
        try await until("held key") { self.inputs.count == heldCount }
        let releases = inputReleases
        _ = gate.replace([.view, .annotate])
        try hostPeer?.send(gate.snapshot.message(using: hostCapabilities)!)
        try await until("revoked input released") { !viewer.effectiveCanControl && self.inputReleases > releases }
        viewer.sendGameKey(turn, down: true)
        viewer.sendCommittedText("revoked", composed: true)
        viewer.sendScroll(deltaX: 24, deltaY: 0)
        let textCount = textRequests.count
        try await Task.sleep(for: .milliseconds(75))
        try require(inputs.count == heldCount && textRequests.count == textCount, "revoked key, wheel or text reached host")
        try require(!viewer.terminal.running && !viewer.canUseTerminal, "revocation kept terminal")
        _ = gate.replace(originalGrants)
        try hostPeer?.send(gate.snapshot.message(using: hostCapabilities)!)
        try await until("terminal restored only by new grant") { viewer.canUseTerminal }
        try require(viewer.terminal.open(login: "fixture"), "request before disconnect")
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
            viewer.presentedFirstPicture(connection: viewer.mailbox.activeConnectionToken)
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
