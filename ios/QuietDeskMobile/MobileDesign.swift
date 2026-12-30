#if os(iOS)
import SwiftUI
import UIKit

enum MobilePalette {
    static let brand = adaptive(0x285DD6, 0x9BB8FF)
    static let action = Color(uiColor: rgb(0x285DD6))
    static let page = adaptive(0xF4F6FB, 0x141B2A)
    static let surface = adaptive(0xFFFFFF, 0x1C2639)
    static let ink = adaptive(0x14213B, 0xEDF2FF)
    static let muted = adaptive(0x505F79, 0xA8B4CE)
    static let line = adaptive(0xDCE4F1, 0x36415A)
    static let tint = adaptive(0xE9F0FF, 0x293A60)
    static let success = adaptive(0x11684C, 0x92E3C5)
    static let danger = adaptive(0xAE283D, 0xFF9DA9)
    static let qrScannerBackground = Color(uiColor: rgb(0x232D43))
    enum Session {
        static let bg = Color(uiColor: .black)
        static let toolbarItem = Color(uiColor: rgb(0xBCBCBC))
        static let toolbarActive = Color(uiColor: rgb(0x1E1E1E))
        static let panel = Color(uiColor: rgb(0x202025)).opacity(0.96)
        static let card = Color(uiColor: rgb(0x5B5B62))
        static let accent = Color(uiColor: rgb(0x235DCC))
        static let segmentTrack = Color(uiColor: rgb(0x34373E))
        static let segmentIdle = Color(uiColor: rgb(0xCDCDCF))
        static let label = Color.white
        static let secondary = Color(uiColor: rgb(0xE0E0E4))
        static let divider = Color(uiColor: rgb(0x68696F))
        static let chevron = Color(uiColor: rgb(0xC4C4C7))
        static let switchOff = Color(uiColor: rgb(0x4F5157))
        static let keyboardTabs = Color(uiColor: rgb(0x28282F))
        static let keyboardBg = Color(uiColor: rgb(0x111114))
        static let keyLabel = Color(uiColor: rgb(0xF7F7F7))
        static let modifierLabel = Color(uiColor: rgb(0xC7C7C8))
        static let comboLabel = Color(uiColor: rgb(0xBDBDBE))
        static let keyboardAccent = Color(uiColor: rgb(0x3A7DFF))
        static let checkboxBorder = Color(uiColor: rgb(0xD9DCE0))
        static let checkboxOn = Color(uiColor: rgb(0x2F74FC))
        static let closeDisc = Color(uiColor: rgb(0xE5E5E6))
        static let pageDotOn = Color(uiColor: rgb(0xE2E2E2))
        static let pageDotOff = Color(uiColor: rgb(0x7A7A7B))
        static let launcher = Color(uiColor: rgb(0x575757)).opacity(0.92)
        static let mouseFill = Color(uiColor: rgb(0xDEEAFF)).opacity(0.92)
        static let mouseLine = Color(uiColor: rgb(0x878C91))
        static let pointerDisc = Color(uiColor: rgb(0x444444)).opacity(0.40)
        static let pointerGlyph = Color.white.opacity(0.60)
        static let wheelThumb = Color(uiColor: rgb(0xBABABA))
        static let hint = Color(uiColor: rgb(0x141414))
        static let message = Color.black.opacity(0.80)
    }

    private static func adaptive(_ light: UInt32, _ dark: UInt32) -> Color {
        let lightColor = rgb(light)
        let darkColor = rgb(dark)
        return Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? darkColor : lightColor })
    }

    private static func rgb(_ hex: UInt32) -> UIColor {
        UIColor(
            red: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: 1
        )
    }
}

extension View {
    func mobileCard(radius: CGFloat = 17) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return background(MobilePalette.surface, in: shape)
            .overlay { shape.strokeBorder(MobilePalette.line, lineWidth: 1).allowsHitTesting(false) }
    }
}

struct MobilePageTitle: View {
    let title: LocalizedStringKey

    var body: some View {
        Text(title)
            .font(.largeTitle.weight(.bold))
            .tracking(-0.8)
            .foregroundStyle(MobilePalette.ink)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
    }
}

struct MobileEntryRow: View {
    let title: String
    var subtitle: String? = nil
    let symbol: String
    var available = false
    var accessory = "chevron.right"

    var body: some View {
        HStack(spacing: 11) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(MobilePalette.brand)
                .frame(width: 38, height: 38)
                .background(MobilePalette.tint, in: RoundedRectangle(cornerRadius: 11))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(MobilePalette.ink)
                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(available ? MobilePalette.success : MobilePalette.muted)
                }
            }
            Spacer(minLength: 4)
            if !accessory.isEmpty {
                Image(systemName: accessory)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(MobilePalette.muted)
                    .accessibilityHidden(true)
            }
        }
        .frame(minHeight: 64)
        .padding(.horizontal, 12)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

struct MobileEmptyState: View {
    let title: LocalizedStringKey
    let message: LocalizedStringKey
    let symbol: String

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Image(systemName: symbol)
                .font(.title3)
                .foregroundStyle(MobilePalette.brand)
                .accessibilityHidden(true)
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(MobilePalette.ink)
            Text(message).font(.footnote).foregroundStyle(MobilePalette.muted)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .overlay {
            RoundedRectangle(cornerRadius: 17)
                .strokeBorder(MobilePalette.line, style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .combine)
    }
}

struct MobileActionStyle: ButtonStyle {
    var prominent = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .multilineTextAlignment(.center)
            .foregroundStyle(prominent ? .white : MobilePalette.ink)
            .frame(maxWidth: .infinity, minHeight: 50)
            .padding(.horizontal, 9)
            .padding(.vertical, 2)
            .background(
                prominent ? MobilePalette.action : MobilePalette.surface,
                in: RoundedRectangle(cornerRadius: 14)
            )
            .overlay {
                if !prominent {
                    RoundedRectangle(cornerRadius: 14)
                        .strokeBorder(MobilePalette.line, lineWidth: 1)
                        .allowsHitTesting(false)
                }
            }
            .opacity(configuration.isPressed ? 0.76 : 1)
    }
}

struct MobileField<Content: View>: View {
    let label: LocalizedStringKey
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(MobilePalette.ink)
                .accessibilityHidden(true)
            content()
                .frame(minHeight: 46)
                .padding(.horizontal, 11)
                .foregroundStyle(MobilePalette.ink)
                .mobileCard(radius: 11)
        }
    }
}
#endif
