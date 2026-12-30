import AVFoundation
import Combine
import CryptoKit
import QuietDeskCore
import ReplayKit
import SwiftUI

struct MobileBroadcastShare: View {
    @StateObject private var share: MobileBroadcastApproval
    @Environment(\.dismiss) private var dismiss
    @State private var code = ""
    @State private var scan = false
    @State private var lens = ""
    @State private var rotation: CGFloat = 90
    @Environment(\.scenePhase) private var scenePhase
    private let fieldCamera: Bool

    init(account: MobileAccountManager, fieldCamera: Bool = false) {
        self.fieldCamera = fieldCamera
        _share = StateObject(wrappedValue: MobileBroadcastApproval(account: account, fieldCamera: fieldCamera))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(QuietDeskText.text(share.status)).accessibilityIdentifier("broadcastShareStatus")
                    if let code = share.invitationCode {
                        Text(code).font(.title3.monospaced()).textSelection(.enabled)
                        Text(QuietDeskText.text("把协助码发给你信任的技术员。"))
                    }
                }
                if !share.running && share.available {
                    Section {
                        TextField(QuietDeskText.text("技术员提供的协助码"), text: $code)
                            .textInputAutocapitalization(.characters)
                            .autocorrectionDisabled()
                        Button(QuietDeskText.text("领取邀请")) {
                            share.start(code: code.trimmingCharacters(in: .whitespacesAndNewlines))
                            code = ""
                        }
                        .disabled(code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        if fieldCamera {
                            Button("扫描技术员的协助二维码") { scan = true }
                        }
                        Button(QuietDeskText.text("生成协助码")) { share.start(code: nil) }
                    }
                }
                if let technician = share.technician {
                    Section {
                        Text(QuietDeskText.format("技术员：%@", technician))
                        if fieldCamera {
                            Picker("后置镜头", selection: $lens) {
                                ForEach(MobileFieldCamera.lenses(), id: \.uniqueID) { device in
                                    Text(device.localizedName).tag(device.uniqueID)
                                }
                            }
                            .disabled(share.askingCameraPermission)
                            Button("同意并共享后置摄像头") { share.approveCamera(lens: lens, rotation: rotation) }
                                .disabled(lens.isEmpty || share.askingCameraPermission)
                        } else {
                            Button(QuietDeskText.text("同意仅观看")) { share.decide("view") }
                        }
                        Button(QuietDeskText.text("拒绝"), role: .destructive) { share.decide("deny") }
                    }
                }
                if fieldCamera && share.sharingCamera {
                    Section {
                        Picker("后置镜头", selection: $lens) {
                            ForEach(MobileFieldCamera.lenses(), id: \.uniqueID) { device in
                                Text(device.localizedName).tag(device.uniqueID)
                            }
                        }
                        FieldCameraPreview(camera: share.camera) {
                            share.camera.toggleFreeze()
                            if !share.camera.frozen { share.updateLens(lens, rotation: rotation) }
                        }
                    }
                }
                if share.armed, let extensionID = share.extensionID {
                    Section {
                        if share.showPicker {
                            HStack {
                                Text(QuietDeskText.text("打开系统广播面板")).accessibilityHidden(true)
                                Spacer()
                                BroadcastPicker(extensionID: extensionID).frame(width: 44, height: 44)
                            }
                        }
                        Text(QuietDeskText.text("系统广播会共享切换后的屏幕。可在控制中心或系统录屏指示处随时停止。系统会遮挡受保护的内容。"))
                            .font(.footnote)
                    }
                }
                if share.running && !fieldCamera {
                    Button(QuietDeskText.text("结束共享"), role: .destructive) { share.finish(QuietDeskText.text("已结束共享"), reason: .local) }
                }
            }
            .navigationTitle(fieldCamera ? (share.sharingCamera ? "正在共享后置摄像头" : "现场摄像协助")
                                         : QuietDeskText.text("共享此设备屏幕"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if fieldCamera && share.running {
                        Button("结束共享", role: .destructive) { share.finish("已结束摄像协助", reason: .local) }
                    } else {
                        Button(QuietDeskText.text("关闭")) { share.finish(QuietDeskText.text("已关闭共享"), reason: .local); dismiss() }
                    }
                }
            }
        }
        .onDisappear {
            share.finish("已关闭共享", reason: .local)
            if fieldCamera { UIDevice.current.endGeneratingDeviceOrientationNotifications() }
        }
        .onAppear {
            if fieldCamera {
                UIDevice.current.beginGeneratingDeviceOrientationNotifications()
                let lenses = MobileFieldCamera.lenses()
                lens = (lenses.first { $0.deviceType == .builtInWideAngleCamera } ?? lenses.first)?.uniqueID ?? ""
                updateRotation()
            }
        }
        .onChange(of: lens) { _, value in share.updateLens(value, rotation: rotation) }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .background else { return }
            if fieldCamera {
                share.finish("应用进入后台，摄像协助已结束", reason: .local)
            } else if !share.armed {
                share.finish("应用进入后台，屏幕共享邀请已结束", reason: .local)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
            if fieldCamera { updateRotation() }
        }
        .sheet(isPresented: $scan) {
            FieldAssistScanner { value in
                scan = false
                share.start(code: value)
            }
        }
    }

    private func updateRotation() {
        let angle: CGFloat
        switch UIDevice.current.orientation {
        case .portrait: angle = 90
        case .portraitUpsideDown: angle = 270
        case .landscapeLeft: angle = 0
        case .landscapeRight: angle = 180
        default: return
        }
        guard rotation != angle else { return }
        rotation = angle
        if !share.camera.frozen { share.updateLens(lens, rotation: angle) }

    }
}

private struct BroadcastPicker: UIViewRepresentable {
    let extensionID: String

    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let picker = RPSystemBroadcastPickerView()
        picker.preferredExtension = extensionID
        picker.showsMicrophoneButton = false
        picker.accessibilityLabel = QuietDeskText.text("打开系统广播面板")
        return picker
    }

    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {}
}

@MainActor
private final class MobileBroadcastApproval: ObservableObject {
    @Published private(set) var status = "临时共享屏幕供技术员观看。"
    @Published private(set) var running = false
    @Published private(set) var technician: String?
    @Published private(set) var invitationCode: String?
    @Published private(set) var showPicker = false
    @Published private(set) var askingCameraPermission = false
    @Published private(set) var sharingCamera = false
    let camera = MobileFieldCamera()
    private let fieldCamera: Bool
    private var cameraHost: TemporaryAssistanceHost?
    private var cameraSelection: (lens: String, rotation: CGFloat)?
    private var permissionRequest: UUID?
    private var membership: MobileAccountMembership?
    private var observation: AnyCancellable?

    let extensionID = Bundle.main.builtInPlugInsURL
        .flatMap { Bundle(url: $0.appending(path: "QuietDeskBroadcast.appex")) }?.bundleIdentifier
    private let mailbox = BroadcastMailbox()
    private let account: MobileAccountManager
    private var report: ConnectionReportRecorder?
    private var worker: Task<Void, Never>?
    private var invite: String?
    @Published private var grantID: UUID?
    private var decision: String?
    private var service: BroadcastGuestService?

    var armed: Bool { grantID != nil }

    var available: Bool {
        if fieldCamera { return !MobileFieldCamera.lenses().isEmpty }
        #if targetEnvironment(simulator)
        return false
        #else
        return extensionID != nil && mailbox != nil
        #endif
    }

    init(account: MobileAccountManager, fieldCamera: Bool) {
        self.account = account
        self.fieldCamera = fieldCamera
        if fieldCamera {
            status = available ? "扫码或输入协助码，确认技术员后共享后置摄像头。" : "当前设备没有可用的后置摄像头。"
        } else if !available { status = "屏幕共享不可用。请在真机上使用包含广播扩展和共享容器签名的安装包。" }
        observation = account.$snapshot.sink { [weak self] snapshot in
            guard let self, let membership = self.membership, membership != MobileAccountMembership(snapshot) else { return }
            self.finish("账号已更改，本次共享已结束")
        }
    }

    func start(code: String?) {
        guard !running, available else { return }
        guard let owner = MobileAccountMembership(account.snapshot) else { return }
        guard let server = account.snapshot?.server, !server.pinned,
              let origin = BroadcastGuestService.origin(server.url) else {
            status = "共享需要受系统信任的 HTTPS 账号服务器。当前服务器使用了证书指纹或无效的 HTTPS 地址。"
            return
        }
        let token = SymmetricKey(size: .bits256).withUnsafeBytes {
            Data($0).base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
        let service = BroadcastGuestService(origin: origin, token: token)
        self.service = service
        membership = owner
        report = ConnectionReportRecorder(account.snapshot, through: account, role: .host, entry: .assist)
        running = true
        status = "正在联系协助服务…"
        worker = Task {
            do {
                let request: TemporaryAssistance.Request
                if let code { request = .init("claim", code: code) }
                else { request = try await TemporaryAssistance.newInvitation(through: account) }
                try Task.checkCancellation()
                let created = try await service.request(request.action, invite: request.invite, code: request.code)
                guard !Task.isCancelled else {
                    _ = try? await service.request("close", invite: created.invite)
                    return
                }
                invite = created.invite
                invitationCode = created.state == "waiting" ? request.code : nil
                var state = created
                while !Task.isCancelled {
                    switch state.state {
                    case "waiting":
                        status = "等待技术员领取"
                    case "confirmation":
                        invitationCode = nil
                        technician = state.technician
                        if !fieldCamera || !askingCameraPermission { status = "请在现场核对技术员身份" }
                    default:
                        finish(state.endingMessage)
                        return
                    }
                    let selected = decision
                    decision = nil
                    if let selected {
                        let next = try await service.request("decide", invite: created.invite, decision: selected)
                        try Task.checkCancellation()
                        if selected == "view", next.state == "approved" {
                            if fieldCamera {
                                try await connectCamera(service: service, invite: next.invite)
                                return
                            }
                            guard let mailbox else { throw DeskError.invalid("共享容器不可用") }
                            let grant = BroadcastInvitation(id: UUID(), origin: origin, token: token,
                                invite: next.invite, startBefore: .now.addingTimeInterval(45))
                            try mailbox.arm(grant)
                            grantID = grant.id
                            showPicker = true
                            status = "请在系统广播面板中确认开始。"
                            try await monitor(grant, mailbox: mailbox)
                            return
                        }
                        state = next
                        continue
                    }
                    try await Task.sleep(for: .seconds(1))
                    state = try await service.request("status", invite: created.invite)
                    try Task.checkCancellation()
                }
            } catch {
                if !Task.isCancelled { finish(error.localizedDescription, reason: .classify(error)) }
            }
        }
    }

    func decide(_ decision: String) {
        guard technician != nil else { return }
        technician = nil
        self.decision = decision
    }

    func approveCamera(lens: String, rotation: CGFloat) {
        guard technician != nil, permissionRequest == nil else { return }
        let token = UUID()
        permissionRequest = token
        askingCameraPermission = true
        Task {
            let allowed: Bool
            if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
                allowed = await AVCaptureDevice.requestAccess(for: .video)
            } else {
                allowed = AVCaptureDevice.authorizationStatus(for: .video) == .authorized
            }
            guard permissionRequest == token else { return }
            permissionRequest = nil
            askingCameraPermission = false
            guard allowed else { finish("相机权限未开启，共享已停止", reason: .permission); return }
            cameraSelection = (lens, rotation)
            decide("view")
        }
    }

    func updateLens(_ lens: String, rotation: CGFloat) {
        guard cameraSelection != nil else { return }
        cameraSelection = (lens, rotation)
        if sharingCamera { camera.switchLens(lens, rotation: rotation) }
    }

    private func connectCamera(service: BroadcastGuestService, invite: String) async throws {
        status = "正在连接技术员…"
        let sent = ContinuousClock.now
        let reply = try await service.request("handoff", invite: invite)
        try Task.checkCancellation()
        guard reply.invite == invite, reply.state == "approved", let route = reply.handoff else {
            throw DeskError.invalid(reply.endingMessage)
        }
        let lease = try reply.deadline(since: sent)
        guard ContinuousClock.now < lease else { throw DeskError.invalid("协助授权已过期") }
        let hello = Hello(name: "QuietDesk iOS", width: 640, height: 480, settings: .init(),
                          canControl: false, inputActions: nil, clipboardSync: nil, liveSettings: nil,
                          controlStatusUpdates: nil, extendedVideoSettings: nil, hostPlatform: "ios",
                          capabilityNegotiationV1: true)
        let host = try TemporaryAssistanceHost(route: route, hello: hello, deadline: lease, camera: true)
        cameraHost = host
        host.onCameraMessage = { [weak self] message in try self?.camera.receive(message) }
        host.onEnd = { [weak self] reason in self?.finish(reason) }
        host.onAdmitted = { [weak self, weak host] in
            guard let self, let host, let selection = self.cameraSelection else { return }
            self.report?.connected(control: .relay)
            self.sharingCamera = true
            self.status = "后置摄像头正在共享"
            self.camera.connect(host, lens: selection.lens, rotation: selection.rotation) { [weak self] in self?.finish($0) }
        }
        host.start()
        var reported = false
        while !Task.isCancelled {
            try await Task.sleep(for: reply.pollInterval)
            let sent = ContinuousClock.now
            let report = sharingCamera && !reported
            let next = try await service.request(report ? "connected" : "status", invite: invite)
            try Task.checkCancellation()
            guard next.invite == invite, next.state == "approved" || next.state == "connected" else {
                throw DeskError.invalid(next.endingMessage)
            }
            let renewal = try next.deadline(since: sent)
            guard ContinuousClock.now < renewal, host.renew(until: renewal) else {
                throw DeskError.invalid("协助授权已过期")
            }
            reported = next.state == "connected"
        }
    }

    private func monitor(_ grant: BroadcastInvitation, mailbox: BroadcastMailbox) async throws {
        while !Task.isCancelled {
            if let event = mailbox.status(for: grant.id) {
                showPicker = false
                let fresh = Date.now.timeIntervalSince(event.updated) < 8
                let phase = fresh ? event.phase : .revoked
                if phase == .ended || phase == .revoked {
                    finish(phase.title, reason: phase == .ended ? .remote : .unavailable)
                    return
                }
                // Only the app has account access. The extension publishes its
                // existing public phase, never credentials or captured content.
                if phase == .waitingForFrames || phase == .sharing {
                    report?.connected(control: .relay)
                    if phase == .sharing { report?.firstFrame() }
                }
                status = phase.title
            } else if .now >= grant.startBefore {
                finish("未收到系统广播启动确认，请重新发起邀请。", reason: .timeout)
                return
            }
            try await Task.sleep(for: .seconds(1))
        }
    }

    func finish(_ message: String, reason: ConnectionReportRecorder.Reason = .unknown) {
        guard running else { return }
        report?.finish(reason)
        report = nil
        worker?.cancel()
        worker = nil
        permissionRequest = nil
        askingCameraPermission = false
        if fieldCamera {
            camera.stop()
            cameraHost?.stop()
            cameraHost = nil
            cameraSelection = nil
            sharingCamera = false
        }
        membership = nil
        if let grantID { mailbox?.disarm(grantID) }
        grantID = nil
        if let service, let invite {
            Task {
                _ = try? await service.request("close", invite: invite)
                service.invalidate()
            }
        } else {
            service?.invalidate()
        }
        service = nil
        invite = nil
        decision = nil
        technician = nil
        invitationCode = nil
        running = false
        showPicker = false
        status = message
    }
}
