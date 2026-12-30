#if os(iOS)
import QuietDeskCore
import SwiftUI

private struct MobileAccountPeerRow: View {
    let peer: AccountPeerState
    let title: String
    let details: String?
    let accessory: String?

    var body: some View {
        MobileEntryRow(title: title, subtitle: [peer.mobilePlatformName, status, details].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "), symbol: peer.mobileDeviceSymbol,
                       available: peer.status == .connectable, accessory: accessory ?? "")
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
    @State private var username = ""
    @State private var password = ""
    @State private var totp = ""
    @State private var showScanner = false
    @State private var pendingLink: MobileEnrollmentLink?
    @State private var loadingOptions = false
    @State private var actionError: String?
    @State private var busy = false
    @State private var logoutConfirmation = false
    @State private var editDevice: AccountPeerState?
    @State private var editName = ""
    @State private var removalDevice: AccountPeerState?
    @State private var deviceCode = ""
    @State private var pendingDevice: MobileAccountManager.PendingDevice.Device?
    @State private var reviewedCode: String?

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
                    if let notice = state?.notices.first(where: { $0.type == "officialAccountRequired" }) {
                        noticeList([notice])
                    }
                    if account.isStarting {
                        ProgressView("正在打开账号…")
                    }
                    if let phase = state?.phase, phase == .loggedIn || phase == .suspended {
                        signedIn
                    } else {
                        signIn
                    }
                    if let notices = state?.notices.filter({ $0.type != "officialAccountRequired" }), !notices.isEmpty {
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
        .onChange(of: state?.phase) { previous, phase in
            if phase == .loggedIn {
                password = ""
                totp = ""
                pendingLink = nil
            } else if phase == .loggedOut, previous == .loggedIn || previous == .suspended {
                Task { await refreshOptions() }
            }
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
            actionError = nil
            await refreshOptions()
        } catch is CancellationError {
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func refreshOptions() async {
        guard !loadingOptions, state?.phase == .loggedOut else { return }
        loadingOptions = true
        defer { loadingOptions = false }
        actionError = nil
        do { try await account.refreshLoginOptions() }
        catch is CancellationError {}
        catch {
            if state?.phase == .loggedOut { actionError = error.localizedDescription }
        }
    }

    @ViewBuilder
    private var signIn: some View {
        if state == nil && !account.isStarting {
            Button("重试") { Task { await activate() } }.buttonStyle(MobileActionStyle())
        }
        if let pendingLink {
            card("确认登录") {
                Text(pendingLink.server.absoluteString).font(.subheadline.monospaced()).textSelection(.enabled)
                    .foregroundStyle(MobilePalette.ink)
                    .accessibilityIdentifier("accountEnrollmentOrigin")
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
            if loadingOptions {
                ProgressView("正在连接账号服务…")
            } else if state?.server.reachable == false {
                Text("账号服务暂不可用，仍可使用局域网和本机中继。")
                    .font(.footnote).foregroundStyle(MobilePalette.muted)
                Button("重试") { Task { await refreshOptions() } }.buttonStyle(MobileActionStyle()).disabled(busy)
            }
            if let error = state?.login.error {
                Text(error.message).font(.footnote).foregroundStyle(MobilePalette.danger)
                    .accessibilityIdentifier("accountLoginError")
            }
            if let address = state?.login.webURL, let url = OfficialAccount.webURL(address) {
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
            if let server = state?.server, OfficialAccount.isOrigin(server.webURL) {
                HStack {
                    if ["open", "invite"].contains(server.registration),
                       let register = OfficialAccount.webURL(OfficialAccount.origin + "/register") {
                        Link("注册账号", destination: register)
                    }
                    if let forgot = OfficialAccount.webURL(OfficialAccount.origin + "/forgot") {
                        Link("忘记密码", destination: forgot)
                    }
                }
            }
            Button("使用设备码登录") { run { try await account.requestDeviceCode() } }
                .buttonStyle(MobileActionStyle())
                .disabled(!serverConfigured || busy)
            if let message = state?.server.mailUnavailableMessage {
                Text(message).font(.footnote).foregroundStyle(MobilePalette.muted)
            }
        }
    }

    private var serverConfigured: Bool {
        guard let server = state?.server else { return false }
        return !server.pinned && OfficialAccount.isOrigin(server.url)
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
