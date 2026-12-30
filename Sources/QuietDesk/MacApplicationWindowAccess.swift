import AppKit
import ApplicationServices
import QuietDeskCore

/// Public accessibility APIs do not expose the ScreenCaptureKit window ID. Change a minimized
/// window only when the two lists agree on a unique title and frame in the same process.
enum MacApplicationWindowAccess {
    struct Identity: Equatable, Sendable {
        let title: String
        let bounds: CGRect
    }

    struct State: Equatable, Sendable {
        let identity: Identity
        let minimized: Bool
        let canUnminimize: Bool
        /// A suggestion list or similar pop-up, which AX lists as a window without a window subrole.
        var auxiliary = false
    }

    static func isAuxiliary(subrole: String?) -> Bool {
        guard let subrole else { return false }
        return ![kAXStandardWindowSubrole, kAXDialogSubrole, kAXSystemDialogSubrole,
                 kAXFloatingWindowSubrole, kAXSystemFloatingWindowSubrole].contains(subrole)
    }

    /// While the Dock is restoring a window, the window server temporarily reports its icon
    /// and several intermediate rectangles as the real window. None is a valid capture crop.
    struct Restoration {
        private var previous: CGRect?
        private var since: TimeInterval = 0

        mutating func settled(_ bounds: CGRect?, at time: TimeInterval) -> Bool {
            guard let bounds, bounds == previous else {
                previous = bounds
                since = time
                return false
            }
            return time - since >= 0.4
        }
    }

    static func restorationIndex(for key: Identity, candidates: [Identity], windows: [State], hidden: Bool) -> Int? {
        guard !key.title.isEmpty, candidates.filter({ $0 == key }).count == 1 else { return nil }
        let matches = windows.indices.filter { windows[$0].identity == key }
        guard matches.count == 1, let index = matches.first else { return nil }
        let window = windows[index]
        return (window.minimized ? window.canUnminimize : hidden) ? index : nil
    }

    static func raiseIndex(bounds: CGRect, title: String?, windows: [State]) -> Int? {
        let visible = windows.indices.filter { !windows[$0].minimized && windows[$0].identity.bounds == bounds }
        if visible.count == 1 { return visible.first }
        guard let title, !title.isEmpty else { return nil }
        let named = visible.filter { windows[$0].identity.title == title }
        return named.count == 1 ? named.first : nil
    }

    static func states(pid: pid_t, deadline: TimeInterval) async -> [State] {
        await Task.detached(priority: .utility) {
            read(pid: pid, deadline: deadline).map(\.state)
        }.value
    }

    /// AX titles can include an app suffix or change with each tab or conversation. A decoration
    /// is safe to ignore for keyboard focus only when AX still identifies the selected document.
    static func focusIndex(bounds: CGRect, overlays: [CGRect], windows: [State]) -> Int? {
        // Capturing a window can also put its traffic-light controls in the AX window list.
        // They are smaller than a document and do not take keyboard focus. A document-sized
        // AX window still blocks the selection, even if it fits inside the original bounds.
        let possibleDocuments = overlays.filter(MacApplicationWindow.documentSize)
        guard let index = raiseIndex(bounds: bounds, title: nil, windows: windows),
              !windows.contains(where: { !$0.minimized && !$0.auxiliary && possibleDocuments.contains($0.identity.bounds) }) else { return nil }
        return index
    }

    static func confirmsFocus(pid: pid_t, bounds: CGRect, overlays: [CGRect]) -> Bool {
        let windows = read(pid: pid, deadline: SessionClock.now + 0.1)
        guard let index = focusIndex(bounds: bounds, overlays: overlays, windows: windows.map(\.state)) else { return false }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.05)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &focused) == .success,
              let focused else { return false }
        return CFEqual(focused, windows[index].element)
    }

    @MainActor
    static func raise(pid: pid_t, bounds: CGRect, title: String?) {
        let windows = read(pid: pid, deadline: SessionClock.now + 0.3)
        guard let index = raiseIndex(bounds: bounds, title: title, windows: windows.map(\.state)) else { return }
        AXUIElementPerformAction(windows[index].element, kAXRaiseAction as CFString)
    }

    @MainActor
    static func restore(_ key: Identity, candidates: [Identity], owner: NSRunningApplication, allowed: () -> Bool) -> Bool {
        guard allowed() else { return false }
        let pid = owner.processIdentifier
        let windows = read(pid: pid, deadline: SessionClock.now + 0.4)
        guard let index = restorationIndex(for: key, candidates: candidates, windows: windows.map(\.state), hidden: owner.isHidden),
              !owner.isTerminated, owner == NSRunningApplication(processIdentifier: pid), allowed() else { return false }
        let target = windows[index]
        if target.state.minimized,
           AXUIElementSetAttributeValue(target.element, kAXMinimizedAttribute as CFString, kCFBooleanFalse) != .success {
            return false
        }
        // unhide() may return false while AppKit is bringing the windows back asynchronously.
        // The caller checks the exact window's on-screen geometry before starting capture.
        if owner.isHidden {
            guard allowed() else { return false }
            owner.unhide()
        }
        return true
    }

    private static func read(pid: pid_t, deadline: TimeInterval) -> [(element: AXUIElement, state: State)] {
        guard pid > 0, pid != getpid(), SessionClock.now < deadline, AXIsProcessTrusted() else { return [] }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.1)
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &raw) == .success,
              let elements = raw as? [AXUIElement], elements.count <= RemoteApplicationResponse.maximumWindows else { return [] }
        let attributes = [kAXTitleAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXMinimizedAttribute, kAXSubroleAttribute] as CFArray
        var result: [(AXUIElement, State)] = []
        for element in elements {
            // A partial snapshot cannot establish uniqueness.
            guard SessionClock.now < deadline else { return [] }
            AXUIElementSetMessagingTimeout(element, 0.1)
            var values: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(element, attributes, [], &values) == .success,
                  let fields = values as? [AnyObject], fields.count == 5 else { return [] }
            var origin = CGPoint.zero, size = CGSize.zero
            guard CFGetTypeID(fields[1]) == AXValueGetTypeID(), CFGetTypeID(fields[2]) == AXValueGetTypeID(),
                  AXValueGetValue(fields[1] as! AXValue, .cgPoint, &origin),
                  AXValueGetValue(fields[2] as! AXValue, .cgSize, &size),
                  let minimized = fields[3] as? Bool else { continue }
            let identity = Identity(title: fields[0] as? String ?? "", bounds: CGRect(origin: origin, size: size))
            var writable = DarwinBoolean(false)
            if minimized { AXUIElementIsAttributeSettable(element, kAXMinimizedAttribute as CFString, &writable) }
            result.append((element, State(identity: identity, minimized: minimized, canUnminimize: writable.boolValue,
                                               auxiliary: isAuxiliary(subrole: fields[4] as? String))))
        }
        return result
    }
}
