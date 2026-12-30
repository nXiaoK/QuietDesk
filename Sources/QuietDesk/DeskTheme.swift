import AppKit
import SwiftUI

enum DeskPalette {
    static let accent = adaptive(0x0965C9, 0x83BEFF, contrast: 0x153F93, darkContrast: 0xD4E4FF)
    static let actionFill = adaptive(0x0965C9, 0x095FC0, contrast: 0x153F93, darkContrast: 0x17498F)
    static let ink = adaptive(0x1D1D1F, 0xF5F5F7, contrast: 0x0E1318)
    static let secondary = adaptive(0x53555B, 0xC0C2C8, contrast: 0x333D47)
    static let muted = adaptive(0x65686F, 0xABAEB6, contrast: 0x46505B)
    static let canvasBackground = adaptive(0xFFFFFF, 0x1E1E20, contrast: 0xFFFFFF, darkContrast: 0x151626)
    static let cardBackground = adaptive(0xFFFFFF, 0x262628, contrast: 0xFFFFFF, darkContrast: 0x222439)
    static let sidebarBackground = adaptive(0xF5F5F6, 0x242426, contrast: 0xE5E7F0, darkContrast: 0x1C1E31)
    static let insetBackground = adaptive(0xF7F7F8, 0x212123, contrast: 0xECEEF5, darkContrast: 0x181A2B)
    static let subtleFill = adaptive(0xECECEE, 0x343437, contrast: 0xDDE1F0, darkContrast: 0x383D5B)
    static let selection = adaptive(0xEBF4FF, 0x193A60, contrast: 0xCEDFFF, darkContrast: 0x365884)
    static let hairline = adaptive(0xE5E5E7, 0x38383C, contrast: 0x98A0BB, darkContrast: 0x7883A6)
    static let toolbarBackground = adaptive(0xECECED, 0x2C2C2E, contrast: 0xDADDE0, darkContrast: 0x1B1B1D)
    static let statusLight = adaptive(0x28C65C, 0x38D977, contrast: 0x007A30)
    static let emerald = adaptive(0x067448, 0x82E1BD, contrast: 0x0B5E3C)
    static let amber = adaptive(0x805311, 0xFFCE89, contrast: 0x753F05)
    static let coral = adaptive(0xD93025, 0xFF6961, contrast: 0xB31412, darkContrast: 0xFF9DAB)

    private static func adaptive(
        _ light: UInt32, _ dark: UInt32, contrast: UInt32? = nil, darkContrast: UInt32? = nil
    ) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let match = appearance.bestMatch(from: [
                .accessibilityHighContrastDarkAqua, .accessibilityHighContrastAqua, .darkAqua, .aqua
            ])
            let hex: UInt32
            switch match {
            case .accessibilityHighContrastDarkAqua: hex = darkContrast ?? dark
            case .accessibilityHighContrastAqua: hex = contrast ?? light
            case .darkAqua: hex = dark
            default: hex = light
            }
            return NSColor(
                srgbRed: CGFloat((hex >> 16) & 255) / 255,
                green: CGFloat((hex >> 8) & 255) / 255,
                blue: CGFloat(hex & 255) / 255,
                alpha: 1
            )
        })
    }
}

extension View {
    func deskSurface() -> some View {
        background(DeskPalette.canvasBackground)
            .foregroundStyle(DeskPalette.ink)
            .tint(DeskPalette.accent)
    }

    func deskInputBox(focused: Bool = false, cornerRadius: CGFloat = 8, minHeight: CGFloat = 35) -> some View {
        textFieldStyle(.plain)
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .frame(minHeight: minHeight)
            .background(DeskPalette.cardBackground, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(focused ? DeskPalette.accent : DeskPalette.hairline, lineWidth: focused ? 1.8 : 1)
            }
    }
}

struct DeskButtonStyle: ButtonStyle {
    enum Kind { case primary, secondary, danger, quiet }

    var kind: Kind
    var compact: Bool

    init(_ kind: Kind, compact: Bool = false) {
        self.kind = kind
        self.compact = compact
    }

    func makeBody(configuration: Configuration) -> some View {
        StyledLabel(configuration: configuration, kind: kind, compact: compact)
    }

    private struct StyledLabel: View {
        let configuration: Configuration
        let kind: Kind
        let compact: Bool
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.isFocused) private var isFocused
        @State private var hovering = false

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: compact ? 5 : 6, style: .continuous)
            configuration.label
                .font(.system(size: compact ? 12 : 12.5, weight: kind == .primary ? .semibold : .medium))
                .foregroundStyle(foreground)
                .padding(.horizontal, kind == .quiet ? 9 : (compact ? 10 : 13))
                .frame(minHeight: (kind == .quiet || compact) ? 28 : 31)
                .background(background, in: shape)
                .overlay {
                    shape.strokeBorder(isFocused ? DeskPalette.accent : border, lineWidth: isFocused ? 2 : 1)
                }
                .contentShape(shape)
                .opacity(isEnabled ? 1 : 0.46)
                .onHover { hovering = $0 }
        }

        private var foreground: Color {
            switch kind {
            case .primary: return .white
            case .secondary: return DeskPalette.ink
            case .danger: return DeskPalette.coral
            case .quiet: return hovering && isEnabled ? DeskPalette.ink : DeskPalette.accent
            }
        }

        private var background: Color {
            switch kind {
            case .primary:
                if configuration.isPressed { return DeskPalette.actionFill.opacity(0.84) }
                if hovering && isEnabled { return DeskPalette.actionFill.opacity(0.93) }
                return DeskPalette.actionFill
            case .danger:
                if isEnabled && (configuration.isPressed || hovering) { return DeskPalette.coral.opacity(0.09) }
                return DeskPalette.coral.opacity(0.075)
            case .secondary:
                if isEnabled && (configuration.isPressed || hovering) { return DeskPalette.subtleFill }
                return DeskPalette.insetBackground
            case .quiet:
                if isEnabled && (configuration.isPressed || hovering) { return DeskPalette.subtleFill }
                return .clear
            }
        }

        private var border: Color {
            switch kind {
            case .primary, .quiet: return .clear
            case .danger: return DeskPalette.coral.opacity(0.36)
            case .secondary: return DeskPalette.hairline
            }
        }
    }
}

struct DeskSurfaceCard<Content: View>: View {
    var padding: CGFloat = 16
    var cornerRadius: CGFloat = 8
    var highlightColor: Color? = nil
    @ViewBuilder let content: () -> Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content()
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(DeskPalette.cardBackground, in: shape)
            .overlay {
                shape.strokeBorder(
                    highlightColor.map { $0.opacity(0.42) } ?? DeskPalette.hairline,
                    lineWidth: 1
                )
            }
    }
}

struct DeskCalloutBox<Actions: View>: View {
    enum Tone { case info, warning, danger, success }

    let title: String?
    let message: String
    var symbol: String? = "info.circle"
    var tone: Tone = .info
    @ViewBuilder var actions: () -> Actions

    init(
        title: String? = nil,
        message: String,
        symbol: String? = "info.circle",
        tone: Tone = .info,
        @ViewBuilder actions: @escaping () -> Actions
    ) {
        self.title = title
        self.message = message
        self.symbol = symbol
        self.tone = tone
        self.actions = actions
    }

    init(
        title: String? = nil,
        message: String,
        symbol: String? = "info.circle",
        tone: Tone = .info
    ) where Actions == EmptyView {
        self.init(title: title, message: message, symbol: symbol, tone: tone) {
            EmptyView()
        }
    }

    private var tint: Color {
        switch tone {
        case .info: return DeskPalette.secondary
        case .warning: return DeskPalette.amber
        case .danger: return DeskPalette.coral
        case .success: return DeskPalette.emerald
        }
    }

    private var backgroundFill: Color {
        switch tone {
        case .info: return DeskPalette.subtleFill.opacity(0.72)
        case .warning: return DeskPalette.amber.opacity(0.09)
        case .danger: return DeskPalette.coral.opacity(0.09)
        case .success: return DeskPalette.emerald.opacity(0.09)
        }
    }

    private var borderFill: Color {
        switch tone {
        case .info: return DeskPalette.hairline
        case .warning: return DeskPalette.amber.opacity(0.26)
        case .danger: return DeskPalette.coral.opacity(0.28)
        case .success: return DeskPalette.emerald.opacity(0.26)
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        HStack(alignment: title == nil ? .center : .top, spacing: 10) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(tint)
                    .padding(.top, title == nil ? 0 : 2)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 3) {
                if let title, !title.isEmpty {
                    Text(title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(tone == .info ? DeskPalette.ink : tint)
                }
                Text(message)
                    .font(.system(size: 12))
                    .foregroundStyle(tone == .danger ? tint : DeskPalette.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            actions()
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 10)
        .background(backgroundFill, in: shape)
        .overlay { shape.strokeBorder(borderFill, lineWidth: 1) }
    }
}

struct DeskPillBadge: View {
    let text: String
    var symbol: String? = nil
    var tint: Color = .secondary
    var monospaced: Bool = false

    var body: some View {
        HStack(spacing: 5) {
            if let symbol {
                if symbol == "circle.fill" {
                    Circle()
                        .fill(tint)
                        .frame(width: 6.5, height: 6.5)
                        .accessibilityHidden(true)
                } else {
                    Image(systemName: symbol)
                        .font(.system(size: 9.5, weight: .semibold))
                        .accessibilityHidden(true)
                }
            }
            Text(text)
                .font(.system(size: 11, weight: .semibold, design: monospaced ? .monospaced : .default))
                .monospacedDigit()
                .lineLimit(1)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(tint.opacity(0.12), in: Capsule())
    }
}

struct DeskSettingsPageHeading: View {
    let title: String
    var detail: String? = nil
    var badgeText: String? = nil
    var badgeTint: Color = DeskPalette.emerald

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .center, spacing: 10) {
                Text(title)
                    .font(.system(size: 25, weight: .bold))
                    .foregroundStyle(DeskPalette.ink)
                    .accessibilityAddTraits(.isHeader)
                if let badgeText {
                    DeskPillBadge(text: badgeText, symbol: "circle.fill", tint: badgeTint)
                }
            }
            if let detail, !detail.isEmpty {
                Text(detail)
                    .font(.system(size: 13))
                    .foregroundStyle(DeskPalette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct DeskWorkspaceGlyph: View {
    let symbol: String
    var size: CGFloat = 34

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size >= 44 ? 19 : 15, weight: .medium))
            .foregroundStyle(DeskPalette.accent)
            .frame(width: size, height: size)
            .background(DeskPalette.selection, in: RoundedRectangle(cornerRadius: 9))
            .accessibilityHidden(true)
    }
}
