import AppKit
import QuietDeskCore
import SwiftUI

@MainActor
final class HostTerminalCard {
    private let card = HostDrawerCard()
    private var awaiting = false

    func present(terminal: MacInteractiveTerminal, sessionName: String, confirmLocal: @escaping (TimeInterval) -> Bool) {
        guard terminal.hasSession else { dismiss(); return }
        // Do not bring an unattended terminal to the front. Only an attended
        // request that was reviewed here can become a running card.
        guard terminal.hasRequest || awaiting else { return }
        awaiting = terminal.hasRequest
        let request = terminal.requestedAt
        card.show(QuietDeskText.text("交互式终端") + " · " + sessionName, tab: .devices,
                  required: awaiting, activate: awaiting, close: { [weak terminal] in
            guard let terminal, terminal.requestedAt == request else { return }
            terminal.close()
        }) {
            TerminalHostControls(terminal: terminal, sessionName: sessionName) {
                terminal.hasRequest && terminal.requestedAt == request && confirmLocal(request)
            }
        }
    }

    func dismiss() { awaiting = false; card.dismiss() }
}

private struct TerminalHostControls: View {
    @ObservedObject var terminal: MacInteractiveTerminal
    let sessionName: String
    let confirmLocal: () -> Bool
    @State private var port = "22"
    @State private var duration = MacInteractiveTerminal.Duration.five

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(terminal.hasRequest ? "允许一次交互式终端连接？" : "交互式终端授权有效")
                .font(.headline)
            Text(sessionName)
            if terminal.hasRequest {
                Text("仅连接此 Mac 上你已配置的 SSH 服务。远端仍须使用系统账号登录。")
                LabeledContent("本机 SSH 端口") {
                    TextField("22", text: $port)
                        .accessibilityLabel("本机 SSH 端口")
                        .frame(width: 105)
                }
                if (UInt16(port) ?? 0) == 0 {
                    Text("请输入 1 到 65535 的端口号。").foregroundStyle(.secondary)
                }
                Picker("授权时长", selection: $duration) {
                    ForEach(MacInteractiveTerminal.Duration.allCases, id: \.self) { lease in
                        Text("\(lease.rawValue) 分钟").tag(lease)
                    }
                }
                HStack {
                    Spacer()
                    Button("拒绝") { terminal.close() }
                        .buttonStyle(DeskButtonStyle(.secondary))
                    Button("允许一次") {
                        guard confirmLocal(), let value = UInt16(port) else { return }
                        terminal.approve(port: value, duration: duration)
                    }
                    .buttonStyle(DeskButtonStyle(.primary))
                    .disabled((UInt16(port) ?? 0) == 0)
                }
            } else {
                if let approved = terminal.port, let minutes = terminal.leaseMinutes {
                    Text(QuietDeskText.format("本机 127.0.0.1:%@ · 授权 %lld 分钟", String(approved), Int64(minutes)))
                }
                Text(terminal.state == .connected ? "已连接 SSH 服务" : "等待控制端打开终端")
                Button("撤销并断开", role: .destructive) { terminal.close() }
            }
        }
    }
}

struct TerminalViewerControls: View {
    @ObservedObject var terminal: MacInteractiveTerminal
    @State private var user = ""
    @State private var alias = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch terminal.state {
            case .idle:
                Text("此会话需要被控 Mac 的现场批准。")
            case .requested:
                Text("正在等待被控 Mac 现场批准…")
            case .approved:
                Text("已批准一次连接 · 授权 \(terminal.leaseMinutes ?? 0) 分钟")
                if terminal.socketPath == nil {
                    ProgressView("正在准备本机连接…")
                } else {
                    LabeledContent("被控 Mac 的系统账号") {
                        TextField("账号短名称", text: $user).accessibilityLabel("被控 Mac 的系统账号")
                            .deskInputBox()
                    }
                    LabeledContent("SSH 主机密钥别名") {
                        TextField("例如 office-mac", text: $alias).accessibilityLabel("SSH 主机密钥别名")
                            .deskInputBox()
                    }
                    if let command = terminal.sshCommand(user: user, alias: alias) {
                        Text("在系统终端运行下方命令。首次连接时，请向设备所有者核对主机密钥指纹。")
                        ScrollView {
                            Text(command).font(.system(.body, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(height: 116)
                        Button("打开系统终端") {
                            NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app"))
                        }
                    } else if !user.isEmpty && !alias.isEmpty {
                        Text("账号和别名最多 64 个字符，可用英文字母、数字、点、下划线和连字符，首字符不能是连字符。")
                            .foregroundStyle(.secondary)
                    }
                }
            case .connecting:
                Text("正在连接被控 Mac 的 SSH 服务…")
            case .connected:
                Text("已连接 SSH 服务，登录提示与退出状态在系统终端显示。")
            case .ended(let reason):
                Text(reason.title)
            }
            HStack {
                Spacer()
                if terminal.hasSession {
                    Button(terminal.state == .requested ? "取消请求" : "断开终端") { terminal.close() }
                        .buttonStyle(DeskButtonStyle(.secondary))
                } else {
                    Button("请求终端授权") { terminal.request() }
                        .buttonStyle(DeskButtonStyle(.primary))
                        .disabled(!terminal.available)
                }
            }
        }
    }
}
