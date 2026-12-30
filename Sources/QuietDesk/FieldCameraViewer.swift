import AppKit
import QuietDeskCore
import SwiftUI

@MainActor
final class FieldCameraViewer: ObservableObject {
    @Published private(set) var image: CGImage?
    @Published private(set) var marks: [CollaborationPoint] = []
    @Published private(set) var frozen = false
    @Published private(set) var mayTalk = false
    @Published private(set) var streamStopped = false
    @Published private(set) var voiceOffered = false
    @Published var voiceConsent = true {
        didSet {
            if oldValue != voiceConsent {
                if voiceConsent {
                    configureReceiver()
                } else {
                    retireVoice()
                    mayTalk = false
                }
            }
        }
    }
    let talk: MacPushToTalk

    init(talk: MacPushToTalk? = nil) {
        self.talk = talk ?? MacPushToTalk(retireOnOutputChange: true)
    }

    private var stream: UUID?
    private var sequence: UInt64 = 0
    private var lastMark: ContinuousClock.Instant?
    private var watchdog: Task<Void, Never>?
    private var snapshot: SessionPermissionSnapshot?
    private var receiver: CollaborationReceiver?
    private var send: ((Message, ((Bool) -> Void)?) -> Void)?
    private var timedOut: (() -> Void)?

    func connect(access: CollaborationAccess, send: @escaping (Message, ((Bool) -> Void)?) -> Void,
                 sendRealtime: MacPushToTalk.SendRealtime? = nil, timedOut: @escaping () -> Void) {
        self.send = send
        self.timedOut = timedOut
        receiver = .init(access: access)
        talk.connect(revision: { [weak self] in
            guard let self, self.mayTalk else { return nil }
            return self.snapshot?.revision
        }, send: send, sendRealtime: sendRealtime, onAudioLoss: { [weak self] in
            self?.retireVoice()
            self?.configureReceiver()
        })
        refreshWatchdog()
    }

    func update(_ snapshot: SessionPermissionSnapshot?) {
        if self.snapshot?.revision != snapshot?.revision { retireVoice() }
        self.snapshot = snapshot
        frozen = snapshot?.permissions.contains(.annotate) == true
        voiceOffered = snapshot?.permissions.contains(.talkToHost) == true
        configureReceiver()
    }

    private func retireVoice() {
        talk.release()
        apply(receiver?.configure(snapshot: snapshot, local: [.view, .annotate], canvas: 0) ?? [])
    }

    private func configureReceiver() {
        mayTalk = voiceOffered && voiceConsent
        let local: SessionPermission = voiceConsent ? CameraAssistance.permissions : [.view, .annotate]
        apply(receiver?.configure(snapshot: snapshot, local: local, canvas: 0) ?? [])
    }

    func receive(_ message: Message) throws {
        guard snapshot?.permissions.contains(.view) == true else { return }
        switch message.kind {
        case .cameraControl:
            let control = try SessionCameraControl.decode(message)
            switch control.action {
            case .started:
                stream = control.id
                streamStopped = false
                image = nil
                marks = []
                lastMark = nil
                controlSend(.ready, control.id)
                refreshWatchdog()
            case .stopped, .failed:
                guard control.id == stream else { return }
                stream = nil
                streamStopped = true
                image = nil
                marks = []
                refreshWatchdog()
            case .ready: break
            }
        case .cameraJPEG:
            guard let stream, let frame = SessionCameraFrame.image(message.payload, id: stream) else { return }
            if !frozen || image == nil { image = frame }
            controlSend(.ready, stream)
            refreshWatchdog()
        case .talkControl, .talkFrame:
            expire()
            if let effects = try? receiver?.receive(message, now: Self.now) { apply(effects) }
        default:
            expire()
            apply(try receiver?.receive(message, now: Self.now) ?? [])
        }
    }

    func annotate(at point: CGPoint, size: CGSize) {
        guard frozen, image != nil, let normalized = CameraAssistance.mark(at: point, in: size),
              marks.count < 4_096, lastMark.map({ $0.duration(to: .now) >= .milliseconds(30) }) ?? true else { return }
        emit(.points, points: [normalized])
        lastMark = .now
    }

    func clearMarks() {
        guard !marks.isEmpty else { return }
        emit(.clear, points: [])
    }

    private func emit(_ action: CollaborationUpdate.Action, points: [CollaborationPoint]) {
        guard let snapshot else { return }
        sequence += 1
        let update = CollaborationUpdate(revision: snapshot.revision, sequence: sequence, canvas: 1,
                                         action: action, points: points)
        guard let message = try? CollaborationPacket.surface(.annotation, update).message() else { return }
        send?(message, nil)
        if action == .clear { marks = [] }
        else { marks += points }
    }

    private func controlSend(_ action: SessionCameraControl.Action, _ id: UUID) {
        if let message = try? SessionCameraControl(action, id).message() { send?(message, nil) }
    }

    private func refreshWatchdog() {
        // Measure from the last accepted camera event. Starting the clock
        // after a busy main actor resumes could extend a stale camera lease.
        let deadline = ContinuousClock.now + .seconds(5)
        watchdog?.cancel()
        watchdog = Task { [weak self] in
            do { try await Task.sleep(until: deadline, tolerance: .milliseconds(10), clock: .continuous) } catch { return }
            guard !Task.isCancelled else { return }
            self?.timedOut?()
        }
    }

    private static var now: UInt64 { UInt64(SessionClock.uptime * 1000) }

    private func expire() { apply(receiver?.expire(now: Self.now) ?? []) }

    private func apply(_ effects: [CollaborationEffect]) {
        for effect in effects { talk.receive(effect, expire: { [weak self] in self?.expire() }) }
    }

    func stop() {
        if let stream { controlSend(.stopped, stream) }
        stream = nil
        streamStopped = false
        send = nil
        receiver = nil
        timedOut = nil
        watchdog?.cancel()
        watchdog = nil
        talk.disconnect()
        snapshot = nil
        image = nil
        marks = []
        frozen = false
        voiceOffered = false
        mayTalk = false
        voiceConsent = true
        sequence = 0
        lastMark = nil
    }
}

struct FieldCameraViewerPane: View {
    @ObservedObject var camera: FieldCameraViewer

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(camera.frozen ? "冻结画面 · 二维标注" : "现场摄像头")
                .font(.headline)
            if let image = camera.image {
                GeometryReader { geometry in
                    let available = geometry.size
                    let scale = min(available.width / CGFloat(image.width), available.height / CGFloat(image.height))
                    let size = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .frame(width: size.width, height: size.height)
                        .overlay {
                            Canvas { context, size in
                                for point in camera.marks {
                                    let mark = CGPoint(x: size.width * CGFloat(point.x) / 10_000,
                                                       y: size.height * CGFloat(point.y) / 10_000)
                                    let shape = Path(ellipseIn: CGRect(x: mark.x - 6, y: mark.y - 6, width: 12, height: 12))
                                    context.fill(shape, with: .color(.yellow))
                                    context.stroke(shape, with: .color(.black), lineWidth: 1)
                                }
                            }
                        }
                        .contentShape(Rectangle())
                        .onTapGesture(coordinateSpace: .local) { camera.annotate(at: $0, size: size) }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .background(.black)
                .frame(minWidth: 470, minHeight: 320)
            } else {
                Text(camera.streamStopped ? "现场摄像头共享已停止" : "等待现场画面")
            }
            if camera.frozen && camera.image != nil {
                HStack {
                    Text("点击冻结画面添加标记")
                    Spacer()
                    Button("清除标记") { camera.clearMarks() }.disabled(camera.marks.isEmpty)
                }
            }
            if camera.voiceOffered {
                Toggle("参与双向语音", isOn: $camera.voiceConsent)
                if camera.mayTalk { FieldCameraMacTalk(talk: camera.talk) }
            }
        }
    }
}

private struct FieldCameraMacTalk: View {
    @ObservedObject var talk: MacPushToTalk
    @GestureState private var pressing = false

    var body: some View {
        HStack {
            Picker("麦克风", selection: $talk.deviceID) {
                Text("选择麦克风").tag(String?.none)
                ForEach(talk.devices, id: \.uniqueID) { Text($0.localizedName).tag(Optional($0.uniqueID)) }
            }
            Text(talk.transmitting ? "正在说话" : "按住说话")
                .padding(6)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).updating($pressing) { _, pressed, _ in
                    pressed = true
                })
                .onChange(of: pressing) { _, pressed in
                    if pressed { talk.hold() }
                    else { talk.release() }
                }
                .onDisappear { talk.release() }
            if let error = talk.error { Text(error).font(.caption) }
        }
    }
}
