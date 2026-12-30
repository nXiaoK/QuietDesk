import AppKit
import QuietDeskCore

func runSystemShortcutChecks() {
    let active = SystemShortcutScope(sessionActive: true, canControl: true, fullScreen: true, keyWindow: true, canvasFocused: true)
    run("System shortcuts are captured only for a focused, controllable fullscreen session") {
        var routing = SystemShortcutRouting()
        try check(routing.route(kind: .keyDown, keyCode: 49, scope: active) == .capture, "Command-Space was not capturable")
        for index in 0..<5 {
            var scope = active
            switch index {
            case 0: scope.sessionActive = false
            case 1: scope.canControl = false
            case 2: scope.fullScreen = false
            case 3: scope.keyWindow = false
            default: scope.canvasFocused = false
            }
            try check(routing.route(kind: .keyDown, keyCode: 49, scope: scope) == .passThrough && routing.capturedKeys.isEmpty,
                      "Inactive scope swallowed a local key or retained stale state")
        }
    }

    run("A viewer who chose so sends system shortcuts from a window too, under the same focus and control conditions") {
        var routing = SystemShortcutRouting()
        var windowed = active
        windowed.fullScreen = false
        // Without the choice a window keeps its shortcuts on this Mac, as before.
        try check(!windowed.isActive && routing.route(kind: .keyDown, keyCode: 48, scope: windowed) == .passThrough,
                  "A window captured Command-Tab without the viewer choosing it")
        windowed.capturesInWindow = true
        try check(windowed.isActive && routing.route(kind: .keyDown, keyCode: 48, scope: windowed) == .capture
                  && routing.route(kind: .keyUp, keyCode: 48, scope: windowed) == .capture, "The choice did not capture Command-Tab in a window")
        // Full screen captures with or without the choice.
        var fullScreen = active
        fullScreen.capturesInWindow = true
        try check(active.isActive && fullScreen.isActive, "The choice changed full-screen capture")
        // The choice replaces only the full-screen condition: everything else still has to hold.
        for index in 0..<4 {
            var scope = windowed
            switch index {
            case 0: scope.sessionActive = false
            case 1: scope.canControl = false
            case 2: scope.keyWindow = false
            default: scope.canvasFocused = false
            }
            try check(!scope.isActive && routing.route(kind: .keyDown, keyCode: 49, scope: scope) == .passThrough && routing.capturedKeys.isEmpty,
                      "A window without focus or control swallowed a local shortcut")
        }
        try check(SystemShortcutScope().capturesInWindow == false, "Capturing in a window is on by default")
    }

    run("Captured key repeats and key-up pair once while release and reentry clear the old pair") {
        var routing = SystemShortcutRouting()
        try check(routing.route(kind: .keyDown, keyCode: 48, scope: active) == .capture, "Command-Tab down was not captured")
        try check(routing.route(kind: .keyDown, keyCode: 48, scope: active) == .capture && routing.capturedKeys.count == 1,
                  "Repeat created a second held key")
        try check(routing.route(kind: .flags, keyCode: 55, scope: active) == .capture, "Modifier release was not routed")
        try check(routing.route(kind: .keyUp, keyCode: 48, scope: active) == .capture, "Key-up was lost after modifiers changed")
        try check(routing.route(kind: .keyUp, keyCode: 48, scope: active) == .passThrough, "Duplicate up was captured twice")
        _ = routing.route(kind: .keyDown, keyCode: 49, scope: active)
        routing.reset()
        try check(routing.route(kind: .keyUp, keyCode: 49, scope: active) == .passThrough, "Reset retained an earlier key")
    }

    run("Caps Lock and unsupported input pass through the general system shortcut capture") {
        var routing = SystemShortcutRouting()
        for kind in [RemoteInput.Kind.keyDown, .keyUp, .flags] {
            try check(routing.route(kind: kind, keyCode: 57, scope: active) == .passThrough, "Caps Lock was captured by two monitors")
        }
        try check(routing.route(kind: .keyDown, keyCode: 128, scope: active) == .passThrough, "Unsupported key was swallowed")
        try check(routing.route(kind: .flags, keyCode: 0, scope: active) == .passThrough, "Unknown modifier was swallowed")
        try check(routing.route(kind: .scroll, keyCode: 0, scope: active) == .passThrough, "Pointer event entered keyboard capture")
    }

    run("Emergency release, fullscreen exit and frame capture remain local while paste keeps its normal route") {
        let control = UInt64(NSEvent.ModifierFlags.control.rawValue), option = UInt64(NSEvent.ModifierFlags.option.rawValue)
        let command = UInt64(NSEvent.ModifierFlags.command.rawValue), shift = UInt64(NSEvent.ModifierFlags.shift.rawValue)
        try check(SystemShortcutRouting.localAction(keyCode: 53, flags: control | option) == .releaseControl, "Emergency release changed")
        try check(SystemShortcutRouting.localAction(keyCode: 53, flags: control | option | command | shift) == .releaseControl,
                  "Additional modifiers disabled emergency release")
        try check(SystemShortcutRouting.localAction(keyCode: 3, flags: control | command) == .toggleFullScreen, "Fullscreen exit changed")
        try check(SystemShortcutRouting.localAction(keyCode: 3, flags: control | command | shift) == nil, "A different combination exited fullscreen")
        try check(SystemShortcutRouting.localAction(keyCode: 1, flags: control | command) == .captureRemoteFrame, "Remote frame capture shortcut missing")
        try check(SystemShortcutRouting.localAction(keyCode: 1, flags: command) == nil && SystemShortcutRouting.localAction(keyCode: 1, flags: control | command | shift) == nil,
                  "Save or another S combination was kept from the remote Mac")
        try check(SystemShortcutRouting.localAction(keyCode: 49, flags: command) == nil, "Spotlight was treated as a local action")
        try check(SystemShortcutRouting.localAction(keyCode: 9, flags: command) == nil, "Paste bypassed the canvas paste preparation route")
    }

    run("Copied synthetic keyboard events preserve native key, modifier, release and repeat data without posting") {
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: 49, keyDown: true) else { throw CheckFailure("Cannot construct key event") }
        down.flags = .maskCommand
        down.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
        guard let copied = down.copy(), let native = NSEvent(cgEvent: copied) else { throw CheckFailure("Cannot copy native key event") }
        try check(native.type == .keyDown && native.keyCode == 49 && native.modifierFlags.contains(.command) && native.isARepeat,
                  "Copied event changed key or modifiers")
        guard let up = CGEvent(keyboardEventSource: nil, virtualKey: 49, keyDown: false), let nativeUp = NSEvent(cgEvent: up) else {
            throw CheckFailure("Cannot construct key release")
        }
        try check(nativeUp.type == .keyUp && nativeUp.keyCode == 49, "Release changed type or key")
    }

    run("Unified system-shortcut switch, local exceptions, and editable function shortcuts route and persist cleanly") {
        let cmd = KeyboardShortcutCombo.commandMask
        let ctrl = KeyboardShortcutCombo.controlMask
        let opt = KeyboardShortcutCombo.optionMask
        let shift = KeyboardShortcutCombo.shiftMask

        // Master switch off disables capture in both fullscreen and windowed modes.
        var disabled = active
        disabled.capturesInWindow = true
        disabled.capturesSystemShortcuts = false
        var routing = SystemShortcutRouting()
        try check(!disabled.isActive && routing.route(kind: .keyDown, keyCode: 48, flags: cmd, scope: disabled,
                                                      preferences: SystemShortcutPreferences()) == .passThrough,
                  "Master switch off still captured Command-Tab")

        // Combo validation rejects bare letters, bare Escape, modifier-only keys, and out-of-range keyCodes.
        try check(KeyboardShortcutCombo(keyCode: 0, flags: 0) == nil
                  && KeyboardShortcutCombo(keyCode: 53, flags: 0) == nil
                  && KeyboardShortcutCombo(keyCode: 55, flags: cmd) == nil
                  && KeyboardShortcutCombo(keyCode: 128, flags: cmd) == nil,
                  "Invalid shortcut combinations were accepted")
        guard let cmdSpace = KeyboardShortcutCombo(keyCode: 49, flags: cmd),
              let cmdTab = KeyboardShortcutCombo(keyCode: 48, flags: cmd),
              let optCmdB = KeyboardShortcutCombo(keyCode: 11, flags: opt | cmd),
              let f12 = KeyboardShortcutCombo(keyCode: 111, flags: 0) else {
            throw CheckFailure("Valid shortcut combinations failed to construct")
        }
        try check(cmdSpace.keycapTokens == ["⌘", "Space"] && cmdTab.displayString == "⌘⇥"
                  && optCmdB.keycapTokens == ["⌥", "⌘", "B"] && f12.displayString == "F12",
                  "Shortcut keycap formatting was unexpected")

        // Exceptions pass through while non-exception shortcuts still capture; modifiers pass through when exceptions exist.
        var prefs = SystemShortcutPreferences()
        try check(prefs.addLocalException(cmdSpace), "Could not add Command-Space exception")
        var windowedActive = active
        windowedActive.fullScreen = false
        windowedActive.capturesInWindow = true
        try check(routing.route(kind: .flags, keyCode: 55, flags: cmd, scope: windowedActive, preferences: prefs) == .passThrough,
                  "Command flags did not pass through when local exceptions were configured")
        try check(routing.route(kind: .keyDown, keyCode: 49, flags: cmd, scope: windowedActive, preferences: prefs) == .passThrough
                  && routing.route(kind: .keyUp, keyCode: 49, flags: cmd, scope: windowedActive, preferences: prefs) == .passThrough,
                  "Configured exception Command-Space was swallowed instead of passing through")
        try check(routing.route(kind: .keyDown, keyCode: 48, flags: cmd, scope: windowedActive, preferences: prefs) == .capture
                  && routing.route(kind: .keyUp, keyCode: 48, flags: cmd, scope: windowedActive, preferences: prefs) == .capture,
                  "Non-exception Command-Tab was not captured")

        // Editable function shortcuts resolve conflicts cleanly and round-trip via Codable including cleared bindings.
        prefs.setFunctionShortcut(optCmdB, for: .previousDisplay)
        prefs.setFunctionShortcut(nil, for: .captureRemoteFrame)
        try check(prefs.localAction(keyCode: 11, flags: opt | cmd) == .previousDisplay
                  && prefs.localAction(keyCode: 1, flags: ctrl | cmd) == nil,
                  "Custom or cleared function shortcut did not take effect")
        // Reassigning cmdSpace to a function shortcut removes it from localExceptions to prevent conflicts.
        prefs.setFunctionShortcut(cmdSpace, for: .nextDisplay)
        try check(!prefs.isLocalException(keyCode: 49, flags: cmd)
                  && prefs.localAction(keyCode: 49, flags: cmd) == .nextDisplay,
                  "Function shortcut assignment did not clear conflicting exception")
        // Adding a conflicting exception removes the function shortcut.
        try check(prefs.addLocalException(optCmdB) && prefs.combo(for: .previousDisplay) == nil,
                  "Adding exception did not clear conflicting function shortcut")

        let encoded = try JSONEncoder().encode(prefs)
        let decoded = try JSONDecoder().decode(SystemShortcutPreferences.self, from: encoded)
        try check(decoded == prefs && decoded.combo(for: .captureRemoteFrame) == nil,
                  "SystemShortcutPreferences did not round-trip cleanly via JSON")
        try check(KeyboardShortcutCombo(keyCode: 21, flags: cmd | shift)?.displayString == "⇧⌘4",
                  "Shift-Command-4 formatting changed")
        prefs.resetToDefault()
        try check(prefs.isDefault && prefs.localExceptions.isEmpty
                  && prefs.localAction(keyCode: 53, flags: ctrl | opt) == .releaseControl,
                  "resetToDefault did not restore default shortcuts")
    }
}
