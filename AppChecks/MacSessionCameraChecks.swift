import AppKit
import QuietDeskCore

@MainActor
private final class FakeCamera: SessionCameraSource {
    var captures: [(device: String, frame: (Data) -> Void, fail: () -> Void)] = []
    var stops = 0

    func start(device: String, frame: @escaping (Data) -> Void, failed: @escaping () -> Void) throws {
        captures.append((device, frame, failed))
    }

    func stop() { stops += 1 }
}

@main
struct MacSessionCameraChecks {
    @MainActor
    static func main() throws {
        let fake = FakeCamera()
        let host = MacSessionCamera(source: fake, locked: { false })
        let viewer = MacSessionCamera(locked: { false })
        let hostExtensions = AppleSessionExtensions()
        let viewerExtensions = AppleSessionExtensions()
        var hostAllowed = true
        hostExtensions.registerOutbound(.sessionPermissions)
        viewerExtensions.registerOutbound(.sessionPermissions)
        host.register(in: hostExtensions, allowed: { hostAllowed }) {
            _ = try! viewerExtensions.receive($0, reply: { _ in })
        }
        viewer.register(in: viewerExtensions, allowed: { true }) {
            _ = try! hostExtensions.receive($0, reply: { _ in })
        }
        hostExtensions.beginHost(advertised: true)
        precondition(!host.available && !viewer.available)
        let offer = viewerExtensions.beginViewer(hostAdvertised: true)!
        _ = try hostExtensions.receive(offer) {
            _ = try! viewerExtensions.receive($0, reply: { _ in })
        }
        precondition(host.available && viewer.available && fake.captures.isEmpty)
        let rogue = Data(#"{"action":"started","id":"65CF7F75-B4A2-4FD3-B55A-7204E042CBA5"}"#.utf8)
        _ = try hostExtensions.receive(Message(.cameraControl, rogue), reply: { _ in })
        precondition(fake.captures.isEmpty)

        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8,
                                      samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB,
                                      bytesPerRow: 0, bitsPerPixel: 0)!
        let jpeg = bitmap.representation(using: .jpeg, properties: [:])!
        host.start(device: "one", sessionName: "synthetic", showIndicator: false)
        fake.captures[0].frame(jpeg)
        precondition(viewer.image != nil && viewer.active)
        host.start(device: "two", sessionName: "synthetic", showIndicator: false)
        fake.captures[0].frame(jpeg)
        precondition(viewer.image == nil && fake.stops == 1)
        fake.captures[1].frame(jpeg)
        precondition(viewer.image != nil)
        fake.captures[1].fail()
        precondition(!host.active && !viewer.active && viewer.image == nil)

        host.start(device: "one", sessionName: "synthetic", showIndicator: false)
        viewer.stop()
        precondition(!host.active && !viewer.active)
        host.start(device: "one", sessionName: "synthetic", showIndicator: false)
        hostAllowed = false
        host.accessChanged()
        precondition(!host.active && !viewer.active && fake.stops == 4)
        hostAllowed = true
        host.start(device: "one", sessionName: "synthetic", showIndicator: false)
        hostExtensions.end()
        viewerExtensions.end()
        precondition(!host.active && !viewer.active && fake.stops == 5)
        print("Camera negotiation, host start, frames, switch, failure, viewer stop, revocation and teardown passed")
    }
}
