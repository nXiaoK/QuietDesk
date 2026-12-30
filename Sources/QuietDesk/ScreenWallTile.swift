import AppKit
import Combine
import QuietDeskCore

@MainActor
final class ScreenWallTile: ObservableObject, Identifiable {
    let id = UUID()
    let title: String
    let machineID: UUID
    let session: DeskModel
    let launchControl: () -> Void
    let launchWall: () -> Void
    @Published private(set) var image: CGImage?
    @Published private(set) var lastFrame: Date?
    @Published private(set) var hostName: String?
    @Published private(set) var endStatus: String?

    private var decoder: VideoDecoder?
    private var epoch = UUID()
    private let frameDeadline = ConnectionStartupDeadline()

    init(title: String, machineID: UUID, session: DeskModel,
         launchWall: @escaping () -> Void, launchControl: @escaping () -> Void) {
        self.title = title
        self.machineID = machineID
        self.session = session
        self.launchWall = launchWall
        self.launchControl = launchControl
        session.screenWallTile = self
    }

    func start() {
        endStatus = nil
        launchWall()
    }

    func end(_ reason: String) {
        endStatus = reason
        invalidateImage()
        session.stop(reason: reason)
    }

    func invalidateImage() {
        epoch = UUID()
        image = nil
        frameDeadline.cancel()
        decoder?.stop()
        decoder = nil
    }

    func isFrameStale(at date: Date) -> Bool {
        guard image != nil, let lastFrame else { return false }
        return date.timeIntervalSince(lastFrame) >= 5
    }

    func receive(_ message: Message, peer: Peer, expectedRelayID: UUID?, resume: @escaping () -> Void,
                 onHello: (Hello) -> Void) {
        do {
            switch message.kind {
            case .hello:
                let hello = try Wire.readJSON(Hello.self, message.payload)
                let settings = ScreenWallStream.settings
                guard decoder == nil, hello.version == Wire.version, !hello.canControl, hello.settings == settings,
                      (2...settings.longestEdge).contains(hello.width), (2...settings.longestEdge).contains(hello.height),
                      expectedRelayID == nil || expectedRelayID == hello.relayDeviceID else {
                    throw DeskError.invalid("屏幕墙主机或画面参数不匹配")
                }
                let edge = Int32(settings.longestEdge)
                decoder = VideoDecoder(maximumWidth: edge, maximumHeight: edge)
                hostName = hello.name
                frameDeadline.arm(after: .seconds(12)) { [weak self] in self?.end("未收到首帧，连接已结束") }
                onHello(hello)
                resume()
            case .video:
                guard let decoder else { throw DeskError.invalid("未获授权的屏幕墙画面") }
                let packet = try VideoPacket.decode(message.payload)
                guard packet.codec == .h264 else { throw DeskError.invalid("屏幕墙编码不受支持") }
                let epoch = epoch
                let interval = Duration.milliseconds(1_000 / ScreenWallStream.settings.framesPerSecond)
                let nextFrame = ContinuousClock.now + interval
                decoder.decode(packet) { [weak self, weak peer] result in
                    let image = (try? result.get()).flatMap { RemoteFrameSnapshot(frame: $0).image() }
                    Task { @MainActor in
                        guard let self, let peer, self.epoch == epoch else { resume(); return }
                        guard let image else { resume(); self.end("缩略画面解码失败"); return }
                        self.frameDeadline.cancel()
                        self.image = image
                        self.lastFrame = Date()
                        try? await Task.sleep(until: nextFrame, clock: .continuous)
                        guard self.epoch == epoch else { resume(); return }
                        var acknowledgement = Data()
                        acknowledgement.put(packet.sequence)
                        peer.send(Message(.acknowledgement, acknowledgement))
                        resume()
                    }
                }
            case .sessionTermination:
                let notice = try SessionTermination.read(message.payload)
                guard notice.operation == .ended else {
                    throw DeskError.invalid("屏幕墙结束消息无效")
                }
                let reason = switch notice.screenWallFailure {
                case .approvalUnavailable: "对方暂时无法批准观看，请确认共享已开启且屏幕已解锁"
                case .approvalNotGranted: "对方未同意观看请求，或请求已超时"
                case .approvalExpired: "屏幕墙授权已失效，请重新请求"
                case .captureUnavailable: "对方无法采集或编码屏幕，请检查共享显示器和屏幕录制权限"
                case .frameTooLarge: "对方画面超出屏幕墙的单帧大小限制"
                case nil: decoder == nil ? "对方未同意观看或授权已失效" : "对方已停止共享"
                }
                end(QuietDeskText.text(reason))
                resume()
            default:
                throw DeskError.invalid("屏幕墙收到不支持的消息")
            }
        } catch {
            end(error.localizedDescription)
            resume()
        }
    }
}
