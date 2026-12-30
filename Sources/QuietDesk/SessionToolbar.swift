import AppKit
import QuietDeskCore
import SwiftUI

/// One control tree in a window, along every full-screen edge and in an
/// independent application. Layout changes never swap out the remote canvas.
struct SessionToolbar<Identity: View, Screens: View, Route: View, Controls: View, Tools: View>: View {
    var vertical = false
    var draggable = false
    @ViewBuilder var identity: () -> Identity
    @ViewBuilder var screens: () -> Screens
    @ViewBuilder var route: () -> Route
    @ViewBuilder var controls: () -> Controls
    @ViewBuilder var tools: () -> Tools

    var body: some View {
        let layout = vertical ? AnyLayout(VStackLayout(spacing: 5)) : AnyLayout(HStackLayout(spacing: 5))
        layout {
            identity()
            screens()
            route().layoutPriority(1)
            if draggable {
                Color.clear.frame(minWidth: 6, maxWidth: .infinity, maxHeight: .infinity)
                    .background { WindowTitlebarDragArea() }
                    .layoutPriority(-1)
            }
            controls().fixedSize()
            tools().fixedSize()
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(QuietDeskText.text("远程会话工具栏"))
    }
}

struct SessionDeviceButton<Security: View>: View {
    let name: String
    let protection: SessionProtection
    let status: String
    let vertical: Bool
    let compact: Bool
    let edge: Edge
    @Binding var presented: Bool
    let release: () -> Void
    @ViewBuilder let security: () -> Security

    var body: some View {
        Button {
            release()
            presented.toggle()
        } label: {
            let layout = vertical ? AnyLayout(VStackLayout(spacing: 3)) : AnyLayout(HStackLayout(spacing: 5))
            layout {
                Image(systemName: protection.symbol)
                    .foregroundStyle(protection.tint)
                    .font(.system(size: 13, weight: .medium))
                if !compact || vertical {
                    Text(verbatim: name)
                        .font(.system(size: vertical ? 10 : 12, weight: .semibold))
                        .foregroundStyle(DeskPalette.ink)
                        .truncationMode(.middle).lineLimit(1)
                        .frame(minWidth: vertical ? nil : 56, maxWidth: vertical ? 55 : 128)
                }
            }
            .padding(.horizontal, 6).padding(.vertical, 5)
            .background(presented ? DeskPalette.selection : Color.clear, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help([name, protection.title, status].joined(separator: " · "))
        .accessibilityIdentifier("session.security")
        .accessibilityLabel(name)
        .accessibilityValue(protection.title)
        .popover(isPresented: $presented, arrowEdge: edge, content: security)
    }
}

/// Each display has a single selection action. Additional display operations
/// live on the adjacent menu and never repeat the active screen list.
struct SessionDisplayTabs: View {
    let displays: [RemoteDisplayInfo]
    let selected: UInt32
    let pending: UInt32?
    let opened: Set<UInt32>
    let busy: Bool
    let vertical: Bool
    let compact: Bool
    let select: (RemoteDisplayInfo) -> Void

    var body: some View {
        if displays.count > 1 {
            ScrollViewReader { proxy in
                ScrollView(vertical ? .vertical : .horizontal, showsIndicators: false) {
                    let layout = vertical ? AnyLayout(VStackLayout(spacing: 2)) : AnyLayout(HStackLayout(spacing: 2))
                    layout {
                        ForEach(Array(displays.enumerated()), id: \.element.id) { index, display in
                            tab(index + 1, display: display).id(display.id)
                        }
                    }
                    .padding(2)
                }
                .onChange(of: selected, initial: true) { _, id in proxy.scrollTo(id, anchor: .center) }
                .frame(width: vertical ? 48 : stripWidth, height: vertical ? CGFloat(min(4, displays.count) * 28 + 2) : 29)
                .background(DeskPalette.subtleFill, in: RoundedRectangle(cornerRadius: 8))
                .accessibilityIdentifier("session.displays")
            }
        }
    }

    private var stripWidth: CGFloat { CGFloat(min(compact ? 2 : 4, displays.count) * 41 + 2) }

    private func tab(_ number: Int, display: RemoteDisplayInfo) -> some View {
        let active = selected == display.id
        let separate = opened.contains(display.id)
        return Button { select(display) } label: {
            HStack(spacing: 4) {
                if pending == display.id {
                    ProgressView().controlSize(.mini).scaleEffect(0.72).frame(width: 11, height: 11)
                } else {
                    Image(systemName: separate ? "macwindow" : "display")
                }
                Text("\(number)").monospacedDigit()
            }
            .frame(width: vertical ? 44 : 39, height: 25)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(active ? DeskPalette.accent : DeskPalette.secondary)
            .background(active ? DeskPalette.cardBackground : Color.clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(display.summary)
        .accessibilityAddTraits(active ? [.isSelected] : [])
        .help(display.summary + (separate ? " · " + QuietDeskText.text("切换到该显示器的窗口") : ""))
        .disabled(busy && !active && !separate)
    }
}

struct SessionEndControls: View {
    let vertical: Bool
    let open: Bool
    let presentation: Bool
    let attention: Bool
    let toggle: () -> Void
    let disconnect: () -> Void

    var body: some View {
        let layout = vertical ? AnyLayout(VStackLayout(spacing: 2)) : AnyLayout(HStackLayout(spacing: 2))
        layout {
            FullScreenToolbarButton(title: QuietDeskText.text(open ? "收起会话工具" : "会话工具"),
                                    symbol: "sidebar.right", selected: open, iconOnly: true, action: toggle)
                .accessibilityIdentifier("session.drawer")
                .overlay(alignment: .topTrailing) {
                    if attention && !open { Circle().fill(DeskPalette.coral).frame(width: 7, height: 7).allowsHitTesting(false) }
                }
            FullScreenToolbarButton(title: QuietDeskText.text(presentation ? "退出演示" : "断开连接"),
                                    symbol: "rectangle.portrait.and.arrow.right", destructive: true, iconOnly: true, action: disconnect)
                .accessibilityIdentifier("session.disconnect")
        }
    }
}
