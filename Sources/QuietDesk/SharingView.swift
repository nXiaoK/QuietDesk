import SwiftUI
import AppKit
import QuietDeskCore

struct SharingView: View {
    @ObservedObject var model: DeskModel
    @ObservedObject private var tailnet: EmbeddedTailnet
    let openTraffic: () -> Void
    var openRelayWorkspace: (() -> Void)? = nil
    var updates: UpdateController? = nil

    private enum Page: String, CaseIterable {
        case sharing = "本机共享"
        case quality = "默认画质"
        case background = "后台与传输"

        var detail: String? {
            switch self {
            case .sharing: return nil
            case .quality: return "配置共享显示器、监听端口和新会话的编码上限。"
            case .background: return "管理登录启动、睡眠、文件接收及中继设置。"
            }
        }
    }

    @State private var page: Page = .sharing
    @State private var showCode = false
    @State private var pairingCopyStatus: String?
    @State private var localAddresses: [String] = []
    @State private var sharedAddress: String?
    @State private var invitationStatus: String?
    @State private var confirmingRegeneration = false
    @State private var showRestoreCodeSheet = false
    @State private var previousCode = ""
    @State private var showRelaySettings = false
    @State private var showQRCodeSheet = false
    @State private var showPermissionTroubleshooting = false
    @State private var showPairingSafety = false
    @State private var showUnattendedSetup = false
    @State private var unattendedSetupNotice: String?
    @Environment(\.locale) private var locale
    @State private var deviceToRevoke: ApprovedConnectionDevice?
    @State private var showEncodingDetails = false
    @State private var showBackgroundDetails = false
    @FocusState private var portFocused: Bool

    private var locked: Bool { model.active || model.working }
    private var listenerSettingsLocked: Bool { locked || model.mappingHosting || model.fileTransferHosting }
    private var hasUnattendedPassword: Bool { !model.needsUnattendedPassword }

    init(model: DeskModel, openTraffic: @escaping () -> Void, openRelayWorkspace: (() -> Void)? = nil,
         updates: UpdateController? = nil) {
        self.model = model
        self._tailnet = ObservedObject(wrappedValue: model.services.tailnet)
        self.openTraffic = openTraffic
        self.openRelayWorkspace = openRelayWorkspace
        self.updates = updates
    }

    var body: some View {
        DeskSettingsPageTabs(tabs: Page.allCases.map { ($0, $0.rawValue) }, selection: $page) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    DeskSettingsPageHeading(title: page.rawValue, detail: page.detail)

                    if page != .background, let notice = model.fileTransferNotice {
                        DeskSurfaceCard(padding: 14) {
                            fileTransferResult(notice)
                        }
                    }

                    switch page {
                    case .sharing:
                        sharingStatus
                        DeskSettingsColumns(minimumColumnWidth: 340) {
                            connectionInformation
                        } trailing: {
                            permissionHealth
                        }
                        AccountSharingSettings(account: model.services.account, model: model, hasManualCode: !model.hostCode.isEmpty)
                        UnattendedSharingSettings(account: model.services.account, model: model)
                        AccountIDSharingSettings(account: model.services.account)
                        ManagedHostRecoverySettings(account: model.services.account)
                        if locked { sharingLockedNoticeGroup }
                        DeskSettingsColumns(minimumColumnWidth: 340) {
                            pairingManagement
                        } trailing: {
                            approvedConnections
                        }
                        presentationControls
                        if model.presentationRoom == nil {
                            BrowserHostView(blocked: locked, account: model.services.account)
                        }
                    case .quality:
                        if listenerSettingsLocked {
                            qualityLockNotice
                        }
                        DeskSettingsColumns(minimumColumnWidth: 340) {
                            displayAndListener
                        } trailing: {
                            defaultEncoding
                        }
                    case .background:
                        DeskSettingsColumns(minimumColumnWidth: 340) {
                            launchSettings
                                .onAppear { model.refreshLoginStatus() }
                                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                                    model.refreshLoginStatus()
                                }
                        } trailing: {
                            VStack(alignment: .leading, spacing: 18) {
                                clipboardAndFiles
                                standaloneFiles
                                relaySettings
                            }
                        }
                    }
                }
                .frame(maxWidth: 1000, alignment: .leading)
                .padding(.horizontal, 22)
                .padding(.vertical, 20)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
        }
        .toggleStyle(.switch)
        .controlSize(.small)
        .onAppear {
            model.prepareHostCode()
            model.refreshApprovedConnectionDevices()
            refreshLocalAddresses()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refreshLocalAddresses() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            showQRCodeSheet = false
        }
        .onChange(of: page) { _, newPage in
            if newPage != .sharing {
                previousCode = ""
                showCode = false
                showQRCodeSheet = false
            }
        }
        .onDisappear {
            previousCode = ""
            showCode = false
            showQRCodeSheet = false
        }
        .sheet(isPresented: $showQRCodeSheet) {
            ConnectionQRCodeSheet(
                model: model,
                tailnet: tailnet,
                localAddresses: localAddresses,
                initialAddress: invitationAddress
            ) {
                showQRCodeSheet = false
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UnattendedSharingSettings.changed)) { _ in unattendedSetupNotice = nil }
        .sheet(isPresented: $showUnattendedSetup) {
            VStack(alignment: .leading, spacing: 16) {
                ScrollView {
                    UnattendedSharingSettings(account: model.services.account, model: model)
                }
                HStack {
                    Button(QuietDeskText.text("取消", locale: locale), role: .cancel) { showUnattendedSetup = false }
                    Spacer()
                    if let unattendedSetupNotice {
                        Text(QuietDeskText.text(unattendedSetupNotice, locale: locale)).font(.caption).foregroundStyle(DeskPalette.coral)
                    }
                    Button(QuietDeskText.text("开启共享", locale: locale)) {
                        guard hasUnattendedPassword else {
                            unattendedSetupNotice = "请先设置并保存六位无人值守密码"
                            return
                        }
                        showUnattendedSetup = false
                        model.startHosting()
                    }
                    .buttonStyle(DeskButtonStyle(.primary))
                }
            }
            .padding(20)
            .frame(width: 490, height: 460)
        }
        .sheet(isPresented: $showRelaySettings) {
            RelaySettingsView(
                enabled: model.relayEnabled,
                nodes: model.manualRelayNodes,
                deviceID: model.relayDeviceID,
                locked: model.relaySettingsLocked,
                nodeNames: model.manualRelayNodeNames, accountNodes: model.accountRelayNodes,
                measurements: model.relayNodeMeasurements,
                nodeInfos: model.relayNodeInfos,
                probing: model.relayProbing,
                measure: { model.measureRelayNodes() },
                loadTrust: model.relayCertificate,
                saveNode: model.saveRelayNode(address:name:accessCode:certificate:),
                save: model.saveRelayConfiguration(enabled:nodes:nodeNames:deviceID:)
            )
        }
        .sheet(isPresented: $showRestoreCodeSheet) {
            restorePreviousCodeSheet
        }
        .confirmationDialog("撤销设备信任？",
                            isPresented: Binding(get: { deviceToRevoke != nil }, set: { if !$0 { deviceToRevoke = nil } }),
                            titleVisibility: .visible, presenting: deviceToRevoke) { device in
            Button("撤销信任", role: .destructive) {
                model.revokeApprovedConnectionDevice(id: device.id)
                deviceToRevoke = nil
            }
        } message: { device in
            Text("「\(device.name)」下次免配对码连接时需要重新确认。")
        }
        .onReceive(NotificationCenter.default.publisher(for: SystemQuitHandler.dismissSheets)) { _ in
            showRelaySettings = false
            showQRCodeSheet = false
            showRestoreCodeSheet = false
            confirmingRegeneration = false
            deviceToRevoke = nil
        }
    }

    // MARK: - 本机共享

    @ViewBuilder private var presentationControls: some View {
        if let room = model.presentationRoom {
            DeskSettingsRow(title: "只读演示",
                detail: "\(model.screens.first { $0.id == room.displayID }?.name ?? "所选显示器") · 已加入 \(room.viewers.count) / \(PresentationRoom.maximumViewers) 人。使用下方连接信息加入，由主持人逐人批准。") {
                Button("结束演示", role: .destructive) { model.stop() }
            }
        } else if model.canStartPresentation {
            DeskSettingsRow(title: "只读演示",
                detail: "选择显示器，逐人批准观看。支持与主持人单独发言和反向共享。电视浏览器观看使用单独的网页接入。") {
                Menu("发起演示") {
                    ForEach(model.screens, id: \.id) { screen in
                        Button(screen.name) { model.startPresentation(displayID: screen.id) }
                    }
                }
            }
        }
    }

    private var sharingStatusText: String {
        if model.presentationRoom != nil { return model.working ? "正在准备演示" : "演示已开启" }
        let sessions = model.inboundSessionRows
        if sessions.count > 1 { return "共享中 · \(sessions.count) 路连接" }
        if let session = sessions.first { return session.controlling ? "控制连接" : "仅观看连接" }
        if model.working { return "正在准备" }
        return locked ? "共享已开启" : "共享未开启"
    }

    private var sharingStatusTint: Color {
        if model.working { return DeskPalette.amber }
        return locked ? DeskPalette.emerald : DeskPalette.secondary
    }

    private var serviceStatusDetail: String? {
        guard !model.connected, !model.hasIncomingControlConnection,
              !model.status.isEmpty, model.status != "准备就绪", model.status != "共享已停止" else { return nil }
        return model.status
    }

    private var sharingStatus: some View {
        DeskSurfaceCard(padding: 16, cornerRadius: 14) {
            VStack(alignment: .leading, spacing: 12) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 14) {
                        localSharingIdentity
                        Spacer(minLength: 12)
                        sharingControls
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        localSharingIdentity
                        sharingControls
                    }
                }
                if let serviceStatusDetail {
                    Text(serviceStatusDetail)
                        .font(.system(size: 12.5))
                        .foregroundStyle(DeskPalette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }

                if model.connected || model.hasIncomingControlConnection {
                    Divider()
                    HStack(alignment: .top, spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(model.accountControllerName ?? "控制端").font(.system(size: 13, weight: .medium))
                            Text(model.status)
                                .font(.callout)
                                .foregroundStyle(DeskPalette.secondary)
                                .textSelection(.enabled)
                        }
                        Spacer(minLength: 8)
                        if model.hasIncomingControlConnection && model.presentationRoom == nil {
                            Button(QuietDeskText.text("断开控制端"), role: .destructive) { model.disconnectController() }
                                .buttonStyle(DeskButtonStyle(.danger))
                                .help("结束当前控制连接，共享保持开启；旧版控制端可能自动重连")
                        }
                    }
                    ForEach(model.inboundSessionRows) { session in
                        DisclosureGroup(session.name) {
                            HStack {
                                Text(session.status)
                                Spacer()
                                if session.selected {
                                    Button("撤销控制") { model.selectInboundController(nil) }
                                } else if session.canSelect {
                                    Button(session.controlRequested ? "批准控制交接" : "授予控制") { model.selectInboundController(session.id) }
                                }
                                if !session.presenting, model.ownsSessionDisplayMode(session.id) {
                                    Button("恢复原显示模式") { model.cancelSessionDisplayMatch(session.id) }
                                } else if !session.presenting, model.canMatchSessionDisplay(session.id) {
                                    Button("匹配本机显示模式…") { model.matchSessionDisplay(session.id) }
                                }
                                Button(session.presenting ? "移出演示" : QuietDeskText.text("断开"), role: .destructive) { model.disconnectInboundSession(session.id) }
                            }
                            if let share = model.inboundReverseShare(session.id) {
                                MacReverseShareControls(share: share)
                            }
                            if let serial = model.inboundSerialBridge(session.id) {
                                MacSerialBridgeEntry(bridge: serial) { model.openInboundSerialBridge(session.id) }
                            }
                            if let printer = model.inboundPDFPrint(session.id) {
                                MacSessionPDFPrintControls(printer: printer, host: true) { model.chooseInboundPDF(session.id) }
                            }
                            if let camera = model.inboundCamera(session.id) {
                                MacHostCameraControls(camera: camera) { model.chooseInboundCamera(session.id) }
                            }
                            if let tools = model.inboundTools(session.id) {
                                if !session.presenting {
                                    MacHostSessionToolsControls(tools: tools)
                                    if let noteID = model.inboundSessionNoteID(session.id) {
                                        SessionNoteConsent(model: model.services.account, session: noteID).id(noteID)
                                    }
                                }
                                if let collaboration = model.inboundCollaboration(session.id) {
                                    MacAnnotationControls(collaboration: collaboration, host: true)
                                    MacTalkControls(collaboration: collaboration)
                                }
                            }
                        }
                    }
                    if model.connected, let state = model.activeVideoState {
                        Divider()
                        DeskSettingsRow(title: "当前生效画面", detail: model.hostAppliedPresetTitle.map { "控制端选择：\($0)" }
                            ?? "当前会话调整不会回写默认值。") {
                            Text("\(state.settings.summary)\(model.activeVideoFormatSuffix)")
                                .font(.system(size: 13, design: .monospaced))
                                .foregroundStyle(DeskPalette.secondary)
                        }
                    }
                }
                if let displayNotice = model.sessionDisplayModeNotice {
                    Text(displayNotice).font(.callout).foregroundStyle(DeskPalette.secondary)
                }
            }
        }
    }

    private var localSharingIdentity: some View {
        HStack(spacing: 12) {
            DeskWorkspaceGlyph(symbol: "display", size: 46)
            VStack(alignment: .leading, spacing: 4) {
                Text("本机 Mac")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(DeskPalette.ink)
                Text(model.active ? "监听端口 \(model.hostPort)" : "配置端口 \(model.hostPort)")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(DeskPalette.secondary)
                    .textSelection(.enabled)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var sharingControls: some View {
        HStack(spacing: 10) {
            if model.working { ProgressView().controlSize(.small) }
            DeskPillBadge(text: sharingStatusText, symbol: "circle.fill", tint: sharingStatusTint)
                .fixedSize()
            if locked && model.presentationRoom == nil {
                Button(QuietDeskText.text("停止共享"), role: .destructive) { model.stop() }
                    .buttonStyle(DeskButtonStyle(.danger))
            } else if model.presentationRoom == nil {
                Button {
                    if !hasUnattendedPassword, model.services.account.snapshot?.phase == .loggedIn {
                        unattendedSetupNotice = nil
                        showUnattendedSetup = true
                    } else {
                        model.startHosting()
                    }
                } label: {
                    Label("开启共享", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(DeskButtonStyle(.primary))
            }
        }
        .fixedSize()
    }

    private var connectionInformation: some View {
        DeskSurfaceCard(padding: 16, cornerRadius: 14) {
            VStack(alignment: .leading, spacing: 12) {
                DeskWorkspaceCardTitle(title: "连接信息", symbol: "link")
                sharingValueRow("本机地址") { localAddressValue }
                    .help("同一局域网内可直接连接。跨网时，将连接信息中的地址替换为可访问的公网地址或域名。")
                sharingValueRow("本机配对码") {
                    HStack(spacing: 7) {
                        pairingCodeValue
                        Spacer(minLength: 0)
                        Button {
                            model.prepareHostCode()
                            showCode.toggle()
                        } label: {
                            Label(showCode ? "隐藏" : "显示", systemImage: showCode ? "eye.slash" : "eye")
                        }
                        .buttonStyle(DeskButtonStyle(.quiet, compact: true))
                        .disabled(model.hostCode.isEmpty)
                    }
                }
                invitationActions
                if let invitationStatus {
                    Text(invitationStatus)
                        .font(.caption)
                        .foregroundStyle(DeskPalette.secondary)
                }
            }
        }
    }

    private var pairingManagement: some View {
        VStack(alignment: .leading, spacing: 8) {
            DeskSettingsGroup(title: "配对码管理") {
                DeskSettingsRow(title: "配对码操作", detail: pairingCopyStatus) { pairingActions }

                if model.hostCodeNeedsSetup {
                    Divider()
                    DeskSettingsRow(
                        title: "沿用升级前的配对码",
                        detail: "如果升级前已有配对码，输入一次后原控制端不用改码就能连接。"
                    ) {
                        Button("输入原配对码…") {
                            previousCode = ""
                            showRestoreCodeSheet = true
                        }
                        .buttonStyle(DeskButtonStyle(.secondary))
                        .disabled(listenerSettingsLocked)
                    }
                }
            }

            SharingInlineHelp(
                "配对码安全说明",
                expanded: $showPairingSafety,
                lines: [
                    "持有完整配对码可发起连接，在系统与共享设置允许时也能控制这台 Mac。请只通过可信渠道交给自己的设备。",
                    "配对码保存在当前账户的本机私有文件中，由系统账户文件权限保护，未单独加密，也不再读取旧钥匙串。",
                    "重新生成配对码会让原码立即失效。共享或独立端口映射服务运行期间锁定更换。"
                ],
                tone: .warning
            )
        }
    }

    private var approvedConnections: some View {
        DeskSettingsGroup(title: "已信任设备") {
            Text("控制端留空配对码时，首次连接会在本机请求确认。")
                .font(.caption)
                .foregroundStyle(DeskPalette.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 8)
            if let error = model.approvedConnectionStorageError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(DeskPalette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 8)
            } else if model.approvedConnectionDevices.isEmpty {
                Text("暂无通过连接请求信任的设备")
                    .font(.caption)
                    .foregroundStyle(DeskPalette.secondary)
                    .padding(.bottom, 8)
            }
            ForEach(model.approvedConnectionDevices) { device in
                Divider()
                DeskSettingsRow(title: device.name, detail: device.approvedAt.formatted(date: .abbreviated, time: .shortened)) {
                    Button("撤销…") { deviceToRevoke = device }
                        .buttonStyle(DeskButtonStyle(.secondary))
                }
            }
        }
    }

    private func sharingValueRow<Value: View>(_ title: String, @ViewBuilder value: () -> Value) -> some View {
        let shape = RoundedRectangle(cornerRadius: 9)
        return VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(DeskPalette.secondary)
            value()
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, minHeight: 41, alignment: .leading)
                .background(DeskPalette.insetBackground, in: shape)
                .overlay { shape.strokeBorder(DeskPalette.hairline) }
        }
    }

    private var standaloneFiles: some View {
        DeskSettingsGroup(title: "独立文件传输") {
            if !model.distributionApprovals.isEmpty {
                FileDistributionApprovalsView(host: model)
                Divider()
            }
            DeskSettingsRow(title: "允许配对设备使用独立文件传输") {
                Toggle("允许配对设备使用独立文件传输", isOn: $model.hostFileTransferEnabled)
                    .labelsHidden()
            }
            Divider()
            DeskSettingsRow(title: "关闭桌面共享时仍接受文件传输",
                            detail: model.fileTransferHostingStatus + "\n" + QuietDeskText.text("无需屏幕录制或辅助功能权限。")) {
                Toggle("关闭桌面共享时仍接受文件传输",
                       isOn: Binding(get: { model.fileTransferHosting }, set: model.setFileTransferHosting))
                    .labelsHidden()
                    .disabled(!model.hostFileTransferEnabled)
            }
            Divider()
            DeskSettingsRow(title: "远端可访问范围") {
                Picker("远端可访问范围", selection: $model.hostFileTransferRestrictedToReceivedFiles) {
                    Text("本机个人目录与磁盘卷").tag(false)
                    Text("仅限接收文件目录").tag(true)
                }
                .labelsHidden()
                .disabled(!model.hostFileTransferEnabled || model.fileTransferSharedFolder != nil)
            }
            Divider()
            VStack(alignment: .leading, spacing: 7) {
                if let folder = model.fileTransferSharedFolder {
                    Text(folder.path).font(.caption).foregroundStyle(DeskPalette.secondary)
                        .lineLimit(1).truncationMode(.middle).help(folder.path)
                }
                HStack {
                    Button("选择共享文件夹…") {
                        Task { @MainActor in
                            if let folder = await chooseFileTransferFolder() { model.setFileTransferSharedFolder(folder) }
                        }
                    }
                    if model.fileTransferSharedFolder != nil {
                        Button("移除文件夹授权") {
                            model.hostFileTransferEnabled = false
                            model.setFileTransferSharedFolder(nil)
                        }
                    }
                }
                .buttonStyle(DeskButtonStyle(.secondary))
            }
            .padding(.vertical, 9)
        }
    }

    private var sharingLockedNoticeGroup: some View {
        VStack(alignment: .leading, spacing: 9) {
            DeskSettingsGroup(title: "共享期间锁定") {
                DeskSettingsRow(title: "监听端口") {
                    Text(model.hostPort)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(DeskPalette.secondary)
                }
                Divider()
                DeskSettingsRow(title: "默认编码上限") {
                    Text(defaultQualityTitle)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(DeskPalette.secondary)
                }
            }
            Text(model.mappingHosting || model.fileTransferHosting
                 ? "停止共享后可调整默认编码。调整监听端口还需关闭独立服务。"
                 : "停止共享后可修改以上设置。当前会话的画质调整不会回写默认值。")
                .font(.system(size: 12))
                .foregroundStyle(DeskPalette.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// The address the invitation carries: the one chosen, while this Mac still has it, otherwise the first.
    private var invitationAddress: String? {
        sharedAddress.flatMap { localAddresses.contains($0) ? $0 : nil } ?? localAddresses.first
    }

    private func refreshLocalAddresses() {
        localAddresses = ConnectionInvitation.localAddresses()
    }

    private func endpointLabel(_ address: String) -> String {
        (address.contains(":") ? "[\(address)]" : address) + ":" + model.hostPort
    }

    private var hasOnlineTailnetAddress: Bool {
        return (tailnet.official.isRunning && tailnet.official.ip != nil)
            || (tailnet.custom.isRunning && tailnet.custom.ip != nil)
    }

    private var canPresentQRCode: Bool {
        !model.hostCode.isEmpty && UInt16(model.hostPort).map({ $0 > 0 }) == true
    }

    @ViewBuilder
    private var localAddressValue: some View {
        if let address = invitationAddress {
            if localAddresses.count > 1 {
                Menu {
                    ForEach(localAddresses, id: \.self) { candidate in
                        Button(endpointLabel(candidate)) { sharedAddress = candidate; invitationStatus = nil }
                    }
                } label: {
                    Text(endpointLabel(address))
                        .font(.system(size: 13, weight: .medium, design: .monospaced))
                }
                .menuStyle(.borderlessButton)
                .help("这台 Mac 有多个网络地址，选择另一台 Mac 能访问到的那个")
                .accessibilityLabel("本机地址")
            } else {
                Text(endpointLabel(address))
                    .font(.system(size: 13, weight: .medium, design: .monospaced))
                    .foregroundStyle(DeskPalette.ink)
                    .textSelection(.enabled)
            }
        } else {
            Text(hasOnlineTailnetAddress ? "通过 Tailscale 在线" : "未连接网络")
                .font(.system(size: 13))
                .foregroundStyle(DeskPalette.secondary)
        }
    }

    @ViewBuilder
    private var invitationActions: some View {
        if invitationAddress != nil || hasOnlineTailnetAddress {
            HStack(spacing: 7) {
                if let address = invitationAddress {
                    Button {
                        invitationStatus = model.copyConnectionInvitation(address: address)
                    } label: {
                        Label("复制连接信息", systemImage: "doc.on.doc")
                    }
                    .buttonStyle(DeskButtonStyle(.secondary, compact: true))
                    .disabled(model.hostCode.isEmpty)
                    .help("把地址、端口和配对码作为一段文字复制；在另一台设备的“新建连接”里粘贴即可填好")
                }
                Button {
                    model.prepareHostCode()
                    showQRCodeSheet = true
                } label: {
                    Label("连接二维码…", systemImage: "qrcode")
                }
                .buttonStyle(DeskButtonStyle(.secondary, compact: true))
                .disabled(!canPresentQRCode)
                .help("在本地离线生成 quietdesk:// 连接二维码，供手机或平板扫码连接")
            }
        }
    }

    @ViewBuilder
    private var pairingCodeValue: some View {
        if model.hostCode.isEmpty {
            AccountManualCodeStatus(account: model.services.account)
                .font(.system(size: 13))
                .foregroundStyle(DeskPalette.secondary)
        } else {
            Text(showCode ? model.hostCode : "• • • • • • • • • • • •")
                .font(.system(size: 13, design: .monospaced))
                .foregroundStyle(DeskPalette.ink)
                .textSelection(.enabled)
                .lineLimit(showCode ? nil : 1)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel(showCode ? model.hostCode : "配对码已隐藏")
        }
    }

    private var pairingActions: some View {
        HStack(spacing: 7) {
            Button("复制") {
                model.copyHostCode()
                pairingCopyStatus = model.clipboardStatus
            }
            .buttonStyle(DeskButtonStyle(.secondary))
            .disabled(model.hostCode.isEmpty)

            Button(model.hostCode.isEmpty ? "生成新码" : "更换…") {
                if model.hostCode.isEmpty {
                    model.regenerateKey()
                } else {
                    confirmingRegeneration = true
                }
            }
            .buttonStyle(DeskButtonStyle(.secondary))
            .disabled(listenerSettingsLocked)
            .confirmationDialog("重新生成本机配对码？", isPresented: $confirmingRegeneration, titleVisibility: .visible) {
                Button("重新生成", role: .destructive) {
                    showQRCodeSheet = false
                    model.regenerateKey()
                }
                Button(QuietDeskText.text("取消"), role: .cancel) {}
            } message: {
                Text("旧配对码会立即失效。所有已配对的控制端都需要输入新配对码才能再次连接。")
            }
        }
    }

    private var restorePreviousCodeSheet: some View {
        VStack(alignment: .leading, spacing: 15) {
            VStack(alignment: .leading, spacing: 5) {
                Text("输入升级前的配对码")
                    .font(.system(size: 20, weight: .bold))
                    .accessibilityAddTraits(.isHeader)
                Text("如果升级前已有配对码，在这里输入一次，原控制端就能继续使用原码连接。")
                    .font(.system(size: 13))
                    .foregroundStyle(DeskPalette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            SecureField("输入原来的完整配对码", text: $previousCode)
                .font(.system(size: 13, design: .monospaced))
                .deskInputBox()
                .accessibilityLabel("原来的主机配对码")

            Text("不会显示或填入真实密码。")
                .font(.system(size: 12))
                .foregroundStyle(DeskPalette.muted)

            HStack(spacing: 10) {
                Spacer()
                Button(QuietDeskText.text("取消")) {
                    previousCode = ""
                    showRestoreCodeSheet = false
                }
                .buttonStyle(DeskButtonStyle(.secondary))
                .keyboardShortcut(.cancelAction)

                Button("保存原配对码") {
                    if model.restoreHostCode(previousCode) {
                        previousCode = ""
                        showRestoreCodeSheet = false
                    }
                }
                .buttonStyle(DeskButtonStyle(.primary))
                .keyboardShortcut(.defaultAction)
                .disabled(previousCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.top, 6)
        }
        .padding(26)
        .frame(width: 500)
        .deskSurface()
    }

    private var permissionHealth: some View {
        DeskSurfaceCard(padding: 16, cornerRadius: 14) {
            VStack(alignment: .leading, spacing: 10) {
                DeskWorkspaceCardTitle(title: QuietDeskText.text("系统权限"), symbol: "checkmark.shield")
                permissionRow(QuietDeskText.text("屏幕录制与系统音频"), detail: QuietDeskText.text("用于发送桌面画面"), symbol: "display",
                              granted: model.localScreenRecording, action: model.openScreenPermission)
                Divider()
                permissionRow(QuietDeskText.text("辅助功能"), detail: QuietDeskText.text("用于接收远端键盘和鼠标"), symbol: "keyboard",
                              granted: model.localAccessibility, action: model.requestAccessibility)
                Divider()
                settingToggle("允许控制端操作键盘、鼠标与自动解锁", isOn: Binding(
                    get: { model.hostAllowsRemoteControl },
                    set: { model.setHostAllowsRemoteControl($0) }
                ))
                .help("关闭后仅允许查看画面，无需撤销辅助功能授权")

                PermissionNextStepView(
                    step: .sharing(screenRecording: model.localScreenRecording, accessibility: model.localAccessibility,
                                   started: locked, allowsRemoteControl: model.hostAllowsRemoteControl),
                    compact: true
                ) { action in
                    switch action {
                    case .screenRecording: model.openScreenPermission()
                    case .accessibility: model.requestAccessibility()
                    case .inputMonitoring: model.requestInputMonitoring()
                    case .recheck: model.refreshPermissions(checkScreenCapture: true, retryCapsLock: true)
                    }
                }

                Button("授权指引与重新检测") {
                    model.refreshPermissions(checkScreenCapture: true, retryCapsLock: true)
                    if !model.localScreenRecording {
                        model.openScreenPermission()
                    } else if model.hostAllowsRemoteControl && !model.localAccessibility {
                        model.requestAccessibility()
                    }
                }
                .buttonStyle(DeskButtonStyle(.secondary, compact: true))

                DisclosureGroup("已勾选仍未生效？查看排障与当前应用路径", isExpanded: $showPermissionTroubleshooting) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("建议先将应用移到「应用程序」再授权。系统已勾选仍未生效时，请完全退出后重开；升级覆盖安装后的旧授权记录可能需要先在系统设置中移除（-），再重新拖入当前应用一次。")
                        Text("当前进程路径：\(Bundle.main.bundleURL.path)")
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                    }
                    .padding(.top, 6)
                    .fixedSize(horizontal: false, vertical: true)
                }
                .font(.caption)
                .foregroundStyle(DeskPalette.secondary)
            }
        }
    }

    private func permissionRow(
        _ title: String, detail: String, symbol: String, granted: Bool, action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 9) {
            DeskWorkspaceGlyph(symbol: symbol)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(DeskPalette.ink)
                Text(detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(DeskPalette.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            DeskPillBadge(text: granted ? QuietDeskText.text("已生效") : QuietDeskText.text("尚未生效"), symbol: "circle.fill",
                          tint: granted ? DeskPalette.emerald : DeskPalette.amber)
                .fixedSize()
            Button(action: action) {
                Image(systemName: "gearshape")
                    .font(.system(size: 12, weight: .medium))
            }
            .buttonStyle(DeskButtonStyle(.quiet, compact: true))
            .help(QuietDeskText.format("打开%@系统设置", title))
            .accessibilityLabel(QuietDeskText.format("打开%@系统设置", title))
        }
        .frame(minHeight: 38)
    }

    // MARK: - 默认画质

    @ViewBuilder
    private var qualityLockNotice: some View {
        if locked {
            DeskCalloutBox(
                title: model.working ? "共享正在准备，设置已锁定" : "共享运行中，设置已锁定",
                message: model.mappingHosting || model.fileTransferHosting
                    ? "停止共享后可调整默认编码。修改监听端口还需关闭独立服务。"
                    : "停止共享后可调整监听端口和默认编码设置。",
                symbol: "lock",
                tone: .warning
            )
        } else {
            DeskCalloutBox(
                title: "监听端口已锁定",
                message: "关闭独立服务后可调整监听端口。",
                symbol: "lock",
                tone: .warning
            )
        }
    }

    private var displayAndListener: some View {
        VStack(alignment: .leading, spacing: 9) {
            DeskSettingsGroup(title: "共享显示与监听") {
                DeskSettingsRow(title: "共享显示器") {
                    Picker("共享显示器", selection: Binding(
                        get: { model.displayID }, set: { model.chooseDisplay($0) }
                    )) {
                        ForEach(model.screens, id: \.id) { screen in Text(screen.name).tag(screen.id) }
                    }
                    .labelsHidden()
                    .frame(width: 196)
                    .disabled(model.working || model.displaySwitchWorking)
                }
                Divider()
                DeskSettingsRow(title: "监听端口") {
                    TextField("5908", text: $model.hostPort)
                        .font(.system(size: 13, design: .monospaced))
                        .focused($portFocused)
                        .deskInputBox(focused: portFocused, cornerRadius: 7, minHeight: 32)
                        .frame(width: 196)
                        .accessibilityLabel("监听端口")
                        .disabled(listenerSettingsLocked)
                }
            }
            if let notice = model.displayFallbackNotice {
                Text(notice).font(.caption).foregroundStyle(DeskPalette.secondary)
            }
        }
    }

    private var currentPreset: SessionQualityPreset? {
        SessionQualityPreset.matching(model.settings, longestEdges: StreamSettings.longestEdges,
                                      frameRates: StreamSettings.frameRates, bitRates: StreamSettings.bitRates)
    }

    /// What the owner chose as the default quality of new sessions; automatic until they choose.
    private enum DefaultQualityChoice: Hashable { case automatic, preset(SessionQualityPreset), custom }

    private var defaultQualityChoice: DefaultQualityChoice {
        guard model.chosenSettings != nil else { return .automatic }
        return currentPreset.map { .preset($0) } ?? .custom
    }

    private var defaultQualityTitle: String {
        switch defaultQualityChoice {
        case .automatic: return "自动"
        case .preset(let preset): return preset.title
        case .custom: return model.settings.summary
        }
    }

    private var defaultEncoding: some View {
        VStack(alignment: .leading, spacing: 10) {
            DeskSettingsGroup(title: "新会话默认编码上限") {
                DeskSettingsRow(title: "画质预设") {
                    Picker("画质预设", selection: Binding<DefaultQualityChoice>(
                        get: { defaultQualityChoice },
                        set: { choice in
                            switch choice {
                            case .automatic: model.useAutomaticDefaultQuality()
                            case .preset(let preset):
                                model.settings = preset.resolvedSettings(longestEdges: StreamSettings.longestEdges,
                                                                         frameRates: StreamSettings.frameRates,
                                                                         bitRates: StreamSettings.bitRates)
                            // Starts from the values in effect and makes them the owner's own, to adjust below.
                            case .custom: model.settings = model.settings
                            }
                        }
                    )) {
                        Text("自动（按线路）").tag(DefaultQualityChoice.automatic)
                        ForEach(SessionQualityPreset.sharingPresets, id: \.self) { preset in
                            Text(preset.title).tag(DefaultQualityChoice.preset(preset))
                        }
                        // Any other values show as custom; from automatic, choosing it opens the three values below.
                        if currentPreset == nil { Text("自定义").tag(DefaultQualityChoice.custom) }
                    }
                    .labelsHidden()
                    .frame(width: 196)
                }
                if model.chosenSettings == nil {
                    Divider()
                    DeskSettingsRow(title: "直连局域网地址", detail: "控制端按局域网地址直接连接时") {
                        Text(StreamSettings.automaticLocalDefault.summary)
                            .font(.system(size: 13))
                            .foregroundStyle(DeskPalette.secondary)
                    }
                    Divider()
                    DeskSettingsRow(title: "公网与中继", detail: "公网地址、域名、中继，以及尚未更新的控制端") {
                        Text(StreamSettings.automaticDefault.summary)
                            .font(.system(size: 13))
                            .foregroundStyle(DeskPalette.secondary)
                    }
                } else {
                    chosenQualityRows
                }
            }
            .disabled(locked)

            Text("当前会话画质由控制端调整，不回写默认值。")
                .font(.system(size: 12))
                .foregroundStyle(DeskPalette.secondary)

            SharingInlineHelp(
                "编码档位与兼容说明",
                expanded: $showEncodingDetails,
                lines: [
                    "H.264 / HEVC 视频始终经端到端加密传送。",
                    "静止画面最多渐进细化 4 次后停止重复编码，0 fps 属于正常省流表现。",
                    "原分辨率上限为单边 8192 像素、总计 3600 万像素。",
                    "两端硬件均支持时自动启用 HEVC，最高可选 240 fps 与 100 Mbps。"
                ]
            )
        }
    }

    @ViewBuilder
    private var chosenQualityRows: some View {
        Divider()
        DeskSettingsRow(title: "最长边") {
            Picker("最长边", selection: $model.settings.longestEdge) {
                Text("1280 · 省流").tag(1280)
                Text("1920 · 办公").tag(1920)
                Text("2560 · 清晰").tag(2560)
                Text("3840 · 高分辨率").tag(3840)
                Text(StreamSettings.resolutionLabel(StreamSettings.nativeLongestEdge))
                    .tag(StreamSettings.nativeLongestEdge)
            }
            .labelsHidden()
            .frame(width: 196)
        }
        Divider()
        DeskSettingsRow(title: "帧率上限") {
            Picker("帧率上限", selection: $model.settings.framesPerSecond) {
                ForEach(StreamSettings.frameRates, id: \.self) { Text("\($0) fps").tag($0) }
            }
            .labelsHidden()
            .frame(width: 196)
        }
        Divider()
        DeskSettingsRow(title: "目标码率") {
            Picker("目标码率", selection: $model.settings.megabits) {
                ForEach(StreamSettings.bitRates, id: \.self) { Text("\($0) Mbps").tag($0) }
            }
            .labelsHidden()
            .frame(width: 196)
        }
    }

    // MARK: - 后台与传输

    private var launchSettings: some View {
        VStack(alignment: .leading, spacing: 8) {
            DeskSettingsGroup(title: "启动与共享") {
                if model.loginNeedsApproval {
                    DeskSettingsRow(title: "登录自动启动") {
                        Text("系统未允许")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(DeskPalette.amber)
                    }
                    Divider()
                    DeskSettingsRow(title: "登录启动设置", detail: "请在系统设置 → 通用 → 登录项与扩展中允许 QuietDesk。") {
                        Button("在系统设置中允许…") { LaunchSettings.openSettings() }
                            .buttonStyle(DeskButtonStyle(.secondary))
                    }
                } else {
                    settingToggle("登录启动", isOn: Binding(
                        get: { model.loginEnabled }, set: { model.setLoginEnabled($0) }
                    ))
                }
                Divider()
                settingToggle("启动后自动开启本机共享", isOn: $model.autoStartSharing)
                Divider()
                settingToggle("登录自动启动时最小化主窗口", isOn: $model.minimizeAtLogin)
                Divider()
                settingToggle("接通外部电源时阻止空闲睡眠", isOn: $model.preventHostSleepOnExternalPower)
                Divider()
                settingToggle("允许 Bonjour 局域网发现", isOn: $model.lanDiscoveryAdvertiseEnabled)
                if let updates, updates.enabled {
                    Divider()
                    SharingAutoUpdateToggleRow(updates: updates)
                }
            }

            ManagedMacSettings(model: model, lifecycle: model.managedMac, account: model.services.account)

            SharingInlineHelp(
                "后台共享说明",
                expanded: $showBackgroundDetails,
                lines: [
                    "应用运行于用户态，macOS 登录前或 FileVault 解锁前无法共享。",
                    "关闭主窗口后共享仍在菜单栏后台运行。完全退出 QuietDesk 会停止共享。",
                    "开启阻止空闲睡眠后只在外部供电时生效。使用电池时允许系统正常睡眠。",
                    "开启共享后可同时在「全部设备」中连接其他设备。",
                    "局域网发现只广播设备名称与匿名标识，控制端仍须凭配对码完成加密认证。"
                ]
            )
        }
    }

    private var clipboardAndFiles: some View {
        VStack(alignment: .leading, spacing: 9) {
            DeskSettingsGroup(title: "剪贴板与文件接收") {
                settingToggle("双向按需同步文字、图片与文件", isOn: Binding(
                    get: { model.clipboardEnabled }, set: { model.setClipboardEnabled($0) }
                ))
                Divider()
                DeskSettingsRow(title: "接收文件目录") {
                    HStack(spacing: 7) {
                        Button("打开目录") { model.openReceivedFiles() }
                            .buttonStyle(DeskButtonStyle(.secondary))
                            .help(ClipboardSync.receivingDirectory)
                        if let id = model.receivingFileID {
                            Button("中断接收", role: .destructive) { model.cancelFileReception(id: id) }
                                .buttonStyle(DeskButtonStyle(.danger))
                        }
                    }
                }
                Divider()
                DeskSettingsRow(title: "接收活动", detail: model.clipboardStatus.isEmpty ? nil : model.clipboardStatus) {
                    HStack(spacing: 10) {
                        if model.clipboardStatus.isEmpty {
                            Text("当前无传输")
                                .font(.system(size: 13))
                                .foregroundStyle(DeskPalette.secondary)
                        }
                        Button("地址流量…", action: openTraffic)
                            .buttonStyle(DeskButtonStyle(.secondary))
                    }
                }
                .textSelection(.enabled)
                if let notice = model.fileTransferNotice {
                    Divider()
                    fileTransferResult(notice).padding(.vertical, 10)
                } else if model.receivedFilesKeptInFolder {
                    Divider()
                    Text(ClipboardSync.keptFilesNotice)
                        .font(.caption)
                        .foregroundStyle(DeskPalette.secondary)
                        .padding(.vertical, 10)
                }
            }
            Text("文字/图片在粘贴时按需拉取；文件逐次确认后下载。登录启动被系统拒绝时明确显示未允许。")
                .font(.system(size: 12))
                .foregroundStyle(DeskPalette.secondary)
        }
    }

    private func fileTransferResult(_ notice: FileTransferNotice) -> some View {
        FileTransferResultView(
            notice: notice,
            openFolder: { model.openReceivedFiles() },
            dismiss: { model.dismissReceivedFilesNotice() }
        )
    }

    private var relaySettings: some View {
        DeskSettingsGroup(title: "自托管中继") {
            DeskSettingsRow(title: "中继状态", detail: model.relayEnabled ? model.relayHostStatus : "未启用") {
                Button("配置中继…") {
                    if let openRelayWorkspace { openRelayWorkspace() } else { showRelaySettings = true }
                }
                .buttonStyle(DeskButtonStyle(.secondary))
            }
            if model.relayEnabled {
                let registered = model.registeredRelayNodeAddresses
                ForEach(registered, id: \.self) { node in
                    Divider()
                    DeskSettingsRow(title: model.relayNodeDisplayName(node), detail: node) {
                        let info = model.relayNodeInfos[node]
                        RelayNodeStatusBadge(status: info?.versionStatus ?? .unknown, capabilities: info?.capabilities ?? [])
                    }
                }
                if registered.contains(where: needsRelayUpgrade) {
                    Text("部分已登记节点未提供双端口打洞能力，可升级中继镜像或程序。")
                        .font(.caption)
                        .foregroundStyle(DeskPalette.secondary)
                }
                if !model.relayDeviceID.isEmpty {
                    Divider()
                    DeskSettingsRow(title: "本机设备标识") {
                        Text(model.relayDeviceID)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(DeskPalette.secondary)
                            .textSelection(.enabled)
                    }
                }
                Divider()
                RelayPeerAssistPicker(model: model).padding(.vertical, 10)
            }
        }
    }

    private func needsRelayUpgrade(_ node: String) -> Bool {
        guard let info = model.relayNodeInfos[node], !info.capabilities.contains("dualProbe") else { return false }
        switch info.versionStatus {
        case .legacyUnversioned, .updatable: return true
        case .unknown, .upToDate: return false
        }
    }

    private func settingToggle(_ title: String, isOn: Binding<Bool>) -> some View {
        DeskSettingsRow(title: title) {
            Toggle(title, isOn: isOn).labelsHidden()
        }
    }
}

private struct SharingInlineHelp: View {
    let title: String
    @Binding var expanded: Bool
    let lines: [String]
    let tone: DeskCalloutBox<EmptyView>.Tone

    init(_ title: String, expanded: Binding<Bool>, lines: [String],
         tone: DeskCalloutBox<EmptyView>.Tone = .info) {
        self.title = title
        self._expanded = expanded
        self.lines = lines
        self.tone = tone
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                expanded.toggle()
            } label: {
                HStack(spacing: 6) {
                    Label(title, systemImage: "info.circle")
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .accessibilityHidden(true)
                }
            }
            .buttonStyle(DeskButtonStyle(.quiet))
            .accessibilityValue(expanded ? "已展开" : "已收起")

            if expanded {
                DeskCalloutBox(message: lines.map { "• " + $0 }.joined(separator: "\n"), tone: tone)
            }
        }
    }
}

private struct SharingAutoUpdateToggleRow: View {
    @ObservedObject var updates: UpdateController

    var body: some View {
        let title = "非远程控制时自动更新并恢复共享"
        DeskSettingsRow(title: title) {
            Toggle(title, isOn: Binding(
                get: { updates.autoInstallPreference }, set: { updates.setAutomaticInstall($0) }
            ))
            .labelsHidden()
        }
    }
}

private struct UnattendedSharingSettings: View {
    @ObservedObject var account: AccountModel
    @ObservedObject var model: DeskModel
    @Environment(\.locale) private var locale
    @State private var pin = ""
    @State private var confirmation = ""
    @State private var expiring = false
    @State private var expiresAt = Date().addingTimeInterval(86400)
    @State private var notice: String?
    @State private var existing: UnattendedPassword.Policy?

    private var owner: AccountInstallationBinding? {
        AccountInstallationBinding(snapshot: account.snapshot)
    }

    var body: some View {
        if owner != nil {
            DeskSettingsGroup(title: "") {
                VStack(alignment: .leading, spacing: 10) {
                    Text(text("无人值守授权")).font(.headline).accessibilityAddTraits(.isHeader)
                    Text(text("已验证的同账号设备输入密码后可控制桌面、读写共享文件并连接本机 SSH。不改变文件共享范围，不开启系统远程登录，不绕过系统权限或锁屏。"))
                        .font(.caption)
                        .foregroundStyle(DeskPalette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    DeskSettingsRow(title: text("六位安全密码")) {
                        SecureField(text("六位安全密码"), text: $pin)
                    }
                    DeskSettingsRow(title: text("确认安全密码")) {
                        SecureField(text("确认安全密码"), text: $confirmation)
                    }
                    Toggle(text("设置到期时间"), isOn: $expiring)
                    if expiring { DatePicker(text("到期时间"), selection: $expiresAt) }
                    if let existing {
                        Text(text(existing.isCurrent() ? "已启用无人值守密码" : "此授权已到期")).font(.caption)
                        if existing.isCurrent() {
                            Text(text("本账号设备输入一次密码后，后续连接不再询问；更新密码或撤销授权后需重新输入。")).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    HStack {
                        Button(text(existing == nil ? "启用无人值守" : "更新无人值守密码")) { save(revoke: false) }
                            .disabled(!UnattendedPassword.valid(pin) || pin != confirmation || (expiring && expiresAt <= Date()))
                        Button(text("撤销授权"), role: .destructive) { save(revoke: true) }
                            .disabled(existing == nil)
                    }
                    if let notice { Text(text(notice)).font(.caption) }
                }
                .padding(.vertical, 12)
            }
            .onChange(of: owner, initial: true) { _, _ in reload() }
            // The setup sheet and the sharing page each show one of these for the same password.
            .onReceive(NotificationCenter.default.publisher(for: Self.changed)) { _ in reload() }
        }
    }

    static let changed = Notification.Name("QuietDesk.unattendedPasswordChanged")

    private func text(_ key: String) -> String {
        QuietDeskText.text(key, locale: locale)
    }

    private func reload() {
        existing = nil
        notice = nil
        pin = ""
        confirmation = ""
        if let owner {
            do { existing = try UnattendedPassword.shared.load(owner) }
            catch { notice = error.localizedDescription }
        }
        expiring = existing?.expiresAt != nil
        expiresAt = existing?.expiresAt ?? Date().addingTimeInterval(86400)
    }

    private func save(revoke: Bool) {
        guard let owner else { return }
        do {
            if revoke {
                try UnattendedPassword.shared.remove(owner)
            } else {
                guard pin == confirmation else { return }
                try UnattendedPassword.shared.save(pin, expiresAt: expiring ? expiresAt : nil, for: owner)
            }
            model.unattendedPasswordChanged(enabled: !revoke)
            NotificationCenter.default.post(name: Self.changed, object: nil)
            reload()
            notice = revoke ? "已撤销无人值守授权" : "已保存无人值守授权"
        } catch { notice = error.localizedDescription }
    }
}

private struct AccountSharingSettings: View {
    @Environment(\.locale) private var locale
    @ObservedObject var account: AccountModel
    @ObservedObject var model: DeskModel
    let hasManualCode: Bool

    var body: some View {
        if let state = account.snapshot, state.phase == .loggedIn || state.phase == .suspended {
            let unavailable = state.phase == .suspended || account.busy
            DeskSettingsGroup(title: "账号直连") {
                Text("登录后，本账号的其他设备可以直接远程此设备，无需配对码。此设备需已开启共享。")
                    .font(.caption)
                    .foregroundStyle(DeskPalette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 8)
                Divider()
                DeskSettingsRow(title: "允许本账号设备直接连接") {
                    Toggle("允许本账号设备直接连接", isOn: Binding(
                        get: { state.settings.accountDirect },
                        set: { account.updateSettings(accountDirect: $0) }
                    )).labelsHidden()
                        .disabled(unavailable)
                }
                Divider()
                let confirmationTitle = QuietDeskText.text("普通账号连接需本机确认", locale: locale)
                DeskSettingsRow(title: confirmationTitle, detail: QuietDeskText.text("同账号设备通过无人值守密码验证后可直接连接。", locale: locale)) {
                    Toggle(confirmationTitle, isOn: Binding(
                        get: { state.settings.confirmAccountDirect },
                        set: { account.updateSettings(confirmAccountDirect: $0) }
                    )).labelsHidden()
                    .disabled(unavailable || !state.settings.accountDirect)
                }
                if state.server.features.publicDirect == true {
                    Divider()
                    AccountPublicDirectSettings(model: model, unavailableReason:
                        state.phase != .loggedIn ? "账号暂不可用，恢复后可发布。"
                        : !state.settings.accountDirect ? "请先允许本账号设备直接连接。"
                        : account.busy ? "账号操作进行中，请稍后发布。" : nil)
                }
                if !hasManualCode {
                    Divider()
                    Text("仅本账号设备和已信任设备可以连接。如需让其他设备用配对码连接，请先设置配对码。")
                        .font(.caption)
                        .foregroundStyle(DeskPalette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.vertical, 8)
                }
                if let error = account.hostPublicationError ?? account.transportError ?? account.actionError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(DeskPalette.secondary)
                        .padding(.bottom, 8)
                }
            }
        }
    }
}

private struct AccountPublicDirectSettings: View {
    @ObservedObject var model: DeskModel
    let unavailableReason: String?
    private enum Field: Hashable { case ip, port }
    @FocusState private var focused: Field?
    @State private var ip = ""
    @State private var port = ""

    private var draft: AccountPublicDirectEndpoint.Draft { .init(ip: ip, port: port) }

    private var publicationHint: String {
        if let unavailableReason { return unavailableReason }
        switch draft {
        case .missingIP: return "请输入公网 IP 地址或域名。"
        case .invalidIP: return "请输入有效的公网 IPv4、IPv6 地址或域名；不支持内网地址。"
        case .missingPort: return "请输入公网端口（1–65535）。"
        case .invalidPort: return "公网端口必须是 1–65535 之间的整数。"
        case .valid(let endpoint):
            if endpoint == model.accountPublicEndpoint {
                return model.activeHostListenerPort == nil ? "配置已保存，开启本机共享后发布。" : "公网地址和端口已保存。"
            }
            return model.activeHostListenerPort == nil ? "可先保存配置，开启本机共享后发布。" : "可以发布公网地址和端口。"
        }
    }

    private var canPublish: Bool {
        guard unavailableReason == nil, case .valid(let endpoint) = draft else { return false }
        return endpoint != model.accountPublicEndpoint
    }

    private func publish() {
        guard canPublish, case .valid(let endpoint) = draft else { return }
        model.setAccountPublicEndpoint(endpoint)
        ip = endpoint.ip
        port = String(endpoint.port)
        focused = nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(QuietDeskText.text("公网直连")).font(.headline)
            Text(QuietDeskText.text("可选：仅向本账号设备发布已有的公网 IP 或域名和端口，不会自动开启路由器端口。"))
                .font(.caption)
                .foregroundStyle(DeskPalette.secondary)
            HStack {
                TextField(QuietDeskText.text("公网 IP 或域名"), text: $ip)
                    .focused($focused, equals: .ip)
                    .onSubmit { focused = .port }
                    .deskInputBox(focused: focused == .ip)
                    .contentShape(Rectangle())
                    .simultaneousGesture(TapGesture().onEnded { focused = .ip })
                TextField(QuietDeskText.text("公网端口"), text: $port)
                    .focused($focused, equals: .port)
                    .onSubmit(publish)
                    .deskInputBox(focused: focused == .port)
                    .contentShape(Rectangle())
                    .simultaneousGesture(TapGesture().onEnded { focused = .port })
                    .frame(width: 94)
                Button(QuietDeskText.text("发布"), action: publish)
                .buttonStyle(DeskButtonStyle(.primary))
                .disabled(!canPublish)
                Button(QuietDeskText.text("停止发布")) {
                    model.setAccountPublicEndpoint(nil)
                    ip = ""
                    port = ""
                }
                .buttonStyle(DeskButtonStyle(.secondary))
                .disabled(unavailableReason != nil || model.accountPublicEndpoint == nil)
            }
            Text(QuietDeskText.text(publicationHint))
                .font(.caption)
                .foregroundStyle(DeskPalette.secondary)
        }
        .padding(.vertical, 8)
        .onAppear {
            ip = model.accountPublicEndpoint?.ip ?? ""
            port = model.accountPublicEndpoint.map { String($0.port) } ?? ""
        }
    }
}

private struct AccountManualCodeStatus: View {
    @ObservedObject var account: AccountModel

    var body: some View {
        Text(account.isLoggedIn ? "待配置" : "尚未生成")
    }
}

private struct ManagedHostRecoverySettings: View {
    @ObservedObject var account: AccountModel
    @State private var confirmReset = false

    var body: some View {
        if account.managedHostMode != .personal {
            Text(account.managedHostMode == .organization ? ManagedHostMode.reason : ManagedHostMode.unavailable)
                .foregroundStyle(.secondary)
        }
        if account.managedHostBound, account.snapshot?.phase == .loggedOut {
            Button("解除本机受管绑定…", role: .destructive) { confirmReset = true }
                .confirmationDialog("解除后可重新开启个人共享。仅在确认此设备已退出组织管理时继续。",
                                    isPresented: $confirmReset) {
                    Button("解除本机受管绑定", role: .destructive) { account.clearManagedHostBinding() }
                }
        }
    }
}
