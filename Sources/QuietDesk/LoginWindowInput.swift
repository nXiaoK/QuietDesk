import CoreGraphics
import Foundation
import IOKit
import IOKit.hidsystem

/// Keyboard and pointer delivery for the login window. Events posted with `CGEvent.post` by a
/// root launch agent never reach the login window, and creating an HID-state event source there
/// blocks forever. The HID system connection delivers them, but only from a process running as
/// the user that owns the console session: root after a logout, `_windowserver` after a restart.
/// A helper copy of this executable therefore drops to that user and posts the events.
enum LoginWindowInput {
    static let helperArgument = "--login-window-input"

    private struct Record {
        var type: UInt32 = 0
        var flags: UInt32 = 0
        var options: UInt32 = 0
        var x: Int16 = 0
        var y: Int16 = 0
        var data = NXEventData()
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var helper: (process: Process, input: FileHandle)?

    static func post(_ event: CGEvent) {
        var record = Record()
        record.type = event.type.rawValue
        record.flags = UInt32(truncatingIfNeeded: event.flags.rawValue)
        switch event.type {
        case .keyDown, .keyUp:
            record.data.key.keyCode = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
            record.data.key.repeat = Int16(event.getIntegerValueField(.keyboardEventAutorepeat) == 0 ? 0 : 1)
            record.options = UInt32(kIOHIDSetGlobalEventFlags)
        case .flagsChanged:
            record.data.key.keyCode = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
            record.options = UInt32(kIOHIDSetGlobalEventFlags)
        case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp:
            let down = [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type)
            record.data.mouse.click = Int32(truncatingIfNeeded: event.getIntegerValueField(.mouseEventClickState))
            record.data.mouse.buttonNumber = UInt8(truncatingIfNeeded: event.getIntegerValueField(.mouseEventButtonNumber))
            record.data.mouse.pressure = down ? 255 : 0
            record.options = UInt32(kIOHIDSetCursorPosition)
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            record.data.mouseMove.dx = Int32(truncatingIfNeeded: event.getIntegerValueField(.mouseEventDeltaX))
            record.data.mouseMove.dy = Int32(truncatingIfNeeded: event.getIntegerValueField(.mouseEventDeltaY))
            record.options = UInt32(kIOHIDSetCursorPosition)
        case .scrollWheel:
            record.data.scrollWheel.deltaAxis1 = Int16(truncatingIfNeeded: event.getIntegerValueField(.scrollWheelEventDeltaAxis1))
            record.data.scrollWheel.deltaAxis2 = Int16(truncatingIfNeeded: event.getIntegerValueField(.scrollWheelEventDeltaAxis2))
            record.data.scrollWheel.pointDeltaAxis1 = Int32(truncatingIfNeeded: event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1))
            record.data.scrollWheel.pointDeltaAxis2 = Int32(truncatingIfNeeded: event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2))
        default:
            return
        }
        let location = event.location
        record.x = Int16(clamping: Int(location.x.rounded()))
        record.y = Int16(clamping: Int(location.y.rounded()))
        let bytes = withUnsafeBytes(of: &record) { Data($0) }
        lock.withLock {
            if helper?.process.isRunning != true { helper = launchHelper() }
            guard let input = helper?.input else { return }
            do { try input.write(contentsOf: bytes) } catch { helper = nil }
        }
    }

    private static func launchHelper() -> (process: Process, input: FileHandle)? {
        guard let executable = Bundle.main.executableURL else { return nil }
        signal(SIGPIPE, SIG_IGN)
        let process = Process()
        let pipe = Pipe()
        process.executableURL = executable
        process.arguments = [helperArgument]
        process.standardInput = pipe
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        return (process, pipe.fileHandleForWriting)
    }

    /// The helper: posts the records it reads until its input closes or the console changes hands.
    static func runHelper() -> Never {
        guard geteuid() == 0, let owner = consoleOwner() else { exit(1) }
        var connection: io_connect_t = 0
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(kIOHIDSystemClass))
        guard service != 0,
              IOServiceOpen(service, mach_task_self_, UInt32(kIOHIDParamConnectType), &connection) == KERN_SUCCESS,
              owner == 0 || (setgid(owner) == 0 && setuid(owner) == 0) else { exit(1) }
        let size = MemoryLayout<Record>.size
        while let bytes = try? FileHandle.standardInput.read(upToCount: size), bytes.count == size {
            var record = Record()
            withUnsafeMutableBytes(of: &record) { $0.copyBytes(from: bytes) }
            let result = IOHIDPostEvent(connection, record.type, IOGPoint(x: record.x, y: record.y), &record.data,
                                        UInt32(kNXEventDataVersion), record.flags, record.options)
            if result == kIOReturnNotPrivileged { exit(1) }
        }
        exit(0)
    }

    /// The user that owns the session shown on the console.
    private static func consoleOwner() -> uid_t? {
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        defer { IOObjectRelease(root) }
        guard let sessions = IORegistryEntryCreateCFProperty(root, "IOConsoleUsers" as CFString, nil, 0)?
            .takeRetainedValue() as? [[String: Any]] else { return nil }
        return sessions.first { $0["kCGSSessionOnConsoleKey"] as? Bool == true }
            .flatMap { $0["kCGSSessionUserIDKey"] as? NSNumber }?.uint32Value
    }
}
