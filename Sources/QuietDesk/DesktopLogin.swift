import Foundation
import QuietDeskCore

extension WorkspacePanels {
    func accountLogin(_ model: AccountModel) -> RPC.AccountLogin {
        let snapshot = model.snapshot
        let server = snapshot?.server
        let login = snapshot?.login
        let web = server?.webURL.isEmpty == false
        let expires = login.flatMap { $0.expiresAt > 0 ? $0.expiresAt : nil }
        let pending = snapshot?.phase == .loggingIn
        return .init(url: model.configuredServer, configured: !model.configuredServer.isEmpty, canClear: !model.configuredServer.isEmpty,
                     register: web && ["open", "invite"].contains(server?.registration ?? ""), forgot: web,
                     verify: login?.webURL?.isEmpty == false, pending: pending,
                     message: pending ? login?.message : nil, expires: pending ? expires : nil,
                     code: pending && login?.stage == .deviceCode ? login?.userCode : nil,
                     pin: model.pendingPin.map { .init(url: $0.url, fingerprint: $0.fingerprint) },
                     hint: server?.mailUnavailableMessage)
    }

    func checkedServer(_ input: String) throws -> String {
        var origin = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if origin.hasSuffix("/") { origin.removeLast() }
        guard let parts = URLComponents(string: origin), let scheme = parts.scheme?.lowercased(),
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              parts.path.isEmpty, parts.query == nil, parts.fragment == nil, !origin.hasSuffix(":"),
              !origin.contains(where: { $0.isWhitespace }), !host.contains("%"),
              (1...65535).contains(parts.port ?? 443),
              scheme == "https" || (scheme == "http" && ["127.0.0.1", "localhost", "[::1]", "::1"].contains(host.lowercased())) else {
            throw RPC.Failure.invalid("url", t("请填写 HTTPS 服务器地址，不含路径、账号或参数。", "Enter an HTTPS origin without a path, credentials or query."))
        }
        return origin
    }

    func enrollmentCode(_ value: String) throws -> String {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).filter { $0 != " " && $0 != "-" }
        guard normalized.utf8.count == 8, normalized.utf8.allSatisfy({ $0 < 128 }),
              normalized.uppercased().utf8.allSatisfy("23456789ABCDEFGHJKLMNPQRSTUVWXYZ".utf8.contains) else {
            throw RPC.Failure.invalid("code", t("请输入 8 位设备码。", "Enter the eight-character device code."))
        }
        return normalized.uppercased()
    }

    func changeLogin(_ operation: RPC.Operation, _ model: AccountModel) throws {
        let login = accountLogin(model)
        if case .accountAction(let request) = operation {
            if request.step == .verify, let url = model.snapshot?.login.webURL, !url.isEmpty { model.openLoginPage(url); return }
            if request.step == .cancelLogin && login.pending { model.cancelLogin(); return }
            if login.pin != nil && !login.pending {
                if request.step == .reject { model.rejectServerPin(); return }
                if request.step == .trust { model.trustServer(); return }
            }
        }
        guard !login.pending && login.pin == nil else { throw RPC.Failure.stale }
        switch operation {
        case .accountAction(let input):
            switch input.step {
            case .clearServer where login.canClear: model.clearServer()
            case .register where login.register: model.openPublicPage("/register")
            case .forgot where login.forgot: model.openPublicPage("/forgot")
            case .deviceCode where login.configured: model.startDeviceCode()
            default: throw RPC.Failure.stale
            }
        case .setAccountServer(let input): model.setServer(try checkedServer(input.url))
        case .signIn(let input) where login.configured:
            try checkCredentials(input)
            model.login(username: input.username, password: input.password, totp: input.totp)
        case .signInLink(let input):
            let link = input.link.trimmingCharacters(in: .whitespacesAndNewlines)
            guard link.hasPrefix("quietdesk://enroll?"), link.utf8.count <= 512 else {
                throw RPC.Failure.invalid("link", t("请输入完整的 QuietDesk 登录链接。", "Enter a complete QuietDesk sign-in link."))
            }
            model.login(link: link)
        default: throw RPC.Failure.stale
        }
    }

    func checkCredentials(_ input: RPC.SignIn) throws {
        guard !input.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, input.username.utf8.count <= 254 else {
            throw RPC.Failure.invalid("username", t("请输入账号，最多 254 字节。", "Enter an account name, up to 254 bytes."))
        }
        guard !input.password.isEmpty, input.password.utf8.count <= 512 else {
            throw RPC.Failure.invalid("password", t("请输入密码，最多 512 字节。", "Enter a password, up to 512 bytes."))
        }
        guard input.totp.utf8.count <= 32 else {
            throw RPC.Failure.invalid("totp", t("请检查两步验证码。", "Check the authenticator code."))
        }
    }
}
