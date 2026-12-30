import Foundation
import QuietDeskCore

extension WorkspacePanels {
    func sessionPrivacy(_ models: DeskModels) -> RPC.PrivacyState? {
        guard let id = sessionID else { return nil }
        guard let session = models.session(for: id), session.connected else {
            return .init(id: id.uuidString, name: "", ended: true, keyboardTitle: "", keyboardDetail: "",
                         keyboardStatus: "", missingPermission: false, desktopStatus: "", desktopActions: [],
                         unavailable: true, status: "", locked: true, muted: false, curtain: false, dim: false, lock: false,
                         canDim: false, canLock: false)
        }
        let settings = session.sessionEffects
        let step = session.remoteKeyboardNextStep
        let reason = session.desktopActionUnavailableReason
        let actions = RemoteDesktopAction.inlineOrder.filter(session.supportsDesktopAction).map {
            RPC.OptionName(id: $0.rawValue, name: QuietDeskText.text($0.title))
        }
        let policy = session.keyboardShortcutOverride.map { $0 ? RPC.KeyPolicy.forward : .local } ?? .inherit
        let unlock = session.unlockConfigurationID.map { configuration in
            RPC.UnlockState(credential: rowID(id.uuidString + configuration + String(session.unlockPasswordSaved)),
                            saved: session.unlockPasswordSaved, automatic: !session.unlockPasswordSaved || session.autoUnlockEnabled,
                            available: session.unlockPasswordSaved && !session.viewerApplications.scoped &&
                                session.supportsSessionUnlock && !session.unlockWorking,
                            status: session.unlockStatus, account: session.usesAccountUnlockIdentity)
        }
        return .init(id: id.uuidString, name: session.sessionWindowTitle, ended: false,
                     keyboardTitle: step.title, keyboardDetail: step.detail, keyboardStatus: session.systemShortcutStatus,
                     overrideKeys: session.canEditDeviceKeyboardPreset ? policy : nil,
                     missingPermission: session.missingShortcutPermission != nil,
                     desktopStatus: RemoteDesktopAction.detailText(unavailableReason: reason, status: session.desktopActionStatus,
                                                                  privacyEnabled: settings.privacy) ?? "",
                     desktopActions: session.supportsDesktopActions ? actions : [], unavailable: reason != nil,
                     status: session.sessionEffectsStatus, locked: !session.mayChangeSessionEffects,
                     muted: settings.muted, curtain: settings.privacy, dim: settings.dimBuiltInDisplay, lock: settings.lockOnDisconnect,
                     canDim: session.hostDisplayDimmable || settings.dimBuiltInDisplay,
                     canLock: session.supportsSessionLock || settings.lockOnDisconnect, unlock: unlock)
    }

    func changePrivacy(_ operation: RPC.Operation, _ models: DeskModels) throws {
        if case .leavePrivacy = operation {
            sessionID = nil
            resetFields()
            return
        }
        if case .inspectPrivacy(let target) = operation {
            guard let id = UUID(uuidString: target.id), let session = models.session(for: id), session.connected else { throw RPC.Failure.stale }
            session.refreshUnlockState()
            sessionID = id
            resetFields()
            return
        }
        guard let id = sessionID, let session = models.session(for: id), session.connected,
              let live = sessionPrivacy(models) else { throw RPC.Failure.stale }
        switch operation {
        case .setKeyboard(let input) where live.overrideKeys != nil:
            session.setDeviceKeyboardShortcutOverride(input.preference == .inherit ? nil : input.preference == .forward)
        case .showKeyboardPermissions where live.missingPermission: session.openMissingShortcutPermission()
        case .desktopAction(let target) where !live.unavailable:
            guard let action = RemoteDesktopAction(rawValue: target.id),
                  live.desktopActions.contains(where: { $0.id == target.id }) else { throw RPC.Failure.stale }
            session.sendDesktopAction(action)
        case .setEffect(let input) where !live.locked:
            switch input.effect {
            case .mute: session.setRemoteMuted(input.enabled)
            case .curtain: session.setRemotePrivacy(input.enabled)
            case .dim where live.canDim: session.setRemoteDisplayDim(input.enabled)
            case .lock where live.canLock: session.setRemoteLockOnDisconnect(input.enabled)
            default: throw RPC.Failure.stale
            }
        case .removeUnlock(let target) where live.unlock?.credential == target.id && live.unlock?.saved == true:
            session.removeUnlockPassword()
        case .unlockNow(let target) where live.unlock?.credential == target.id && live.unlock?.available == true:
            session.unlockNow()
        case .saveUnlock(let input) where live.unlock?.credential == input.credential:
            if !input.password.isEmpty {
                guard input.password.rangeOfCharacter(from: .controlCharacters) == nil,
                      session.saveUnlockPassword(input.password, autoUnlock: input.automatic) else {
                    throw RPC.Failure.invalid("password", session.unlockStatus)
                }
            } else if live.unlock?.saved == true { session.setAutoUnlock(input.automatic) }
            else { throw RPC.Failure.invalid("password", t("请输入锁屏密码。", "Enter the lock screen password.")) }
        default: throw RPC.Failure.stale
        }
    }
}
