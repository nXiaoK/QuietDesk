import AppKit
import Carbon
import CoreServices
import QuietDeskCore

typealias PowerSubmission = (outcome: DesktopPowerOutcome, error: String?)

enum SystemPowerAction {
    case restart, shutDown

    var eventID: AEEventID {
        switch self {
        case .restart: return AEEventID(kAERestart)
        case .shutDown: return AEEventID(kAEShutDown)
        }
    }

    var label: String {
        switch self {
        case .restart: return "重启电脑"
        case .shutDown: return "关机"
        }
    }
}

struct SystemPowerEventSender {
    var permission: (AEEventID) -> OSStatus
    var requestConsent: (AEEventID) -> Void
    var send: (AEEventID) -> OSStatus

    func perform(_ action: SystemPowerAction) -> PowerSubmission {
        let status = permission(action.eventID)
        switch status {
        case noErr:
            let result = send(action.eventID)
            return result == noErr ? (.submitted, nil)
                : (.failed, "被控端无法执行\(action.label)（系统错误 \(result)）")
        case OSStatus(errAEEventWouldRequireUserConsent):
            requestConsent(action.eventID)
            return (.denied, "被控 Mac 需要先授权：请在被控 Mac 弹出的对话框中允许 QuietDesk 控制“loginwindow”，然后重新操作")
        case OSStatus(errAEEventNotPermitted):
            return (.denied, "被控 Mac 未允许 QuietDesk 发送系统事件；请在被控 Mac 的“系统设置 → 隐私与安全性 → 自动化”中允许 QuietDesk 控制 loginwindow 后重试")
        default:
            return (.failed, "被控端无法执行\(action.label)（系统错误 \(status)）")
        }
    }

    private static func withTarget(_ body: (inout AEAddressDesc) -> OSStatus) -> OSStatus {
        var psn = ProcessSerialNumber(highLongOfPSN: 0, lowLongOfPSN: UInt32(kSystemProcess))
        var target = AEAddressDesc()
        let status = AECreateDesc(DescType(typeProcessSerialNumber), &psn, MemoryLayout<ProcessSerialNumber>.size, &target)
        guard status == noErr else { return OSStatus(status) }
        defer { AEDisposeDesc(&target) }
        return body(&target)
    }

    private static let consentGate = SystemPowerConsentGate()
    static let live = SystemPowerEventSender(
        permission: { id in withTarget { AEDeterminePermissionToAutomateTarget(&$0, AEEventClass(kCoreEventClass), id, false) } },
        requestConsent: { id in
            consentGate.request {
                _ = withTarget { AEDeterminePermissionToAutomateTarget(&$0, AEEventClass(kCoreEventClass), id, true) }
            }
        },
        send: { id in
            withTarget { target in
                var event = AppleEvent()
                let status = AECreateAppleEvent(AEEventClass(kCoreEventClass), id, &target,
                                                AEReturnID(kAutoGenerateReturnID), AETransactionID(kAnyTransactionID), &event)
                guard status == noErr else { return OSStatus(status) }
                defer { AEDisposeDesc(&event) }
                var reply = AppleEvent()
                let result = AESendMessage(&event, &reply, AESendMode(kAENoReply), kAEDefaultTimeout)
                AEDisposeDesc(&reply)
                return result
            }
        })
}

private final class SystemPowerConsentGate: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = false

    func request(_ operation: @escaping @Sendable () -> Void) {
        lock.lock()
        guard !pending else { lock.unlock(); return }
        pending = true
        lock.unlock()
        DispatchQueue.global(qos: .userInitiated).async {
            operation()
            self.lock.lock()
            self.pending = false
            self.lock.unlock()
        }
    }
}

@MainActor
final class RemoteDesktopActionExecutor {
    private(set) var isExecuting = false
    private let isLocked: () -> Bool
    private let isTrusted: () -> Bool
    private let isSecureInput: () -> Bool
    private let postEvent: (CGEvent) -> Void
    private let makeKeyEvent: (CGKeyCode, Bool) -> CGEvent?
    private let currentFlags: () -> CGEventFlags
    private let waitForKeyRelease: () async throws -> Void
    private let performLockScreen: @MainActor (() -> Bool) async -> PowerSubmission
    private let performSystemPower: (SystemPowerAction) -> PowerSubmission
    private var generation = UUID()
    private var pendingReleases: [CGEvent] = []

    init(isLocked: @escaping () -> Bool = { ScreenLockState.isLockedOnConsole },
         isTrusted: @escaping () -> Bool = { AXIsProcessTrusted() },
         isSecureInput: @escaping () -> Bool = { IsSecureEventInputEnabled() },
         postEvent: @escaping (CGEvent) -> Void = { $0.post(tap: .cghidEventTap) },
         makeKeyEvent: @escaping (CGKeyCode, Bool) -> CGEvent? = {
             CGEvent(keyboardEventSource: nil, virtualKey: $0, keyDown: $1)
         },
         currentFlags: @escaping () -> CGEventFlags = { CGEventSource.flagsState(.combinedSessionState) },
         waitForKeyRelease: @escaping () async throws -> Void = {
             try await Task.sleep(for: .milliseconds(30))
         },
         performLockScreen: @escaping @MainActor (() -> Bool) async -> PowerSubmission = { mayRetry in
             let locker = SystemScreenLock()
             if let failure = locker.lock() { return (.failed, failure) }
             if let failure = await locker.confirmLocked(allowFallback: mayRetry) {
                 return (.unconfirmed, failure)
             }
             return (.submitted, nil)
         },
         performSystemPower: @escaping (SystemPowerAction) -> PowerSubmission = { action in
             SystemPowerEventSender.live.perform(action)
         }) {
        self.isLocked = isLocked
        self.isTrusted = isTrusted
        self.isSecureInput = isSecureInput
        self.postEvent = postEvent
        self.makeKeyEvent = makeKeyEvent
        self.currentFlags = currentFlags
        self.waitForKeyRelease = waitForKeyRelease
        self.performLockScreen = performLockScreen
        self.performSystemPower = performSystemPower
    }

    func performPower(_ action: RemoteDesktopAction, authorized: () -> Bool) async -> PowerSubmission {
        guard !isExecuting else { return (.denied, "正在发送上一次桌面操作，请稍候") }
        func permitsSubmission() -> Bool { !Task.isCancelled && isTrusted() && authorized() }
        guard permitsSubmission() else { return (.denied, "会话状态或权限已变化，电源操作已取消") }
        isExecuting = true
        defer { isExecuting = false }
        switch action {
        case .lockScreen:
            if isLocked() { return (.submitted, nil) }
            return await performLockScreen(permitsSubmission)
        case .restartSystem:
            if isLocked() { return (.denied, "远端已锁屏，请先解锁后再重启") }
            return performSystemPower(.restart)
        case .shutDownSystem:
            if isLocked() { return (.denied, "远端已锁屏，请先解锁后再关机") }
            return performSystemPower(.shutDown)
        default:
            return (.failed, "操作不属于电源控制")
        }
    }

    // The caller releases and suspends ordinary remote input while posting a shortcut.
    func perform(_ action: RemoteDesktopAction) async -> String? {
        guard !isExecuting else { return "正在发送上一次桌面操作，请稍候" }
        guard !Task.isCancelled else { return "桌面操作已取消" }
        if let error = unavailableReason { return error }
        let key: CGKeyCode
        let usesControl = action != .showDesktop
        switch action {
        case .previousSpace: key = CGKeyCode(kVK_LeftArrow)
        case .nextSpace: key = CGKeyCode(kVK_RightArrow)
        case .missionControl: key = CGKeyCode(kVK_UpArrow)
        case .showDesktop: key = CGKeyCode(kVK_F11)
        case .lockScreen, .restartSystem, .shutDownSystem: return nil
        }
        // Prepare releases before sending any press, including allocation failure paths.
        guard let keyDown = makeKeyEvent(key, true), let keyUp = makeKeyEvent(key, false) else {
            return "无法建立远端桌面快捷键事件"
        }
        let capsLock = currentFlags().intersection(.maskAlphaShift)
        let controlEvents: (down: CGEvent, up: CGEvent)?
        if usesControl {
            guard let controlDown = makeKeyEvent(CGKeyCode(kVK_Control), true),
                  let controlUp = makeKeyEvent(CGKeyCode(kVK_Control), false) else {
                return "无法建立远端桌面快捷键事件"
            }
            controlDown.type = .flagsChanged
            controlDown.flags = capsLock.union(.maskControl)
            controlUp.type = .flagsChanged
            controlUp.flags = capsLock
            controlEvents = (controlDown, controlUp)
        } else {
            controlEvents = nil
        }
        // The registered defaults are Control-Fn for the arrows and Fn-F11 for Show Desktop.
        let shortcutFlags: CGEventFlags = usesControl ? [.maskControl, .maskSecondaryFn, .maskNumericPad] : [.maskSecondaryFn]
        for event in [keyDown, keyUp] {
            event.flags = capsLock.union(shortcutFlags)
            event.setIntegerValueField(.keyboardEventAutorepeat, value: 0)
        }

        let token = UUID()
        generation = token
        isExecuting = true
        defer {
            releaseKeys()
            isExecuting = false
        }
        if let controlEvents {
            pendingReleases.append(controlEvents.up)
            postEvent(controlEvents.down)
        }
        guard generation == token, !Task.isCancelled else { return "桌面操作已取消" }
        if let error = unavailableReason { return error }
        pendingReleases.insert(keyUp, at: 0)
        postEvent(keyDown)
        do { try await waitForKeyRelease() }
        catch { return "桌面操作已取消" }
        guard generation == token, !Task.isCancelled else { return "桌面操作已取消" }
        if let error = unavailableReason { return error }
        return nil
    }

    func cancel() {
        generation = UUID()
        releaseKeys()
    }

    private var unavailableReason: String? {
        if isLocked() { return "远端已锁屏，暂不能选择桌面" }
        if !isTrusted() { return "远端辅助功能权限未生效，无法选择桌面" }
        if isSecureInput() { return "远端安全输入已开启，暂不能选择桌面" }
        return nil
    }

    private func releaseKeys() {
        let releases = pendingReleases
        pendingReleases.removeAll()
        for event in releases { postEvent(event) }
    }
}
