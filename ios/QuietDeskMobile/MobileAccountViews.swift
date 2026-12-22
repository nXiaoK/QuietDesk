#if os(iOS)
import QuietDeskCore
import SwiftUI

struct MobileAccountDevicesSection: View {
    @ObservedObject var account: MobileAccountManager
    @ObservedObject private var book: AccountAddressBook
    var onConnect: (AccountPeerState) -> Void
    let query: String
    let onTeamConnect: (AccountTeamDevice) -> Void
    @State private var editor: AccountDeviceReference?
    @State private var wakeDevice: AccountPeerState?

    init(account: MobileAccountManager, query: String = "", onTeamConnect: @escaping (AccountTeamDevice) -> Void, onConnect: @escaping (AccountPeerState) -> Void) {
        self.account = account
        self.book = account.addressBook
        self.onTeamConnect = onTeamConnect
        self.onConnect = onConnect
        self.query = query.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    @State private var fileDevice: AccountPeerState?

    var body: some View {
        if let state = account.snapshot, state.phase == .loggedIn || state.phase == .suspended {
            let wakeEnabled = state.phase == .loggedIn && state.server.features.wakeRelay == true
            let peers = state.devices.filter { !$0.isSelf }
            let devices = book.ordered(peers.filter {
                query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) ||
                    String($0.nid).contains(query.replacingOccurrences(of: " ", with: "")) ||
                    book.title($0).localizedCaseInsensitiveContains(query) ||
                    book.details($0)?.localizedCaseInsensitiveContains(query) == true
            })
            VStack(alignment: .leading, spacing: 8) {
                Text("我的设备 · 个人空间")
                    .font(.headline)
                    .foregroundStyle(MobilePalette.ink)
                    .accessibilityAddTraits(.isHeader)
                AccountBookActions(book: book, peers: state.devices)
                if wakeEnabled, let local = state.devices.first(where: { $0.isSelf && $0.managedMachine != nil }) {
                    Button("本机站点设置") { wakeDevice = local }
                }
                if !state.server.reachable {
                    Text("无法连接账号服务，已登录的设备仍可互连。")
                        .font(.footnote)
                        .foregroundStyle(MobilePalette.muted)
                }
                if devices.isEmpty {
                    MobileEmptyState(title: query.isEmpty ? "还没有其他设备" : "没有匹配设备",
                                     message: query.isEmpty ? "在另一台设备登录同一账号后即可连接。" : "试试设备名、备注或标签。",
                                     symbol: "desktopcomputer")
                } else {
                    deviceGroup(devices.filter(\.online), title: "在线", state: state, wakeEnabled: wakeEnabled)
                    deviceGroup(devices.filter { !$0.online }, title: "离线", state: state, wakeEnabled: wakeEnabled)
                }
                if let scope = AccountTeamScope(state) {
                    AccountTeamDirectory(bridge: account, scope: scope, currentScope: { AccountTeamScope(account.snapshot) },
                                         connect: onTeamConnect)
                }
            }
            .sheet(item: $wakeDevice) { peer in
                NavigationStack {
                    AccountWakeView(wake: account.wake, peer: peer, peers: state.devices, bridge: account)
                }
            }
            .sheet(item: $editor) { ref in
                NavigationStack { AccountBookEditor(book: book, ref: ref, title: "地址簿资料") }
            }
            .onChange(of: book.generation) { _, _ in editor = nil }
            .sheet(item: $fileDevice) { peer in MobileAccountFilesSheet(account: account, device: peer) }
        }
    }

    @ViewBuilder
    private func deviceGroup(_ peers: [AccountPeerState], title: String, state: AccountStateSnapshot,
                             wakeEnabled: Bool) -> some View {
        if !peers.isEmpty {
            Text("\(title)（\(peers.count)）")
                .font(.subheadline.weight(.semibold)).foregroundStyle(MobilePalette.muted)
                .padding(.top, 6).accessibilityAddTraits(.isHeader)
            VStack(spacing: 0) {
                ForEach(peers) { peer in
                    let route = MobileDeviceRoute(state, peer)
                    let connectable = route.available(state)
                    HStack(spacing: 0) {
                        Button { onConnect(peer) } label: {
                            MobileAccountPeerRow(peer: peer, title: book.title(peer), details: book.details(peer),
                                                 accessory: connectable ? "arrow.right" : nil)
                        }
                        .buttonStyle(.plain)
                        .disabled(!connectable)
                        .accessibilityIdentifier("accountDevice-\(peer.nid)")
                        if connectable {
                            Button { fileDevice = peer } label: {
                                Image(systemName: "folder").frame(width: 44, height: 44)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("传输文件至\(peer.name)")
                        } else if wakeEnabled && peer.managedMachine != nil {
                            Button { wakeDevice = peer } label: {
                                Image(systemName: "power").frame(width: 44, height: 44)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("\(peer.name)的唤醒与站点")
                        }
                        NavigationLink(value: route) {
                            Image(systemName: "info.circle").frame(width: 44, height: 44)
                        }
                        .accessibilityLabel("\(peer.name)的设备详情")
                        .accessibilityIdentifier("deviceDetails-\(peer.nid)")
                        if book.available { AccountBookDeviceMenu(peer: peer) { editor = $0 } }
                    }
                    if peer.id != peers.last?.id { Rectangle().fill(MobilePalette.line).frame(height: 1) }
                }
            }
            .mobileCard()
        }
    }
}

private struct MobileAccountPeerRow: View {
    let peer: AccountPeerState
    let title: String
    let details: String?
    let accessory: String?

    var body: some View {
        AccountDesktopStatus(peer: peer, fallback: status) { label in
            MobileEntryRow(title: title, subtitle: [peer.mobilePlatformName, label, details].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "), symbol: peer.mobileDeviceSymbol,
                           available: peer.status == .connectable, accessory: accessory ?? "")
        }
    }

    private var status: String {
        if peer.status == .offline && peer.lastSeen > 0 {
            let date = Date(timeIntervalSince1970: TimeInterval(peer.lastSeen))
                .formatted(date: .abbreviated, time: .shortened)
            return "\(peer.status.title) · 最后在线 \(date)"
        }
        return peer.status.title
    }

}

struct MobileAccountSheet: View {
    @ObservedObject var account: MobileAccountManager
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var serverAddress = ""
    @State private var username = ""
    @State private var password = ""
    @State private var totp = ""
    @State private var showScanner = false
    @State private var pendingLink: MobileEnrollmentLink?
    @State private var pinReview: PinReview?
    @State private var actionError: String?
    @State private var busy = false
    @State private var showAssistance = false
    @State private var logoutConfirmation = false
    @State private var editDevice: AccountPeerState?
    @State private var editName = ""
    @State private var removalDevice: AccountPeerState?
    @State private var deviceCode = ""
    @State private var pendingDevice: MobileAccountManager.PendingDevice.Device?
    @State private var reviewedCode: String?

    private struct PinReview {
        let origin: String
        let fingerprint: String
    }

    init(account: MobileAccountManager, initialLink: MobileEnrollmentLink? = nil) {
        self.account = account
        self._pendingLink = State(initialValue: initialLink)
    }

    private var state: AccountStateSnapshot? { account.snapshot }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    MobilePageTitle(title: "账号")
                    if let error = actionError ?? account.runtimeError {
                        Text(error).font(.footnote).foregroundStyle(MobilePalette.danger)
                            .accessibilityIdentifier("accountError")
                    }
                    if account.isStarting {
                        ProgressView("正在打开账号…")
                    }
                    if let phase = state?.phase, phase == .loggedIn || phase == .suspended {
                        signedIn
                    } else {
                        signIn
                    }
                    if let notices = state?.notices, !notices.isEmpty {
                        noticeList(notices)
                    }
                }
                .padding(20)
                .frame(maxWidth: 530)
                .frame(maxWidth: .infinity)
            }
            .background(MobilePalette.page.ignoresSafeArea())
            .scrollDismissesKeyboard(.interactively)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
            }
        }
        .task {
            await activate()
        }
        .onChange(of: state?.phase) { _, phase in
            if phase == .loggedIn {
                password = ""
                totp = ""
                pendingLink = nil
            }
        }
        .fullScreenCover(isPresented: $showAssistance) {
            MobileAssistanceView(account: account)
        }
        .sheet(isPresented: $showScanner) {
            MobileQRScannerSheet(accountOnly: true, onDetected: { found in
                if case .enrollment(let link) = found { pendingLink = link }
                showScanner = false
            }, onManualEntry: { showScanner = false })
        }
        .confirmationDialog("退出登录？", isPresented: $logoutConfirmation, titleVisibility: .visible) {
            Button("退出登录", role: .destructive) { run { try await account.logout() } }
        } message: {
            Text("退出后，此设备将从账号中移除，账号线路停用。手动配对的连接和记录不受影响。")
        }
        .alert("设备名称", isPresented: Binding(get: { editDevice != nil }, set: { if !$0 { editDevice = nil } })) {
            TextField("名称", text: $editName)
            Button("取消", role: .cancel) { editDevice = nil }
            Button("保存") {
                if let device = editDevice {
                    let name = editName.trimmingCharacters(in: .whitespacesAndNewlines)
                    run { try await account.rename(device.uuid, to: name) }
                }
            }
            .disabled(editName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .confirmationDialog(
            "从账号移除设备？",
            isPresented: Binding(get: { removalDevice != nil }, set: { if !$0 { removalDevice = nil } }),
            titleVisibility: .visible,
            presenting: removalDevice
        ) { device in
            Button("移除设备", role: .destructive) { run { try await account.remove(device.uuid) } }
        } message: { device in
            Text("「\(device.name)」将退出账号并失去同账号连接权限。")
        }
    }

    private func activate() async {
        do {
            try await account.activate()
            if serverAddress.isEmpty { serverAddress = account.snapshot?.server.url ?? "" }
        } catch is CancellationError {
        } catch {
            actionError = error.localizedDescription
        }
    }

    @ViewBuilder
    private var signIn: some View {
        if state == nil && !account.isStarting {
            Button("重试") { Task { await activate() } }.buttonStyle(MobileActionStyle())
        }
        if let pendingLink {
            card("确认登录服务器") {
                Text(pendingLink.server.absoluteString).font(.subheadline.monospaced()).textSelection(.enabled)
                    .foregroundStyle(MobilePalette.ink)
                    .accessibilityIdentifier("accountEnrollmentOrigin")
                if let fingerprint = pendingLink.fingerprint {
                    Text(fingerprint).font(.caption.monospaced()).textSelection(.enabled)
                        .foregroundStyle(MobilePalette.muted)
                }
                Button("确认登录") {
                    run {
                        try await account.login(link: pendingLink.value)
                        self.pendingLink = nil
                    }
                }
                .buttonStyle(MobileActionStyle(prominent: true))
                .disabled(busy || state == nil || state?.phase == .loggingIn)
                .accessibilityIdentifier("accountConfirmEnrollment")
                Button("取消") { self.pendingLink = nil }
            }
        } else {
            Button { showScanner = true } label: {
                Label("扫码登录", systemImage: "qrcode.viewfinder")
            }
            .buttonStyle(MobileActionStyle(prominent: true))
            .accessibilityIdentifier("accountScanLogin")
            .disabled(busy || state?.phase == .loggingIn)
        }
        if let login = state?.login, state?.phase == .loggingIn {
            loginProgress(login)
        } else {
            serverEditor
            if let error = state?.login.error {
                Text(error.message).font(.footnote).foregroundStyle(MobilePalette.danger)
                    .accessibilityIdentifier("accountLoginError")
            }
            if let address = state?.login.webURL, let url = URL(string: address),
               url.scheme == "https", url.host != nil, url.user == nil, url.password == nil {
                Button("在网页开启两步验证") { openURL(url) }
                    .buttonStyle(MobileActionStyle())
            }
            card("用户名和密码") {
                TextField("用户名或邮箱", text: $username)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder).textContentType(.username)
                SecureField("密码", text: $password)
                    .textFieldStyle(.roundedBorder).textContentType(.password)
                if state?.login.error?.code == "totp_required" || state?.login.error?.code == "totp_invalid" {
                    TextField("两步验证码或恢复码", text: $totp)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .textFieldStyle(.roundedBorder).textContentType(.oneTimeCode)
                }
                Button("登录") {
                    run { try await account.login(username: username, password: password, totp: totp.isEmpty ? nil : totp) }
                }
                .buttonStyle(MobileActionStyle())
                .disabled(!serverConfigured || username.isEmpty || password.isEmpty || busy)
            }
            Button("使用设备码登录") { run { try await account.requestDeviceCode() } }
                .buttonStyle(MobileActionStyle())
                .disabled(!serverConfigured || busy)
            if let message = state?.server.mailUnavailableMessage {
                Text(message).font(.footnote).foregroundStyle(MobilePalette.muted)
            }
        }
    }

    private var serverConfigured: Bool { state?.server.url.isEmpty == false }

    private var serverEditor: some View {
        card("账号服务器") {
            TextField("https://", text: $serverAddress)
                .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("accountServerAddress")
            Button("连接服务器") {
                let origin = serverAddress.trimmingCharacters(in: .whitespacesAndNewlines)
                run {
                    let probe = try await account.configureServer(origin)
                    if probe.needsPin, let fingerprint = probe.fingerprint {
                        pinReview = PinReview(origin: origin, fingerprint: fingerprint)
                    }
                }
            }
            .buttonStyle(MobileActionStyle())
            .disabled(serverAddress.isEmpty || state == nil || busy)
            if let review = pinReview {
                Text("此服务器使用自签证书。请向管理员核对指纹后再信任：\(review.fingerprint)")
                    .font(.caption.monospaced())
                    .foregroundStyle(MobilePalette.ink)
                    .textSelection(.enabled)
                HStack {
                    Button("信任并连接") {
                        run {
                            let result = try await account.configureServer(review.origin, fingerprint: review.fingerprint)
                            if !result.needsPin { pinReview = nil }
                        }
                    }
                    .buttonStyle(MobileActionStyle())
                    Button("取消") { pinReview = nil }
                }
                .disabled(busy)
            }
            if serverConfigured {
                Text(state?.server.reachable == true ? "服务器已连接" : "尚无法连接账号服务")
                    .font(.caption).foregroundStyle(MobilePalette.muted)
                Button("清除服务器") {
                    run { try await account.clearServer(); serverAddress = ""; pinReview = nil }
                }
                .disabled(busy)
            }
        }
    }

    private func loginProgress(_ login: AccountLoginState) -> some View {
        card(login.stage == .deviceCode ? "设备码" : "正在登录") {
            if login.stage == .deviceCode {
                Text(login.userCode).font(.title2.monospaced().bold()).textSelection(.enabled)
                Text("在已登录的设备或网页上输入此码并确认。")
                    .font(.footnote).foregroundStyle(MobilePalette.muted)
                Text(Date(timeIntervalSince1970: TimeInterval(login.expiresAt)), style: .relative)
                    .font(.caption).foregroundStyle(MobilePalette.muted)
            } else if let message = login.message, !message.isEmpty {
                Text(message).font(.footnote).foregroundStyle(MobilePalette.muted)
                if login.expiresAt > 0 {
                    Text(Date(timeIntervalSince1970: TimeInterval(login.expiresAt)), style: .relative)
                        .font(.caption).foregroundStyle(MobilePalette.muted)
                }
            } else {
                ProgressView().accessibilityLabel("正在登录")
            }
            Button("取消登录") {
                Task {
                    do { try await account.cancelLogin() }
                    catch { actionError = error.localizedDescription }
                }
            }
                .buttonStyle(MobileActionStyle())
        }
    }

    @ViewBuilder
    private var signedIn: some View {
        if let state, let profile = state.account {
            card(profile.displayName) {
                Text(profile.username).font(.footnote).foregroundStyle(MobilePalette.muted)
                if let id = try? AccountAddress(nid: state.device.nid) {
                    Text("设备 ID \(id.displayName)").font(.subheadline.monospaced()).textSelection(.enabled)
                }
                if state.phase == .suspended {
                    Text("账号已停用").font(.footnote).foregroundStyle(MobilePalette.danger)
                } else if !state.server.reachable {
                    Text("无法连接账号服务，已登录的设备仍可互连。").font(.footnote).foregroundStyle(MobilePalette.muted)
                }
                Button("网页管理") { run { openURL(try await account.webLink()) } }
                    .buttonStyle(MobileActionStyle()).disabled(busy || state.phase == .suspended)
            }
            ForEach(AccountTelemetry.available(state), id: \.kind) { preference in
                AccountTelemetryToggle(preference) { reviewed, enabled in
                    run {
                        guard AccountTelemetry(account.snapshot, kind: reviewed.kind) == reviewed else {
                            throw DeskError.invalid(QuietDeskText.text("未能确认诊断设置，请刷新后重试。"))
                        }
                        try await reviewed.setEnabled(enabled, through: account)
                        try await account.refresh()
                    }
                }
                .disabled(busy)
                .padding(14)
                .mobileCard()
            }
            if let scope = AccountSessionNotes(state) {
                NavigationLink {
                    MobileSessionNotesView(account: account, scope: scope)
                } label: {
                    MobileEntryRow(title: "会后留言", subtitle: nil, symbol: "envelope",
                                   available: true, accessory: "chevron.right")
                }
                .buttonStyle(.plain)
                .mobileCard()
                .accessibilityIdentifier("accountSessionNotes")
                .id(scope)
            }
            if state.phase == .loggedIn, state.server.features.temporaryAssist == true {
                Button { showAssistance = true } label: {
                    MobileEntryRow(title: "临时协助", subtitle: nil, symbol: "person.crop.rectangle",
                                   available: true, accessory: "chevron.right")
                }
                .buttonStyle(.plain)
                .mobileCard()
                .accessibilityIdentifier("temporaryAssistance")
            }
            card("设备管理") {
                ForEach(state.devices) { peer in
                    HStack {
                        MobileAccountPeerRow(peer: peer, title: peer.name, details: peer.windowsUnattended == true ? "开机无人值守" : nil, accessory: nil)
                        Menu {
                            Button("重命名") { editName = peer.name; editDevice = peer }
                            if !peer.isSelf {
                                Button("移除设备", role: .destructive) { removalDevice = peer }
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle").padding(8)
                        }
                        .accessibilityLabel("管理\(peer.name)")
                        .disabled(busy || state.phase == .suspended)
                    }
                }
            }
            card("确认设备码") {
                TextField("另一台设备上显示的设备码", text: $deviceCode)
                    .textInputAutocapitalization(.characters).autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder)
                Button("查找设备") {
                    let code = deviceCode
                    run {
                        pendingDevice = try await account.lookup(code).device
                        reviewedCode = code
                    }
                }
                .buttonStyle(MobileActionStyle())
                .disabled(deviceCode.isEmpty || busy || state.phase == .suspended)
                if let pendingDevice, let reviewedCode {
                    Text(pendingDevice.name).font(.headline)
                    Text([pendingDevice.platform, pendingDevice.model, pendingDevice.ip].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.footnote).foregroundStyle(MobilePalette.muted)
                    HStack {
                        Button("同意登录") { decide(reviewedCode, allow: true) }.buttonStyle(MobileActionStyle())
                        Button("拒绝", role: .destructive) { decide(reviewedCode, allow: false) }
                    }
                    .disabled(busy)
                }
            }
            Button("退出登录", role: .destructive) { logoutConfirmation = true }
                .disabled(busy)
        }
    }

    private func noticeList(_ notices: [AccountNoticeState]) -> some View {
        card("通知") {
            ForEach(notices) { notice in
                HStack {
                    Text(notice.type == "signedOut" ? "此设备已被移出账号，需要重新登录。" : notice.text)
                        .font(.footnote)
                    Spacer()
                    if notice.type == "deviceApproval", state?.phase == .loggedIn {
                        Button("网页管理") { run { openURL(try await account.webLink()) } }.disabled(busy)
                    }
                    Button("知道了") { run { try await account.dismissNotice(notice.id) } }
                        .disabled(busy)
                }
            }
        }
    }

    private func decide(_ code: String, allow: Bool) {
        run {
            try await account.approve(code, allow: allow)
            pendingDevice = nil
            reviewedCode = nil
            deviceCode = ""
        }
    }

    private func card<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline).foregroundStyle(MobilePalette.ink)
                .accessibilityAddTraits(.isHeader)
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .mobileCard()
    }

    private func run(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        actionError = nil
        Task {
            defer { busy = false }
            do {
                try await operation()
            } catch is CancellationError {
            } catch {
                actionError = error.localizedDescription
            }
        }
    }
}
#endif
