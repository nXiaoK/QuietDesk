import QuietDeskCore
import SwiftUI

struct DeskDisclosureGroupStyle: DisclosureGroupStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                configuration.isExpanded.toggle()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: configuration.isExpanded ? "chevron.down" : "chevron.forward")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(DeskPalette.secondary)
                        .frame(width: 11)
                        .accessibilityHidden(true)
                    configuration.label
                        .multilineTextAlignment(.leading)
                }
                .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(QuietDeskText.text(configuration.isExpanded ? "已展开" : "已收起"))
            .onKeyPress(.rightArrow) {
                configuration.isExpanded = true
                return .handled
            }
            .onKeyPress(.leftArrow) {
                configuration.isExpanded = false
                return .handled
            }

            if configuration.isExpanded {
                configuration.content
                    .padding(.leading, 16)
            }
        }
    }
}
