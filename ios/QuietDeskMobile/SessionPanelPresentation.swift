#if os(iOS)
import QuietDeskCore
import SwiftUI

/// Measured inside the active stage, excluding the toolbar, input aids and keyboard.
struct SessionPanelPresentation: ViewModifier {
    let landscape: Bool
    let closing: Bool
    let blocked: Bool
    let dismiss: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = false
    @State private var settled = false
    private var interactive: Bool { settled && !closing && !blocked }

    static func size(in stage: CGSize, landscape: Bool) -> CGSize {
        let width = min(stage.width, 620)
        let wanted = min(820, max(340, stage.height * (landscape ? 0.96 : 0.88)))
        return CGSize(width: max(0, width), height: max(0, min(stage.height, wanted)))
    }

    func body(content: Content) -> some View {
        GeometryReader { geometry in
            let size = Self.size(in: geometry.size, landscape: landscape)
            let hidden = !appeared || closing
            Color.black.opacity(hidden ? 0 : 0.32).contentShape(Rectangle())
                .onTapGesture(perform: dismiss)
                .accessibilityHidden(true)
            content
                .frame(width: size.width, height: size.height)
                .clipShape(UnevenRoundedRectangle(topLeadingRadius: 22, topTrailingRadius: 22))
                .offset(y: hidden && !reduceMotion ? size.height : 0)
                .opacity(hidden ? 0 : 1)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                .clipped()
        }
        // Keep touch targets inert until the presentation animation has finished.
        .allowsHitTesting(interactive)
        .accessibilityElement(children: interactive ? .contain : .ignore)
        .accessibilityHidden(!interactive)
        .onChange(of: closing, initial: true) { _, closing in
            settled = false
            if closing { appeared = false; return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.20), completionCriteria: .removed) {
                appeared = true
            } completion: {
                settled = appeared
            }
        }
    }
}
#endif
