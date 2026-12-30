#if SWIFT_PACKAGE || QUIETDESK_LINKED_CORE
import QuietDeskCore
#endif
import SwiftUI

/// Separate transport authentication, confirmed privacy and audio direction.
enum SessionProtection: Equatable {
    case disconnected, encrypted, changing, curtain, dimmed

    init(authenticated: Bool, pending: Bool, privacy: Bool, dimmed: Bool) {
        if !authenticated { self = .disconnected }
        else if pending { self = .changing }
        else if privacy { self = .curtain }
        else if dimmed { self = .dimmed }
        else { self = .encrypted }
    }

    var symbol: String {
        switch self {
        case .disconnected: "shield.slash"
        case .changing: "shield.lefthalf.filled"
        case .encrypted: "lock.shield"
        case .curtain, .dimmed: "lock.shield.fill"
        }
    }

    var tint: Color {
        switch self {
        case .disconnected: DeskPalette.muted
        case .changing: DeskPalette.amber
        case .encrypted: DeskPalette.accent
        case .curtain, .dimmed: DeskPalette.emerald
        }
    }

    var title: String {
        switch self {
        case .disconnected: QuietDeskText.text("未连接")
        case .encrypted: QuietDeskText.text("已加密")
        case .changing: QuietDeskText.text("等待对方确认")
        case .curtain: QuietDeskText.text("隐私黑屏已开启")
        case .dimmed: QuietDeskText.text("内建屏幕已调暗")
        }
    }

    static func playbackSymbol(enabled: Bool, streaming: Bool) -> String {
        guard enabled else { return "speaker.slash" }
        return streaming ? "speaker.wave.2.fill" : "speaker"
    }
}

struct SessionControlPresentation: Equatable {
    enum State { case pausedReconnect, suspended, reconnecting, viewing, localViewOnly, controlling, released }
    let state: State

    init(reconnecting: Bool, sessionPaused: Bool, inputSuspended: Bool, canControl: Bool, controlling: Bool, localViewOnly: Bool = false) {
        if sessionPaused && reconnecting { state = .pausedReconnect }
        else if inputSuspended { state = .suspended }
        else if reconnecting { state = .reconnecting }
        else if !canControl { state = .viewing }
        else if localViewOnly { state = .localViewOnly }
        else { state = controlling ? .controlling : .released }
    }

    var title: String {
        switch state {
        case .pausedReconnect: return QuietDeskText.text("空闲暂停 · 返回窗口后继续连接")
        case .suspended: return QuietDeskText.text("画面暂停或恢复中 · 暂不发送键盘鼠标")
        case .reconnecting: return QuietDeskText.text("自动重连中 · 键盘鼠标暂不发送")
        case .viewing: return QuietDeskText.text("仅观看 · 共享端未允许控制或辅助功能未生效")
        case .localViewOnly: return QuietDeskText.text("仅观看 · 本机已开启键鼠防误触锁定")
        case .controlling: return QuietDeskText.text("正在控制远端 · ⌃⌥Esc 释放键盘鼠标")
        case .released: return QuietDeskText.text("已释放 · 点按画面开始控制")
        }
    }

    var symbol: String {
        switch state {
        case .pausedReconnect, .suspended: return "pause.circle"
        case .reconnecting: return "arrow.triangle.2.circlepath"
        case .viewing: return "eye"
        case .localViewOnly: return "hand.raised"
        case .controlling: return "cursorarrow.rays"
        case .released: return "cursorarrow"
        }
    }
}

enum SessionToolAction: CaseIterable {
    case releaseControl, fullScreen, sendText, receiveText, captureFrame, keyboard, portMapping, fileTransfer, privacy, traffic, endSession

    func title(fullScreen: Bool = false, hasSession: Bool = true) -> String {
        switch self {
        case .releaseControl: return QuietDeskText.text("释放控制")
        case .fullScreen: return fullScreen ? QuietDeskText.text("退出全屏") : QuietDeskText.text("进入全屏")
        case .sendText: return QuietDeskText.text("发送文字")
        case .receiveText: return QuietDeskText.text("获取文字")
        case .captureFrame: return QuietDeskText.text("截取远端画面")
        case .keyboard: return QuietDeskText.text("键盘与快捷键")
        case .portMapping: return QuietDeskText.text("TCP 端口映射")
        case .fileTransfer: return QuietDeskText.text("文件传输")
        case .privacy: return QuietDeskText.text("被控端隐私与安全")
        case .traffic: return QuietDeskText.text("设备历史流量")
        case .endSession: return hasSession ? QuietDeskText.text("断开") : QuietDeskText.text("返回连接")
        }
    }

    func symbol(fullScreen: Bool = false) -> String {
        switch self {
        case .releaseControl: return "cursorarrow"
        case .fullScreen: return fullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"
        case .sendText: return "doc.badge.arrow.up"
        case .receiveText: return "arrow.down.doc"
        case .captureFrame: return "camera.viewfinder"
        case .keyboard: return "keyboard"
        case .portMapping: return "point.3.connected.trianglepath.dotted"
        case .fileTransfer: return "arrow.left.arrow.right.square"
        case .privacy: return "lock.shield"
        case .traffic: return "chart.bar.xaxis"
        case .endSession: return "stop.circle"
        }
    }

    var help: String {
        switch self {
        case .releaseControl: return QuietDeskText.text("在本机释放键盘鼠标（⌃⌥Esc）；点按远程画面后才重新控制")
        case .fullScreen: return QuietDeskText.text("切换窗口与全屏（⌃⌘F），不结束连接")
        case .sendText: return QuietDeskText.text("发送本机剪贴板文字")
        case .receiveText: return QuietDeskText.text("获取远端剪贴板文字")
        case .captureFrame: return QuietDeskText.text("经对方授权后将当前远端画面保存为 PNG（⌃⌘S）")
        case .keyboard: return QuietDeskText.text("系统快捷键、Caps Lock 转发与本机权限的实际生效状态")
        case .portMapping: return QuietDeskText.text("在本机访问被控 Mac 允许的 TCP 服务")
        case .fileTransfer: return QuietDeskText.text("打开独立窗口，在本机与远端之间传送文件")
        case .privacy: return QuietDeskText.text("被控端防窥、静音、亮度与断开锁屏设置")
        case .traffic: return QuietDeskText.text("查看本机保存的设备历史流量")
        case .endSession: return QuietDeskText.text("结束本次远程连接，沿用原有停止与取消重连行为")
        }
    }
}

struct SessionToolsPresentation {
    let connected: Bool
    let reconnecting: Bool
    let hasSession: Bool
    let fullScreen: Bool
    let remoteName: String
    let latency: String
    let control: SessionControlPresentation
    let keyboardSummary: String
    var fileTransferAvailable = true
    var standaloneServicesAvailable = true
    var readOnlyPresentation = false

    var optionSections: [SessionOptionSection] {
        readOnlyPresentation ? [] : SessionOptionSection.allCases
    }

    var connectionSummary: String {
        if connected { return latency.isEmpty ? QuietDeskText.text("已连接") : QuietDeskText.format("已连接 · %@", latency) }
        return reconnecting ? QuietDeskText.text("正在重连") : QuietDeskText.text("未连接")
    }

    func isEnabled(_ action: SessionToolAction) -> Bool {
        switch action {
        case .sendText, .receiveText, .captureFrame: return connected
        case .fileTransfer: return standaloneServicesAvailable && fileTransferAvailable
        case .portMapping: return standaloneServicesAvailable
        case .endSession: return hasSession || fullScreen
        default: return true
        }
    }
}

enum SessionOptionSection: String, CaseIterable {
    case display = "画面与声音"
    case input = "输入与键鼠"
    case connection = "连接与传输"

    var symbol: String {
        switch self {
        case .display: return "display"
        case .input: return "computermouse"
        case .connection: return "network"
        }
    }
}

enum SessionDrawerTab: String, CaseIterable, Identifiable {
    case collaboration, files, capture, devices

    var id: Self { self }
    var title: String {
        switch self {
        case .collaboration: QuietDeskText.text("聊天与标注")
        case .files: QuietDeskText.text("文件与剪贴板")
        case .capture: QuietDeskText.text("录制与截图")
        case .devices: QuietDeskText.text("外设与终端")
        }
    }
    var symbol: String {
        switch self {
        case .collaboration: "bubble.left.and.bubble.right"
        case .files: "folder"
        case .capture: "record.circle"
        case .devices: "cable.connector"
        }
    }
    func available(_ state: SessionToolsPresentation, applicationOnly: Bool) -> Bool {
        if applicationOnly { return self == .devices || self == .capture }
        if state.readOnlyPresentation { return self == .collaboration || self == .capture }
        return true
    }
}

/// A control heartbeat alone says nothing about delivery of the picture.
/// A static desktop may also legitimately have no new frames in a sample.
enum SessionVideoStatus: Equatable {
    case waiting, recovering, suspended(String), unstable, connected

    init(waitingForFirstFrame: Bool, suspension: String?, recovering: Bool, highLoss: Bool) {
        if let suspension { self = .suspended(suspension) }
        else if waitingForFirstFrame { self = .waiting }
        else if recovering { self = .recovering }
        else if highLoss { self = .unstable }
        else { self = .connected }
    }

    var title: String {
        switch self {
        case .waiting: return QuietDeskText.text("正在等待远端首帧…")
        case .recovering: return QuietDeskText.text("正在恢复连接画面…")
        case .suspended(let reason): return QuietDeskText.text(reason)
        case .unstable: return QuietDeskText.text("网络存在波动")
        case .connected: return QuietDeskText.text("已连接")
        }
    }

    var tint: Color {
        switch self {
        case .connected: return DeskPalette.statusLight
        case .unstable: return DeskPalette.coral
        case .waiting, .recovering, .suspended: return DeskPalette.amber
        }
    }
}

#if SWIFT_PACKAGE || QUIETDESK_LINKED_CORE
/// The session owns a switch in progress, even if the user closes and reopens the popover.
struct SessionRelayControls: View {
    let current: String
    let pending: String?
    @Binding var automatic: Bool
    let load: () async throws -> [AccountIDConnection.RelayNode]
    let select: (String) -> Void
    let cancel: () -> Void
    @State private var nodes: [AccountIDConnection.RelayNode]?
    @State private var failure: String?
    @State private var refresh = 0

    private var hasAlternative: Bool { nodes?.contains { $0.id != current } == true }

    private func label(_ id: String) -> String {
        guard let name = nodes?.first(where: { $0.id == id })?.name, !name.isEmpty,
              nodes?.filter({ $0.name == name }).count == 1 else { return id }
        return name
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                if let pending {
                    ProgressView().controlSize(.small)
                    Text(QuietDeskText.format("正在准备 %@", label(pending)))
                        .lineLimit(1).truncationMode(.middle)
                        .help(nodes?.first { $0.id == pending }?.title ?? pending)
                    Spacer(minLength: 0)
                    Button(QuietDeskText.text("取消"), action: cancel)
                } else {
                    Text(QuietDeskText.text("切换线路"))
                        .fontWeight(.medium)
                        .fixedSize()
                    Spacer(minLength: 0)
                    if let nodes, hasAlternative {
                        Menu {
                            ForEach(nodes) { node in
                                Button { select(node.id) } label: {
                                    if node.id == current { Label(node.title, systemImage: "checkmark") }
                                    else { Text(verbatim: node.title) }
                                }
                                .disabled(node.id == current)
                            }
                        } label: {
                            Text(verbatim: label(current)).lineLimit(1).truncationMode(.middle)
                        }
                        .menuStyle(.borderlessButton)
                        .accessibilityLabel(QuietDeskText.text("切换线路"))
                        .accessibilityValue(label(current))
                        .help(nodes.first { $0.id == current }?.title ?? current)
                    } else {
                        Text(verbatim: label(current)).lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(DeskPalette.secondary).help(current)
                    }
                    if nodes == nil && failure == nil {
                        ProgressView().controlSize(.small)
                            .accessibilityLabel(QuietDeskText.text("正在获取节点…"))
                    } else {
                        Button { refresh += 1 } label: { Image(systemName: "arrow.clockwise") }
                            .buttonStyle(.borderless)
                            .help(QuietDeskText.text("刷新平台中继节点"))
                            .accessibilityLabel(QuietDeskText.text("刷新平台中继节点"))
                    }
                }
            }
            if let failure, pending == nil {
                Text(verbatim: failure).lineLimit(2).help(failure)
                    .font(.caption).foregroundStyle(DeskPalette.secondary)
            } else if nodes != nil || pending != nil {
                Text(QuietDeskText.text(hasAlternative || pending != nil
                    ? "仅本次会话生效，切换时画面会短暂中断。" : "暂无其他可用节点"))
                    .font(.caption).foregroundStyle(DeskPalette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Toggle(isOn: $automatic) {
                Text(QuietDeskText.text("卡顿时自动切换节点"))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch)
            .help(QuietDeskText.text("当前节点延迟持续偏高时，自动换到其他可用节点；各节点都慢时保持不动"))
        }
        .font(.system(size: 12))
        .controlSize(.small)
        .task(id: refresh) {
            failure = nil
            nodes = nil
            do {
                let options = try await load()
                if !Task.isCancelled { nodes = options }
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
    }
}
#endif

#if SWIFT_PACKAGE
struct SessionSecurityPopover: View {
    @ObservedObject var model: DeskModel
    let openDetails: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Text(QuietDeskText.text("被控端隐私与安全")).font(.system(size: 13.5, weight: .semibold))
                Spacer()
                let protection = model.sessionProtection
                DeskPillBadge(text: protection.title, symbol: protection.symbol, tint: protection.tint)
            }
            if model.connected {
                Label(QuietDeskText.text("远程会话已加密"), systemImage: "lock.fill")
                    .font(.caption).foregroundStyle(DeskPalette.secondary)
            }
            if model.supportsSessionEffects && model.connected {
                Divider()
                toggleRow(symbol: "eye.slash", title: "隐私黑屏", subtitle: "遮住被控端画面",
                          isOn: Binding(get: { model.sessionEffects.privacy }, set: model.setRemotePrivacy))
                if model.supportsDisplayDimming {
                    toggleRow(symbol: "sun.min", title: "内建屏幕亮度归零", subtitle: "仅影响被控端的内建屏幕",
                              isOn: Binding(get: { model.sessionEffects.dimBuiltInDisplay }, set: model.setRemoteDisplayDim))
                        .disabled(!model.hostDisplayDimmable && !model.sessionEffects.dimBuiltInDisplay)
                }
                toggleRow(symbol: "speaker.slash", title: "被控端本机静音", subtitle: "不影响本机播放远端声音",
                          isOn: Binding(get: { model.sessionEffects.muted }, set: model.setRemoteMuted))
                if model.supportsSessionLock || model.sessionEffects.lockOnDisconnect {
                    toggleRow(symbol: "lock", title: "结束后自动锁屏", subtitle: "断开时锁定被控端",
                              isOn: Binding(get: { model.sessionEffects.lockOnDisconnect }, set: model.setRemoteLockOnDisconnect))
                }
                if !model.mayChangeSessionEffects && !model.sessionEffectsWorking {
                    Text(QuietDeskText.text("当前会话未开放被控端设置。")).font(.caption)
                }
                if !model.sessionEffectsStatus.isEmpty {
                    Text(QuietDeskText.text(String(model.sessionEffectsStatus.prefix(200))))
                        .font(.caption).foregroundStyle(DeskPalette.secondary).lineLimit(4)
                }
            } else if model.connected {
                Text(QuietDeskText.text("对方未提供隐私控制。")).font(.caption).foregroundStyle(DeskPalette.secondary)
            }
            if model.connected && !model.viewerInPresentation && !model.viewerApplications.scoped {
                Divider()
                Button(action: openDetails) {
                    HStack {
                        Text(QuietDeskText.text("自动解锁与隐私策略…"))
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption)
                    }.contentShape(Rectangle())
                }
                .buttonStyle(.plain).font(.system(size: 12, weight: .medium)).foregroundStyle(DeskPalette.accent)
            }
        }
        .padding(14).frame(width: 312, alignment: .leading)
        .foregroundStyle(DeskPalette.ink).background(DeskPalette.cardBackground)
    }

    private func toggleRow(symbol: String, title: String, subtitle: String, isOn: Binding<Bool>) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 13))
                .foregroundStyle(DeskPalette.secondary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(QuietDeskText.text(title))
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(DeskPalette.ink)
                Text(QuietDeskText.text(subtitle))
                    .font(.system(size: 11))
                    .foregroundStyle(DeskPalette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 6)
            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(!model.mayChangeSessionEffects)
        }
    }
}
#endif
