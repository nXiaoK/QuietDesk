import AppKit
import SwiftUI
import QuietDeskCore

extension FullScreenToolbarEdge {
    /// Edge where popovers anchored to the toolbar should open (always inward toward the screen center).
    var popoverEdge: Edge {
        switch self {
        case .top: return .bottom
        case .bottom: return .top
        case .leading: return .trailing
        case .trailing: return .leading
        }
    }

    func toolbarShape(pinned: Bool) -> UnevenRoundedRectangle {
        guard pinned else {
            return UnevenRoundedRectangle(topLeadingRadius: 11, bottomLeadingRadius: 11,
                                          bottomTrailingRadius: 11, topTrailingRadius: 11)
        }
        switch self {
        case .top:
            return UnevenRoundedRectangle(topLeadingRadius: 0, bottomLeadingRadius: 11,
                                          bottomTrailingRadius: 11, topTrailingRadius: 0)
        case .bottom:
            return UnevenRoundedRectangle(topLeadingRadius: 11, bottomLeadingRadius: 0,
                                          bottomTrailingRadius: 0, topTrailingRadius: 11)
        case .leading:
            return UnevenRoundedRectangle(topLeadingRadius: 0, bottomLeadingRadius: 0,
                                          bottomTrailingRadius: 11, topTrailingRadius: 11)
        case .trailing:
            return UnevenRoundedRectangle(topLeadingRadius: 11, bottomLeadingRadius: 11,
                                          bottomTrailingRadius: 0, topTrailingRadius: 0)
        }
    }
}

struct FullScreenToolbar<Content: View>: View {
    let reduceTransparency: Bool
    var pinned = false
    var edge: FullScreenToolbarEdge = .top
    @ViewBuilder let content: Content

    var body: some View {
        let shape = edge.toolbarShape(pinned: pinned)
        let layout = edge.isVertical ? AnyLayout(VStackLayout(spacing: 2)) : AnyLayout(HStackLayout(spacing: 2))
        layout { content }
            .padding(.horizontal, edge.isVertical ? 4 : 6)
            .padding(.vertical, edge.isVertical ? 6 : 0)
            .frame(height: edge.isVertical ? nil : FullScreenToolbarReveal.toolbarHeight)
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
    private struct DragPreview: Equatable {
        let startEdge: FullScreenToolbarEdge
        let startPosition: Double
        var edge: FullScreenToolbarEdge
        var position: Double
    }

    let pinned: Bool
    let reduceTransparency: Bool
    @Binding var edge: FullScreenToolbarEdge
    @Binding var position: Double
    var measured: ((CGRect) -> Void)? = nil
    var onDragStart: (() -> Void)? = nil
    @ViewBuilder let content: (FullScreenToolbarEdge) -> Content

    @State private var horizontalBarSize: CGSize = .zero
    @State private var verticalBarSize: CGSize = .zero
    @State private var dragPreview: DragPreview?

    init(
        pinned: Bool,
        reduceTransparency: Bool,
        edge: Binding<FullScreenToolbarEdge> = .constant(.top),
        position: Binding<Double>,
        measured: ((CGRect) -> Void)? = nil,
        onDragStart: (() -> Void)? = nil,
        @ViewBuilder content: @escaping (FullScreenToolbarEdge) -> Content
    ) {
        self.pinned = pinned
        self.reduceTransparency = reduceTransparency
        self._edge = edge
        self._position = position
        self.measured = measured
        self.onDragStart = onDragStart
        self.content = content
    }

    init(
        pinned: Bool,
        reduceTransparency: Bool,
        position: Binding<Double>,
        measured: ((CGRect) -> Void)? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.init(
            pinned: pinned,
            reduceTransparency: reduceTransparency,
            edge: .constant(.top),
            position: position,
            measured: measured,
            onDragStart: nil,
            content: { _ in content() }
        )
    }

    private var activeEdge: FullScreenToolbarEdge { dragPreview?.edge ?? edge }
    private var activePosition: Double { dragPreview?.position ?? position }

    private func estimatedSize(for targetEdge: FullScreenToolbarEdge) -> CGSize {
        if targetEdge.isVertical {
            if verticalBarSize != .zero { return verticalBarSize }
            return CGSize(width: 58, height: 340)
        } else {
            if horizontalBarSize != .zero { return horizontalBarSize }
            return CGSize(width: 520, height: FullScreenToolbarReveal.toolbarHeight)
        }
    }

    var body: some View {
        GeometryReader { geometry in
            let currentSize = estimatedSize(for: activeEdge)
            let effectivePosition = pinned ? activePosition : (activeEdge == .top ? 0.5 : activePosition)
            let origin = FullScreenToolbarDockLayout.origin(
                edge: activeEdge,
                position: effectivePosition,
                pinned: pinned,
                container: geometry.size,
                barSize: currentSize
            )
            FullScreenToolbar(reduceTransparency: reduceTransparency, pinned: pinned, edge: activeEdge) {
                if pinned { handle(container: geometry.size) }
                content(activeEdge)
            }
            .onGeometryChange(for: CGSize.self, of: { $0.size }) { size in
                if activeEdge.isVertical {
                    verticalBarSize = size
                } else {
                    horizontalBarSize = size
                }
            }
            .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { measured?($0) }
            .padding(.leading, origin.x)
            .padding(.top, origin.y)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .animation(.snappy(duration: 0.16), value: activeEdge)
        }
    }

    private func handle(container: CGSize) -> some View {
        let title = QuietDeskText.text("拖动全屏工具条以贴合上/下/左/右边缘（左右自动竖直显示）")
        return Image(systemName: "line.3.horizontal")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(DeskPalette.secondary)
            .frame(
                width: activeEdge.isVertical ? 32 : 24,
                height: activeEdge.isVertical ? 22 : FullScreenToolbarReveal.toolbarHeight
            )
            .contentShape(Rectangle())
            .overlay {
                ToolbarDragHandleTarget(
                    onBegin: {
                        onDragStart?()
                    },
                    onDrag: { pointer, translation in
                        let startEdge = dragPreview?.startEdge ?? edge
                        let startPos = dragPreview?.startPosition ?? FullScreenToolbarDockLayout.clampedPosition(position)
                        let currentActive = dragPreview?.edge ?? startEdge
                        let next = FullScreenToolbarDockLayout.dragPlacement(
                            pointer: pointer,
                            translation: translation,
                            in: container,
                            startEdge: startEdge,
                            startPosition: startPos,
                            activeEdge: currentActive,
                            barSizeForTarget: { estimatedSize(for: $0) }
                        )
                        dragPreview = DragPreview(
                            startEdge: startEdge,
                            startPosition: startPos,
                            edge: next.edge,
                            position: next.position
                        )
                    },
                    onEnd: { pointer, translation in
                        let startEdge = dragPreview?.startEdge ?? edge
                        let startPos = dragPreview?.startPosition ?? FullScreenToolbarDockLayout.clampedPosition(position)
                        let currentActive = dragPreview?.edge ?? startEdge
                        let final = FullScreenToolbarDockLayout.dragPlacement(
                            pointer: pointer,
                            translation: translation,
                            in: container,
                            startEdge: startEdge,
                            startPosition: startPos,
                            activeEdge: currentActive,
                            barSizeForTarget: { estimatedSize(for: $0) }
                        )
                        edge = final.edge
                        position = final.position
                        dragPreview = nil
                    },
                    onCancel: {
                        dragPreview = nil
                    }
                )
            }
            .help(title)
            .accessibilityLabel(title)
            .accessibilityAdjustableAction { direction in
                let step = direction == .increment ? 0.1 : -0.1
                position = FullScreenToolbarDockLayout.clampedPosition(position + step)
            }
            .contextMenu {
                Section("贴合边缘") {
                    ForEach(FullScreenToolbarEdge.allCases, id: \.self) { candidate in
                        Button {
                            edge = candidate
                            position = 0.5
                        } label: {
                            if edge == candidate {
                                Label(candidate.title, systemImage: "checkmark")
                            } else {
                                Text(candidate.title)
                            }
                        }
                    }
                }
                Divider()
                Button(QuietDeskText.text("恢复居中位置")) { position = 0.5 }
                    .disabled(position == 0.5)
            }
    }
}

private struct ToolbarDragHandleTarget: NSViewRepresentable {
    let onBegin: () -> Void
    let onDrag: (CGPoint, CGSize) -> Void
    let onEnd: (CGPoint, CGSize) -> Void
    let onCancel: () -> Void

    func makeNSView(context: Context) -> ToolbarDragHandleView { ToolbarDragHandleView() }
    func updateNSView(_ view: ToolbarDragHandleView, context: Context) {
        view.onBegin = onBegin
        view.onDrag = onDrag
        view.onEnd = onEnd
        view.onCancel = onCancel
    }
}

/// AppKit drag handle for the full-screen toolbar: keeps mouse tracking alive across horizontal <-> vertical
/// orientation switches and edge snaps, and consumes pointer events on the handle without leaking to the canvas.
private final class ToolbarDragHandleView: NSView {
    var onBegin: (() -> Void)?
    var onDrag: ((CGPoint, CGSize) -> Void)?
    var onEnd: ((CGPoint, CGSize) -> Void)?
    var onCancel: (() -> Void)?
    private var startPoint: CGPoint?
    private var dragging = false
    private var resignObserver: NSObjectProtocol?

    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }

    override func viewDidMoveToWindow() {
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        resignObserver = nil
        guard let window else {
            startPoint = nil
            dragging = false
            return
        }
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.startPoint != nil else { return }
                self.startPoint = nil
                if self.dragging {
                    self.dragging = false
                    self.onCancel?()
                }
            }
        }
    }

    private func containerPoint(for event: NSEvent) -> CGPoint {
        guard let contentView = window?.contentView else { return .zero }
        let local = contentView.convert(event.locationInWindow, from: nil)
        return CGPoint(x: local.x, y: contentView.isFlipped ? local.y : contentView.bounds.height - local.y)
    }

    override func mouseDown(with event: NSEvent) {
        startPoint = containerPoint(for: event)
        dragging = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let startPoint else { return }
        let current = containerPoint(for: event)
        let translation = CGSize(width: current.x - startPoint.x, height: current.y - startPoint.y)
        if !dragging {
            guard hypot(translation.width, translation.height) >= 4 else { return }
            dragging = true
            onBegin?()
        }
        onDrag?(current, translation)
    }

    override func mouseUp(with event: NSEvent) {
        guard let startPoint else { return }
        let current = containerPoint(for: event)
        let translation = CGSize(width: current.x - startPoint.x, height: current.y - startPoint.y)
        self.startPoint = nil
        if dragging {
            dragging = false
            onEnd?(current, translation)
        }
    }

    deinit {
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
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
                .padding(.horizontal, iconOnly ? 7 : 9)
                .frame(minWidth: iconOnly ? 28 : nil, minHeight: 28, maxHeight: 28)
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
    var vertical = false

    var body: some View {
        if vertical {
            Rectangle()
                .fill(DeskPalette.hairline)
                .frame(width: 24, height: 1)
                .padding(.vertical, 3)
                .accessibilityHidden(true)
        } else {
            Rectangle()
                .fill(DeskPalette.hairline)
                .frame(width: 1, height: 16)
                .padding(.horizontal, 4)
                .accessibilityHidden(true)
        }
    }
}

struct FullScreenToolbarPinButton: View {
    @Binding var pinned: Bool

    var body: some View {
        FullScreenToolbarButton(
            title: pinned ? QuietDeskText.text("当前始终显示；点击改为贴边自动隐藏") : QuietDeskText.text("当前自动隐藏；点击设为全屏始终显示"),
            symbol: pinned ? "pin.fill" : "pin", selected: pinned, iconOnly: true
        ) { pinned.toggle() }
    }
}

struct FullScreenToolbarMetricPicker: View {
    let config: FullScreenToolbarMetricsConfig
    let onToggle: (FullScreenToolbarMetric, Bool) -> Void
    let onReset: () -> Void

    private let gridColumns = [
        GridItem(.flexible(), spacing: 8, alignment: .leading),
        GridItem(.flexible(), spacing: 8, alignment: .leading)
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(QuietDeskText.text("固定浮卡指标"))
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
            Text(QuietDeskText.text("仅显示有测量值的项目，最多 8 项。"))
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
                        Text(QuietDeskText.text(metric.title))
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

extension View {
    /// Styles a `Menu` as an item of the full-screen toolbar.
    func fullScreenToolbarMenu(compact: Bool = false) -> some View {
        menuStyle(.borderlessButton)
            .fixedSize()
            .padding(.horizontal, compact ? 4 : 7)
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
    var edge: FullScreenToolbarEdge = .top
    var position: Double = 0.5
    var toolbarLength: CGFloat = 0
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
            zone = FullScreenToolbarReveal.zone(
                point: point,
                containerSize: canvas.bounds.size,
                edge: edge,
                toolbarLength: toolbarLength,
                position: position
            )
        }
        sample(zone, buttonPressed: NSEvent.pressedMouseButtons != 0, now: SessionClock.uptime)
    }

    func sample(_ zone: FullScreenToolbarReveal.Zone, buttonPressed: Bool, now: TimeInterval) {
        if reveal.sample(zone, buttonPressed: buttonPressed, now: now) { revealed = reveal.revealed }
    }
}
