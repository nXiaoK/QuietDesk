import AppKit
import ApplicationServices
import QuietDeskCore

/// Window-server coordinates are in global Quartz points, including for a Retina or portrait display.
struct MacApplicationWindow: Equatable, Sendable {
    let id: CGWindowID
    let pid: pid_t
    let bounds: CGRect
    let layer: Int

    static func visible() -> [Self] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        guard let rows = list as? [[String: Any]] else { return [] }
        return rows.compactMap { row in
            guard let id = row[kCGWindowNumber as String] as? CGWindowID, id != 0,
                  let pid = row[kCGWindowOwnerPID as String] as? pid_t, pid > 0,
                  let layer = row[kCGWindowLayer as String] as? Int, layer >= 0,
                  (row[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let rect = row[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: rect as CFDictionary), usable(bounds) else { return nil }
            return Self(id: id, pid: pid, bounds: bounds, layer: layer)
        }
    }

    static func documentSize(_ rect: CGRect) -> Bool {
        rect.width >= 32 && rect.height >= 24
    }

    static func usable(_ rect: CGRect) -> Bool {
        !rect.isNull && rect.minX.isFinite && rect.minY.isFinite &&
            (1...65_535).contains(rect.width) && (1...65_535).contains(rect.height)
    }
}

struct MacApplicationLayout: Equatable, Sendable {
    let pid: pid_t
    let windowID: CGWindowID?
    let display: CGRect
    let bounds: CGRect

    static func resolve(pid: pid_t, windowID: CGWindowID?, display: CGRect,
                        windows: [MacApplicationWindow]) -> Self? {
        let owned = windows.filter { $0.pid == pid && MacApplicationWindow.usable($0.bounds) }
        let rect: CGRect
        if let windowID {
            guard let window = owned.first(where: { $0.id == windowID && $0.layer == 0 }) else { return nil }
            rect = window.bounds
        } else {
            guard owned.contains(where: { $0.layer == 0 && $0.bounds.intersects(display) }) else { return nil }
            rect = owned.reduce(CGRect.null) { $0.union($1.bounds.intersection(display)) }.integral.intersection(display)
        }
        guard MacApplicationWindow.usable(rect), rect.width >= 2, rect.height >= 2 else { return nil }
        return Self(pid: pid, windowID: windowID, display: display, bounds: rect)
    }

    var crop: CGRect? {
        windowID == nil ? bounds.offsetBy(dx: -display.minX, dy: -display.minY) : nil
    }

    func keyboardWindow(in windows: [MacApplicationWindow], confirmFocus: (([CGRect]) -> Bool)?) -> MacApplicationWindow? {
        var overlays: [CGRect] = []
        for window in windows where window.pid == pid && window.layer == 0 {
            guard let windowID else { return window.bounds.intersects(display) ? window : nil }
            if window.id == windowID {
                guard window.bounds == bounds else { return nil }
                if !overlays.isEmpty {
                    // AX has no public Window Server ID. Never infer which of two coincident
                    // documents is focused, even when their titles happen to differ.
                    guard !windows.contains(where: { $0.pid == pid && $0.layer == 0 && $0.id != windowID && $0.bounds == bounds }),
                          confirmFocus?(overlays) == true else { return nil }
                }
                return window
            }
            // Title-bar controls and in-window overlays can be larger than a catalog thumbnail.
            // They must be contained, absent from the AX document list and never receive clicks.
            // A pop-up may hang past the edge. One that never touches the selection is a sibling.
            guard window.bounds != bounds, bounds.intersects(window.bounds) else { return nil }
            overlays.append(window.bounds)
        }
        return nil
    }

    func permits(_ input: RemoteInput, windows: [MacApplicationWindow],
                 hitTest: ((CGPoint) -> CGWindowID?)? = nil) -> Bool {
        destination(for: input, windows: windows, hitTest: hitTest) != nil
    }

    func destination(for input: RemoteInput, windows: [MacApplicationWindow],
                     hitTest: ((CGPoint) -> CGWindowID?)?, confirmFocus: (([CGRect]) -> Bool)? = nil) -> MacApplicationWindow? {
        guard input.relativeMouse != true,
              Self.resolve(pid: pid, windowID: windowID, display: display, windows: windows) == self else { return nil }
        switch input.kind {
        case .keyDown, .keyUp, .flags, .toggleCapsLock, .switchInputSource:
            return keyboardWindow(in: windows, confirmFocus: confirmFocus)
        default:
            let point = CGPoint(x: bounds.minX + input.x * (bounds.width - 1),
                                y: bounds.minY + input.y * (bounds.height - 1))
            // Window bounds alone cannot distinguish a transparent overlay from an
            // actual occluder. A missing live hit must never fall back to a rectangle.
            let hit = hitTest?(point)
            guard let top = windows.first(where: {
                $0.bounds.contains(point) && (hitTest == nil || $0.id == hit)
            }), top.pid == pid else { return nil }
            guard let windowID, top.id != windowID else { return top }
            // A menu or pop-up opened by the selected window takes the pointer while it is in front.
            guard let front = windows.firstIndex(of: top),
                  let selected = windows.firstIndex(where: { $0.id == windowID }), front < selected else { return nil }
            if top.layer > 0 { return top }
            guard MacApplicationWindow.documentSize(top.bounds), top.bounds != bounds,
                  confirmFocus?([top.bounds]) == true else { return nil }
            return top
        }
    }
}

/// Bound to one activated process and one capture geometry. Never post through the global HID tap.
final class MacApplicationInput: @unchecked Sendable {
    let epoch: UUID
    let layout: MacApplicationLayout
    private let active: @Sendable () -> Bool
    private let visible: @Sendable () -> [MacApplicationWindow]
    private let confirmFocus: (@Sendable ([CGRect]) -> Bool)?
    private let hitTest: (@Sendable (CGPoint) -> CGWindowID?)?
    private let deliver: @Sendable (CGEvent) -> Void

    init(epoch: UUID = UUID(), layout: MacApplicationLayout, active: @escaping @Sendable () -> Bool,
         visible: @escaping @Sendable () -> [MacApplicationWindow] = { MacApplicationWindow.visible() },
         confirmFocus: (@Sendable ([CGRect]) -> Bool)? = nil,
         hitTest: (@Sendable (CGPoint) -> CGWindowID?)? = nil,
         deliver: @escaping @Sendable (CGEvent) -> Void) {
        self.epoch = epoch
        self.layout = layout
        self.active = active
        self.visible = visible
        self.confirmFocus = confirmFocus
        self.hitTest = hitTest
        self.deliver = deliver
    }

    func destination(for input: RemoteInput) -> MacApplicationWindow? {
        guard input.applicationEpoch == epoch, active() else { return nil }
        return layout.destination(for: input, windows: visible(), hitTest: hitTest, confirmFocus: confirmFocus)
    }

    func accepts(_ input: RemoteInput) -> Bool { destination(for: input) != nil }

    func isFocused(in windows: [MacApplicationWindow]) -> Bool {
        layout.keyboardWindow(in: windows, confirmFocus: confirmFocus) != nil
    }

    func acceptsKeyboard() -> Bool { windowsForKeyboard() != nil }

    /// Use one snapshot to check keyboard focus and locate any associated IME panel.
    func windowsForKeyboard() -> [MacApplicationWindow]? {
        guard active() else { return nil }
        let windows = visible()
        guard layout.destination(for: .init(kind: .keyDown), windows: windows,
                                 hitTest: nil, confirmFocus: confirmFocus) != nil else { return nil }
        return windows
    }

    func injector() -> InputInjector {
        InputInjector(concurrentBounds: layout.bounds, postEvent: deliver)
    }

    @MainActor
    private static func windowUnderPointer(_ point: CGPoint) -> CGWindowID? {
        // AppKit starts at the lower-left of the primary display. Quartz starts at its upper-left.
        let screenPoint = CGPoint(x: point.x, y: CGDisplayBounds(CGMainDisplayID()).height - point.y)
        let id = NSWindow.windowNumber(at: screenPoint, belowWindowWithWindowNumber: 0)
        return id > 0 ? CGWindowID(exactly: id) : nil
    }

    @MainActor
    static func live(owner: NSRunningApplication, layout: MacApplicationLayout) -> MacApplicationInput {
        // A pointer over a pop-up asks on every event. AX is too slow for that.
        let recent = RecentFocus()
        return MacApplicationInput(layout: layout, active: {
            owner.isActive && !owner.isTerminated && ScreenLockState.isUnlockedOnConsole
        }, confirmFocus: { overlays in
            recent.value(for: overlays) {
                MacApplicationWindowAccess.confirmsFocus(pid: layout.pid, bounds: layout.bounds, overlays: overlays)
            }
        }, hitTest: { point in
            if Thread.isMainThread { return MainActor.assumeIsolated { windowUnderPointer(point) } }
            return DispatchQueue.main.sync { windowUnderPointer(point) }
        }, deliver: { event in
            guard !owner.isTerminated, owner.processIdentifier == layout.pid else { return }
            event.postToPid(layout.pid)
        })
    }
}

private final class RecentFocus: @unchecked Sendable {
    private let lock = NSLock()
    private var last: (overlays: [CGRect], confirmed: Bool, time: TimeInterval)?

    func value(for overlays: [CGRect], read: () -> Bool) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        if let last = lock.withLock({ last }), last.overlays == overlays, now - last.time < 0.2 { return last.confirmed }
        let confirmed = read()
        lock.withLock { last = (overlays, confirmed, now) }
        return confirmed
    }
}
