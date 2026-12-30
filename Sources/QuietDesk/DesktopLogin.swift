import Foundation
import QuietDeskCore

extension WorkspacePanels {
    func accountLogin(_ model: AccountModel) -> RPC.AccountLogin {
        let snapshot = model.snapshot
        let server = snapshot?.server
        let login = snapshot?.login
        let web = server.map { OfficialAccount.isOrigin($0.webURL) } ?? false
        let expires = login.flatMap { $0.expiresAt > 0 ? $0.expiresAt : nil }
        let pending = snapshot?.phase == .loggingIn
        return .init(url: OfficialAccount.origin, configured: true,
                     register: web && ["open", "invite"].contains(server?.registration ?? ""), forgot: web,
                     verify: login?.webURL.flatMap(OfficialAccount.webURL) != nil, pending: pending,
                     message: pending ? login?.message : nil, expires: pending ? expires : nil,
                     code: pending && login?.stage == .deviceCode ? login?.userCode : nil,
                     hint: server?.mailUnavailableMessage)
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
            if request.step == .verify, login.verify, let url = model.snapshot?.login.webURL { model.openLoginPage(url); return }
            if request.step == .cancelLogin && login.pending { model.cancelLogin(); return }
        }
        guard !login.pending else { throw RPC.Failure.stale }
        switch operation {
        case .accountAction(let input):
            switch input.step {
            case .probe: model.probeOfficialService()
            case .register where login.register: model.openPublicPage("/register")
            case .forgot where login.forgot: model.openPublicPage("/forgot")
            case .deviceCode where login.configured: model.startDeviceCode()
            default: throw RPC.Failure.stale
            }
        case .signIn(let input) where login.configured:
            try checkCredentials(input)
            model.login(username: input.username, password: input.password, totp: input.totp)
        case .signInLink(let input):
            let link = input.link.trimmingCharacters(in: .whitespacesAndNewlines)
            guard OfficialAccount.isEnrollmentLink(link) else {
                throw RPC.Failure.invalid("link", t("请使用官方账号的登录链接。", "Enter a sign-in link from the official QuietDesk service."))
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
