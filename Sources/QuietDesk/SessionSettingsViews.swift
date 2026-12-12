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
            return "打通后视频始终直连，直连中断时立即回到中继；两台 Mac 会看到彼此网络地址。"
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

struct ConnectionSettingsView: View {
    @ObservedObject var model: DeskModel
    let openCaps: () -> Void
    let openTraffic: () -> Void
    let openEffects: () -> Void
    var openBenchmark: (() -> Void)? = nil
    var embedded: Bool = false
    var inline: Bool = false
    var inlineColumns: Bool = false
    @AppStorage("fullScreenToolbarAlwaysVisible") private var fullScreenToolbarAlwaysVisible = true
    @AppStorage("fullScreenToolbarEdge") private var fullScreenToolbarEdgeRaw = FullScreenToolbarEdge.top.rawValue

    var body: some View {
        let embeddedContent = Group {
            if embedded {
                embeddedConnectionDefaults
            } else if inline {
                ConnectionOptionsSections(
                    model: model, compact: false, inline: true, inlineColumns: inlineColumns,
                    settingsActions: settingsActions
                )
            } else {
                VStack(alignment: .leading, spacing: 18) {
                    ConnectionOptionsSections(model: model, compact: false)
                    settingsActions
                }
            }
        }
        .font(.system(size: 13))
        .toggleStyle(.switch)
        .controlSize(.small)

        if embedded || inline {
            embeddedContent.frame(maxWidth: .infinity, alignment: .leading)
        } else {
            ScrollView {
                embeddedContent
                    .padding(16)
                    .frame(width: 356)
                    .deskSurface()
            }
            .frame(width: 356)
            .frame(maxHeight: 560)
        }
    }

    private var settingsActions: ConnectionSettingsActions {
        ConnectionSettingsActions(
            model: model, openCaps: openCaps, openTraffic: openTraffic, openEffects: openEffects,
            openBenchmark: openBenchmark
        )
    }

    private var embeddedConnectionDefaults: some View {
        VStack(alignment: .leading, spacing: 16) {
            DeskSettingsColumns {
                VStack(alignment: .leading, spacing: 16) {
                    defaultTransportSettings
                    relatedSettings
                }
            } trailing: {
                VStack(alignment: .leading, spacing: 8) {
                    defaultDisplaySettings
                    if model.showFullScreenStatistics {
                        FullScreenStatusSettings(model: model)
                    }
                }
            }

            Text("连接默认项用于建立连接。会话画质受共享端编码上限约束。")
                .font(.system(size: 12))
                .foregroundStyle(DeskPalette.secondary)
        }
    }

    private var defaultTransportSettings: some View {
        DeskSettingsGroup(title: "传输偏好") {
            DeskSettingsRow(
                title: "仅使用 TCP 视频",
                detail: model.mediaTCPOnly
                    ? "下次连接视频固定走可靠 TCP。"
                    : "下次连接生效。默认优先加密 UDP，不可达时自动回退 TCP。"
            ) {
                Toggle("仅使用 TCP 视频", isOn: $model.mediaTCPOnly).labelsHidden()
            }
            Divider()
            DeskSettingsRow(title: "断线自动重连", detail: "对所有窗口立即生效。关闭会停止普通重连，不影响等待被控端更新重启。") {
                Toggle("断线自动重连", isOn: Binding(get: { model.autoReconnect }, set: { model.setAutoReconnect($0) }))
                    .labelsHidden()
            }
            Divider()
            DeskSettingsRow(title: IdleAutoPausePresentation.toggleTitle, detail: "离开前台满 10 分钟默认暂停画面省流") {
                Toggle(IdleAutoPausePresentation.toggleTitle, isOn: Binding(
                    get: { model.disableIdleAutoPause }, set: { model.setDisableIdleAutoPause($0) }
                ))
                .labelsHidden()
                .help(IdleAutoPausePresentation.toggleHelp)
            }
            Divider()
            DeskSettingsRow(
                title: "结束连接后自动弹出诊断报告",
                detail: "每次连接都会自动记录诊断报告，可在「流量统计」中回看。"
            ) {
                Toggle("结束连接后自动弹出诊断报告", isOn: $model.connectionDiagnosticsEnabled)
                    .labelsHidden()
            }
            if model.relayEnabled {
                Divider()
                RelayPeerAssistPicker(model: model)
                    .padding(.vertical, 10)
            }
        }
    }

    private var defaultDisplaySettings: some View {
        DeskSettingsGroup(title: "显示、音频与剪贴板默认项") {
            DeskSettingsRow(title: "画面缩放") {
                Picker("画面缩放", selection: $model.canvasScalingMode) {
                    ForEach(RemoteCanvasScalingMode.allCases, id: \.self) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 152)
            }
            Divider()
            DeskSettingsRow(title: "窗口贴合画面比例", detail: "连接后和拖动窗口边缘后，会话窗口取远端画面的形状，不留黑边") {
                Toggle("窗口贴合画面比例", isOn: $model.windowFollowsPicture).labelsHidden()
            }
            Divider()
            DeskSettingsRow(title: "本地即时光标", detail: "首帧分离视频与指针，消除双光标跟随") {
                Toggle("本地即时光标", isOn: $model.lowLatencyCursorEnabled).labelsHidden()
            }
            Divider()
            DeskSettingsRow(title: "远端系统声音回传", detail: "可与「被控端本机静音」同时开启") {
                Toggle("远端系统声音回传", isOn: Binding(
                    get: { model.remoteAudioEnabled }, set: { model.setRemoteAudioEnabled($0) }
                ))
                .labelsHidden()
            }
            Divider()
            DeskSettingsRow(title: "双向按需同步文字、图片与文件", detail: "⌘V 按需拉取文字图片；文件逐次确认后下载") {
                Toggle("双向按需同步", isOn: Binding(
                    get: { model.clipboardEnabled }, set: { model.setClipboardEnabled($0) }
                ))
                .labelsHidden()
            }
            Divider()
            DeskSettingsRow(title: "全屏始终开启工具条", detail: "全屏时始终显示工具条并集成控制中心；可拖动贴合上/下/左/右边缘（左右自动竖直显示）") {
                Toggle("全屏始终开启工具条", isOn: $fullScreenToolbarAlwaysVisible).labelsHidden()
            }
            Divider()
            DeskSettingsRow(title: "全屏工具条贴合边缘", detail: "也可直接在全屏中拖动工具条左侧/顶部把手切换贴合位置") {
                Picker("全屏工具条贴合边缘", selection: Binding(
                    get: { FullScreenToolbarEdge(rawValue: fullScreenToolbarEdgeRaw) ?? .top },
                    set: { fullScreenToolbarEdgeRaw = $0.rawValue }
                )) {
                    ForEach(FullScreenToolbarEdge.allCases, id: \.self) { edge in
                        Text(edge.title).tag(edge)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 152)
            }
            Divider()
            DeskSettingsRow(title: "全屏显示实时连接指标") {
                Toggle("全屏显示实时连接指标", isOn: $model.showFullScreenStatistics).labelsHidden()
            }
        }
    }

    private var relatedSettings: some View {
        DeskSettingsGroup(title: "相关设置") {
            DeskSettingsRow(title: "键盘与快捷键") {
                Button("打开设置", action: openCaps)
                    .buttonStyle(DeskButtonStyle(.secondary))
            }
            Divider()
            DeskSettingsRow(title: "被控端隐私偏好") {
                Button("打开设置", action: openEffects)
                    .buttonStyle(DeskButtonStyle(.secondary))
            }
        }
    }
}

private struct ConnectionSettingsActions: View {
    @ObservedObject var model: DeskModel
    let openCaps: () -> Void
    let openTraffic: () -> Void
    let openEffects: () -> Void
    let openBenchmark: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            DeskSettingsGroup(title: "键盘与快捷键") {
                DeskSettingsRow(title: "本机检测", detail: model.systemShortcutStatus) {
                    HStack(spacing: 6) {
                        CapsLockStateLabel(model: model)
                        Button("设置…", action: openCaps)
                            .buttonStyle(DeskButtonStyle(.secondary, compact: true))
                    }
                }
            }
            if let openBenchmark, !model.connected {
                Button(action: openBenchmark) {
                    Label("测试线路质量…", systemImage: "speedometer")
                }
                .buttonStyle(DeskButtonStyle(.secondary, compact: true))
                .disabled(model.active || model.working)
            }
            HStack(spacing: 8) {
                Button("隐私与安全…", action: openEffects)
                    .buttonStyle(DeskButtonStyle(.quiet, compact: true))
                Button("历史流量…", action: openTraffic)
                    .buttonStyle(DeskButtonStyle(.quiet, compact: true))
            }
        }
    }
}

private struct ConnectionOptionsSections: View {
    // Grouped by what a setting affects: what is seen and heard, what is typed, pointed and copied, and how
    // the connection behaves. Each group ends by saying which of its settings outlast this session.
    private enum CompactTab: String, CaseIterable, Hashable {
        case display = "画面与声音"
        case input = "输入与剪贴板"
        case connection = "连接"
    }

    private enum InlineTab: String, CaseIterable, Hashable {
        case displayAndInput = "显示与输入"
        case transportAndDiagnostics = "传输与诊断"
    }

    @ObservedObject var model: DeskModel
    let compact: Bool
    var inline: Bool = false
    var inlineColumns: Bool = false
    var settingsActions: ConnectionSettingsActions? = nil
    var openDisplayOverview: ((Bool) -> Void)? = nil
    @State private var inlineTab: InlineTab = .displayAndInput
    @State private var compactTab: CompactTab = .display
    @State private var showTypeTextSheet = false
    @State private var showShortcutConfig = false
    @AppStorage("fullScreenToolbarAlwaysVisible") private var fullScreenToolbarAlwaysVisible = true
    @AppStorage("fullScreenToolbarEdge") private var fullScreenToolbarEdgeRaw = FullScreenToolbarEdge.top.rawValue

    private var showsSessionControls: Bool { compact || model.connected }

    var body: some View {
        Group {
            if inline {
                inlineOptions
            } else if compact {
                VStack(alignment: .leading, spacing: 11) {
                    DeskSegmentedTabs(
                        tabs: CompactTab.allCases.map { ($0, $0.rawValue) },
                        selection: $compactTab
                    )
                    switch compactTab {
                    case .display:
                        displayAndSoundBlock
                    case .input:
                        inputAndClipboardBlock
                    case .connection:
                        connectionBlock
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 17) {
                    DeskSettingsGroup(title: CompactTab.display.rawValue) {
                        displayAndSoundBlock.padding(.vertical, 10)
                    }
                    DeskSettingsGroup(title: CompactTab.input.rawValue) {
                        inputAndClipboardBlock.padding(.vertical, 10)
                    }
                    DeskSettingsGroup(title: CompactTab.connection.rawValue) {
                        connectionBlock.padding(.vertical, 10)
                    }
                }
            }
        }
        .toggleStyle(.switch)
        .controlSize(.small)
        .tint(DeskPalette.accent)
        .sheet(isPresented: $showShortcutConfig) {
            ShortcutConfigurationSheet(model: model, done: { showShortcutConfig = false })
        }
    }

    private var inlineOptions: some View {
        VStack(alignment: .leading, spacing: 12) {
            DeskUnderlineTabs(
                tabs: InlineTab.allCases.map { ($0, $0.rawValue) }, selection: $inlineTab
            )
            switch inlineTab {
            case .displayAndInput:
                if inlineColumns {
                    DeskSettingsColumns(minimumColumnWidth: 278) {
                        displaySettingsGroup
                    } trailing: {
                        inputSettingsGroup
                    }
                } else {
                    displaySettingsGroup
                    inputSettingsGroup
                }
            case .transportAndDiagnostics:
                if inlineColumns {
                    DeskSettingsColumns(minimumColumnWidth: 278) {
                        transportSettingsGroup
                    } trailing: {
                        diagnosisAndActions
                    }
                } else {
                    transportSettingsGroup
                    diagnosisAndActions
                }
            }
        }
    }

    private var displaySettingsGroup: some View {
        DeskSettingsGroup(title: "显示与声音") {
            displayAndSoundBlock.padding(.vertical, 8)
        }
    }

    private var inputSettingsGroup: some View {
        DeskSettingsGroup(title: "输入与剪贴板") {
            inputAndClipboardBlock.padding(.vertical, 6)
        }
    }

    private var transportSettingsGroup: some View {
        DeskSettingsGroup(title: "传输与中继") {
            transportBlock
        }
    }

    private var diagnosisAndActions: some View {
        VStack(alignment: .leading, spacing: 12) {
            DeskSettingsGroup(title: "诊断") {
                diagnosticsBlock.padding(.bottom, model.lastDisconnect.isEmpty ? 0 : 7)
            }
            settingsActions
        }
    }

    private var displayAndSoundBlock: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                if model.connected, model.supportsDisplaySwitching, !model.remoteDisplays.isEmpty {
                    HStack(spacing: 8) {
                        Text("远端显示器")
                            .foregroundStyle(DeskPalette.ink)
                        Spacer(minLength: 4)
                        Picker("远端屏幕", selection: Binding(
                            get: { model.remoteSelectedDisplayID },
                            set: { model.selectRemoteDisplay($0) }
                        )) {
                            ForEach(model.remoteDisplays) { display in
                                Text(display.summary).tag(display.id)
                                    .disabled(!model.canSelectRemoteDisplay(display.id))
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .frame(width: 152)
                        .disabled(!model.remoteDisplays.contains { model.canSelectRemoteDisplay($0.id) })
                    }
                    if !model.displaySwitchStatus.isEmpty {
                        Text(model.displaySwitchStatus)
                            .font(.caption)
                            .foregroundStyle(DeskPalette.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let openDisplayOverview, model.remoteDisplays.count > 1 {
                        HStack(spacing: 6) {
                            Text("多屏观看")
                                .font(.system(size: 12))
                                .foregroundStyle(DeskPalette.secondary)
                            Spacer(minLength: 4)
                            Button("缩略图…") { openDisplayOverview(false) }
                                .buttonStyle(DeskButtonStyle(.secondary, compact: true))
                            Button("拼接观看…") { openDisplayOverview(true) }
                                .buttonStyle(DeskButtonStyle(.secondary, compact: true))
                        }
                    }
                    Divider()
                }

                if showsSessionControls {
                    SessionQualitySection(model: model, compact: compact)
                    Divider()
                }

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

            if compact {
                displayToggles
                    .padding(.horizontal, 10)
                    .background(DeskPalette.subtleFill, in: RoundedRectangle(cornerRadius: 8))
                    .padding(.top, 6)
            } else {
                Divider()
                displayToggles
            }

            if !inline {
                scopeNote(showsSessionControls
                          ? "画质随此连接保存。远端显示器只在本次会话有效，其余对所有连接生效。"
                          : "对所有连接生效。")
            }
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
                "远端系统声音回传",
                detail: model.connected && !model.supportsRemoteAudio ? "旧端不支持声音回传" : nil,
                isOn: Binding(get: { model.remoteAudioEnabled }, set: { model.setRemoteAudioEnabled($0) }),
                disabled: model.connected && !model.supportsRemoteAudio
            )
            Divider()
            compactToggleRow(
                "全屏始终开启工具条",
                detail: "集成控制中心，可拖动贴合上/下/左/右（左右竖直显示）；关闭后贴边悬停唤出",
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
            compactToggleRow("全屏实时连接指标", isOn: $model.showFullScreenStatistics)
            if model.showFullScreenStatistics {
                FullScreenStatusSettings(model: model)
                    .padding(.bottom, 8)
            }
        }
    }

    private var inputAndClipboardBlock: some View {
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
                    detail: "开启时，系统快捷键（如 Command+Tab）将传给被控端。可通过「配置快捷键」配置例外的按键。",
                    isOn: $model.sendSystemShortcutsToRemote
                )
                HStack(spacing: 8) {
                    if !model.shortcutPreferences.localExceptions.isEmpty {
                        Text("已配置 \(model.shortcutPreferences.localExceptions.count) 项例外")
                            .font(.caption)
                            .foregroundStyle(DeskPalette.secondary)
                    }
                    Spacer(minLength: 4)
                    Button("配置快捷键") {
                        model.releaseControlForLocalUI()
                        showShortcutConfig = true
                    }
                    .buttonStyle(DeskButtonStyle(.secondary, compact: true))
                }
                .padding(.bottom, compact ? 6 : 8)
            }
            Divider()
            compactToggleRow(
                "本地即时光标",
                detail: model.connected && !model.supportsIndependentCursor ? "旧端不支持独立光标" : nil,
                isOn: $model.lowLatencyCursorEnabled,
                disabled: model.connected && !model.supportsIndependentCursor
            )
            if showsSessionControls {
                Divider()
                compactToggleRow(
                    "相对鼠标 · 3D 视角",
                    detail: model.relativeMouseCaptured ? "已锁定 · 按 ⌃⌥Esc 释放" : nil,
                    isOn: Binding(get: { model.relativeMouseEnabled }, set: model.setRelativeMouseEnabled),
                    disabled: !model.connected || !model.supportsRelativeMouse || !model.effectiveViewerCanControl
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
            .padding(.vertical, compact ? 6 : 8.5)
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

                Divider()
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text("模拟键入")
                            .foregroundStyle(DeskPalette.ink)
                        Spacer(minLength: 8)
                        if model.remoteTypingWorking {
                            Button("停止", role: .destructive) {
                                model.cancelRemoteTypedText()
                            }
                            .buttonStyle(DeskButtonStyle(.danger))
                        } else {
                            HStack(spacing: 6) {
                                Button("键入剪贴板") {
                                    model.typeLocalClipboardText()
                                }
                                .buttonStyle(DeskButtonStyle(.secondary, compact: compact))
                                .disabled(model.remoteTypingUnavailableReason != nil)
                                Button("输入文字 / 密码…") {
                                    model.canvas.releaseControl()
                                    showTypeTextSheet = true
                                }
                                .buttonStyle(DeskButtonStyle(.secondary, compact: compact))
                                .disabled(model.remoteTypingUnavailableReason != nil)
                            }
                        }
                    }
                    if !model.remoteTypingStatus.isEmpty {
                        Text(model.remoteTypingStatus)
                            .font(.caption)
                            .foregroundStyle(DeskPalette.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.vertical, 8)
                .sheet(isPresented: $showTypeTextSheet) {
                    RemoteTypeTextSheet(model: model, done: { showTypeTextSheet = false })
                }
            }

            Divider()
            compactToggleRow(
                "剪贴板双向同步",
                detail: "复制本身不传内容，粘贴时按需拉取",
                isOn: Binding(get: { model.clipboardEnabled }, set: { model.setClipboardEnabled($0) })
            )
            Divider()
            HStack {
                Text("接收文件目录")
                    .foregroundStyle(DeskPalette.ink)
                Spacer(minLength: 8)
                HStack(spacing: 6) {
                    Button("打开目录") {
                        model.canvas.releaseControl()
                        model.openReceivedFiles()
                    }
                    .buttonStyle(DeskButtonStyle(.secondary))
                    .help(ClipboardSync.receivingDirectory)
                    if let id = model.receivingFileID {
                        Button("中断接收", role: .destructive) { model.cancelFileReception(id: id) }
                            .buttonStyle(DeskButtonStyle(.danger))
                    }
                }
            }
            .padding(.vertical, 8)

            scopeNote((showsSessionControls ? "相对鼠标只在本次会话有效，其余对所有连接生效。"
                       : (inline ? "" : "对所有连接生效。"))
                      + "防误触锁定只控制本机是否发送键鼠，远程控制还需要共享端权限。")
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

            if model.relayEnabled {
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
        .padding(.vertical, compact ? 6 : 8.5)
    }
}

struct CapsLockSettingsView: View {
    @ObservedObject var model: DeskModel
    let done: () -> Void
    var embedded: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if !embedded {
                DeskSectionHeading(title: "键盘与快捷键", detail: "设置系统快捷键与 Caps Lock 转发。")
            }
            if embedded {
                CapsLockDetails(model: model, embedded: true)
            } else {
                ScrollView { CapsLockDetails(model: model) }
                    .frame(height: 390)
                HStack {
                    Spacer()
                    Button("完成", action: done)
                        .buttonStyle(DeskButtonStyle(.primary))
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .font(.system(size: 13))
        .controlSize(.regular)
        .padding(embedded ? 0 : 24)
        .frame(width: embedded ? nil : 540)
        .frame(maxWidth: embedded ? .infinity : nil, alignment: .leading)
        .background(embedded ? Color.clear : DeskPalette.canvasBackground)
        .tint(DeskPalette.accent)
        .onAppear {
            model.canvas.releaseControl()
            model.refreshPermissions(checkScreenCapture: true, retryCapsLock: true)
        }
        .onExitCommand { if !embedded { done() } }
    }
}

/// A titled card for the session tools, which come from separate views with their own controls: it gives
/// them one size and style, and takes no room when none of them has anything to show.
private struct SessionToolGroup<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content
    @State private var empty = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        SessionToolStack(inset: 10, titled: true) {
            Text(QuietDeskText.text(title))
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(DeskPalette.secondary)
            content
        }
        .font(.system(size: 12.5))
        .foregroundStyle(DeskPalette.ink)
        .buttonStyle(DeskButtonStyle(.secondary, compact: true))
        .toggleStyle(SessionToolToggleStyle())
        .controlSize(.small)
        .background(DeskPalette.insetBackground, in: shape)
        .overlay { shape.strokeBorder(DeskPalette.hairline, lineWidth: 1) }
        .clipped()
        .onGeometryChange(for: Bool.self) { $0.size.height == 0 } action: { empty = $0 }
        .accessibilityHidden(empty)
    }
}

/// The label on the left and the switch at the right edge, so the switches of a card line up. A click
/// anywhere on the row flips the switch, as a click on a checkbox label does.
private struct SessionToolToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 8) {
            configuration.label.accessibilityHidden(true)
            Spacer(minLength: 8)
            Toggle(isOn: configuration.$isOn) { configuration.label }
                .labelsHidden()
                .toggleStyle(.switch)
        }
        .contentShape(Rectangle())
        .onTapGesture { configuration.isOn.toggle() }
    }
}

/// A leading-aligned column that leaves out subviews with no height. With `titled`, the first subview is a
/// title and the column is empty when nothing follows it.
private struct SessionToolStack: Layout {
    var inset: CGFloat = 0
    var titled = false
    private let spacing: CGFloat = 8

    private func shown(_ subviews: Subviews, _ inner: ProposedViewSize) -> [(Int, CGSize)] {
        let all = subviews.indices.map { ($0, subviews[$0].sizeThatFits(inner)) }.filter { $0.1.height > 0 }
        return all.count > (titled ? 1 : 0) ? all : []
    }

    private func inner(_ width: CGFloat?) -> ProposedViewSize {
        ProposedViewSize(width: width.map { max(0, $0 - inset * 2) }, height: nil)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let items = shown(subviews, inner(proposal.width))
        guard !items.isEmpty else { return .zero }
        return CGSize(width: proposal.width ?? (items.map(\.1.width).max() ?? 0) + inset * 2,
                      height: items.map(\.1.height).reduce(0, +) + spacing * CGFloat(items.count - 1) + inset * 2)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let width = inner(bounds.width)
        let items = shown(subviews, width)
        let kept = Dictionary(uniqueKeysWithValues: items)
        var y = bounds.minY + inset
        for index in subviews.indices {
            guard let size = kept[index] else {
                subviews[index].place(at: bounds.origin, proposal: .zero)
                continue
            }
            subviews[index].place(at: CGPoint(x: bounds.minX + inset, y: y), proposal: width)
            y += size.height + spacing
        }
    }
}

struct SessionControlsView: View {
    @ObservedObject var model: DeskModel
    let close: () -> Void
    let openTraffic: () -> Void
    let openEffects: () -> Void
    let openPortMapping: () -> Void
    var openFileTransfer: () -> Void = {}
    var openDisplayOverview: ((Bool) -> Void)? = nil
    var endSession: (() -> Void)? = nil

    private var presentation: SessionToolsPresentation {
        SessionToolsPresentation(connected: model.connected, reconnecting: model.reconnecting,
            hasSession: model.active || model.working || model.reconnecting,
            fullScreen: model.isFullScreen, remoteName: model.remoteName, latency: model.metrics.latency,
            control: SessionControlPresentation(reconnecting: model.reconnecting, sessionPaused: model.sessionPaused,
                inputSuspended: model.sessionInputSuspended, canControl: model.canControl, controlling: model.controlling,
                localViewOnly: model.viewerViewOnlyLock),
            keyboardSummary: "Caps Lock " + (!model.capsLockEnabled ? "关闭" : model.capsLockRunning ? "已就绪" : "待生效"),
            fileTransferAvailable: model.activeAccountFileTransferTarget != nil || model.selectedFileTransferRecord != nil || model.activeFileTransferDraft != nil,
            standaloneServicesAvailable: !model.isDesktopIDSession)
    }

    var body: some View {
        SessionToolsView(presentation: presentation,
            settings: VStack(alignment: .leading, spacing: 8) {
                if model.viewerInPresentation {
                    HStack {
                        Text("只读演示").font(.headline)
                        Spacer()
                        if let participant = model.viewerPresentation {
                            Button(participant.raised ? "放下手" : "举手") {
                                model.setPresentationHand(raised: !participant.raised)
                            }
                        }
                        Button("退出演示", role: .destructive) { perform(.endSession) }
                    }
                    SessionToolGroup(title: "协作") {
                        MacAnnotationControls(collaboration: model.viewerCollaboration,
                                              drawingChanged: model.setViewerAnnotationDrawing)
                        MacTalkControls(collaboration: model.viewerCollaboration)
                        MacReverseShareControls(share: model.viewerReverseShare)
                    }
                } else {
                    ConnectionOptionsSections(model: model, compact: true, openDisplayOverview: openDisplayOverview.map { open in
                        { stitched in close(); open(stitched) }
                    })
                    SessionToolStack {
                    SessionToolGroup(title: "远程工具") {
                        MacTerminalEntry(terminal: model.viewerTerminal, open: model.openViewerTerminal)
                        MacSerialBridgeEntry(bridge: model.viewerSerialBridge, open: model.openViewerSerialBridge)
                        MacSessionPDFPrintControls(printer: model.viewerPDFPrint, host: false)
                        MacCameraAvailability(camera: model.viewerCamera)
                    }
                    SessionToolGroup(title: "会话信息") {
                        MacViewerSessionToolsControls(tools: model.viewerSessionTools)
                    }
                    SessionToolGroup(title: "协作") {
                        MacReverseShareControls(share: model.viewerReverseShare)
                        MacControlHandoffControls(handoff: model.viewerControlHandoff,
                            controlling: model.canControl && model.viewerPermits(.input),
                            canRequest: model.connected && !model.viewerViewOnlyLock,
                            request: model.requestViewerControlHandoff)
                        MacAnnotationControls(collaboration: model.viewerCollaboration,
                                              drawingChanged: model.setViewerAnnotationDrawing)
                        MacPenControls(collaboration: model.viewerCollaboration)
                        MacTalkControls(collaboration: model.viewerCollaboration)
                    }
                    }
                }
            },
            keyboard: CapsLockDetails(model: model, compact: true),
            desktop: RemoteDesktopActionsView(unavailableReason: model.desktopActionUnavailableReason,
                status: model.desktopActionStatus, privacyEnabled: model.sessionEffects.privacy,
                perform: { action in
                    model.canvas.releaseControl()
                    model.sendDesktopAction(action)
                }),
            perform: perform, close: close)
        .onChange(of: model.active) { _, active in if !active { close() } }
    }

    private func perform(_ action: SessionToolAction) {
        presentation.perform(action, releaseControl: {
            if action == .releaseControl { model.releaseControlByChoice() } else { model.canvas.releaseControl() }
        }) {
            switch action {
            case .releaseControl: break
            case .fullScreen: close(); model.toggleFullScreen()
            case .sendText: model.pushClipboard()
            case .receiveText: model.pullClipboard()
            case .captureFrame: model.saveRemoteScreenshot()
            case .keyboard: model.refreshPermissions(checkScreenCapture: true, retryCapsLock: true)
            case .portMapping: openPortMapping()
            case .fileTransfer: close(); openFileTransfer()
            case .privacy: openEffects()
            case .traffic: openTraffic()
            case .endSession:
                close()
                if let endSession {
                    endSession()
                } else if model.active || model.working || model.reconnecting {
                    model.stop()
                } else if model.isFullScreen {
                    model.toggleFullScreen()
                }
            }
        }
    }
}

private struct FullScreenStatusSettings: View {
    @ObservedObject var model: DeskModel
    @AppStorage("fullScreenToolbarAlwaysVisible") private var fullScreenToolbarAlwaysVisible = true

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("指标样式").foregroundStyle(DeskPalette.secondary)
                Spacer()
                Picker("状态样式", selection: $model.fullScreenStatusCompact) {
                    Text("单行胶囊").tag(true)
                    Text("多行详细").tag(false)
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
                    pinned: fullScreenToolbarAlwaysVisible,
                    onToggle: { model.setFullScreenToolbarMetric($0, enabled: $1) },
                    onReset: { model.resetFullScreenToolbarMetrics() }
                )
                Divider()
            }
            if model.fullScreenStatusCompact && fullScreenToolbarAlwaysVisible {
                Text("关闭「全屏始终开启工具条」后生效的浮层样式")
                    .font(.caption)
                    .foregroundStyle(DeskPalette.secondary)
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

private struct CapsLockStateLabel: View {
    @ObservedObject var model: DeskModel

    var body: some View {
        DeskPillBadge(
            text: !model.capsLockEnabled ? "已关闭" : model.capsLockRunning ? "已就绪" : "尚未就绪",
            tint: !model.capsLockEnabled ? DeskPalette.secondary : model.capsLockRunning ? DeskPalette.emerald : DeskPalette.amber
        )
    }
}

private struct CapsLockDetails: View {
    @ObservedObject var model: DeskModel
    var embedded = false
    var compact = false
    @State private var showShortcutConfig = false

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 12 : 16) {
            forwardingGroup

            if model.connected || model.reconnecting {
                PermissionNextStepView(step: model.remoteKeyboardNextStep, compact: compact, perform: permissionAction)
            }

            if embedded {
                DeskSettingsColumns {
                    behaviorGroup
                } trailing: {
                    permissionsGroup
                }
            } else {
                if compact { behaviorGroup } else { capsBehaviorTable }
                permissionsGroup
            }

            PermissionNextStepView(step: .localKeyboard(accessibility: model.localAccessibility,
                inputMonitoring: model.localInputMonitoring, capsEnabled: model.capsLockEnabled,
                capsRunning: model.capsLockRunning), compact: compact, perform: permissionAction)

            if !model.inputStatus.isEmpty {
                Text(model.inputStatus)
                    .font(.caption)
                    .foregroundStyle(model.capsLockEnabled && !model.capsLockRunning ? DeskPalette.amber : DeskPalette.secondary)
                    .lineLimit(compact ? 3 : nil)
                    .textSelection(.enabled)
                    .help(model.inputStatus)
            }
        }
        .tint(DeskPalette.accent)
        .sheet(isPresented: $showShortcutConfig) {
            ShortcutConfigurationSheet(model: model, done: { showShortcutConfig = false })
        }
    }

    private var forwardingGroup: some View {
        VStack(alignment: .leading, spacing: 8) {
            DeskSettingsGroup(title: "转发行为") {
                DeskSettingsRow(title: "启用 Caps Lock 转发") {
                    HStack(spacing: 8) {
                        CapsLockStateLabel(model: model)
                        Toggle("启用 Caps Lock 转发", isOn: Binding(
                            get: { model.capsLockEnabled }, set: { model.setCapsLockEnabled($0) }
                        ))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                    }
                }
                Divider()
                DeskSettingsRow(title: "发送系统快捷键到被控端",
                                detail: "开启时，系统快捷键（如 Command+Tab）将传给被控端。可通过「配置快捷键」配置例外的按键。") {
                    HStack(spacing: 8) {
                        Button("配置快捷键") {
                            model.releaseControlForLocalUI()
                            showShortcutConfig = true
                        }
                        .buttonStyle(DeskButtonStyle(.secondary, compact: true))
                        Toggle("发送系统快捷键到被控端", isOn: $model.sendSystemShortcutsToRemote)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                }
                Divider()
                DeskSettingsRow(title: "系统快捷键状态") {
                    Text(model.systemShortcutStatus)
                        .font(.system(size: 12.5))
                        .foregroundStyle(model.systemShortcutsRunning ? DeskPalette.emerald : DeskPalette.secondary)
                        .multilineTextAlignment(.trailing)
                }
                if model.canEditDeviceKeyboardPreset {
                    Divider()
                    DeskSettingsRow(title: "此设备的系统快捷键") {
                        Picker("此设备的系统快捷键", selection: Binding<Bool?>(
                            get: { model.keyboardShortcutOverride }, set: model.setDeviceKeyboardShortcutOverride
                        )) {
                            Text("使用全局设置").tag(Bool?.none)
                            Text("转发给远端").tag(Bool?.some(true))
                            Text("在本机执行").tag(Bool?.some(false))
                        }.labelsHidden()
                    }
                }
                Divider()
                DeskSettingsRow(title: "释放控制 / 退出全屏") {
                    HStack(spacing: 8) {
                        if let release = model.shortcutPreferences.combo(for: .releaseControl) {
                            ShortcutKeycapRow(combo: release)
                        } else {
                            Text("未设置").font(.caption).foregroundStyle(DeskPalette.muted)
                        }
                        if let full = model.shortcutPreferences.combo(for: .toggleFullScreen) {
                            ShortcutKeycapRow(combo: full)
                        } else {
                            Text("未设置").font(.caption).foregroundStyle(DeskPalette.muted)
                        }
                    }
                }
            }
        }
    }

    private var behaviorGroup: some View {
        DeskSettingsGroup(title: "Caps Lock 按键行为") {
            behaviorRow("短按 Caps Lock", "切换远端输入法")
            Divider()
            behaviorRow("按住 ≥ 0.6 秒后松开", "切换大写锁定")
            Divider()
            behaviorRow("远端大写已开启", "短按先解除大写", detail: "再次短按切换中英文")
        }
    }

    private var capsBehaviorTable: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Caps Lock 行为与实际状态")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(DeskPalette.secondary)

            DeskSurfaceCard(padding: 0, cornerRadius: 10) {
                VStack(spacing: 0) {
                    HStack(spacing: 12) {
                        Text("按键条件").frame(width: 170, alignment: .leading)
                        Text("执行结果").frame(width: 160, alignment: .leading)
                        Text("说明").frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(DeskPalette.secondary)
                    .padding(.horizontal, 16)
                    .frame(height: 34)
                    .background(DeskPalette.insetBackground)

                    Divider()
                    behaviorTableRow("短按 Caps Lock", result: "切换远端中英文", note: "切换远端输入法")
                    Divider()
                    behaviorTableRow("按住 ≥ 0.6 秒后松开", result: "切换大写锁定", note: "开启 / 关闭远端大写")
                    Divider()
                    behaviorTableRow("远端大写已开启", result: "短按先解除大写", note: "再次短按才切换中英文")
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    private func behaviorTableRow(_ condition: String, result: String, note: String) -> some View {
        HStack(spacing: 12) {
            Text(condition).frame(width: 170, alignment: .leading)
            Text(result).frame(width: 160, alignment: .leading)
            Text(note)
                .foregroundStyle(DeskPalette.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.system(size: 13))
        .padding(.horizontal, 16)
        .frame(minHeight: 40)
    }

    private var permissionsGroup: some View {
        VStack(alignment: .leading, spacing: 8) {
            DeskSettingsGroup(title: "本机权限 · 实际生效检测") {
                if model.capsLockEnabled {
                    DeskSettingsRow(title: "本机监听") {
                        DeskPillBadge(
                            text: model.capsLockRunning ? "已就绪" : "尚未就绪",
                            tint: model.capsLockRunning ? DeskPalette.emerald : DeskPalette.amber
                        )
                    }
                    Divider()
                }
                permissionRow("辅助功能", effective: model.localAccessibility, action: model.requestAccessibility)
                Divider()
                permissionRow("输入监控", effective: model.localInputMonitoring, action: model.requestInputMonitoring)
                Divider()
                DeskSettingsRow(title: "重新检测") {
                    Button("重新检测") { model.refreshPermissions(checkScreenCapture: true, retryCapsLock: true) }
                        .buttonStyle(DeskButtonStyle(.secondary))
                }
            }

            Text("本机和被控端分别授权。系统安全输入开启时暂停快捷键转发。")
                .font(.system(size: 12))
                .foregroundStyle(DeskPalette.secondary)
        }
    }

    private func behaviorRow(_ title: String, _ behavior: String, detail: String? = nil) -> some View {
        DeskSettingsRow(title: title, detail: detail) {
            Text(behavior).font(.caption).foregroundStyle(DeskPalette.secondary)
        }
    }

    private func permissionRow(_ title: String, effective: Bool, action: @escaping () -> Void) -> some View {
        DeskSettingsRow(title: title) {
            HStack(spacing: 7) {
                DeskPillBadge(text: effective ? "已生效" : "尚未生效", tint: effective ? DeskPalette.emerald : DeskPalette.amber)
                Button("系统设置…", action: action)
                    .buttonStyle(DeskButtonStyle(.secondary, compact: true))
                    .accessibilityLabel("打开\(title)系统设置")
            }
        }
    }

    private func permissionAction(_ action: PermissionNextStep.Action) {
        switch action {
        case .screenRecording: model.openScreenPermission()
        case .accessibility: model.requestAccessibility()
        case .inputMonitoring: model.requestInputMonitoring()
        case .recheck: model.refreshPermissions(checkScreenCapture: true, retryCapsLock: true)
        }
    }
}

struct RemoteTypeTextSheet: View {
    @ObservedObject var model: DeskModel
    let done: () -> Void
    @State private var text = ""
    @State private var concealed = true
    @State private var submitReturn = false
    @State private var localError: String?
    @FocusState private var secretFocused: Bool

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
                Text(concealed ? "模拟键入文字 / 密码" : "明文多行模拟键入")
                    .font(.system(size: 20, weight: .bold))
                    .accessibilityAddTraits(.isHeader)
                Text("先在远端点选目标输入框。逐字符模拟键盘，不写入远端剪贴板。")
                    .font(.system(size: 13))
                    .foregroundStyle(DeskPalette.secondary)
            }

            Picker("输入模式", selection: $concealed) {
                Text("隐藏输入（密码 / 令牌）").tag(true)
                Text("明文多行文字").tag(false)
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(maxWidth: .infinity, alignment: .leading)

            if concealed {
                SecureField("输入密码、sudo 口令或一次性验证码", text: $text)
                    .font(.system(size: 13, design: .monospaced))
                    .focused($secretFocused)
                    .deskInputBox(focused: secretFocused)
                    .onSubmit { submit() }
            } else {
                TextEditor(text: $text)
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

            Toggle("键入完成后自动按回车提交", isOn: $submitReturn)
                .toggleStyle(.checkbox)
                .font(.system(size: 13))

            Text("默认不提交；发送前可取消，键入过程中提供「停止」，取消不自动补发回车。")
                .font(.system(size: 12))
                .foregroundStyle(DeskPalette.secondary)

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

                Button("开始模拟键入") {
                    submit()
                }
                .buttonStyle(DeskButtonStyle(.primary))
                .keyboardShortcut(.defaultAction)
                .disabled(normalizedText.isEmpty || overLimit || model.remoteTypingUnavailableReason != nil)
            }
            .padding(.top, 4)
        }
        .font(.system(size: 13))
        .padding(26)
        .frame(width: 490)
        .deskSurface()
        .onAppear { if concealed { secretFocused = true } }
        .onChange(of: text) { _, _ in localError = nil }
        .onDisappear { text = "" }
    }

    private func submit() {
        guard !normalizedText.isEmpty, !overLimit else { return }
        if model.sendRemoteTypedText(text, submitReturn: submitReturn) {
            text = ""
            done()
        } else {
            localError = model.remoteTypingStatus
        }
    }
}

private struct ShortcutKeycapRow: View {
    let combo: KeyboardShortcutCombo

    var body: some View {
        HStack(spacing: 4) {
            ForEach(Array(combo.keycapTokens.enumerated()), id: \.offset) { _, token in
                Text(token)
                    .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(DeskPalette.accent)
                    .padding(.horizontal, token.count > 1 ? 7 : 6)
                    .frame(minWidth: 24, minHeight: 22)
                    .background(DeskPalette.selection, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(combo.displayString)
    }
}

private struct ShortcutConfigurationSheet: View {
    private enum RecordingTarget: Equatable {
        case newException
        case function(LocalControlShortcut)
    }

    @ObservedObject var model: DeskModel
    let done: () -> Void
    @State private var recordingTarget: RecordingTarget?
    @State private var validationHint: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("配置快捷键")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(DeskPalette.ink)
                    Text("设置保留在控制端本机执行的例外按键，以及 QuietDesk 本地功能快捷键。")
                        .font(.system(size: 12))
                        .foregroundStyle(DeskPalette.secondary)
                }
                Spacer(minLength: 8)
                Button(recordingTarget == .newException ? "取消录入" : "添加控制端快捷键") {
                    validationHint = nil
                    recordingTarget = recordingTarget == .newException ? nil : .newException
                }
                .buttonStyle(DeskButtonStyle(.secondary, compact: true))
                .disabled(recordingTarget != .newException
                          && model.shortcutPreferences.localExceptions.count >= SystemShortcutPreferences.maximumExceptions)
            }

            if let validationHint {
                Text(validationHint)
                    .font(.system(size: 12))
                    .foregroundStyle(DeskPalette.amber)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    exceptionsSection
                    functionShortcutsSection
                }
                .padding(.trailing, 2)
            }
            .frame(maxHeight: 440)

            Divider()

            HStack(spacing: 10) {
                Button("恢复默认") {
                    recordingTarget = nil
                    validationHint = nil
                    model.resetShortcutPreferences()
                }
                .buttonStyle(DeskButtonStyle(.secondary))
                .disabled(model.shortcutPreferences.isDefault)

                Spacer()

                Button("完成") {
                    recordingTarget = nil
                    done()
                }
                .buttonStyle(DeskButtonStyle(.primary))
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 548)
        .deskSurface()
        .background {
            ShortcutKeyCaptureBridge(
                active: recordingTarget != nil,
                onCancel: {
                    recordingTarget = nil
                    validationHint = nil
                },
                onCapture: { keyCode, flags in
                    handleCapturedKey(keyCode: keyCode, flags: flags)
                }
            )
            .frame(width: 0, height: 0)
        }
        .onAppear { model.releaseControlForLocalUI() }
        .onDisappear {
            recordingTarget = nil
            model.resumeControlAfterLocalUI()
        }
    }

    private var exceptionsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("例外快捷键")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(DeskPalette.ink)
                    Text("\(model.shortcutPreferences.localExceptions.count)/\(SystemShortcutPreferences.maximumExceptions)")
                        .font(.system(size: 11.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(DeskPalette.secondary)
                }
                Text("开启「发送系统快捷键到被控端」时，以下组合键仍保留在控制端本机执行，不会发送到被控端。")
                    .font(.system(size: 12))
                    .foregroundStyle(DeskPalette.secondary)
            }

            DeskSurfaceCard(padding: 0, cornerRadius: 10) {
                VStack(spacing: 0) {
                    if recordingTarget == .newException {
                        HStack(spacing: 10) {
                            Image(systemName: "record.circle")
                                .foregroundStyle(DeskPalette.accent)
                            Text("请直接按下要保留在本机的快捷键组合（按 Esc 取消）…")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(DeskPalette.accent)
                            Spacer()
                            Button("取消") {
                                recordingTarget = nil
                                validationHint = nil
                            }
                            .buttonStyle(DeskButtonStyle(.quiet, compact: true))
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(DeskPalette.selection.opacity(0.45))
                        if !model.shortcutPreferences.localExceptions.isEmpty {
                            Divider()
                        }
                    }

                    if model.shortcutPreferences.localExceptions.isEmpty && recordingTarget != .newException {
                        HStack {
                            Text("尚未添加例外按键。可点击右上角「添加控制端快捷键」录入，或直接点选下方常用项。")
                                .font(.system(size: 12))
                                .foregroundStyle(DeskPalette.secondary)
                            Spacer()
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                    } else {
                        ForEach(Array(model.shortcutPreferences.localExceptions.enumerated()), id: \.element) { index, combo in
                            if index > 0 { Divider() }
                            HStack(spacing: 10) {
                                Text(exceptionDisplayName(for: combo))
                                    .font(.system(size: 13))
                                    .foregroundStyle(DeskPalette.ink)
                                Spacer()
                                ShortcutKeycapRow(combo: combo)
                                Button("移除") {
                                    model.removeLocalShortcutException(combo)
                                }
                                .buttonStyle(DeskButtonStyle(.secondary, compact: true))
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                        }
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

            let remainingSuggestions = SystemShortcutPreferences.suggestedExceptions.filter {
                !model.shortcutPreferences.localExceptions.contains($0.combo)
            }
            if !remainingSuggestions.isEmpty {
                HStack(spacing: 6) {
                    Text("快速添加：")
                        .font(.system(size: 11.5))
                        .foregroundStyle(DeskPalette.secondary)
                    ForEach(remainingSuggestions, id: \.combo) { item in
                        Button {
                            validationHint = nil
                            _ = model.addLocalShortcutException(item.combo)
                        } label: {
                            HStack(spacing: 4) {
                                Text(item.title)
                                Text(item.combo.displayString)
                                    .foregroundStyle(DeskPalette.accent)
                            }
                            .font(.system(size: 11.5, weight: .medium))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(DeskPalette.insetBackground, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(DeskPalette.hairline, lineWidth: 1)
                            }
                        }
                        .buttonStyle(.plain)
                        .disabled(model.shortcutPreferences.localExceptions.count >= SystemShortcutPreferences.maximumExceptions)
                    }
                }
            }
        }
    }

    private var functionShortcutsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text("功能快捷键")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(DeskPalette.ink)
                Text("按下以下快捷键时，仅在本地触发对应功能，不会发送到被控端。")
                    .font(.system(size: 12))
                    .foregroundStyle(DeskPalette.secondary)
            }

            DeskSurfaceCard(padding: 0, cornerRadius: 10) {
                VStack(spacing: 0) {
                    ForEach(Array(LocalControlShortcut.allCases.enumerated()), id: \.element) { index, action in
                        if index > 0 { Divider() }
                        let isRecording = recordingTarget == .function(action)
                        let combo = model.shortcutPreferences.combo(for: action)
                        HStack(spacing: 10) {
                            Text(action.title)
                                .font(.system(size: 13))
                                .foregroundStyle(DeskPalette.ink)
                            Spacer(minLength: 8)
                            if isRecording {
                                Text("按下快捷键…")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(DeskPalette.accent)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(DeskPalette.selection, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                if combo != nil {
                                    Button("清除") {
                                        model.setLocalFunctionShortcut(nil, for: action)
                                        recordingTarget = nil
                                        validationHint = nil
                                    }
                                    .buttonStyle(DeskButtonStyle(.secondary, compact: true))
                                }
                                Button("取消") {
                                    recordingTarget = nil
                                    validationHint = nil
                                }
                                .buttonStyle(DeskButtonStyle(.quiet, compact: true))
                            } else {
                                if let combo {
                                    ShortcutKeycapRow(combo: combo)
                                }
                                Button("编辑") {
                                    validationHint = nil
                                    recordingTarget = .function(action)
                                }
                                .buttonStyle(DeskButtonStyle(.secondary, compact: true))
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    private func exceptionDisplayName(for combo: KeyboardShortcutCombo) -> String {
        if let suggestion = SystemShortcutPreferences.suggestedExceptions.first(where: { $0.combo == combo }) {
            return suggestion.title
        }
        return "控制端例外快捷键"
    }

    private func handleCapturedKey(keyCode: UInt16, flags: UInt64) {
        guard let target = recordingTarget else { return }
        guard let combo = KeyboardShortcutCombo(keyCode: keyCode, flags: flags) else {
            validationHint = "请至少按住一个修饰键（⌘ / ⌃ / ⌥ / ⇧）并配一个按键，或使用功能键 F1–F20。"
            return
        }
        validationHint = nil
        switch target {
        case .newException:
            if !model.addLocalShortcutException(combo) {
                validationHint = "最多可配置 \(SystemShortcutPreferences.maximumExceptions) 项例外快捷键。"
            }
        case .function(let action):
            model.setLocalFunctionShortcut(combo, for: action)
        }
        recordingTarget = nil
    }
}

private struct ShortcutKeyCaptureBridge: NSViewRepresentable {
    let active: Bool
    let onCancel: () -> Void
    let onCapture: (UInt16, UInt64) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView { NSView(frame: .zero) }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.update(active: active, onCancel: onCancel, onCapture: onCapture)
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.stop()
    }

    @MainActor
    final class Coordinator {
        private var monitor: Any?
        private var onCancel: (() -> Void)?
        private var onCapture: ((UInt16, UInt64) -> Void)?

        func update(active: Bool, onCancel: @escaping () -> Void, onCapture: @escaping (UInt16, UInt64) -> Void) {
            self.onCancel = onCancel
            self.onCapture = onCapture
            if active {
                startIfNeeded()
            } else {
                stop()
            }
        }

        private func startIfNeeded() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self else { return event }
                let rawFlags = UInt64(event.modifierFlags.rawValue)
                let relevant = rawFlags & KeyboardShortcutCombo.relevantModifierMask
                if event.keyCode == 53, relevant == 0 {
                    self.onCancel?()
                    return nil
                }
                self.onCapture?(event.keyCode, rawFlags)
                return nil
            }
        }

        func stop() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }
    }
}
