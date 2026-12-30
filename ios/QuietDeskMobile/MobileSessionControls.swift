#if os(iOS)
import QuietDeskCore
import SwiftUI

enum MobileOperationGroup: String, CaseIterable {
    case quick = "快捷控制", media = "显示与声音", input = "输入与键鼠", tools = "工具与系统"

    var symbol: String {
        switch self {
        case .quick: "bolt.fill"
        case .media: "speaker.wave.2.fill"
        case .input: "cursorarrow"
        case .tools: "wrench.and.screwdriver.fill"
        }
    }
}

extension MobileOperationsPanel {
    var root: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(MobileOperationGroup.allCases, id: \.self) { group in
                VStack(alignment: .leading, spacing: 0) {
                    Label(QuietDeskText.text(group.rawValue), systemImage: group.symbol)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(MobilePalette.Session.label, Color(red: 0.50, green: 0.72, blue: 1))
                        .accessibilityAddTraits(.isHeader)
                        .padding(.horizontal, 14).padding(.vertical, 12)
                    switch group {
                    case .quick: quick
                    case .media: media
                    case .input: input
                    case .tools: tools
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(MobilePalette.Session.segmentTrack, in: RoundedRectangle(cornerRadius: 16))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(.white.opacity(0.08), lineWidth: 1))
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("session-" + group.rawValue)
            }
        }
    }

    @ViewBuilder private var quick: some View {
        SessionQuickActions(actions: [
            SessionTile(title: "旋转屏幕", symbol: "rotate.right", action: onRotate),
            SessionTile(title: "小窗", symbol: "pip.enter", action: onCompact),
            SessionTile(title: "全屏", symbol: "arrow.up.left.and.arrow.down.right", action: onFullscreen),
            SessionTile(title: "断开", symbol: "rectangle.portrait.and.arrow.right", action: onDisconnect)
        ]).padding(.horizontal, 10).padding(.bottom, 10)
        if let current = session.relayMenuScope?.current {
            SessionDivider()
            SessionRow(title: "切换中继节点", symbol: "arrow.triangle.swap", value: session.currentRelayName ?? current,
                       chevron: true) { page = .relay }
        }
        if session.canControl && session.permitsSessionOperation(.input) {
            SessionDivider()
            SessionSwitchRow(title: "仅观看", value: $session.viewOnly,
                             disabled: !session.viewOnly && !session.effectiveCanControl)
        }
    }

    @ViewBuilder private var media: some View {
        let picture = session.hostSupportsLiveSettings || !session.remoteApplications.scoped && !session.displays.isEmpty
        let listen = session.collaboration.supportsReceivingTalk() && session.sessionTools.allows([.view, .talkToViewer])
        if picture {
            SessionDivider()
            SessionRow(title: "画质与显示器", symbol: "display",
                       value: session.hasDecodedVideo ? "\(session.videoWidth) × \(session.videoHeight) · \(session.appliedCodec.displayName)" : nil,
                       chevron: true) { page = .display }
        }
        if session.supportsRemoteAudio {
            SessionDivider()
            SessionSwitchRow(title: "播放远端声音", subtitle: session.remoteAudioPending ? "等待远端确认…" : nil,
                             value: Binding(get: { session.remoteAudioEnabled },
                                            set: session.setRemoteAudioEnabled), disabled: session.remoteAudioPending)
        }
        if listen {
            SessionDivider()
            SessionSwitchRow(title: "收听对讲", value: Binding(get: { session.pushToTalk.listening }, set: { enabled in
                if session.pushToTalk.listening != enabled { session.toggleCollaborationListening() }
            }))
        }
        if zoomScale > 1.02 {
            SessionDivider()
            SessionRow(title: "重置画面缩放", symbol: "arrow.down.right.and.arrow.up.left") { zoomScale = 1 }
        } else if !picture && !session.supportsRemoteAudio && !listen {
            SessionRow(title: "对端未开放画质或声音控制。", symbol: "speaker.slash")
        }
    }

    @ViewBuilder private var input: some View {
        if session.effectiveCanControl {
            SessionSegments(labels: ["屏幕触控", "鼠标指针"], selected: session.touchMode == .directTouch ? 0 : 1) {
                session.touchMode = $0 == 0 ? .directTouch : .trackpad
                session.selectCollaborationMode(.mouse)
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .background(MobilePalette.Session.card, in: RoundedRectangle(cornerRadius: 10))
            .padding(.horizontal, 10)
            if session.touchMode == .directTouch {
                SessionSwitchRow(title: "虚拟鼠标", value: $showVirtualMouse)
            } else {
                SessionSwitchRow(title: "显示鼠标按键", value: $showPointerButtons)
            }
            SessionDivider()
            SessionRow(title: "屏幕键盘", symbol: "keyboard", action: onKeyboard)
            SessionDivider()
            SessionSwitchRow(title: "快捷键栏", value: $shortcutsVisible)
            if session.canSwitchInputSource {
                SessionDivider()
                SessionRow(title: "切换远端输入源", symbol: "globe") { session.sendInputAction(.switchInputSource) }
            }
            if session.gameKeyProfileID != nil {
                SessionDivider()
                SessionRow(title: "游戏触屏键位", symbol: "gamecontroller", value: gameKeysActive ? "已开启" : nil,
                           chevron: true, action: onGameKeys)
            }
        } else {
            if session.isPaused || session.isResuming {
                SessionRow(title: "画面暂停或恢复中 · 暂不发送键盘鼠标", symbol: "pause.circle")
            } else if !session.hasPresentedDesktop && session.assistanceInput == nil {
                SessionRow(title: "等待画面", symbol: "display")
            } else {
                SessionRow(title: session.viewOnly ? "仅观看" : "当前没有控制权限，可继续观看。", symbol: "eye")
            }
        }
    }

    @ViewBuilder private var tools: some View {
        let capabilities = session.sessionTools
        if session.canSaveDevice {
            SessionDivider()
            SessionRow(title: "保存设备", symbol: "bookmark", value: session.unsavedDirectoryDevice != nil ? "仅设备 ID" : nil) {
                do {
                    try session.saveDevice()
                    onMessage(QuietDeskText.text("设备已保存"))
                } catch { onMessage(error.localizedDescription) }
            }
        }
        if session.remoteApplications.available {
            SessionDivider()
            SessionRow(title: "远程应用", symbol: "macwindow.on.rectangle",
                       value: session.remoteApplications.selection?.name, chevron: true, action: onApplications)
                .disabled(session.remoteApplications.busy)
        }
        if session.collaboration.allows(.annotation) {
            SessionDivider()
            SessionSwitchRow(title: "标注", value: Binding(
                get: { session.collaboration.mode == .annotation },
                set: { enabled in
                    session.selectCollaborationMode(enabled ? .annotation : .mouse)
                    if enabled { onDismiss() }
                }))
            if session.collaboration.mode == .annotation {
                SessionDivider()
                SessionRow(title: "清除我的标注", symbol: "eraser") { session.collaboration.clearInk() }
            }
        }
        if session.canUseTerminal {
            SessionDivider()
            SessionRow(title: "终端会话", symbol: "terminal", chevron: true) {
                session.releaseAllInputs()
                showingTerminal = true
            }
        }
        if #available(iOS 17.4, *), let host = session.hostPlatform, ["macos", "windows", "linux"].contains(host),
           capabilities.snapshot != nil, session.assistanceInput == nil {
            SessionDivider()
            let reason = capabilities.allows([.view, .screenshot]) ? "画面暂不可用" : "未授权"
            SessionRow(title: "保存远端截图…", symbol: "camera", value: onScreenshot == nil ? reason : nil, action: onScreenshot)
                .disabled(onScreenshot == nil)
        }
        if capabilities.hasRecording || !capabilities.recordingURLs.isEmpty {
            SessionDivider()
            SessionRow(title: "本地录制", symbol: "record.circle", value: capabilities.recordingState.label,
                       chevron: true) { page = .recording }
        }
        if capabilities.hasChat {
            SessionDivider()
            SessionRow(title: "会话聊天", symbol: "bubble.left.and.bubble.right", chevron: true) { page = .chat }
        }
        if session.supportsClipboardSync {
            SessionDivider()
            SessionRow(title: "剪贴板与文件", symbol: "doc.on.clipboard",
                       value: session.savedFileURLs.isEmpty ? nil : QuietDeskText.count(session.savedFileURLs.count, key: "%lld 项"),
                       chevron: true) { page = .clipboard }
        }
        if capabilities.hasSummary {
            SessionDivider()
            SessionRow(title: "系统摘要", symbol: "desktopcomputer", chevron: true) { page = .summary }
        }
        if capabilities.snapshot != nil {
            SessionDivider()
            SessionRow(title: "会话授权", symbol: "checkmark.shield", chevron: true) { page = .permissions }
        }
        if hasSecurityPage {
            SessionDivider()
            SessionRow(title: "安全", symbol: "lock.shield", chevron: true) { page = .security }
        }
        if session.effectiveCanControl && session.supportsAnySystemQuickAction {
            SessionDivider()
            SessionRow(title: "系统快捷操作", symbol: "power", chevron: true) { page = .system }
        }
        if session.effectiveCanControl && !session.remoteApplications.scoped && session.supportsDesktopActions {
            SessionDivider()
            SessionRow(title: "远端桌面空间", symbol: "rectangle.3.group")
            HStack(spacing: 8) {
                spaceButton(QuietDeskText.text("上一空间"), action: .previousSpace)
                spaceButton(session.usesWindowsKeyboard ? QuietDeskText.text("窗口总览") : QuietDeskText.text("调度中心"), action: .missionControl)
                spaceButton(QuietDeskText.text("下一空间"), action: .nextSpace)
            }.padding(.horizontal, 12).padding(.bottom, 12)
        }
        SessionDivider()
        SessionRow(title: "连接详情", symbol: "info.circle", chevron: true) { page = .details }
    }
}
#endif
