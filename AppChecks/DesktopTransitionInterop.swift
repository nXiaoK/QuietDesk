import Foundation
import Network
import QuietDeskCore
import VideoToolbox

/// Test-only Swift viewer for two synthetic sources. The probe accepts one
/// loopback connection. Only the calling thread owns the display state.
enum DesktopTransitionInterop {
    private enum Event {
        case ready, received(Message), closed
        case decoded(MediaFrameHeader, CGImage), committed(MediaStreamID), decodeFailed
    }

    private final class Inbox: @unchecked Sendable {
        private let lock = NSCondition()
        private var events = [Event]()

        func post(_ event: Event) {
            lock.lock()
            events.append(event)
            lock.signal()
            lock.unlock()
        }

        func next(until deadline: Date) throws -> Event {
            lock.lock()
            defer { lock.unlock() }
            while events.isEmpty {
                guard lock.wait(until: deadline) else { throw DeskError.invalid("No transition event before deadline") }
            }
            return events.removeFirst()
        }
    }

    static func run(port: UInt16, key: PairingKey) throws -> UUID {
        typealias Viewer = DesktopTransitionViewer
        let invalid = DeskError.invalid("Unexpected display, permission or media state during transition")
        let bounds = CGRect(x: 0, y: 0, width: 640, height: 360)
        guard let canvas = CGContext(data: nil, width: 640, height: 360, bitsPerComponent: 8, bytesPerRow: 640 * 4,
                                     space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let pixels = canvas.data, let endpoint = NWEndpoint.Port(rawValue: port) else { throw invalid }
        func blank() -> Bool {
            canvas.flush()
            return UnsafeRawBufferPointer(start: pixels, count: canvas.bytesPerRow * canvas.height).allSatisfy { $0 == 0 }
        }
        canvas.clear(bounds)
        let inbox = Inbox()
        let peer = Peer(connection: NWConnection(host: "127.0.0.1", port: endpoint,
                                                  using: SecureTransport.parameters(key: key, responsiveAcknowledgements: true)))
        let settings = StreamSettings(longestEdge: 1920, framesPerSecond: 30, megabits: 3)
        let media = try MediaSession.viewer(control: peer, key: key, host: "127.0.0.1", port: port, settings: settings, udpEnabled: false)
        let decoder = VideoDecoder()
        defer {
            media.stop()
            decoder.stop()
            peer.close("transition check finished")
        }
        peer.onReady = { inbox.post(.ready) }
        peer.onMessage = { inbox.post(.received($0)) }
        peer.onClose = { _ in inbox.post(.closed) }
        media.onVideo = { frame, complete in
            decoder.decode(frame.packet) { result in
                var image: CGImage?
                guard case .success(let buffer) = result,
                      VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &image) == noErr,
                      let image else {
                    inbox.post(.decodeFailed)
                    complete(false)
                    return
                }
                inbox.post(.decoded(frame.header, image))
                complete(true)
            }
        }
        media.onCommitStream = { stream, _ in inbox.post(.committed(stream)) }
        let both: Set<SessionCapability> = [.sessionPermissions, .desktopTransitionV1]
        var capabilities = SessionCapabilities.viewer(hostAdvertised: true, local: both)
        let deadline = Date().addingTimeInterval(18)
        peer.start()
        guard case .ready = try inbox.next(until: deadline), let offer = capabilities.initialOffer() else { throw invalid }
        peer.send(offer)
        guard case .received(let reply) = try inbox.next(until: deadline), reply.kind == .capabilityOffer,
              try capabilities.receive(reply.payload) == nil, capabilities.negotiated == both,
              case .received(let first) = try inbox.next(until: deadline), first.kind == .sessionPermissions else { throw invalid }
        let id = try Wire.readJSON(SessionPermissionSnapshot.self, first.payload).sessionID
        guard let display = Viewer(capabilities: capabilities, sessionID: id, expires: .now + .seconds(20), waitLimit: .seconds(10)),
              try display.receive(first) == .awaitingSource(1), blank() else { throw invalid }
        media.start()

        var picture: (MediaFrameHeader, CGImage)?
        var active: (Viewer.Stamp, MediaStreamID)?
        var retired: (Viewer.Stamp, MediaStreamID)?
        var painted: MediaStreamID?
        var confirmations = [Viewer.Change]()
        while Date() < deadline {
            switch try inbox.next(until: deadline) {
            case .ready, .closed, .decodeFailed:
                throw invalid
            case .decoded(let header, let image):
                guard case .viewOnly(let stamp) = display.phase, picture == nil, painted == nil, blank(),
                      header.frameID == 1, header.isIDR, !display.allowsInput(stamp, stream: header.stream) else { throw invalid }
                let expected = stamp.surfaceEpoch == 1 ? (640, 360) : (320, 240)
                guard (image.width, image.height) == expected else { throw invalid }
                picture = (header, image)
            case .committed(let stream):
                guard let (header, _) = picture, header.stream == stream, case .viewOnly(let stamp) = display.phase,
                      display.committed(stamp, header: header), !display.allowsInput(stamp, stream: stream) else { throw invalid }
            case .received(let message):
                if media.receive(message) { continue }
                switch try display.receive(message) {
                case .viewOnly:
                    guard active == nil, painted == nil, blank() else { throw invalid }
                case .clearing:
                    guard let prior = active, !display.allowsInput(prior.0, stream: prior.1),
                          prior.1 == painted, !blank() else { throw invalid }
                    retired = prior
                    active = nil
                    canvas.clear(bounds)
                    painted = nil
                case .confirm(let request):
                    let observed: Viewer.Change
                    switch request.change {
                    case .present:
                        guard let (header, image) = picture, blank() else { throw invalid }
                        canvas.draw(image, in: bounds)
                        guard !blank(), !display.allowsInput(request.stamp, stream: header.stream) else { throw invalid }
                        painted = header.stream
                        picture = nil
                        observed = .present(header)
                    case .clear:
                        guard painted == nil, picture == nil, blank(), retired != nil else { throw invalid }
                        observed = .clear
                    }
                    guard let receipt = display.completed(request, observed: observed),
                          display.completed(request, observed: observed) == nil else { throw invalid }
                    confirmations.append(observed)
                    peer.send(receipt)
                case .interactive(let stamp):
                    guard let stream = painted, display.allowsInput(stamp, stream: stream) else { throw invalid }
                    if let retired {
                        guard !display.allowsInput(retired.0, stream: retired.1),
                              !display.allowsInput(stamp, stream: retired.1) else { throw invalid }
                    }
                    active = (stamp, stream)
                case .ended:
                    guard let active, let retired, active.0.surfaceEpoch == 2, retired.0.surfaceEpoch == 1,
                          !display.allowsInput(active.0, stream: active.1), confirmations.count == 3, confirmations[1] == .clear,
                          active.0.sessionID == id, retired.0.sessionID == id else { throw invalid }
                    canvas.clear(bounds)
                    guard blank() else { throw invalid }
                    return id
                default: throw invalid
                }
            }
        }
        throw DeskError.invalid("Transition check expired")
    }
}
