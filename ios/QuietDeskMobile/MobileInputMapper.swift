import Foundation
import GameController
#if os(iOS)
import QuietDeskCore
import UIKit
#endif

public enum MobileTouchMode: String, CaseIterable, Equatable, Sendable {
    /// Finger motion moves the pointer from its current position, including in letterboxed areas.
    case trackpad
    /// Finger positions map to the corresponding point inside the remote display.
    case directTouch

    public var label: String {
        switch self {
        case .trackpad: return "鼠标指针"
        case .directTouch: return "屏幕触控"
        }
    }
}

struct MobileWheelPosition: Equatable {
    let offset: CGSize
    let delta: CGSize

    init(_ drag: CGSize = .zero) {
        let horizontal = abs(drag.width) > abs(drag.height)
        let value = horizontal ? drag.width : drag.height
        let travel = abs(value) > 5 ? min(38, max(-38, value)) : 0
        offset = horizontal ? CGSize(width: travel, height: 0) : CGSize(width: 0, height: travel)
        // Protocol axes are positive to the left and up, matching the host's native wheel.
        let units = travel == 0 ? 0 : max(1, (abs(travel) / 8).rounded()) * (travel > 0 ? -12 : 12)
        delta = horizontal ? CGSize(width: units, height: 0) : CGSize(width: 0, height: units)
    }
}

struct MobileMouseGeometry {
    static let shell = CGSize(width: 110, height: 122)
    static let gap: CGFloat = 14
    static let verticalGap: CGFloat = 8
    private static let closeInset: CGFloat = 36

    // In stage points, independent of the remote resolution and zoom. Reserve space
    // for the whole mouse and the close button to the right of the hot spot.
    static func tipBounds(in size: CGSize) -> CGRect {
        CGRect(x: 0, y: 0, width: max(0, size.width - shell.width - gap - closeInset),
               height: max(0, size.height - shell.height - verticalGap - 8))
    }

    static func bounded(_ point: CGPoint, in size: CGSize) -> CGPoint {
        CGPoint(x: min(max(0, size.width - 1), max(0, point.x)),
                y: min(max(0, size.height - 1), max(0, point.y)))
    }

    static func corner(for tip: CGPoint, in size: CGSize) -> CGPoint {
        let bounds = tipBounds(in: size)
        return CGPoint(x: min(bounds.maxX, max(0, tip.x)) + gap,
                       y: min(bounds.maxY, max(0, tip.y)) + verticalGap)
    }

    static func closeCenter(for corner: CGPoint, in size: CGSize) -> CGPoint {
        CGPoint(x: min(size.width - 22, corner.x + shell.width + 14),
                y: max(22, corner.y + 12))
    }

    /// Keep the current pan until the hot spot reaches a working edge. At that
    /// point move the video underneath it. Letterbox space is used first.
    static func pan(_ proposed: CGPoint, in stage: CGSize, video: CGSize,
                    revealing point: CGPoint?) -> CGPoint {
        let area = point == nil ? CGRect(origin: .zero, size: stage) : tipBounds(in: stage)
        func axis(_ value: CGFloat, _ size: CGFloat, _ length: CGFloat,
                  _ limit: CGFloat, _ normalized: CGFloat?) -> CGFloat {
            let start = (size - length) * 0.5
            let lower = min(0, limit - start - length)
            let upper = max(0, -start)
            let pan = min(upper, max(lower, value))
            guard let normalized else { return pan }
            let location = start + normalized * length
            return min(limit - location, max(-location, pan))
        }
        return CGPoint(x: axis(proposed.x, stage.width, video.width, area.width, point?.x),
                       y: axis(proposed.y, stage.height, video.height, area.height, point?.y))
    }
}

/// Drag deltas are incremental so that reversing at a remote edge takes effect
/// immediately, even if the finger has travelled well past that edge.
struct MobileMouseDrag {
    private var previous = CGSize.zero
    private var pressure = CGSize.zero

    mutating func advance(to translation: CGSize, tip: CGPoint, in size: CGSize) -> CGSize {
        let delta = CGSize(width: translation.width - previous.width, height: translation.height - previous.height)
        previous = translation
        let limits = MobileMouseGeometry.tipBounds(in: size)
        func push(_ old: CGFloat, _ step: CGFloat, _ position: CGFloat, _ limit: CGFloat) -> CGFloat {
            if step == 0 { return old }
            if position + step > limit { return max(0, old) + position + step - limit }
            if position + step < 0 { return min(0, old) + position + step }
            return 0
        }
        pressure.width = push(pressure.width, delta.width, tip.x, limits.maxX)
        pressure.height = push(pressure.height, delta.height, tip.y, limits.maxY)
        return delta
    }

    // A hold at the edge must not move on its own until the user pushes past it.
    var edgeVelocity: CGSize {
        func speed(_ push: CGFloat) -> CGFloat {
            // Very little finger travel remains at the bottom of a phone.
            guard abs(push) > 5 else { return 0 }
            let magnitude = min(540, 200 + (abs(push) - 5) * 20)
            return push < 0 ? -magnitude : magnitude
        }
        return CGSize(width: speed(pressure.width), height: speed(pressure.height))
    }
}

struct MobileStageInputGate {
    static let bottomGestureMargin: CGFloat = 12

    // A full-height phone canvas can extend under the home indicator. Keep
    // gestures inside the safe area without subtracting the bottom margin twice.
    static func acceptsTouch(_ point: CGPoint, in bounds: CGRect, safeFrame: CGRect) -> Bool {
        safeFrame.insetBy(dx: 7, dy: 0).contains(point) && point.y >= safeFrame.minY + 7 &&
            point.y <= bounds.maxY - bottomGestureMargin
    }

    let focused: Bool
    let blocked: Bool
    let controllable: Bool
    let mouseMode: Bool
    let editing: Bool
    let gameKeysActive: Bool

    var surfaceAvailable: Bool { focused && !blocked }
    var gesturesEnabled: Bool { surfaceAvailable && mouseMode }
    var forwardsKeyboard: Bool { surfaceAvailable && controllable && !editing && !gameKeysActive }
    var forwardsMouse: Bool { gesturesEnabled && controllable && !editing }
}

struct MobileHardwareMouseState {
    var hovering = false
    var lockRequested = false
    private(set) var pressedButtons: Set<Int> = []

    func acceptsInput(_ gate: MobileStageInputGate, locked: Bool) -> Bool {
        gate.forwardsMouse && (locked ? lockRequested : hovering)
    }

    mutating func button(_ button: Int, pressed: Bool) -> Bool {
        if pressed { return pressedButtons.insert(button).inserted }
        return pressedButtons.remove(button) != nil
    }

    mutating func reset() {
        self = Self()
    }
}

struct MobileTouchPointerGate {
    private(set) var allowsSingleFinger = true
    private(set) var allowsTwoFingerTap = true
    private var buttonIsDown = false

    mutating func beginSequence() {
        allowsSingleFinger = true
        allowsTwoFingerTap = true
    }

    mutating func rejectTwoFingerTap() {
        allowsTwoFingerTap = false
    }

    mutating func beginButton() -> Bool {
        guard allowsSingleFinger, !buttonIsDown else { return false }
        buttonIsDown = true
        return true
    }

    mutating func takeOver() -> Bool {
        allowsSingleFinger = false
        return endButton()
    }

    mutating func endButton() -> Bool {
        let release = buttonIsDown
        buttonIsDown = false
        return release
    }
}

struct MobileTouchTapHistory {
    private var last: (position: CGPoint, time: TimeInterval, button: Int, count: Int)?

    mutating func reset() { last = nil }

    mutating func register(at location: CGPoint, time: TimeInterval, button: Int = 0) -> Int {
        var count = 1
        if let last, last.button == button, (0...0.28).contains(time - last.time),
           hypot(location.x - last.position.x, location.y - last.position.y) <= 12 {
            count = min(3, last.count + 1)
        }
        last = (location, time, button, count)
        return count
    }
}

public enum StickyModifierState: Equatable, Sendable {
    case off
    case oneShot
    case locked

    public var isActive: Bool { self != .off }

    public mutating func cycle() {
        switch self {
        case .off: self = .oneShot
        case .oneShot: self = .locked
        case .locked: self = .off
        }
    }
}

public struct MobileStickyModifiers: Equatable, Sendable {
    public var command: StickyModifierState = .off
    public var control: StickyModifierState = .off
    public var option: StickyModifierState = .off
    public var shift: StickyModifierState = .off

    public init() {}

    public var hasAnyActive: Bool {
        command.isActive || control.isActive || option.isActive || shift.isActive
    }

    public var hasNonShiftActive: Bool {
        command.isActive || control.isActive || option.isActive
    }

    public var macFlags: UInt64 {
        var flags: UInt64 = 0
        if control.isActive { flags |= (1 << 18) | 0x01 }
        if shift.isActive { flags |= (1 << 17) | 0x02 }
        if command.isActive { flags |= (1 << 20) | 0x08 }
        if option.isActive { flags |= (1 << 19) | 0x20 }
        return flags
    }

    public mutating func consumeOneShot() {
        if command == .oneShot { command = .off }
        if control == .oneShot { control = .off }
        if option == .oneShot { option = .off }
        if shift == .oneShot { shift = .off }
    }

    public mutating func clearAll() {
        command = .off
        control = .off
        option = .off
        shift = .off
    }
}

public enum MobileKeyMap {
    public static let flagShift: UInt64 = (1 << 17) | 0x02
    public static let flagControl: UInt64 = (1 << 18) | 0x01
    public static let flagOption: UInt64 = (1 << 19) | 0x20
    public static let flagCommand: UInt64 = (1 << 20) | 0x08
    public static let flagNumericPad: UInt64 = 1 << 21
    public static let flagFunction: UInt64 = 1 << 23

    public struct QuickKey: Identifiable, Sendable {
        public let id: String
        public let title: String
        public let keyCode: UInt16
        public let extraFlags: UInt64

        public init(_ id: String, _ title: String, keyCode: UInt16, extraFlags: UInt64 = 0) {
            self.id = id
            self.title = title
            self.keyCode = keyCode
            self.extraFlags = extraFlags
        }
    }

    public static let primaryQuickKeys: [QuickKey] = [
        QuickKey("esc", "Esc", keyCode: 0x35),
        QuickKey("tab", "Tab", keyCode: 0x30),
        QuickKey("left", "←", keyCode: 0x7B),
        QuickKey("down", "↓", keyCode: 0x7D),
        QuickKey("up", "↑", keyCode: 0x7E),
        QuickKey("right", "→", keyCode: 0x7C),
        QuickKey("bs", "⌫", keyCode: 0x33),
        QuickKey("ret", "⏎", keyCode: 0x24),
        QuickKey("space", "Space", keyCode: 0x31),
        QuickKey("home", "Home", keyCode: 0x73),
        QuickKey("end", "End", keyCode: 0x77),
        QuickKey("pgup", "PgUp", keyCode: 0x74),
        QuickKey("pgdn", "PgDn", keyCode: 0x79),
        QuickKey("f1", "F1", keyCode: 0x7A),
        QuickKey("f2", "F2", keyCode: 0x78),
        QuickKey("f3", "F3", keyCode: 0x63),
        QuickKey("f4", "F4", keyCode: 0x76),
        QuickKey("f5", "F5", keyCode: 0x60),
        QuickKey("f6", "F6", keyCode: 0x61),
        QuickKey("f7", "F7", keyCode: 0x62),
        QuickKey("f8", "F8", keyCode: 0x64),
        QuickKey("f9", "F9", keyCode: 0x65),
        QuickKey("f10", "F10", keyCode: 0x6D),
        QuickKey("f11", "F11", keyCode: 0x67),
        QuickKey("f12", "F12", keyCode: 0x6F)
    ]

    // Preserve the accessory strip order while keeping both full keyboard pages four rows tall.
    static let functionRows: [[QuickKey]] = {
        var keys = Dictionary(uniqueKeysWithValues: primaryQuickKeys.map { ($0.id, $0) })
        keys["del"] = QuickKey("del", "Del", keyCode: 0x75)
        keys["grave"] = QuickKey("grave", "~ `", keyCode: 0x32)
        let rows = [
            ["f1", "f2", "f3", "f4", "grave", "esc", "tab", "bs", "ret"],
            ["f5", "f6", "f7", "f8", "home", "end", "pgup", "pgdn", "del"],
            ["f9", "f10", "f11", "f12", "space", "left", "up", "down", "right"]
        ]
        return rows.map { row in row.compactMap { keys[$0] } }
    }()

    public static func intrinsicFlags(for keyCode: UInt16) -> UInt64 {
        switch keyCode {
        case 123...126:
            return flagNumericPad | flagFunction
        case 65, 67, 69, 71, 75, 76, 78, 81...89, 91, 92:
            return flagNumericPad
        case 96...101, 103, 105...107, 109, 111, 113...122, 64, 79, 80, 90:
            return flagFunction
        default:
            return 0
        }
    }

    public static func modifierBits(for keyCode: UInt16) -> UInt64? {
        switch keyCode {
        case 59: return (1 << 18) | 0x01 // Left Control
        case 62: return (1 << 18) | 0x2000 // Right Control
        case 56: return (1 << 17) | 0x02 // Left Shift
        case 60: return (1 << 17) | 0x04 // Right Shift
        case 55: return (1 << 20) | 0x08 // Left Command
        case 54: return (1 << 20) | 0x10 // Right Command
        case 58: return (1 << 19) | 0x20 // Left Option
        case 61: return (1 << 19) | 0x40 // Right Option
        default: return nil
        }
    }

    /// Accelerates finger movement in Virtual Trackpad mode (points -> remote normalized delta).
    public static func trackpadDelta(
        dxPoints: Double,
        dyPoints: Double,
        dtSeconds: Double,
        remoteWidth: Int,
        remoteHeight: Int
    ) -> (normDX: Double, normDY: Double, pixelDX: Double, pixelDY: Double) {
        let safeDT = max(0.004, min(0.1, dtSeconds))
        let speedPtsPerSec = hypot(dxPoints, dyPoints) / safeDT
        let gain = min(3.2, 1.05 + speedPtsPerSec / 650.0)
        let pxX = dxPoints * gain * 1.45
        let pxY = dyPoints * gain * 1.45
        let w = Double(max(320, remoteWidth))
        let h = Double(max(240, remoteHeight))
        return (pxX / w, pxY / h, pxX, pxY)
    }

    public static func asciiKey(for character: Character) -> (keyCode: UInt16, shift: Bool)? {
        switch character {
        case "a": return (0x00, false); case "A": return (0x00, true)
        case "b": return (0x0B, false); case "B": return (0x0B, true)
        case "c": return (0x08, false); case "C": return (0x08, true)
        case "d": return (0x02, false); case "D": return (0x02, true)
        case "e": return (0x0E, false); case "E": return (0x0E, true)
        case "f": return (0x03, false); case "F": return (0x03, true)
        case "g": return (0x05, false); case "G": return (0x05, true)
        case "h": return (0x04, false); case "H": return (0x04, true)
        case "i": return (0x22, false); case "I": return (0x22, true)
        case "j": return (0x26, false); case "J": return (0x26, true)
        case "k": return (0x28, false); case "K": return (0x28, true)
        case "l": return (0x25, false); case "L": return (0x25, true)
        case "m": return (0x2E, false); case "M": return (0x2E, true)
        case "n": return (0x2D, false); case "N": return (0x2D, true)
        case "o": return (0x1F, false); case "O": return (0x1F, true)
        case "p": return (0x23, false); case "P": return (0x23, true)
        case "q": return (0x0C, false); case "Q": return (0x0C, true)
        case "r": return (0x0F, false); case "R": return (0x0F, true)
        case "s": return (0x01, false); case "S": return (0x01, true)
        case "t": return (0x11, false); case "T": return (0x11, true)
        case "u": return (0x20, false); case "U": return (0x20, true)
        case "v": return (0x09, false); case "V": return (0x09, true)
        case "w": return (0x0D, false); case "W": return (0x0D, true)
        case "x": return (0x07, false); case "X": return (0x07, true)
        case "y": return (0x10, false); case "Y": return (0x10, true)
        case "z": return (0x06, false); case "Z": return (0x06, true)
        case "1": return (0x12, false); case "!": return (0x12, true)
        case "2": return (0x13, false); case "@": return (0x13, true)
        case "3": return (0x14, false); case "#": return (0x14, true)
        case "4": return (0x15, false); case "$": return (0x15, true)
        case "5": return (0x17, false); case "%": return (0x17, true)
        case "6": return (0x16, false); case "^": return (0x16, true)
        case "7": return (0x1A, false); case "&": return (0x1A, true)
        case "8": return (0x1C, false); case "*": return (0x1C, true)
        case "9": return (0x19, false); case "(": return (0x19, true)
        case "0": return (0x1D, false); case ")": return (0x1D, true)
        case "-": return (0x1B, false); case "_": return (0x1B, true)
        case "=": return (0x18, false); case "+": return (0x18, true)
        case "[": return (0x21, false); case "{": return (0x21, true)
        case "]": return (0x1E, false); case "}": return (0x1E, true)
        case "\\": return (0x2A, false); case "|": return (0x2A, true)
        case ";": return (0x29, false); case ":": return (0x29, true)
        case "'": return (0x27, false); case "\"": return (0x27, true)
        case ",": return (0x2B, false); case "<": return (0x2B, true)
        case ".": return (0x2F, false); case ">": return (0x2F, true)
        case "/": return (0x2C, false); case "?": return (0x2C, true)
        case "`": return (0x32, false); case "~": return (0x32, true)
        case " ": return (0x31, false)
        case "\t": return (0x30, false)
        case "\n", "\r": return (0x24, false)
        default: return nil
        }
    }

    /// Maps `GameController` physical HID `GCKeyCode` (iPadOS Magic Keyboard / Bluetooth keyboards) to macOS virtual key code.
    public static func macKeyCode(for gcCode: GCKeyCode) -> UInt16? {
        switch gcCode {
        case .keyA: return 0x00
        case .keyS: return 0x01
        case .keyD: return 0x02
        case .keyF: return 0x03
        case .keyH: return 0x04
        case .keyG: return 0x05
        case .keyZ: return 0x06
        case .keyX: return 0x07
        case .keyC: return 0x08
        case .keyV: return 0x09
        case .keyB: return 0x0B
        case .keyQ: return 0x0C
        case .keyW: return 0x0D
        case .keyE: return 0x0E
        case .keyR: return 0x0F
        case .keyY: return 0x10
        case .keyT: return 0x11
        case .one: return 0x12
        case .two: return 0x13
        case .three: return 0x14
        case .four: return 0x15
        case .six: return 0x16
        case .five: return 0x17
        case .equalSign: return 0x18
        case .nine: return 0x19
        case .seven: return 0x1A
        case .hyphen: return 0x1B
        case .eight: return 0x1C
        case .zero: return 0x1D
        case .closeBracket: return 0x1E
        case .keyO: return 0x1F
        case .keyU: return 0x20
        case .openBracket: return 0x21
        case .keyI: return 0x22
        case .keyP: return 0x23
        case .returnOrEnter: return 0x24
        case .keyL: return 0x25
        case .keyJ: return 0x26
        case .quote: return 0x27
        case .keyK: return 0x28
        case .semicolon: return 0x29
        case .backslash: return 0x2A
        case .comma: return 0x2B
        case .slash: return 0x2C
        case .keyN: return 0x2D
        case .keyM: return 0x2E
        case .period: return 0x2F
        case .tab: return 0x30
        case .spacebar: return 0x31
        case .graveAccentAndTilde: return 0x32
        case .deleteOrBackspace: return 0x33
        case .escape: return 0x35
        case .deleteForward: return 0x75
        case .leftArrow: return 0x7B
        case .rightArrow: return 0x7C
        case .downArrow: return 0x7D
        case .upArrow: return 0x7E
        case .home: return 0x73
        case .end: return 0x77
        case .pageUp: return 0x74
        case .pageDown: return 0x79
        case .F1: return 0x7A
        case .F2: return 0x78
        case .F3: return 0x63
        case .F4: return 0x76
        case .F5: return 0x60
        case .F6: return 0x61
        case .F7: return 0x62
        case .F8: return 0x64
        case .F9: return 0x65
        case .F10: return 0x6D
        case .F11: return 0x67
        case .F12: return 0x6F
        case .leftControl: return 59
        case .rightControl: return 62
        case .leftShift: return 56
        case .rightShift: return 60
        case .leftGUI: return 55
        case .rightGUI: return 54
        case .leftAlt: return 58
        case .rightAlt: return 61
        case .capsLock: return 57
        default: return nil
        }
    }
}

#if os(iOS)
extension CollaborationPoint {
    static func mobileContact(id: UInt8, normalized: (Double, Double), pencil: UITouch?,
                              in view: UIView) -> Self {
        let x = UInt16((normalized.0 * 10_000).rounded())
        let y = UInt16((normalized.1 * 10_000).rounded())
        guard let pencil else { return .init(id: id, x: x, y: y) }
        let pressure = pencil.maximumPossibleForce > 0 ? pencil.force / pencil.maximumPossibleForce : 0
        let azimuth = pencil.azimuthAngle(in: view)
        // UIKit azimuth points toward the cap in the view's right/down coordinate system.
        let altitude = pencil.altitudeAngle
        let tiltX = atan2(cos(altitude) * cos(azimuth), sin(altitude))
        let tiltY = atan2(cos(altitude) * sin(azimuth), sin(altitude))
        return .init(id: id, x: x, y: y, pressure: UInt16((min(1, max(0, pressure)) * 10_000).rounded()),
                     tiltX: Int16((tiltX * 18_000 / .pi).rounded()),
                     tiltY: Int16((tiltY * 18_000 / .pi).rounded()))
    }
}
/// Physical key positions in order: forward, left, back, right, turn left and turn right.
struct MobileGameKeyProfile: Equatable {
    static let defaultText = "W A S D LEFT RIGHT"
    static let defaults = MobileGameKeyProfile(defaultText)!
    let labels: [String]
    let codes: [UInt16]

    init?(_ text: String) {
        guard text.utf8.count <= 64 else { return nil }
        let labels = text.split(whereSeparator: \.isWhitespace).map { $0.uppercased() }
        guard labels.count == 6, Set(labels).count == labels.count else { return nil }
        let codes = labels.compactMap { key -> UInt16? in
            switch key {
            case "UP": return 0x7E
            case "LEFT": return 0x7B
            case "DOWN": return 0x7D
            case "RIGHT": return 0x7C
            case "SPACE": return 0x31
            default:
                guard key.utf8.count == 1, let ascii = key.utf8.first,
                      (65...90).contains(ascii) || (48...57).contains(ascii),
                      let character = key.first else { return nil }
                return MobileKeyMap.asciiKey(for: character)?.keyCode
            }
        }
        guard codes.count == labels.count else { return nil }
        self.labels = labels
        self.codes = codes
    }
}


/// An edit never changes the active mapping or sends keyboard events.
struct MobileGameKeyDraft: Equatable {
    enum Category: String, CaseIterable {
        case letters = "字母", numbers = "数字", arrows = "方向键"
        var choices: [String] {
            switch self {
            case .letters: "QWERTYUIOPASDFGHJKLZXCVBNM".map(String.init)
            case .numbers: "1234567890".map(String.init)
            case .arrows: ["LEFT", "UP", "DOWN", "RIGHT"]
            }
        }
    }
    static let actions = ["前进", "左移", "后退", "右移", "左转", "右转"]
    static func display(_ label: String) -> String {
        switch label {
        case "SPACE": QuietDeskText.text("空格")
        case "LEFT": "←"
        case "UP": "↑"
        case "DOWN": "↓"
        case "RIGHT": "→"
        default: label
        }
    }

    var role = 0
    var category = Category.letters
    var profile: MobileGameKeyProfile

    @discardableResult
    mutating func assign(_ key: String) -> Int? {
        var labels = profile.labels
        guard labels.indices.contains(role) else { return nil }
        let previous = labels.firstIndex(of: key)
        if let previous { labels.swapAt(role, previous) }
        else { labels[role] = key }
        guard let updated = MobileGameKeyProfile(labels.joined(separator: " ")) else { return nil }
        profile = updated
        return previous
    }
}
#endif
