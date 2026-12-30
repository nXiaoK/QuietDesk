#if os(iOS)
import AVFoundation
import ImageIO
import PhotosUI
import QuietDeskCore
import SwiftUI
import UIKit
import Vision

enum MobileScannedCode {
    case invitation(ConnectionInvitation)
    case enrollment(MobileEnrollmentLink)

    static func parse(_ text: String, accountOnly: Bool = false) -> Self? {
        if MobileEnrollmentLink.recognizes(text) {
            return MobileEnrollmentLink(text).map(Self.enrollment)
        }
        guard !accountOnly else { return nil }
        return ConnectionInvitation(text: text).map(Self.invitation)
    }
}

enum MobilePhotoCodes {
    /// Bound image memory and honor EXIF orientation. Some Vision models miss high density monochrome
    /// codes or cannot initialize on this device, so retry locally using the earlier CPU detector.
    static func decode(_ data: Data) throws -> [String]? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 4096
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        func scan(_ fallback: Bool) throws -> [String] {
            try Task.checkCancellation()
            let request = VNDetectBarcodesRequest()
            if fallback {
                request.revision = VNDetectBarcodesRequestRevision2
                if let cpu = try request.supportedComputeStageDevices[.main]?.first(where: { device in
                    if case .cpu = device { return true }
                    return false
                }) { request.setComputeDevice(cpu, for: .main) }
            }
            request.symbologies = [.qr]
            try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
            return request.results?.compactMap(\.payloadStringValue) ?? []
        }
        if let codes = try? scan(false), !codes.isEmpty { return codes }
        return try scan(true)
    }
}

struct MobileQRScannerSheet: View {
    private let accountOnly: Bool
    private let relayOnly: Bool
    private let accept: (String) -> Bool
    let onManualEntry: () -> Void

    init(accountOnly: Bool = false, onDetected: @escaping (MobileScannedCode) -> Void,
         onManualEntry: @escaping () -> Void) {
        self.accountOnly = accountOnly
        self.relayOnly = false
        self.onManualEntry = onManualEntry
        self.accept = { text in
            guard let result = MobileScannedCode.parse(text, accountOnly: accountOnly) else { return false }
            onDetected(result)
            return true
        }
    }

    init(onRelay: @escaping (MobileRelayCode) -> Void, onManualEntry: @escaping () -> Void) {
        self.accountOnly = false
        self.relayOnly = true
        self.onManualEntry = onManualEntry
        self.accept = { text in
            guard let result = MobileRelayCode(text) else { return false }
            onRelay(result)
            return true
        }
    }
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var cameraMessage: String?
    @State private var selectedPhoto: PhotosPickerItem?
    @State private var photoError: String?
    @State private var delivered = false
    @State private var presented = false

    private struct PhotoScan: Equatable {
        let item: PhotosPickerItem?
        let active: Bool
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if relayOnly {
                        Label(QuietDeskText.text("扫码导入中继"), systemImage: "qrcode.viewfinder")
                            .font(.title.bold())
                        Text(QuietDeskText.text("扫描另一台设备在“高级中继”中生成的离线节点二维码，或从相册选择图片。"))
                            .font(.footnote).foregroundStyle(MobilePalette.muted)
                    } else {
                        MobilePageTitle(title: accountOnly ? "扫码登录" : "对准连接二维码")
                        Text(accountOnly ? "在已登录设备或网页中打开 QuietDesk 登录二维码。"
                             : "在远端设备的 QuietDesk 共享页面打开连接二维码。")
                            .font(.footnote)
                            .foregroundStyle(MobilePalette.muted)
                    }

                    ZStack {
                        CameraQRPreview(
                            active: presented && scenePhase == .active,
                            onCode: deliver,
                            onStatusMessage: { cameraMessage = $0 }
                        )
                        if let cameraMessage {
                            VStack(spacing: 9) {
                                Image(systemName: "camera")
                                    .font(.title)
                                    .foregroundStyle(MobilePalette.brand)
                                    .accessibilityHidden(true)
                                Text(cameraMessage)
                                    .font(.subheadline)
                                    .foregroundStyle(.white)
                                    .multilineTextAlignment(.center)
                            }
                            .padding(20)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(MobilePalette.qrScannerBackground)
                        } else {
                            RoundedRectangle(cornerRadius: 17)
                                .strokeBorder(.white.opacity(0.8), lineWidth: 2)
                                .padding(45)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
                    .aspectRatio(1, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 22))
                    .overlay { RoundedRectangle(cornerRadius: 22).strokeBorder(MobilePalette.line).allowsHitTesting(false) }

                    if cameraMessage != nil, AVCaptureDevice.authorizationStatus(for: .video) == .denied {
                        Button {
                            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                        } label: {
                            Label("打开相机权限设置", systemImage: "gearshape")
                        }
                        .buttonStyle(MobileActionStyle(prominent: true))
                    }

                    PhotosPicker(selection: $selectedPhoto, matching: .images) {
                        Label(QuietDeskText.text("从相册选择二维码"), systemImage: "photo.on.rectangle")
                    }
                    .buttonStyle(MobileActionStyle())
                    .task(id: PhotoScan(item: selectedPhoto, active: presented && scenePhase == .active)) {
                        guard presented, scenePhase == .active, let selectedPhoto else { return }
                        await scanPhotoItem(selectedPhoto)
                    }

                    Button(QuietDeskText.text("改用手动输入")) {
                        presented = false
                        onManualEntry()
                    }
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)

                    if let photoError {
                        Text(photoError)
                            .font(.footnote)
                            .foregroundStyle(MobilePalette.danger)
                    }
                }
                .frame(maxWidth: 430)
                .padding(20)
                .frame(maxWidth: .infinity)
            }
            .background(MobilePalette.page.ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        presented = false
                        dismiss()
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear { presented = true }
        .onDisappear { presented = false }
    }

    @discardableResult
    private func deliver(_ text: String) -> Bool {
        guard presented, scenePhase == .active, !delivered, accept(text) else { return false }
        delivered = true
        return true
    }

    @MainActor
    private func scanPhotoItem(_ item: PhotosPickerItem) async {
        func isCurrent() -> Bool {
            !Task.isCancelled && presented && scenePhase == .active && !delivered && selectedPhoto == item
        }
        photoError = nil
        guard let data = try? await item.loadTransferable(type: Data.self) else {
            if isCurrent() { photoError = "无法读取所选图片" }
            return
        }
        guard isCurrent() else { return }
        let worker = Task.detached(priority: .userInitiated) { () throws -> [String]? in
            try Task.checkCancellation()
            return try MobilePhotoCodes.decode(data)
        }
        do {
            let codes = try await withTaskCancellationHandler {
                try await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard isCurrent() else { return }
            guard let codes else {
                photoError = "无法读取所选图片"
                return
            }
            for raw in codes where deliver(raw) { return }
            if relayOnly {
                photoError = QuietDeskText.text("无法识别离线中继二维码。")
                return
            }
            photoError = accountOnly ? "未在图片中识别到有效的 QuietDesk 登录二维码"
                                     : "未在图片中识别到有效的 QuietDesk 二维码"
        } catch {
            if isCurrent() { photoError = "离线识别失败：\(error.localizedDescription)" }
        }
    }
}

struct CameraQRPreview: UIViewControllerRepresentable {
    let active: Bool
    let onCode: (String) -> Bool
    let onStatusMessage: (String?) -> Void
    var permissionMessage = "相机权限未开启，可在系统设置中授权或从相册导入。"

    func makeUIViewController(context: Context) -> ScannerViewController {
        let controller = ScannerViewController()
        controller.onCode = onCode
        controller.onStatusMessage = onStatusMessage
        controller.permissionMessage = permissionMessage
        return controller
    }

    func updateUIViewController(_ controller: ScannerViewController, context: Context) {
        controller.onCode = onCode
        controller.setSceneActive(active)
    }
}

final class ScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onCode: ((String) -> Bool)?
    var onStatusMessage: ((String?) -> Void)?
    var permissionMessage = ""

    private let session = AVCaptureSession()
    private let captureQueue = DispatchQueue(label: "quietdesk.mobile.qr-capture")
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var delivered = false
    private var sceneActive = true
    private var presented = false
    private var requestingPermission = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        presented = true
        checkPermissionAndConfigure()
    }

    func setSceneActive(_ active: Bool) {
        guard active != sceneActive else { return }
        sceneActive = active
        if active && presented {
            DispatchQueue.main.async { [weak self] in self?.checkPermissionAndConfigure() }
        } else if !active {
            let capture = session
            captureQueue.async { if capture.isRunning { capture.stopRunning() } }
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        presented = false
        let capture = session
        captureQueue.async {
            if capture.isRunning { capture.stopRunning() }
        }
    }

    private func checkPermissionAndConfigure() {
        guard sceneActive && presented && !delivered else { return }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            if previewLayer == nil {
                configureSession()
            } else {
                onStatusMessage?(nil)
                startCapture()
            }
        case .notDetermined:
            guard !requestingPermission else { return }
            requestingPermission = true
            AVCaptureDevice.requestAccess(for: .video) { [weak self] _ in
                DispatchQueue.main.async {
                    self?.requestingPermission = false
                    self?.checkPermissionAndConfigure()
                }
            }
        default:
            onStatusMessage?(permissionMessage)
        }
    }

    private func configureSession() {
        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            onStatusMessage?("当前设备没有可用的摄像头")
            return
        }
        session.addInput(input)

        let output = AVCaptureMetadataOutput()
        guard session.canAddOutput(output) else {
            onStatusMessage?("无法初始化离线二维码扫描器")
            return
        }
        session.addOutput(output)
        output.setMetadataObjectsDelegate(self, queue: .main)
        if output.availableMetadataObjectTypes.contains(.qr) {
            output.metadataObjectTypes = [.qr]
        }

        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        layer.frame = view.bounds
        view.layer.addSublayer(layer)
        previewLayer = layer
        onStatusMessage?(nil)
        startCapture()
    }

    private func startCapture() {
        let capture = session
        captureQueue.async {
            if !capture.isRunning { capture.startRunning() }
        }
    }

    func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        guard sceneActive && presented && !delivered else { return }
        for obj in metadataObjects {
            guard let readable = obj as? AVMetadataMachineReadableCodeObject,
                  readable.type == .qr,
                  let text = readable.stringValue,
                  onCode?(text) == true else { continue }
            delivered = true
            let capture = session
            captureQueue.async { if capture.isRunning { capture.stopRunning() } }
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            return
        }
    }
}
#endif
