import AppKit
import Carbon
import Darwin

@MainActor
protocol SessionScreenLocking: AnyObject {
    /// Why this Mac cannot lock itself, or nil when a lock method is available.
    var unavailableReason: String? { get }
    /// Starts the lock right away; returns a failure when no method could be started.
    func lock() -> String?
    /// Waits briefly until the system reports a locked session.
    func confirmLocked() async -> String?
}

@MainActor
final class SystemScreenLock: SessionScreenLocking {
    private typealias LockImmediately = @convention(c) () -> Int32
    // The system's own lock entry point, resolved at run time; the ⌃⌘Q shortcut is the fallback.
    private static let lockImmediately: LockImmediately? = {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_LAZY),
              let symbol = dlsym(handle, "SACLockScreenImmediate") else { return nil }
        return unsafeBitCast(symbol, to: LockImmediately.self)
    }()
    private var postedShortcut = false

    var unavailableReason: String? {
        Self.lockImmediately != nil || AXIsProcessTrusted() ? nil : "被控端无法自动锁屏：系统锁屏接口不可用，且未授权辅助功能"
    }

    func lock() -> String? {
        if let lockImmediately = Self.lockImmediately { _ = lockImmediately(); return nil }
        return postLockShortcut() ? nil : "自动锁屏失败：系统锁屏接口不可用，且未授权辅助功能"
    }

    func confirmLocked() async -> String? {
        await confirmLocked(allowFallback: { true })
    }

    func confirmLocked(allowFallback: () -> Bool) async -> String? {
        if await waitForLock(seconds: 1.5) { return nil }
        if !postedShortcut, allowFallback(), postLockShortcut(), await waitForLock(seconds: 1.5) { return nil }
        return "已请求自动锁屏，但系统未进入锁屏状态"
    }

    private func postLockShortcut() -> Bool {
        guard AXIsProcessTrusted(), let source = CGEventSource(stateID: .hidSystemState) else { return false }
        postedShortcut = true
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_Q), keyDown: down) else { return false }
            event.flags = [.maskControl, .maskCommand]
            event.post(tap: .cghidEventTap)
        }
        return true
    }

    private func waitForLock(seconds: Double) async -> Bool {
        let deadline = ContinuousClock.now + .milliseconds(Int(seconds * 1000))
        while ContinuousClock.now < deadline, !Self.isLocked {
            do { try await Task.sleep(for: .milliseconds(100)) }
            catch { break }
        }
        return Self.isLocked
    }

    private static var isLocked: Bool {
        (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool == true
    }
}
