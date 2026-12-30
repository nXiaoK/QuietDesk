import Foundation
import QuietDeskCore

extension WorkspacePanels {
    func proxyState() -> RPC.ProxyState {
        .init(profiles: OutboundProxySettings.Scope.allCases.map { scope in
            let result = Result { try OutboundProxySettings.profile(scope) }
            let current = OutboundProxySettings.Draft(profile: try? result.get())
            let unreadable: Bool
            switch result {
            case .success: unreadable = false
            case .failure: unreadable = true
            }
            let profile = RPC.ProxyProfile(scope: RPC.ProxyScope(rawValue: scope.rawValue)!,
                enabled: unreadable || current.enabled, kind: current.kind == .connect ? .connect : .socks5,
                host: current.host, port: current.port, authentication: current.authentication)
            return RPC.ProxyStatus(profile: profile, unreadable: unreadable)
        })
    }

    func validatedProxy(_ input: RPC.ProxyWrite) throws -> OutboundProxySettings.Draft {
        let current = input.profile
        var draft = OutboundProxySettings.Draft()
        guard current.enabled else { return draft }
        func invalid(_ field: String, _ zh: String, _ en: String) -> RPC.Failure {
            .invalid(current.scope.rawValue + "-" + field, t(zh, en))
        }
        guard let port = UInt16(current.port), port > 0, current.port.utf8.allSatisfy({ (48...57).contains($0) }) else {
            throw invalid("port", "端口范围为 1 至 65535。", "Enter a port from 1 to 65535.")
        }
        draft.kind = current.kind == .connect ? .connect : .socks5
        guard let proxy = try? OutboundProxy(kind: draft.kind, host: current.host, port: port) else {
            throw invalid("host", "请输入域名或 IP 地址。", "Enter a hostname or IP address.")
        }
        draft.enabled = true
        draft.host = proxy.host
        draft.port = String(port)
        if current.authentication {
            func valid(_ value: String) -> Bool {
                !value.isEmpty && value.utf8.count <= 255 && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            }
            guard valid(input.username), !input.username.contains(":") else {
                throw invalid("username", "请重新输入用户名，不能包含冒号，最多 255 字节。", "Re-enter the username without colons, up to 255 bytes.")
            }
            guard valid(input.password) else {
                throw invalid("password", "请重新输入密码，最多 255 字节。", "Re-enter the password, up to 255 bytes.")
            }
            draft.authentication = true
            draft.username = input.username
            draft.password = input.password
        }
        return draft
    }

    func changeProxy(_ operation: RPC.Operation) throws {
        guard case .saveProxy(let input) = operation,
              let scope = OutboundProxySettings.Scope(rawValue: input.profile.scope.rawValue) else { throw RPC.Failure.stale }
        var draft = try validatedProxy(input)
        try draft.save(scope)
        message = t("已保存，重新打开 QuietDesk 后生效。", "Saved. Relaunch QuietDesk to apply.")
    }
}
