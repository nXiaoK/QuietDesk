import AppKit
import QuietDeskCore
import SwiftUI

/// Local navigation belongs to the session, never to the remote peer. The
/// four sections remain stable when grants arrive or are withdrawn.
struct SessionToolDrawer<Transfer: View>: View {
    @ObservedObject var model: DeskModel
    @Binding var tab: SessionDrawerTab
    let close: () -> Void
    let openApps: () -> Void
    let typeText: () -> Void
    let openMapping: () -> Void
    let openFiles: () -> Void
    @ViewBuilder let transfer: () -> Transfer

    private var available: [SessionDrawerTab] {
        SessionDrawerTab.allCases.filter { $0.available(model.sessionToolsPresentation, applicationOnly: model.viewerApplications.applicationOnly) }
    }
    private var section: SessionDrawerTab { available.contains(tab) ? tab : available.first ?? .devices }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(section.title).font(.system(size: 14, weight: .semibold))
                Spacer()
                Button(action: close) { Image(systemName: "xmark").frame(width: 24, height: 24) }
                    .buttonStyle(.plain)
                    .accessibilityLabel(QuietDeskText.text("收起会话工具"))
            }.padding(.horizontal, 14).padding(.vertical, 9)
            HStack(spacing: 3) {
                ForEach(available) { item in
                    Button { tab = item } label: {
                        VStack(spacing: 4) {
                            Image(systemName: item.symbol).font(.system(size: 14))
                            Text(item.title).font(.system(size: 10.5, weight: .medium))
                                .lineLimit(2).minimumScaleFactor(0.84).multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity, minHeight: 51)
                        .foregroundStyle(item == section ? DeskPalette.accent : DeskPalette.secondary)
                        .background(item == section ? DeskPalette.selection : Color.clear, in: RoundedRectangle(cornerRadius: 8))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(item == section ? [.isSelected] : [])
                    .accessibilityIdentifier("session.drawer." + item.rawValue)
                }
            }.padding(.horizontal, 8).padding(.bottom, 8)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if !model.connected {
                        Label(QuietDeskText.text(model.reconnecting ? "正在重连" : "未连接"), systemImage: "network.slash")
                    } else {
                        switch section {
                        case .collaboration: collaborate
                        case .files: files
                        case .capture: capture
                        case .devices: devices
                        }
                    }
                }
                .font(.system(size: 12.5)).toggleStyle(.switch).controlSize(.small)
                .buttonStyle(DeskButtonStyle(.secondary, compact: true))
                .frame(maxWidth: .infinity, alignment: .leading).padding(12)
            }
            .scrollBounceBehavior(.basedOnSize)
            .id(section)
        }
        .background(DeskPalette.sidebarBackground)
        .foregroundStyle(DeskPalette.ink)
        .onExitCommand(perform: close)
        .accessibilityIdentifier("session.tools")
    }

    private func card<Content: View>(_ title: String, _ symbol: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(QuietDeskText.text(title), systemImage: symbol)
                .font(.system(size: 12, weight: .semibold)).foregroundStyle(DeskPalette.ink)
                .accessibilityAddTraits(.isHeader)
            content()
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(DeskPalette.cardBackground, in: RoundedRectangle(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(DeskPalette.hairline, lineWidth: 0.7) }
    }

    @ViewBuilder private var collaborate: some View {
        let tools = model.viewerSessionTools
        card("会话聊天", "bubble.left.and.bubble.right") {
            SessionViewerChat(tools: tools)
        }
        let collaboration = model.viewerCollaboration
        card("画面标注", "pencil.tip") {
            if collaboration.annotationAvailable {
                MacAnnotationControls(collaboration: collaboration, drawingChanged: model.setViewerAnnotationDrawing)
            } else {
                Text(QuietDeskText.text("对方未开放标注。")).foregroundStyle(DeskPalette.secondary)
            }
            if !model.viewerInPresentation { MacPenControls(collaboration: collaboration) }
        }
        if model.viewerReverseShare.available || model.viewerControlHandoff.available {
            card("协作", "person.2") {
                MacReverseShareControls(share: model.viewerReverseShare)
                if !model.viewerInPresentation {
                    MacControlHandoffControls(handoff: model.viewerControlHandoff,
                        controlling: model.canControl && model.viewerPermits(.input),
                        canRequest: model.connected && !model.viewerViewOnlyLock,
                        request: model.requestViewerControlHandoff)
                }
            }
        }
    }

    @ViewBuilder private var files: some View {
        let state = model.sessionToolsPresentation
        if let offer = model.pendingFileOffer {
            ClipboardFilePromptView(offer: offer, peerName: model.remoteName, charge: model.clipboardCharge,
                                    checking: model.checkingClipboardCharge) { accept, reviewed in
                model.respondToViewerFileOffer(offer, accept: accept, reviewed: reviewed)
            }
            .id(model.clipboardOfferGeneration)
        } else {
            transfer()
        }
        if state.standaloneServicesAvailable {
            card("文件中心", "folder") {
                Button(QuietDeskText.text("传送文件"), action: openFiles)
                    .disabled(!state.fileTransferAvailable)
            }
        }
        card("剪贴板", "doc.on.clipboard") {
            Toggle(QuietDeskText.text("剪贴板双向同步"), isOn: Binding(get: { model.clipboardEnabled }, set: model.setClipboardEnabled))
            Text(QuietDeskText.text("复制本身不传内容，粘贴时按需拉取")).font(.caption).foregroundStyle(DeskPalette.secondary)
            HStack {
                Button(QuietDeskText.text("发送本机文字")) { model.pushClipboard() }
                    .disabled(!model.clipboardEnabled || !model.viewerPermits(.clipboardToHost))
                Button(QuietDeskText.text("获取远端文字")) { model.pullClipboard() }
                    .disabled(!model.clipboardEnabled || !model.viewerPermits(.clipboardToViewer))
            }
        }
        card("接收文件目录", "tray.and.arrow.down") {
            HStack {
                Button(QuietDeskText.text("打开目录")) { model.openReceivedFiles() }.help(ClipboardSync.receivingDirectory)
                if let id = model.receivingFileID {
                    Button(QuietDeskText.text("中断接收"), role: .destructive) { model.cancelFileReception(id: id) }
                }
            }
        }
    }

    @ViewBuilder private var capture: some View {
        card("保存截图", "camera.viewfinder") {
            SessionCaptureActions(model: model, tools: model.viewerSessionTools)
        }
        if !model.viewerInPresentation {
            card("会话录制", "record.circle") {
                SessionViewerRecording(tools: model.viewerSessionTools)
                if let previous = model.previousRecordingTools {
                    MacRecordingStatus(tools: previous, previousSession: true)
                }
            }
        }
    }

    @ViewBuilder private var devices: some View {
        if model.viewerApplications.available {
            card("远程应用", "macwindow") {
                if let selection = model.viewerApplications.selection {
                    Text(verbatim: selection.windowTitle ?? selection.name).lineLimit(2)
                }
                Button(QuietDeskText.text("切换远程应用或窗口…"), action: openApps)
                    .disabled(model.viewerApplications.busy || model.inputOnlyActive)
                if !model.viewerApplications.applicationOnly && model.viewerApplications.selection != nil {
                    Button(QuietDeskText.text("返回完整桌面")) { model.viewerApplications.desktop() }
                        .disabled(model.viewerApplications.busy)
                }
            }
        }
        card("模拟键入", "keyboard") {
            if model.remoteTypingWorking {
                Button(QuietDeskText.text("停止模拟键入"), role: .destructive) { model.cancelRemoteTypedText() }
            } else {
                let canType = model.remoteTypingUnavailableReason == nil && model.viewerPermits(.input)
                if !model.viewerApplications.applicationOnly {
                    Button(QuietDeskText.text("键入剪贴板")) { model.typeLocalClipboardText() }.disabled(!canType)
                }
                Button(QuietDeskText.text(model.viewerApplications.selection == nil ? "输入文字 / 密码…" : "本机选词输入…"),
                       action: typeText).disabled(!canType)
            }
            if let message = model.remoteTypingUnavailableReason ?? (model.remoteTypingStatus.isEmpty ? nil : model.remoteTypingStatus) {
                Text(verbatim: message).font(.caption).foregroundStyle(DeskPalette.secondary)
            }
        }
        if !model.viewerApplications.applicationOnly {
            if !model.isDesktopIDSession && !model.viewerApplications.scoped {
                card("交互式终端", "terminal") {
                    TerminalViewerControls(terminal: model.viewerTerminal)
                        .onAppear { model.viewerTerminal.accessChanged() }
                    Divider()
                    Button(QuietDeskText.text("端口映射"), action: openMapping)
                }
                card("串口转发", "cable.connector") {
                    MacViewerSerialControls(model: model, bridge: model.viewerSerialBridge)
                }
            }
            card("PDF 打印与摄像头", "printer") {
                MacSessionPDFPrintControls(printer: model.viewerPDFPrint, sessionWindow: { model.canvas.window })
                Divider()
                MacCameraAvailability(camera: model.viewerCamera)
                MacViewerCameraStatus(camera: model.viewerCamera)
            }
            if !model.viewerApplications.scoped {
                card("远端系统", "desktopcomputer") {
                    ForEach(RemoteDesktopAction.inlineOrder + [.lockScreen], id: \.self) { action in
                        if model.supportsDesktopAction(action) {
                            Button { model.sendDesktopAction(action) } label: {
                                Label(QuietDeskText.text(action.compactTitle), systemImage: action.toolbarSymbol)
                            }
                            .disabled(model.desktopActionUnavailableReason != nil || !model.viewerPermits(action.requiredSessionPermissions))
                            .help(action.helpText(unavailableReason: model.desktopActionUnavailableReason, privacyEnabled: model.sessionEffects.privacy))
                        }
                    }
                    MacViewerSessionToolsControls(tools: model.viewerSessionTools)
                }
            }
        }
    }
}

private struct SessionViewerChat: View {
    @ObservedObject var tools: ViewerSessionTools
    var body: some View {
        if tools.hasChat && tools.allows(.chat) {
            SessionChatControls(localConsent: tools.localChatConsent, peerConsent: tools.peerChatConsent,
                                transcript: tools.transcript, consent: tools.setChatConsent, send: tools.sendChat)
        } else {
            Text(QuietDeskText.text("对方未开放聊天。")).foregroundStyle(DeskPalette.secondary)
        }
    }
}

private struct SessionCaptureActions: View {
    @ObservedObject var model: DeskModel
    @ObservedObject var tools: ViewerSessionTools
    var body: some View {
        let permitted = tools.snapshot?.permissions.contains([.view, .screenshot]) == true
        Button(QuietDeskText.text("保存当前画面…")) { model.saveRemoteScreenshot() }
            .disabled(!permitted || model.waitingForFirstFrame || model.sessionInputSuspended)
        if !permitted { Text(QuietDeskText.text("请让对方允许本次会话保存截图。")).font(.caption) }
    }
}

private struct SessionViewerRecording: View {
    @ObservedObject var tools: ViewerSessionTools
    var body: some View {
        if tools.hasRecording { MacRecordingControls(tools: tools) }
        else { Text(QuietDeskText.text("对方未开放录制。")).foregroundStyle(DeskPalette.secondary) }
    }
}

/// Observe the live controllers themselves, including requests arriving when
/// the drawer is collapsed. No camera image is displayed over the desktop.
struct SessionActivityStrip: View {
    @ObservedObject private var camera: MacSessionCamera
    @ObservedObject private var printer: MacSessionPDFPrint
    @ObservedObject private var serial: MacSerialBridge
    @ObservedObject private var terminal: MacInteractiveTerminal
    @ObservedObject private var tools: ViewerSessionTools
    @ObservedObject private var reverse: MacReverseShare
    let readingChat: Bool
    let fileActivity: String?
    @State private var readThrough: UUID?
    private var latest: UUID? { tools.transcript.last(where: \.incoming)?.id }
    let open: (SessionDrawerTab) -> Void

    init(model: DeskModel, readingChat: Bool, fileActivity: String?, open: @escaping (SessionDrawerTab) -> Void) {
        reverse = model.viewerReverseShare
        camera = model.viewerCamera
        printer = model.viewerPDFPrint
        serial = model.viewerSerialBridge
        terminal = model.viewerTerminal
        tools = model.viewerSessionTools
        self.readingChat = readingChat
        self.fileActivity = fileActivity
        self.open = open
    }

    var body: some View {
        SessionActivityLayout {
            if reverse.phase == .invited || reverse.phase == .active || reverse.phase == .offered {
                Button { open(.collaboration) } label: {
                    Label(QuietDeskText.text(reverse.phase == .invited ? "对方邀请你共享本机屏幕"
                        : reverse.phase == .active ? "正在反向共享" : "等待对方同意观看"), systemImage: "rectangle.on.rectangle")
                }
                if reverse.phase == .active {
                    Button(QuietDeskText.text("结束反向共享"), role: .destructive) { reverse.stop() }
                }
            }
            if let fileActivity {
                Button { open(.files) } label: {
                    Label(fileActivity, systemImage: "tray.and.arrow.down").lineLimit(1).truncationMode(.tail)
                }
            }
            if serial.phase == .offered || serial.phase == .forwarding {
                Button { open(.devices) } label: {
                    Label(QuietDeskText.text(serial.phase == .offered ? "审核串口转发请求…" : "串口转发中"), systemImage: "cable.connector")
                }
            }
            if terminal.hasSession {
                Button { open(.devices) } label: { Label(QuietDeskText.text("交互式终端"), systemImage: "terminal") }
                Button(QuietDeskText.text("断开终端"), role: .destructive) { terminal.close() }
            }
            if printer.active {
                Button { open(.devices) } label: { Label(QuietDeskText.text("PDF 打印"), systemImage: "printer") }
            }
            if camera.active {
                Button { open(.devices) } label: { Label(QuietDeskText.text("摄像头共享"), systemImage: "video.fill") }
                Button(QuietDeskText.text("停止"), role: .destructive) { camera.stop() }
            }
            if tools.recordingState.canStop {
                Button { open(.capture) } label: {
                    Label(QuietDeskText.text(tools.recordingState.label ?? "会话录制"), systemImage: "record.circle.fill")
                }
                Button(QuietDeskText.text("停止录制"), role: .destructive) { tools.stopRecording() }
            }
            if !readingChat && tools.peerChatConsent && (!tools.localChatConsent || (latest != nil && latest != readThrough)) {
                Button { open(.collaboration) } label: {
                    Label(QuietDeskText.text(tools.localChatConsent ? "查看新消息" : "会话聊天"), systemImage: "bubble.left.fill")
                }
            }
        }
        .onChange(of: latest, initial: true) { _, id in
            if readingChat || id == nil { readThrough = id }
        }
        .onChange(of: readingChat) { _, reading in if reading { readThrough = latest } }
        .lineLimit(1)
        .buttonStyle(DeskButtonStyle(.secondary, compact: true))
        .controlSize(.small)
    }
}

/// Resize the footer by wrapping local actions instead of hiding a stop
/// button or stretching the window when more than one tool is active.
struct SessionActivityLayout: Layout {
    struct Row {
        var items: [(Int, CGSize)] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }
    private let spacing: CGFloat = 5

    func rows(sizes: [CGSize], limit: CGFloat) -> [Row] {
        var lines: [Row] = []
        var row = Row()
        for (index, size) in sizes.enumerated() where size.width > 0 && size.height > 0 {
            if !row.items.isEmpty && row.width + spacing + size.width > limit {
                lines.append(row)
                row = Row()
            }
            if !row.items.isEmpty { row.width += spacing }
            row.height = max(row.height, size.height)
            let width = min(size.width, limit)
            row.width += width
            row.items.append((index, CGSize(width: width, height: size.height)))
        }
        if !row.items.isEmpty { lines.append(row) }
        return lines
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let lines = rows(sizes: subviews.map { $0.sizeThatFits(.unspecified) }, limit: max(0, proposal.width ?? .infinity))
        return CGSize(width: lines.map(\.width).max() ?? 0,
                      height: lines.reduce(0) { $0 + $1.height } + spacing * CGFloat(max(0, lines.count - 1)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in rows(sizes: subviews.map({ $0.sizeThatFits(.unspecified) }), limit: bounds.width) {
            var x = bounds.midX - row.width / 2
            for (index, size) in row.items {
                subviews[index].place(at: .init(x: x, y: y + (row.height - size.height) / 2),
                                      anchor: .topLeading, proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }
}
