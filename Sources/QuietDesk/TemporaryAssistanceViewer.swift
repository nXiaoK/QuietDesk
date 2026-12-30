import AppKit
import Network
import QuietDeskCore
import Combine
import SwiftUI

@MainActor
final class TemporaryAssistanceViewer: NSObject, NSWindowDelegate, ObservableObject {
    @Published private(set) var status = "领取求助者发来的协助码，或为对方生成邀请。"
    @Published private(set) var invitationCode: String?
    @Published private(set) var running = false
    @Published private(set) var viewing = false
    @Published private(set) var control = false

    @Published private(set) var cameraMode = false
    let camera = FieldCameraViewer()
    let canvas = RemoteCanvas(frame: .zero)
    private let account: AccountModel
    private let owner: AccountInstallationBinding?
    private var window: NSWindow?
    private var accountObservation: AnyCancellable?
    @Published private var revealUntil = Date.distantPast
    private var report: ConnectionReportRecorder?
    private let clock = ContinuousClock()
    private var runID: UUID?
    private var invite: String?
    private var lease: ContinuousClock.Instant?
    private var leaseTimer: Task<Void, Never>?
    private var polling: Task<Void, Never>?
    private var retryRelay: Task<Void, Never>?
    private var forwarder: RelayViewerBridge?
    private var peer: Peer?
    private var channel: SessionDataChannel?
    private var session: UUID?
    @Published fileprivate var link: TemporaryAssistance.Link?
    @Published fileprivate var connectedSince: Date?
    @Published private var latency: (at: ContinuousClock.Instant, value: Double)?
    fileprivate var measuredLink: SessionLinkSummary? {
        link?.summary(rtt: latency.flatMap { clock.now - $0.at < .seconds(15) ? $0.value : nil })
    }
    fileprivate var sessionTraffic: String { peer?.trafficMeter.snapshot().totals.runningTotalLabel ?? "" }
    fileprivate func askToClose() { window?.performClose(nil) }
    private var admission: TemporaryAssistance.ViewerAdmission?
    private var helloReceived: Bool { admission?.receivedHello ?? false }

    init(account: AccountModel) {
        self.account = account
        owner = AccountInstallationBinding(snapshot: account.snapshot)
        super.init()
        accountObservation = account.$snapshot.sink { [weak self, owner] state in
            guard state?.phase == .loggedIn, AccountInstallationBinding(snapshot: state) == owner,
                  state?.server.features.temporaryAssist == true else {
                self?.finish("账号或协助权限已更改")
                return
            }
        }
    }

    private func start(code: String?) {
        guard !running else { return }
        let id = UUID()
        runID = id
        report = ConnectionReportRecorder(account.snapshot, through: account.bridge, role: .viewer, entry: .assist)
        running = true
        status = "正在连接账号服务器…"
        // Keep the initial request alive long enough to close a server-side invitation created during cancellation.
        Task {
            do {
                let bridge = account.bridge
                let request: TemporaryAssistance.Request
                if let code { request = .init("claim", code: code) }
                else { request = try await TemporaryAssistance.newInvitation(through: bridge) }
                guard runID == id else { return }
                let result: TemporaryAssistance.Status
                do {
                    result = try await TemporaryAssistance.request(request, through: bridge)
                } catch let error as AccountKernelError where error.code == "network" && runID == id {
                    result = try await TemporaryAssistance.request(request, through: bridge)
                }
                guard runID == id else {
                    _ = try? await TemporaryAssistance.request(.init("close", invite: result.invite), through: bridge)
                    return
                }
                invite = result.invite
                if result.state == "waiting" { invitationCode = request.code }
                await monitor(initial: result, id: id)
            } catch {
                if runID == id { finish(error.localizedDescription, reportReason: .classify(error)) }
            }
        }
    }

    private func monitor(initial: TemporaryAssistance.Status, id: UUID) async {
        polling = Task { [weak self] in
            guard let self else { return }
            var latest = initial
            let bridge = account.bridge
            do {
                while runID == id {
                    switch latest.state {
                    case "waiting":
                        status = "等待求助者领取邀请"
                    case "confirmation":
                        invitationCode = nil
                        status = "待求助者在现场同意"
                    case "approved", "connected":
                        if session == nil {
                            let sent = clock.now
                            let route = try await TemporaryAssistance.request(.init("handoff", invite: latest.invite), through: bridge)
                            guard runID == id else { return }
                            guard route.state == "approved", let handoff = route.handoff else {
                                finish(route.endingMessage)
                                return
                            }
                            guard let reading = TemporaryAssistance.Link(route) else { throw DeskError.invalid("临时协助线路不一致") }
                            link = reading
                            try renew(route, sent: sent, id: id)
                            status = "正在建立加密连接…"
                            session = handoff.session
                            try open(handoff, id: id)
                        }
                    default:
                        finish(latest.endingMessage)
                        return
                    }
                    try await clock.sleep(for: latest.pollInterval)
                    while runID == id {
                        let sent = clock.now
                        do {
                            latest = try await TemporaryAssistance.request(.init("status", invite: latest.invite), through: bridge)
                            guard runID == id else { return }
                            if lease != nil, latest.state == "approved" || latest.state == "connected" {
                                try renew(latest, sent: sent, id: id)
                            }
                            break
                        } catch let error as AccountKernelError where error.code == "network" && lease != nil {
                            try await clock.sleep(for: .seconds(1))
                        }
                    }
                }
            } catch {
                if runID == id { finish(error.localizedDescription, reportReason: .classify(error)) }
            }
        }
    }

    private func renew(_ status: TemporaryAssistance.Status, sent: ContinuousClock.Instant, id: UUID) throws {
        let now = clock.now
        let proposed = try status.deadline(since: sent)
        guard now < proposed, lease.map({ now < $0 }) ?? true else {
            throw DeskError.invalid("临时协助授权已过期")
        }
        link?.renew(status)
        let deadline = max(lease ?? proposed, proposed)
        lease = deadline
        leaseTimer?.cancel()
        leaseTimer = Task { [weak self, clock] in
            do { try await clock.sleep(until: deadline) } catch { return }
            guard let self, self.runID == id else { return }
            self.finish("协助授权已过期")
        }
    }

    private func open(_ route: TemporaryAssistance.Route, id: UUID) throws {
        if let port = route.localPort, port != 0 {
            openPeer(key: try route.transportKey(), port: port, relay: nil)
            return
        }
        let (relay, key) = try route.viewerTransport()
        forwarder = relay
        relay.onReady = { [weak self, weak relay] port in
            DispatchQueue.main.async {
                guard let self, let relay, self.forwarder === relay, self.runID == id else { return }
                self.openPeer(key: key, port: port, relay: relay)
            }
        }
        relay.onClose = { [weak self, weak relay] error in
            DispatchQueue.main.async {
                guard let self, let relay, self.forwarder === relay, self.runID == id else { return }
                if !self.helloReceived, (error as? RelayServiceError) == .offline {
                    self.closeDesktop()
                    self.retryRelay = Task { [weak self] in
                        do {
                            try await Task.sleep(for: .milliseconds(750))
                            guard let self, self.runID == id else { return }
                            try self.open(route, id: id)
                        } catch is CancellationError {
                        } catch {
                            self?.finish(error.localizedDescription, reportReason: .classify(error))
                        }
                    }
                } else {
                    self.desktopClosed(error.localizedDescription)
                }
            }
        }
        relay.start()
    }

    private func openPeer(key: PairingKey, port: UInt16, relay: RelayViewerBridge?) {
        guard let endpoint = NWEndpoint.Port(rawValue: port) else {
            finish("临时协助传输不可用")
            return
        }
        guard let session else { return }
        admission = .init(session: session, extensions: CameraAssistance.capabilities)
        let candidate = Peer(connection: NWConnection(host: "127.0.0.1", port: endpoint,
            using: SecureTransport.parameters(key: key)), handshakeTimeout: 12)
        peer = candidate
        let data = SessionDataChannel(send: { [weak candidate] in candidate?.send($0) }, onFreshFrame: { _ in })
        channel = data
        let renderer = canvas.makeVideoReceiver()
        data.configureVideo { [weak self, weak data] packet, acknowledged in
            renderer(packet) {
                acknowledged()
                DispatchQueue.main.async {
                    guard let self, let data, self.channel === data, !self.viewing else { return }
                    self.report?.firstFrame()
                    self.viewing = true
                    self.presentMedia()
                    self.showPermission()
                }
            }
        }
        canvas.onFailure = { [weak self] reason in self?.finish(reason) }
        canvas.onInput = { [weak self, weak candidate] input in
            guard let self, self.control, let lease = self.lease, self.clock.now < lease,
                  let message = try? Wire.json(.input, input) else { return }
            candidate?.send(message)
        }
        canvas.onRelease = { [weak candidate] in candidate?.send(Message(.releaseInput)) }
        candidate.onRoundTripMilliseconds = { [weak self, weak candidate] value in
            DispatchQueue.main.async {
                guard let self, let candidate, self.peer === candidate, self.helloReceived else { return }
                self.latency = (self.clock.now, value)
            }
        }
        candidate.onMessageHandled = { [weak self, weak candidate] message, done in
            DispatchQueue.main.async {
                defer { done() }
                guard let self, let candidate, self.peer === candidate,
                      let lease = self.lease, self.clock.now < lease else { return }
                do { try self.receive(message, on: candidate, data: data) }
                catch { self.finish(error.localizedDescription, reportReason: .classify(error)) }
            }
        }
        candidate.onClose = { [weak self, weak candidate, weak relay] reason in
            DispatchQueue.main.async {
                guard let self, let candidate, self.peer === candidate else { return }
                if !self.helloReceived, (relay?.setupFailure as? RelayServiceError) == .offline { return }
                self.desktopClosed(reason)
            }
        }
        candidate.start()
    }

    private func receive(_ message: Message, on peer: Peer, data: SessionDataChannel) throws {
        switch message.kind {
        case .hello:
            guard let (hello, offer) = try admission?.acceptHello(message) else { return }
            connectedSince = Date()
            report?.connected(hello: hello, control: .relay)
            canvas.remoteSize = CGSize(width: hello.width, height: hello.height)
            peer.send(offer)
        case .capabilityOffer:
            try admission?.acceptCapabilities(message)
            if let admission, admission.negotiated.contains(.localCamera) {
                cameraMode = true
                presentMedia()
                status = "现场摄像协助已连接"
                camera.connect(access: admission.collaborationAccess, send: { [weak peer] message, completion in
                    guard let peer else { completion?(false); return }
                    peer.send(message, completion: completion)
                }, sendRealtime: { [weak peer] message, fresh, completion in
                    guard let peer else { completion(false); return }
                    peer.sendRealtime(message, fresh: fresh, completion: completion)
                }, timedOut: { [weak self] in self?.finish("现场摄像头画面中断，协助已结束") })
            }
        case .sessionPermissions:
            try admission?.acceptPermissions(message)
            camera.update(admission?.snapshot)
            control = !cameraMode && admission?.permissions.contains(.input) == true
            canvas.canControl = control
            if viewing { showPermission() }
        case .cameraControl, .cameraJPEG, .talkControl, .talkFrame:
            if cameraMode { try camera.receive(message) }
        case .video where !cameraMode && admission?.permissions.contains(.view) == true:
            _ = try data.receive(message)
        default: break
        }
    }

    private func showPermission() {
        status = control ? "已获准键鼠控制" : "仅观看"
    }

    private func desktopClosed(_ transportReason: String) {
        let wasCamera = cameraMode
        closeDesktop()
        guard let id = runID, let invite else {
            finish(transportReason)
            return
        }
        status = wasCamera ? "现场摄像头已停止，正在结束协助…" : "连接已断开，正在结束协助…"
        Task {
            // The relay may close before the guest's close action reaches the service.
            try? await Task.sleep(for: .milliseconds(350))
            guard runID == id else { return }
            let result = try? await TemporaryAssistance.request(.init("status", invite: invite), through: account.bridge)
            guard runID == id else { return }
            finish(result?.reason != nil ? (result?.endingMessage ?? transportReason) : transportReason,
                   reportReason: result?.reason != nil ? .remote : .network)
        }
    }

    private func closeDesktop() {
        latency = nil
        connectedSince = nil
        window?.delegate = nil
        window?.close()
        window = nil
        camera.stop()
        cameraMode = false
        let closing = peer
        peer = nil
        closing?.close()
        forwarder?.stop()
        forwarder = nil
        _ = channel?.invalidate()
        channel = nil
        canvas.canControl = false
        canvas.reset()
        control = false
        viewing = false
    }

    func finish(_ reason: String, reportReason: ConnectionReportRecorder.Reason = .unknown) {
        guard runID != nil else { return }
        report?.finish(reportReason, traffic: peer?.trafficMeter.snapshot().totals)
        report = nil
        runID = nil
        hideCodes()
        leaseTimer?.cancel()
        polling?.cancel()
        retryRelay?.cancel()
        leaseTimer = nil
        polling = nil
        retryRelay = nil
        closeDesktop()
        admission = nil
        session = nil
        link = nil
        lease = nil
        invitationCode = nil
        running = false
        status = reason
        if let invite {
            let bridge = account.bridge
            Task { _ = try? await TemporaryAssistance.request(.init("close", invite: invite), through: bridge) }
        }
        invite = nil
    }
}

extension TemporaryAssistanceViewer {
    func hideCodes() { revealUntil = .distantPast }

    /// Only a live video or camera surface uses an NSWindow. Invitations,
    /// status, cancellation and retry are all part of the shared workspace.
    private func presentMedia() {
        guard running && (cameraMode || viewing) else { return }
        if window == nil {
            let surface = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 940, height: 600),
                                   styleMask: [.titled, .resizable, .closable, .miniaturizable], backing: .buffered, defer: false)
            surface.isReleasedWhenClosed = false
            surface.title = QuietDeskText.text(cameraMode ? "现场摄像协助" : "临时协助")
            surface.contentMinSize = NSSize(width: 540, height: 400)
            surface.contentView = NSHostingView(rootView: AssistanceSurface(viewer: self))
            surface.delegate = self
            surface.center()
            window = surface
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
        finish("已关闭临时协助", reportReason: .local)
    }


    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard running, window === sender else { return true }
        guard sender.attachedSheet == nil else { return false }
        let en = Bundle.main.preferredLocalizations.first?.hasPrefix("en") == true
        let alert = NSAlert()
        alert.messageText = en ? "End this assistance session?" : "结束此次临时协助？"
        alert.informativeText = en ? "Closing the video disconnects the requester." : "关闭画面将断开与求助者的连接。"
        alert.addButton(withTitle: en ? "Cancel" : "取消")
        alert.addButton(withTitle: en ? "End assistance" : "结束协助")
        alert.beginSheetModal(for: sender) { [weak self, weak sender] answer in
            guard let self, let sender, self.window === sender, answer == .alertSecondButtonReturn else { return }
            self.finish(en ? "Assistance ended" : "已结束协助", reportReason: .local)
        }
        return false
    }

    var expiry: Date { revealUntil }

    private var available: Bool {
        owner != nil && owner == AccountInstallationBinding(snapshot: account.snapshot)
            && account.snapshot?.phase == .loggedIn && account.snapshot?.server.features.temporaryAssist == true
    }

    static func normalizedInvitation(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let scanned = CameraAssistance.scannedCode(trimmed) { return scanned }
        guard trimmed.utf8.count <= 64, trimmed.utf8.allSatisfy({ $0 < 128 }) else { return nil }
        let plain = trimmed.filter { $0 != " " && $0 != "-" }.uppercased()
        return CameraAssistance.scannedCode(CameraAssistance.codePrefix + plain)
    }

    func state(_ ui: WorkspacePanels) -> RPC.AssistState {
        var bits: String?
        if available, let invitationCode, revealUntil > Date(),
           let matrix = ConnectionQRCode.encodeMatrix(Data((CameraAssistance.codePrefix + invitationCode).utf8)) {
            bits = String(decoding: matrix.modules.map { $0 ? UInt8(49) : 48 }, as: UTF8.self)
        }
        let label: String
        if !available { label = ui.t("当前账号不可用，请重新打开。", "The account changed. Reopen this page.") }
        else if !ui.english { label = status }
        else {
            label = switch status {
            case "领取求助者发来的协助码，或为对方生成邀请。": "Claim the requester’s code or generate an invitation."
            case "正在连接账号服务器…": "Connecting to the account service…"
            case "等待求助者领取邀请": "Waiting for the requester to claim the invitation"
            case "待求助者在现场同意": "Waiting for consent on the remote device"
            case "正在建立加密连接…": "Establishing an encrypted session…"
            case "现场摄像协助已连接": "Camera connected"
            case "已获准键鼠控制": "Keyboard and mouse control granted"
            case "仅观看": "View only"
            case "现场摄像头已停止，正在结束协助…": "Camera stopped. Ending assistance…"
            case "连接已断开，正在结束协助…": "Disconnected. Ending assistance…"
            case "已关闭临时协助", "已取消或结束协助", "协助已结束": "Assistance ended"
            case "账号或协助权限已更改": "Account or permissions changed"
            case "现场摄像头画面中断，协助已结束": "Camera interrupted. Assistance ended."
            case "临时协助传输不可用": "Assistance transport unavailable"
            case "求助者拒绝了邀请": "The requester declined the invitation"
            case "邀请已撤回": "Invitation revoked"
            case "技术员已离线": "The helper went offline"
            case "临时协助服务已关闭": "Assistance service disabled"
            case "协助已过期", "协助授权已过期": "Assistance expired"
            case "协助码已失效或已被领取，请获取新码": "That code has expired or was claimed. Ask for a new code."
            default: QuietDeskText.text(status)
            }
        }
        return .init(available: available, status: label, current: runID?.uuidString,
                     invitation: available && invitationCode != nil, qr: bits, viewing: viewing, control: control, camera: cameraMode)
    }

    func apply(_ operation: RPC.Operation, _ ui: WorkspacePanels) throws {
        guard case .assistAction(let input) = operation, input.current == runID?.uuidString,
              available || input.step == .stop else { throw RPC.Failure.stale }
        switch input.step {
        case .create where !running:
            start(code: nil)
            ui.resetFields()
        case .claim where !running:
            guard let code = input.code.flatMap(Self.normalizedInvitation) else {
                throw RPC.Failure.invalid("code", ui.t("请输入 16 位协助码。", "Enter a 16-character invitation code."))
            }
            start(code: code)
            ui.resetFields()
        case .stop where running:
            finish("已取消或结束协助", reportReason: .local)
            ui.resetFields()
        case .present where running && (cameraMode || viewing): presentMedia()
        case .reveal where invitationCode != nil: revealUntil = Date().addingTimeInterval(60)
        case .hide: hideCodes()
        case .copy:
            guard let invitationCode else { throw RPC.Failure.stale }
            ui.copy(invitationCode)
        default: throw RPC.Failure.stale
        }
    }
}

/// Temporary assistance advertises only viewing, granted input and the
/// negotiated field camera. Desktop-only tools must not be offered here.
private struct AssistanceSurface: View {
    @ObservedObject var viewer: TemporaryAssistanceViewer
    @State private var details = false

    var body: some View {
        VStack(spacing: 0) {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                let link = viewer.measuredLink
                HStack(spacing: 9) {
                    let protection = SessionProtection(authenticated: viewer.connectedSince != nil,
                                                       pending: false, privacy: false, dimmed: false)
                    Label(QuietDeskText.text(viewer.cameraMode ? "现场摄像协助" : viewer.control ? "已获准键鼠控制" : "仅观看"),
                          systemImage: protection.symbol)
                        .foregroundStyle(protection.tint).lineLimit(1).minimumScaleFactor(0.8)
                    Spacer(minLength: 0)
                    SessionLinkCapsule(link: link, disconnected: viewer.status, selected: details) { details.toggle() }
                        .popover(isPresented: $details, arrowEdge: .bottom) {
                            AssistanceMetrics(viewer: viewer, camera: viewer.camera, link: link)
                        }
                    Button(role: .destructive) { viewer.askToClose() } label: {
                        Image(systemName: "phone.down.fill").frame(width: 30, height: 23)
                    }.help(QuietDeskText.text("结束协助"))
                }
                .font(.system(size: 12, weight: .medium))
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(DeskPalette.canvasBackground)
            }
            Divider()
            if viewer.cameraMode {
                FieldCameraViewerPane(camera: viewer.camera).padding()
            } else {
                CanvasView(canvas: viewer.canvas)
            }
        }
    }
}

private struct AssistanceMetrics: View {
    @ObservedObject var viewer: TemporaryAssistanceViewer
    @ObservedObject var camera: FieldCameraViewer
    let link: SessionLinkSummary?

    var body: some View {
        SessionMetricsPanel(connectedSince: viewer.connectedSince, latency: link?.latency ?? "",
                            frameRate: "", traffic: "", sessionTraffic: viewer.sessionTraffic,
                            route: link?.name ?? "", transport: "TLS / TCP", loss: "", highLoss: false,
                            videoStatus: videoStatus, resolution: resolution, quality: "", qualityHelp: "", link: link) {
            Text(verbatim: QuietDeskText.text(viewer.status)).foregroundStyle(DeskPalette.secondary)
        }
    }

    private var videoStatus: SessionVideoStatus {
        if viewer.cameraMode {
            if camera.streamStopped { return .suspended("现场摄像头共享已停止") }
            return camera.image == nil ? .waiting : .connected
        }
        return viewer.viewing ? .connected : .waiting
    }

    private var resolution: String {
        if viewer.cameraMode { return camera.image.map { "\($0.width) × \($0.height)" } ?? "" }
        let size = viewer.canvas.remoteSize
        return size.width > 0 && size.height > 0 ? "\(Int(size.width)) × \(Int(size.height))" : ""
    }
}
