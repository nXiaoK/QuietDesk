#if os(iOS)
import QuietDeskCore
import SwiftUI

struct MobileOutboundProxySettings: View {
    typealias Scope = OutboundProxyRouting.Scope

    @Environment(\.dismiss) private var dismiss
    @State private var scope: Scope = .account
    @State private var draft = OutboundProxySettings.Draft()
    @State private var status = ""

    var body: some View {
        NavigationStack {
            Form {
                Picker("范围", selection: $scope) {
                    Text("账号控制面").tag(Scope.account)
                    Text("应用中继").tag(Scope.relay)
                    Text("设备直连").tag(Scope.direct)
                }
                Toggle("此范围必经代理", isOn: $draft.enabled)
                if draft.enabled {
                    Picker("协议", selection: $draft.kind) {
                        ForEach(OutboundProxy.Kind.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    TextField("代理域名或 IP（IPv6 不加括号）", text: $draft.host).textInputAutocapitalization(.never).autocorrectionDisabled()
                    TextField("端口", text: $draft.port).keyboardType(.numberPad)
                    Toggle("使用代理账号认证", isOn: $draft.authentication)
                    if draft.authentication {
                        SecureField("用户名", text: $draft.username)
                        SecureField("密码", text: $draft.password)
                        Text("修改并保存时请重新输入代理用户名和密码。").font(.caption)
                    }
                    Text("代理凭据由钥匙串保存。HTTP CONNECT 和 SOCKS5 的代理认证经过代理所在网络，请使用可信的代理和网络。")
                        .font(.caption)
                } else {
                    Text("使用原有线路及 DNS 行为。").font(.caption)
                }
                Button("保存代理设置", action: save)
                if !status.isEmpty { Text(status).font(.caption).textSelection(.enabled) }
                Text("启用后，目标域名由代理解析。")
                    .font(.caption)
            }
            .navigationTitle("出站代理")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
        .onAppear(perform: load)
        .onChange(of: scope) { _, _ in load() }
    }

    private func load() {
        status = ""
        draft = .init(profile: try? OutboundProxySettings.profile(scope))
    }

    private func save() {
        do {
            try draft.save(scope)
            status = "已保存。退出并重新打开 QuietDesk 后生效。"
        } catch { status = error.localizedDescription }
    }
}
#endif
