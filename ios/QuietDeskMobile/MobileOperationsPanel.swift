#if os(iOS)
import QuietDeskCore
import SwiftUI

/// Measure only the available desktop, excluding the toolbar and keyboard accessories.
struct SessionPanelPresentation: ViewModifier {
    let landscape: Bool
    let closing: Bool
    let blocked: Bool
    let dismiss: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = false
    @State private var settled = false
    private var interactive: Bool { settled && !closing && !blocked }

    func body(content: Content) -> some View {
        GeometryReader { geometry in
            let size = geometry.size
            let width = landscape ? min(size.width, 390, max(320, size.width * 0.4)) : size.width
            let height = landscape ? size.height : min(size.height, max(320, size.height * 0.4))
            let hidden = !appeared || closing
            Color.clear.contentShape(Rectangle())
                .onTapGesture(perform: dismiss)
                .accessibilityHidden(true)
            content
                .frame(width: width, height: height)
                .clipShape(UnevenRoundedRectangle(topLeadingRadius: 16, bottomLeadingRadius: landscape ? 16 : 0,
                                                  topTrailingRadius: landscape ? 0 : 16))
                .offset(x: hidden && landscape && !reduceMotion ? width : 0,
                        y: hidden && !landscape && !reduceMotion ? height : 0)
                .opacity(hidden ? 0 : 1)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: landscape ? .trailing : .bottom)
                .clipped()
        }
        // Do not expose moving targets. A touch aimed at Exit can otherwise
        // land on Rotate as the buttons slide under the finger.
        .allowsHitTesting(interactive)
        .accessibilityElement(children: interactive ? .contain : .ignore)
        .accessibilityHidden(!interactive)
        .onChange(of: closing, initial: true) { _, closing in
            settled = false
            if closing { appeared = false; return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.20), completionCriteria: .removed) {
                appeared = true
            } completion: {
                settled = appeared
            }
        }
    }
}

struct MobileOperationsPanel: View {
    private enum Page: String {
        case root, display = "显示", resolution = "分辨率", security = "安全", more = "更多"
        case permissions = "会话授权", chat = "聊天", summary = "系统摘要", recording = "本地录制"
        case system = "系统快捷操作", details = "连接详情", clipboard = "剪贴板与文件"
        case relay = "切换线路"

        var parent: Page {
            switch self {
            case .resolution: return .display
            case .clipboard, .permissions, .chat, .summary, .recording: return .more
            default: return .root
            }
        }
    }

    @ObservedObject var session: MobileViewerSession
    @Binding var showVirtualMouse: Bool
    @Binding var showPointerButtons: Bool
    @Binding var shortcutsVisible: Bool
    @Binding var zoomScale: CGFloat
    let onDisconnect: () -> Void
    let onRotate: () -> Void
    let onGameKeys: () -> Void
    let onFullscreen: () -> Void
    let onCompact: () -> Void
    let onPassword: () -> Void
    let onApplications: () -> Void
    let onSystemAction: (RemoteDesktopAction) -> Void
    let onMessage: (String) -> Void
    let onScreenshot: (() -> Void)?

    @State private var page: Page = .root
    @AccessibilityFocusState private var pageHeadingFocused: Bool
    @State private var customBitrate = false
    @State private var sliderIndex = 0.0
    @State private var draggingBitrate = false
    @State private var exportingRecordings = false
    @State private var showingTerminal = false
    @State private var recordingExportStatus: String?
    @State private var chatDraft = ""
    @State private var unlockPrompt = false
    @State private var autoUnlockPrompt = false
    @State private var unlockPassword = ""
    @ScaledMetric(relativeTo: .body) private var headingSize: CGFloat = 16
    @ScaledMetric(relativeTo: .body) private var sectionSize: CGFloat = 14
    @ScaledMetric(relativeTo: .subheadline) private var detailSize: CGFloat = 13
    @ScaledMetric(relativeTo: .caption) private var statusSize: CGFloat = 12
    @ScaledMetric(relativeTo: .footnote) private var captionSize: CGFloat = 12
    private let bitrates = [1, 2, 3, 4, 5, 6, 8, 10, 12, 15, 20, 25, 30, 40, 50, 60]
    private let presets = [4, 8, 15, 30]
    private let rates = [15, 30, 60, 120]
    private let edges = [1280, 1920, 2560, 3840, StreamSettings.nativeLongestEdge]

    private var title: String { session.hostName.isEmpty ? QuietDeskText.text("远程桌面") : session.hostName }
    private var hasUnlockRow: Bool { !session.remoteApplications.scoped && session.supportsSessionUnlock && session.effectiveCanControl }
    private var hasSecurityPage: Bool {
        (!session.viewOnly && session.supportsSessionEffects) || hasUnlockRow || session.effectiveCanControl
    }
    private var status: String {
        var result = QuietDeskText.text(session.mediaPathLabel)
        if let rtt = session.roundTripMilliseconds { result += " · \(String(format: "%.0f ms", rtt))" }
        if !session.effectiveCanControl { result += " · " + QuietDeskText.text("仅观看") }
        return result
    }

    var body: some View {
        VStack(spacing: 0) {
            if page != .root {
                HStack {
                    Button { page = page.parent } label: {
                        Image(systemName: "chevron.left").frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain).accessibilityLabel(QuietDeskText.text("返回"))
                        .keyboardShortcut(.cancelAction)
                    Text(QuietDeskText.text(page.rawValue)).font(.system(size: headingSize))
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityFocused($pageHeadingFocused)
                        .frame(maxWidth: .infinity)
                    Color.clear.frame(width: 44, height: 44).accessibilityHidden(true)
                }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    switch page {
                    case .root: root
                    case .display: display
                    case .resolution: resolution
                    case .security: security
                    case .more: more
                    case .system: system
                    case .details: details
                    case .relay:
                        if let current = session.switchablePlatformNode {
                            MobileRelayNodePage(session: session, current: current).id(current)
                        } else {
                            Text("当前会话无法切换平台中继节点。")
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
        .onChange(of: page) { _, next in pageHeadingFocused = next != .root }
        .background(.black.opacity(0.25))
        .background(.regularMaterial)
        .contentShape(Rectangle())
        .onChange(of: session.sessionTools.allows(.chat)) { _, allowed in
            if !allowed { chatDraft = "" }
        }
        .onAppear {
            customBitrate = !presets.contains(session.appliedSettings.megabits)
            sliderIndex = bitrateIndex(session.appliedSettings.megabits)
        }
        .onChange(of: session.appliedSettings.megabits) { _, value in
            sliderIndex = bitrateIndex(value)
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
            let traffic = usage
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

    private var quickActions: [SessionTile] {
        var actions = [
            SessionTile(title: "退出远控", symbol: "rectangle.portrait.and.arrow.right", action: onDisconnect),
            SessionTile(title: "旋转屏幕", symbol: "rotate.right", action: onRotate)
        ]
        if session.supportsRemoteAudio {
            let enabled = session.remoteAudioEnabled || session.remoteAudioPending
            actions.append(SessionTile(title: "声音", symbol: enabled ? "speaker.wave.2.fill" : "speaker.slash",
                                       selected: enabled) {
                session.setRemoteAudioEnabled(!(session.remoteAudioEnabled || session.remoteAudioPending))
            })
        }
        if session.canControl {
            actions.append(SessionTile(title: "仅观看", symbol: "eye", selected: session.viewOnly) {
                session.viewOnly.toggle()
            })
        }
        actions.append(SessionTile(title: "小窗", symbol: "pip.enter", action: onCompact))
        actions.append(SessionTile(title: "全屏", symbol: "arrow.up.left.and.arrow.down.right", action: onFullscreen))
        if session.effectiveCanControl {
            actions.append(SessionTile(title: "游戏触屏键位", symbol: "gamecontroller", action: onGameKeys))
        }
        return actions
    }

    private var root: some View {
        VStack(alignment: .leading, spacing: 12) {
            connectionSummary
            SessionQuickActions(actions: quickActions)
            if session.effectiveCanControl {
                SessionCard {
                    SessionSegments(labels: ["屏幕触控", "鼠标指针"], selected: session.touchMode == .directTouch ? 0 : 1) {
                        session.touchMode = $0 == 0 ? .directTouch : .trackpad
                    }
                    .padding(.horizontal, 7).padding(.top, 7)
                    if session.touchMode == .directTouch {
                        SessionSwitchRow(title: "虚拟鼠标", value: $showVirtualMouse)
                    } else {
                        SessionSwitchRow(title: "显示鼠标按键", value: $showPointerButtons)
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel(QuietDeskText.text("输入方式"))
            }
            section("会话设置")
            SessionCard {
                if session.remoteApplications.available {
                    SessionRow(title: "远程应用", symbol: "macwindow.on.rectangle",
                               value: session.remoteApplications.selection?.name ?? "", chevron: true,
                               action: onApplications)
                        .disabled(session.remoteApplications.busy)
                    SessionDivider()
                }
                if let current = session.switchablePlatformNode {
                    SessionRow(title: "切换线路", symbol: "arrow.triangle.swap", value: current, chevron: true) { page = .relay }
                    SessionDivider()
                }
                if session.hostSupportsLiveSettings || !session.displays.isEmpty {
                    SessionRow(title: "显示", symbol: "display", chevron: true) { page = .display }
                    SessionDivider()
                }
                if hasSecurityPage {
                    SessionRow(title: "安全", symbol: "lock.shield", chevron: true) { page = .security }
                    SessionDivider()
                }
                SessionRow(title: "更多", symbol: "square.grid.2x2", chevron: true) { page = .more }
            }
            if session.effectiveCanControl && session.supportsAnySystemQuickAction {
                SessionCard {
                    SessionRow(title: "系统快捷操作", symbol: "power", chevron: true) { page = .system }
                }
            }
        }
    }

    private func section(_ text: String) -> some View {
        Text(QuietDeskText.text(text)).font(.system(size: sectionSize))
            .accessibilityAddTraits(.isHeader).foregroundStyle(MobilePalette.Session.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var display: some View {
        VStack(alignment: .leading, spacing: 10) {
            if session.hostSupportsLiveSettings {
                section("帧率与画面")
                SessionCard {
                    SessionSegments(labels: rates.map { QuietDeskText.count($0, key: "%lld 帧") },
                                    selected: rates.firstIndex(of: session.appliedSettings.framesPerSecond) ?? -1) {
                        quality(fps: rates[$0])
                    }
                    .padding(5)
                }
                SessionCard {
                    SessionSegments(labels: ["预设画质", "自定义码率"], selected: customBitrate ? 1 : 0) {
                        customBitrate = $0 == 1
                    }.padding(5)
                    if customBitrate {
                        HStack {
                            SessionBitrateSlider(values: bitrates, current: session.appliedSettings.megabits,
                                                 index: $sliderIndex, editing: $draggingBitrate) {
                                quality(mbps: $0)
                            }
                            Text(draggingBitrate ? "\(bitrates[Int(sliderIndex)]) Mbps" : session.appliedSettings.bitrateLabel)
                                .font(.system(size: captionSize))
                        }
                        .padding(.horizontal, 14).frame(minHeight: 44)
                    } else {
                        SessionSegments(labels: ["流畅\n4M", "高清\n8M", "超清\n15M", "原画\n30M"],
                                        selected: presets.firstIndex(of: session.appliedSettings.megabits) ?? -1,
                                        height: 58) {
                            let mbps = presets[$0]
                            quality(mbps: mbps, presetID: "mobile.bitrate.\(mbps)m")
                        }
                            .padding(.horizontal, 5).padding(.bottom, 5)
                    }
                }
                let usage = Int((Double(session.appliedSettings.videoKbps) * 60 * 1_000 / 8).rounded())
                Text(QuietDeskText.format("使用流量时，预估消耗：约 %@/分钟",
                                          Int64(usage).formatted(.byteCount(style: .decimal))))
                    .font(.system(size: captionSize)).foregroundStyle(MobilePalette.Session.secondary)
                if session.supportsHEVC && VideoDecoder.hardwareHEVCAvailable {
                    SessionCard {
                        SessionRow(title: "视频编码", value: session.appliedCodec.displayName)
                        SessionSegments(labels: ["H.264", "HEVC"], selected: session.appliedCodec == .av1 ? -1 : (session.appliedCodec == .hevc ? 1 : 0)) {
                            quality(codec: $0 == 0 ? .h264 : .hevc)
                        }.padding(.horizontal, 7).padding(.bottom, 7)
                        if session.appliedCodec == .hevc && session.supportsHEVC444 && VideoDecoder.hardwareHEVC444Available {
                            SessionDivider()
                            SessionSwitchRow(title: "HEVC 4:4:4 真彩", value: Binding(
                                get: { session.appliedChroma == .yuv444 },
                                set: { quality(chroma: $0 ? .yuv444 : .yuv420) }
                            ))
                        }
                    }
                }
            }
            if !session.remoteApplications.scoped && !session.displays.isEmpty || session.hostSupportsLiveSettings {
                section("多显示屏管理")
                SessionCard {
                    ForEach(Array((session.remoteApplications.scoped ? [] : session.displays).enumerated()), id: \.element.id) { index, display in
                        if index > 0 { SessionDivider() }
                        SessionRadioRow(title: QuietDeskText.format("显示屏 %lld（%@）", Int64(index + 1), display.name),
                                        selected: display.id == session.selectedDisplayID) {
                            session.selectDisplay(display.id)
                        }
                    }
                    if session.hostSupportsLiveSettings {
                        if !session.remoteApplications.scoped && !session.displays.isEmpty { SessionDivider() }
                        SessionRow(title: "分辨率", value: "\(session.videoWidth) × \(session.videoHeight)", chevron: true) {
                            page = .resolution
                        }
                    }
                }
            }
        }
    }

    private var resolution: some View {
        VStack(alignment: .leading, spacing: 10) {
            section("画面最长边（像素）")
            SessionCard {
                ForEach(edges.indices, id: \.self) { index in
                    if index > 0 { SessionDivider() }
                    SessionRadioRow(title: index == edges.count - 1 ? "原分辨率" : "\(edges[index])",
                                    selected: session.appliedSettings.longestEdge == edges[index]) {
                        quality(edge: edges[index])
                        page = .display
                    }
                }
            }
        }
    }

    private func quality(edge: Int? = nil, fps: Int? = nil, mbps: Int? = nil,
                         codec: VideoCodec? = nil, chroma: VideoChromaSubsampling? = nil, presetID: String? = nil) {
        let current = session.desiredSettings
        do {
            try session.chooseQuality(
                settings: StreamSettings(longestEdge: edge ?? current.longestEdge,
                                         framesPerSecond: fps ?? current.framesPerSecond,
                                         megabits: mbps ?? current.megabits),
                codec: codec ?? session.desiredCodec,
                chroma: chroma ?? (codec == .h264 ? .yuv420 : session.desiredChroma),
                presetID: presetID
            )
        } catch { onMessage(error.localizedDescription) }
    }

    private func bitrateIndex(_ value: Int) -> Double {
        Double(bitrates.indices.min(by: { abs(bitrates[$0] - value) < abs(bitrates[$1] - value) }) ?? 0)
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

    private var more: some View {
        VStack(spacing: 10) {
            SessionCard {
                if session.supportsClipboardSync {
                    SessionRow(title: "剪贴板与文件", chevron: true) { page = .clipboard }
                    SessionDivider()
                }
                if session.canSwitchInputSource {
                    SessionRow(title: "切换远端输入源") { session.sendInputAction(.switchInputSource) }
                    SessionDivider()
                }
                if zoomScale > 1.02 {
                    SessionRow(title: "重置画面缩放") { zoomScale = 1 }
                    SessionDivider()
                }
                SessionSwitchRow(title: "快捷键栏", value: $shortcutsVisible)
            }
            if session.sessionTools.snapshot != nil {
                SessionCard {
                    SessionRow(title: "会话授权", symbol: "checkmark.shield", chevron: true) { page = .permissions }
                    if session.canUseTerminal {
                        SessionDivider()
                        SessionRow(title: "终端会话", symbol: "terminal", chevron: true) {
                            session.releaseAllInputs()
                            showingTerminal = true
                        }
                    }
                    if session.sessionTools.hasChat {
                        SessionDivider()
                        SessionRow(title: "聊天", symbol: "bubble.left.and.bubble.right", chevron: true) { page = .chat }
                    }
                    if session.sessionTools.hasSummary {
                        SessionDivider()
                        SessionRow(title: "系统摘要", symbol: "desktopcomputer", chevron: true) { page = .summary }
                    }
                }
            }
            if session.sessionTools.hasRecording || !session.sessionTools.recordingURLs.isEmpty {
                SessionCard {
                    SessionRow(title: "本地录制", symbol: "record.circle", chevron: true) { page = .recording }
                }
            }
            if session.effectiveCanControl && session.supportsDesktopActions {
                SessionCard {
                    SessionRow(title: "远端桌面空间")
                    HStack(spacing: 8) {
                        spaceButton(QuietDeskText.text("上一空间"), action: .previousSpace)
                        spaceButton(session.usesWindowsKeyboard ? QuietDeskText.text("窗口总览") : QuietDeskText.text("调度中心"), action: .missionControl)
                        spaceButton(QuietDeskText.text("下一空间"), action: .nextSpace)
                    }.padding(.horizontal, 12).padding(.bottom, 12)
                }
            }
        }
    }

    private var permissions: some View {
        let rows: [(String, SessionPermission)] = [
            ("观看画面", .view), ("键鼠控制", .input), ("发送剪贴板", .clipboardToHost),
            ("接收剪贴板", .clipboardToViewer), ("发送文件", .filesToHost), ("接收文件", .filesToViewer),
            ("录制画面", .recording), ("聊天", .chat), ("系统摘要", .systemSummary), ("电源操作", .power)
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

    private func spaceButton(_ title: String, action: RemoteDesktopAction) -> some View {
        Button(title) { session.sendDesktopAction(action) }
            .font(.system(size: detailSize)).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(MobilePalette.Session.segmentTrack, in: RoundedRectangle(cornerRadius: 8))
            .buttonStyle(.plain)
    }

    private var system: some View {
        SessionCard {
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

    private var details: some View {
        SessionCard {
            SessionRow(title: "设备", value: title)
            SessionDivider()
            SessionRow(title: "状态", value: session.isResuming ? "正在恢复画面…" : session.isPaused ? "已暂停" : "已连接")
            SessionDivider()
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                SessionRow(title: "画面用量", value: usage)
            }
            Text("仅统计收到的编码画面，不含音频、文件与网络开销。")
                .font(.caption).foregroundStyle(MobilePalette.Session.secondary).padding(.horizontal, 12).padding(.bottom, 8)
            SessionDivider()
            SessionRow(title: "线路", value: session.accountLineLabel ?? session.mediaPathLabel)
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
            if let onScreenshot {
                SessionDivider()
                SessionRow(title: "保存远端截图…", symbol: "camera", action: onScreenshot)
            }
            if session.canSaveIDConnection {
                SessionDivider()
                SessionRow(title: "保存设备", symbol: "bookmark") {
                    do {
                        try session.saveIDConnection()
                        onMessage("设备已保存")
                    } catch {
                        onMessage(error.localizedDescription)
                    }
                }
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

private struct MobileRelayNodePage: View {
    @ObservedObject var session: MobileViewerSession
    let current: String
    @State private var nodes: [AccountIDConnection.RelayNode]?
    @State private var refresh = 0
    @State private var pending: String?
    @State private var failure: String?
    @State private var challenge: String?
    @State private var askPIN = false
    @State private var incorrect = false
    @State private var pin = ""

    var body: some View {
        Text("仅切换本次会话的平台中继节点，切换时画面会短暂中断。")
            .font(.footnote).foregroundStyle(MobilePalette.Session.secondary)
        SessionCard {
            SessionRow(title: "当前节点", value: nodes?.first { $0.id == current }?.title ?? current)
            if let pending {
                SessionDivider()
                SessionRow(title: "正在准备 \(pending)…", value: "取消") { self.pending = nil }
            } else if let nodes {
                ForEach(nodes.filter { $0.id != current }) { node in
                    SessionDivider()
                    SessionRow(title: node.title, value: "切换") { pending = node.id }
                }
                if !nodes.contains(where: { $0.id != current }) {
                    SessionDivider()
                    SessionRow(title: "暂无其他可用节点")
                }
            } else if failure == nil {
                ProgressView("正在获取节点…").padding()
            }
        }
        .task(id: refresh) {
            failure = nil
            nodes = nil
            do {
                let options = try await session.relayNodeOptions()
                if !Task.isCancelled { nodes = options }
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
        .task(id: pending) {
            guard let node = pending else { return }
            let input = pin
            pin = ""
            failure = nil
            do {
                try await session.switchPlatformRelay(to: node, unattendedPIN: input)
            } catch {
                guard !Task.isCancelled, pending == node else { return }
                pending = nil
                if let request = error as? MobileUnattendedPINRequired {
                    challenge = node
                    incorrect = request.incorrect
                    askPIN = true
                } else {
                    failure = "未切换，仍使用 \(current)。\(error.localizedDescription)"
                }
            }
        }
        .alert(incorrect ? "无人值守密码有误" : "需要无人值守密码", isPresented: $askPIN) {
            SecureField("无人值守密码", text: $pin)
            Button("取消", role: .cancel) { pin = ""; challenge = nil }
            Button("继续") { pending = challenge; challenge = nil }.disabled(pin.isEmpty)
        }
        if let failure { Text(verbatim: failure).font(.footnote) }
        if pending == nil {
            Button("刷新节点") { refresh += 1 }.frame(minHeight: 44)
        }
    }
}
#endif
