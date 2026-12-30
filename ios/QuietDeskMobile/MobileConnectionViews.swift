#if os(iOS)
import QuietDeskCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct MobileApplicationOnlyToggle: View {
    @Binding var enabled: Bool

    var body: some View {
        Toggle(isOn: $enabled) {
            VStack(alignment: .leading, spacing: 4) {
                Text(QuietDeskText.text("仅应用模式"))
                    .font(.subheadline.weight(.medium))
                Text(QuietDeskText.text("个人连接将直接选择远端 Mac 的应用或窗口，不能切换到完整桌面。"))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .tint(MobilePalette.brand)
        .accessibilityIdentifier("mobile.applicationOnly")
    }
}

struct MobileRootView: View {
    private enum Sheet: Hashable, Identifiable {
        case editor, invite, scanner, help, relay, outboundProxy, portMapping, preferences, update, diagnostics
        case account(MobileEnrollmentLink?)
        case files(MobileDeviceRoute), profile(MobileDeviceRoute)
        case idConnection(AccountAddress?, recordID: UUID?, mode: MobileConnectionMode = .desktop)

        var id: Self { self }
    }

    @ObservedObject var viewModel: MobileHomeViewModel
    @ObservedObject private var account: MobileAccountManager
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.verticalSizeClass) private var heightClass
    @State private var tab: MobileTab = .devices
    @State private var editorApps = false
    @State private var filter: MobileDeviceFilter = .all
    @State private var path: [MobileDeviceRoute] = []
    @State private var removing: MobileDeviceRoute?
    @State private var sheet: Sheet?
    @State private var queuedSheet: Sheet?
    @State private var sheetInFlight = false
    @State private var showingSession = false
    @State private var codeSheetAfterSession: Sheet?
    @State private var editorDraft = ConnectionEditorDraft()
    @State private var deleteCandidate: ConnectionRecord?

    init(viewModel: MobileHomeViewModel, initialTab: MobileTab = .devices) {
        _tab = State(initialValue: initialTab)
        self.viewModel = viewModel
        self.account = viewModel.account
    }

    var body: some View {
        NavigationStack(path: $path) {
            VStack(spacing: 0) {
                header
                switch tab {
                case .devices: devicesPage
                case .share: MobileSharingPage(account: account) { show(.account(nil)) }
                case .mutual: MobileCommunityPage(account: account) { show(.account(nil)) }
                case .me: settingsPage
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(MobilePalette.page.ignoresSafeArea())
            .safeAreaInset(edge: .bottom, spacing: 0) { MobileTabBar(selection: $tab) }
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: MobileDeviceRoute.self) { route in
                MobileDeviceDetails(account: account, book: account.addressBook, route: route) { peer, mode in
                    viewModel.connectAccount(peer, mode: mode)
                }
            }
        }
        .tint(MobilePalette.brand)
        .sheet(item: $sheet, onDismiss: sheetDismissed) { item in
            sheetContent(item)
                .tint(MobilePalette.brand)
        }
        .fullScreenCover(isPresented: $showingSession, onDismiss: sessionDismissed) {
            if let session = viewModel.activeSession {
                MobileSessionContainerView(session: session, onClose: closeSession) {
                    guard let address = session.idAddress else { return }
                    let recordID = session.existingIDRecord
                    let mode = MobileConnectionMode(viewOnly: session.viewOnly, applicationOnly: session.requiresApplicationOnly, files: session.openFilesWhenReady)
                    codeSheetAfterSession = .idConnection(address, recordID: recordID, mode: mode)
                    closeSession()
                }
            }
        }
        .onAppear {
            account.setForeground(scenePhase != .background)
            account.resumeIfConfigured()
        }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            // The first appearance occurs during the startup grace period.
            while !Task.isCancelled {
                viewModel.updater.maybePerformAutomaticCheck(isSessionActive: viewModel.activeSession != nil)
                do { try await Task.sleep(for: .seconds(120)) } catch { return }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .inactive { account.setForeground(phase == .active) }
        }
        .onChange(of: viewModel.activeSession != nil) { _, hasSession in
            if hasSession && !sheetInFlight {
                showingSession = true
            }
        }
        .confirmationDialog(
            "删除已保存的设备？",
            isPresented: Binding(
                get: { deleteCandidate != nil },
                set: { if !$0 { deleteCandidate = nil } }
            ),
            titleVisibility: .visible,
            presenting: deleteCandidate
        ) { record in
            Button("删除设备", role: .destructive) { viewModel.deleteRecord(record) }
        } message: { record in
            Text("将从此设备删除「\(record.displayName)」的连接记录和配对码。")
        }
        .confirmationDialog(QuietDeskText.text("从账号移除设备？"),
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible, presenting: removing) { selected in
            Button(QuietDeskText.text("从账号移除设备"), role: .destructive) {
                Task { @MainActor in
                    guard let peer = selected.resolve(account.snapshot), account.snapshot?.phase == .loggedIn else {
                        stale()
                        return
                    }
                    do { try await account.remove(peer.uuid) }
                    catch { viewModel.alertMessage = error.localizedDescription }
                }
            }
        } message: { selected in
            Text(QuietDeskText.format("「%@」将退出账号并失去同账号连接权限。", selected.resolve(account.snapshot)?.name ?? ""))
        }
        .alert(
            "提示",
            isPresented: Binding(
                get: { viewModel.alertMessage != nil && !sheetInFlight && !showingSession },
                set: { if !$0 { viewModel.alertMessage = nil } }
            )
        ) {
            Button(QuietDeskText.text("确定"), role: .cancel) { viewModel.alertMessage = nil }
        } message: {
            Text(QuietDeskText.text(viewModel.alertMessage ?? ""))
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image("QuietDeskBrand")
                .resizable()
                .scaledToFit()
                .frame(width: 30, height: 30)
                .accessibilityHidden(true)
            Text(QuietDeskText.text(tab.rawValue))
                .font(.title3.weight(.bold))
                .tracking(-0.45)
                .lineLimit(1)
                .minimumScaleFactor(0.65)
                .foregroundStyle(MobilePalette.ink)
            Spacer(minLength: 0)
            if tab == .devices {
                headerButton(QuietDeskText.text("粘贴邀请"), symbol: "doc.on.clipboard") { show(.invite) }
            }
            if tab != .me {
                headerButton(QuietDeskText.text("连接帮助"), symbol: "questionmark.circle") { show(.help) }
            }
        }
        .frame(minHeight: heightClass == .compact ? 44 : 54)
        .padding(.leading, 20)
        .padding(.trailing, 12)
        .frame(maxWidth: 610)
        .frame(maxWidth: .infinity)
    }

    private func headerButton(
        _ title: String,
        symbol: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 20, weight: .medium))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(MobilePalette.brand)
        .accessibilityLabel(Text(title))
    }

    private var devicesPage: some View {
        VStack(spacing: 10) {
            HStack(spacing: 9) {
                Image(systemName: "magnifyingglass").foregroundStyle(MobilePalette.muted).accessibilityHidden(true)
                TextField(QuietDeskText.text("搜索名称、地址或设备 ID"), text: $viewModel.searchText)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().submitLabel(.search)
                    .accessibilityIdentifier("devices.search")
                if !viewModel.searchText.isEmpty {
                    Button { viewModel.searchText = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(MobilePalette.muted).frame(width: 44, height: 44)
                    }
                    .accessibilityLabel(QuietDeskText.text("清除搜索"))
                }
            }
            .padding(.leading, 14)
            .frame(minHeight: 46).mobileCard(radius: 14)
            .padding(.horizontal, 18)
            HStack(spacing: 9) {
                shortcut("扫码", "qrcode.viewfinder", id: "scan") { show(.scanner) }
                shortcut("输 ID", "number", id: "id") {
                    if account.snapshot?.phase == .loggedIn { show(.idConnection(nil, recordID: nil)) }
                    else { show(.account(nil)) }
                }
                shortcut("新建连接", "plus", id: "new") { openEditor() }
            }
            .padding(.horizontal, 18)
            Group {
                if dynamicTypeSize.isAccessibilitySize { deviceSourcePicker.pickerStyle(.menu) }
                else { deviceSourcePicker.pickerStyle(.segmented) }
            }.padding(.horizontal, 18)
            MobileDeviceRows(home: viewModel, account: account, book: account.addressBook, filter: filter, perform: perform)
        }
        .frame(maxWidth: 680).frame(maxWidth: .infinity)
    }

    private func shortcut(_ label: String, _ symbol: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: symbol).font(.body.weight(.semibold)).accessibilityHidden(true)
                Text(QuietDeskText.text(label)).font(.caption.weight(.semibold))
                    .lineLimit(2).minimumScaleFactor(0.8)
            }
            .foregroundStyle(id == "scan" ? Color.white : MobilePalette.brand)
            .frame(maxWidth: .infinity, minHeight: heightClass == .compact ? 48 : 64)
            .background(id == "scan" ? MobilePalette.action : MobilePalette.surface, in: RoundedRectangle(cornerRadius: 13))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityIdentifier("devices." + id)
    }

    private var deviceSourcePicker: some View {
        Picker(QuietDeskText.text("设备来源"), selection: $filter) {
            ForEach(MobileDeviceFilter.allCases, id: \.self) { item in
                Text(item.title).tag(item)
            }
        }
    }

    private var settingsPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 19) {
                MobileAccountCard(snapshot: account.snapshot) { show(.account(nil)) }
                VStack(alignment: .leading, spacing: 8) {
                    sectionTitle(LocalizedStringKey(QuietDeskText.text("网络与工具")))
                        .padding(.leading, 4)
                    VStack(spacing: 0) {
                        settingsRow(
                            "自建中继",
                            subtitle: "节点、证书与线路策略",
                            symbol: "server.rack",
                            item: .relay
                        )
                        Rectangle().fill(MobilePalette.line).frame(height: 1)
                        settingsRow(
                            "出站代理",
                            subtitle: "账号、中继与设备直连",
                            symbol: "network.badge.shield.half.filled",
                            item: .outboundProxy
                        )
                        Rectangle().fill(MobilePalette.line).frame(height: 1)
                        settingsRow(
                            "TCP 端口映射",
                            subtitle: "管理本地到远端的映射",
                            symbol: "arrow.left.arrow.right.square",
                            item: .portMapping
                        )
                    }
                    .mobileCard()
                }
                VStack(alignment: .leading, spacing: 8) {
                    sectionTitle(LocalizedStringKey(QuietDeskText.text("偏好与支持")))
                        .padding(.leading, 4)
                    VStack(spacing: 0) {
                        settingsRow("偏好设置", symbol: "slider.horizontal.3", item: .preferences)
                        Rectangle().fill(MobilePalette.line).frame(height: 1)
                        settingsRow("连接帮助", symbol: "questionmark.circle", item: .help)
                        Rectangle().fill(MobilePalette.line).frame(height: 1)
                        settingsRow("检查更新", symbol: "arrow.up.circle", item: .update)
                        Rectangle().fill(MobilePalette.line).frame(height: 1)
                        settingsRow("匿名诊断报告", symbol: "doc.text.magnifyingglass", item: .diagnostics)
                    }
                    .mobileCard()
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 10)
            .padding(.bottom, 22)
            .frame(maxWidth: 610)
            .frame(maxWidth: .infinity)
        }
        .scrollIndicators(.hidden)
    }

    private func sectionTitle(_ title: LocalizedStringKey) -> some View {
        Text(title).font(.headline).foregroundStyle(MobilePalette.ink).accessibilityAddTraits(.isHeader)
    }

    private func settingsRow(_ title: String, subtitle: String? = nil, symbol: String, item: Sheet) -> some View {
        Button { show(item) } label: {
            MobileEntryRow(title: QuietDeskText.text(title), subtitle: subtitle.map { QuietDeskText.text($0) }, symbol: symbol)
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func sheetContent(_ item: Sheet) -> some View {
        switch item {
        case .editor:
            ConnectionEditorSheet(draft: editorDraft, applicationOnly: $editorApps,
                                  relayNodes: viewModel.relayNodes, onAccountLink: openEnrollment) { draft in
                try viewModel.saveAndConnect(
                    editingID: draft.editingID,
                    name: draft.name,
                    customName: draft.customName,
                    address: draft.address,
                    portText: draft.port,
                    code: draft.code,
                    tcpOnly: draft.tcpOnly,
                    wolMAC: draft.wolMAC,
                    deviceID: draft.deviceID,
                    relayStrategy: draft.relayStrategy,
                    relayEndpointAddress: draft.relayEndpointAddress,
                    accountRelayID: draft.accountRelayID,
                    relayDeviceIDText: draft.relayDeviceIDText,
                    resetApproval: draft.resetApproval, mode: .init(applicationOnly: editorApps)
                )
            }
        case .invite:
            ConnectionInviteSheet { handleScan($0, source: "邀请") }
        case .scanner:
            MobileQRScannerSheet(
                onDetected: { handleScan($0, source: "二维码") },
                onManualEntry: { openEditor() }
            )
        case .preferences:
            MobilePreferencesPage()
        case .help:
            ConnectionHelpSheet()
        case .relay:
            MobileRelaySettingsSheet(relayStore: viewModel.relayStore, currentNodes: viewModel.relayNodes) { viewModel.reload() }
        case .outboundProxy:
            MobileOutboundProxySettings()
        case .portMapping:
            MobilePortMappingSheet(manager: viewModel.portMappings, savedRecords: viewModel.savedRecords, account: account)
        case .diagnostics:
            MobileDiagnosticExportSheet()
        case .update:
            MobileUpdateSheet(updater: viewModel.updater)
        case .files(let route):
            if let peer = route.resolve(account.snapshot), route.available(account.snapshot) {
                MobileAccountFilesSheet(account: account, device: peer)
            } else { directoryChanged }
        case .profile(let route):
            if let peer = route.resolve(account.snapshot), account.addressBook.available {
                NavigationStack {
                    AccountBookEditor(book: account.addressBook, ref: peer.bookReference, title: "地址簿资料")
                }
            } else { directoryChanged }
        case .account(let link):
            MobileAccountSheet(account: account, initialLink: link)
        case .idConnection(let address, let recordID, let mode):
            MobileIDConnectionSheet(address: address, loggedIn: account.snapshot?.phase == .loggedIn,
                                    applicationOnly: mode.applicationOnly) { address, secret, apps in
                let record = recordID.flatMap { id in viewModel.savedRecords.first { $0.id == id } }
                viewModel.connectID(address, secret: secret, record: record,
                                    mode: .init(viewOnly: mode.viewOnly, applicationOnly: apps, files: mode.files && !apps))
            }
        }
    }

    private func show(_ item: Sheet) {
        if sheetInFlight {
            queuedSheet = item
            sheet = nil
        } else {
            sheetInFlight = true
            sheet = item
        }
    }

    private func sheetDismissed() {
        sheetInFlight = false
        if let next = queuedSheet {
            queuedSheet = nil
            show(next)
            return
        }
        editorDraft = ConnectionEditorDraft()
        if viewModel.activeSession != nil {
            showingSession = true
        }
    }

    private func sessionDismissed() {
        closeSession()
        if let item = codeSheetAfterSession {
            codeSheetAfterSession = nil
            show(item)
        }
    }

    private func closeSession() {
        let session = viewModel.activeSession
        viewModel.activeSession = nil
        showingSession = false
        viewModel.reload()
        session?.disconnectReportingLock { [viewModel] report in
            if let report { viewModel.alertMessage = report }
        }
    }

    private func openEditor(_ draft: ConnectionEditorDraft = ConnectionEditorDraft()) {
        editorApps = false
        editorDraft = draft
        if editorDraft.relayEndpointAddress.isEmpty {
            let first = viewModel.relayNodes.first(where: \.isEnabled)
            editorDraft.relayEndpointAddress = first?.endpoint.address ?? ""
            editorDraft.accountRelayID = first?.accountRelayID
        }
        show(.editor)
    }

    private func openEnrollment(_ link: MobileEnrollmentLink) {
        show(.account(link))
    }

    private func handleScan(_ result: MobileScannedCode, source: String) {
        switch result {
        case .invitation(let invitation): openImported(invitation, from: source)
        case .enrollment(let link): openEnrollment(link)
        }
    }

    private func openImported(_ invitation: ConnectionInvitation, from source: String) {
        var draft = ConnectionEditorDraft()
        draft.apply(invitation, source: source)
        openEditor(draft)
    }

    private func edit(_ record: ConnectionRecord) {
        openEditor(ConnectionEditorDraft(
            editingID: record.id,
            name: record.name,
            customName: record.customName,
            address: record.address,
            port: String(record.port),
            code: viewModel.store.loadPairingCode(for: record.id) ?? "",
            tcpOnly: viewModel.store.isTCPOnly(record.id),
            wolMAC: record.wakeOnLAN?.macAddress.formatted ?? "",
            deviceID: record.deviceID,
            relayStrategy: record.relay?.strategy ?? .direct,
            relayEndpointAddress: record.relay?.endpoint.address ?? "",
            accountRelayID: record.accountRelayID,
            relayDeviceIDText: (record.relay?.deviceID ?? record.knownRelayDeviceID ?? record.deviceID)?.uuidString ?? "",
            hasApprovedConnection: viewModel.store.loadApprovedConnection(for: record.id) != nil
        ))
    }

    private var directoryChanged: some View {
        MobileEmptyState(title: "设备目录已更新", message: "请返回列表重新选择设备。", symbol: "arrow.clockwise")
    }

    private func stale() { viewModel.alertMessage = "设备状态已变化，请刷新后重试。" }

    private func perform(_ entry: MobileDeviceEntry, _ action: MobileDeviceEntry.Action) {
        guard entry.enabled(action) else { return }
        let record = entry.record
        if let record, !viewModel.store.records().contains(record) { stale(); return }
        if let route = entry.route, route.resolve(account.snapshot) == nil { stale(); return }
        if let host = entry.nearby, !viewModel.discoveredHosts.contains(host) { stale(); return }
        switch action {
        case .desktop, .files, .view, .applications:
            let mode = MobileConnectionMode(viewOnly: action == .view || action == .files,
                                            applicationOnly: action == .applications, files: action == .files)
            if let route = entry.route {
                guard let peer = route.resolve(account.snapshot), route.available(account.snapshot),
                      !mode.applicationOnly || peer.mobilePlatformName == "macOS" else { stale(); return }
                if mode.files { show(.files(route)) }
                else { viewModel.connectAccount(peer, record: record, mode: mode) }
            } else if let host = entry.nearby {
                viewModel.connectNearby(host, matching: record, mode: mode)
            } else if let record {
                if AccountAddress.hasPrefix(record.address) && account.snapshot?.phase != .loggedIn {
                    show(.account(nil))
                } else {
                    viewModel.connectSaved(record, mode: mode)
                }
            }
        case .details:
            if let route = entry.route { path.append(route) }
        case .wake:
            if let record { viewModel.sendWakeOnLAN(record) }
        case .profile:
            if let route = entry.route { show(.profile(route)) }
        case .edit:
            if let record { edit(record) }
        case .save:
            if let host = entry.nearby {
                openEditor(ConnectionEditorDraft(name: host.serviceName, address: host.host, port: String(host.port), deviceID: host.deviceID))
            }
        case .delete: deleteCandidate = record
        case .remove: removing = entry.route
        }
    }
}

private struct ConnectionEditorDraft {
    var editingID: UUID?
    var name = ""
    var customName: String?
    var address = ""
    var port = "5908"
    var code = ""
    var tcpOnly = false
    var wolMAC = ""
    var deviceID: UUID?
    var relayStrategy: RelayConnectionStrategy = .direct
    var relayEndpointAddress = ""
    var accountRelayID: String?
    var relaySelection: String { MobileRelayNodeRecord.selectionID(relayEndpointAddress, accountRelayID) }
    var relayDeviceIDText = ""
    var importSource: String?
    var hasApprovedConnection = false
    var resetApproval = false

    mutating func apply(_ invitation: ConnectionInvitation, source: String) {
        address = invitation.address
        port = String(invitation.port)
        code = invitation.code
        if name.isEmpty { name = invitation.address }
        importSource = source
    }
}

private struct MobileIDConnectionSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var deviceID: String
    @State private var secret = ""
    @State private var validationMessage: String?
    let loggedIn: Bool
    let onConnect: (AccountAddress, String?, Bool) -> Void

    @State private var applicationOnly: Bool

    init(address: AccountAddress?, loggedIn: Bool, applicationOnly: Bool, onConnect: @escaping (AccountAddress, String?, Bool) -> Void) {
        _applicationOnly = State(initialValue: applicationOnly)
        _deviceID = State(initialValue: address?.displayName ?? "")
        self.loggedIn = loggedIn
        self.onConnect = onConnect
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("9 位设备 ID", text: $deviceID)
                        .keyboardType(.numberPad)
                        .textFieldStyle(.plain)
                        .accessibilityIdentifier("mobile.deviceID")
                    SecureField("验证码或访问密码", text: $secret)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("mobile.idSecret")
                } footer: {
                    Text(loggedIn ? "连接本账号的设备无需验证码。" : QuietDeskText.text("请先登录账号"))
                }
                if let validationMessage {
                    Text(validationMessage).foregroundStyle(.red)
                }
                MobileApplicationOnlyToggle(enabled: $applicationOnly)
                Button(QuietDeskText.text("连接")) { connect() }
                    .disabled(!loggedIn || deviceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .navigationTitle(QuietDeskText.text("通过设备 ID 连接"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(QuietDeskText.text("取消"), role: .cancel) { dismiss() }
                }
            }
        }
    }

    private func connect() {
        do {
            let address = try AccountIDConnection.parseAddress(deviceID)
            let value = secret.isEmpty ? nil : secret
            secret = ""
            onConnect(address, value, applicationOnly)
            dismiss()
        } catch {
            validationMessage = "请输入 9 位设备 ID"
        }
    }
}

private struct ConnectionEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State var draft: ConnectionEditorDraft
    @Binding var applicationOnly: Bool
    let relayNodes: [MobileRelayNodeRecord]
    let onAccountLink: (MobileEnrollmentLink) -> Void
    let onSaveAndConnect: (ConnectionEditorDraft) throws -> Void
    @State private var advanced = false
    @State private var inviteExpanded = false
    @State private var inviteText = ""
    @State private var revealCode = false
    @State private var errorMessage: String?

    private var isAccountAddress: Bool {
        AccountAddress.hasPrefix(draft.address.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private var title: LocalizedStringKey {
        if draft.editingID != nil { return LocalizedStringKey(QuietDeskText.text("编辑连接")) }
        return LocalizedStringKey(QuietDeskText.text(draft.importSource == nil ? "新建连接" : "确认连接信息"))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    MobilePageTitle(title: title)
                    MobileApplicationOnlyToggle(enabled: $applicationOnly)
                    if let source = draft.importSource {
                        Label(QuietDeskText.format("已填入%@中的连接信息", QuietDeskText.text(source)), systemImage: "checkmark.circle")
                            .font(.footnote)
                            .foregroundStyle(MobilePalette.success)
                    }

                    MobileField(label: LocalizedStringKey(QuietDeskText.text("设备名称（选填）"))) {
                        TextField(draft.name.isEmpty ? QuietDeskText.text("例如：办公室电脑") : draft.name,
                                  text: Binding(get: { draft.customName ?? "" }, set: { draft.customName = $0 }))
                            .accessibilityLabel(QuietDeskText.text("设备名称（选填）"))
                    }
                    if draft.relayStrategy != .relay {
                        let addressLayout = dynamicTypeSize.isAccessibilitySize
                            ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(alignment: .top, spacing: 8))
                        addressLayout {
                            MobileField(label: LocalizedStringKey(QuietDeskText.text("主机地址"))) {
                                TextField(QuietDeskText.text("IP 或域名"), text: $draft.address)
                                    .keyboardType(.URL)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    .accessibilityLabel(QuietDeskText.text("主机地址"))
                            }
                            if !isAccountAddress {
                                MobileField(label: LocalizedStringKey(QuietDeskText.text("端口"))) {
                                    TextField("5908", text: $draft.port)
                                        .keyboardType(.numberPad)
                                        .accessibilityLabel(QuietDeskText.text("端口"))
                                }
                                .frame(maxWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : 88)
                            }
                        }
                    }

                    if !isAccountAddress {
                        VStack(alignment: .leading, spacing: 5) {
                            MobileField(label: LocalizedStringKey(QuietDeskText.text("配对码（可选）"))) {
                                HStack(spacing: 0) {
                                    Group {
                                        if revealCode {
                                            TextField(QuietDeskText.text("64 位十六进制"), text: $draft.code)
                                        } else {
                                            SecureField(QuietDeskText.text("64 位十六进制"), text: $draft.code)
                                        }
                                    }
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    .font(.system(.body, design: .monospaced))
                                    .accessibilityLabel(QuietDeskText.text("配对码"))
                                    Button { revealCode.toggle() } label: {
                                        Image(systemName: revealCode ? "eye.slash" : "eye")
                                            .frame(width: 44, height: 44)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .foregroundStyle(MobilePalette.brand)
                                    .accessibilityLabel(revealCode ? QuietDeskText.text("隐藏配对码") : QuietDeskText.text("显示配对码"))
                                }
                            }
                            Text(QuietDeskText.text("留空时由对方在被控设备上确认。对方同意后，此设备可直接连接。"))
                                .font(.caption)
                                .foregroundStyle(MobilePalette.muted)
                            if draft.hasApprovedConnection && draft.code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                Toggle(QuietDeskText.text("保存并连接时重新申请授权"), isOn: $draft.resetApproval)
                                    .font(.footnote)
                            }
                        }
                        advancedOptions
                    }

                    DisclosureGroup(QuietDeskText.text("从邀请填入"), isExpanded: $inviteExpanded) {
                        InvitationInput(text: $inviteText)
                            .padding(.top, 6)
                            .onChange(of: inviteText) { _, value in
                                switch MobileScannedCode.parse(value) {
                                case .invitation(let invitation):
                                    draft.apply(invitation, source: "邀请")
                                    errorMessage = nil
                                case .enrollment(let link):
                                    onAccountLink(link)
                                case nil:
                                    break
                                }
                            }
                    }
                    .font(.footnote.weight(.semibold))
                    .tint(MobilePalette.brand)
                    .padding(.horizontal, 4)

                    if let errorMessage {
                        Label(QuietDeskText.text(errorMessage), systemImage: "exclamationmark.circle")
                            .font(.footnote)
                            .foregroundStyle(MobilePalette.danger)
                            .accessibilityIdentifier("connectionEditorError")
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
                .frame(maxWidth: 610)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(MobilePalette.page.ignoresSafeArea())
            .safeAreaInset(edge: .bottom, spacing: 0) {
                Button {
                    do {
                        try onSaveAndConnect(draft)
                        dismiss()
                    } catch {
                        errorMessage = error.localizedDescription
                        UIAccessibility.post(notification: .announcement, argument: QuietDeskText.text(error.localizedDescription))
                    }
                } label: {
                    Label(QuietDeskText.text("保存并连接"), systemImage: "arrow.right")
                }
                .buttonStyle(MobileActionStyle(prominent: true))
                .frame(maxWidth: 570)
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity)
                .background(MobilePalette.page.ignoresSafeArea(edges: .bottom))
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(MobilePalette.page, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(QuietDeskText.text("取消")) { dismiss() }
                        .frame(minWidth: 44, minHeight: 44)
                }
            }
        }
        .onAppear { advanced = draft.relayStrategy != .direct }
    }

    private var advancedOptions: some View {
        DisclosureGroup(isExpanded: $advanced) {
            VStack(alignment: .leading, spacing: 12) {
                Picker("连接策略", selection: $draft.relayStrategy) {
                    ForEach(RelayConnectionStrategy.allCases, id: \.self) { strategy in
                        Text(strategy.title).tag(strategy)
                    }
                }
                .font(.subheadline)

                if draft.relayStrategy != .direct {
                    let available = relayNodes.filter(\.isEnabled)
                    if available.isEmpty {
                        Text(QuietDeskText.text("暂无可用中继。请在「我的 → 自建中继」添加或启用节点。"))
                            .font(.footnote)
                            .foregroundStyle(MobilePalette.danger)
                    } else {
                        Picker("中继节点", selection: Binding(
                            get: { draft.relaySelection },
                            set: { selection in
                                guard let selected = available.first(where: { $0.id == selection }) else { return }
                                draft.relayEndpointAddress = selected.endpoint.address
                                draft.accountRelayID = selected.accountRelayID
                            }
                        )) {
                            if !available.contains(where: { $0.id == draft.relaySelection }) {
                                Text(QuietDeskText.text("当前不可用")).tag(draft.relaySelection)
                            }
                            ForEach(available) { node in
                                Text(node.displayTitle).tag(node.id)
                            }
                        }
                        .font(.subheadline)
                    }
                    MobileField(label: "远端中继设备 ID") {
                        TextField("设备 UUID", text: $draft.relayDeviceIDText)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .accessibilityLabel("远端中继设备 ID")
                    }
                }

                Toggle("仅使用 TCP", isOn: $draft.tcpOnly)
                    .font(.subheadline)
                    .frame(minHeight: 44)
                MobileField(label: "唤醒地址（选填）") {
                    TextField("网卡 MAC 地址", text: $draft.wolMAC)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .accessibilityLabel("唤醒地址（选填）")
                }
            }
            .padding(.top, 9)
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text("高级连接选项").font(.subheadline.weight(.semibold)).foregroundStyle(MobilePalette.ink)
                Text("中继 · 仅 TCP · 局域网唤醒").font(.caption).foregroundStyle(MobilePalette.muted)
            }
            .frame(minHeight: 44)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .mobileCard()
    }
}

private struct InvitationInput: View {
    @Binding var text: String

    var body: some View {
        MobileField(label: "连接邀请") {
            SecureField("quietdesk://…", text: $text)
                .font(.system(.body, design: .monospaced))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .accessibilityLabel(QuietDeskText.text("连接邀请"))
        }
    }
}

private struct ConnectionInviteSheet: View {
    let onImport: (MobileScannedCode) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var inviteText = ""
    @State private var invalid = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    MobilePageTitle(title: LocalizedStringKey(QuietDeskText.text("粘贴连接邀请")))
                    Text("在远端设备的共享页面复制连接信息，然后粘贴到这里。")
                        .font(.footnote)
                        .foregroundStyle(MobilePalette.muted)
                    InvitationInput(text: $inviteText)
                        .onChange(of: inviteText) { _, _ in invalid = false }
                    if invalid {
                        Text("无法识别连接邀请，请核对完整的 quietdesk:// 邀请。")
                            .font(.footnote)
                            .foregroundStyle(MobilePalette.danger)
                    }
                    Button("导入") {
                        guard let invitation = MobileScannedCode.parse(inviteText) else {
                            invalid = true
                            return
                        }
                        onImport(invitation)
                    }
                    .buttonStyle(MobileActionStyle(prominent: true))
                }
                .frame(maxWidth: 570)
                .padding(20)
                .frame(maxWidth: .infinity)
            }
            .background(MobilePalette.page.ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(QuietDeskText.text("取消")) { dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

private struct ConnectionHelpSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    MobilePageTitle(title: LocalizedStringKey(QuietDeskText.text("如何连接")))
                    Text("在 Mac、Windows 或支持屏幕共享的 Android 设备打开 QuietDesk 的共享页。扫码或复制连接邀请后，在手机上确认设备信息并连接。")
                    Text("也可以手动输入远端地址和端口，配对码可留空。")
                }
                .foregroundStyle(MobilePalette.muted)
                .frame(maxWidth: 570, alignment: .leading)
                .padding(20)
                .frame(maxWidth: .infinity)
            }
            .background(MobilePalette.page.ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button(QuietDeskText.text("完成")) { dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
private struct MobileDiagnosticExportSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var document: ReportDocument?
    @State private var exporting = false
    @State private var notice: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("最近一次主控连接。未采集的字段留空，GPU 使用率为未知。要删除已保存的报告，请在「文件」中长按该报告并选取「删除」。")
                    if let document {
                        Text(String(decoding: document.data, as: UTF8.self))
                            .font(.system(.footnote, design: .monospaced))
                    }
                    if let notice { Text(notice) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
            .navigationTitle("匿名诊断报告")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(QuietDeskText.text("关闭")) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存…") { exporting = true }
                        .disabled(document == nil)
                }
            }
        }
        .task {
            guard document == nil else { return }
            do {
                let report = DiagnosticExportRecorder.snapshot(platform: .iOS, environment: MobileViewerSession.diagnosticEnvironment)
                document = ReportDocument(data: try report.json())
            } catch { notice = "无法生成诊断报告。" }
        }
        .fileExporter(isPresented: $exporting, document: document, contentType: .json, defaultFilename: "QuietDesk-Diagnostics.json") { result in
            switch result {
            case .success: notice = "报告已保存。"
            case .failure: notice = "报告未保存，请检查位置与可用空间。"
            }
        }
    }

    private struct ReportDocument: FileDocument {
        static let readableContentTypes: [UTType] = [.json]
        let data: Data
        init(data: Data) { self.data = data }
        init(configuration: ReadConfiguration) throws {
            guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
            self.data = data
        }
        func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
            FileWrapper(regularFileWithContents: data)
        }
    }
}

#endif
