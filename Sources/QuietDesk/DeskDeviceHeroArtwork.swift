import AppKit
import QuietDeskCore
import SwiftUI

struct DeskDeviceHeroArtwork: View {
    var previewImage: CGImage?
    @Environment(\.locale) private var locale

    static let secondary = Color(red: 0.89, green: 0.94, blue: 1)
    static let connected = Color(red: 0.62, green: 0.91, blue: 0.78)
    static let pending = Color(red: 0.99, green: 0.83, blue: 0.59)
    static let controlFill = Color(red: 0.12, green: 0.24, blue: 0.40)
    static let controlBorder = Color(red: 0.49, green: 0.64, blue: 0.81)
    private static let navy = Color(red: 0.06, green: 0.16, blue: 0.29)

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .trailing) {
                if let previewImage {
                    Image(decorative: previewImage, scale: 1)
                        .resizable()
                        .scaledToFill()
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .clipped()
                } else {
                    LinearGradient(colors: [Color(red: 0.27, green: 0.48, blue: 0.71), Color(red: 0.65, green: 0.82, blue: 0.94)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                    Circle()
                        .fill(Self.secondary.opacity(0.7))
                        .frame(width: proxy.size.height * 0.27)
                        .position(x: proxy.size.width * 0.82, y: proxy.size.height * 0.23)
                    landscape([(0, 0.69), (0.18, 0.46), (0.29, 0.56), (0.46, 0.32), (0.60, 0.58), (0.77, 0.43), (1, 0.64)])
                        .fill(Color(red: 0.32, green: 0.53, blue: 0.73))
                    landscape([(0, 0.80), (0.15, 0.64), (0.31, 0.78), (0.57, 0.51), (0.74, 0.68), (0.90, 0.52), (1, 0.69)])
                        .fill(Color(red: 0.17, green: 0.36, blue: 0.57))
                    landscape([(0, 0.86), (0.20, 0.79), (0.39, 0.88), (0.64, 0.82), (0.84, 0.86), (1, 0.77)])
                        .fill(Color(red: 0.12, green: 0.46, blue: 0.57))
                }
                LinearGradient(
                    stops: [
                        .init(color: Self.navy, location: 0),
                        .init(color: Self.navy.opacity(0.88), location: 0.24),
                        .init(color: Self.navy.opacity(0.50), location: 0.59),
                        .init(color: Self.navy.opacity(previewImage == nil ? 0 : 0.22), location: 1)
                    ],
                    startPoint: .leading, endPoint: .trailing
                )
            }
            .overlay(alignment: .bottomTrailing) {
                Text(QuietDeskText.text(previewImage == nil ? "设备示意" : "桌面快照", locale: locale))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(Self.navy, in: RoundedRectangle(cornerRadius: 5))
                    .padding(13)
            }
        }
        .accessibilityHidden(true)
    }

    private func landscape(_ ridge: [(CGFloat, CGFloat)]) -> some Shape {
        MountainRidge(ridge: ridge)
    }

    private struct MountainRidge: Shape {
        let ridge: [(CGFloat, CGFloat)]

        func path(in rect: CGRect) -> Path {
            var path = Path()
            path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
            for (x, y) in ridge {
                path.addLine(to: CGPoint(x: rect.minX + x * rect.width, y: rect.minY + y * rect.height))
            }
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            path.closeSubpath()
            return path
        }
    }
}

struct DeskDeviceHeroButtonStyle: ButtonStyle {
    enum Tone { case primary, secondary }

    let tone: Tone

    init(_ tone: Tone) {
        self.tone = tone
    }

    func makeBody(configuration: Configuration) -> some View {
        Appearance(configuration: configuration, tone: tone)
    }

    private struct Appearance: View {
        let configuration: ButtonStyle.Configuration
        let tone: Tone
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.isFocused) private var isFocused
        @State private var hovering = false

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
            configuration.label
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.white)
                .padding(.horizontal, 13)
                .frame(minHeight: 40)
                .background(fill, in: shape)
                .overlay {
                    shape.strokeBorder(
                        isFocused ? .white : tone == .secondary ? DeskDeviceHeroArtwork.controlBorder : .clear,
                        lineWidth: isFocused ? 2 : 1
                    )
                }
                .opacity(isEnabled ? 1 : 0.50)
                .onHover { hovering = $0 }
        }

        private var fill: Color {
            let emphasized = isEnabled && (configuration.isPressed || hovering)
            switch tone {
            case .primary:
                return emphasized ? DeskPalette.actionFill.opacity(0.85) : DeskPalette.actionFill
            case .secondary:
                return emphasized ? DeskDeviceHeroArtwork.controlBorder.opacity(0.55) : DeskDeviceHeroArtwork.controlFill
            }
        }
    }
}
