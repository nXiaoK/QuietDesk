import AppKit
import QuietDeskCore
import SwiftUI

struct RelayPeerAssistPicker: View {
    @ObservedObject var model: DeskModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("中继打洞")
                    .font(.system(size: 12.5))
                    .foregroundStyle(DeskPalette.ink)
                Spacer()
                Picker("中继打洞", selection: $model.relayPeerAssist) {
                    ForEach(RelayPeerAssistMode.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(width: 146)
            }
            Text(summary)
                .font(.caption)
                .foregroundStyle(DeskPalette.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if model.connected, !model.relayPeerStatus.isEmpty {
                Text(model.relayPeerStatus)
                    .font(.caption)
                    .foregroundStyle(DeskPalette.secondary)
            }
        }
    }

    private var summary: String {
        switch model.relayPeerAssist {
        case .automatic:
            return "自动/开启：已配对的两台 Mac 会看到彼此网络地址；仅视频尝试直连。"
        case .on:
            return "打通后视频始终走 P2P，P2P 中断时立即回到中继；两台 Mac 会看到彼此网络地址。"
        case .off:
            return "关闭不交换地址，视频始终经中继；改出关闭状态需下次连接生效。"
        }
    }
}

/// Chooses the relay node for the next connection; automatic uses the node with the best measured connection.
struct RelayNodePicker: View {
    @ObservedObject var model: DeskModel

    var body: some View {
        if model.relayNodes.count > 1 {
            HStack(spacing: 10) {
                Picker("中继节点", selection: $model.relayNodeChoice) {
                    Text(automaticTitle).tag("")
                    ForEach(model.relayNodes, id: \.self) { node in Text(title(node)).tag(node) }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: .infinity, alignment: .leading)

                Button(model.relayProbing ? "检测中…" : "检测") { model.measureRelayNodes() }
                    .buttonStyle(DeskButtonStyle(.quiet))
                    .disabled(model.relayProbing)
                    .help("测量节点连接延迟，并查询版本及支持的能力")
            }
            .onAppear { model.measureRelayNodesIfStale() }
        } else {
            Text(model.relayNodes.first.map(title) ?? "尚未添加中继节点")
                .font(.system(size: 13))
                .foregroundStyle(DeskPalette.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(model.relayNodes.first ?? "")
        }
    }

    private var automaticTitle: String {
        let best = model.relayNodes.min { (score($0) ?? .infinity) < (score($1) ?? .infinity) }
        guard let best, score(best) != nil else { return "自动选择最快节点" }
        return "自动 · 当前最快 \(title(best))"
    }

    private func score(_ node: String) -> Double? { model.relayNodeMeasurements[node]?.score }

    private func title(_ node: String) -> String {
        let name = model.relayNodeDisplayName(node)
        return RelayNodeLabel.latency(model.relayNodeMeasurements[node]).map { "\(name) · \($0)" } ?? name
    }
}

private extension DeskModel {
    var systemShortcutPreferenceDetail: String {
        if keyboardShortcutOverride == false { return "此设备已设为在本机执行，可在「键盘与快捷键」中更改。" }
        if keyboardShortcutOverride == true { return "此设备已单独设为转发给远端。" }
        return "开启后，点按远程画面可转发 ⌘Tab 等组合键。需要本机的辅助功能和输入监控权限。"
    }
}

private struct ConnectionOptionsSections: View {
    @ObservedObject var model: DeskModel
    let section: SessionOptionSection
    let openShortcuts: () -> Void
    @AppStorage("fullScreenToolbarAlwaysVisible") private var fullScreenToolbarAlwaysVisible = true
    @AppStorage("fullScreenToolbarEdge") private var fullScreenToolbarEdgeRaw = FullScreenToolbarEdge.top.rawValue

    var body: some View {
        Group {
            switch section {
            case .display: displayAndSoundBlock
            case .input: inputBlock
            case .connection: connectionBlock
            }
        }
        .toggleStyle(.switch)
        .controlSize(.small)
        .tint(DeskPalette.accent)
    }

    private var displayAndSoundBlock: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                SessionQualitySection(model: model, compact: true)
                Divider()

                HStack(spacing: 8) {
                    Text("画面缩放")
                        .foregroundStyle(DeskPalette.ink)
                    Spacer(minLength: 4)
                    Picker("画面显示", selection: $model.canvasScalingMode) {
                        ForEach(RemoteCanvasScalingMode.allCases, id: \.self) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(width: 152, alignment: .trailing)
                }
            }
            .padding(.bottom, 2)

            displayToggles
                .padding(.horizontal, 10)
                .background(DeskPalette.subtleFill, in: RoundedRectangle(cornerRadius: 8))
                .padding(.top, 6)
            scopeNote("画质随此连接保存。窗口缩放与工具条设置对所有连接生效。")
        }
    }

    private var displayToggles: some View {
        VStack(alignment: .leading, spacing: 0) {
            compactToggleRow(
                "窗口贴合画面比例",
                detail: model.canvasScalingMode == .fitWindow ? "连接后和拖动窗口边缘后，窗口取远端画面的形状" : "“原始比例 1:1”下不调整窗口",
                isOn: $model.windowFollowsPicture,
                disabled: model.canvasScalingMode != .fitWindow
            )
            Divider()
            compactToggleRow(
                "全屏始终开启工具条",
                detail: "可拖到屏幕四边，关闭后贴边悬停唤出。",
                isOn: $fullScreenToolbarAlwaysVisible
            )
            HStack(spacing: 8) {
                Text("工具条贴合边缘")
                    .font(.system(size: 12))
                    .foregroundStyle(DeskPalette.secondary)
                Spacer(minLength: 4)
                Picker("工具条贴合边缘", selection: Binding(
                    get: { FullScreenToolbarEdge(rawValue: fullScreenToolbarEdgeRaw) ?? .top },
                    set: { fullScreenToolbarEdgeRaw = $0.rawValue }
                )) {
                    ForEach(FullScreenToolbarEdge.allCases, id: \.self) { edge in
                        Text(edge.title).tag(edge)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(width: 140)
            }
            .padding(.bottom, 8)
            Divider()
            compactToggleRow("全屏固定线路浮卡", isOn: $model.showFullScreenStatistics)
            if model.showFullScreenStatistics {
                FullScreenStatusSettings(model: model)
                    .padding(.bottom, 8)
            }
        }
    }

    private var inputBlock: some View {
        VStack(alignment: .leading, spacing: 0) {
            compactToggleRow(
                "本机仅观看防误触",
                detail: model.viewerViewOnlyLock ? "已锁定键鼠发送，画面照常播放" : nil,
                isOn: Binding(get: { model.viewerViewOnlyLock }, set: { model.setViewerViewOnlyLock($0) })
            )
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                compactToggleRow(
                    "发送系统快捷键到被控端",
                    detail: model.missingShortcutPermission?.shortcutStatus ?? model.systemShortcutPreferenceDetail,
                    isOn: $model.sendSystemShortcutsToRemote
                )
                HStack(spacing: 8) {
                    if let missing = model.missingShortcutPermission {
                        Button("打开\(missing.title)设置…", action: model.openMissingShortcutPermission)
                            .buttonStyle(DeskButtonStyle(.quiet, compact: true))
                    } else if !model.shortcutPreferences.localExceptions.isEmpty {
                        Text("已配置 \(model.shortcutPreferences.localExceptions.count) 项例外")
                            .font(.caption)
                            .foregroundStyle(DeskPalette.secondary)
                    }
                    Spacer(minLength: 4)
                    Button("配置快捷键") {
                        model.releaseControlForLocalUI()
                        openShortcuts()
                    }
                    .buttonStyle(DeskButtonStyle(.secondary, compact: true))
                }
                .padding(.bottom, 6)
            }
            Divider()
            compactToggleRow(
                "本地即时光标",
                detail: model.connected && !model.supportsIndependentCursor ? "旧端不支持独立光标" : nil,
                isOn: $model.lowLatencyCursorEnabled,
                disabled: model.connected && !model.supportsIndependentCursor
            )
            Group {
                Divider()
                compactToggleRow(
                    "相对鼠标 · 3D 视角",
                    detail: model.relativeMouseCaptured ? "已锁定 · 按 ⌃⌥Esc 释放" : nil,
                    isOn: Binding(get: { model.relativeMouseEnabled }, set: model.setRelativeMouseEnabled),
                    disabled: !model.connected || model.viewerApplications.scoped || !model.supportsRelativeMouse || !model.effectiveViewerCanControl
                )
            }
            Divider()
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("相对鼠标灵敏度")
                        .font(.system(size: 12.5))
                        .foregroundStyle(DeskPalette.ink)
                    Text("同时用于仅键鼠控制")
                        .font(.system(size: 11))
                        .foregroundStyle(DeskPalette.secondary)
                }
                Spacer(minLength: 8)
                Slider(value: $model.relativeMouseSensitivity, in: RelativeMouseSensitivity.range, step: 0.05)
                    .frame(width: 120)
                    .accessibilityLabel("相对鼠标灵敏度")
                Text("\(Int((model.relativeMouseSensitivity * 100).rounded()))%")
                    .font(.system(size: 12.5))
                    .monospacedDigit()
                    .frame(width: 44, alignment: .trailing)
            }
            .padding(.vertical, 6)
            if model.connected {
                Divider()
                HStack {
                    Text("触控板手势")
                        .foregroundStyle(DeskPalette.ink)
                    Spacer()
                    Text(model.supportsTrackpadGestures ? "缩放 / 旋转已就绪" : "旧端不支持")
                        .font(.system(size: 12))
                        .foregroundStyle(DeskPalette.secondary)
                }
                .padding(.vertical, 9)

            }
            Divider()
            compactToggleRow("Caps Lock 同步", detail: model.sessionToolsPresentation.keyboardSummary,
                             isOn: Binding(get: { model.capsLockEnabled }, set: model.setCapsLockEnabled))
            if model.supportsInputOnly {
                compactToggleRow("仅键鼠控制", detail: model.inputOnlyUnavailableReason,
                                 isOn: Binding(get: { model.inputOnlyActive }, set: model.setInputOnlyEnabled),
                                 disabled: !model.inputOnlyActive && !model.inputOnlyAvailable)
            }
            if model.canSwitchApplicationInputSource {
                Button(QuietDeskText.text("切换远端输入源 (中/英)")) { model.switchApplicationInputSource() }
            }

            scopeNote("相对鼠标和仅观看防误触只在本次会话有效，其余对所有连接生效。远程控制还需要共享端权限。")
        }
    }

    private var connectionBlock: some View {
        VStack(alignment: .leading, spacing: 0) {
            transportBlock
            Divider()
            diagnosticsBlock
            scopeNote("对所有连接生效。")
        }
    }

    private var transportBlock: some View {
        VStack(alignment: .leading, spacing: 0) {
            compactToggleRow(
                "断线自动重连",
                detail: "对所有窗口立即生效。关闭会停止普通重连，不影响等待被控端更新重启。",
                isOn: Binding(get: { model.autoReconnect }, set: { model.setAutoReconnect($0) })
            )
            Divider()
            compactToggleRow(
                IdleAutoPausePresentation.toggleTitle,
                isOn: Binding(get: { model.disableIdleAutoPause }, set: { model.setDisableIdleAutoPause($0) })
            )
            .help(IdleAutoPausePresentation.toggleHelp)

            Divider()
            compactToggleRow("仅使用 TCP 视频", detail: "下次连接生效", isOn: $model.mediaTCPOnly)

            if model.canDialRelay {
                Divider()
                if !model.relayNodes.isEmpty {
                    HStack {
                        Text("中继节点")
                            .foregroundStyle(DeskPalette.ink)
                        Spacer()
                        RelayNodePicker(model: model)
                            .frame(maxWidth: 190)
                    }
                    .padding(.vertical, 8)
                    Divider()
                }
                RelayPeerAssistPicker(model: model)
                    .padding(.vertical, 8)
            }
        }
    }

    private var diagnosticsBlock: some View {
        VStack(alignment: .leading, spacing: 0) {
            compactToggleRow(
                "结束连接后自动弹出诊断报告",
                detail: "连接报告可在「流量统计」中回看。",
                isOn: $model.connectionDiagnosticsEnabled
            )

            if !model.lastDisconnect.isEmpty {
                Text("上次断开：\(model.lastDisconnect)")
                    .font(.caption)
                    .foregroundStyle(DeskPalette.secondary)
                    .lineLimit(2)
                    .textSelection(.enabled)
                    .padding(.top, 4)
            }
        }
    }

    /// Which of the settings above outlast this session.
    private func scopeNote(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(DeskPalette.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 8)
    }

    private func compactToggleRow(
        _ title: String,
        detail: String? = nil,
        isOn: Binding<Bool>,
        disabled: Bool = false
    ) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12.5))
                    .foregroundStyle(DeskPalette.ink)
                if let detail {
                    Text(detail)
                        .font(.system(size: 11))
                        .foregroundStyle(DeskPalette.secondary)
                }
            }
            Spacer(minLength: 8)
            Toggle(title, isOn: isOn)
                .labelsHidden()
                .disabled(disabled)
        }
        .padding(.vertical, 6)
    }
}

extension DeskModel {
    private var keyboardSummary: String {
        if let missing = missingShortcutPermission { return "\(missing.title)未生效" }
        if !capsLockEnabled { return "Caps Lock 关闭" }
        return capsLockRunning ? "Caps Lock 已就绪" : "Caps Lock 待生效"
    }

    var sessionToolsPresentation: SessionToolsPresentation {
        SessionToolsPresentation(connected: connected, reconnecting: reconnecting,
            hasSession: active || working || reconnecting,
            fullScreen: isFullScreen, remoteName: remoteName, latency: metrics.latency,
            control: SessionControlPresentation(reconnecting: reconnecting, sessionPaused: sessionPaused,
                inputSuspended: sessionInputSuspended, canControl: canControl, controlling: controlling,
                localViewOnly: viewerViewOnlyLock),
            keyboardSummary: keyboardSummary,
            fileTransferAvailable: activeAccountFileTransferTarget != nil || selectedFileTransferRecord != nil || activeFileTransferDraft != nil,
            standaloneServicesAvailable: !isDesktopIDSession, readOnlyPresentation: viewerInPresentation)
    }
}

struct SessionControlCard: View {
    @ObservedObject var model: DeskModel
    let openShortcuts: () -> Void
    let close: () -> Void
    @State private var section: SessionOptionSection = .display
    @State private var speaking = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(QuietDeskText.text("声音与控制"), systemImage: "slider.horizontal.3")
                    .font(.headline)
                Spacer()
                Button(QuietDeskText.text("关闭"), action: close).buttonStyle(.plain)
            }
            if let reason = model.viewOnlyReason {
                HStack {
                    Label(reason.title, systemImage: "eye")
                        .foregroundStyle(DeskPalette.secondary).lineLimit(2)
                    Spacer(minLength: 4)
                    if reason != .host && !model.viewerInPresentation {
                        Button(QuietDeskText.text("本次启用键鼠")) { model.enableInputForCurrentSession() }
                    }
                }
            }
            if !model.viewerInPresentation {
                Picker(QuietDeskText.text("会话设置"), selection: $section) {
                    ForEach(SessionOptionSection.allCases, id: \.self) { option in
                        Text(QuietDeskText.text(option.rawValue)).tag(option)
                    }
                }
                .pickerStyle(.segmented).labelsHidden()
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if section == .display {
                        if model.supportsRemoteAudio {
                            Toggle(isOn: Binding(get: { model.remoteAudioEnabled }, set: model.setRemoteAudioEnabled)) {
                                Label(QuietDeskText.text("播放远端系统声音"),
                                      systemImage: SessionProtection.playbackSymbol(enabled: model.remoteAudioEnabled,
                                                                                   streaming: model.remoteAudioStreaming))
                            }
                            if !model.remoteAudioStatus.isEmpty {
                                Text(QuietDeskText.text(model.remoteAudioStatus)).font(.caption).foregroundStyle(DeskPalette.secondary)
                            }
                        }
                        if model.viewerCollaboration.canOfferTalkSend || model.viewerCollaboration.canOfferTalkReceive {
                            DisclosureGroup(isExpanded: $speaking) {
                                MacTalkControls(collaboration: model.viewerCollaboration)
                            } label: { Label(QuietDeskText.text("语音对讲"), systemImage: "mic") }
                        }
                        HStack {
                            Button(QuietDeskText.text("自适应窗口")) { model.refitAfterWindowModeChange() }
                            Spacer()
                            Button(SessionToolAction.fullScreen.title(fullScreen: model.isFullScreen)) {
                                close()
                                model.toggleFullScreen()
                            }
                            .keyboardShortcut("f", modifiers: [.control, .command])
                        }
                    }
                    if model.viewerInPresentation {
                        if model.viewerMayTuneVideo { SessionQualitySection(model: model, compact: true) }
                    } else {
                        if section == .input {
                            Button(QuietDeskText.text("释放控制")) {
                                model.cancelRemoteTypedText()
                                model.releaseControlByChoice()
                                close()
                            }
                            .keyboardShortcut(.escape, modifiers: [.control, .option])
                        }
                        ConnectionOptionsSections(model: model, section: section, openShortcuts: {
                            close()
                            openShortcuts()
                        })
                    }
                }
                .padding(.horizontal, 2).padding(.vertical, 4)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .font(.system(size: 12.5)).foregroundStyle(DeskPalette.ink)
        .buttonStyle(DeskButtonStyle(.secondary, compact: true))
        .toggleStyle(.switch).controlSize(.small)
        .padding(14).frame(width: 386, height: 474)
        .background(DeskPalette.cardBackground)
        .onExitCommand(perform: close)
    }
}

private struct FullScreenStatusSettings: View {
    @ObservedObject var model: DeskModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("指标样式").foregroundStyle(DeskPalette.secondary)
                Spacer()
                Picker("状态样式", selection: $model.fullScreenStatusCompact) {
                    Text(QuietDeskText.text("选择指标")).tag(true)
                    Text(QuietDeskText.text("全部指标")).tag(false)
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(width: 128)
                .onChange(of: model.fullScreenStatusCompact) { _, _ in
                    model.fullScreenStatusPosition = nil
                }
            }
            if model.fullScreenStatusCompact {
                Divider()
                FullScreenToolbarMetricPicker(
                    config: model.fullScreenToolbarMetrics,
                    onToggle: { model.setFullScreenToolbarMetric($0, enabled: $1) },
                    onReset: { model.resetFullScreenToolbarMetrics() }
                )
                Divider()
            }
            HStack {
                Text("背景透明度").foregroundStyle(DeskPalette.secondary)
                Slider(value: Binding(get: { 1 - model.fullScreenStatusEffectiveBackgroundOpacity },
                                      set: { model.fullScreenStatusBackgroundOpacity = 1 - $0 }), in: 0...1, step: 0.05)
                    .accessibilityLabel("连接状态背景透明度")
                Text("\(Int(((1 - model.fullScreenStatusEffectiveBackgroundOpacity) * 100).rounded()))%")
                    .monospacedDigit()
                    .frame(width: 40, alignment: .trailing)
            }
            HStack {
                Text("按住浮层可拖动位置")
                    .font(.caption)
                    .foregroundStyle(DeskPalette.secondary)
                Spacer(minLength: 4)
                Button("恢复默认位置") { model.fullScreenStatusPosition = nil }
                    .buttonStyle(DeskButtonStyle(.secondary))
                    .disabled(model.fullScreenStatusPosition == nil)
            }
        }
        .padding(10)
        .background(DeskPalette.insetBackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(DeskPalette.hairline, lineWidth: 1)
        }
    }
}

private struct SessionQualitySection: View {
    @ObservedObject var model: DeskModel
    let compact: Bool

    var body: some View {
        SessionQualityView(settings: Binding(get: { model.viewerSettings }, set: { model.chooseViewerSettings($0) }),
            presentation: SessionQualityPresentation(connected: model.connected, supportsLiveSettings: model.supportsLiveSettings,
                applied: model.activeVideoState, tuning: model.videoTuning, status: model.videoSettingsStatus,
                mayView: model.viewerMayViewVideo),
            longestEdges: model.viewerLongestEdges, frameRates: model.viewerFrameRates, bitRates: model.viewerBitRates,
            supportsMediaTransport: model.supportsMediaTransport, supportsExtendedVideoSettings: model.supportsExtendedVideoSettings,
            supportsAdaptiveVideo: model.supportsAdaptiveVideo,
            supportsTrueColor: model.supportsHEVC444Video,
            trueColor: Binding(get: { model.viewerTrueColor }, set: { model.setViewerTrueColor($0) }),
            appliedCodec: model.activeVideoCodec,
            appliedChroma: model.activeVideoChroma,
            receipt: model.sessionQualityReceipt,
            presetSettings: { model.viewerSettings(for: $0) },
            onSelectPreset: { model.chooseViewerPreset($0) },
            sharpnessFirst: model.supportsMediaTransport ? $model.videoPrefersSharpness : nil,
            localNetworkQuality: model.localNetworkQuality,
            qualityHelp: model.videoQualityHelp, compact: compact)
    }
}

struct SessionTextComposer: View {
    @ObservedObject var model: DeskModel
    let applicationEpoch: UUID?
    let done: () -> Void
    @State private var text = ""
    @State private var concealed: Bool
    @State private var submitReturn = false
    @State private var localError: String?
    @FocusState private var secretFocused: Bool
    @FocusState private var editorFocused: Bool

    init(model: DeskModel, applicationEpoch: UUID? = nil, done: @escaping () -> Void) {
        self.model = model
        self.applicationEpoch = applicationEpoch
        self.done = done
        _concealed = State(initialValue: applicationEpoch == nil)
    }

    private var targetAvailable: Bool {
        guard let applicationEpoch else { return true }
        return model.effectiveViewerCanControl && model.viewerApplications.selection?.epoch == applicationEpoch
    }

    private var normalizedText: String {
        TypeTextRequest.normalizeLineEndings(text)
    }

    private var overLimit: Bool {
        normalizedText.count > TypeTextRequest.maximumCharacterCount
            || normalizedText.utf8.count > TypeTextRequest.maximumUTF8Bytes
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            VStack(alignment: .leading, spacing: 5) {
                Text(applicationEpoch != nil ? QuietDeskText.text("本机选词") : (concealed ? "模拟键入文字 / 密码" : "明文多行模拟键入"))
                    .font(.system(size: 20, weight: .bold))
                    .accessibilityAddTraits(.isHeader)
                Text("先在远端点选目标输入框。逐字符模拟键盘，不写入远端剪贴板。")
                    .font(.system(size: 13))
                    .foregroundStyle(DeskPalette.secondary)
            }

            if applicationEpoch == nil {
                Picker("输入模式", selection: $concealed) {
                    Text("隐藏输入（密码 / 令牌）").tag(true)
                    Text("明文多行文字").tag(false)
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if concealed {
                SecureField("输入密码、sudo 口令或一次性验证码", text: $text)
                    .font(.system(size: 13, design: .monospaced))
                    .focused($secretFocused)
                    .deskInputBox(focused: secretFocused)
                    .onSubmit { submit() }
            } else {
                TextEditor(text: $text)
                    .focused($editorFocused)
                    .font(.system(size: 13, design: .monospaced))
                    .frame(height: 120)
                    .padding(8)
                    .scrollContentBackground(.hidden)
                    .background(DeskPalette.cardBackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(DeskPalette.hairline, lineWidth: 1)
                    )
            }

            Text(concealed
                 ? "切换为明文模式时使用多行文本框。"
                 : "\(normalizedText.count) 字符 · \(normalizedText.utf8.count) 字节；按协议上限校验（最多 \(TypeTextRequest.maximumCharacterCount) 字符 / \(TypeTextRequest.maximumUTF8Bytes) 字节）。")
                .font(.system(size: 12))
                .monospacedDigit()
                .foregroundStyle(overLimit ? DeskPalette.coral : DeskPalette.secondary)

            if applicationEpoch == nil {
                Toggle("键入完成后自动按回车提交", isOn: $submitReturn)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 13))

                Text("默认不提交；发送前可取消，键入过程中提供「停止」，取消不自动补发回车。")
                    .font(.system(size: 12))
                    .foregroundStyle(DeskPalette.secondary)
            }

            if let errorMessage = localError ?? model.remoteTypingUnavailableReason {
                DeskCalloutBox(message: errorMessage, symbol: "exclamationmark.circle", tone: .danger)
            }

            HStack(spacing: 10) {
                Spacer()
                Button("取消") {
                    text = ""
                    done()
                }
                .buttonStyle(DeskButtonStyle(.secondary))
                .keyboardShortcut(.cancelAction)

                Button(applicationEpoch == nil ? "开始模拟键入" : QuietDeskText.text("输入到远端")) {
                    submit()
                }
                .buttonStyle(DeskButtonStyle(.primary))
                .keyboardShortcut(.defaultAction)
                .disabled(!targetAvailable || normalizedText.isEmpty || overLimit || model.remoteTypingUnavailableReason != nil)
            }
            .padding(.top, 4)
        }
        .font(.system(size: 13))
        .padding(16)
        .frame(maxWidth: .infinity)
        .deskSurface()
        .onAppear {
            if concealed { secretFocused = true } else { editorFocused = true }
        }
        .onChange(of: targetAvailable) { _, available in
            if !available { done() }
        }
        .onChange(of: text) { _, _ in localError = nil }
        .onDisappear { text = "" }
    }

    private func submit() {
        guard targetAvailable, !normalizedText.isEmpty, !overLimit else { return }
        if model.sendRemoteTypedText(text, submitReturn: submitReturn) {
            text = ""
            done()
        } else {
            localError = model.remoteTypingStatus
        }
    }
}
