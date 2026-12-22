import AppKit
import Network
import QuietDeskCore
import SwiftUI

@MainActor
final class TemporaryAssistanceViewer: ObservableObject {
    @Published private(set) var status = "领取求助者发来的协助码，或为对方生成邀请。"
    @Published private(set) var invitationCode: String?
    @Published private(set) var running = false
    @Published private(set) var viewing = false
    @Published private(set) var control = false

    @Published private(set) var cameraMode = false
    let camera = FieldCameraViewer()
    let canvas = RemoteCanvas(frame: .zero)
    private let account: AccountModel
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
    private var admission: TemporaryAssistance.ViewerAdmission?
    private var helloReceived: Bool { admission?.receivedHello ?? false }

    init(account: AccountModel) {
        self.account = account
    }

    func start(code: String?) {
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

    private func openPeer(key: PairingKey, port: UInt16, relay: RelayViewerBridge) {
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
            report?.connected(hello: hello, control: .relay)
            canvas.remoteSize = CGSize(width: hello.width, height: hello.height)
            peer.send(offer)
        case .capabilityOffer:
            try admission?.acceptCapabilities(message)
            if let admission, admission.negotiated.contains(.localCamera) {
                cameraMode = true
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
        leaseTimer?.cancel()
        polling?.cancel()
        retryRelay?.cancel()
        leaseTimer = nil
        polling = nil
        retryRelay = nil
        closeDesktop()
        admission = nil
        session = nil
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

struct TemporaryAssistanceView: View {
    @ObservedObject var account: AccountModel
    @StateObject private var viewer: TemporaryAssistanceViewer
    @Environment(\.dismiss) private var dismiss
    @State private var code = ""

    init(account: AccountModel) {
        self.account = account
        _viewer = StateObject(wrappedValue: TemporaryAssistanceViewer(account: account))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                DeskWorkspaceGlyph(symbol: "questionmark.circle", size: 40)
                DeskSettingsPageHeading(title: QuietDeskText.text("临时协助"))
            }
            if !viewer.running {
                DeskSurfaceCard(padding: 14) {
                    VStack(alignment: .leading, spacing: 10) {
                        TextField("求助者提供的协助码", text: $code)
                            .deskInputBox()
                            .onSubmit(claim)
                        HStack {
                            Button("领取邀请", action: claim)
                                .buttonStyle(DeskButtonStyle(.primary))
                                .disabled(claimCode.isEmpty)
                            Button("生成邀请") { code = ""; viewer.start(code: nil) }
                                .buttonStyle(DeskButtonStyle(.secondary))
                        }
                    }
                }
            }
            if let code = viewer.invitationCode {
                Text("通过你信任的渠道把协助码发给求助者。")
                Text(code).font(.title3.monospaced()).textSelection(.enabled)
                FieldAssistanceQRCode(code: code)
            }
            Text(viewer.status).accessibilityLabel(viewer.status)
            if viewer.cameraMode {
                FieldCameraViewerPane(camera: viewer.camera)
            } else if viewer.viewing {
                AssistCanvas(canvas: viewer.canvas)
                    .frame(minWidth: 640, minHeight: 380)
            }
            HStack {
                Spacer()
                if viewer.running {
                    Button("结束协助") { viewer.finish("已取消或结束协助", reportReason: .local) }
                } else {
                    Button("关闭") { dismiss() }
                }
            }
        }
        .padding(24)
        .frame(minWidth: 430)
        .deskSurface()
        .onDisappear { viewer.finish("已关闭临时协助", reportReason: .local) }
        .onChange(of: account.snapshot?.account?.id) { _, _ in viewer.finish("账号已更改") }
        .onChange(of: account.snapshot?.server.url) { _, _ in viewer.finish("账号服务器已更改") }
        .onChange(of: account.snapshot?.phase) { _, phase in
            if phase != .loggedIn { viewer.finish("账号已退出") }
        }
    }

    private var claimCode: String { code.trimmingCharacters(in: .whitespacesAndNewlines) }
    private func claim() {
        guard !claimCode.isEmpty else { return }
        viewer.start(code: claimCode)
        code = ""
    }
}

private struct AssistCanvas: NSViewRepresentable {
    let canvas: RemoteCanvas
    func makeNSView(context: Context) -> RemoteCanvas { canvas }
    func updateNSView(_ nsView: RemoteCanvas, context: Context) {}
}
