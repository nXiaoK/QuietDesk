#if os(iOS)
import SwiftUI

struct MobilePointerAids: View {
    @ObservedObject var session: MobileViewerSession
    let mapping: MobileStageMapping
    let landscape: Bool
    @Binding var expanded: Bool
    let virtualMouse: Bool
    let blocked: Bool
    @AppStorage("mobile.virtualMouse.anchorX") private var anchorX = 1.0
    @AppStorage("mobile.virtualMouse.anchorY") private var anchorY = 0.5
    @AppStorage("mobile.virtualMouse.tipX") private var savedX: Double = -1
    @AppStorage("mobile.virtualMouse.tipY") private var savedY: Double = -1

    private func expand(in size: CGSize) {
        guard !blocked, let controller = mapping.controller else { return }
        let bounds = MobileMouseGeometry.tipBounds(in: size)
        let initial: CGPoint
        if savedX >= 0 && savedY >= 0 {
            initial = CGPoint(x: size.width * savedX, y: size.height * savedY)
        } else {
            initial = CGPoint(x: bounds.maxX * anchorX, y: bounds.maxY * anchorY)
        }
        // Only an explicit expansion places the pointer. Rebuilding this view
        // after a menu, keyboard or background transition must never move it.
        controller.moveVirtualPointer(to: MobileMouseGeometry.bounded(initial, in: size), dragging: false)
        expanded = true
    }

    var body: some View {
        GeometryReader { geometry in
            let wheelY = geometry.size.height * (landscape ? 0.50 : 0.62)
            if session.touchMode == .directTouch && virtualMouse && expanded {
                MobileVirtualMouse(session: session, mapping: mapping, size: geometry.size, blocked: blocked) { point in
                    guard geometry.size.width > 1, geometry.size.height > 1 else { return }
                    savedX = min(1, max(0, point.x / geometry.size.width))
                    savedY = min(1, max(0, point.y / geometry.size.height))
                } close: {
                    expanded = false
                }
            } else {
                if session.touchMode == .trackpad {
                    HStack(spacing: 22) {
                        MobileMouseButton(session: session, button: 0, title: "鼠标左键")
                        MobileMouseButton(session: session, button: 1, title: "鼠标右键")
                    }
                    .position(x: geometry.size.width / 2, y: geometry.size.height - 46)
                    MobileMouseButton(session: session, button: 2, title: "鼠标中键")
                        .position(x: geometry.size.width - 77, y: wheelY)
                    MobilePointerWheel(session: session)
                        .position(x: geometry.size.width - 25, y: wheelY)
                } else if virtualMouse {
                    Button { expand(in: geometry.size) } label: {
                        Image(systemName: "computermouse.fill").font(.system(size: 20))
                            .frame(width: 34, height: 34)
                            .background(MobilePalette.Session.launcher, in: Circle())
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).accessibilityLabel("展开虚拟鼠标")
                    .accessibilityIdentifier("expandVirtualMouse")
                    .position(x: geometry.size.width - 25, y: wheelY)
                }
            }
        }
    }
}

struct MobilePointerGlyph: View {
    let button: Int
    let pressed: Bool

    var body: some View {
        Canvas { context, size in
            let body = CGRect(x: (size.width - 22) / 2, y: (size.height - 30) / 2, width: 22, height: 30)
            context.fill(Path(roundedRect: body, cornerRadius: 11), with: .color(MobilePalette.Session.pointerGlyph))
            if button == 2 {
                context.fill(Path(roundedRect: CGRect(x: body.midX - 1, y: body.minY + 3, width: 2, height: 8),
                                  cornerRadius: 1), with: .color(MobilePalette.Session.accent))
            } else {
                var active = Path()
                active.addRect(CGRect(x: button == 0 ? body.minX : body.midX, y: body.minY,
                                      width: 11, height: 9))
                context.clip(to: Path(roundedRect: body, cornerRadius: 11))
                context.fill(active, with: .color(MobilePalette.Session.accent))
            }
        }
        .frame(width: button == 2 ? 46 : 52, height: button == 2 ? 46 : 52)
        .background(pressed ? Color.black.opacity(0.78) : MobilePalette.Session.pointerDisc, in: Circle())
        .overlay {
            if pressed { Circle().stroke(MobilePalette.Session.accent.opacity(0.8), lineWidth: 1.5) }
        }
    }
}

private struct MobileVirtualMouse: View {
    let session: MobileViewerSession
    @ObservedObject var mapping: MobileStageMapping
    let size: CGSize
    let blocked: Bool
    let savePosition: (CGPoint) -> Void
    let close: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var motion: MobileMouseDrag?
    @State private var edgeTask: Task<Void, Never>?
    @State private var touchingHandle = false
    @State private var dragged = false
    @State private var taps = MobileTouchTapHistory()
    @State private var interrupted = false
    @State private var wheelStartY: CGFloat = 0
    @State private var movingBody = false
    @State private var button: (side: Int, clicks: Int)?
    @State private var wheelPressed = false
    @State private var wheel = MobileWheelPosition()
    @State private var leftTapRegion = false
    @State private var wheelTask: Task<Void, Never>?
    @GestureState private var touching = false
    private let width = MobileMouseGeometry.shell.width
    private let height = MobileMouseGeometry.shell.height

    private var corner: CGPoint {
        MobileMouseGeometry.corner(for: mapping.mouseTip ?? .zero, in: size)
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            mouse
                .offset(y: wheelPressed ? -min(31, corner.y) : 0)
                .frame(width: width, height: height)
                .scaleEffect(!reduceMotion && (movingBody || button != nil) ? 1.015 : 1)
                .shadow(color: .black.opacity(movingBody ? 0.45 : 0.18), radius: movingBody ? 10 : 3, y: movingBody ? 5 : 1)
                .contentShape(RoundedRectangle(cornerRadius: 36))
                .gesture(drag)
                .position(x: corner.x + width / 2, y: corner.y + height / 2)
                .accessibilityLabel("虚拟鼠标")
                .accessibilityIdentifier("virtualMouse")
                .accessibilityAction(named: Text("虚拟鼠标左键")) { session.click(button: 0) }
                .accessibilityAction(named: Text("虚拟鼠标右键")) { session.click(button: 1) }
                .accessibilityAction(named: Text("虚拟鼠标中键")) { session.click(button: 2) }
                .accessibilityAction(named: Text("滚轮向上")) { session.sendScroll(deltaX: 0, deltaY: 48) }
                .accessibilityAction(named: Text("滚轮向下")) { session.sendScroll(deltaX: 0, deltaY: -48) }
                .accessibilityAction(named: Text("滚轮向左")) { session.sendScroll(deltaX: 48, deltaY: 0) }
                .accessibilityAction(named: Text("滚轮向右")) { session.sendScroll(deltaX: -48, deltaY: 0) }
            Button { release(); close() } label: {
                Image(systemName: "xmark").font(.system(size: 16, weight: .medium))
                    .frame(width: 25, height: 25)
                    .background(.black.opacity(0.45), in: Circle())
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("收起虚拟鼠标")
            .opacity(wheelPressed ? 0 : 1)
            .allowsHitTesting(!wheelPressed)
            .position(MobileMouseGeometry.closeCenter(for: corner, in: size))
        }
        .coordinateSpace(name: "virtualMouseStage")
        .opacity(mapping.mouseTip == nil ? 0 : 1)
        .allowsHitTesting(!blocked && mapping.mouseTip != nil)
        .onChange(of: size) { _, _ in interrupt() }
        .onChange(of: blocked) { _, blocked in if blocked { interrupt() } }
        .onChange(of: touching) { _, active in
            if !active {
                if motion != nil { taps.reset() }
                release()
                interrupted = false
            }
        }
        .onDisappear { release() }
    }

    private var mouse: some View {
        Canvas { context, _ in
            if wheelPressed {
                drawWheel(&context)
                return
            }
            let rect = CGRect(x: 1, y: 1, width: width - 2, height: height - 2)
            let shape = UnevenRoundedRectangle(topLeadingRadius: 36, bottomLeadingRadius: 42,
                                               bottomTrailingRadius: 42, topTrailingRadius: 36).path(in: rect)
            context.fill(shape, with: .color(MobilePalette.Session.mouseFill))
            if movingBody {
                var highlight = context
                highlight.clip(to: shape)
                highlight.fill(Path(CGRect(x: 0, y: height * 0.56, width: width, height: height * 0.44)),
                               with: .color(MobilePalette.Session.accent.opacity(0.52)))
            }
            if let button {
                var highlight = context
                highlight.clip(to: shape)
                highlight.fill(Path(CGRect(x: button.side == 0 ? 0 : width / 2, y: 0,
                                           width: width / 2, height: height * 0.56)),
                               with: .color(MobilePalette.Session.accent.opacity(0.52)))
            }
            context.stroke(shape, with: .color(MobilePalette.Session.mouseLine), lineWidth: 2)
            var divider = Path()
            divider.move(to: CGPoint(x: 1, y: height * 0.56))
            divider.addLine(to: CGPoint(x: width - 1, y: height * 0.56))
            divider.move(to: CGPoint(x: width / 2, y: 1))
            divider.addLine(to: CGPoint(x: width / 2, y: height * 0.56))
            context.stroke(divider, with: .color(MobilePalette.Session.mouseLine), lineWidth: 2)
            for (index, box) in [CGRect(x: width / 2 - 13, y: 6, width: 26, height: 33),
                                 CGRect(x: width / 2 - 12, y: height * 0.56 - 12, width: 24, height: 24)].enumerated() {
                let path = Path(roundedRect: box, cornerRadius: 8)
                let active = index == 1 && touchingHandle
                context.fill(path, with: .color(active ? MobilePalette.Session.accent : MobilePalette.Session.mouseFill))
                context.stroke(path, with: .color(MobilePalette.Session.mouseLine), lineWidth: 2)
            }
            triangle(&context, y: 16, up: true)
            triangle(&context, y: 29, up: false)
            var lines = Path()
            for y in [height * 0.56 - 5, height * 0.56, height * 0.56 + 5] {
                lines.move(to: CGPoint(x: width / 2 - 6, y: y))
                lines.addLine(to: CGPoint(x: width / 2 + 6, y: y))
            }
            context.stroke(lines, with: .color(MobilePalette.Session.mouseLine), lineWidth: 2)
        }
    }

    private func triangle(_ context: inout GraphicsContext, y: CGFloat, up: Bool) {
        var path = Path()
        path.move(to: CGPoint(x: width / 2, y: y + (up ? -3 : 3)))
        path.addLine(to: CGPoint(x: width / 2 - 5, y: y + (up ? 3 : -3)))
        path.addLine(to: CGPoint(x: width / 2 + 5, y: y + (up ? 3 : -3)))
        path.closeSubpath()
        context.fill(path, with: .color(MobilePalette.Session.mouseLine))
    }

    private func drawWheel(_ context: inout GraphicsContext) {
        context.translateBy(x: width / 2, y: 55)
        let vertical = Path(roundedRect: CGRect(x: -17, y: -54, width: 34, height: 108), cornerRadius: 7)
        let horizontal = Path(roundedRect: CGRect(x: -54, y: -17, width: 108, height: 34), cornerRadius: 7)
        let cross = vertical.union(horizontal)
        context.fill(cross, with: .color(.black.opacity(0.56)))
        context.stroke(cross, with: .color(.white.opacity(0.9)), lineWidth: 1.5)
        var arrow = Path()
        arrow.move(to: CGPoint(x: 0, y: -46))
        arrow.addLine(to: CGPoint(x: -3, y: -41))
        arrow.addLine(to: CGPoint(x: 3, y: -41))
        arrow.closeSubpath()
        var direction = context
        for _ in 0..<4 {
            direction.stroke(arrow, with: .color(.white.opacity(0.60)), lineWidth: 1)
            direction.rotate(by: .degrees(90))
        }
        let dot = Path(ellipseIn: CGRect(x: wheel.offset.width - 13, y: wheel.offset.height - 13, width: 26, height: 26))
        context.fill(dot, with: .color(MobilePalette.Session.accent))
        context.stroke(dot, with: .color(.white), lineWidth: 2.5)
    }

    private var drag: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named("virtualMouseStage"))
            .updating($touching) { _, active, _ in active = true }
            .onChanged { value in
                guard !interrupted, !blocked, let tip = mapping.controller?.mouseTip else { return }
                if motion != nil && !session.drivingVirtualMouse { interrupt(); return }
                if motion == nil {
                    motion = MobileMouseDrag()
                    session.drivingVirtualMouse = true
                    let x = value.startLocation.x - corner.x
                    let y = value.startLocation.y - corner.y
                    if abs(x - width / 2) < 16 && y < 43 {
                        taps.reset()
                        wheelStartY = y
                        wheelPressed = true
                    } else if abs(x - width / 2) < 13 && abs(y - height * 0.56) < 12 {
                        touchingHandle = true
                        mapping.controller?.setMovingHandle(true)
                    } else if y < height * 0.56 {
                        let side = x < width / 2 ? 0 : 1
                        let clicks = registerClick(side)
                        button = (side, clicks)
                        session.setMouseDown(true, button: side, clicks: clicks)
                    } else {
                        taps.reset()
                        movingBody = true
                    }
                    return
                }
                if wheelPressed {
                    let distance = hypot(value.translation.width, value.translation.height)
                    if distance > 5 { leftTapRegion = true }
                    let next = MobileWheelPosition(value.translation)
                    let reverse = wheel.delta.width * next.delta.width + wheel.delta.height * next.delta.height <= 0
                    wheel = next
                    if next.delta == .zero || reverse {
                        wheelTask?.cancel()
                        wheelTask = nil
                    }
                    if next.delta != .zero && wheelTask == nil { beginWheel() }
                    return
                }
                if !dragged && (touchingHandle || button != nil) {
                    // Finger jitter while pressing a button must not turn a click into a drag.
                    guard hypot(value.translation.width, value.translation.height) > 5 else { return }
                    dragged = true
                    taps.reset()
                }
                if let delta = motion?.advance(to: value.translation, tip: tip, in: size) {
                    mapping.move(by: delta, dragging: button != nil)
                    updateEdgeMotion()
                }
            }
            .onEnded { value in
                guard !interrupted, !blocked, motion != nil, session.drivingVirtualMouse else { release(); return }
                let isTap = hypot(value.translation.width, value.translation.height) <= 5
                if wheelPressed && !leftTapRegion && isTap {
                    session.sendScroll(deltaX: 0, deltaY: wheelStartY < 22 ? 48 : -48)
                } else if touchingHandle && !dragged && isTap {
                    session.click(button: 2, clicks: registerClick(2))
                } else if !wheelPressed, !isTap, let tip = mapping.controller?.mouseTip,
                          let delta = motion?.advance(to: value.translation, tip: tip, in: size) {
                    taps.reset()
                    mapping.move(by: delta, dragging: button != nil)
                }
                if let point = mapping.controller?.restingMouseTip { savePosition(point) }
                release()
            }
    }

    private func registerClick(_ side: Int) -> Int {
        let location = CGPoint(x: session.localCursorX * Double(session.videoWidth),
                               y: session.localCursorY * Double(session.videoHeight))
        return taps.register(at: location, time: CACurrentMediaTime(), button: side)
    }

    private func updateEdgeMotion() {
        guard let motion, motion.edgeVelocity != .zero else {
            edgeTask?.cancel()
            edgeTask = nil
            return
        }
        guard edgeTask == nil else { return }
        edgeTask = Task { @MainActor in
            var last = CACurrentMediaTime()
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
                guard !Task.isCancelled, session.drivingVirtualMouse, let velocity = self.motion?.edgeVelocity else { return }
                let now = CACurrentMediaTime()
                let dt = min(0.04, now - last)
                last = now
                let step = CGSize(width: velocity.width * dt, height: velocity.height * dt)
                if !mapping.move(by: step, dragging: button != nil) {
                    edgeTask = nil
                    return
                }
            }
        }
    }

    private func beginWheel() {
        sendWheel()
        wheelTask = Task { @MainActor in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(90)) } catch { return }
                guard !Task.isCancelled, wheelPressed, session.drivingVirtualMouse, session.effectiveCanControl else { return }
                sendWheel()
            }
        }
    }

    private func sendWheel() {
        guard wheel.delta != .zero else { return }
        session.sendScroll(deltaX: Double(wheel.delta.width), deltaY: Double(wheel.delta.height))
    }

    private func interrupt() {
        interrupted = touching
        taps.reset()
        release()
    }

    private func release() {
        edgeTask?.cancel()
        edgeTask = nil
        wheelTask?.cancel()
        wheelTask = nil
        if let button, session.drivingVirtualMouse {
            session.setMouseDown(false, button: button.side, clicks: button.clicks)
        }
        button = nil
        motion = nil
        session.drivingVirtualMouse = false
        if touchingHandle { mapping.controller?.setMovingHandle(false) }
        touchingHandle = false
        dragged = false
        movingBody = false
        wheelPressed = false
        wheel = MobileWheelPosition()
        leftTapRegion = false
    }
}

private struct MobilePointerWheel: View {
    let session: MobileViewerSession
    @State private var displacement: CGFloat = 0
    @State private var task: Task<Void, Never>?
    @State private var started = false
    @GestureState private var touching = false

    var body: some View {
        ZStack {
            Capsule().fill(MobilePalette.Session.pointerDisc).frame(width: 30, height: 118)
            VStack(spacing: 0) {
                Image(systemName: "triangle.fill").font(.system(size: 9))
                Circle().frame(width: 4, height: 4)
                Image(systemName: "triangle.fill").rotationEffect(.degrees(180)).font(.system(size: 9))
            }
            .foregroundStyle(MobilePalette.Session.accent)
            .frame(width: 28, height: 40)
            .background(MobilePalette.Session.wheelThumb, in: RoundedRectangle(cornerRadius: 8))
            .offset(y: displacement)
        }
        .frame(width: 48, height: 118)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0).updating($touching) { _, active, _ in active = true }
            .onChanged { value in
                if !started {
                    started = true
                    if value.startLocation.y < 39 {
                        session.sendScroll(deltaX: 0, deltaY: 48)
                    } else if value.startLocation.y > 79 {
                        session.sendScroll(deltaX: 0, deltaY: -48)
                    } else {
                        task = Task { @MainActor in
                            while !Task.isCancelled {
                                if abs(displacement) > 3 {
                                    session.sendScroll(deltaX: 0, deltaY: -Double(displacement) * 2)
                                }
                                try? await Task.sleep(for: .milliseconds(90))
                            }
                        }
                    }
                }
                if task != nil { displacement = max(-39, min(39, value.translation.height)) }
            }
            .onEnded { _ in reset() })
        .onChange(of: touching) { _, value in if !value { reset() } }
        .onDisappear { reset() }
        .accessibilityLabel("鼠标滚轮")
        .accessibilityIdentifier("pointerWheel")
    }

    private func reset() {
        task?.cancel()
        task = nil
        started = false
        displacement = 0
    }
}
#endif
