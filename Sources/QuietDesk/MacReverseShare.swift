import AppKit
import CoreMedia
import QuietDeskCore
import ScreenCaptureKit
import SwiftUI

@MainActor
final class MacReverseShare: NSObject, ObservableObject {
    @Published private(set) var available = false
    @Published private(set) var phase: ReverseShareConsent.Phase = .idle
    @Published private(set) var notice: String?
    let role: ReverseShareConsent.Role

    private var consent: ReverseShareConsent
    private weak var extensions: AppleSessionExtensions?
    private var send: ((Message) -> Void)?
    private var localApproval: ((TimeInterval) -> Bool)?
    private var beginReceiving: (() -> Bool)?
    private var endReceiving: ((CGWindowID) -> Void)?
    private var onChange: (() -> Void)?
    private var shareableContent: (() async throws -> SCShareableContent)?
    private var remoteLabel = "当前会话的对方"
    private var monitor: Task<Void, Never>?
    private var startup: Task<Void, Never>?
    private var cleanup: Task<Void, Never>?
    private var streamer: ScreenStreamer?
    private var canvas: RemoteCanvas?
    private var render: ((VideoPacket, @escaping () -> Void) -> Void)?
    private var framePending = false
    private var pictureDeclared = false
    private var firstFrameDeadline: ContinuousClock.Instant?
    private var lastFrameNumber: UInt32?
    private let card: HostDrawerCard

    init(role: ReverseShareConsent.Role, drawer: HostSessionDrawer? = nil) {
        card = HostDrawerCard(drawer: drawer)
        self.role = role
        consent = .init(role: role)
    }

    func register(in extensions: AppleSessionExtensions, remoteLabel: String? = nil,
                  localApproval: @escaping (TimeInterval) -> Bool, beginReceiving: (() -> Bool)? = nil,
                  endReceiving: ((CGWindowID) -> Void)? = nil,
                  shareableContent: (() async throws -> SCShareableContent)? = nil,
                  onChange: @escaping () -> Void, send: @escaping (Message) -> Void) {
        self.extensions = extensions
        if let remoteLabel { setRemoteLabel(remoteLabel) }
        self.localApproval = localApproval
        self.beginReceiving = beginReceiving
        self.endReceiving = endReceiving
        self.shareableContent = shareableContent
        self.onChange = onChange
        self.send = send
        extensions.register(.reverseShareControl, requiring: .reverseShare, consent: {
            .init(hostAllows: true, viewerAllows: true)
        }, onEnd: { [weak self] in self?.end() }) { [weak self] in
            guard let self else { return }
            try self.receive(ReverseShareSignal.read($0))
        }
        extensions.register(.reverseShareVideo, requiring: .reverseShare, consent: { [weak self] in
            .init(hostAllows: self?.role == .originalHost && self?.phase == .active, viewerAllows: true)
        }) { [weak self] in
            try self?.receiveVideo($0)
        }
    }

    func setRemoteLabel(_ label: String) { remoteLabel = String(label.prefix(80)) }

    func negotiated() {
        guard let grants = extensions?.capabilities?.negotiated else { return }
        available = grants.contains(.reverseShare) && grants.contains(.sessionPermissions)
    }

    func invite() {
        guard available, localApproval?(0) == true else { return }
        issue(.init(.invite, id: UUID()))
    }

    func offer() {
        guard available, role == .originalViewer, phase == .idle || phase == .invited,
              localApproval?(0) == true else { return }
        guard CGPreflightScreenCaptureAccess() else {
            if let id = consent.id { issue(.init(.stop, id: id)) }
            let guidance = NSAlert()
            guidance.messageText = QuietDeskText.text("这台 Mac 当前只能观看")
            guidance.informativeText = QuietDeskText.text("若要共享，请在系统设置的屏幕录制权限中允许 QuietDesk，再重新发起。")
            guidance.runModal()
            return
        }
        let previousID = consent.id
        let alert = NSAlert()
        alert.messageText = QuietDeskText.format("与%@共享本机主显示器？", remoteLabel)
        alert.informativeText = QuietDeskText.text("对方确认后即可观看主显示器。共享仅包含画面，可随时停止。")
        alert.addButton(withTitle: QuietDeskText.text("发起仅观看共享"))
        alert.addButton(withTitle: QuietDeskText.text("取消"))
        let requestedAt = ProcessInfo.processInfo.systemUptime
        guard alert.runModal() == .alertFirstButtonReturn, localApproval?(requestedAt) == true,
              available, consent.id == previousID else { return }
        issue(.init(.offer, id: previousID ?? UUID()))
    }

    func accept() {
        guard available, role == .originalHost, phase == .offered, let id = consent.id,
              localApproval?(0) == true else { return }
        let alert = NSAlert()
        alert.messageText = QuietDeskText.format("观看%@的主显示器？", remoteLabel)
        alert.informativeText = QuietDeskText.text("本机现有远程键鼠控制会被撤销，其他观看者的画面暂停更新。新共享只传输对方的画面，可随时结束。")
        alert.addButton(withTitle: QuietDeskText.text("观看"))
        alert.addButton(withTitle: QuietDeskText.text("取消"))
        let requestedAt = ProcessInfo.processInfo.systemUptime
        guard alert.runModal() == .alertFirstButtonReturn, localApproval?(requestedAt) == true,
              available, consent.id == id, phase == .offered else { return }
        guard beginReceiving?() == true else {
            notice = QuietDeskText.text("当前无法暂停本机共享，请等其他共享操作完成后重试。")
            return
        }
        issue(.init(.accept, id: id))
    }

    func stop(_ reason: String = QuietDeskText.text("反向共享已结束")) {
        guard let id = consent.id else { return }
        issue(.init(.stop, id: id))
        notice = reason
    }

    private func issue(_ signal: ReverseShareSignal) {
        guard let send, let message = try? signal.message(),
              consent.apply(signal, outgoing: true) else { return }
        send(message)
        if signal.action != .acknowledge && signal.action != .ready { applyPhase() }
    }

    private func receive(_ signal: ReverseShareSignal) {
        guard available, consent.apply(signal, outgoing: false) else { return }
        if signal.action == .acknowledge {
            if let sequence = signal.sequence { streamer?.acknowledge(sequence) }
            return
        }
        if signal.action == .ready {
            if !pictureDeclared, let width = signal.width, let height = signal.height {
                canvas?.remoteSize = CGSize(width: width, height: height)
                pictureDeclared = true
            }
            return
        }
        applyPhase()
        if signal.action == .stop { notice = QuietDeskText.text("对方已结束反向共享请求或观看") }
    }

    private func applyPhase() {
        phase = consent.phase
        notice = nil
        onChange?()
        monitor?.cancel()
        guard let id = consent.id else {
            stopResources()
            return
        }
        let expiration = phase == .active ? nil : ContinuousClock.now + .seconds(60)
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, self.consent.id == id else { return }
                if !ScreenLockState.isUnlockedOnConsole {
                    self.stop(QuietDeskText.text("本机已锁定或离开控制台"))
                    return
                }
                if let deadline = self.firstFrameDeadline, ContinuousClock.now >= deadline {
                    self.stop(QuietDeskText.text("没有收到反向共享画面"))
                    return
                }
                if let expiration, ContinuousClock.now >= expiration {
                    self.stop(QuietDeskText.text("反向共享请求已过期"))
                    return
                }
            }
        }
        if role == .originalHost && phase == .offered {
            showRequest()
        } else if phase != .active {
            card.dismiss()
        }
        guard phase == .active else { return }
        card.dismiss()
        if role == .originalHost {
            firstFrameDeadline = .now + .seconds(30)
            openCanvas()
        } else {
            showActive(canvas: nil)
            startCapture(id: id)
        }
    }

    private func startCapture(id: UUID) {
        let previous = cleanup
        startup = Task { [weak self] in
            await previous?.value
            guard let self, let shareableContent, consent.id == id, !Task.isCancelled else { return }
            do {
                let main = CGMainDisplayID()
                let content = try await shareableContent()
                guard consent.id == id, !Task.isCancelled else { return }
                guard ScreenLockState.isUnlockedOnConsole, CGPreflightScreenCaptureAccess(),
                      CGMainDisplayID() == main, let display = content.displays.first(where: { $0.displayID == main }) else {
                    stop(QuietDeskText.text("主显示器或屏幕录制权限已变化"))
                    return
                }
                let settings = StreamSettings(longestEdge: 1280, framesPerSecond: 10, megabits: 2)
                let plan = ScreenStreamer.prepareCapture(display: display, settings: settings)
                issue(.init(.ready, id: id, width: plan.width, height: plan.height))
                let streamer = ScreenStreamer()
                self.streamer = streamer
                streamer.setReceiverFrameWindow(1)
                streamer.onFrame = { [weak self] packet in
                    DispatchQueue.main.async {
                        guard let self, self.consent.id == id, self.phase == .active else { return }
                        guard ScreenLockState.isUnlockedOnConsole, CGMainDisplayID() == main else {
                            self.stop(QuietDeskText.text("本机主显示器或登录状态已变化"))
                            return
                        }
                        do { self.send?(try ReverseShareSignal.video(packet, id: id)) }
                        catch { self.stop(error.localizedDescription) }
                    }
                }
                streamer.onError = { [weak self] reason in
                    DispatchQueue.main.async { if self?.consent.id == id { self?.stop(reason) } }
                }
                streamer.onUserStop = { [weak self] in
                    DispatchQueue.main.async { if self?.consent.id == id { self?.stop() } }
                }
                try await streamer.start(plan)
            } catch {
                if consent.id == id { stop(error.localizedDescription) }
            }
        }
    }

    private func openCanvas() {
        let canvas = RemoteCanvas(frame: .zero)
        self.canvas = canvas
        canvas.onFailure = { [weak self] reason in self?.stop(reason) }
        render = canvas.makeVideoReceiver(makeDecoder: {
            VideoDecoder(diagnostics: $0, maximumWidth: 1280, maximumHeight: 1280)
        })
        showActive(canvas: canvas)
    }

    private func receiveVideo(_ message: Message) throws {
        guard ScreenLockState.isUnlockedOnConsole else { stop(QuietDeskText.text("本机已锁定或离开控制台")); return }
        guard let id = consent.id, let render, pictureDeclared, !framePending,
              let packet = try ReverseShareSignal.readVideo(message, id: id),
              lastFrameNumber.map({ packet.sequence > $0 }) ?? packet.hasParameterSets else { return }
        lastFrameNumber = packet.sequence
        firstFrameDeadline = nil
        framePending = true
        render(packet) { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.consent.id == id else { return }
                self.framePending = false
                self.issue(.init(.acknowledge, id: id, sequence: packet.sequence))
            }
        }
    }

    private func showRequest() {
        guard let id = consent.id else { return }
        card.show(QuietDeskText.format("反向共享请求 · %@", remoteLabel), tab: .collaboration, required: true, close: { [weak self] in
            guard let self, self.consent.id == id, self.phase == .offered else { return }
            self.stop()
        }) {
            VStack(alignment: .leading, spacing: 8) {
                MacReverseShareControls(share: self)
            }
        }
    }

    private func showActive(canvas: RemoteCanvas?) {
        guard let id = consent.id else { return }
        let title = QuietDeskText.format(canvas == nil ? "正在向%@共享主显示器" : "正在观看%@的主显示器", remoteLabel)
        let end: () -> Void = { [weak self] in
            guard let self, self.consent.id == id, self.phase == .active else { return }
            self.stop()
        }
        card.show(title, tab: .collaboration, required: false, activate: true, video: canvas != nil, close: end) {
            VStack(spacing: 6) {
                if let canvas {
                    ReverseShareCanvas(canvas: canvas)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(.black)
                }
                HStack {
                    Text(QuietDeskText.text("仅共享画面")).foregroundStyle(.secondary)
                    Spacer()
                    Button(QuietDeskText.text("结束反向共享"), role: .destructive, action: end)
                }
                .padding(10)
            }
        }
    }

    private func stopResources() {
        startup?.cancel()
        if let streamer {
            let work = startup
            cleanup = Task {
                await work?.value
                await streamer.stop()
            }
        }
        startup = nil
        streamer = nil
        render = nil
        framePending = false
        lastFrameNumber = nil
        firstFrameDeadline = nil
        pictureDeclared = false
        let wasReceiving = canvas != nil
        canvas?.reset()
        canvas = nil
        let window = card.dismiss()
        if wasReceiving { endReceiving?(window ?? 0) }
    }

    private func end() {
        monitor?.cancel()
        monitor = nil
        consent = .init(role: role)
        phase = .idle
        available = false
        send = nil
        stopResources()
    }
}

private struct ReverseShareCanvas: NSViewRepresentable {
    let canvas: RemoteCanvas
    func makeNSView(context: Context) -> RemoteCanvas { canvas }
    func updateNSView(_ view: RemoteCanvas, context: Context) {}
}

struct MacReverseShareControls: View {
    @ObservedObject var share: MacReverseShare

    var body: some View {
        if share.available {
            switch (share.role, share.phase) {
            case (.originalHost, .idle):
                Button(QuietDeskText.text("邀请对方共享屏幕"), action: share.invite)
            case (.originalViewer, .idle):
                Button(QuietDeskText.text("反向共享本机屏幕…"), action: share.offer)
            case (.originalViewer, .invited):
                Text(QuietDeskText.text("对方邀请你共享本机屏幕"))
                Button(QuietDeskText.text("审查共享范围…"), action: share.offer)
                Button(QuietDeskText.text("拒绝")) { share.stop() }
            case (.originalHost, .invited):
                Text(QuietDeskText.text("等待对方审查反向共享"))
                Button(QuietDeskText.text("取消邀请")) { share.stop() }
            case (.originalHost, .offered):
                Text(QuietDeskText.text("对方请求共享其主显示器"))
                Button(QuietDeskText.text("审查观看权限…"), action: share.accept)
                Button(QuietDeskText.text("拒绝")) { share.stop() }
            case (.originalViewer, .offered):
                Text(QuietDeskText.text("等待对方同意观看"))
                Button(QuietDeskText.text("撤回共享请求")) { share.stop() }
            case (_, .active):
                Button(QuietDeskText.text("结束反向共享"), role: .destructive) { share.stop() }
            }
            if let notice = share.notice { Text(notice).foregroundStyle(.secondary) }
        }
    }
}
