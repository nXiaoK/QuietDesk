import AppKit
import CoreMedia
import CoreImage
import CoreVideo
import Network
@testable import QuietDesk
@testable import QuietDeskCore

private struct CheckFailure: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

private actor OfflineBridge: AccountKernelBridge {
    private(set) var routeRequests = 0
    func request(_ json: Data) async throws -> Data {
        if String(decoding: json, as: UTF8.self).contains("account.routes") { routeRequests += 1 }
        throw CheckFailure("Fixture has no account server")
    }
}

@main
struct ScreenWallChecks {
    @MainActor
    static func main() async {
        do { try await run() }
        catch { print("FAIL screen wall: \(error.localizedDescription)"); exit(1) }
    }

    @MainActor
    private static func run() async throws {
        guard Bundle.main.bundleIdentifier == "local.quietdesk.checks.screen-wall" else {
            throw CheckFailure("Expected the isolated screen wall bundle")
        }
        _ = NSApplication.shared
        var input: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, 1920, 1080, kCVPixelFormatType_32BGRA, nil, &input) == kCVReturnSuccess,
              let input else { throw CheckFailure("Cannot allocate synthetic annotation frame") }
        CVPixelBufferLockBaseAddress(input, [])
        memset(CVPixelBufferGetBaseAddress(input), 0xFF, CVPixelBufferGetBytesPerRow(input) * 1080)
        CVPixelBufferUnlockBaseAddress(input, [])
        guard let preview = ScreenStreamer.annotationImage(input, context: CIContext()),
              preview.width == 480, preview.height == 270, WorkspaceImage.jpeg(preview) != nil else {
            throw CheckFailure("Annotation frame did not preserve aspect ratio and preview limit")
        }
        print("PASS synthetic 1920x1080 stream sampled as a 480x270 annotation background")
        let first = AccountPeerState(uuid: UUID(), nid: 210_000_001, name: "Synthetic A", platform: "macos",
                                     online: true, status: .connectable)
        let second = AccountPeerState(uuid: UUID(), nid: 210_000_002, name: "Synthetic B", platform: "macos",
                                      online: true, status: .connectable)
        let snapshot = AccountStateSnapshot(rev: 1, phase: .loggedIn, server: .init(url: "https://screen-wall.invalid"),
            account: .init(id: UUID(), username: "fixture", displayName: "Synthetic Account"),
            device: .init(uuid: UUID(), name: "Synthetic Viewer"), devices: [first, second])
        let bridge = OfflineBridge()
        let services = DeskServices(account: AccountModel(bridge: bridge, remembersConfiguration: false,
                                                          snapshot: snapshot))
        try await checkFocusedPreview(owner: AccountInstallationBinding(snapshot: snapshot)!, peer: first.uuid)
        let models = DeskModels(services: services)
        models.viewer.viewerApplicationOnly = true
        guard await models.devicePreview(for: first) == nil, await bridge.routeRequests == 0 else {
            throw CheckFailure("Apps-only mode attempted to fetch a separate desktop preview")
        }
        models.viewer.viewerApplicationOnly = false
        _ = await models.devicePreview(for: first)
        guard await bridge.routeRequests == 1 else { throw CheckFailure("Ordinary preview route disabled") }
        print("PASS apps-only bypasses the account desktop preview, ordinary devices keep the existing route")
        models.screenWall.add(first, models: models)
        models.screenWall.add(second, models: models)
        models.screenWall.add(first, models: models)
        guard models.screenWall.tiles.count == 2, models.viewerSessions.isEmpty else {
            throw CheckFailure("Manual selection reused a desktop session or added a duplicate device")
        }
        let directory = WorkspaceDirectory(models)
        let ui = WorkspacePanels()
        let view = directory.state(models, ui)
        guard !view.focused, view.tiles.count == 2, view.devices.allSatisfy({ $0.watching && !$0.enabled }),
              view.tiles.allSatisfy({ $0.image == nil && !$0.control && !$0.retry }) else {
            throw CheckFailure("Unfocused screen wall leaked commands or images")
        }
        do {
            try directory.apply(.wallAction(.init(step: .control, id: view.tiles[0].id)), models, ui)
            throw CheckFailure("Unfocused wall accepted control")
        } catch let error as RPC.Failure { guard error.code == "stale" else { throw error } }
        let firstTile = models.screenWall.tiles[0]
        firstTile.launchControl()
        guard let control = models.viewerSessions.first, models.viewerSessions.count == 1,
              control.screenWallTile == nil, control !== firstTile.session,
              control.address == firstTile.session.address else {
            throw CheckFailure("Opening a tile did not open a separate desktop session for exactly that device")
        }
        models.disconnectViewerSession(id: control.sessionID)
        models.screenWall.pause()
        guard models.screenWall.tiles.allSatisfy({ !$0.session.active && $0.image == nil && $0.endStatus != nil }) else {
            throw CheckFailure("Background pause did not stop every pending tile")
        }
        models.screenWall.tiles.forEach { $0.start() }
        try await wait("The real account entry did not surface an unavailable route") {
            models.screenWall.tiles.allSatisfy { $0.session.connectionError != nil && $0.image == nil }
        }
        try directory.apply(.wallAction(.init(step: .remove, id: firstTile.id.uuidString)), models, ui)
        do {
            try directory.apply(.wallAction(.init(step: .remove, id: firstTile.id.uuidString)), models, ui)
            throw CheckFailure("Stale tile removal succeeded")
        } catch let error as RPC.Failure { guard error.code == "stale" else { throw error } }
        guard models.screenWall.tiles.first?.title == second.name else {
            throw CheckFailure("Manual removal changed another target")
        }
        models.screenWall.close()
        print("PASS product account entry, duplicate selection, single-target desktop action, background pause and route failure")

        let video = try await syntheticVideo()
        let key = PairingKey(data: Data(repeating: 0x47, count: 32), approvedConnectionID: UUID(), scope: .desktop)
        let legacy = PairingKey(data: Data(repeating: 0x29, count: 32))
        let parameters = try ConnectionApproval.serverParameters(legacyKey: legacy,
            lookup: { $0 == key.approvedConnectionID ? key : nil })
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)

        let hello = try Wire.json(.hello, Hello(name: "Synthetic Mac", width: 480, height: 270,
            settings: ScreenWallStream.settings, canControl: false))
        var hosts: [NWEndpoint: Peer] = [:]
        var receivedWallACK = false
        listener.newConnectionHandler = { connection in
            Task { @MainActor in
                let host = Peer(connection: connection)
                hosts[connection.endpoint] = host
                host.onMessage = { message in
                    if message.kind == .acknowledgement && message.payload == Data([0, 0, 0, 1]) {
                        DispatchQueue.main.async { receivedWallACK = true }
                    }
                }
                host.onReady = { [weak host] in
                    guard let host else { return }
                    let role = MediaSecureTransport.negotiatedRole(on: connection)
                    switch role {
                    case .screenWall:
                        guard ConnectionApproval.authenticatedCredential(on: connection)?.id == key.approvedConnectionID else {
                            host.close("Fixture credential not authenticated")
                            return
                        }
                        host.send(hello)
                        host.send(video)
                    case nil:
                        host.send(Message(.controlStatus))
                    default: host.close("Unexpected test role")
                    }
                }
                host.start()
            }
        }
        var ready = false
        listener.stateUpdateHandler = { state in
            if case .ready = state { DispatchQueue.main.async { ready = true } }
        }
        listener.start(queue: DispatchQueue(label: "screen-wall-fixture.listener"))
        defer { listener.cancel(); hosts.values.forEach { $0.close() } }
        try await wait("Loopback listener did not start") { ready }
        guard let port = listener.port, port != .any else { throw CheckFailure("Listener did not bind a port") }

        let normal = Peer(connection: NWConnection(host: "127.0.0.1", port: port, using: SecureTransport.parameters(key: key)))
        defer { normal.close() }
        var normalMessage = false
        normal.onMessage = { message in DispatchQueue.main.async { normalMessage = message.kind == .controlStatus } }
        normal.start()
        try await wait("Existing desktop prefix failed after adding the wall role") { normalMessage }
        print("PASS existing desktop transport still negotiates independently")

        if let path = ProcessInfo.processInfo.environment["QUIETDESK_WALL_TEST_VIEWER"] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = ["wall-fixture", "--port", String(port.rawValue), "--installation", key.approvedConnectionID!.uuidString]
            try process.run()
            defer { if process.isRunning { process.terminate() } }
            try await wait("Rust wall viewer timeout") { !process.isRunning }
            guard process.terminationStatus == 0 else { throw CheckFailure("Rust viewer could not read the approved Swift wall stream") }
            try await wait("Swift host did not receive the wall frame acknowledgement") { receivedWallACK }
            print("PASS Rust viewer returned a paced acknowledgement to Swift")
        }

        var tiles: [ScreenWallTile] = []
        var peers: [Peer] = []
        var sockets: [NWConnection] = []
        defer { peers.forEach { $0.close() } }
        for count in [4, ScreenWallStream.maximumDevices] {
            let start = ContinuousClock.now
            let cpuBefore = resources().cpu
            while tiles.count < count {
                let name = "Synthetic Mac \(tiles.count + 1)"
                let tile = ScreenWallTile(title: name, machineID: UUID(), session: DeskModel(mode: .viewer, services: services, screenWallViewer: true),
                                          launchWall: {}, launchControl: {})
                let connection = NWConnection(host: "127.0.0.1", port: port,
                    using: try MediaSecureTransport.tlsParameters(key: key, roles: [.screenWall]))
                let peer = Peer(connection: connection, handshakeTimeout: 25)
                peer.onMessageHandled = { [weak peer, weak tile] message, resume in
                    DispatchQueue.main.async {
                        guard let peer, let tile else { resume(); return }
                        tile.receive(message, peer: peer, expectedRelayID: nil, resume: resume) { _ in }
                    }
                }
                peer.onClose = { [weak tile] _ in
                    DispatchQueue.main.async { tile?.invalidateImage() }
                }
                peer.start()
                tiles.append(tile)
                peers.append(peer)
                sockets.append(connection)
            }
            try await wait("Expected \(count) independently decoded synthetic tiles") {
                tiles.allSatisfy { $0.image?.width == 480 && $0.lastFrame != nil }
            }
            let bodyBytes = peers.reduce(0 as UInt64) { $0 + $1.trafficMeter.snapshot().totals.receivedBytes }
            let usage = resources()
            let cpu = String(format: "%.3f", usage.cpu - cpuBefore)
            print("PASS \(count) tiles, first frames \(start.duration(to: .now)), \(bodyBytes) received bytes, CPU \(cpu)s, peak RSS \(usage.peakBytes) bytes")
        }

        guard let rendered = tiles.first?.image else {
            throw CheckFailure("Rendered tile image missing")
        }
        guard let encoded = WorkspaceImage.jpeg(rendered), let jpeg = Data(base64Encoded: encoded), jpeg.count <= 128 * 1024,
              let decoded = NSBitmapImageRep(data: jpeg), decoded.pixelsWide <= 480, decoded.pixelsHigh <= 480,
              WorkspaceImage.jpeg(nil) == nil else {
            throw CheckFailure("Workspace thumbnails must be display-only, bounded and empty after revocation")
        }
        print("PASS bounded workspace thumbnails and revoked preview redaction")

        guard let lastFrame = tiles[0].lastFrame,
              !tiles[0].isFrameStale(at: lastFrame.addingTimeInterval(4)),
              tiles[0].isFrameStale(at: lastFrame.addingTimeInterval(5)),
              tiles[0].image != nil, tiles[0].endStatus == nil else {
            throw CheckFailure("Picture freshness changed the image or ended a live connection")
        }
        print("PASS a live tile with no recent frames retains its image and reports it as stale")

        let rejected = ScreenWallTile(title: "Refused Mac", machineID: UUID(), session: DeskModel(mode: .viewer, services: services, screenWallViewer: true),
                                     launchWall: {}, launchControl: {})
        let termination = try SessionTermination(.ended).message()
        rejected.receive(termination, peer: peers[0], expectedRelayID: nil, resume: {}) { _ in }
        guard rejected.image == nil, rejected.lastFrame == nil, rejected.endStatus != nil else {
            throw CheckFailure("Refusal displayed a frame")
        }
        rejected.receive(try SessionTermination(.ended, screenWallFailure: .captureUnavailable).message(),
                         peer: peers[0], expectedRelayID: nil, resume: {}) { _ in }
        guard rejected.endStatus == QuietDeskText.text("对方无法采集或编码屏幕，请检查共享显示器和屏幕录制权限"),
              rejected.image == nil else {
            throw CheckFailure("Capture failure was hidden behind a generic termination")
        }
        let future = try SessionTermination.read(Data(#"{"operation":"ended","wallFailure":"future"}"#.utf8))
        guard future.operation == .ended, future.screenWallFailure == nil else {
            throw CheckFailure("Unknown failure code did not use the legacy fallback")
        }
        print("PASS screen-wall failure reason, legacy refusal and future-code fallback")
        guard let revokeAddress = sockets[0].currentPath?.localEndpoint, let revokeHost = hosts[revokeAddress],
              let failedAddress = sockets[1].currentPath?.localEndpoint, let failedHost = hosts[failedAddress] else {
            throw CheckFailure("Could not resolve the two synthetic host sockets")
        }
        let stoppedAt = ContinuousClock.now
        revokeHost.closeAfterSessionTermination(notify: true)
        failedHost.close("Synthetic network break")
        try await wait("The revoked tile or disconnected tile retained its image") {
            tiles[0].image == nil && tiles[1].image == nil
        }
        guard tiles[0].image == nil, tiles[0].lastFrame != nil, tiles[2].image != nil else {
            throw CheckFailure("Revocation disturbed another tile or erased its last-update timestamp")
        }
        guard !tiles[0].isFrameStale(at: Date.distantFuture) else {
            throw CheckFailure("A cleared tile was still reported as stale")
        }
        tiles[2].invalidateImage()
        tiles[2].receive(video, peer: peers[2], expectedRelayID: nil, resume: {}) { _ in }
        guard tiles[2].image == nil, tiles[3].image != nil else {
            throw CheckFailure("A stale packet repainted a cleared tile")
        }
        print("PASS live, refused and disconnected tiles, network failure, revocation and cleared image cache (cleared in \(stoppedAt.duration(to: .now)))")


    }

    @MainActor
    private static func checkFocusedPreview(owner: AccountInstallationBinding, peer: UUID) async throws {
        let preview = FocusedDevicePreview()
        let first = FocusedDevicePreview.Target.record(peer), second = FocusedDevicePreview.Target.account(owner, peer)
        func jpeg(width: Int) throws -> Data {
            guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: 8, bitsPerSample: 8,
                samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
                let data = bitmap.representation(using: .jpeg, properties: [:]) else { throw CheckFailure("Could not encode a fixture image") }
            return data
        }
        let valid = try jpeg(width: 16), oversized = try jpeg(width: AccountRouteRunner.previewLongestEdge + 1)
        let image = try AccountRouteRunner.decodePreview(valid)
        guard image.width == 16, image.height == 8, (try? AccountRouteRunner.decodePreview(valid.prefix(12))) == nil,
              (try? AccountRouteRunner.decodePreview(oversized)) == nil else { throw CheckFailure("Invalid preview JPEG accepted") }
        var authorized = true, attempts: [FocusedDevicePreview.Target] = [], cancelled = 0
        var completed = 0
        var pending: [Int: CheckedContinuation<DeviceCardPreview?, Never>] = [:]
        defer { for request in pending.values { request.resume(returning: nil) } }
        func select(_ target: FocusedDevicePreview.Target, focused: Bool = true) {
            preview.update(.init(target: target, isFocused: focused)) {
                let index = attempts.count
                attempts.append(target)
                // Deliver even after cancellation to exercise an already in-flight network or decoder callback.
                let result: DeviceCardPreview? = await withCheckedContinuation { pending[index] = $0 }
                completed += 1
                if Task.isCancelled { cancelled += 1 }
                return result
            }
        }
        let picture = DeviceCardPreview(image: image, isAuthorized: { authorized })
        let newerImage = try AccountRouteRunner.decodePreview(jpeg(width: 24))
        let newerPicture = DeviceCardPreview(image: newerImage, isAuthorized: { authorized })
        select(first)
        try await wait("Focused record was never requested") { pending[0] != nil }
        select(first)
        select(second)
        try await wait("Newly selected account device was never requested") { pending[1] != nil }
        pending.removeValue(forKey: 1)?.resume(returning: picture)
        try await wait("Focused device did not show its frame") { preview.image(for: second) != nil }
        pending.removeValue(forKey: 0)?.resume(returning: newerPicture)
        try await wait("Switching devices did not cancel the previous request") { cancelled == 1 }
        guard attempts == [first, second], preview.image(for: first) == nil, preview.image(for: second) === image else {
            throw CheckFailure("A duplicate or late response overwrote a different focused device")
        }
        select(second, focused: false)
        guard preview.image(for: second) === image else { throw CheckFailure("Losing focus cleared the snapshot") }
        select(second)
        select(second)
        try await wait("Regaining focus did not request a new frame") { pending[2] != nil }
        guard preview.image(for: second) === image else { throw CheckFailure("Refreshing cleared the previous frame") }
        select(second, focused: false)
        pending.removeValue(forKey: 2)?.resume(returning: newerPicture)
        try await wait("Losing window focus did not cancel in-flight work") { cancelled == 2 }
        guard attempts == [first, second, second], preview.image(for: second) === image else {
            throw CheckFailure("A cancelled refresh altered the background snapshot")
        }
        select(second)
        try await wait("Missing retry on focus") { pending[3] != nil }
        pending.removeValue(forKey: 3)?.resume(returning: newerPicture)
        try await wait("New snapshot did not replace the old frame") { preview.image(for: second) === newerImage }
        select(second, focused: false)
        select(second)
        try await wait("Missing refresh after successful replacement") { pending[4] != nil }
        pending.removeValue(forKey: 4)?.resume(returning: nil)
        try await wait("Refresh failure was never delivered") { completed == 5 }
        guard preview.image(for: second) === newerImage else { throw CheckFailure("A failed refresh cleared the snapshot") }
        select(second, focused: false)
        authorized = false
        guard preview.image(for: second) == nil else { throw CheckFailure("Revoked preview remained visible") }
        authorized = true
        select(first, focused: false)
        select(second, focused: false)
        await Task.yield()
        guard attempts == [first, second, second, second, second], preview.image(for: second) == nil else {
            throw CheckFailure("An inactive selection fetched or kept another device's frame")
        }
        preview.update(nil)
        print("PASS device hero keeps the last authorized snapshot across blur, refreshes once per focus and ignores late results")
    }

    private static func resources() -> (cpu: Double, peakBytes: Int) {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let seconds = Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
        let microseconds = Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec)
        return (seconds + microseconds / 1_000_000, usage.ru_maxrss)
    }

    @MainActor
    private static func wait(_ failure: String, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw CheckFailure(failure) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private static func syntheticVideo() async throws -> Message {
        let encoder = try VideoEncoder(width: 480, height: 270, settings: ScreenWallStream.settings)
        defer { encoder.stop() }
        var image: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        guard CVPixelBufferCreate(nil, 480, 270, kCVPixelFormatType_32BGRA, attributes, &image) == kCVReturnSuccess,
              let image else { throw CheckFailure("Could not allocate a synthetic frame") }
        CVPixelBufferLockBaseAddress(image, [])
        if let bytes = CVPixelBufferGetBaseAddress(image) {
            memset(bytes, 48, CVPixelBufferGetDataSize(image))
        }
        CVPixelBufferUnlockBaseAddress(image, [])
        let packet: VideoPacket = try await CallbackOperation.run { finish in
            encoder.onOutput = finish
            encoder.onDropped = { _ in finish(.failure(CheckFailure("Synthetic frame was dropped"))) }
            do { try encoder.encode(image, time: .zero, sequence: 1, forceKeyFrame: true) }
            catch { finish(.failure(error)) }
        }
        return try Message(.video, packet.encode())
    }
}
