#if os(iOS)
import QuietDeskCore
import QuietDeskAccountHelper
import SwiftUI

/// Each terminal belongs to one desktop control connection. Returning to
/// the list keeps it alive. Losing control always destroys its local handle.
@MainActor
final class MobileTerminal: ObservableObject {
    private struct Command: Encodable {
        let id: UUID
        let op: String
        let value: String?
        let frame: Data?
    }

    private struct Reply: Decodable {
        let ok: Bool
        let phase: String
        let remaining: Int?
        let reason: String?
        let fingerprint: String?
        let screen: String?
        let frame: Data?
    }

    @Published private(set) var phase = "idle"
    @Published private(set) var fingerprint = ""
    @Published private(set) var screen = ""
    @Published private(set) var remaining = 0
    @Published private(set) var title = "终端"
    private(set) var id: UUID?
    private var reason = ""
    private var polling: Task<Void, Never>?
    private var allowed: () -> Bool = { false }
    private var transmit: (Data) -> Void = { _ in }
    var running: Bool { id != nil }

    var status: String {
        switch phase {
        case "requested": return "等待 Mac 上的用户批准"
        case "connecting", "connectingSSH": return "正在连接 Mac 的 SSH 服务"
        case "verify": return "请与主机用户核对 SSH 指纹"
        case "password": return "输入远端系统账户密码"
        case "authenticating": return "正在验证账户"
        case "active": return "已连接"
        case "ended":
            switch reason {
            case "denied": return "主机未批准本次请求"
            case "revoked": return "主机已撤销权限"
            case "expired": return "授权已到期，请重新申请"
            case "authentication": return "认证失败，请检查账户及密码登录设置"
            case "disconnected", "unavailable": return "当前桌面会话无法使用终端"
            case "closed": return "终端已结束"
            default: return "连接失败，请检查 Mac 的远程登录设置"
            }
        default: return "暂无终端会话"
        }
    }

    func register(_ extensions: AppleSessionExtensions, allowed: @escaping () -> Bool, send: @escaping (Data) -> Void) {
        self.allowed = allowed
        transmit = send
        extensions.register(.terminalSession, requiring: .interactiveTerminal, consent: {
            .init(hostAllows: true, viewerAllows: true)
        }, onEnd: { [weak self] in
            self?.stop(notify: false)
            self?.allowed = { false }
            self?.transmit = { _ in }
        }) { [weak self] message in
            guard let self, running else { return }
            if message.payload.count <= 11_264 { perform("receive", frame: message.payload) }
            else { stop() }
        }
    }

    @discardableResult
    func open(login: String) -> Bool {
        guard !running, allowed(),
              login.range(of: #"^[a-zA-Z0-9_.][a-zA-Z0-9_.-]{0,63}$"#, options: .regularExpression) != nil else { return false }
        let token = UUID()
        id = token
        title = "终端"
        guard perform("open", value: login), running else { return false }
        polling = Task { [weak self] in
            while !Task.isCancelled, self?.id == token {
                do { try await Task.sleep(for: .milliseconds(self?.phase == "requested" ? 250 : 32)) }
                catch { break }
                guard self?.id == token else { break }
                self?.perform("poll")
            }
        }
        return true
    }

    func rename(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if running && !trimmed.isEmpty { title = String(trimmed.prefix(32)) }
    }

    func stop(notify: Bool = true) { perform("stop", notify: notify) }
    func verify() { if phase == "verify" { perform("verify", value: fingerprint) } }
    func authenticate(_ password: String) -> Bool {
        phase == "password" && (1...1024).contains(password.utf8.count) && perform("password", value: password)
    }
    func input(_ text: String) -> Bool {
        phase == "active" && text.utf8.count <= 2049 && perform("input", value: text)
    }

    @discardableResult
    private func perform(_ op: String, value: String? = nil, frame: Data? = nil, notify: Bool = true) -> Bool {
        guard let id else { return false }
        guard op == "stop" || allowed() else { stop(); return false }
        let command = Command(id: id, op: op, value: value, frame: frame)
        guard var bytes = try? JSONEncoder().encode(command) else { return false }
        bytes.append(0)
        defer { bytes.resetBytes(in: 0..<bytes.count) }
        let response = bytes.withUnsafeBytes { raw in
            qd_terminal_request(raw.bindMemory(to: CChar.self).baseAddress)
        }
        guard let response else { finish("failed"); return false }
        defer { qd_mobile_free_string(response) }
        let data = Data(bytesNoCopy: response, count: strlen(response), deallocator: .none)
        guard let result = try? JSONDecoder().decode(Reply.self, from: data) else { finish("failed"); return false }
        if let payload = result.frame, payload.count <= 11_264, notify { transmit(payload) }
        if result.phase == "ended" {
            finish(result.reason ?? "failed")
            return false
        }
        if phase != result.phase { phase = result.phase }
        if remaining != (result.remaining ?? 0) { remaining = result.remaining ?? 0 }
        if let key = result.fingerprint, fingerprint != key { fingerprint = key }
        if let text = result.screen { screen = text }
        return result.ok
    }

    private func finish(_ message: String) {
        id = nil
        polling?.cancel()
        polling = nil
        reason = message
        phase = "ended"
        title = "终端"
        fingerprint = ""
        screen = ""
        remaining = 0
    }
}

struct MobileTerminalPage: View {
    @ObservedObject var terminal: MobileTerminal
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var detail = false
    @State private var renaming = false
    @State private var stopping = false
    @State private var name = ""
    @State private var login = ""
    @State private var secret = ""
    @State private var line = ""
    @State private var warning = ""

    var body: some View {
        NavigationStack {
            Group {
                if detail && terminal.running {
                    console
                } else {
                    sessionList
                }
            }
            .navigationTitle(detail && terminal.running ? terminal.title : "终端会话")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if detail && terminal.running {
                        Button { detail = false } label: { Label("返回会话", systemImage: "chevron.left") }
                    } else {
                        Button("完成") { dismiss() }
                    }
                }
                if terminal.running {
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            Button { name = terminal.title; renaming = true } label: { Label("重命名", systemImage: "pencil") }
                            Button(role: .destructive) { stopping = true } label: { Label("终止", systemImage: "stop.circle") }
                        } label: { Label("会话操作", systemImage: "ellipsis.circle") }
                    }
                }
            }
        }
        .privacySensitive()
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: detail)
        .onChange(of: detail) { _, _ in secret = ""; line = ""; warning = "" }
        .onDisappear { secret = ""; line = ""; login = "" }
        .onChange(of: terminal.running) { _, running in
            if !running { detail = false; renaming = false; stopping = false; secret = ""; line = ""; name = "" }
        }
        .alert("重命名终端", isPresented: $renaming) {
            TextField("名称", text: $name)
            Button("取消", role: .cancel) {}
            Button("保存") { terminal.rename(name) }.disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .alert("终止终端会话？", isPresented: $stopping) {
            Button("取消", role: .cancel) {}
            Button("终止", role: .destructive) { terminal.stop() }
        } message: { Text("终端连接将关闭，重新连接需要主机批准。远程桌面会继续运行。") }
    }

    private var sessionList: some View {
        List {
            if terminal.running {
                Button { detail = true } label: {
                    HStack {
                        Image(systemName: "terminal.fill").font(.title)
                        VStack(alignment: .leading) {
                            Text(verbatim: terminal.title).lineLimit(1).foregroundStyle(.primary)
                            status
                        }
                        Spacer()
                        Image(systemName: "chevron.right").foregroundStyle(.secondary)
                    }
                }
            } else {
                Section {
                    ContentUnavailableView(terminal.status, systemImage: "terminal")
                    TextField("Mac 用户短名称", text: $login)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    if !warning.isEmpty { Text(warning).foregroundStyle(.red) }
                    Button("创建终端") {
                        let user = login.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard terminal.open(login: user) else { warning = "请检查账户短名称和桌面控制权限"; return }
                        login = ""
                        detail = true
                    }.disabled(login.isEmpty)
                }
            }
            Section {
                Text("需 Mac 已启用远程登录并允许密码认证。每次创建都要由主机用户批准。")
                Text("返回列表可继续使用。离开应用、切到仅观看、小窗、撤销权限或断开桌面会结束终端。")
            }.font(.footnote).foregroundStyle(.secondary)
        }
    }

    private var status: some View {
        HStack {
            Text(terminal.status)
            if terminal.remaining > 0 {
                Text(String(format: "%d:%02d", terminal.remaining / 60, terminal.remaining % 60))
                    .monospacedDigit().accessibilityLabel("剩余 \(terminal.remaining) 秒")
            }
        }.font(.footnote).foregroundStyle(.secondary)
    }

    private var console: some View {
        VStack(spacing: 8) {
            status
            if terminal.phase == "active" {
                ScrollViewReader { proxy in
                    ScrollView([.vertical, .horizontal]) {
                        VStack(alignment: .leading, spacing: 0) {
                            Text(verbatim: terminal.screen).font(.system(.footnote, design: .monospaced))
                                .foregroundStyle(.white).fixedSize()
                            Color.clear.frame(width: 1, height: 1).id("end")
                        }.padding(10)
                    }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .background(Color(red: 0.055, green: 0.075, blue: 0.11))
                    .onChange(of: terminal.screen, initial: true) { _, _ in proxy.scrollTo("end", anchor: .bottomLeading) }
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        ForEach(["↑", "↓", "←", "→", "Ctrl+C", "Tab", "Esc", "⌫"], id: \.self) { key in
                            Button(key) { send(keyCode(key)) }.buttonStyle(.bordered).frame(minWidth: 44, minHeight: 44)
                        }
                    }.padding(.horizontal, 10)
                }
                HStack {
                    TextField("逐行输入", text: $line).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .textFieldStyle(.roundedBorder).onSubmit(submit)
                    Button("发送", action: submit).buttonStyle(.borderedProminent)
                }.padding(.horizontal)
                if !warning.isEmpty { Text(warning).font(.caption).foregroundStyle(.red) }
            } else {
                ScrollView {
                    VStack(spacing: 18) {
                        if terminal.phase == "verify" {
                            Image(systemName: "lock.shield").font(.largeTitle)
                            Text(verbatim: terminal.fingerprint).font(.system(.body, design: .monospaced))
                            Text("通过可信渠道向主机用户确认指纹。无法核对时请终止连接。")
                            Button("指纹一致，继续") { terminal.verify() }.buttonStyle(.borderedProminent)
                        } else if terminal.phase == "password" {
                            SecureField("仅用于本次 SSH 登录", text: $secret).textFieldStyle(.roundedBorder)
                                .onSubmit(authenticate)
                            Button("登录", action: authenticate).buttonStyle(.borderedProminent).disabled(secret.isEmpty)
                            if !warning.isEmpty { Text(warning).foregroundStyle(.red) }
                        } else { ProgressView().padding() }
                        Button("终止", role: .destructive) { stopping = true }
                    }.padding(20).frame(maxWidth: 500)
                }
            }
        }.padding(.vertical, 8)
    }

    private func authenticate() {
        warning = terminal.authenticate(secret) ? "" : "密码为空或过长"
        secret = ""
    }

    private func keyCode(_ key: String) -> String {
        switch key {
        case "↑": return "\u{1b}[A"
        case "↓": return "\u{1b}[B"
        case "←": return "\u{1b}[D"
        case "→": return "\u{1b}[C"
        case "Ctrl+C": return "\u{03}"
        case "Tab": return "\t"
        case "Esc": return "\u{1b}"
        default: return "\u{7f}"
        }
    }

    private func submit() {
        if send(line + "\r") { line = "" }
    }

    @discardableResult
    private func send(_ text: String) -> Bool {
        let sent = terminal.input(text)
        warning = sent ? "" : "未发送，请检查单行长度或稍后再试"
        return sent
    }
}
#endif
