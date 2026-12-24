#if os(iOS)
import QuietDeskCore
import SwiftUI

struct SessionCard<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 0) { content }
            .frame(maxWidth: .infinity)
            .background(MobilePalette.Session.card, in: RoundedRectangle(cornerRadius: 12))
    }
}

struct SessionRow: View {
    @ScaledMetric(relativeTo: .body) private var labelSize: CGFloat = 15
    @ScaledMetric(relativeTo: .footnote) private var valueSize: CGFloat = 12
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let title: String
    var symbol: String? = nil
    var value: String? = nil
    var chevron = false
    var action: (() -> Void)? = nil

    var body: some View {
        Group {
            if let action {
                Button(action: action) { content }
                    .buttonStyle(.plain)
            } else {
                content
            }
        }
    }

    private var content: some View {
        HStack(spacing: 16) {
            if let symbol {
                Image(systemName: symbol).font(.system(size: 19))
                    .frame(width: 20).accessibilityHidden(true)
            }
            let layout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                : AnyLayout(HStackLayout(spacing: 12))
            layout {
                Text(QuietDeskText.text(title)).font(.system(size: labelSize))
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let value {
                    Text(QuietDeskText.text(value)).font(.system(size: valueSize))
                        .foregroundStyle(MobilePalette.Session.secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
            if chevron {
                Image(systemName: "chevron.right")
                    .foregroundStyle(MobilePalette.Session.chevron)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }
}

struct SessionDivider: View {
    @Environment(\.displayScale) private var scale

    var body: some View {
        MobilePalette.Session.divider.frame(height: 1 / scale).padding(.horizontal, 18)
    }
}

struct SessionQuickActions: View {
    let actions: [SessionTile]
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var leading: String?
    private let spacing: CGFloat = 8

    private var columns: Int {
        if typeSize >= .accessibility3 { return 1 }
        if typeSize.isAccessibilitySize { return 2 }
        return typeSize >= .xxLarge ? 3 : 4
    }

    var body: some View {
        VStack(spacing: 7) {
            ScrollView(.horizontal) {
                HStack(spacing: spacing) {
                    ForEach(actions, id: \.title) { tile in
                        tile.containerRelativeFrame(.horizontal, count: columns, span: 1, spacing: spacing)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollIndicators(.hidden)
            .scrollTargetBehavior(.viewAligned)
            .scrollPosition(id: $leading, anchor: .leading)
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            if actions.count > columns {
                let index = min(actions.count - columns, actions.firstIndex { $0.title == leading } ?? 0)
                let unit = CGFloat(48) / CGFloat(actions.count)
                Capsule().fill(MobilePalette.Session.pageDotOff).frame(width: 48, height: 3)
                    .overlay(alignment: .leading) {
                        Capsule().fill(MobilePalette.Session.pageDotOn)
                            .frame(width: unit * CGFloat(columns))
                            .offset(x: unit * CGFloat(index))
                    }
                    .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(QuietDeskText.text("快捷操作"))
    }
}

struct SessionTile: View {
    @ScaledMetric(relativeTo: .footnote) private var labelSize: CGFloat = 12
    let title: String
    let symbol: String
    var selected = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: symbol).font(.system(size: 21)).frame(height: 24).accessibilityHidden(true)
                Text(QuietDeskText.text(title)).font(.system(size: labelSize))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: max(68, labelSize * 2.5 + 42))
            .background(selected ? MobilePalette.Session.accent : MobilePalette.Session.card,
                        in: RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct SessionSegments: View {
    @Namespace private var indicator
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .body) private var labelSize: CGFloat = 15
    @ScaledMetric(relativeTo: .footnote) private var detailSize: CGFloat = 11
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let labels: [String]
    let selected: Int
    var height: CGFloat = 46
    let choose: (Int) -> Void

    var body: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 3)) : AnyLayout(HStackLayout(spacing: 0))
        layout {
            ForEach(labels.indices, id: \.self) { index in
                Button { choose(index) } label: {
                    VStack(spacing: 3) {
                        let parts = QuietDeskText.text(labels[index]).split(separator: "\n", maxSplits: 1)
                        Text(parts.first.map(String.init) ?? "")
                            .font(.system(size: labelSize)).fixedSize(horizontal: false, vertical: true)
                        if parts.count > 1 {
                            Text(String(parts[1])).font(.system(size: detailSize))
                        }
                        Color.clear.frame(width: 12, height: 3).accessibilityHidden(true)
                    }
                    .multilineTextAlignment(.center)
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity, minHeight: height)
                    .foregroundStyle(index == selected ? MobilePalette.Session.label : MobilePalette.Session.segmentIdle)
                    .background {
                        if index == selected {
                            RoundedRectangle(cornerRadius: 8).fill(MobilePalette.Session.accent)
                                .overlay(alignment: .bottom) {
                                    Capsule().fill(.white).frame(width: 12, height: 3)
                                        .padding(.bottom, 5)
                                }
                                .matchedGeometryEffect(id: "selection", in: indicator)
                                .accessibilityHidden(true)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier(labels[index])
                .accessibilityAddTraits(index == selected ? .isSelected : [])
            }
        }
        .padding(3)
        .background(MobilePalette.Session.segmentTrack, in: RoundedRectangle(cornerRadius: 8))
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.24), value: selected)
    }
}

struct SessionSwitchRow: View {
    @ScaledMetric(relativeTo: .body) private var labelSize: CGFloat = 15
    @ScaledMetric(relativeTo: .footnote) private var subtitleSize: CGFloat = 12
    let title: String
    var subtitle: String? = nil
    @Binding var value: Bool
    var disabled = false

    var body: some View {
        Toggle(isOn: $value) {
            VStack(alignment: .leading, spacing: 2) {
                Text(QuietDeskText.text(title)).font(.system(size: labelSize))
                    .foregroundStyle(disabled ? MobilePalette.Session.secondary : MobilePalette.Session.label)
                    .fixedSize(horizontal: false, vertical: true)
                if let subtitle {
                    Text(QuietDeskText.text(subtitle)).font(.system(size: subtitleSize))
                        .foregroundStyle(MobilePalette.Session.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .toggleStyle(.switch)
        .tint(MobilePalette.Session.accent)
        .disabled(disabled)
        .opacity(disabled ? 0.65 : 1)
        .accessibilityIdentifier(title)
        .padding(.horizontal, 14)
        .padding(.vertical, subtitle == nil ? 0 : 8)
        .frame(minHeight: 44)
    }
}

struct SessionRadioRow: View {
    @ScaledMetric(relativeTo: .body) private var labelSize: CGFloat = 15
    let title: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                ZStack {
                    Circle().stroke(selected ? MobilePalette.Session.accent : MobilePalette.Session.chevron, lineWidth: 2)
                    if selected { Circle().fill(MobilePalette.Session.accent).padding(5) }
                }
                .frame(width: 22, height: 22).accessibilityHidden(true)
                Text(QuietDeskText.text(title)).font(.system(size: labelSize)).frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct SessionBitrateSlider: View {
    let values: [Int]
    let current: Int
    @Binding var index: Double
    @Binding var editing: Bool
    let choose: (Int) -> Void
    @GestureState private var interacting = false

    var body: some View {
        GeometryReader { geometry in
            let width = max(1, geometry.size.width - 20)
            let x = width * CGFloat(index / Double(values.count - 1))
            ZStack(alignment: .leading) {
                Capsule().fill(MobilePalette.Session.switchOff).frame(height: 4)
                Capsule().fill(MobilePalette.Session.accent).frame(width: x + 10, height: 4)
                Circle().fill(MobilePalette.Session.accent).frame(width: 20, height: 20).offset(x: x)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .updating($interacting) { _, value, _ in value = true }
                .onChanged { gesture in
                    editing = true
                    let fraction = min(1, max(0, (gesture.location.x - 10) / width))
                    index = (Double(fraction) * Double(values.count - 1)).rounded()
                }
                .onEnded { _ in
                    editing = false
                    choose(values[Int(index)])
                })
        }
        .frame(height: 44)
        .onChange(of: interacting) { _, active in if !active { editing = false } }
        .accessibilityLabel(QuietDeskText.text("自定义码率"))
        .accessibilityValue("\(editing ? values[Int(index)] : current) Mbps")
        .accessibilityIdentifier("自定义码率")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: index = min(Double(values.count - 1), index + 1)
            case .decrement: index = max(0, index - 1)
            @unknown default: return
            }
            choose(values[Int(index)])
        }
    }
}

/// Retain a normalized location across rotation. All distances are local points.
struct SessionWindowPlacement {
    var anchor = CGPoint(x: 1, y: 0.86)
    var width: CGFloat = 278

    func rect(in size: CGSize, aspect: CGFloat, delta: CGSize = .zero, scale: CGFloat = 1) -> CGRect {
        let inset = min(12, max(0, min(size.width, size.height) / 10))
        let ratio = min(2.2, max(0.85, aspect))
        let room = CGSize(width: max(0, size.width - inset * 2), height: max(0, size.height - inset * 2))
        let limit = min(room.width, room.height * ratio, 600)
        let w = min(limit, max(188, width * scale))
        let h = w / ratio
        let x = min(room.width - w, max(0, (room.width - w) * anchor.x + delta.width))
        let y = min(room.height - h, max(0, (room.height - h) * anchor.y + delta.height))
        return CGRect(x: inset + x, y: inset + y, width: w, height: h)
    }

    mutating func commit(_ rect: CGRect, in size: CGSize) {
        let inset = min(12, max(0, min(size.width, size.height) / 10))
        let dx = size.width - rect.width - 2 * inset
        let dy = size.height - rect.height - 2 * inset
        if dx > 1 { anchor.x = min(1, max(0, (rect.minX - inset) / dx)) }
        if dy > 1 { anchor.y = min(1, max(0, (rect.minY - inset) / dy)) }
        width = rect.width
    }
}

/// The device page contains live values from the current viewer, with no new dial or audio client.
struct SessionDevicePage: View {
    @ObservedObject var session: MobileViewerSession
    let title: String
    let restore: () -> Void
    let disconnect: () -> Void
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Label("当前设备", systemImage: "desktopcomputer")
                    .font(.headline).foregroundStyle(MobilePalette.Session.secondary)
                Text(title).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                SessionCard {
                    SessionRow(title: "远程桌面", value: "小窗观看中")
                    SessionDivider()
                    SessionRow(title: "画面尺寸", value: "\(session.videoWidth) × \(session.videoHeight)")
                    SessionDivider()
                    SessionRow(title: "线路", value: session.mediaPathLabel)
                    if let delay = session.roundTripMilliseconds {
                        SessionDivider()
                        SessionRow(title: "往返延迟", value: String(format: "%.0f ms", delay))
                    }
                    if session.sessionEffects.privacy {
                        SessionDivider()
                        SessionRow(title: "隐私黑屏", value: "已开启")
                    }
                    if let label = session.sessionTools.recordingState.label {
                        SessionDivider()
                        SessionRow(title: "本地录制", value: label)
                    }
                }
                Text("拖动小窗移动位置，双指缩放。小窗内的操作不会发送到电脑。")
                    .font(.subheadline).foregroundStyle(MobilePalette.Session.secondary)
                HStack {
                    Button("返回全屏", action: restore).buttonStyle(.borderedProminent)
                    Button("结束远控", role: .destructive, action: disconnect).buttonStyle(.bordered)
                }
                .controlSize(.large)
            }
            .frame(maxWidth: 610, alignment: .leading)
            .padding(20).padding(.bottom, 220).frame(maxWidth: .infinity)
        }
        .background(MobilePalette.Session.bg)
    }
}

struct SessionWindowGestures: View {
    @Binding var placement: SessionWindowPlacement
    let size: CGSize
    let aspect: CGFloat
    let restore: () -> Void
    let disconnect: () -> Void
    @State private var initial: SessionWindowPlacement?
    @State private var drag = CGSize.zero
    @State private var zoom: CGFloat = 1

    private func move(delta: CGSize?, scale: CGFloat?) {
        if initial == nil {
            var start = placement
            start.commit(placement.rect(in: size, aspect: aspect), in: size)
            initial = start
        }
        if let delta { drag = delta }
        if let scale { zoom = scale }
        guard let initial else { return }
        placement.commit(initial.rect(in: size, aspect: aspect, delta: drag, scale: zoom), in: size)
    }

    private func end() {
        initial = nil
        drag = .zero
        zoom = 1
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color.clear.contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .global)
                    .simultaneously(with: MagnifyGesture())
                    .onChanged { move(delta: $0.first?.translation, scale: $0.second?.magnification) }
                    .onEnded { _ in end() })
                .onTapGesture(count: 2, perform: restore)
                .accessibilityLabel("桌面小窗，仅观看")
                .accessibilityAdjustableAction { direction in
                    move(delta: nil, scale: direction == .increment ? 1.15 : 0.85)
                    end()
                }
            HStack {
                Button(action: restore) {
                    Image(systemName: "arrow.up.left.and.arrow.down.right").frame(width: 44, height: 44)
                }.accessibilityLabel("返回全屏")
                Spacer()
                Button(action: disconnect) {
                    Image(systemName: "xmark").frame(width: 44, height: 44)
                }.accessibilityLabel("结束远控")
            }
            .foregroundStyle(.white).font(.headline).buttonStyle(.plain)
            .background(LinearGradient(colors: [.black.opacity(0.8), .clear], startPoint: .top, endPoint: .bottom))
        }
        .onChange(of: size) { _, _ in end() }
    }
}

struct SessionNotices {
    enum Kind: Int { case cellular, privacy, message }
    struct Notice: Identifiable {
        let id = UUID()
        let kind: Kind
        let text: String
        let color: Color
        let seconds: Double
    }
    private(set) var pending: [Notice] = []
    var current: Notice? { pending.first }

    mutating func add(_ kind: Kind, text: String, color: Color = MobilePalette.Session.label, seconds: Double) {
        guard !pending.contains(where: { $0.kind == kind && $0.text == text }) else { return }
        let insertion = pending.firstIndex { $0.kind.rawValue < kind.rawValue } ?? pending.count
        pending.insert(Notice(kind: kind, text: text, color: color, seconds: seconds), at: insertion)
        if pending.count > 8 { pending.removeLast() }
    }
    mutating func remove(_ kind: Kind) { pending.removeAll { $0.kind == kind } }
    mutating func finish(_ id: UUID) { if current?.id == id { pending.removeFirst() } }
}

struct SessionMessage: View {
    @ScaledMetric(relativeTo: .body) private var labelSize: CGFloat = 15
    let text: String
    let color: Color

    var body: some View {
        Text(text).font(.system(size: labelSize)).foregroundStyle(color)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(MobilePalette.Session.message, in: RoundedRectangle(cornerRadius: 10))
            .padding(.horizontal, 24)
            .accessibilityIdentifier("sessionMessage")
    }
}
#endif
