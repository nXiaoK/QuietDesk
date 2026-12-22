import AppKit
import QuietDeskCore
import SwiftUI

struct AccountView: View {
    enum LoginMethod: String, CaseIterable, Identifiable {
        case password, link, deviceCode
        var id: Self { self }
        var title: String {
            switch self {
            case .password: "账号密码登录"
            case .link: "粘贴登录链接"
            case .deviceCode: "用设备码登录"
            }
        }
    }

    @ObservedObject var model: AccountModel
    @ObservedObject var host: DeskModel
    let openFileTransfer: (AccountPeerState) -> Void
    @State private var method: LoginMethod
    @State private var isEditingServer = false
    @State private var serverURL = ""
    @State private var username = ""
    @State private var password = ""
    @State private var totp = ""
    @State private var link = ""
    @State private var deviceCode = ""
    @State private var showLogout = false
    @State private var showTemporaryAssistance = false
    @State private var deviceToRename: AccountPeerState?
    @State private var deviceToRemove: AccountPeerState?
    @State private var newName = ""

    init(model: AccountModel, host: DeskModel, initialMethod: LoginMethod = .password, openFileTransfer: @escaping (AccountPeerState) -> Void) {
        self.model = model
        self.host = host
        self.openFileTransfer = openFileTransfer
        _method = State(initialValue: initialMethod)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    DeskWorkspaceGlyph(symbol: "person.crop.circle", size: 40)
                    Text(QuietDeskText.text(model.isLoggedIn ? "账号" : "登录 QuietDesk 账号"))
                        .font(.system(size: 24, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    if model.busy { ProgressView().controlSize(.small).accessibilityLabel("正在处理") }
                }
                if let error = model.transportError {
                    VStack(alignment: .leading, spacing: 9) {
                        Label(error, systemImage: "exclamationmark.circle")
                            .foregroundStyle(DeskPalette.amber)
                        Button("重试") { model.retry() }.buttonStyle(DeskButtonStyle(.secondary))
                    }
                    .accountCard()
                } else {
                    if let error = model.actionError ?? model.snapshot?.login.error?.message {
                        Label(error, systemImage: "exclamationmark.circle.fill")
                            .foregroundStyle(DeskPalette.coral)
                            .font(.system(size: 13))
                            .accountCard()
                    }
                    if let webURL = model.snapshot?.login.webURL, !webURL.isEmpty {
                        Button("在网页开启两步验证") { model.openLoginPage(webURL) }
                            .buttonStyle(DeskButtonStyle(.secondary))
                    }
                    if let state = model.snapshot, model.isLoggedIn, let account = state.account {
                        signedIn(state, account: account)
                        if state.phase == .loggedIn, state.server.features.temporaryAssist == true {
                            Button("临时协助") { showTemporaryAssistance = true }
                                .buttonStyle(DeskButtonStyle(.secondary))
                        }
                    } else {
                        serverConfiguration
                        loginSection
                    }
                    if let notices = model.snapshot?.notices, !notices.isEmpty {
                        notifications(notices)
                    }
                }
            }
            .padding(24)
            .frame(maxWidth: model.isLoggedIn ? 780 : 540)
            .frame(maxWidth: .infinity, alignment: model.isLoggedIn ? .leading : .center)
        }
        .deskSurface()
        .onAppear {
            serverURL = model.configuredServer
            model.activate()
        }
        .onChange(of: model.snapshot?.server.url) { old, address in
            if serverURL.isEmpty || serverURL == old { serverURL = address ?? "" }
        }
        .onChange(of: model.isLoggedIn) { _, signedIn in
            if signedIn {
                password = ""
                totp = ""
                link = ""
            }
        }
        .sheet(isPresented: $showTemporaryAssistance) {
            TemporaryAssistanceView(account: model)
        }
        .sheet(item: $deviceToRename) { device in
            VStack(alignment: .leading, spacing: 15) {
                Text("设备改名").font(.headline)
                TextField("设备名称", text: $newName).deskInputBox()
                HStack {
                    Spacer()
                    Button("取消") { deviceToRename = nil }.keyboardShortcut(.cancelAction)
                    Button("保存") {
                        model.rename(device.uuid, to: newName.trimmingCharacters(in: .whitespacesAndNewlines))
                        deviceToRename = nil
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(20).frame(width: 350).deskSurface()
        }
        .confirmationDialog("退出登录", isPresented: $showLogout, titleVisibility: .visible) {
            Button("退出登录", role: .destructive) { model.logout() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("退出后，此设备将从账号中移除，账号线路停用。手动配对的连接和记录不受影响。")
        }
        .alert("移除账号设备", isPresented: Binding(
            get: { deviceToRemove != nil }, set: { if !$0 { deviceToRemove = nil } }
        ), presenting: deviceToRemove) { device in
            Button("移除", role: .destructive) { model.remove(device.uuid); deviceToRemove = nil }
            Button("取消", role: .cancel) { deviceToRemove = nil }
        } message: { device in
            Text("「\(device.name)」将从此账号移除，正在进行的账号连接会断开。")
        }
    }

    private var serverConfiguration: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("账号服务器")
            if isEditingServer || model.configuredServer.isEmpty || model.pendingPin != nil {
                TextField("https://desk.example.com", text: $serverURL).deskInputBox()
                    .accessibilityLabel("服务器地址")
                HStack {
                    Button("连接服务器") { model.setServer(serverURL.trimmingCharacters(in: .whitespacesAndNewlines)) }
                        .buttonStyle(DeskButtonStyle(.secondary))
                        .disabled(model.busy || serverURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if !model.configuredServer.isEmpty {
                        Button("清除") { model.clearServer(); serverURL = "" }.disabled(model.busy)
                    }
                }
            } else {
                HStack {
                    Text(model.configuredServer).font(.system(size: 13, design: .monospaced)).textSelection(.enabled)
                    Spacer()
                    Button("编辑地址") { isEditingServer = true; serverURL = model.configuredServer }
                        .buttonStyle(DeskButtonStyle(.secondary))
                }
            }
            if let pin = model.pendingPin {
                Text("此服务器使用自签证书。请向管理员核对指纹后再信任。")
                    .foregroundStyle(DeskPalette.secondary)
                Text(pin.url).font(.system(size: 13, weight: .medium)).textSelection(.enabled)
                Text(pin.fingerprint)
                    .font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled)
                    .accessibilityLabel("证书指纹 \(pin.fingerprint)")
                HStack {
                    Button("我已核对，信任此服务器") { model.trustServer() }
                        .buttonStyle(DeskButtonStyle(.primary))
                    Button("取消") { model.rejectServerPin() }
                }.disabled(model.busy)
            }
        }
        .accountCard()
    }

    private var loginSection: some View {
        VStack(alignment: .leading, spacing: 13) {
            sectionTitle("登录方式")
            Picker("登录方式", selection: $method) {
                ForEach(LoginMethod.allCases) { option in Text(option.title).tag(option) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(model.snapshot?.phase == .loggingIn || model.busy)
            switch method {
            case .password:
                TextField("用户名或已验证邮箱", text: $username).deskInputBox()
                SecureField("密码", text: $password).deskInputBox()
                if model.snapshot?.login.error?.code == "totp_required" || model.snapshot?.login.error?.code == "totp_invalid" || !totp.isEmpty {
                    TextField("动态验证码或恢复码", text: $totp).deskInputBox()
                }
                Button("登录") { model.login(username: username, password: password, totp: totp) }
                    .buttonStyle(DeskButtonStyle(.primary))
                    .disabled(model.busy || model.snapshot?.phase == .loggingIn || model.configuredServer.isEmpty || username.isEmpty || password.isEmpty)
            case .link:
                SecureField("粘贴 quietdesk://enroll 登录链接", text: $link).deskInputBox()
                Button("使用登录链接") { model.login(link: link.trimmingCharacters(in: .whitespacesAndNewlines)) }
                    .buttonStyle(DeskButtonStyle(.primary))
                    .disabled(model.busy || model.snapshot?.phase == .loggingIn || link.isEmpty)
            case .deviceCode:
                if let login = model.snapshot?.login, login.stage == .deviceCode {
                    Text(login.userCode).font(.system(size: 28, weight: .semibold, design: .monospaced)).textSelection(.enabled)
                    Text("请在已登录的设备或网页上输入此码。").foregroundStyle(DeskPalette.secondary)
                    expiry(login.expiresAt)
                } else {
                    Button("生成设备码") { model.startDeviceCode() }
                        .buttonStyle(DeskButtonStyle(.primary))
                        .disabled(model.busy || model.snapshot?.phase == .loggingIn || model.configuredServer.isEmpty)
                }
            }
            if model.snapshot?.phase == .loggingIn {
                if let login = model.snapshot?.login, let message = login.message, !message.isEmpty {
                    Text(message).foregroundStyle(DeskPalette.secondary)
                    if login.expiresAt > 0 { expiry(login.expiresAt) }
                }
                Button("取消登录") { model.cancelLogin() }.disabled(model.busy)
            }
            Text("登录后，本账号的其他设备可以直接远程此设备，无需配对码。此设备需已开启共享。")
                .font(.system(size: 12.5)).foregroundStyle(DeskPalette.secondary)
            if let server = model.snapshot?.server, !server.webURL.isEmpty {
                HStack(spacing: 16) {
                    if ["open", "invite"].contains(server.registration) {
                        Button("注册账号") { model.openPublicPage("/register") }.buttonStyle(.link)
                    }
                    Button("忘记密码") { model.openPublicPage("/forgot") }.buttonStyle(.link)
                }
            }
            if let message = model.snapshot?.server.mailUnavailableMessage {
                Text(message).font(.system(size: 12.5)).foregroundStyle(DeskPalette.amber)
            }
        }.accountCard()
    }

    @ViewBuilder
    private func signedIn(_ state: AccountStateSnapshot, account: AccountProfileState) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            sectionTitle(account.displayName.isEmpty ? account.username : account.displayName)
            Text("\(account.username) · \(state.device.name)").foregroundStyle(DeskPalette.secondary)
            if let formatted = (try? AccountAddress.parsed("qd:\(state.device.nid)"))?.displayName {
                HStack {
                    Text(formatted).font(.system(size: 19, weight: .medium, design: .monospaced)).textSelection(.enabled)
                    Button("复制设备 ID") { copyText(formatted) }.buttonStyle(DeskButtonStyle(.secondary))
                }
            }
            if let summary = AccountLinePresentation.publicNetworkSummary(in: state) {
                Label(summary,
                      systemImage: "point.3.connected.trianglepath.dotted")
                    .foregroundStyle(DeskPalette.secondary)
            }
            if state.phase == .suspended {
                Text("账号已停用").foregroundStyle(DeskPalette.amber)
            } else if !state.server.reachable {
                Text("无法连接账号服务，已登录的设备仍可互连。").foregroundStyle(DeskPalette.amber)
            }
            HStack(spacing: 12) {
                Button("网页管理") { model.openWeb() }.buttonStyle(DeskButtonStyle(.secondary))
                Button("退出登录") { showLogout = true }.buttonStyle(DeskButtonStyle(.secondary))
            }.disabled(model.busy)
        }.accountCard()

        ForEach(AccountTelemetry.available(state), id: \.kind) { preference in
            AccountTelemetryToggle(preference, canEnable: { !host.hasInboundController }) { reviewed, enabled in
                model.updateTelemetry(reviewed, enabled: enabled, canEnable: { !host.hasInboundController })
            }
            .toggleStyle(.switch)
            .disabled(model.busy)
            .accountCard()
        }

        if let scope = AccountSessionNotes(state) {
            SessionNotesView(model: model, scope: scope)
                .id(scope)
                .accountCard()
        }

        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("我的设备")
            if state.devices.isEmpty { Text("暂无已登记设备").foregroundStyle(DeskPalette.secondary) }
            ForEach(state.devices) { device in
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(device.name + (device.isSelf ? "（本机）" : "") +
                             (device.windowsUnattended == true ? " · " + QuietDeskText.text("开机无人值守") : "")).fontWeight(.medium)
                        Text(peerDescription(device)).font(.system(size: 12)).foregroundStyle(DeskPalette.secondary)
                    }
                    Spacer()
                    if !device.isSelf {
                        Button("文件传输") { openFileTransfer(device) }
                            .buttonStyle(DeskButtonStyle(.secondary))
                            .disabled(device.status != .connectable)
                            .accessibilityLabel("与\(device.name)传输文件")
                    }
                    Button("改名") { newName = device.name; deviceToRename = device }
                        .buttonStyle(DeskButtonStyle(.secondary))
                    if !device.isSelf {
                        Button("移除") { deviceToRemove = device }.buttonStyle(DeskButtonStyle(.secondary))
                    }
                }.disabled(model.busy || state.phase == .suspended)
                if device.id != state.devices.last?.id { Divider() }
            }
        }.accountCard()

        if state.phase == .loggedIn { enrollmentSection }
    }

    private var enrollmentSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionTitle("添加设备")
            Button("生成登录二维码") { model.createEnrollmentLink() }
                .buttonStyle(DeskButtonStyle(.secondary)).disabled(model.busy)
            if let invite = model.enrollmentLink {
                if let code = ConnectionQRCode.cgImage(forText: invite.link) {
                    Image(nsImage: NSImage(cgImage: code, size: NSSize(width: 160, height: 160)))
                        .interpolation(.none).resizable().frame(width: 160, height: 160)
                        .accessibilityLabel("QuietDesk 账号登录二维码")
                }
                HStack {
                    Button("复制登录链接") { copyText(invite.link) }.buttonStyle(DeskButtonStyle(.secondary))
                    expiry(invite.expiresAt)
                }
            }
            Divider()
            HStack {
                TextField("新设备显示的设备码", text: $deviceCode).deskInputBox()
                Button("查询设备") { model.lookupDeviceCode(deviceCode) }
                    .buttonStyle(DeskButtonStyle(.secondary)).disabled(model.busy || deviceCode.isEmpty)
            }
            if let pending = model.pendingDevice {
                Text(pending.name).fontWeight(.medium)
                Text("\(platformTitle(pending.platform)) · \(pending.ip)").foregroundStyle(DeskPalette.secondary)
                HStack {
                    Button("确认登录") { model.approveDeviceCode(true) }.buttonStyle(DeskButtonStyle(.primary))
                    Button("拒绝") { model.approveDeviceCode(false) }.buttonStyle(DeskButtonStyle(.secondary))
                }.disabled(model.busy)
            }
        }.accountCard()
    }

    private func notifications(_ notices: [AccountNoticeState]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("通知")
            ForEach(notices) { notice in
                HStack {
                    Text(notice.text)
                    Spacer()
                    if notice.type == "deviceApproval", model.isLoggedIn {
                        Button("网页管理") { model.openWeb() }
                            .buttonStyle(DeskButtonStyle(.secondary)).disabled(model.busy)
                    }
                    Button("关闭") { model.dismissNotice(notice.id) }
                        .buttonStyle(DeskButtonStyle(.secondary)).disabled(model.busy)
                }
            }
        }.accountCard()
    }

    private func peerDescription(_ peer: AccountPeerState) -> String {
        let identity = (try? AccountAddress(nid: peer.nid))?.displayName ?? peer.uuid.uuidString
        let deviceID = QuietDeskText.text("设备 ID") + " " + identity
        if peer.status == .offline && peer.lastSeen > 0 {
            let date = Date(timeIntervalSince1970: Double(peer.lastSeen))
            return "\(platformTitle(peer.platform)) · 离线 · 最后在线 \(date.formatted(date: .abbreviated, time: .shortened)) · \(deviceID)"
        }
        return "\(platformTitle(peer.platform)) · \(peer.status.title) · \(deviceID)"
    }

    private func platformTitle(_ platform: String) -> String {
        switch platform {
        case "macos": return "macOS"
        case "windows": return "Windows"
        case "ios": return "iOS"
        case "android": return "Android"
        default: return platform
        }
    }

    private func expiry(_ unix: Int64) -> some View {
        TimelineView(.periodic(from: .now, by: 1)) { frame in
            let seconds = max(0, unix - Int64(frame.date.timeIntervalSince1970))
            let remaining = String(format: "%02lld:%02lld", seconds / 60, seconds % 60)
            Text(seconds > 0 ? "剩余 \(remaining)" : "已过期")
                .monospacedDigit().foregroundStyle(DeskPalette.secondary)
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title).font(.system(size: 15, weight: .semibold)).accessibilityAddTraits(.isHeader)
    }

    private func copyText(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

private extension View {
    func accountCard() -> some View {
        padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(DeskPalette.cardBackground, in: RoundedRectangle(cornerRadius: 12))
            .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(DeskPalette.hairline) }
    }
}
