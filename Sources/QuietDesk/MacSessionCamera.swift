import AppKit
@preconcurrency import AVFoundation
import CoreImage
import QuietDeskCore
import SwiftUI

@MainActor
protocol SessionCameraSource: AnyObject {
    func start(device: String, frame: @escaping (Data) -> Void, failed: @escaping () -> Void) throws
    func stop()
}

@MainActor
final class MacSessionCamera: ObservableObject {
    static let maximumJPEGBytes = SessionCameraFrame.maximumJPEGBytes

    @Published private(set) var status: String?
    @Published private(set) var image: NSImage?
    @Published private(set) var active = false
    private let source: SessionCameraSource?
    private let locked: () -> Bool
    private weak var extensions: AppleSessionExtensions?
    private var allowed: () -> Bool = { false }
    private var send: (Message) -> Void = { _ in }
    private var id: UUID?
    private var ready = false
    private var lastFrame = ContinuousClock.now
    private var watchdog: Task<Void, Never>?
    private var panel: HostDrawerCard?
    private var picker: HostDrawerCard?
    private var pickerID: UUID?
    var selecting: Bool { pickerID != nil }
    var selectionChanged: (() -> Void)?

    func chooseDevice(sessionName: String, localApproval: @escaping (TimeInterval) -> Bool) {
        guard available, !locked(), pickerID == nil else { return }
        let selection = UUID()
        pickerID = selection
        selectionChanged?()
        let picker = HostDrawerCard()
        self.picker = picker
        let requestedAt = SessionClock.uptime
        picker.show(QuietDeskText.text("选择摄像头") + " · " + sessionName, tab: .devices, required: true, activate: true, close: { [weak self] in self?.dismissPicker() }) {
            MacCameraDevicePicker(devices: AVSessionCameraSource.devices().map { ($0.uniqueID, $0.localizedName) },
                                  sessionName: sessionName) { [weak self] device in
                guard let self, self.pickerID == selection, localApproval(requestedAt) else { return }
                self.picker?.dismiss()
                self.picker = nil
                if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
                    Task { [weak self] in
                        let approved = await AVCaptureDevice.requestAccess(for: .video)
                        self?.applySelection(selection, device: device, sessionName: sessionName, approved: approved)
                    }
                } else {
                    self.applySelection(selection, device: device, sessionName: sessionName,
                                        approved: AVCaptureDevice.authorizationStatus(for: .video) == .authorized)
                }
            }
        }
    }

    private func applySelection(_ selection: UUID, device: String, sessionName: String, approved: Bool) {
        guard pickerID == selection else { return }
        dismissPicker()
        guard available, !locked() else { return }
        guard approved else { status = "未获得系统摄像头权限"; return }
        start(device: device, sessionName: sessionName)
    }

    private func dismissPicker() {
        guard pickerID != nil else { return }
        pickerID = nil
        picker?.dismiss()
        picker = nil
        selectionChanged?()
    }


    init(source: SessionCameraSource? = nil, locked: @escaping () -> Bool = { !ScreenLockState.isUnlockedOnConsole }) {
        self.source = source
        self.locked = locked
    }

    func accessChanged() {
        if !available { stop() }
    }

    var available: Bool {
        extensions?.capabilities?.negotiated.isSuperset(of: [.localCamera, .sessionPermissions]) == true && allowed()
    }

    func register(in extensions: AppleSessionExtensions, allowed: @escaping () -> Bool, send: @escaping (Message) -> Void) {
        self.extensions = extensions
        self.allowed = allowed
        self.send = send
        extensions.register(.cameraControl, requiring: .localCamera, consent: { .init(hostAllows: true, viewerAllows: true) },
                            onEnd: { [weak self] in self?.stop(notify: false) }) { [weak self] in try self?.receive($0) }
        if source == nil {
            extensions.register(.cameraJPEG, requiring: .localCamera, consent: { [weak self] in
                .init(hostAllows: self?.available == true, viewerAllows: true)
            }) { [weak self] in self?.receiveJPEG($0.payload) }
        }
    }

    func start(device: String, sessionName: String, showIndicator: Bool = true) {
        guard available, let source else { return }
        stop(notify: true)
        let lease = UUID()
        id = lease
        active = true
        status = "正在开启摄像头"
        if showIndicator {
            let panel = HostDrawerCard()
            self.panel = panel
            panel.show(QuietDeskText.text("正在使用摄像头") + " · " + sessionName, tab: .devices, required: false, close: { [weak self] in self?.stop() }) {
                MacCameraHostIndicator(camera: self, sessionName: sessionName)
            }
        }
        sendControl(.started, lease)
        monitor(lease)
        do {
            try source.start(device: device, frame: { [weak self] jpeg in
                self?.publish(jpeg, lease: lease)
            }, failed: { [weak self] in
                guard let self, self.id == lease else { return }
                self.stop(failed: true)
            })
        } catch {
            stop(failed: true)
        }
    }

    func stop(notify: Bool = true, failed: Bool = false) {
        dismissPicker()
        guard let id else { return }
        self.id = nil
        active = false
        ready = false
        image = nil
        watchdog?.cancel()
        watchdog = nil
        source?.stop()
        panel?.dismiss()
        panel = nil
        status = failed ? "摄像头不可用、权限已撤回或画面超时" : "摄像头共享已停止"
        if notify { sendControl(failed ? .failed : .stopped, id) }
    }

    private func sendControl(_ action: SessionCameraControl.Action, _ id: UUID) {
        if let message = try? SessionCameraControl(action, id).message() { send(message) }
    }

    private func receive(_ message: Message) throws {
        guard message.payload.count <= 256 else { return }
        let control = try SessionCameraControl.decode(message)
        switch control.action {
        case .started where source == nil && available:
            stop(notify: false)
            id = control.id
            active = true
            status = "等待远端摄像头画面"
            sendControl(.ready, control.id)
            monitor(control.id)
        case .ready where source != nil && id == control.id:
            ready = true
        case .stopped where id == control.id:
            stop(notify: false)
        case .failed where id == control.id:
            stop(notify: false, failed: true)
        default:
            break
        }
    }

    private func monitor(_ lease: UUID) {
        lastFrame = .now
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                guard let self, self.id == lease else { return }
                if !self.available || (self.source != nil && self.locked()) {
                    self.stop()
                    return
                }
                if self.lastFrame.duration(to: .now) > .seconds(4) {
                    self.stop(failed: true)
                    return
                }
            }
        }
    }

    private func publish(_ jpeg: Data, lease: UUID) {
        guard id == lease, available, ready, !locked(),
              !jpeg.isEmpty, jpeg.count <= Self.maximumJPEGBytes else { return }
        ready = false
        lastFrame = .now
        if status != "正在共享摄像头" { status = "正在共享摄像头" }
        send(SessionCameraFrame.message(jpeg, id: lease))
    }

    private func receiveJPEG(_ payload: Data) {
        guard let id, let frame = SessionCameraFrame.image(payload, id: id) else { return }
        image = NSImage(cgImage: frame, size: .zero)
        if status != "远端摄像头" { status = "远端摄像头" }
        lastFrame = .now
        sendControl(.ready, id)
    }
}

private final class CameraFrameOutput: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let context = CIContext()
    var lastFrame = ContinuousClock.now
    let deliver: (Data) -> Void

    init(deliver: @escaping (Data) -> Void) { self.deliver = deliver }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard lastFrame.duration(to: .now) >= .milliseconds(200),
              let buffer = sample.imageBuffer else { return }
        lastFrame = .now
        let image = CIImage(cvPixelBuffer: buffer)
        let scale = min(1, 640 / max(image.extent.width, image.extent.height))
        let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let jpeg = context.jpegRepresentation(of: scaled, colorSpace: CGColorSpaceCreateDeviceRGB(), options: [:]) else { return }
        deliver(jpeg)
    }
}

@MainActor
final class AVSessionCameraSource: SessionCameraSource {
    private let captureQueue = DispatchQueue(label: "quietdesk.session-camera.capture")
    private let frameQueue = DispatchQueue(label: "quietdesk.session-camera.frames")
    private var stopCapture: (() -> Void)?

    static func devices() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
                                         mediaType: .video, position: .unspecified).devices
    }

    func start(device: String, frame: @escaping (Data) -> Void, failed: @escaping () -> Void) throws {
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized,
              let camera = Self.devices().first(where: { $0.uniqueID == device }) else {
            throw DeskError.invalid("没有可用摄像头权限")
        }
        let session = AVCaptureSession()
        let output = AVCaptureVideoDataOutput()
        let delegate = CameraFrameOutput { jpeg in
            DispatchQueue.main.async {
                guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { failed(); return }
                frame(jpeg)
            }
        }
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(delegate, queue: frameQueue)
        let center = NotificationCenter.default
        let observations = [AVCaptureSession.runtimeErrorNotification, AVCaptureSession.wasInterruptedNotification,
                            AVCaptureSession.didStopRunningNotification].map { name in
            center.addObserver(forName: name, object: session, queue: .main) { _ in failed() }
        }
        let disconnected = center.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification,
                                              object: camera, queue: .main) { _ in failed() }
        let pending = CameraStartPermit()
        stopCapture = { [captureQueue] in
            pending.revoke()
            (observations + [disconnected]).forEach(center.removeObserver)
            captureQueue.async {
                session.stopRunning()
                withExtendedLifetime(delegate) {}
            }
        }
        captureQueue.async {
            guard pending.valid else { return }
            do {
                let input = try AVCaptureDeviceInput(device: camera)
                guard session.canAddInput(input), session.canAddOutput(output) else {
                    DispatchQueue.main.async { failed() }
                    return
                }
                session.beginConfiguration()
                if session.canSetSessionPreset(.vga640x480) { session.sessionPreset = .vga640x480 }
                session.addInput(input)
                session.addOutput(output)
                session.commitConfiguration()
                guard pending.valid else { return }
                session.startRunning()
                if !session.isRunning { DispatchQueue.main.async { failed() } }
            } catch {
                DispatchQueue.main.async { failed() }
            }
        }
    }

    func stop() {
        stopCapture?()
        stopCapture = nil
    }
}

private final class CameraStartPermit: @unchecked Sendable {
    private let lock = NSLock()
    private var enabled = true
    var valid: Bool { lock.withLock { enabled } }
    func revoke() { lock.withLock { enabled = false } }
}
