#if os(iOS)
import QuietDeskCore
import SwiftUI

struct MobileOperationsPanel: View {
    enum Page: String, CaseIterable {
        case root, display = "画质与显示器", security = "安全"
        case permissions = "会话授权", chat = "会话聊天", summary = "系统摘要", recording = "本地录制"
        case system = "系统快捷操作", details = "连接详情", clipboard = "剪贴板与文件"
        case relay = "切换中继节点"
    }

    @ObservedObject var session: MobileViewerSession
    @Binding var showVirtualMouse: Bool
    @Binding var showPointerButtons: Bool
    @Binding var shortcutsVisible: Bool
    @Binding var zoomScale: CGFloat
    let onDisconnect: () -> Void
    let onRotate: () -> Void
    let onGameKeys: () -> Void
    let gameKeysActive: Bool
    let onKeyboard: () -> Void
    let onDismiss: () -> Void
    let onFullscreen: () -> Void
    let onCompact: () -> Void
    let onPassword: () -> Void
    let onApplications: () -> Void
    let onSystemAction: (RemoteDesktopAction) -> Void
    let onMessage: (String) -> Void
    let onScreenshot: (() -> Void)?
    var startWithFiles = false

    @State var page: Page = .root
    @AccessibilityFocusState private var pageHeadingFocused: Bool
    @State private var exportingRecordings = false
    @State var showingTerminal = false
    @State private var recordingExportStatus: String?
    @State private var chatDraft = ""
    @State private var unlockPrompt = false
    @State private var autoUnlockPrompt = false
    @State private var unlockPassword = ""
    @ScaledMetric(relativeTo: .body) private var headingSize: CGFloat = 16
    @ScaledMetric(relativeTo: .body) private var sectionSize: CGFloat = 14
    @ScaledMetric(relativeTo: .subheadline) private var detailSize: CGFloat = 13
    @ScaledMetric(relativeTo: .caption) private var statusSize: CGFloat = 12
    private var title: String { session.hostName.isEmpty ? QuietDeskText.text("远程桌面") : session.hostName }
    private var hasUnlockRow: Bool { !session.remoteApplications.scoped && session.supportsSessionUnlock && session.effectiveCanControl }
    var hasSecurityPage: Bool {
        (!session.viewOnly && session.supportsSessionEffects) || hasUnlockRow || session.effectiveCanControl
    }
    private var status: String {
        var result = QuietDeskText.text(session.mediaPathLabel)
        if let rtt = session.roundTripMilliseconds { result += " · \(String(format: "%.0f ms", rtt))" }
        if session.isPaused || session.isResuming {
            result += " · " + QuietDeskText.text(session.isPaused ? "已暂停" : "正在恢复画面…")
        } else if !session.hasPresentedDesktop && session.assistanceInput == nil {
            result += " · " + QuietDeskText.text("等待画面")
        } else if !session.effectiveCanControl {
            result += " · " + QuietDeskText.text("仅观看")
        }
        return result
    }

    var body: some View {
        VStack(spacing: 0) {
            Capsule().fill(.white.opacity(0.36)).frame(width: 40, height: 4)
                .padding(.vertical, 8).frame(maxWidth: .infinity).contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 12).onEnded { value in
                    if value.translation.height > 28 && abs(value.translation.width) < value.translation.height { onDismiss() }
                })
                .accessibilityHidden(true)
            HStack(spacing: 6) {
                if page == .root {
                    connectionSummary
                } else {
                    Button { page = .root } label: {
                        Image(systemName: "chevron.left").frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain).accessibilityLabel(QuietDeskText.text("返回"))
                    .keyboardShortcut(.cancelAction)
                    Text(QuietDeskText.text(page.rawValue)).font(.system(size: headingSize, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityFocused($pageHeadingFocused)
                        .frame(maxWidth: .infinity)
                }
                Button(action: onDismiss) {
                    Image(systemName: "xmark.circle.fill").font(.title2)
                        .symbolRenderingMode(.hierarchical).frame(width: 44, height: 44)
                }
                .buttonStyle(.plain).accessibilityLabel(QuietDeskText.text("收起操作面板"))
                .keyboardShortcut(page == .root ? .cancelAction : nil)
            }
            .padding(.leading, page == .root ? 18 : 6).padding(.trailing, 6).padding(.bottom, 6)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    switch page {
                    case .root: root
                    case .display: MobileSessionQualityPanel(session: session, onMessage: onMessage)
                    case .security: security
                    case .system: system
                    case .details: details
                    case .relay:
                        if let scope = session.relayMenuScope {
                            MobileRelayNodePage(session: session, scope: scope).id(scope.attempt)
                        } else {
                            Text(QuietDeskText.text("当前会话无法切换中继节点。"))
                        }
                    case .clipboard: MobileSessionClipboardPage(session: session)
                    case .permissions: permissions
                    case .chat: chat
                    case .summary: summary
                    case .recording: recording
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, page == .root ? 10 : 2)
                .padding(.bottom, 16)
                .frame(maxWidth: 560)
                .frame(maxWidth: .infinity)
            }
            .id(page)
        }
        .onAppear {
            if startWithFiles && session.supportsClipboardSync { page = .clipboard }
        }
        .onChange(of: page) { _, next in pageHeadingFocused = next != .root }
        .foregroundStyle(MobilePalette.Session.label)
        .background(MobilePalette.Session.panel)
        .environment(\.colorScheme, .dark)
        .accessibilityAction(.escape) { if page == .root { onDismiss() } else { page = .root } }
        .contentShape(Rectangle())
        .onChange(of: session.sessionTools.allows(.chat)) { _, allowed in
            if !allowed { chatDraft = "" }
        }
        .fullScreenCover(isPresented: $showingTerminal) {
            MobileTerminalPage(terminal: session.terminal)
                .onChange(of: session.canUseTerminal) { _, allowed in if !allowed { showingTerminal = false } }
        }
        .sheet(isPresented: $exportingRecordings, onDismiss: {
            if recordingExportStatus == nil { recordingExportStatus = "已取消导出" }
        }) {
            MobileSessionDocumentExport(urls: session.sessionTools.recordingURLs) { saved in
                exportingRecordings = false
                recordingExportStatus = saved ? "已导出录制" : "已取消导出"
            }
        }
        .alert(QuietDeskText.text("远端锁屏密码解锁"), isPresented: $unlockPrompt) {
            SecureField(QuietDeskText.text("输入被控电脑锁屏密码"), text: $unlockPassword)
            Button(QuietDeskText.text("取消"), role: .cancel) { unlockPassword = "" }
            Button(QuietDeskText.text("解锁")) {
                do {
                    try session.unlockRemoteScreen(password: unlockPassword)
                    unlockPassword = ""
                    onMessage(QuietDeskText.text("已发送加密解锁请求"))
                } catch {
                    onMessage(error.localizedDescription)
                }
            }
            .disabled(unlockPassword.isEmpty)
        }
        .alert(QuietDeskText.text("自动解锁"), isPresented: $autoUnlockPrompt) {
            SecureField(QuietDeskText.text("输入被控电脑锁屏密码"), text: $unlockPassword)
            Button(QuietDeskText.text("取消"), role: .cancel) { unlockPassword = "" }
            Button(QuietDeskText.text("保存")) {
                do {
                    try session.enableAutoUnlock(password: unlockPassword, direct: false)
                    onMessage(QuietDeskText.text("已保存锁屏密码，连接到锁屏的电脑时会询问是否解锁"))
                } catch {
                    onMessage(error.localizedDescription)
                }
                unlockPassword = ""
            }
            .disabled(unlockPassword.isEmpty)
        } message: {
            Text(QuietDeskText.text("密码只保存在本机钥匙串中，关闭自动解锁即删除。"))
        }
    }

    private var usage: String {
        let bytes = Int64(clamping: session.mailbox.receivedPictureBytes)
        let formatter = ByteCountFormatter()
        formatter.allowsNonnumericFormatting = false
        let amount = formatter.string(fromByteCount: bytes)
        let received = QuietDeskText.format("本次接收画面 %@", amount)
        return session.sessionEffects.privacy ? received + " · " + QuietDeskText.text("隐私黑屏已开启") : received
    }

    private var connectionSummary: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let traffic = session.measuredTraffic.map { session.sessionLink.cost + " · " + $0 }
                ?? (session.sessionLink.metered ? session.sessionLink.cost : usage)
            Button { page = .details } label: {
                HStack(spacing: 10) {
                    Image(systemName: "display").font(.system(size: 18)).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(title).font(.system(size: headingSize, weight: .semibold)).lineLimit(2)
                        ViewThatFits(in: .horizontal) {
                            Text(status + " · " + traffic).fixedSize()
                            VStack(alignment: .leading, spacing: 2) {
                                Text(status)
                                Text(traffic)
                            }
                        }
                        .lineLimit(2)
                        .monospacedDigit().font(.system(size: statusSize))
                        .foregroundStyle(MobilePalette.Session.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                        .foregroundStyle(MobilePalette.Session.chevron).accessibilityHidden(true)
                }
                .frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(QuietDeskText.format("%@：%@", QuietDeskText.text("连接详情"), title))
            .accessibilityValue(status + "，" + traffic)
            .accessibilityIdentifier("连接详情")
        }
    }

    private func section(_ text: String) -> some View {
        Text(QuietDeskText.text(text)).font(.system(size: sectionSize))
            .accessibilityAddTraits(.isHeader).foregroundStyle(MobilePalette.Session.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private enum Effect { case muted, privacy, lock, dim }
    private func effect(_ effect: Effect) -> Binding<Bool> {
        Binding {
            switch effect {
            case .muted: return session.sessionEffects.muted
            case .privacy: return session.sessionEffects.privacy
            case .lock: return session.sessionEffects.lockOnDisconnect
            case .dim: return session.sessionEffects.dimBuiltInDisplay
            }
        } set: { value in
            let state = session.sessionEffects
            session.setSessionEffects(SessionEffectsState(
                muted: effect == .muted ? value : state.muted,
                privacy: effect == .privacy ? value : state.privacy,
                lockOnDisconnect: effect == .lock ? value : state.lockOnDisconnect,
                dimBuiltInDisplay: effect == .dim ? value : state.dimBuiltInDisplay
            ))
        }
    }

    private var canToggleDimBuiltInDisplay: Bool {
        (session.supportsDisplayDimming && session.builtInDisplayDimmable) || session.sessionEffects.dimBuiltInDisplay
    }

    private var dimBuiltInSubtitle: String {
        if !session.supportsDisplayDimming { return "当前被控端不支持" }
        if !session.builtInDisplayDimmable && !session.sessionEffects.dimBuiltInDisplay {
            return "非笔记本、合盖或无可调内屏时不可用"
        }
        return "关闭笔记本内建屏幕背光，锁屏与调度中心同样防窥"
    }

    private var security: some View {
        VStack(spacing: 10) {
            if !session.viewOnly && session.supportsSessionEffects {
                SessionCard {
                    SessionSwitchRow(title: "被控端静音", value: effect(.muted))
                    SessionDivider()
                    SessionSwitchRow(title: "隐私黑屏", value: effect(.privacy))
                    SessionDivider()
                    SessionSwitchRow(
                        title: "笔记本内建屏幕亮度归零",
                        subtitle: dimBuiltInSubtitle,
                        value: effect(.dim),
                        disabled: !canToggleDimBuiltInDisplay
                    )
                    if session.supportsSessionLock {
                        SessionDivider()
                        SessionSwitchRow(title: "断开后自动锁屏", value: effect(.lock))
                    }
                }
            }
            if hasUnlockRow || session.effectiveCanControl {
                SessionCard {
                    if hasUnlockRow {
                        SessionRow(title: "远端锁屏密码解锁", value: session.remoteScreenLocked ? "已锁屏" : nil, chevron: true) {
                            unlockPrompt = true
                        }
                        SessionDivider()
                        SessionSwitchRow(title: "自动解锁", value: Binding {
                            session.autoUnlock != .off
                        } set: { enabled in
                            if enabled { autoUnlockPrompt = true } else { session.disableAutoUnlock() }
                        })
                        if session.autoUnlock != .off {
                            SessionDivider()
                            SessionSwitchRow(title: "不询问直接解锁", value: Binding {
                                session.autoUnlock == .direct
                            } set: { session.setAutoUnlockDirect($0) })
                        }
                        if session.effectiveCanControl { SessionDivider() }
                    }
                    if session.effectiveCanControl {
                        SessionRow(title: "键入密码", chevron: true, action: onPassword)
                    }
                }
            }
        }
    }

    private var permissions: some View {
        let rows: [(String, SessionPermission)] = [
            ("观看画面", .view), ("键鼠控制", .input), ("发送剪贴板", .clipboardToHost),
            ("接收剪贴板", .clipboardToViewer), ("发送文件", .filesToHost), ("接收文件", .filesToViewer),
            ("保存远端截图…", .screenshot), ("录制画面", .recording), ("聊天", .chat), ("系统摘要", .systemSummary), ("电源操作", .power)
        ]
        return VStack(alignment: .leading, spacing: 10) {
            section("远端授权")
            SessionCard {
                ForEach(rows.indices, id: \.self) { index in
                    if index > 0 { SessionDivider() }
                    let row = rows[index]
                    SessionRow(title: row.0, value: session.sessionTools.allows(row.1) ? "已授权" : "未授权")
                }
            }
        }
    }

    private var chat: some View {
        let tools = session.sessionTools
        return VStack(alignment: .leading, spacing: 10) {
            if tools.allows(.chat) {
                SessionCard {
                    SessionSwitchRow(title: "同意会话聊天", value: Binding(
                        get: { tools.localChatConsent },
                        set: { allows in perform { try tools.setChatConsent(allows) } }
                    ))
                    SessionDivider()
                    SessionRow(title: "远端同意", value: tools.peerChatConsent ? "已同意" : "尚未同意")
                }
                if tools.localChatConsent && tools.peerChatConsent {
                    ForEach(tools.transcript) { line in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(line.incoming ? QuietDeskText.text("远端") : QuietDeskText.text("我")).font(.caption)
                                .foregroundStyle(MobilePalette.Session.secondary)
                            Text(verbatim: line.text).font(.body)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    SessionCard {
                        TextField("输入消息", text: $chatDraft)
                            .padding(.horizontal, 14).frame(minHeight: 44)
                        SessionDivider()
                        SessionRow(title: "发送消息") {
                            perform {
                                try tools.sendChat(chatDraft)
                                chatDraft = ""
                            }
                        }
                        .disabled(!(1...1024).contains(chatDraft.utf8.count))
                    }
                }
            } else {
                section("远端未授权聊天")
            }
        }
    }

    private var summary: some View {
        let tools = session.sessionTools
        return VStack(alignment: .leading, spacing: 10) {
            if tools.allows(.systemSummary) {
                SessionCard {
                    SessionRow(title: tools.summaryPending ? "正在请求…" : "获取系统摘要") {
                        perform { try tools.requestSummary() }
                    }.disabled(tools.summaryPending)
                    if case .available(let info) = tools.summary {
                        if let value = info.osVersion {
                            SessionDivider()
                            SessionRow(title: "操作系统", value: value)
                        }
                        if let value = info.architecture {
                            SessionDivider()
                            SessionRow(title: "架构", value: value)
                        }
                        if let value = info.hardwareModel {
                            SessionDivider()
                            SessionRow(title: "硬件型号", value: value)
                        }
                        if let count = info.logicalProcessors {
                            SessionDivider()
                            SessionRow(title: "逻辑处理器", value: "\(count)")
                        }
                        if let memory = info.memoryMiB {
                            SessionDivider()
                            SessionRow(title: "内存", value: "\(memory) MiB")
                        }
                    } else if case .failed(let failure) = tools.summary {
                        SessionDivider()
                        SessionRow(title: failure == .denied ? "远端拒绝提供摘要" : "暂时无法取得摘要")
                    }
                }
            } else {
                section("远端未授权系统摘要")
            }
        }
    }

    private var recording: some View {
        let tools = session.sessionTools
        return VStack(alignment: .leading, spacing: 10) {
            SessionCard {
                SessionRow(title: "录制内容", value: "远端视频")
                if let status = tools.recordingState.label {
                    SessionDivider()
                    SessionRow(title: status)
                }
                if tools.recordingState.canStop {
                    SessionDivider()
                    SessionRow(title: tools.recordingState == .awaitingConsent ? "取消请求" : "停止录制",
                               symbol: "stop.circle") { tools.stopRecording() }
                } else if tools.hasRecording {
                    SessionDivider()
                    SessionRow(title: "请求远端同意录制", symbol: "record.circle") {
                        recordingExportStatus = nil
                        perform { try tools.requestRecording() }
                    }.disabled(!tools.mayRequestRecording)
                }
            }
            if tools.hasRecording && !tools.allows([.view, .recording]) {
                section("远端未授权录制")
            }
            if !tools.recordingURLs.isEmpty {
                SessionCard {
                    SessionRow(title: "导出录制…", symbol: "square.and.arrow.up",
                               value: QuietDeskText.count(tools.recordingURLs.count, key: "%lld 段")) {
                        recordingExportStatus = nil
                        exportingRecordings = true
                    }
                }
            }
            if let recordingExportStatus { section(recordingExportStatus) }
        }
    }

    private func perform(_ action: () throws -> Void) {
        do { try action() } catch { onMessage(error.localizedDescription) }
    }

    func spaceButton(_ title: String, action: RemoteDesktopAction) -> some View {
        Button(title) { session.sendDesktopAction(action) }
            .font(.system(size: detailSize)).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(MobilePalette.Session.segmentTrack, in: RoundedRectangle(cornerRadius: 8))
            .buttonStyle(.plain)
    }

    private var system: some View {
        SessionCard {
            if !session.effectiveCanControl || !session.supportsAnySystemQuickAction {
                SessionRow(title: "电源操作", value: "未授权")
            } else {
                if session.supportsLockScreenAction {
                    SessionRow(title: "锁定桌面", symbol: "lock.fill") { onSystemAction(.lockScreen) }
                }
                if session.supportsRestartSystem {
                    if session.supportsLockScreenAction { SessionDivider() }
                    SessionRow(title: "重启电脑", symbol: "arrow.counterclockwise") { onSystemAction(.restartSystem) }
                }
                if session.supportsShutDownSystem {
                    if session.supportsLockScreenAction || session.supportsRestartSystem { SessionDivider() }
                    SessionRow(title: "关机", symbol: "power") { onSystemAction(.shutDownSystem) }
                }
            }
        }
    }

    private var details: some View {
        SessionCard {
            SessionRow(title: "设备", value: title)
            SessionDivider()
            SessionRow(title: "状态", value: session.isResuming ? "正在恢复画面…" : session.isPaused ? "已暂停" : "已连接")
            SessionDivider()
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                SessionRow(title: "画面用量", value: usage)
            }
            Text(QuietDeskText.text("仅统计收到的编码画面，不含音频、文件与网络开销。"))
                .font(.caption).foregroundStyle(MobilePalette.Session.secondary).padding(.horizontal, 12).padding(.bottom, 8)
            SessionDivider()
            SessionRow(title: "线路", value: session.accountLineLabel ?? session.mediaPathLabel)
            SessionDivider()
            SessionRow(title: "计费方式", value: session.sessionLink.cost)
            if let amount = session.measuredTraffic {
                SessionDivider()
                SessionRow(title: "本线路中继用量", value: amount)
            }
            if let path = session.accountConnectionPathSummary {
                SessionDivider()
                SessionRow(title: QuietDeskText.text("连接方式"), value: path)
            }
            if let reason = session.accountRouteSelectionLabel {
                SessionDivider()
                SessionRow(title: "线路选择", value: reason)
            }
            if session.accountLineLabel != nil {
                SessionDivider()
                SessionRow(title: "媒体", value: session.mediaPathLabel)
            }
            if let rtt = session.roundTripMilliseconds {
                SessionDivider()
                SessionRow(title: "往返延迟", value: String(format: "%.0f ms", rtt))
            }
            if session.hasDecodedVideo {
                SessionDivider()
                SessionRow(title: "视频", value: "\(session.videoWidth) × \(session.videoHeight) · \(session.appliedCodec.displayName)")
            }
        }
    }
}
#endif
