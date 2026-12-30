import QuietDeskCore

extension RemoteDesktopAction {
    static let inlineOrder: [RemoteDesktopAction] = [.previousSpace, .missionControl, .nextSpace]

    var title: String {
        switch self {
        case .previousSpace: return "上一空间"
        case .nextSpace: return "下一空间"
        case .missionControl: return "调度中心，选择桌面…"
        case .showDesktop: return "显示桌面"
        case .lockScreen: return "锁定桌面"
        case .restartSystem: return "重启电脑"
        case .shutDownSystem: return "关机"
        }
    }

    var compactTitle: String {
        switch self {
        case .previousSpace: return "上一空间"
        case .missionControl: return "调度中心"
        case .showDesktop: return "显示桌面"
        case .nextSpace: return "下一空间"
        case .lockScreen: return "锁定桌面"
        case .restartSystem: return "重启电脑"
        case .shutDownSystem: return "关机"
        }
    }

    /// Shown in the window toolbar and the inline session tools row.
    var toolbarSymbol: String {
        switch self {
        case .previousSpace: return "arrow.left.square"
        case .nextSpace: return "arrow.right.square"
        case .missionControl: return "rectangle.3.group"
        case .showDesktop: return "macwindow"
        case .lockScreen: return "lock"
        case .restartSystem: return "arrow.counterclockwise"
        case .shutDownSystem: return "power"
        }
    }

    var toolbarHelp: String {
        switch self {
        case .previousSpace: return "切换到远端上一空间，也会经过全屏应用（远端默认 ⌃←）"
        case .nextSpace: return "切换到远端下一空间，也会经过全屏应用（远端默认 ⌃→）"
        case .missionControl: return "在远端打开调度中心，再点按画面选择桌面（远端默认 ⌃↑）"
        case .showDesktop: return "移开远端窗口，显示桌面（远端默认 Fn-F11）"
        case .lockScreen: return "立即锁定远端屏幕"
        case .restartSystem: return "请求远端电脑重启，未保存的内容可能丢失。"
        case .shutDownSystem: return "请求远端电脑关机，未保存的内容可能丢失。"
        }
    }

    func helpText(unavailableReason: String?, privacyEnabled: Bool) -> String {
        if let unavailableReason { return unavailableReason }
        return privacyEnabled ? toolbarHelp + "\n黑屏遮罩不保证覆盖调度中心和空间切换动画。" : toolbarHelp
    }

    static func detailText(unavailableReason: String?, status: String, privacyEnabled: Bool) -> String? {
        var lines: [String] = []
        if let unavailableReason {
            lines.append(unavailableReason)
        } else if !status.isEmpty {
            lines.append(status)
        }
        if privacyEnabled {
            lines.append("黑屏遮罩不保证覆盖调度中心和空间切换动画。")
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }
}
