import Foundation
import QuietDeskCore

extension WorkspacePanels {
    func accessState(_ account: AccountModel) -> RPC.AccessState {
        var state = RPC.AccessState(configured: false, expired: false, canExpire: true, blocked: true, note: t("请先登录账号。", "Sign in first."))
        guard let owner = AccountInstallationBinding(snapshot: account.snapshot) else { return state }
        do {
            let existing = try UnattendedPassword.shared.load(owner)
            let login = LoginWindowHost.enabled
            state.key = rowID("\(owner.account):\(owner.installation):\(owner.serverURL):\(login):\(existing != nil)")
            state.configured = existing != nil
            state.expired = existing.map { !$0.isCurrent() } ?? false
            state.expiresAt = existing?.expiresAt.map { Int64($0.timeIntervalSince1970) }
            state.blocked = accessBusy
            state.note = t("已验证的同账号设备可控制桌面、读写共享文件并连接本机 SSH。更新密码或撤销授权后需重新验证。",
                           "Verified devices on this account may control the desktop, access shared files and use SSH. Changing the PIN revokes remembered access.")
            state.boot = .init(enabled: login, canEnable: true, canDisable: login,
                               note: t("仅提供登录窗口画面与键鼠。需要本机管理员确认，并将登录窗口作为另一台设备加入账号。开启文件保险箱时，冷启动后仍须在本机解锁磁盘。",
                                       "Provides display and input at the login window. Requires local administrator approval and registers another device. FileVault still requires local disk unlock after a cold boot."))
        } catch { state.note = error.localizedDescription }
        return state
    }

    func changeAccess(_ input: RPC.AccessChange, _ models: DeskModels) throws {
        let account = models.services.account
        let state = accessState(account)
        guard !state.blocked, input.key == state.key, let owner = AccountInstallationBinding(snapshot: account.snapshot) else {
            throw RPC.Failure.stale
        }
        switch input.step {
        case .revoke where state.configured:
            try UnattendedPassword.shared.remove(owner)
            models.host.unattendedPasswordChanged(enabled: false)
            message = t("已撤销授权。", "Authorization revoked.")
        case .save:
            let expiry = input.expiresAt.map { Date(timeIntervalSince1970: TimeInterval($0)) }
            if let expiry, expiry <= Date() || expiry > Date.distantFuture {
                throw RPC.Failure.invalid("expiry", t("请填写有效的未来时间。", "Choose a valid future time."))
            }
            try UnattendedPassword.shared.save(try checkedPIN(input), expiresAt: expiry, for: owner)
            models.host.unattendedPasswordChanged(enabled: true)
            message = t("授权已保存。", "Authorization saved.")
        case .enableBoot where state.boot?.canEnable == true:
            try changeBootAccess(try checkedPIN(input), owner: owner, account: account)
        case .disableBoot where state.boot?.canDisable == true:
            try changeBootAccess(nil, owner: owner, account: account)
        default: throw RPC.Failure.stale
        }
    }

    func checkedPIN(_ input: RPC.AccessChange) throws -> String {
        guard let pin = input.pin, UnattendedPassword.valid(pin) else {
            throw RPC.Failure.invalid("pin", t("请输入六位数字密码。", "Enter a six-digit PIN."))
        }
        guard input.confirm == pin else {
            throw RPC.Failure.invalid("confirm", t("两次密码不一致。", "The PINs do not match."))
        }
        return pin
    }

    private func changeBootAccess(_ pin: String?, owner: AccountInstallationBinding, account: AccountModel) throws {
        guard !accessBusy, owner == AccountInstallationBinding(snapshot: account.snapshot) else { throw DeskError.invalid("账号已变化") }
        accessBusy = true
        let current = token
        Task {
            defer { accessBusy = false }
            do {
                let ok: Bool
                if let pin {
                    let link = try await account.loginWindowEnrollmentLink()
                    guard owner == AccountInstallationBinding(snapshot: account.snapshot), current == token else { return }
                    ok = await LoginWindowHost.enable(link: link, pin: pin)
                } else { ok = await LoginWindowHost.disable() }
                guard current == token else { return }
                if ok { message = t("开机授权已更新。", "Login window access updated.") }
                else { problem = t("操作未完成，请检查管理员授权和账号网络。", "Check administrator approval and the account connection.") }
            } catch { if current == token { problem = error.localizedDescription } }
        }
    }
}

extension AccountIDConnectState {
    func acceptsPasswordLength(_ password: String) -> Bool {
        password.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars.count >= (minFixedPassword ?? 8)
    }
}
