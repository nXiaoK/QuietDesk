import AppKit
import SwiftUI
import QuietDeskCore

/// The full-screen controls button on the trailing edge. A click toggles the session panel; a press that
/// moves drags the button along the edge, out of the way of remote content such as a scroll bar.
struct FullScreenControlsButton: View {
    static let height: CGFloat = 66
    let expanded: Bool
    /// The remote picture is being controlled: the button fades until the pointer is over it.
    let dimmed: Bool
    @Binding var position: Double?
    let containerHeight: CGFloat
    let toggle: () -> Void
    @FocusState private var keyboardFocused: Bool
    @State private var hovering = false
    @State private var dragOffset: CGFloat?

    private var restingOffset: CGFloat {
        FullScreenControlsPlacement.offset(for: position, containerHeight: containerHeight, controlHeight: Self.height)
    }

    var body: some View {
        Button(action: toggle) {
            Image(systemName: expanded ? "chevron.right" : "slider.horizontal.3")
                .font(.system(size: 13.5, weight: .semibold))
                .frame(width: 26, height: Self.height)
                .foregroundStyle(expanded ? Color.white : DeskPalette.ink)
                .background {
                    if expanded {
                        Capsule().fill(DeskPalette.actionFill)
                    } else {
                        Capsule().fill(DeskPalette.cardBackground)
                    }
                }
                .overlay(Capsule().strokeBorder(DeskPalette.hairline, lineWidth: 1))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .focused($keyboardFocused)
        .overlay { Capsule().strokeBorder(keyboardFocused ? DeskPalette.accent : .clear, lineWidth: 2).allowsHitTesting(false) }
        .opacity(dimmed && !hovering && !keyboardFocused && !expanded ? 0.45 : 1.0)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.16), value: hovering)
        .help(expanded ? QuietDeskText.text("收起控制与设置") : QuietDeskText.text("展开控制与设置；上下拖动可移开被遮挡的远端内容"))
        .accessibilityLabel(expanded ? QuietDeskText.text("收起控制与设置") : QuietDeskText.text("展开控制与设置"))
        .offset(y: dragOffset ?? restingOffset)
        .highPriorityGesture(DragGesture(minimumDistance: 4, coordinateSpace: .global)
            .onChanged { value in
                let position = FullScreenControlsPlacement.position(
                    forOffset: restingOffset + value.translation.height, containerHeight: containerHeight, controlHeight: Self.height)
                dragOffset = FullScreenControlsPlacement.offset(for: position, containerHeight: containerHeight, controlHeight: Self.height)
            }
            .onEnded { _ in
                if let dragOffset {
                    position = FullScreenControlsPlacement.position(
                        forOffset: dragOffset, containerHeight: containerHeight, controlHeight: Self.height)
                }
                dragOffset = nil
            })
        .contextMenu {
            Button(QuietDeskText.text("恢复居中位置")) { position = nil }
                .disabled(position == nil)
        }
    }
}

struct FullScreenToolbar<Content: View>: View {
    let reduceTransparency: Bool
    var pinned = false
    @ViewBuilder let content: Content

    var body: some View {
        let shape = UnevenRoundedRectangle(topLeadingRadius: pinned ? 0 : 11, bottomLeadingRadius: 11,
                                           bottomTrailingRadius: 11, topTrailingRadius: pinned ? 0 : 11)
        HStack(spacing: 2) { content }
            .padding(.horizontal, 6)
            .frame(height: FullScreenToolbarReveal.toolbarHeight)
            .background {
                shape
                    .fill(DeskPalette.cardBackground)
                    .shadow(color: reduceTransparency ? .clear : .black.opacity(0.28), radius: 14, y: 5)
                    .contentShape(shape)
                    .onTapGesture {}
            }
            .overlay {
                shape.strokeBorder(DeskPalette.hairline, lineWidth: 1)
                    .allowsHitTesting(false)
            }
            .fixedSize()
            .accessibilityElement(children: .contain)
            .accessibilityLabel(QuietDeskText.text("全屏工具条"))
    }
}

struct FullScreenToolbarDock<Content: View>: View {
    let pinned: Bool
    let reduceTransparency: Bool
    @Binding var position: Double
    var measured: ((CGRect) -> Void)? = nil
    @ViewBuilder let content: Content
    @State private var barWidth: CGFloat = 0
    @GestureState private var translation: CGFloat = 0

    var body: some View {
        GeometryReader { geometry in
            let travel = max(0, geometry.size.width - barWidth)
            let start = CGFloat(position.isFinite ? min(1, max(0, position)) : 0.5) * travel
            FullScreenToolbar(reduceTransparency: reduceTransparency, pinned: pinned) {
                if pinned { handle(travel: travel, start: start) }
                content
            }
            .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { barWidth = $0 }
            .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { measured?($0) }
            .padding(.leading, pinned ? min(travel, max(0, start + translation)) : 0)
            .padding(.top, pinned ? 0 : FullScreenToolbarReveal.toolbarTop)
            .frame(maxWidth: .infinity, alignment: pinned ? .topLeading : .top)
        }
    }

    private func handle(travel: CGFloat, start: CGFloat) -> some View {
        let title = QuietDeskText.text("左右拖动全屏工具条")
        return Image(systemName: "line.3.horizontal")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(DeskPalette.secondary)
            .frame(width: 24, height: FullScreenToolbarReveal.toolbarHeight)
            .contentShape(Rectangle())
            .highPriorityGesture(DragGesture(minimumDistance: 4, coordinateSpace: .global)
                .updating($translation) { value, translation, _ in translation = value.translation.width }
                .onEnded { value in
                    guard travel > 0 else { return }
                    position = Double(min(1, max(0, (start + value.translation.width) / travel)))
                })
            .help(title)
            .accessibilityLabel(title)
            .accessibilityAdjustableAction { direction in
                let step = direction == .increment ? 0.1 : -0.1
                position = min(1, max(0, (position.isFinite ? position : 0.5) + step))
            }
            .contextMenu {
                Button(QuietDeskText.text("恢复居中位置")) { position = 0.5 }
                    .disabled(position == 0.5)
            }
    }
}

struct WindowedSessionToolbarGroup<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 2) { content }
            .padding(4)
            .background(DeskPalette.cardBackground, in: RoundedRectangle(cornerRadius: 11))
            .overlay {
                RoundedRectangle(cornerRadius: 11)
                    .strokeBorder(DeskPalette.hairline)
                    .allowsHitTesting(false)
            }
    }
}

/// A button styled for the session toolbars.
struct FullScreenToolbarButton: View {
    let title: String
    let symbol: String
    var destructive = false
    var selected = false
    var iconOnly = false
    var help: String? = nil
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled
    @FocusState private var keyboardFocused: Bool
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Group {
                if iconOnly {
                    Image(systemName: symbol)
                } else {
                    Label(title, systemImage: symbol).labelStyle(.titleAndIcon)
                }
            }
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(destructive ? DeskPalette.coral : selected ? DeskPalette.accent : DeskPalette.ink)
                .padding(.horizontal, 9)
                .frame(height: 28)
                .background(selected ? DeskPalette.selection : hovering && isEnabled ? DeskPalette.insetBackground : Color.clear,
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .contentShape(Rectangle())
                .opacity(isEnabled ? 1 : 0.46)
        }
        .buttonStyle(.plain)
        .focused($keyboardFocused)
        .overlay {
            RoundedRectangle(cornerRadius: 7).strokeBorder(keyboardFocused ? DeskPalette.accent : .clear, lineWidth: 2)
                .allowsHitTesting(false)
        }
        .onHover { hovering = $0 }
        .accessibilityLabel(title)
        .help(help ?? title)
    }
}

struct FullScreenToolbarDivider: View {
    var body: some View {
        Rectangle()
            .fill(DeskPalette.hairline)
            .frame(width: 1, height: 16)
            .padding(.horizontal, 4)
            .accessibilityHidden(true)
    }
}

struct FullScreenToolbarPinButton: View {
    @Binding var pinned: Bool

    var body: some View {
        FullScreenToolbarButton(
            title: pinned ? QuietDeskText.text("自动隐藏全屏工具条") : QuietDeskText.text("置顶全屏工具条"),
            symbol: pinned ? "pin.fill" : "pin", selected: pinned, iconOnly: true
        ) { pinned.toggle() }
    }
}

/// Compact 2-rows-per-column live metrics strip integrated into the pinned full-screen top toolbar
/// (up to 8 values across 4 columns, fitting within `FullScreenToolbarReveal.toolbarHeight`).
struct FullScreenToolbarMetricsStrip<ItemView: View>: View {
    let columns: [[FullScreenToolbarMetric]]
    let connected: Bool
    let disconnectedLabel: String
    @ViewBuilder let itemView: (FullScreenToolbarMetric) -> ItemView

    var body: some View {
        Group {
            if connected {
                HStack(alignment: .center, spacing: 10) {
                    ForEach(Array(columns.enumerated()), id: \.offset) { _, column in
                        VStack(alignment: .leading, spacing: 1) {
                            ForEach(column) { metric in
                                itemView(metric)
                            }
                        }
                    }
                }
                .font(.system(size: 10, weight: .semibold))
                .monospacedDigit()
                .lineLimit(1)
                .foregroundStyle(DeskPalette.ink)
            } else {
                Text(disconnectedLabel)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                    .foregroundStyle(DeskPalette.amber)
            }
        }
        .padding(.horizontal, 7)
        .frame(height: 28)
        .fixedSize(horizontal: true, vertical: false)
    }
}

struct FullScreenToolbarMetricPicker: View {
    let config: FullScreenToolbarMetricsConfig
    let pinned: Bool
    let onToggle: (FullScreenToolbarMetric, Bool) -> Void
    let onReset: () -> Void

    private let gridColumns = [
        GridItem(.flexible(), spacing: 8, alignment: .leading),
        GridItem(.flexible(), spacing: 8, alignment: .leading)
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("工具栏实时指标")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(DeskPalette.ink)
                Text("\(config.enabled.count)/\(FullScreenToolbarMetricsConfig.maximumVisibleCount)")
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(config.canEnableMore ? DeskPalette.secondary : DeskPalette.accent)
                Spacer(minLength: 4)
                Button("恢复默认", action: onReset)
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(config.isDefault ? DeskPalette.muted : DeskPalette.accent)
                    .disabled(config.isDefault)
            }
            Text(pinned
                 ? "已集成到置顶顶部工具条，每列显示 2 项，最多 8 项。"
                 : "置顶全屏顶部工具条后集成显示，每列显示 2 项，最多 8 项。")
                .font(.caption)
                .foregroundStyle(DeskPalette.secondary)
                .fixedSize(horizontal: false, vertical: true)
            LazyVGrid(columns: gridColumns, alignment: .leading, spacing: 6) {
                ForEach(FullScreenToolbarMetric.allCases) { metric in
                    let isOn = config.isEnabled(metric)
                    Toggle(isOn: Binding(
                        get: { isOn },
                        set: { onToggle(metric, $0) }
                    )) {
                        Text(metric.title)
                            .font(.system(size: 12))
                            .lineLimit(1)
                    }
                    .toggleStyle(.checkbox)
                    .disabled(!isOn && !config.canEnableMore)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }
}

struct FullScreenToolbarMetricsPopoverButton<ItemView: View>: View {
    let config: FullScreenToolbarMetricsConfig
    let pinned: Bool
    let connected: Bool
    let disconnectedLabel: String
    let onOpen: () -> Void
    let onClose: () -> Void
    let onToggle: (FullScreenToolbarMetric, Bool) -> Void
    let onReset: () -> Void
    @ViewBuilder let itemView: (FullScreenToolbarMetric) -> ItemView
    @State private var isPresented = false
    @State private var hovering = false
    @FocusState private var keyboardFocused: Bool

    var body: some View {
        Button {
            if !isPresented { onOpen() }
            isPresented.toggle()
        } label: {
            FullScreenToolbarMetricsStrip(
                columns: config.columns,
                connected: connected,
                disconnectedLabel: disconnectedLabel,
                itemView: itemView
            )
            .background(isPresented ? DeskPalette.selection : hovering ? DeskPalette.insetBackground : Color.clear,
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focused($keyboardFocused)
        .overlay {
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(keyboardFocused ? DeskPalette.accent : .clear, lineWidth: 2)
                .allowsHitTesting(false)
        }
        .onHover { hovering = $0 }
        .help("实时连接指标；点击自定义显示项（每列 2 项，最多 8 项）")
        .accessibilityLabel("全屏工具条实时连接指标")
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            FullScreenToolbarMetricPicker(
                config: config,
                pinned: pinned,
                onToggle: onToggle,
                onReset: onReset
            )
            .padding(12)
            .frame(width: 248)
        }
        .onChange(of: isPresented) { _, presented in
            if !presented { onClose() }
        }
    }
}

extension View {
    /// Styles a `Menu` as an item of the full-screen toolbar.
    func fullScreenToolbarMenu() -> some View {
        menuStyle(.borderlessButton)
            .fixedSize()
            .padding(.horizontal, 7)
            .frame(height: 28)
    }
}

/// Samples the pointer while a session is in full screen and publishes whether its toolbar shows.
@MainActor
final class FullScreenToolbarController: ObservableObject {
    @Published private(set) var revealed = false
    private var reveal = FullScreenToolbarReveal()
    private var timer: Timer?
    private weak var canvas: RemoteCanvas?
    var toolbarWidth: CGFloat = 0

    func isVisible(pinned: Bool) -> Bool { pinned || revealed }

    /// Samples against the picture `canvas` fills. The timer runs in the default run loop mode only, so the
    /// toolbar stays as it is while one of its menus is open.
    func start(canvas: RemoteCanvas) {
        self.canvas = canvas
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                if let self { self.samplePointer() } else { timer.invalidate() }
            }
        }
        timer.tolerance = 0.02
        RunLoop.main.add(timer, forMode: .default)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        if reveal.hide() { revealed = false }
    }

    private func samplePointer() {
        var zone = FullScreenToolbarReveal.Zone.elsewhere
        // A captured pointer does not move, and an inactive window is not where the pointer is being used.
        if let canvas, let window = canvas.window, NSApp.isActive, window.isKeyWindow, !canvas.isRelativeMouseCaptured {
            // The canvas is flipped: y grows downwards from its top edge.
            let point = canvas.convert(window.mouseLocationOutsideOfEventStream, from: nil)
            zone = FullScreenToolbarReveal.zone(x: point.x, fromTop: point.y, containerWidth: canvas.bounds.width, toolbarWidth: toolbarWidth)
        }
        sample(zone, buttonPressed: NSEvent.pressedMouseButtons != 0, now: SessionClock.uptime)
    }

    func sample(_ zone: FullScreenToolbarReveal.Zone, buttonPressed: Bool, now: TimeInterval) {
        if reveal.sample(zone, buttonPressed: buttonPressed, now: now) { revealed = reveal.revealed }
    }
}
