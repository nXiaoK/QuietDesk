import AVFoundation
import CoreImage
import QuietDeskCore
import SwiftUI

@MainActor
final class MobileFieldCamera: ObservableObject {
    @Published private(set) var preview: CGImage?
    @Published private(set) var frozen = false
    @Published private(set) var marks: [CollaborationPoint] = []
    @Published private(set) var voiceEnabled = false
    let talk = MobilePushToTalk()

    nonisolated static func lenses() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .builtInUltraWideCamera, .builtInTelephotoCamera],
            mediaType: .video, position: .back
        ).devices
    }

    private var host: TemporaryAssistanceHost?
    private var receiver: CollaborationReceiver?
    private var cameraID: UUID?
    private var captureID: UUID?
    private var ready = false
    private var latest: (Data, CGImage)?
    private var capture: FieldCameraCapture?
    private var selection: (lens: String, rotation: CGFloat)?
    private var watchdog: Task<Void, Never>?
    private var lastSample = ContinuousClock.now
    private var failed: ((String) -> Void)?

    func connect(_ host: TemporaryAssistanceHost, lens: String, rotation: CGFloat,
                 failed: @escaping (String) -> Void) {
        self.host = host
        self.failed = failed
        receiver = .init(access: host.collaborationAccess)
        talk.connect(revision: { [weak self] in
            guard let snapshot = self?.host?.snapshot, snapshot.permissions.contains(.talkToViewer) else { return nil }
            return snapshot.revision
        }, send: { [weak self] message, completion in
            guard let self, let host = self.host else { completion?(false); return }
            host.sendCameraMessage(message, completion: completion)
        }, onAudioLoss: { [weak self] in self?.talk.receive(.stopTalk, expire: {}) })
        switchLens(lens, rotation: rotation)
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                guard let self else { return }
                if self.host?.snapshot.permissions.contains(.view) != true ||
                    AVCaptureDevice.authorizationStatus(for: .video) != .authorized ||
                    self.lastSample.duration(to: .now) > .seconds(4) {
                    self.failed?("相机权限已撤回或画面中断，共享已停止")
                    return
                }
            }
        }
    }

    func switchLens(_ lens: String, rotation: CGFloat) {
        guard host != nil else { return }
        guard selection?.lens != lens || selection?.rotation != rotation else { return }
        selection = (lens, rotation)
        capture?.stop()
        capture = nil
        latest = nil
        preview = nil
        let captureID = UUID()
        self.captureID = captureID
        lastSample = .now
        resetStream(frozen: false)
        do {
            capture = try FieldCameraCapture(lens: lens, rotation: rotation, deliver: { [weak self] jpeg, image in
                guard let self, self.captureID == captureID else { return }
                self.lastSample = .now
                if !self.frozen { self.latest = (jpeg, image) }
                self.publish()
            }, failed: { [weak self] in
                guard let self, self.captureID == captureID else { return }
                self.failed?("后置摄像头不可用，共享已停止")
            })
        } catch {
            failed?("后置摄像头不可用，共享已停止")
        }
    }

    func toggleFreeze() {
        guard preview != nil, latest != nil else { return }
        // Freeze the frame shown locally, including when the viewer has yet to acknowledge it.
        if !frozen, let displayed { latest = displayed }
        if frozen { latest = nil }
        resetStream(frozen: !frozen)
    }

    func toggleVoice() {
        voiceEnabled.toggle()
        updatePermissions()
    }

    private var displayed: (Data, CGImage)?

    private func resetStream(frozen: Bool) {
        if let cameraID { send(.stopped, cameraID) }
        let id = UUID()
        cameraID = id
        ready = false
        self.frozen = frozen
        preview = nil
        displayed = nil
        marks = []
        updatePermissions()
        send(.started, id)
    }

    private func updatePermissions() {
        guard let host else { return }
        talk.release()
        talk.receive(.stopTalk, expire: {})
        do { try host.configureCamera(frozen: frozen, voice: voiceEnabled) }
        catch { failed?(error.localizedDescription); return }
        apply(receiver?.configure(snapshot: host.snapshot, local: CameraAssistance.permissions,
                                  canvas: frozen ? 1 : 0) ?? [])
    }

    func receive(_ message: Message) throws {
        if message.kind == .cameraControl {
            let control = try SessionCameraControl.decode(message)
            guard control.id == cameraID else { return }
            switch control.action {
            case .ready: ready = true
            case .stopped, .failed: failed?("技术员已停止查看，共享已结束")
            default: break
            }
            return
        }
        expire()
        if message.kind == .annotationUpdate, (preview == nil || message.payload.count > 4096) { return }
        apply(try receiver?.receive(message, now: Self.now) ?? [])
    }

    private func publish() {
        guard ready, let cameraID, let latest, AVCaptureDevice.authorizationStatus(for: .video) == .authorized,
              let host else { return }
        ready = false
        displayed = latest
        preview = latest.1
        host.sendCameraMessage(SessionCameraFrame.message(latest.0, id: cameraID)) { [weak self] sent in
            guard !sent else { return }
            DispatchQueue.main.async {
                guard let self, self.cameraID == cameraID else { return }
                self.ready = true
            }
        }
    }

    private func send(_ action: SessionCameraControl.Action, _ id: UUID) {
        if let message = try? SessionCameraControl(action, id).message() { host?.sendCameraMessage(message) }
    }

    private static var now: UInt64 { UInt64(SessionClock.uptime * 1000) }

    private func expire() { apply(receiver?.expire(now: Self.now) ?? []) }

    private func apply(_ effects: [CollaborationEffect]) {
        for effect in effects {
            switch effect {
            case .draw(let points): marks += points
            case .clear: marks = []
            default: talk.receive(effect, expire: { [weak self] in self?.expire() })
            }
        }
    }

    func stop() {
        if let cameraID { send(.stopped, cameraID) }
        cameraID = nil
        captureID = nil
        selection = nil
        capture?.stop()
        capture = nil
        watchdog?.cancel()
        watchdog = nil
        host = nil
        receiver = nil
        talk.disconnect()
        latest = nil
        displayed = nil
        preview = nil
        ready = false
        frozen = false
        voiceEnabled = false
        marks = []
    }
}

private final class FieldCameraCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private static let queue = DispatchQueue(label: "quietdesk.field-camera")
    private let session = AVCaptureSession()
    private let context = CIContext()
    private let lock = NSLock()
    private var stopped = false
    private var lastFrame = ContinuousClock.now
    private var observers: [NSObjectProtocol] = []
    private let deliver: (Data, CGImage) -> Void

    init(lens: String, rotation: CGFloat, deliver: @escaping (Data, CGImage) -> Void,
         failed: @escaping () -> Void) throws {
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized,
              let device = MobileFieldCamera.lenses().first(where: { $0.uniqueID == lens }) else { throw DeskError.invalid("相机权限未开启") }
        self.deliver = deliver
        super.init()
        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: Self.queue)
        let center = NotificationCenter.default
        observers = [AVCaptureSession.runtimeErrorNotification, AVCaptureSession.wasInterruptedNotification].map {
            center.addObserver(forName: $0, object: session, queue: .main) { _ in failed() }
        }
        Self.queue.async {
            guard !self.lock.withLock({ self.stopped }) else { return }
            guard let input = try? AVCaptureDeviceInput(device: device),
                  self.session.canAddInput(input), self.session.canAddOutput(output) else {
                DispatchQueue.main.async { failed() }
                return
            }
            self.session.beginConfiguration()
            self.session.automaticallyConfiguresApplicationAudioSession = false
            if self.session.canSetSessionPreset(.vga640x480) { self.session.sessionPreset = .vga640x480 }
            self.session.addInput(input)
            self.session.addOutput(output)
            if let connection = output.connection(with: .video), connection.isVideoRotationAngleSupported(rotation) {
                connection.videoRotationAngle = rotation
            }
            self.session.commitConfiguration()
            if !self.lock.withLock({ self.stopped }) { self.session.startRunning() }
        }
    }

    func stop() {
        lock.withLock { stopped = true }
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        Self.queue.async { self.session.stopRunning() }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard !lock.withLock({ stopped }), lastFrame.duration(to: .now) >= .milliseconds(200),
              let buffer = sample.imageBuffer else { return }
        lastFrame = .now
        guard let jpeg = SessionCameraFrame.encode(CIImage(cvPixelBuffer: buffer), using: context),
              let provider = CGDataProvider(data: jpeg as CFData),
              let preview = CGImage(jpegDataProviderSource: provider,
                                    decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return }
        DispatchQueue.main.async { self.deliver(jpeg, preview) }
    }

}
