import AppKit
import IOKit.hid

@MainActor
final class PermissionGuide {
    enum Kind {
        case screenRecording, accessibility, inputMonitoring

        static func missingKeyboardPermission(accessibility: Bool, inputMonitoring: Bool) -> Self? {
            if !accessibility { return .accessibility }
            if !inputMonitoring { return .inputMonitoring }
            return nil
        }

        var shortcutStatus: String {
            "本机「\(title)」未生效，系统快捷键仍在本机执行"
        }

        var title: String {
            switch self {
            case .screenRecording: return "屏幕录制"
            case .accessibility: return "辅助功能"
            case .inputMonitoring: return "输入监控"
            }
        }

        var purpose: String {
            switch self {
            case .screenRecording: return "用于被控 Mac 传送画面；生效后请返回“共享这台 Mac”点“开启共享”，不会自动开始。"
            case .accessibility: return "在被控 Mac 上用于接受键盘鼠标控制；在控制 Mac 上用于本机键盘监听。两台 Mac 的授权不能互相代替。"
            case .inputMonitoring: return "用于这台控制 Mac 监听 Caps Lock 与系统快捷键；不代替被控 Mac 的控制授权。"
            }
        }

        var settingsURL: URL? {
            let pane: String
            switch self {
            case .screenRecording: pane = "Privacy_ScreenCapture"
            case .accessibility: pane = "Privacy_Accessibility"
            case .inputMonitoring: pane = "Privacy_ListenEvent"
            }
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?" + pane)
        }

        var isEffective: Bool {
            switch self {
            case .screenRecording: return CGPreflightScreenCaptureAccess()
            case .accessibility: return AXIsProcessTrusted()
            case .inputMonitoring: return IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
            }
        }
    }

    private let permissionCheck: (Kind) -> Bool
    private(set) var pending: Kind?
    var showPermissions: (() -> Void)?

    init(permissionCheck: @escaping (Kind) -> Bool = { $0.isEffective }) {
        self.permissionCheck = permissionCheck
    }

    func present(for kind: Kind) {
        guard !permissionCheck(kind) else { close(); return }
        showPermissions?()
        pending = kind
    }

    func close() { pending = nil }

    func refreshStatus() {
        if let pending, permissionCheck(pending) { close() }
    }
}
