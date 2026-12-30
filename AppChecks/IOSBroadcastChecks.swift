import CoreImage
import Foundation
import QuietDeskCore

@main
enum IOSBroadcastChecks {
    static func main() async throws {
        guard CommandLine.arguments.count == 2 else { fatalError("Provide an isolated fixture folder") }
        precondition(BroadcastMailbox() == nil)
        try checkMailbox(URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true))
        try checkNegotiation()
        try await checkFrame()
        print("iOS broadcast fixture passed: consent, replay, restart, orientation, H.264 and peer negotiation")
    }

    private static func checkMailbox(_ folder: URL) throws {
        let mailbox = BroadcastMailbox(folder: folder)
        try expectRejection { _ = try mailbox.consume() }
        let foreign = BroadcastInvitation(id: UUID(), origin: URL(string: "https://example.invalid")!,
                                          token: "synthetic", invite: "legacy", startBefore: .now.addingTimeInterval(60))
        try mailbox.arm(foreign)
        try expectRejection { _ = try mailbox.consume() }
        precondition(mailbox.status(for: foreign.id) == nil)
        let origin = URL(string: OfficialAccount.origin)!
        let expired = BroadcastInvitation(id: UUID(), origin: origin, token: "synthetic", invite: "expired",
                                          startBefore: .now.addingTimeInterval(-1))
        try mailbox.arm(expired)
        try expectRejection { _ = try mailbox.consume() }
        let first = BroadcastInvitation(id: UUID(), origin: origin, token: "synthetic", invite: "first",
                                        startBefore: .now.addingTimeInterval(60))
        try mailbox.arm(first)
        let consumed = try mailbox.consume()
        precondition(consumed.id == first.id)
        try mailbox.publish(.paused, for: first.id)
        precondition(mailbox.status(for: first.id)?.phase == .paused)
        try expectRejection { _ = try mailbox.consume() }
        try mailbox.publish(.ended, for: first.id)
        try expectRejection { _ = try mailbox.consume() }
        mailbox.disarm(first.id)
        try expectRejection { _ = try mailbox.consume() }
        let replacement = BroadcastInvitation(id: UUID(), origin: origin, token: "synthetic", invite: "new",
                                              startBefore: .now.addingTimeInterval(60))
        try mailbox.arm(replacement)
        mailbox.disarm(first.id)
        let reconnected = try mailbox.consume()
        precondition(reconnected.id == replacement.id)
    }

    private static func expectRejection(_ operation: () throws -> Void) throws {
        do { try operation() }
        catch is DeskError { return }
        throw DeskError.invalid("Expected authorization rejection")
    }

    private static func checkNegotiation() throws {
        let hello = try Wire.json(.hello, BroadcastVideoCanvas.hello)
        precondition(!BroadcastVideoCanvas.hello.canControl && BroadcastVideoCanvas.hello.remoteAudioV1 == nil)
        let oldViewer = SessionCapabilities.viewer(hostAdvertised: false)
        precondition(oldViewer.initialOffer() == nil)
        let viewerWithoutPermissions = SessionCapabilities.viewer(hostAdvertised: true)
        var host = SessionCapabilities.host(local: [.sessionPermissions])
        _ = try host.receive(viewerWithoutPermissions.initialOffer()!.payload)
        precondition(!host.negotiated.contains(.sessionPermissions))

        let id = UUID()
        var viewer = TemporaryAssistance.ViewerAdmission(session: id)
        let (_, offer) = try viewer.acceptHello(hello)
        host = SessionCapabilities.host(local: [.sessionPermissions])
        let reply = try host.receive(offer.payload)!
        try viewer.acceptCapabilities(reply)
        let gate = SessionPermissionGate(binding: .init(sessionID: id, actorID: "viewer", targetID: "phone"),
                                         permissions: .view)
        try viewer.acceptPermissions(gate.snapshot.message(using: host)!)
        precondition(viewer.permissions == .view && gate.authorize(.input, for: gate.binding) == nil)
        gate.end()
        precondition(!gate.snapshot.permissions.contains(.view))
    }

    private static func checkFrame() async throws {
        let canvas = try BroadcastVideoCanvas()
        let width = 160
        let height = 80
        var pixels: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &pixels)
        guard let pixels else { throw DeskError.invalid("Could not make synthetic image") }
        let sourceBounds = CGRect(x: 0, y: 0, width: width, height: height)
        let image = CIImage(color: .white).cropped(to: sourceBounds)
        CIContext().render(image, to: pixels, bounds: sourceBounds, colorSpace: CGColorSpaceCreateDeviceRGB())
        guard let rotated = canvas.render(pixels, orientation: 6) else {
            throw DeskError.invalid("Could not render synthetic image")
        }
        try checkLetterbox(rotated)
        let size = BroadcastVideoCanvas.side
        let encoder = try VideoEncoder(width: size, height: size, settings: BroadcastVideoCanvas.settings,
                                       h264Baseline: true)
        let packet: VideoPacket = try await CallbackOperation.run { finish in
            encoder.onOutput = finish
            do {
                try encoder.encode(rotated, time: .zero, sequence: 1, forceKeyFrame: true)
                encoder.stop()
            } catch { finish(.failure(error)) }
        }
        let received = try VideoPacket.decode(packet.encode())
        precondition(received.sequence == 1 && received.codec == .h264)
        let decoder = VideoDecoder()
        let frame: CVPixelBuffer = try await CallbackOperation.run { finish in
            decoder.decode(received, completion: finish)
        }
        precondition(CVPixelBufferGetWidth(frame) == size && CVPixelBufferGetHeight(frame) == size)
    }

    private static func checkLetterbox(_ rotated: CVPixelBuffer) throws {
        CVPixelBufferLockBaseAddress(rotated, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(rotated, .readOnly) }
        guard let plane = CVPixelBufferGetBaseAddressOfPlane(rotated, 0) else {
            throw DeskError.invalid("Missing synthetic luma plane")
        }
        let stride = CVPixelBufferGetBytesPerRowOfPlane(rotated, 0)
        let center = BroadcastVideoCanvas.side / 2
        let luma = plane.assumingMemoryBound(to: UInt8.self)
        precondition(luma[30 * stride + center] > 200)
        precondition(luma[center * stride + 30] < 60)
    }
}
