#if os(iOS)
import SwiftUI

struct MobileComputerKeyboard: View {
    @ObservedObject var session: MobileViewerSession
    let compact: Bool
    let onCombinationHint: () -> Void
    @State private var combinationMode = false
    @State private var page = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .body) private var combinationSize: CGFloat = 17
    @ScaledMetric(relativeTo: .subheadline) private var modifierSize: CGFloat = 15
    @ScaledMetric(relativeTo: .body) private var characterSize: CGFloat = 20
    @ScaledMetric(relativeTo: .body) private var wordSize: CGFloat = 16

    private let punctuation = [("_ -", "-"), ("+ =", "="), ("{ [", "["), ("} ]", "]"),
                               ("| \\", "\\"), (": ;", ";"), ("\" '", "'"), ("< ,", ","),
                               ("> .", "."), ("? /", "/")]
    private var keyHeight: CGFloat { compact ? 30 : 46 }

    var body: some View {
        VStack(spacing: 6) {
            modifiers
            TabView(selection: $page) {
                letterPage.tag(0)
                functionPage.tag(1)
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .frame(height: 4 * keyHeight + 18)
            HStack(spacing: -18) {
                ForEach(0..<2) { index in
                    Button {
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) { page = index }
                    } label: {
                        Capsule().fill(index == page ? MobilePalette.Session.pageDotOn : MobilePalette.Session.pageDotOff)
                            .frame(width: 18, height: 4).frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(index == 0 ? "键盘第一页" : "键盘第二页")
                    .accessibilityAddTraits(index == page ? .isSelected : [])
                }
            }
        }
        .padding(8)
        .background(MobilePalette.Session.keyboardBg)
        .disabled(!session.effectiveCanControl)
        .onDisappear { if combinationMode { session.stickyModifiers.clearAll() } }
    }

    private var letterPage: some View {
        VStack(spacing: 6) {
            characters("1234567890")
            characters("QWERTYUIOP")
            HStack(spacing: 6) {
                ForEach(Array("ASDFGHJKL"), id: \.self) { character in
                    characterKey(String(character), character: String(character).lowercased())
                }
                key("⌫") { session.tapKey(0x33) }
            }
            KeyboardBottomRow(keyHeight: keyHeight) {
                ForEach(Array("ZXCVBNM"), id: \.self) { character in
                    characterKey(String(character), character: String(character).lowercased())
                }
                key("Space") { session.tapKey(0x31) }
                key("Enter") { session.tapKey(0x24) }
            }
        }
    }

    private var functionPage: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                ForEach(punctuation.indices, id: \.self) { index in
                    characterKey(punctuation[index].0, character: punctuation[index].1)
                }
            }
            ForEach(MobileKeyMap.functionRows.indices, id: \.self) { row in
                HStack(spacing: 6) {
                    ForEach(MobileKeyMap.functionRows[row]) { item in
                        key(item.title) { session.tapQuickKey(item) }
                    }
                }
            }
        }
    }

    private var modifiers: some View {
        HStack(spacing: 6) {
            Button {
                combinationMode.toggle()
                if combinationMode { onCombinationHint() }
                else { session.stickyModifiers.clearAll() }
            } label: {
                HStack(spacing: 5) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 5)
                            .fill(combinationMode ? MobilePalette.Session.checkboxOn : .clear)
                        RoundedRectangle(cornerRadius: 5)
                            .stroke(MobilePalette.Session.checkboxBorder, lineWidth: 1.5)
                        if combinationMode { Image(systemName: "checkmark").font(.system(size: 13, weight: .bold)) }
                    }.frame(width: 22, height: 22)
                    Text("组合键模式").lineLimit(1).minimumScaleFactor(0.7)
                        .foregroundStyle(combinationMode ? MobilePalette.Session.keyboardAccent : MobilePalette.Session.comboLabel)
                }
                .font(.system(size: combinationSize))
                .frame(height: keyHeight)
            }
            .buttonStyle(.plain)
            .layoutPriority(1)
            .accessibilityIdentifier("组合键模式")
            .accessibilityAddTraits(combinationMode ? .isSelected : [])
            modifier(session.usesWindowsKeyboard ? "Ctrl" : "Control", code: 59,
                     state: $session.stickyModifiers.control)
            modifier("Shift", code: 56, state: $session.stickyModifiers.shift)
            modifier(session.usesWindowsKeyboard ? "Alt" : "Option", code: 58,
                     state: $session.stickyModifiers.option)
            modifier(session.usesWindowsKeyboard ? "Win" : "⌘", code: session.usesWindowsKeyboard ? 54 : 55,
                     state: $session.stickyModifiers.command)
        }
    }

    private func modifier(_ title: String, code: UInt16, state: Binding<StickyModifierState>) -> some View {
        Button {
            if combinationMode { state.wrappedValue = state.wrappedValue.isActive ? .off : .oneShot }
            else { session.tapKey(code) }
        } label: {
            Text(title).font(.system(size: modifierSize)).lineLimit(1).minimumScaleFactor(0.65)
                .frame(maxWidth: .infinity).frame(height: keyHeight)
                .foregroundStyle(state.wrappedValue.isActive ? .white : MobilePalette.Session.modifierLabel)
                .background(state.wrappedValue.isActive ? MobilePalette.Session.accent : MobilePalette.Session.keyboardTabs,
                            in: RoundedRectangle(cornerRadius: 6))
                .overlay {
                    if combinationMode {
                        RoundedRectangle(cornerRadius: 6).stroke(MobilePalette.Session.keyboardAccent, lineWidth: 1.5)
                    }
                }
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity)
        .accessibilityIdentifier(title)
        .accessibilityAddTraits(state.wrappedValue.isActive ? .isSelected : [])
    }

    private func characters(_ text: String) -> some View {
        HStack(spacing: 6) {
            ForEach(Array(text), id: \.self) { character in
                characterKey(String(character), character: String(character).lowercased())
            }
        }
    }

    private func characterKey(_ label: String, character: String) -> some View {
        key(label) {
            if let value = character.first, let mapped = MobileKeyMap.asciiKey(for: value) {
                session.tapKey(mapped.keyCode)
            }
        }
    }

    private func key(_ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label).font(.system(size: label.count == 1 ? characterSize : wordSize))
                .lineLimit(1).minimumScaleFactor(0.55)
                .foregroundStyle(MobilePalette.Session.keyLabel)
                .frame(maxWidth: .infinity).frame(height: keyHeight)
                .contentShape(Rectangle())
                .background(MobilePalette.Session.keyboardTabs, in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(ComputerKeyStyle())
        .frame(maxWidth: .infinity)
        .accessibilityIdentifier(label)
    }
}

private struct ComputerKeyStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.overlay {
            RoundedRectangle(cornerRadius: 6)
                .fill(MobilePalette.Session.keyboardAccent.opacity(configuration.isPressed ? 0.42 : 0))
        }
    }
}

private struct KeyboardBottomRow: Layout {
    let keyHeight: CGFloat
    private let spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let ideal = subviews.reduce(CGFloat.zero) { $0 + $1.sizeThatFits(.unspecified).width }
        return CGSize(width: proposal.width ?? ideal + CGFloat(max(0, subviews.count - 1)) * spacing,
                      height: keyHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let gaps = CGFloat(max(0, subviews.count - 1)) * spacing
        let units = subviews.indices.reduce(0) { $0 + ($1 >= 7 ? 2 : 1) }
        let unitWidth = max(0, bounds.width - gaps) / CGFloat(max(1, units))
        var x = bounds.minX
        for index in subviews.indices {
            let width = unitWidth * (index >= 7 ? 2 : 1)
            subviews[index].place(at: CGPoint(x: x, y: bounds.minY), anchor: .topLeading,
                                  proposal: ProposedViewSize(width: width, height: keyHeight))
            x += width + spacing
        }
    }
}
#endif
