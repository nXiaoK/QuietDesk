import Foundation

public struct SystemShortcutScope: Equatable, Sendable {
    public var sessionActive: Bool
    public var canControl: Bool
    public var fullScreen: Bool
    public var keyWindow: Bool
    public var canvasFocused: Bool
    /// The viewer chose to send system shortcuts from a window as well, not only from full screen.
    public var capturesInWindow: Bool
    /// Unified master switch ("发送系统快捷键到被控端"). Defaults to true for legacy callers.
    public var capturesSystemShortcuts: Bool

    public init(sessionActive: Bool = false, canControl: Bool = false, fullScreen: Bool = false,
                keyWindow: Bool = false, canvasFocused: Bool = false, capturesInWindow: Bool = false,
                capturesSystemShortcuts: Bool = true) {
        self.sessionActive = sessionActive
        self.canControl = canControl
        self.fullScreen = fullScreen
        self.keyWindow = keyWindow
        self.canvasFocused = canvasFocused
        self.capturesInWindow = capturesInWindow
        self.capturesSystemShortcuts = capturesSystemShortcuts
    }

    public var isActive: Bool {
        sessionActive && canControl && capturesSystemShortcuts && (fullScreen || capturesInWindow) && keyWindow && canvasFocused
    }
}

/// A normalized macOS keyboard shortcut (keyCode + canonical Shift/Control/Option/Command flags).
public struct KeyboardShortcutCombo: Codable, Equatable, Hashable, Sendable {
    public static let shiftMask: UInt64 = 1 << 17
    public static let controlMask: UInt64 = 1 << 18
    public static let optionMask: UInt64 = 1 << 19
    public static let commandMask: UInt64 = 1 << 20
    public static let relevantModifierMask: UInt64 = shiftMask | controlMask | optionMask | commandMask

    public static let modifierKeyCodes: Set<UInt16> = [54, 55, 56, 57, 58, 59, 60, 61, 62, 63]
    public static let functionKeyCodes: Set<UInt16> = [
        122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90
    ]

    public let keyCode: UInt16
    public let modifiers: UInt64

    public init?(keyCode: UInt16, flags: UInt64) {
        guard keyCode <= 127, !Self.modifierKeyCodes.contains(keyCode) else { return nil }
        let normalized = flags & Self.relevantModifierMask
        guard normalized != 0 || Self.functionKeyCodes.contains(keyCode) else { return nil }
        self.keyCode = keyCode
        self.modifiers = normalized
    }

    public func matches(keyCode: UInt16, flags: UInt64, allowAdditionalModifiers: Bool = false) -> Bool {
        guard self.keyCode == keyCode else { return false }
        let actual = flags & Self.relevantModifierMask
        return allowAdditionalModifiers ? (actual & modifiers) == modifiers : actual == modifiers
    }

    public var keycapTokens: [String] {
        var tokens: [String] = []
        if modifiers & Self.controlMask != 0 { tokens.append("⌃") }
        if modifiers & Self.optionMask != 0 { tokens.append("⌥") }
        if modifiers & Self.shiftMask != 0 { tokens.append("⇧") }
        if modifiers & Self.commandMask != 0 { tokens.append("⌘") }
        tokens.append(Self.keyLabel(for: keyCode))
        return tokens
    }

    public var displayString: String {
        keycapTokens.joined()
    }

    public static func keyLabel(for keyCode: UInt16) -> String {
        switch keyCode {
        case 0: return "A"
        case 1: return "S"
        case 2: return "D"
        case 3: return "F"
        case 4: return "H"
        case 5: return "G"
        case 6: return "Z"
        case 7: return "X"
        case 8: return "C"
        case 9: return "V"
        case 11: return "B"
        case 12: return "Q"
        case 13: return "W"
        case 14: return "E"
        case 15: return "R"
        case 16: return "Y"
        case 17: return "T"
        case 18: return "1"
        case 19: return "2"
        case 20: return "3"
        case 21: return "4"
        case 22: return "6"
        case 23: return "5"
        case 24: return "="
        case 25: return "9"
        case 26: return "7"
        case 27: return "-"
        case 28: return "8"
        case 29: return "0"
        case 30: return "]"
        case 31: return "O"
        case 32: return "U"
        case 33: return "["
        case 34: return "I"
        case 35: return "P"
        case 36, 76: return "↩"
        case 37: return "L"
        case 38: return "J"
        case 39: return "'"
        case 40: return "K"
        case 41: return ";"
        case 42: return "\\"
        case 43: return ","
        case 44: return "/"
        case 45: return "N"
        case 46: return "M"
        case 47: return "."
        case 48: return "⇥"
        case 49: return "Space"
        case 50: return "`"
        case 51: return "⌫"
        case 53: return "⎋"
        case 64: return "F17"
        case 79: return "F18"
        case 80: return "F19"
        case 90: return "F20"
        case 96: return "F5"
        case 97: return "F6"
        case 98: return "F7"
        case 99: return "F3"
        case 100: return "F8"
        case 101: return "F9"
        case 103: return "F11"
        case 105: return "F13"
        case 106: return "F16"
        case 107: return "F14"
        case 109: return "F10"
        case 111: return "F12"
        case 113: return "F15"
        case 115: return "↖"
        case 116: return "⇞"
        case 117: return "⌦"
        case 118: return "F4"
        case 119: return "↘"
        case 120: return "F2"
        case 121: return "⇟"
        case 122: return "F1"
        case 123: return "←"
        case 124: return "→"
        case 125: return "↓"
        case 126: return "↑"
        default: return "Key\(keyCode)"
        }
    }
}

public enum LocalControlShortcut: String, CaseIterable, Codable, Equatable, Hashable, Identifiable, Sendable {
    case releaseControl
    case toggleFullScreen
    case captureRemoteFrame
    case previousDisplay
    case nextDisplay
    case toggleRemoteAudio
    case hideApplication
    case openFileTransfer
    case togglePrivacyCurtain

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .releaseControl: return "释放键鼠控制 / 解锁鼠标"
        case .toggleFullScreen: return "进入 / 退出全屏"
        case .captureRemoteFrame: return "保存远端截图"
        case .previousDisplay: return "切换上一个屏幕"
        case .nextDisplay: return "切换下一个屏幕"
        case .toggleRemoteAudio: return "静音 / 开启远端声音"
        case .hideApplication: return "老板键（隐藏所有窗口）"
        case .openFileTransfer: return "打开文件传输"
        case .togglePrivacyCurtain: return "开启 / 关闭隐私屏保"
        }
    }

    public var defaultCombo: KeyboardShortcutCombo? {
        switch self {
        case .releaseControl:
            return KeyboardShortcutCombo(keyCode: 53, flags: KeyboardShortcutCombo.controlMask | KeyboardShortcutCombo.optionMask)
        case .toggleFullScreen:
            return KeyboardShortcutCombo(keyCode: 3, flags: KeyboardShortcutCombo.controlMask | KeyboardShortcutCombo.commandMask)
        case .captureRemoteFrame:
            return KeyboardShortcutCombo(keyCode: 1, flags: KeyboardShortcutCombo.controlMask | KeyboardShortcutCombo.commandMask)
        case .previousDisplay, .nextDisplay, .toggleRemoteAudio, .hideApplication, .openFileTransfer, .togglePrivacyCurtain:
            return nil
        }
    }
}

/// Persisted configuration for local exception shortcuts (kept on the controller Mac) and editable
/// QuietDesk local function shortcuts.
public struct SystemShortcutPreferences: Codable, Equatable, Sendable {
    public static let maximumExceptions = 32

    public static let defaultFunctionShortcuts: [LocalControlShortcut: KeyboardShortcutCombo] = {
        var map: [LocalControlShortcut: KeyboardShortcutCombo] = [:]
        for action in LocalControlShortcut.allCases {
            if let combo = action.defaultCombo { map[action] = combo }
        }
        return map
    }()

    public static let suggestedExceptions: [(title: String, combo: KeyboardShortcutCombo)] = [
        ("切换本机应用", KeyboardShortcutCombo(keyCode: 48, flags: KeyboardShortcutCombo.commandMask)!),
        ("聚焦搜索", KeyboardShortcutCombo(keyCode: 49, flags: KeyboardShortcutCombo.commandMask)!),
        ("本机调度中心", KeyboardShortcutCombo(keyCode: 126, flags: KeyboardShortcutCombo.controlMask)!),
        ("本机截屏", KeyboardShortcutCombo(keyCode: 21, flags: KeyboardShortcutCombo.commandMask | KeyboardShortcutCombo.shiftMask)!)
    ]

    public private(set) var localExceptions: [KeyboardShortcutCombo]
    public private(set) var functionShortcuts: [LocalControlShortcut: KeyboardShortcutCombo]

    private enum CodingKeys: String, CodingKey {
        case localExceptions
        case functionShortcuts
    }

    public init(localExceptions: [KeyboardShortcutCombo] = [],
                functionShortcuts: [LocalControlShortcut: KeyboardShortcutCombo] = Self.defaultFunctionShortcuts) {
        self.localExceptions = Self.normalizedExceptions(localExceptions)
        self.functionShortcuts = Self.normalizedFunctions(functionShortcuts, excluding: Set(self.localExceptions))
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawExceptions = try container.decodeIfPresent([KeyboardShortcutCombo].self, forKey: .localExceptions) ?? []
        let normalizedExceptions = Self.normalizedExceptions(rawExceptions)
        if let rawFunctions = try container.decodeIfPresent([String: KeyboardShortcutCombo].self, forKey: .functionShortcuts) {
            var decoded: [LocalControlShortcut: KeyboardShortcutCombo] = [:]
            for (key, value) in rawFunctions {
                if let action = LocalControlShortcut(rawValue: key) {
                    decoded[action] = value
                }
            }
            self.localExceptions = normalizedExceptions
            self.functionShortcuts = Self.normalizedFunctions(decoded, excluding: Set(normalizedExceptions))
        } else {
            self.localExceptions = normalizedExceptions
            self.functionShortcuts = Self.normalizedFunctions(Self.defaultFunctionShortcuts, excluding: Set(normalizedExceptions))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(localExceptions, forKey: .localExceptions)
        var rawFunctions: [String: KeyboardShortcutCombo] = [:]
        for (action, combo) in functionShortcuts {
            rawFunctions[action.rawValue] = combo
        }
        try container.encode(rawFunctions, forKey: .functionShortcuts)
    }

    public var isDefault: Bool {
        localExceptions.isEmpty && functionShortcuts == Self.defaultFunctionShortcuts
    }

    public func combo(for action: LocalControlShortcut) -> KeyboardShortcutCombo? {
        functionShortcuts[action]
    }

    public func isLocalException(keyCode: UInt16, flags: UInt64) -> Bool {
        localExceptions.contains { $0.matches(keyCode: keyCode, flags: flags) }
    }

    public func localAction(keyCode: UInt16, flags: UInt64) -> LocalControlShortcut? {
        for action in LocalControlShortcut.allCases {
            guard let combo = functionShortcuts[action] else { continue }
            // Default emergency release (⌃⌥Esc) continues to match even if extra modifiers are held.
            let allowExtra = action == .releaseControl && combo == LocalControlShortcut.releaseControl.defaultCombo
            if combo.matches(keyCode: keyCode, flags: flags, allowAdditionalModifiers: allowExtra) {
                return action
            }
        }
        return nil
    }

    @discardableResult
    public mutating func addLocalException(_ combo: KeyboardShortcutCombo) -> Bool {
        if localExceptions.contains(combo) { return true }
        guard localExceptions.count < Self.maximumExceptions else { return false }
        // Remove any conflicting function binding so the shortcut has a single unambiguous owner.
        for action in LocalControlShortcut.allCases where functionShortcuts[action] == combo {
            functionShortcuts.removeValue(forKey: action)
        }
        localExceptions.append(combo)
        return true
    }

    public mutating func removeLocalException(_ combo: KeyboardShortcutCombo) {
        localExceptions.removeAll { $0 == combo }
    }

    public mutating func setFunctionShortcut(_ combo: KeyboardShortcutCombo?, for action: LocalControlShortcut) {
        if let combo {
            localExceptions.removeAll { $0 == combo }
            for other in LocalControlShortcut.allCases where other != action && functionShortcuts[other] == combo {
                functionShortcuts.removeValue(forKey: other)
            }
            functionShortcuts[action] = combo
        } else {
            functionShortcuts.removeValue(forKey: action)
        }
    }

    public mutating func resetToDefault() {
        localExceptions = []
        functionShortcuts = Self.defaultFunctionShortcuts
    }

    private static func normalizedExceptions(_ list: [KeyboardShortcutCombo]) -> [KeyboardShortcutCombo] {
        var seen = Set<KeyboardShortcutCombo>()
        var result: [KeyboardShortcutCombo] = []
        for combo in list where KeyboardShortcutCombo(keyCode: combo.keyCode, flags: combo.modifiers) == combo {
            if seen.insert(combo).inserted {
                result.append(combo)
                if result.count == maximumExceptions { break }
            }
        }
        return result
    }

    private static func normalizedFunctions(
        _ map: [LocalControlShortcut: KeyboardShortcutCombo],
        excluding exceptions: Set<KeyboardShortcutCombo>
    ) -> [LocalControlShortcut: KeyboardShortcutCombo] {
        var used = exceptions
        var result: [LocalControlShortcut: KeyboardShortcutCombo] = [:]
        for action in LocalControlShortcut.allCases {
            guard let combo = map[action],
                  KeyboardShortcutCombo(keyCode: combo.keyCode, flags: combo.modifiers) == combo,
                  used.insert(combo).inserted else { continue }
            result[action] = combo
        }
        return result
    }
}

public struct SystemShortcutRouting: Sendable {
    public enum Decision: Equatable, Sendable { case passThrough, capture }
    public private(set) var capturedKeys = Set<UInt16>()
    public init() {}

    public mutating func route(kind: RemoteInput.Kind, keyCode: UInt16, scope: SystemShortcutScope) -> Decision {
        route(kind: kind, keyCode: keyCode, flags: 0, scope: scope, preferences: SystemShortcutPreferences())
    }

    public mutating func route(
        kind: RemoteInput.Kind,
        keyCode: UInt16,
        flags: UInt64,
        scope: SystemShortcutScope,
        preferences: SystemShortcutPreferences
    ) -> Decision {
        guard scope.isActive else { reset(); return .passThrough }
        guard keyCode <= 127, keyCode != 57 else { return .passThrough }
        switch kind {
        case .keyDown:
            if preferences.isLocalException(keyCode: keyCode, flags: flags) {
                capturedKeys.remove(keyCode)
                return .passThrough
            }
            capturedKeys.insert(keyCode)
            return .capture
        case .keyUp:
            return capturedKeys.remove(keyCode) != nil ? .capture : .passThrough
        case .flags:
            // When local exception shortcuts are configured, let Shift/Control/Option/Command flagsChanged pass
            // through to macOS so local OS shortcuts (such as Command+Tab or Command+Space) see live modifier state;
            // AppKit still delivers those flagsChanged events once to the focused RemoteCanvas.
            if !preferences.localExceptions.isEmpty, [54, 55, 56, 58, 59, 60, 61, 62].contains(keyCode) {
                return .passThrough
            }
            return [54, 55, 56, 58, 59, 60, 61, 62, 63].contains(keyCode) ? .capture : .passThrough
        default:
            return .passThrough
        }
    }

    public mutating func reset() { capturedKeys.removeAll() }

    public static func localAction(keyCode: UInt16, flags: UInt64) -> LocalControlShortcut? {
        SystemShortcutPreferences().localAction(keyCode: keyCode, flags: flags)
    }
}
