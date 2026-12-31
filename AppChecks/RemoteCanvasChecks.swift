import AppKit
import AVFoundation
import CoreVideo
import SwiftUI
import QuietDeskCore

private struct CanvasCheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

private final class CanvasLocked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func read() -> Value { lock.withLock { value } }
    func update(_ body: (inout Value) -> Void) { lock.withLock { body(&value) } }
}

private final class CanvasDecoderProbe: MediaCanvasDecoding, @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [(UInt32, (Result<CVPixelBuffer, Error>) -> Void)] = []
    private(set) var stopped = false
    var pendingCount: Int { lock.withLock { pending.count } }
    func decode(_ packet: VideoPacket, completion: @escaping (Result<CVPixelBuffer, Error>) -> Void) {
        lock.withLock { pending.append((packet.sequence, completion)) }
    }
    func stop() { lock.withLock { stopped = true } }
    func finish(_ sequence: UInt32, _ result: Result<CVPixelBuffer, Error>) {
        let callback = lock.withLock { () -> ((Result<CVPixelBuffer, Error>) -> Void)? in
            guard let index = pending.firstIndex(where: { $0.0 == sequence }) else { return nil }
            return pending.remove(at: index).1
        }
        callback?(result)
    }
}

private final class CanvasDisplayLayerProbe: AVSampleBufferDisplayLayer, @unchecked Sendable {
    var acceptsFrames = true
    private(set) var displayedImage: CVPixelBuffer?
    private(set) var displayedFormats: [CMFormatDescription] = []
    private(set) var removals = 0
    private var readyRequest: (DispatchQueue, @Sendable () -> Void)?
    override var isReadyForMoreMediaData: Bool { acceptsFrames }
    override func enqueue(_ sampleBuffer: CMSampleBuffer) {
        displayedImage = CMSampleBufferGetImageBuffer(sampleBuffer)
        if let format = CMSampleBufferGetFormatDescription(sampleBuffer) {
            displayedFormats.append(format)
        }
    }
    override func flush() {}
    override func flushAndRemoveImage() { removals += 1; displayedImage = nil }
    override func requestMediaDataWhenReady(on queue: DispatchQueue, using block: @escaping @Sendable () -> Void) {
        readyRequest = (queue, block)
    }
    override func stopRequestingMediaData() { readyRequest = nil }
    func becomeReady(callbacks: Int = 1) {
        acceptsFrames = true
        if let (queue, block) = readyRequest {
            readyRequest = nil
            queue.async { for _ in 0..<callbacks { block() } }
        }
    }
}

private func mediaFrame(stream: MediaStreamID, id: UInt64, keyFrame: Bool) throws -> MediaFrame {
    let packet = VideoPacket(sequence: UInt32(truncatingIfNeeded: id),
        sps: keyFrame ? Data([0x67, 0x64]) : Data(), pps: keyFrame ? Data([0x68]) : Data(),
        avcc: Data([0, 0, 0, 2, keyFrame ? 0x65 : 0x41, 0x88]))
    return try MediaFrame(header: .init(stream: stream, frameID: id, isIDR: keyFrame), packet: packet)
}

private func canvasPixel() throws -> CVPixelBuffer {
    var pixel: CVPixelBuffer?
    guard CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_32ARGB, nil, &pixel) == kCVReturnSuccess,
          let pixel else { throw CanvasCheckFailure("Could not create a synthetic pixel buffer") }
    return pixel
}

private func sdrVideoPixel(width: Int, height: Int, luma: UInt8) throws -> CVPixelBuffer {
    let frame = try decoderLikePixel(width: width, height: height, luma: luma)
    CVBufferSetAttachment(frame, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
    CVBufferSetAttachment(frame, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
    CVBufferSetAttachment(frame, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
    return frame
}

private func decoderLikePixel(width: Int, height: Int, luma: UInt8) throws -> CVPixelBuffer {
    var pixel: CVPixelBuffer?
    let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
    guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attributes, &pixel) == kCVReturnSuccess,
          let pixel else { throw CanvasCheckFailure("Could not create a synthetic NV12 frame") }
    CVPixelBufferLockBaseAddress(pixel, [])
    defer { CVPixelBufferUnlockBaseAddress(pixel, []) }
    for plane in 0..<2 {
        guard let base = CVPixelBufferGetBaseAddressOfPlane(pixel, plane) else { throw CanvasCheckFailure("Synthetic NV12 plane missing") }
        memset(base, plane == 0 ? Int32(luma) : 128, CVPixelBufferGetBytesPerRowOfPlane(pixel, plane) * CVPixelBufferGetHeightOfPlane(pixel, plane))
    }
    return pixel
}

@MainActor
private func canvasCursorPNG() throws -> Data {
    guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1, pixelsHigh: 1,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 4, bitsPerPixel: 32), let pixel = bitmap.bitmapData else {
        throw CanvasCheckFailure("Could not create a synthetic cursor bitmap")
    }
    pixel[0] = 42; pixel[1] = 84; pixel[2] = 126; pixel[3] = 255
    guard let png = bitmap.representation(using: .png, properties: [:]) else {
        throw CanvasCheckFailure("Could not encode the synthetic cursor bitmap")
    }
    return png
}

@MainActor
private func canvasCursorImage(_ png: Data) throws -> CursorImage {
    try CursorImage(png: png, pixelWidth: 1, pixelHeight: 1, logicalWidth: 8, logicalHeight: 6,
                    hotSpotX: 1, hotSpotY: 2)
}

private func corruptCursorPixels(_ png: Data) throws -> Data {
    var reader = ByteReader(Data(png.dropFirst(8)))
    var offset = 8
    while reader.remaining >= 12 {
        let length: UInt32 = try reader.take()
        let kind = try reader.bytes(4)
        guard Int(length) <= reader.remaining - 4 else { throw CanvasCheckFailure("Synthetic PNG chunk was truncated") }
        if kind == Data("IDAT".utf8), length > 0 {
            var corrupted = png
            corrupted.replaceSubrange((offset + 8)..<(offset + 8 + Int(length)), with: Data(repeating: 0xFF, count: Int(length)))
            return corrupted
        }
        try reader.skip(Int(length) + 4)
        offset += Int(length) + 12
    }
    throw CanvasCheckFailure("Synthetic PNG had no pixel data")
}

@MainActor
private func drainCanvasDisplay() {
    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.03))
}

@MainActor
private func prepareCanvasWindows(_ windows: NSWindow...) {
    // Finish attaching the real display layers before submitting the only
    // synthetic frame. An ordered window may still have a pending layout.
    for window in windows {
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
    }
    CATransaction.flush()
    drainCanvasDisplay()
}

@MainActor
private func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    guard condition() else { throw CanvasCheckFailure(message) }
}

@MainActor
private func nativeEvent(_ event: CGEvent, point: CGPoint) throws -> NSEvent {
    // Derive the Quartz-to-AppKit origin without requiring a screen or window.
    event.location = .zero
    guard let origin = NSEvent(cgEvent: event)?.locationInWindow else {
        throw CanvasCheckFailure("Could not bridge an event coordinate origin")
    }
    event.location = CGPoint(x: point.x, y: origin.y - point.y)
    guard let native = NSEvent(cgEvent: event) else { throw CanvasCheckFailure("Could not bridge a native event") }
    return native
}

@MainActor
private func wheel(units: CGScrollEventUnit, x: Int32, y: Int32,
                   point: CGPoint = CGPoint(x: 100, y: 150), phase: Int64 = 0, momentum: Int64 = 0) throws -> NSEvent {
    guard let event = CGEvent(scrollWheelEvent2Source: nil, units: units, wheelCount: 2,
                              wheel1: y, wheel2: x, wheel3: 0) else {
        throw CanvasCheckFailure("Could not construct a scroll event")
    }
    event.flags = .maskAlternate
    event.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
    event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum)
    return try nativeEvent(event, point: point)
}

@MainActor
private func mouse(_ type: CGEventType, button: CGMouseButton = .left,
                   point: CGPoint = CGPoint(x: 100, y: 150), clicks: Int64 = 2) throws -> NSEvent {
    guard let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: .zero,
                              mouseButton: button) else {
        throw CanvasCheckFailure("Could not construct a mouse event")
    }
    event.timestamp = 1_000_000_000
    event.flags = .maskAlternate
    event.setIntegerValueField(.mouseEventClickState, value: clicks)
    return try nativeEvent(event, point: point)
}

/// SwiftUI handles mouse events only in a window the window server shows. This one is shown far outside
/// every screen and cannot become key, so nothing appears on a display and no focus moves.
@MainActor
private final class OffscreenInteraction<Content: View> {
    let window: NSWindow
    let hosting: NSHostingView<Content>
    private var eventNumber = 0

    init(size: CGSize, content: Content) {
        window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        hosting = NSHostingView(rootView: content)
        window.contentView = hosting
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.orderFrontRegardless()
        settle()
    }

    func settle() {
        for _ in 0..<3 {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
            hosting.layoutSubtreeIfNeeded()
        }
    }

    /// `point` is in window coordinates, from the bottom-left corner.
    func send(_ type: NSEvent.EventType, at point: CGPoint) throws {
        eventNumber += 1
        guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                             timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                             context: nil, eventNumber: eventNumber, clickCount: 1,
                                             pressure: type == .leftMouseUp ? 0 : 1) else {
            throw CanvasCheckFailure("Could not create a pointer event")
        }
        window.sendEvent(event)
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.02))
    }

    func click(at point: CGPoint) throws {
        try send(.leftMouseDown, at: point)
        try send(.leftMouseUp, at: point)
        settle()
    }

    func close() { window.close() }
}

/// The remote picture with the full-screen toolbar over it, laid out the way the session window does.
private struct ToolbarRoutingFixture: View {
    @ObservedObject var controller: FullScreenToolbarController
    @State private var pinned = false
    @State private var position = 0.5
    let canvas: RemoteCanvas
    let size: CGSize
    let leaveFullScreen: () -> Void
    let canary: () -> Void
    let measured: (CGRect) -> Void

    var body: some View {
        CanvasView(canvas: canvas)
            .overlay(alignment: .top) {
                if controller.isVisible(pinned: pinned) {
                    FullScreenToolbarDock(pinned: pinned, reduceTransparency: false, position: $position, measured: measured) {
                        FullScreenToolbarButton(title: "退出全屏", symbol: "arrow.down.right.and.arrow.up.left", action: leaveFullScreen)
                        FullScreenToolbarDivider()
                        FullScreenToolbarButton(title: "断开", symbol: "stop.circle", destructive: true, action: {})
                        FullScreenToolbarPinButton(pinned: $pinned)
                    }
                }
            }
            .overlay(alignment: .bottomLeading) {
                Button(action: canary) { Color.clear.frame(width: 20, height: 20).contentShape(Rectangle()) }
                    .buttonStyle(.plain)
            }
            .frame(width: size.width, height: size.height)
    }
}

private struct PinnedToolbarMetricsFixture: View {
    @State private var position = 0.5
    let canvas: RemoteCanvas
    let size: CGSize
    let config: FullScreenToolbarMetricsConfig
    let canary: () -> Void
    let measured: (CGRect) -> Void
    let stripMeasured: (CGRect) -> Void

    var body: some View {
        CanvasView(canvas: canvas)
            .overlay(alignment: .top) {
                FullScreenToolbarDock(pinned: true, reduceTransparency: false, position: $position, measured: measured) {
                    FullScreenToolbarButton(title: "退出全屏", symbol: "arrow.down.right.and.arrow.up.left", action: {})
                    FullScreenToolbarDivider()
                    SessionLinkCapsule(link: .init(path: .mutual, node: "Synthetic Tokyo", rtt: 8),
                                       disconnected: "Offline", expanded: !config.enabled.isEmpty, action: {})
                        .frame(width: 235)
                    .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { stripMeasured($0) }
                    FullScreenToolbarDivider()
                    FullScreenToolbarButton(title: "断开", symbol: "stop.circle", destructive: true, action: {})
                }
            }
            .overlay(alignment: .bottomLeading) {
                Button(action: canary) { Color.clear.frame(width: 20, height: 20).contentShape(Rectangle()) }
                    .buttonStyle(.plain)
            }
            .frame(width: size.width, height: size.height)
    }
}

private struct FourEdgeDockFixture: View {
    final class StateBox: ObservableObject {
        @Published var edge: FullScreenToolbarEdge = .top
        @Published var position: Double = 0.5
    }

    @ObservedObject var state: StateBox
    let canvas: RemoteCanvas
    let size: CGSize
    let config: FullScreenToolbarMetricsConfig
    let onControls: () -> Void
    let onCanary: () -> Void
    let measuredBar: (CGRect) -> Void
    let measuredControls: (CGRect) -> Void
    let measuredMetrics: (CGRect) -> Void

    var body: some View {
        CanvasView(canvas: canvas)
            .overlay {
                FullScreenToolbarDock(
                    pinned: true,
                    reduceTransparency: false,
                    edge: $state.edge,
                    position: $state.position,
                    measured: measuredBar
                ) { activeEdge in
                    let isVertical = activeEdge.isVertical
                    SessionLinkCapsule(link: .init(path: .platform, node: "Synthetic", rtt: 12),
                                       disconnected: "Offline", vertical: isVertical, expanded: !config.enabled.isEmpty, action: {})
                    .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { measuredMetrics($0) }
                    FullScreenToolbarDivider(vertical: isVertical)
                    FullScreenToolbarButton(
                        title: "控制中心",
                        symbol: "slider.horizontal.3",
                        iconOnly: isVertical,
                        action: onControls
                    )
                    .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { measuredControls($0) }
                    FullScreenToolbarDivider(vertical: isVertical)
                    FullScreenToolbarButton(
                        title: "退出全屏",
                        symbol: "arrow.down.right.and.arrow.up.left",
                        iconOnly: isVertical,
                        action: {}
                    )
                }
            }
            .overlay(alignment: .bottomLeading) {
                Button(action: onCanary) { Color.clear.frame(width: 20, height: 20).contentShape(Rectangle()) }
                    .buttonStyle(.plain)
            }
            .frame(width: size.width, height: size.height)
    }
}

private struct WindowedChromeFixture: View {
    let canvas: RemoteCanvas
    let onSelectSecondDisplay: () -> Void
    let onOpenControls: () -> Void
    let onCanary: () -> Void
    let onMeasureTab2: (CGRect) -> Void
    let onMeasureControls: (CGRect) -> Void
    let onMeasureBottomBar: (CGRect) -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Button("显示屏 1 (主)") {}
                    .buttonStyle(.plain)
                    .padding(.horizontal, 10)
                    .frame(height: 30)
                Button("显示屏 2 (副)") { onSelectSecondDisplay() }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 8)
                    .frame(height: 26)
                    .contentShape(Rectangle())
                    .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { onMeasureTab2($0) }
                Spacer(minLength: 20)
                FullScreenToolbarButton(title: "控制中心", symbol: "slider.horizontal.3", action: onOpenControls)
                    .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { onMeasureControls($0) }
            }
            .padding(.leading, 78)
            .padding(.trailing, 8)
            .frame(maxWidth: .infinity)
            .frame(height: 36)

            CanvasView(canvas: canvas)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            HStack {
                Button(action: onCanary) { Text("控制中 · 8 ms · 60 fps") }
                    .buttonStyle(.plain)
                Spacer()
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity)
            .frame(height: 28)
            .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { onMeasureBottomBar($0) }
        }
        .ignoresSafeArea(.all, edges: .top)
    }
}

@main
private struct RemoteCanvasChecks {
    @MainActor
    static func main() {
        _ = NSApplication.shared
        let activationOnly = CommandLine.arguments.contains("--activation-only")
        let metal = CommandLine.arguments.contains("--metal-video")
        if !activationOnly { NSApp.setActivationPolicy(.accessory) }
        var passed = 0, failed = 0
        func run(_ name: String, _ body: () throws -> Void) {
            if activationOnly && !name.hasPrefix("Activation click ") { return }
            if metal && !name.hasPrefix("Metal video") && !name.hasPrefix("Synthetic annotation rendering") { return }
            if !metal && name.hasPrefix("Metal video") { return }
            if CommandLine.arguments.contains("--session-chrome")
                && !["Network popover", "Dragging the status", "Status text", "Capsule status", "The full-screen toolbar",
                     "Pinned toolbar", "Full-screen toolbar docks", "Hidden-titlebar", "Session route", "Session link metrics"].contains(where: name.hasPrefix) { return }
            if CommandLine.arguments.contains("--display-windows") && !name.hasPrefix("RWP32 ") { return }
            do { try body(); passed += 1; print("PASS \(name)") }
            catch { failed += 1; print("FAIL \(name): \(error)") }
        }

        run("Activation click reaches an unfocused canvas with focus before down and unpaced hover after release") {
            final class ActivationCheckWindow: NSWindow {
                var modalSheet: NSWindow?
                override var attachedSheet: NSWindow? { modalSheet }
            }
            let frame = NSRect(x: 0, y: 0, width: 400, height: 300)
            let window = ActivationCheckWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let canvas = RemoteCanvas(frame: frame)
            window.contentView = canvas
            canvas.remoteSize = CGSize(width: 400, height: 100)
            let inside = try mouse(.leftMouseDown, point: CGPoint(x: 200, y: 150))
            let margin = try mouse(.leftMouseDown, point: CGPoint(x: 200, y: 10))
            try require(!canvas.acceptsFirstMouse(for: inside), "A view-only canvas claimed the activation click")
            canvas.canControl = true
            try require(canvas.acceptsFirstMouse(for: inside) && !canvas.acceptsFirstMouse(for: margin),
                        "Activation hit-testing did not match the displayed picture")
            canvas.pointerInputSuspended = true
            try require(!canvas.acceptsFirstMouse(for: inside), "Suspended input claimed the activation click")
            canvas.pointerInputSuspended = false
            window.modalSheet = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
            try require(!canvas.acceptsFirstMouse(for: inside), "The canvas claimed a click behind a sheet")
            window.modalSheet = nil
            let collaboration = MacCollaboration()
            canvas.collaboration = collaboration
            canvas.setAnnotationDrawing(true)
            try require(!canvas.acceptsFirstMouse(for: inside), "Annotation drawing claimed an activation click")
            canvas.setAnnotationDrawing(false)
            window.makeFirstResponder(nil)
            var events: [String] = []
            canvas.onFocus = { if $0 { events.append("focus") } }
            canvas.onInput = { input in
                if input.kind == .down && window.firstResponder === canvas { events.append("down") }
                if input.kind == .up { events.append("up") }
                if input.kind == .move { events.append("move") }
            }
            canvas.mouseDown(with: inside)
            canvas.mouseUp(with: try mouse(.leftMouseUp, point: CGPoint(x: 200, y: 150)))
            try require(events == ["focus", "down", "up"], "Activating click was not delivered once and in order: \(events)")
            canvas.releaseControl()
            canvas.mouseMoved(with: try mouse(.mouseMoved, point: CGPoint(x: 201, y: 150)))
            try require(events.last == "move", "The first hover move was delayed or required a second click")
        }

        run("RWP32 mixed-DPI layout and same-size streams keep separate presented previews") {
            guard #available(macOS 14.4, *) else { return }
            let main = RemoteCanvas(frame: NSRect(x: 0, y: 0, width: 360, height: 240))
            let side = RemoteCanvas(frame: NSRect(x: 0, y: 0, width: 200, height: 300))
            let mainWindow = NSWindow(contentRect: main.bounds, styleMask: .titled, backing: .buffered, defer: false)
            let sideWindow = NSWindow(contentRect: side.bounds, styleMask: .titled, backing: .buffered, defer: false)
            for (window, canvas, name, x) in [(mainWindow, main, "Main", 80.0), (sideWindow, side, "Portrait", 460.0)] {
                window.isReleasedWhenClosed = false
                window.title = "Synthetic · \(name)"
                window.contentView = canvas
                window.setFrameOrigin(NSPoint(x: x, y: 80))
                window.orderFrontRegardless()
            }
            defer { main.reset(); side.reset(); mainWindow.close(); sideWindow.close() }
            prepareCanvasWindows(mainWindow, sideWindow)
            let mainDecoder = CanvasDecoderProbe()
            let sideDecoders = CanvasLocked<[CanvasDecoderProbe]>([])
            let mainReceiver = main.makeMediaReceiver(makeDecoder: { _ in mainDecoder })
            let sideReceiver = side.makeMediaReceiver(makeDecoder: { _ in
                let decoder = CanvasDecoderProbe()
                sideDecoders.update { $0.append(decoder) }
                return decoder
            })
            let first = MediaStreamID(sessionID: UUID(), transportEpoch: 1, codecEpoch: 1)
            let second = MediaStreamID(sessionID: UUID(), transportEpoch: 2, codecEpoch: 1)
            let previous = MediaStreamID(sessionID: second.sessionID, transportEpoch: 1, codecEpoch: 1)
            let firstPixel = try decoderLikePixel(width: 960, height: 720, luma: 162)
            let secondPixel = try decoderLikePixel(width: 48, height: 64, luma: 100)
            let previousPixel = try decoderLikePixel(width: 48, height: 64, luma: 40)
            let screens = [
                RemoteDisplayInfo(id: 10, name: "Retina", width: 3200, height: 2400, isMain: true,
                                  bounds: RemoteDisplayBounds(rect: CGRect(x: 0, y: 0, width: 1600, height: 1200))),
                RemoteDisplayInfo(id: 20, name: "Portrait", width: 900, height: 1200, isMain: false,
                                  bounds: RemoteDisplayBounds(rect: CGRect(x: -900, y: -240, width: 900, height: 1200)))
            ]
            guard let layout = DisplayOverviewLayout(screens) else { throw CanvasCheckFailure("Missing display layout") }
            let rects = layout.rectangles(in: CGSize(width: 500, height: 288))
            try require(rects[0] == CGRect(x: 180, y: 48, width: 320, height: 240)
                         && rects[1] == CGRect(x: 0, y: 0, width: 180, height: 240),
                        "The layout mixed backing pixels with logical geometry, or lost negative coordinates")
            try require(DisplayOverviewLayout([RemoteDisplayInfo(id: 30, name: "Legacy", width: 3200,
                                                               height: 2400, isMain: true)]) == nil,
                        "Legacy directory fabricated monitor positions")

            @MainActor func present(_ stream: MediaStreamID, _ pixel: CVPixelBuffer, _ receiver: MediaCanvasReceiver,
                         _ decoder: @autoclosure () -> CanvasDecoderProbe) throws {
                receiver.receive(try mediaFrame(stream: stream, id: 1, keyFrame: true)) { _ in }
                decoder().finish(1, .success(pixel))
                try require(receiver.commit(stream: stream), "Synthetic stream failed to commit")
            }
            @MainActor func declare(_ canvas: RemoteCanvas, _ stream: MediaStreamID, width: Int, height: Int) {
                canvas.declareAnnotationCanvas(VideoStreamState(settings: .init(), width: width, height: height,
                                                                 canvasGeneration: 1, canvasBinding: .init(stream)))
                canvas.confirmDisplayWindowSelection()
            }
            main.requiresDisplayWindowBinding = true
            side.requiresDisplayWindowBinding = true
            declare(main, first, width: 960, height: 720)
            declare(side, second, width: 48, height: 64)
            try present(first, firstPixel, mainReceiver, mainDecoder)
            try present(previous, previousPixel, sideReceiver, sideDecoders.read()[0])
            for _ in 0..<50 {
                try require(side.presentedDisplayPreview() == nil && !side.displayWindowReady,
                            "An earlier transport became visible before selection")
                if main.presentedDisplayPreview() != nil { break }
                drainCanvasDisplay()
            }
            try require(side.presentedDisplayPreview() == nil && !side.displayWindowReady,
                        "A same-size frame from an earlier transport became a preview")
            try require(main.presentedDisplayPreview()?.stream == first,
                        "Main preview did not present the bound frame: visible=\(mainWindow.isVisible), ready=\(main.displayWindowReady), retained=\(main.displayedFrame != nil)")
            try present(second, secondPixel, sideReceiver, sideDecoders.read()[1])
            for _ in 0..<50 where side.presentedDisplayPreview() == nil { drainCanvasDisplay() }
            try require(side.presentedDisplayPreview()?.stream == second, "Portrait preview did not show the selected stream")
            try require(side.displayWindowReady && main.displayWindowReady, "Both separately bound pictures did not become ready")
            let backgroundCanvas = mainWindow.isKeyWindow ? side : main
            try require(backgroundCanvas.window?.isKeyWindow == false && backgroundCanvas.confirmedPreviewFrame() != nil
                        && backgroundCanvas.confirmedScreenshotFrame() == nil,
                        "A device card could not reuse a visible background session frame independently of the screenshot shortcut")
            guard let mainFrame = main.presentedDisplayPreview(), let thumbnail = RemoteFrameSnapshot(frame: mainFrame.frame).previewImage()
            else { throw CanvasCheckFailure("The preview frame could not be downscaled") }
            try require(thumbnail.width == 640 && thumbnail.height == 480, "The preview exceeded its pixel budget")
            @MainActor func snapshot(_ stitched: Bool, name: String) throws {
                guard let directory = ProcessInfo.processInfo.environment["QUIETDESK_DISPLAY_WINDOW_EVIDENCE"] else { return }
                let images = [main, side].map { canvas in
                    canvas.presentedDisplayPreview().flatMap { RemoteFrameSnapshot(frame: $0.frame).previewImage() }
                }
                let image: (RemoteDisplayInfo) -> CGImage? = { display in
                    display.id == screens[0].id ? images[0] : images[1]
                }
                let view = VStack(alignment: .leading, spacing: 12) {
                    Text(stitched ? "QuietDesk · 合成拼接测试" : "QuietDesk · 合成缩略图测试").font(.headline)
                    if stitched {
                        StitchedDisplayBoard(displays: screens, layout: layout, image: image)
                    } else {
                        HStack {
                            ForEach(screens) { display in
                                VStack {
                                    DisplayOverviewPicture(display: display, image: image(display))
                                    Text(display.summary).font(.callout)
                                }
                            }
                        }
                    }
                }
                .padding(16)
                .frame(width: 640, height: 360)
                let renderer = ImageRenderer(content: view.foregroundStyle(.white).background(Color(white: 0.13)))
                renderer.scale = 2
                guard let rendered = renderer.cgImage,
                      let png = NSBitmapImageRep(cgImage: rendered).representation(using: .png, properties: [:]) else {
                    throw CanvasCheckFailure("Could not export the overview")
                }
                try png.write(to: URL(fileURLWithPath: directory).appendingPathComponent("RWP32-synthetic-\(name).png"))
            }
            try snapshot(true, name: "stitched")
            try snapshot(false, name: "thumbnails")
            side.reset()
            sideWindow.close()
            try require(main.presentedDisplayPreview()?.stream == first && side.presentedDisplayPreview() == nil && side.confirmedPreviewFrame() == nil,
                        "Closing a window exposed cached pixels or cleared the other display")
            try snapshot(false, name: "window-closed")
        }

        run("A precise AppKit scroll reaches the wire input callback with both axes") {
            let canvas = RemoteCanvas(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            canvas.remoteSize = CGSize(width: 400, height: 200)
            canvas.canControl = true
            var inputs: [RemoteInput] = []
            canvas.onInput = { inputs.append($0) }
            let event = try wheel(units: .pixel, x: 24, y: -36)
            try require(event.hasPreciseScrollingDeltas, "The precise fixture lost its pixel unit")
            canvas.scrollWheel(with: event)
            try require(inputs.count == 1, "The native scroll never reached onInput")
            let input = inputs[0]
            try require(input.kind == .scroll && input.deltaX == 24 && input.deltaY == -36,
                        "Precise scrolling changed magnitude, axis or direction")
            try require(input.x == 0.25 && input.y == 0.5, "Scroll coordinates ignored picture letterboxing")
            try require(input.button == 0 && input.clicks == 1 && input.flags == NSEvent.ModifierFlags.option.rawValue,
                        "Scroll acquired click metadata or lost its modifiers")
            try require(input.lineDeltaX == nil && input.lineDeltaY == nil && input.scrollPhase == nil && input.momentumPhase == nil,
                        "A precise scroll without phases acquired wheel lines or phases")
        }

        run("Trackpad gesture and momentum phases reach the wire for hosts that replay them") {
            let canvas = RemoteCanvas(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            canvas.remoteSize = CGSize(width: 400, height: 300)
            canvas.canControl = true
            var inputs: [RemoteInput] = []
            canvas.onInput = { inputs.append($0) }
            for (phase, momentum) in [(128, 0), (1, 0), (2, 0), (4, 0), (8, 0), (0, 1), (0, 2), (0, 3)] as [(Int64, Int64)] {
                canvas.scrollWheel(with: try wheel(units: .pixel, x: 0, y: -6, phase: phase, momentum: momentum))
            }
            try require(inputs.map(\.scrollPhase) == [.mayBegin, .began, .changed, .ended, .cancelled, nil, nil, nil]
                        && inputs.map(\.momentumPhase) == [nil, nil, nil, nil, nil, .began, .changed, .ended],
                        "Gesture or momentum phases changed between AppKit and the wire")
            try require(inputs.allSatisfy { $0.deltaY == -6 && $0.lineDeltaX == nil && $0.lineDeltaY == nil },
                        "A phased scroll changed its pixels or acquired wheel lines")
            try inputs.forEach { try $0.validate() }
        }

        run("Leaving the picture ends only the active scroll without releasing held inputs") {
            for (phase, momentum) in [(128, 0), (1, 0), (0, 1)] as [(Int64, Int64)] {
                let canvas = RemoteCanvas(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
                canvas.remoteSize = CGSize(width: 400, height: 300)
                canvas.canControl = true
                var inputs: [RemoteInput] = []
                var releases = 0
                canvas.onInput = { inputs.append($0) }
                canvas.onRelease = { releases += 1 }
                canvas.scrollWheel(with: try wheel(units: .pixel, x: 3, y: -6, phase: phase, momentum: momentum))
                let outside = try mouse(.mouseMoved, point: CGPoint(x: 450, y: 150))
                canvas.mouseExited(with: outside)
                canvas.mouseExited(with: outside)
                canvas.scrollWheel(with: try wheel(units: .pixel, x: 0, y: 0, point: CGPoint(x: 450, y: 150),
                                                   phase: phase == 0 ? 0 : 4, momentum: momentum == 0 ? 0 : 3))
                try require(inputs.count == 2 && releases == 0, "Leaving duplicated the ending or released unrelated inputs")
                let ending = inputs[1]
                try require(ending.kind == .scroll && ending.deltaX == 0 && ending.deltaY == 0
                            && ending.x == inputs[0].x && ending.y == inputs[0].y
                            && ending.flags == NSEvent.ModifierFlags.option.rawValue,
                            "The synthetic ending moved, scrolled or lost the valid target and modifiers")
                try require(ending.scrollPhase == (phase == 0 ? nil : .cancelled)
                            && ending.momentumPhase == (momentum == 0 ? nil : .ended),
                            "Leaving did not cancel the gesture or end its momentum")
                try ending.validate()
                // Legacy hosts ignore the optional phases and receive a no-op pixel scroll.
                var legacy = ending
                legacy.scrollPhase = nil; legacy.momentumPhase = nil
                var accumulator = ScrollAccumulator()
                let legacyPixels = try accumulator.accumulate(deltaX: legacy.deltaX, deltaY: legacy.deltaY)
                try require(legacyPixels == nil, "The ending would scroll an older host")
            }
        }

        run("Entering letterboxing by movement or scroll explicitly cancels the remote gesture") {
            for scrollOutside in [false, true] {
                let canvas = RemoteCanvas(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
                canvas.remoteSize = CGSize(width: 400, height: 200)
                canvas.canControl = true
                var inputs: [RemoteInput] = []
                canvas.onInput = { inputs.append($0) }
                canvas.scrollWheel(with: try wheel(units: .pixel, x: 0, y: -6, phase: 1))
                let outside = CGPoint(x: 100, y: 25)
                if scrollOutside {
                    canvas.scrollWheel(with: try wheel(units: .pixel, x: 0, y: -6, point: outside, phase: 2))
                } else { canvas.mouseMoved(with: try mouse(.mouseMoved, point: outside)) }
                try require(inputs.count == 2 && inputs[1].scrollPhase == .cancelled && inputs[1].deltaY == 0
                            && inputs[1].x == 0.25 && inputs[1].y == 0.5,
                            "A gesture entering letterboxing stayed open or sent outside motion")
            }
        }

        run("A scroll ending after pointer movement keeps the latest valid remote position") {
            let canvas = RemoteCanvas(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            canvas.remoteSize = CGSize(width: 400, height: 300)
            canvas.canControl = true
            var inputs: [RemoteInput] = []
            canvas.onInput = { inputs.append($0) }
            canvas.scrollWheel(with: try wheel(units: .pixel, x: 0, y: -6, phase: 1))
            canvas.mouseMoved(with: try mouse(.mouseMoved, point: CGPoint(x: 200, y: 150)))
            canvas.mouseMoved(with: try mouse(.mouseMoved, point: CGPoint(x: 300, y: 225)))
            canvas.mouseMoved(with: try mouse(.mouseMoved, point: CGPoint(x: 450, y: 225)))
            try require(inputs.count == 4 && inputs[1].kind == .move && inputs[2].kind == .move
                        && inputs[3].scrollPhase == .cancelled && inputs[2].x == 0.75
                        && inputs[3].x == inputs[2].x && inputs[3].y == inputs[2].y,
                        "The ending overtook a pending pointer move or returned to an older scroll position: \(inputs.map { "\($0.kind.rawValue)/\($0.x)/\($0.y)/\($0.scrollPhase?.rawValue ?? 0)" })")
        }

        run("Focus release clears scroll tracking and does not repeat the host release with a late ending") {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let canvas = RemoteCanvas(frame: window.contentView!.bounds)
            canvas.remoteSize = CGSize(width: 400, height: 300)
            canvas.canControl = true
            window.contentView = canvas
            var inputs: [RemoteInput] = []
            var releases = 0
            canvas.onInput = { inputs.append($0) }
            canvas.onRelease = { releases += 1 }
            try require(window.makeFirstResponder(canvas), "Canvas did not take fixture focus")
            canvas.scrollWheel(with: try wheel(units: .pixel, x: 0, y: -6, phase: 1))
            canvas.releaseControl()
            canvas.mouseExited(with: try mouse(.mouseMoved, point: CGPoint(x: 450, y: 150)))
            try require(releases == 1 && inputs.count == 1, "Focus release left stale scroll tracking or duplicated input release")
        }

        run("A line wheel scales its deltas without reading click-only NSEvent properties") {
            let canvas = RemoteCanvas(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            canvas.remoteSize = CGSize(width: 400, height: 300)
            canvas.canControl = true
            var inputs: [RemoteInput] = []
            canvas.onInput = { inputs.append($0) }
            let event = try wheel(units: .line, x: -2, y: 3)
            try require(!event.hasPreciseScrollingDeltas, "The wheel fixture unexpectedly uses pixel units")
            canvas.scrollWheel(with: event)
            try require(inputs.count == 1 && inputs[0].deltaX == -24 && inputs[0].deltaY == 36,
                        "Line wheel movement was lost or scaled incorrectly")
            try require(inputs[0].button == 0 && inputs[0].clicks == 1, "A wheel inherited mouse click metadata")
            try require(inputs[0].lineDeltaX == -2 && inputs[0].lineDeltaY == 3
                        && inputs[0].scrollPhase == nil && inputs[0].momentumPhase == nil,
                        "A line wheel did not carry its lines for newer hosts")
            canvas.scrollWheel(with: try wheel(units: .line, x: -400, y: 400))
            try require(inputs.count == 2 && inputs[1].lineDeltaX == -RemoteInput.maximumLineDelta
                        && inputs[1].lineDeltaY == RemoteInput.maximumLineDelta && inputs[1].deltaY == 3000,
                        "Wheel lines exceeded the protocol bounds")
            try inputs.forEach { try $0.validate() }
        }

        run("Ordinary move, click, drag and release retain their pointer metadata") {
            let canvas = RemoteCanvas(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            canvas.remoteSize = CGSize(width: 400, height: 300)
            canvas.canControl = true
            var inputs: [RemoteInput] = []
            canvas.onInput = { inputs.append($0) }
            canvas.mouseMoved(with: try mouse(.mouseMoved))
            canvas.mouseDown(with: try mouse(.leftMouseDown))
            canvas.mouseDragged(with: try mouse(.leftMouseDragged))
            canvas.mouseUp(with: try mouse(.leftMouseUp))
            canvas.rightMouseDown(with: try mouse(.rightMouseDown, button: .right))
            canvas.rightMouseDragged(with: try mouse(.rightMouseDragged, button: .right))
            canvas.rightMouseUp(with: try mouse(.rightMouseUp, button: .right))
            try require(inputs.map(\.kind) == [.move, .down, .drag, .up, .down, .drag, .up],
                        "Mouse motion or a button sequence was dropped")
            try require(inputs[0].button == 0 && inputs[0].clicks == 1, "Move acquired click metadata")
            try require(inputs.dropFirst().allSatisfy { $0.clicks == 2 }, "Click count changed for button events")
            try require(inputs.map(\.button) == [0, 0, 0, 0, 1, 1, 1], "A right button became a left button")
            try require(inputs.allSatisfy { $0.x == 0.25 && $0.y == 0.5 && $0.flags == NSEvent.ModifierFlags.option.rawValue },
                        "Mouse coordinates or modifiers changed")
        }

        run("Control permission, letterbox bounds and scroll limits are enforced") {
            let canvas = RemoteCanvas(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            canvas.remoteSize = CGSize(width: 400, height: 200)
            var inputs: [RemoteInput] = []
            canvas.onInput = { inputs.append($0) }
            canvas.scrollWheel(with: try wheel(units: .pixel, x: 12, y: 24))
            try require(inputs.isEmpty, "A view-only canvas sent input")
            canvas.canControl = true
            canvas.scrollWheel(with: try wheel(units: .pixel, x: 12, y: 24, point: CGPoint(x: 100, y: 25)))
            try require(inputs.isEmpty, "A letterbox scroll reached the remote desktop")
            canvas.scrollWheel(with: try wheel(units: .pixel, x: 4000, y: -4000))
            try require(inputs.count == 1 && inputs[0].deltaX == 3000 && inputs[0].deltaY == -3000,
                        "Scroll deltas exceeded the protocol bounds")
        }

        run("Releasing a focused canvas notifies release and lost focus exactly once") {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let canvas = RemoteCanvas(frame: window.contentView!.bounds)
            canvas.canControl = true
            window.contentView = canvas
            try require(window.makeFirstResponder(canvas), "Canvas could not become first responder")
            var releases = 0
            var focuses: [Bool] = []
            canvas.onRelease = { releases += 1 }
            canvas.onFocus = { focuses.append($0) }
            canvas.releaseControl()
            try require(window.firstResponder !== canvas, "Canvas retained focus after release")
            try require(releases == 1 && focuses == [false], "Focused release notified more than once")
        }

        run("Releasing a canvas without focus still notifies exactly once") {
            let canvas = RemoteCanvas(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            var releases = 0
            var focuses: [Bool] = []
            canvas.onRelease = { releases += 1 }
            canvas.onFocus = { focuses.append($0) }
            canvas.releaseControl()
            try require(releases == 1 && focuses == [false], "Unfocused release notification changed")
        }

        run("A SwiftUI reconnect button above the canvas is a local target while exposed video remains remote") {
            let canvas = RemoteCanvas(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            let window = NSWindow(contentRect: canvas.bounds, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let hosting = NSHostingView(rootView: ZStack {
                CanvasView(canvas: canvas)
                Button("停止重连") {}.frame(width: 160, height: 60)
            }.frame(width: 400, height: 300))
            window.contentView = hosting
            hosting.layoutSubtreeIfNeeded()
            try require(canvas.window === window, "SwiftUI did not attach the canvas fixture")
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                guard let local = NSEvent.mouseEvent(with: type, location: CGPoint(x: 200, y: 150), modifierFlags: [],
                    timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1),
                      let remote = NSEvent.mouseEvent(with: type, location: CGPoint(x: 20, y: 20), modifierFlags: [],
                    timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else {
                    throw CanvasCheckFailure("Could not create local pointer events")
                }
                try require(!canvas.isInputTarget(of: local), "Reconnect button click was classified as remote canvas input")
                try require(canvas.isInputTarget(of: remote), "An exposed canvas click lost remote input routing")
            }
        }

        run("Session link metrics consume only their card and button while exposed video remains remote") {
            let canvas = RemoteCanvas(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
            let window = NSWindow(contentRect: canvas.bounds, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            canvas.canControl = true
            let hosting = NSHostingView(rootView: CanvasView(canvas: canvas).overlay {
                GeometryReader { geometry in
                    HStack(spacing: 16) {
                        Spacer(minLength: 0)
                        SessionMetricsPanel(connectedSince: nil, latency: "8 ms", frameRate: "60 fps",
                            traffic: "", sessionTraffic: "", route: "Synthetic LAN", transport: "TCP",
                            loss: "", highLoss: false, videoStatus: .connected,
                            resolution: "", quality: "", qualityHelp: "") {
                            Button("Synthetic route") {}
                        }
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                        Button {} label: { Image(systemName: "slider.horizontal.3").frame(width: 44, height: 44) }
                    }.padding(.trailing, 16).frame(maxHeight: .infinity)
                }
            }.frame(width: 900, height: 600))
            window.contentView = hosting
            hosting.layoutSubtreeIfNeeded()
            try require(canvas.window === window, "Shared tools fixture did not attach the canvas")
            for (point, remote) in [(CGPoint(x: 20, y: 20), true), (CGPoint(x: 400, y: 300), true),
                                    (CGPoint(x: 660, y: 300), false), (CGPoint(x: 862, y: 300), false)] {
                guard let event = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [],
                    timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else {
                    throw CanvasCheckFailure("Could not create a shared tools hit-test event")
                }
                try require(canvas.isInputTarget(of: event) == remote, "Panel overlay changed input ownership at \(point)")
            }
        }

        run("Network popover refreshes measurements without reloading nodes or switching the relay") {
            let nodes = try JSONDecoder().decode([AccountIDConnection.RelayNode].self,
                from: Data(#"[{"id":"a","name":"Synthetic A"},{"id":"b","name":"Synthetic B"}]"#.utf8))
            var loads = 0, actions = 0
            @MainActor func panel(_ rtt: Int, relay: String?) -> some View {
                SessionMetricsPanel(connectedSince: nil, latency: "\(rtt) ms", frameRate: "", traffic: "", sessionTraffic: "",
                    route: relay ?? "直连", transport: "", loss: "", highLoss: false, videoStatus: .connected,
                    resolution: "", quality: "", qualityHelp: "") {
                    if let relay {
                        SessionRelayControls(current: relay, pending: nil, automatic: .constant(false),
                            load: { loads += 1; return nodes }, select: { _ in actions += 1 }, cancel: { actions += 1 })
                            .id(relay)
                    }
                }
            }
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 288, height: 460),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let host = NSHostingView(rootView: panel(5, relay: nil))
            window.contentView = host
            for (index, relay) in [nil, "a", "a", "a", "b", nil].enumerated() {
                host.rootView = panel(index + 6, relay: relay)
                host.layoutSubtreeIfNeeded()
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
                try require(loads == [0, 1, 1, 1, 2, 2][index] && actions == 0, "Unexpected relay operation at step \(index)")
                try require(host.fittingSize.width == 288, "Relay controls widened the popover")
            }
        }

        run("Dragging the status releases control and consumes only the status rectangle") {
            let canvas = RemoteCanvas(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
            let window = NSWindow(contentRect: canvas.bounds, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            var position: CGPoint?, releases = 0, ended = 0, inputs: [RemoteInput] = []
            canvas.canControl = true
            canvas.onRelease = { releases += 1 }
            canvas.onInput = { inputs.append($0) }
            let hosting = NSHostingView(rootView: CanvasView(canvas: canvas).overlay {
                FullScreenStatusOverlay(position: Binding(get: { position }, set: { position = $0 }), backgroundOpacity: 0.6,
                    reduceTransparency: false,
                    beginDrag: { canvas.releaseControl() }, endDrag: { ended += 1 }) {
                    Text("0:49"); Text("中继 UDP 视频"); Text("30 fps"); Text("14 ms"); Text("1920 × 1246")
                }
            }.frame(width: 900, height: 600))
            window.contentView = hosting
            // The first pass measures the status; the corner position follows on the next one.
            for _ in 0..<3 {
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
                hosting.layoutSubtreeIfNeeded()
            }
            func dragView(_ view: NSView) -> StatusDragView? {
                if let view = view as? StatusDragView { return view }
                return view.subviews.lazy.compactMap { dragView($0) }.first
            }
            guard let target = dragView(hosting) else { throw CanvasCheckFailure("Status drag target was not attached") }
            try require(target.bounds.width > 60 && target.bounds.width < 300 && target.bounds.height > 60 && target.bounds.height < 200,
                        "Status consumed a full row or screen instead of its stacked contents: \(target.bounds)")
            let frame = target.convert(target.bounds, to: nil)
            try require(abs(frame.maxX - (900 - FullScreenStatusPlacement.margin)) < 1 && abs(frame.minY - FullScreenStatusPlacement.margin) < 1,
                        "Status did not start in the bottom-right corner: \(frame)")
            let point = target.convert(CGPoint(x: target.bounds.midX, y: target.bounds.midY), to: nil)
            func event(_ type: NSEvent.EventType, _ location: CGPoint) throws -> NSEvent {
                guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else {
                    throw CanvasCheckFailure("Could not create status drag event")
                }
                return event
            }
            let localDown = try event(.leftMouseDown, point)
            // Away from the bottom-right corner the status occupies.
            let remoteDown = try event(.leftMouseDown, CGPoint(x: 100, y: 500))
            try require(!canvas.isInputTarget(of: localDown), "Status drag was classified as remote input")
            try require(canvas.isInputTarget(of: remoteDown),
                        "Exposed canvas stopped accepting input")
            try require(window.makeFirstResponder(canvas), "Canvas did not take fixture focus")
            target.mouseDown(with: try event(.leftMouseDown, point))
            try require(window.firstResponder !== canvas && releases == 1, "Drag did not release control exactly once")
            // The status starts in the bottom-right corner, so the drop moves it left and up.
            let drop = CGPoint(x: point.x - 120, y: point.y + 160)
            target.mouseDragged(with: try event(.leftMouseDragged, drop))
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
            target.mouseUp(with: try event(.leftMouseUp, drop))
            try require(position.map { $0.x > 0 && $0.x < 1 && $0.y > 0 && $0.y < 1 } == true,
                        "Drop did not save a relative position")
            try require(inputs.isEmpty && releases == 1, "Status drag sent remote input or repeated releases")
            try require(ended == 1, "A finished status drag did not report its end once: \(ended)")
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
            let savedPosition = position
            let savedOrigin = target.convert(CGPoint.zero, to: nil)
            target.mouseDown(with: try event(.leftMouseDown, savedOrigin))
            target.mouseDragged(with: try event(.leftMouseDragged, CGPoint(x: savedOrigin.x + 80, y: savedOrigin.y - 60)))
            NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
            target.mouseUp(with: try event(.leftMouseUp, drop))
            let cancelledOrigin = target.convert(CGPoint.zero, to: nil)
            try require(position == savedPosition && abs(cancelledOrigin.x - savedOrigin.x) < 1
                        && abs(cancelledOrigin.y - savedOrigin.y) < 1 && inputs.isEmpty,
                        "Losing window focus retained or saved an unfinished drag")
            // The interrupted press reports its end once, so control can be handed back; the late release adds nothing.
            try require(ended == 2, "An interrupted status drag did not report its end once: \(ended)")
        }

        run("Status text stays white while only its background follows the chosen opacity") {
            // Rendered over a white picture, where the earlier brightness-following text turned black.
            @MainActor func render(_ opacity: Double?, reduceTransparency: Bool = false) throws -> (background: Double, brightest: Double) {
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: .borderless,
                                      backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                defer { window.close() }
                let hosting = NSHostingView(rootView: ZStack {
                    Color.white
                    FullScreenStatusOverlay(position: .constant(nil), backgroundOpacity: opacity,
                        reduceTransparency: reduceTransparency, beginDrag: {}) {
                        Text("0:49"); Text("30 fps"); Text("14 ms")
                    }
                }.frame(width: 300, height: 200))
                window.contentView = hosting
                for _ in 0..<3 {
                    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
                    hosting.layoutSubtreeIfNeeded()
                }
                func dragView(_ view: NSView) -> StatusDragView? {
                    if let view = view as? StatusDragView { return view }
                    return view.subviews.lazy.compactMap { dragView($0) }.first
                }
                guard let target = dragView(hosting), let bitmap = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else {
                    throw CanvasCheckFailure("Status or its bitmap was not available")
                }
                hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
                // Bitmap rows run from the top; the box is converted to match whichever way the view is flipped.
                let box = target.convert(target.bounds, to: hosting)
                let top = hosting.isFlipped ? box.minY : hosting.bounds.height - box.maxY
                let scale = CGFloat(bitmap.pixelsWide) / hosting.bounds.width
                // Read in the bitmap's own space, where the background was blended; converting would move mid-greys.
                func brightness(_ x: CGFloat, _ y: CGFloat) -> Double {
                    guard let color = bitmap.colorAt(x: Int(x * scale), y: Int(y * scale)),
                          color.type == .componentBased, color.colorSpace.colorSpaceModel == .rgb else { return -1 }
                    return Double(color.redComponent)
                }
                // The left padding is clear of the text and its shadow; the rest of the box holds the text.
                var brightest = 0.0
                for x in stride(from: box.minX + 6, to: box.maxX - 6, by: 0.5) {
                    for y in stride(from: top + 4, to: top + box.height - 4, by: 0.5) { brightest = max(brightest, brightness(x, y)) }
                }
                return (brightness(box.minX + 2, top + box.height / 2), brightest)
            }
            let opaque = try render(1), chosen = try render(0.4), clear = try render(0), standard = try render(nil)
            try require(opaque.background < 0.05 && opaque.brightest > 0.9, "An opaque background did not show white text on black: \(opaque)")
            try require(abs(chosen.background - 0.6) < 0.05 && chosen.brightest > 0.95,
                        "A 60% transparent background or its white text was wrong over white: \(chosen)")
            try require(clear.background > 0.95, "A fully transparent background still darkened the picture: \(clear)")
            try require(abs(standard.background - (1 - FullScreenStatusPlacement.defaultBackgroundOpacity)) < 0.05,
                        "The default background opacity was not applied: \(standard)")
            let reduced = try render(0.4, reduceTransparency: true)
            try require(reduced.background < 0.05 && reduced.brightest > 0.9,
                        "Reduce Transparency did not show white text on an opaque black background: \(reduced)")
        }

        run("Capsule status mode defaults to top-center and consumes only its own bounds") {
            let canvas = RemoteCanvas(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
            let window = NSWindow(contentRect: canvas.bounds, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            canvas.canControl = true
            let hosting = NSHostingView(rootView: CanvasView(canvas: canvas).overlay {
                FullScreenStatusOverlay(position: .constant(nil), backgroundOpacity: 0.65,
                    reduceTransparency: false, beginDrag: {}, capsule: true) {
                    Text("控制中"); Text("UDP 1.8 ms"); Text("60 fps")
                }
            }.frame(width: 900, height: 600))
            window.contentView = hosting
            for _ in 0..<3 {
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
                hosting.layoutSubtreeIfNeeded()
            }
            @MainActor func dragView(_ view: NSView) -> StatusDragView? {
                if let view = view as? StatusDragView { return view }
                return view.subviews.compactMap { dragView($0) }.first
            }
            guard let target = dragView(hosting) else { throw CanvasCheckFailure("Capsule status drag target missing") }
            let winRect = target.convert(target.bounds, to: nil)
            try require(abs(winRect.midX - 450) < 20 && winRect.midY > 500, "Capsule did not default near top-center: \(winRect)")
            guard let onCapsule = NSEvent.mouseEvent(with: .leftMouseDown, location: CGPoint(x: winRect.midX, y: winRect.midY),
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1),
                  let onCanvas = NSEvent.mouseEvent(with: .leftMouseDown, location: CGPoint(x: 450, y: 300),
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else {
                throw CanvasCheckFailure("Could not synthesize capsule hit-test events")
            }
            try require(!canvas.isInputTarget(of: onCapsule) && canvas.isInputTarget(of: onCanvas),
                        "Capsule status hit-testing leaked or blocked remote canvas")
        }

        run("System shortcuts report the controller's missing permission even after opening settings releases focus") {
            final class ShortcutCheckWindow: NSWindow {
                override var isKeyWindow: Bool { true }
            }
            let canvas = RemoteCanvas(frame: NSRect(x: 0, y: 0, width: 400, height: 300),
                                      videoLayer: AVSampleBufferDisplayLayer(), mouseAssociator: SystemMouseCursorAssociator(),
                                      isApplicationActive: { true })
            let window = ShortcutCheckWindow(contentRect: canvas.bounds, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = canvas
            canvas.canControl = true
            canvas.capturesSystemShortcutsInWindow = true
            var status = ""
            var running = false
            canvas.onSystemShortcutStatus = { status = $0; running = $1 }

            try require(window.makeFirstResponder(canvas), "Cannot focus the synthetic session")
            canvas.updateSystemShortcutCapture(sessionActive: true, accessibility: true, inputMonitoring: false)
            try require(!running && status.contains("输入监控") && !status.contains("辅助功能"),
                        "The focused session did not identify the missing permission: \(status)")
            canvas.releaseControl()
            canvas.updateSystemShortcutCapture(sessionActive: true, accessibility: true, inputMonitoring: false, retry: true)
            try require(!running && status.contains("输入监控") && !status.contains("辅助功能") && status.contains("本机执行"),
                        "Opening keyboard settings hid the controller's missing Input Monitoring access: \(status)")

            canvas.updateSystemShortcutCapture(sessionActive: true, accessibility: false, inputMonitoring: true)
            try require(!running && status.contains("辅助功能") && !status.contains("输入监控"),
                        "An unfocused permission refresh kept the previous failure: \(status)")
            canvas.capturesSystemShortcuts = false
            try require(!running && status.contains("已关闭"), "A disabled shortcut preference asked for access")
            canvas.capturesSystemShortcuts = true
            try require(!running && status.contains("辅助功能"), "Re-enabling shortcuts lost the missing permission")
            canvas.updateSystemShortcutCapture(sessionActive: true, accessibility: true, inputMonitoring: true)
            try require(!running && status.contains("焦点") && window.firstResponder !== canvas,
                        "Granting both permissions kept a stale failure or seized the keyboard: \(status)")
        }

        run("Keyboard routing follows the actual first responder and rejects other windows") {
            let canvas = RemoteCanvas(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            let window = NSWindow(contentRect: canvas.bounds, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = canvas
            canvas.canControl = true
            guard let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: "x", charactersIgnoringModifiers: "x",
                isARepeat: false, keyCode: 7),
                  let otherWindow = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil, characters: "x", charactersIgnoringModifiers: "x",
                isARepeat: false, keyCode: 7) else { throw CanvasCheckFailure("Could not create keyboard events") }
            try require(!canvas.isInputTarget(of: key), "An unfocused canvas intercepted local keyboard input")
            try require(window.makeFirstResponder(canvas), "Canvas did not take fixture focus")
            try require(canvas.isInputTarget(of: key), "Focused canvas lost keyboard routing")
            try require(!canvas.isInputTarget(of: otherWindow), "Another window's input reached the canvas")
        }

        run("Independent windows compose locally, transmit only commitments and discard stale marked input") {
            final class TextWindow: NSWindow {
                override var isKeyWindow: Bool { true }
            }
            let canvas = RemoteCanvas(frame: NSRect(x: 0, y: 0, width: 500, height: 300))
            let window = TextWindow(contentRect: canvas.bounds, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = canvas
            canvas.canControl = true
            let epoch = UUID()
            canvas.localInputEpoch = epoch
            try require(window.makeFirstResponder(canvas) && canvas.inputContext != nil, "Missing native input context")
            var inputs = [RemoteInput]()
            canvas.onInput = { inputs.append($0) }
            let none = NSRange(location: NSNotFound, length: 0)
            @MainActor func key(_ code: UInt16, _ value: String) throws -> NSEvent {
                guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, characters: value, charactersIgnoringModifiers: value,
                    isARepeat: false, keyCode: code) else { throw CanvasCheckFailure("Missing local input event") }
                return event
            }
            let letter = try key(45, "n"), enter = try key(36, "\r")
            @MainActor func spell() -> Bool {
                canvas.processLocalInput(letter) { _ in
                    canvas.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: none)
                    return true
                }
            }
            try require(spell() && canvas.hasMarkedText() && inputs.isEmpty && canvas.markedRange().length == 2
                        && canvas.selectedRange().location == 2, "Spelling was forwarded before selection")
            try require(canvas.processLocalInput(enter) { _ in
                canvas.insertText(NSAttributedString(string: "你"), replacementRange: none)
                return true
            } && inputs.count == 1 && inputs.first?.applicationText == "你" && inputs.first?.applicationEpoch == epoch
                        && !canvas.hasMarkedText(), "IME Return leaked or the selected character was lost")
            try require(!canvas.processLocalInput(enter) { _ in true }, "Ordinary Return must reach the application")
            let longText = String(repeating: "\u{1F680}安", count: 18)
            try require(canvas.processLocalInput(letter) { _ in
                canvas.insertText(longText, replacementRange: none)
                return true
            }, "Commit missing")
            let chunks = inputs.dropFirst().compactMap(\.applicationText)
            try require(chunks.joined() == longText && chunks.allSatisfy { $0.utf16.count <= 20 }, "Unicode split incorrectly")
            for input in inputs { try input.validate() }
            let count = inputs.count
            _ = spell()
            canvas.localInputEpoch = UUID()
            canvas.insertText("过期", replacementRange: none)
            try require(!canvas.hasMarkedText() && inputs.count == count, "Composition moved to another window")
            _ = spell()
            canvas.releaseControl()
            canvas.insertText("失焦", replacementRange: none)
            try require(!canvas.hasMarkedText() && inputs.count == count, "Release committed marked text")
            canvas.localInputEpoch = nil
            try require(canvas.inputContext == nil, "Desktop acquired a local input context")
        }

        run("⌘V reaches the remote as ordinary keys unless a copy made here is still sending") {
            let canvas = RemoteCanvas(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            let window = NSWindow(contentRect: canvas.bounds, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = canvas
            canvas.canControl = true
            canvas.synchronizesClipboard = true
            try require(window.makeFirstResponder(canvas), "Canvas did not take fixture focus")
            var holds = false, pastes = 0, inputs: [RemoteInput] = []
            canvas.holdsPaste = { holds }
            canvas.onPaste = { _ in pastes += 1 }
            canvas.onInput = { inputs.append($0) }
            @MainActor func paste(_ type: NSEvent.EventType, repeating: Bool = false) throws -> NSEvent {
                guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [.command], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, characters: "v", charactersIgnoringModifiers: "v",
                    isARepeat: repeating, keyCode: 9) else { throw CanvasCheckFailure("Could not create keyboard events") }
                return event
            }
            canvas.keyDown(with: try paste(.keyDown))
            canvas.keyDown(with: try paste(.keyDown, repeating: true))
            canvas.keyUp(with: try paste(.keyUp))
            try require(pastes == 0 && inputs.map(\.kind) == [.keyDown, .keyDown, .keyUp] && inputs.allSatisfy { $0.keyCode == 9 },
                        "A paste with nothing to wait for did not reach the remote as ordinary keys")
            inputs.removeAll()
            holds = true
            canvas.keyDown(with: try paste(.keyDown))
            holds = false
            canvas.keyDown(with: try paste(.keyDown, repeating: true))
            canvas.keyUp(with: try paste(.keyUp))
            try require(pastes == 1 && inputs.isEmpty, "A held paste leaked its repeat or release to the remote")
            var direct = 0
            canvas.onDirectPaste = { direct += 1; return true }
            for desktopSync in [false, true] {
                canvas.synchronizesClipboard = desktopSync
                holds = true
                canvas.keyDown(with: try paste(.keyDown))
                canvas.keyDown(with: try paste(.keyDown, repeating: true))
                canvas.keyUp(with: try paste(.keyUp))
            }
            try require(direct == 2 && pastes == 1 && inputs.isEmpty, "Explicit window paste repeated or fell through")
        }

        run("Remote copy/cut notifications and Windows/Linux Ctrl+V paste interception match host platform") {
            let canvas = RemoteCanvas(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            let window = NSWindow(contentRect: canvas.bounds, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = canvas
            canvas.canControl = true
            canvas.synchronizesClipboard = true
            try require(window.makeFirstResponder(canvas), "Canvas did not take fixture focus")
            var holds = true, pastes: [RemoteInput] = [], copyOrCuts = 0, inputs: [RemoteInput] = []
            canvas.holdsPaste = { holds }
            canvas.onPaste = { pastes.append($0) }
            canvas.onRemoteCopyOrCut = { copyOrCuts += 1 }
            canvas.onInput = { inputs.append($0) }
            @MainActor func key(_ type: NSEvent.EventType, code: UInt16, chars: String,
                                flags: NSEvent.ModifierFlags, repeating: Bool = false) throws -> NSEvent {
                guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, characters: chars, charactersIgnoringModifiers: chars,
                    isARepeat: repeating, keyCode: code) else { throw CanvasCheckFailure("Could not create keyboard event") }
                return event
            }

            // macOS host: ⌘C / ⌘X notify copy/cut while still forwarding keystrokes; Ctrl+V is forwarded normally.
            canvas.keyDown(with: try key(.keyDown, code: 8, chars: "c", flags: [.command]))
            canvas.keyDown(with: try key(.keyDown, code: 7, chars: "x", flags: [.command]))
            canvas.keyDown(with: try key(.keyDown, code: 9, chars: "v", flags: [.control]))
            try require(copyOrCuts == 2 && pastes.isEmpty && inputs.map(\.keyCode) == [8, 7, 9],
                        "macOS host copy/cut or Ctrl+V routing did not match expected behavior")

            // Windows/Linux host: Ctrl+V / Ctrl+Shift+V intercept paste; ⌘V passes through; Ctrl+C/Ctrl+X notify copy/cut.
            inputs.removeAll(); pastes.removeAll(); copyOrCuts = 0
            canvas.remoteHostUsesControlPaste = true
            canvas.keyDown(with: try key(.keyDown, code: 9, chars: "v", flags: [.command]))
            try require(pastes.isEmpty && inputs.map(\.keyCode) == [9],
                        "Windows/Linux host intercepted ⌘V instead of Ctrl+V")
            inputs.removeAll()
            canvas.keyDown(with: try key(.keyDown, code: 9, chars: "v", flags: [.control]))
            canvas.keyDown(with: try key(.keyDown, code: 9, chars: "v", flags: [.control], repeating: true))
            canvas.keyUp(with: try key(.keyUp, code: 9, chars: "v", flags: [.control]))
            try require(pastes.count == 1 && pastes[0].keyCode == 9 && inputs.isEmpty,
                        "Windows/Linux host did not intercept held Ctrl+V cleanly")
            canvas.keyDown(with: try key(.keyDown, code: 8, chars: "c", flags: [.control]))
            canvas.keyDown(with: try key(.keyDown, code: 8, chars: "c", flags: [.control, .shift]))
            canvas.keyDown(with: try key(.keyDown, code: 7, chars: "x", flags: [.control]))
            try require(copyOrCuts == 3 && inputs.map(\.keyCode) == [8, 8, 7],
                        "Windows/Linux host Ctrl+C/Ctrl+Shift+C/Ctrl+X did not notify copy/cut while forwarding")
            holds = false
            inputs.removeAll(); pastes.removeAll()
            canvas.keyDown(with: try key(.keyDown, code: 9, chars: "v", flags: [.control]))
            canvas.keyUp(with: try key(.keyUp, code: 9, chars: "v", flags: [.control]))
            try require(pastes.isEmpty && inputs.map(\.kind) == [.keyDown, .keyUp],
                        "Unheld Ctrl+V did not forward as ordinary keys on Windows/Linux host")
        }

        run("Local exception shortcuts stay local while custom function shortcuts trigger locally without leaking to remote") {
            let canvas = RemoteCanvas(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            let window = NSWindow(contentRect: canvas.bounds, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = canvas
            canvas.canControl = true
            try require(window.makeFirstResponder(canvas), "Canvas did not take fixture focus")
            var prefs = SystemShortcutPreferences()
            let cmdSpace = KeyboardShortcutCombo(keyCode: 49, flags: KeyboardShortcutCombo.commandMask)!
            let optCmdB = KeyboardShortcutCombo(keyCode: 11, flags: KeyboardShortcutCombo.optionMask | KeyboardShortcutCombo.commandMask)!
            prefs.addLocalException(cmdSpace)
            prefs.setFunctionShortcut(optCmdB, for: .previousDisplay)
            canvas.shortcutPreferences = prefs

            var inputs: [RemoteInput] = []
            var actions: [LocalControlShortcut] = []
            canvas.onInput = { inputs.append($0) }
            canvas.onLocalShortcutAction = { actions.append($0) }
            @MainActor func key(_ type: NSEvent.EventType, code: UInt16, chars: String,
                                flags: NSEvent.ModifierFlags, repeating: Bool = false) throws -> NSEvent {
                guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, characters: chars, charactersIgnoringModifiers: chars,
                    isARepeat: repeating, keyCode: code) else { throw CanvasCheckFailure("Could not create keyboard event") }
                return event
            }

            // Configured exception Command+Space clears remote modifiers and never sends keyDown to remote.
            _ = canvas.performKeyEquivalent(with: try key(.keyDown, code: 49, chars: " ", flags: [.command]))
            try require(inputs.count == 1 && inputs[0].kind == .flags && inputs[0].flags == 0 && actions.isEmpty,
                        "Local exception Command+Space leaked keyDown to remote: \(inputs)")

            // Custom function shortcut Option+Command+B triggers locally once and swallows repeat + keyUp.
            inputs.removeAll()
            canvas.keyDown(with: try key(.keyDown, code: 11, chars: "b", flags: [.option, .command]))
            canvas.keyDown(with: try key(.keyDown, code: 11, chars: "b", flags: [.option, .command], repeating: true))
            canvas.keyUp(with: try key(.keyUp, code: 11, chars: "b", flags: [.option, .command]))
            try require(actions == [.previousDisplay] && inputs.isEmpty,
                        "Custom function shortcut did not trigger locally or leaked to remote: actions=\(actions), inputs=\(inputs)")
        }

        run("Preparing media keeps temporary legacy video live until the new stream commits") {
            let canvas = RemoteCanvas(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            let legacyDecoder = CanvasDecoderProbe(), mediaDecoder = CanvasDecoderProbe()
            let legacy = canvas.makeVideoReceiver(makeDecoder: { _ in legacyDecoder })
            let receiver = canvas.makeMediaReceiver(makeDecoder: { _ in mediaDecoder })
            defer { receiver.stop(); canvas.reset() }
            let old = try mediaFrame(stream: .init(sessionID: UUID(), transportEpoch: 1, codecEpoch: 1), id: 1, keyFrame: true)
            let pixel = try canvasPixel()
            var acknowledged = false
            legacy(old.packet) { acknowledged = true }
            try require(!legacyDecoder.stopped && legacyDecoder.pendingCount == 1,
                        "UDP preparation stopped the temporary TCP decoder")
            legacyDecoder.finish(old.packet.sequence, .success(pixel))
            try require(acknowledged, "Temporary TCP video lost its decode acknowledgement")
            let stream = MediaStreamID(sessionID: UUID(), transportEpoch: 1, codecEpoch: 1)
            receiver.receive(try mediaFrame(stream: stream, id: 1, keyFrame: true)) { _ in }
            mediaDecoder.finish(1, .success(pixel))
            try require(receiver.commit(stream: stream), "Decoded media candidate did not commit")
            drainCanvasDisplay()
            try require(legacyDecoder.stopped, "Committed media left the temporary TCP decoder running")
        }

        run("Candidate media acknowledges off the main queue and draws only after a decoded IDR commit") {
            let decoder = CanvasDecoderProbe(), results = CanvasLocked<[Bool]>([])
            let stream = MediaStreamID(sessionID: UUID(), transportEpoch: 1, codecEpoch: 1)
            let pixel = try canvasPixel()
            var displayed: [CVPixelBuffer] = []
            let receiver = MediaCanvasReceiver(makeDecoder: { _ in decoder }) { inbox in
                if let image = inbox.take() { displayed.append(image) }
            }
            defer { receiver.stop() }
            receiver.receive(try mediaFrame(stream: stream, id: 1, keyFrame: true)) { value in results.update { $0.append(value) } }
            try require(!receiver.commit(stream: stream), "A candidate committed before its keyframe decoded")
            let finished = DispatchSemaphore(value: 0), background = CanvasLocked(false), decodedPixel = CanvasLocked(pixel)
            DispatchQueue.global().async {
                background.update { $0 = !Thread.isMainThread }
                decoder.finish(1, .success(decodedPixel.read()))
                finished.signal()
            }
            try require(finished.wait(timeout: .now() + 1) == .success && background.read() && results.read() == [true],
                        "Decode acknowledgement waited for the blocked main thread")
            drainCanvasDisplay()
            try require(displayed.isEmpty, "A candidate drew before commit")
            try require(receiver.commit(stream: stream), "A decoded candidate could not commit")
            drainCanvasDisplay()
            try require(displayed.count == 1 && displayed[0] === pixel, "Commit did not publish the candidate frame")
            try require(receiver.commit(stream: stream), "A duplicate active commit was rejected")
            drainCanvasDisplay()
            try require(displayed.count == 1, "A duplicate commit enqueued the same frame again")
        }

        run("Media display coalesces pending frames and uses the envelope frame ID for ordering") {
            let decoder = CanvasDecoderProbe()
            let stream = MediaStreamID(sessionID: UUID(), transportEpoch: 1, codecEpoch: 1)
            let first = try canvasPixel(), newest = try canvasPixel()
            var displayed: [CVPixelBuffer] = []
            let receiver = MediaCanvasReceiver(makeDecoder: { _ in decoder }) { inbox in
                if let image = inbox.take() { displayed.append(image) }
            }
            defer { receiver.stop() }
            receiver.receive(try mediaFrame(stream: stream, id: 1, keyFrame: true)) { _ in }
            decoder.finish(1, .success(first))
            try require(receiver.commit(stream: stream), "Initial frame failed to commit")
            for id in UInt64(2)...40 {
                receiver.receive(try mediaFrame(stream: stream, id: id, keyFrame: false)) { _ in }
                decoder.finish(UInt32(id), .success(id == 40 ? newest : first))
            }
            drainCanvasDisplay()
            try require(displayed.count == 1 && displayed[0] === newest,
                        "Pending display callbacks queued pixel buffers instead of replacing the latest frame")
        }

        run("Out-of-order decoder callbacks cannot regress the candidate's newest image") {
            let decoder = CanvasDecoderProbe()
            let stream = MediaStreamID(sessionID: UUID(), transportEpoch: 1, codecEpoch: 1)
            let first = try canvasPixel(), newer = try canvasPixel()
            var displayed: CVPixelBuffer?
            let receiver = MediaCanvasReceiver(makeDecoder: { _ in decoder }) { displayed = $0.take() }
            defer { receiver.stop() }
            receiver.receive(try mediaFrame(stream: stream, id: 1, keyFrame: true)) { _ in }
            receiver.receive(try mediaFrame(stream: stream, id: 2, keyFrame: false)) { _ in }
            decoder.finish(2, .success(newer))
            try require(!receiver.commit(stream: stream), "A P frame confirmed the candidate before its IDR")
            decoder.finish(1, .success(first))
            try require(receiver.commit(stream: stream), "Late IDR completion did not confirm the candidate")
            drainCanvasDisplay()
            try require(displayed === newer, "Late keyframe callback overwrote a newer decoded image")
        }

        run("Replacing a candidate or active stream settles pending decodes and fences late callbacks") {
            let probes = CanvasLocked<[CanvasDecoderProbe]>([]), outcomes = CanvasLocked<[Int: [Bool]]>([:])
            let session = UUID(), pixel = try canvasPixel()
            let streams = (1...3).map { MediaStreamID(sessionID: session, transportEpoch: UInt32($0), codecEpoch: 1) }
            var displays = 0
            let receiver = MediaCanvasReceiver(makeDecoder: { _ in
                let probe = CanvasDecoderProbe(); probes.update { $0.append(probe) }; return probe
            }) { inbox in _ = inbox.take(); displays += 1 }
            defer { receiver.stop() }
            receiver.receive(try mediaFrame(stream: streams[0], id: 1, keyFrame: true)) { value in outcomes.update { $0[1, default: []].append(value) } }
            probes.read()[0].finish(1, .success(pixel))
            try require(receiver.commit(stream: streams[0]), "First stream could not commit")
            drainCanvasDisplay()
            receiver.receive(try mediaFrame(stream: streams[0], id: 2, keyFrame: false)) { value in outcomes.update { $0[2, default: []].append(value) } }
            receiver.receive(try mediaFrame(stream: streams[1], id: 3, keyFrame: true)) { value in outcomes.update { $0[3, default: []].append(value) } }
            receiver.receive(try mediaFrame(stream: streams[2], id: 4, keyFrame: true)) { value in outcomes.update { $0[4, default: []].append(value) } }
            try require(probes.read().count == 3 && probes.read()[1].stopped && outcomes.read()[3] == [false],
                        "Superseding a candidate retained its decoder or pending callback")
            probes.read()[1].finish(3, .success(pixel))
            try require(!receiver.commit(stream: streams[1]), "A retired candidate committed")
            probes.read()[2].finish(4, .success(pixel))
            try require(receiver.commit(stream: streams[2]), "Newest candidate did not commit")
            try require(probes.read()[0].stopped && outcomes.read()[2] == [false], "Old active decoder was not drained")
            probes.read()[0].finish(2, .success(pixel))
            drainCanvasDisplay()
            try require(displays == 2 && outcomes.read()[2] == [false] && outcomes.read()[3] == [false],
                        "A late retired callback displayed or acknowledged a second time")
            var rejected: [Bool] = []
            receiver.receive(try mediaFrame(stream: streams[0], id: 5, keyFrame: true)) { rejected.append($0) }
            receiver.receive(try mediaFrame(stream: .init(sessionID: UUID(), transportEpoch: 4, codecEpoch: 1), id: 6, keyFrame: true)) { rejected.append($0) }
            try require(rejected == [false, false] && probes.read().count == 3, "A stale epoch or different session allocated a decoder")
        }

        run("Recovery preserves the old image through failed candidates and display backpressure without clearing an unchanged cursor mode") {
            let display = CanvasDisplayLayerProbe()
            let canvas = RemoteCanvas(frame: NSRect(x: 0, y: 0, width: 400, height: 300), videoLayer: display)
            let probes = CanvasLocked<[CanvasDecoderProbe]>([])
            let receiver = canvas.makeMediaReceiver(makeDecoder: { _ in
                let probe = CanvasDecoderProbe(); probes.update { $0.append(probe) }; return probe
            })
            defer { canvas.reset() }
            let session = UUID(), cursor = UUID(), oldImage = try canvasPixel(), newImage = try canvasPixel()
            let streams = (1...4).map { MediaStreamID(sessionID: session, transportEpoch: UInt32($0), codecEpoch: UInt32($0)) }
            canvas.receiveCursorStatus(CursorControl(.status, requestID: UUID(), cursorID: cursor, epoch: 1, enabled: true))
            @MainActor func bind(_ index: Int) {
                canvas.receiveCursorBinding(CursorControl(.binding, cursorID: cursor, epoch: 1, enabled: true, stream: streams[index]))
            }
            bind(0)
            receiver.receive(try mediaFrame(stream: streams[0], id: 1, keyFrame: true)) { _ in }
            probes.read()[0].finish(1, .success(oldImage))
            try require(receiver.commit(stream: streams[0]), "Initial displayed stream did not commit")
            drainCanvasDisplay()
            let removals = display.removals
            try require(display.displayedImage === oldImage, "Initial synthetic image was not retained")
            bind(1)
            receiver.receive(try mediaFrame(stream: streams[1], id: 1, keyFrame: true)) { _ in }
            drainCanvasDisplay()
            try require(display.displayedImage === oldImage && display.removals == removals,
                        "Preparing a recovery candidate removed the old image")
            probes.read()[1].finish(1, .failure(CanvasCheckFailure("Synthetic failed recovery")))
            try require(!receiver.commit(stream: streams[1]), "A failed recovery candidate committed")
            drainCanvasDisplay()
            try require(display.displayedImage === oldImage && !probes.read()[0].stopped,
                        "A failed candidate replaced the old image or stopped its decoder")
            bind(2)
            receiver.receive(try mediaFrame(stream: streams[2], id: 1, keyFrame: true)) { _ in }
            probes.read()[2].finish(1, .success(newImage))
            display.acceptsFrames = false
            try require(receiver.commit(stream: streams[2]), "Decoded recovery did not commit")
            drainCanvasDisplay()
            try require(display.displayedImage === oldImage && display.removals == removals,
                        "Display backpressure cleared the retained image")
            let previousEnqueues = display.displayedFormats.count
            display.becomeReady(callbacks: 3); drainCanvasDisplay()
            try require(display.displayedImage === newImage && display.removals == removals,
                        "An unchanged cursor binding cleared the image during recovery")
            try require(display.displayedFormats.count == previousEnqueues + 1,
                        "Repeated readiness callbacks enqueued the same recovery frame more than once")
            canvas.receiveCursorStatus(CursorControl(.status, requestID: UUID(), cursorID: cursor, epoch: 2, enabled: false))
            canvas.receiveCursorBinding(CursorControl(.binding, cursorID: cursor, epoch: 2, enabled: false, stream: streams[3]))
            receiver.receive(try mediaFrame(stream: streams[3], id: 1, keyFrame: true)) { _ in }
            probes.read()[3].finish(1, .success(oldImage))
            try require(receiver.commit(stream: streams[3]), "Real cursor-mode change did not commit")
            drainCanvasDisplay()
            try require(display.displayedImage === oldImage && display.removals == removals + 1,
                        "A real cursor-mode change lost its previous clearing behavior")
            canvas.reset()
            try require(display.displayedImage == nil && display.removals == removals + 2,
                        "Explicit session reset retained the old session image")
        }

        run("Media decode credit is bounded and stop completes every pending frame exactly once") {
            let decoder = CanvasDecoderProbe(), outcomes = CanvasLocked<[Bool]>([])
            let stream = MediaStreamID(sessionID: UUID(), transportEpoch: 1, codecEpoch: 1), pixel = try canvasPixel()
            var displays = 0
            let receiver = MediaCanvasReceiver(makeDecoder: { _ in decoder }) { _ in displays += 1 }
            for id in UInt64(1)...4 {
                receiver.receive(try mediaFrame(stream: stream, id: id, keyFrame: id == 1)) { value in outcomes.update { $0.append(value) } }
            }
            try require(decoder.pendingCount == 3 && outcomes.read() == [false], "Receiver exceeded three pending decodes")
            receiver.stop(); receiver.stop()
            try require(outcomes.read() == [false, false, false, false] && decoder.stopped,
                        "Stop lost or duplicated a pending completion")
            for id in UInt32(1)...3 { decoder.finish(id, .success(pixel)) }
            drainCanvasDisplay()
            try require(outcomes.read().count == 4 && displays == 0 && !receiver.commit(stream: stream),
                        "A stopped receiver displayed or completed a late decode")
        }

        run("A queued display from an older commit cannot draw after the next commit or stop") {
            let probes = CanvasLocked<[CanvasDecoderProbe]>([]), session = UUID(), pixel = try canvasPixel()
            var displays = 0
            let receiver = MediaCanvasReceiver(makeDecoder: { _ in
                let probe = CanvasDecoderProbe(); probes.update { $0.append(probe) }; return probe
            }) { inbox in _ = inbox.take(); displays += 1 }
            for epoch in UInt32(1)...2 {
                let stream = MediaStreamID(sessionID: session, transportEpoch: epoch, codecEpoch: 1)
                receiver.receive(try mediaFrame(stream: stream, id: 1, keyFrame: true)) { _ in }
                probes.read()[Int(epoch - 1)].finish(1, .success(pixel))
                try require(receiver.commit(stream: stream), "Fixture stream did not commit")
            }
            drainCanvasDisplay()
            try require(displays == 1, "An already queued old callback drew after a newer commit")
            let stream = MediaStreamID(sessionID: session, transportEpoch: 2, codecEpoch: 1)
            receiver.receive(try mediaFrame(stream: stream, id: 2, keyFrame: false)) { _ in }
            probes.read()[1].finish(2, .success(pixel))
            receiver.stop()
            drainCanvasDisplay()
            try require(displays == 1, "An already queued display callback drew after stop")
        }

        run("Media decode failures stay local and commits preserve canvas focus and input ownership") {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let canvas = RemoteCanvas(frame: window.contentView!.bounds), decoder = CanvasDecoderProbe()
            canvas.canControl = true
            window.contentView = canvas
            try require(window.makeFirstResponder(canvas), "Canvas fixture did not acquire focus")
            var releases = 0, fatalFailures = 0, outcomes: [Bool] = []
            canvas.onRelease = { releases += 1 }
            canvas.onFailure = { _ in fatalFailures += 1 }
            let receiver = canvas.makeMediaReceiver(makeDecoder: { _ in decoder })
            defer { receiver.stop() }
            let stream = MediaStreamID(sessionID: UUID(), transportEpoch: 1, codecEpoch: 1)
            receiver.receive(try mediaFrame(stream: stream, id: 1, keyFrame: true)) { outcomes.append($0) }
            decoder.finish(1, .success(try canvasPixel()))
            try require(receiver.commit(stream: stream), "Canvas media stream could not commit")
            drainCanvasDisplay()
            try require(canvas.canControl && window.firstResponder === canvas && releases == 0,
                        "A video commit reset keyboard focus or released input")
            receiver.receive(try mediaFrame(stream: stream, id: 2, keyFrame: false)) { outcomes.append($0) }
            decoder.finish(2, .failure(CanvasCheckFailure("Synthetic decode failure")))
            drainCanvasDisplay()
            try require(outcomes == [true, false] && fatalFailures == 0 && releases == 0,
                        "Media decode failure closed the whole session or released input")
        }

        run("CursorBitmap decodes real PNG pixels at logical point size and rejects header-only or corrupt images") {
            let png = try canvasCursorPNG(), value = try canvasCursorImage(png)
            guard let image = CursorBitmap.image(value) else { throw CanvasCheckFailure("A real synthetic PNG was rejected") }
            let bitmap = NSBitmapImageRep(data: png)
            try require(image.size == NSSize(width: 8, height: 6) && bitmap?.pixelsWide == 1 && bitmap?.pixelsHigh == 1,
                        "Cursor point size was confused with PNG pixel dimensions")
            let headerOnly = try canvasCursorImage(Data(png.prefix(33)))
            let damaged = try canvasCursorImage(corruptCursorPixels(png))
            let acceptedHeader = CursorBitmap.image(headerOnly) != nil, acceptedPixels = CursorBitmap.image(damaged) != nil
            try require(!acceptedHeader && !acceptedPixels,
                        "Invalid pixel decode accepted: header-only=\(acceptedHeader), damaged IDAT=\(acceptedPixels)")
        }

        if #available(macOS 14.4, *) {
            if metal, CommandLine.arguments.contains("--compare-renderers") {
                run("Metal video and system renderer comparison with the same source surfaces") {
                    let panel = NSPanel(contentRect: NSRect(x: 60, y: 80, width: 480, height: 270),
                                        styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
                    panel.title = "QuietDesk Renderer Comparison (Synthetic State)"
                    panel.isReleasedWhenClosed = false
                    panel.orderFrontRegardless()
                    defer { panel.close() }
                    @MainActor func measure(_ images: [CVPixelBuffer], gpu: Bool, round: Int) throws {
                        let canvas = RemoteCanvas(frame: panel.contentView!.bounds, videoLayer: AVSampleBufferDisplayLayer(),
                                                  metalEnabled: gpu)
                        let size = (CVPixelBufferGetWidth(images[0]), CVPixelBufferGetHeight(images[0]))
                        canvas.remoteSize = CGSize(width: size.0, height: size.1)
                        panel.contentView = canvas
                        defer { canvas.reset() }
                        prepareCanvasWindows(panel)
                        let probe = CanvasDecoderProbe()
                        let receive = canvas.makeVideoReceiver(makeDecoder: { _ in probe })
                        let stream = MediaStreamID(sessionID: UUID(), transportEpoch: 1, codecEpoch: 1)
                        var durations: [Double] = []
                        for i in 1...27 {
                            let packet = try mediaFrame(stream: stream, id: UInt64(i), keyFrame: i == 1).packet
                            receive(packet) {}
                            let prior = canvas.displayedFrame
                            let start = SessionClock.uptime
                            probe.finish(UInt32(i), .success(images[i % images.count]))
                            while true {
                                if let frame = canvas.displayedFrame, frame !== prior,
                                   let visible = canvas.confirmedPreviewFrame(),
                                   PresentedScreenshotFrames.matchesSurface(frame, visible) { break }
                                try require(SessionClock.uptime - start < 2, "Presentation confirmation timed out")
                                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.001))
                            }
                            try require(canvas.usingMetalConversion == gpu, "Comparison silently changed renderer")
                            if i > 3 { durations.append((SessionClock.uptime - start) * 1000) }
                        }
                        durations.sort()
                        print(String(format: "DISPLAY %@ %dx%d round=%d n=24 P50=%.2fms P95=%.2fms",
                                     gpu ? "Metal" : "AV", size.0, size.1, round, durations[11], durations[22]))
                    }
                    for (width, height) in [(1920, 1080), (3840, 2160)] {
                        let images = try [40, 130, 95, 180, 55, 210].map {
                            try sdrVideoPixel(width: width, height: height, luma: UInt8($0))
                        }
                        for round in 1...3 {
                            for gpu in (round.isMultiple(of: 2) ? [true, false] : [false, true]) {
                                try measure(images, gpu: gpu, round: round)
                            }
                        }
                    }
                }
            }

            run("Metal video confirms actual presentation, rejects stale snapshots and returns to the system layer for P3") {
                let bounds = NSRect(x: 70, y: 90, width: 320, height: 200)
                let panel = NSPanel(contentRect: bounds, styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
                panel.title = "QuietDesk Metal Checks (Synthetic State)"
                panel.isReleasedWhenClosed = false
                let system = AVSampleBufferDisplayLayer()
                let canvas = RemoteCanvas(frame: panel.contentView!.bounds, videoLayer: system, metalEnabled: true)
                canvas.remoteSize = bounds.size
                panel.contentView = canvas
                panel.orderFrontRegardless()
                defer { canvas.reset(); panel.close() }
                prepareCanvasWindows(panel)
                let probe = CanvasDecoderProbe()
                let receive = canvas.makeVideoReceiver(makeDecoder: { _ in probe })
                let stream = MediaStreamID(sessionID: UUID(), transportEpoch: 1, codecEpoch: 1)
                @MainActor func offer(_ frame: CVPixelBuffer, _ id: UInt64) throws {
                    receive(try mediaFrame(stream: stream, id: id, keyFrame: id == 1).packet) {}
                    probe.finish(UInt32(id), .success(frame))
                }
                let first = try sdrVideoPixel(width: 320, height: 200, luma: 40)
                try offer(first, 1)
                try require(canvas.confirmedPreviewFrame() == nil, "A decoded frame became a screenshot before presentation")
                for _ in 0..<60 where canvas.confirmedPreviewFrame() == nil { drainCanvasDisplay() }
                @MainActor func confirmedLuma(_ expected: Double) -> Bool {
                    guard let current = canvas.confirmedPreviewFrame(),
                          CVPixelBufferGetPixelFormatType(current) == kCVPixelFormatType_32BGRA,
                          CVPixelBufferLockBaseAddress(current, .readOnly) == kCVReturnSuccess else { return false }
                    defer { CVPixelBufferUnlockBaseAddress(current, .readOnly) }
                    guard let bytes = CVPixelBufferGetBaseAddress(current)?.assumingMemoryBound(to: UInt8.self) else { return false }
                    let code = (expected - 16.0) * 255.0 / 219.0
                    return (0..<3).allSatisfy { abs(Double(bytes[$0]) - code) < 2.0 }
                }
                try require(canvas.usingMetalConversion && confirmedLuma(40), "No confirmed GPU-converted IOSurface")
                let middle = try sdrVideoPixel(width: 320, height: 200, luma: 80)
                let newest = try sdrVideoPixel(width: 320, height: 200, luma: 200)
                try offer(middle, 2)
                canvas.presentPendingFrame()
                try offer(newest, 3)
                try require(confirmedLuma(40), "Pending GPU work replaced screenshot proof")
                for _ in 0..<60 where !confirmedLuma(200) { drainCanvasDisplay() }
                try require(canvas.usingMetalConversion && confirmedLuma(200), "Newest sample stranded while GPU was busy")
                let wide = try sdrVideoPixel(width: 320, height: 200, luma: 70)
                CVBufferSetAttachment(wide, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_P3_D65, .shouldPropagate)
                try offer(wide, 4)
                for _ in 0..<60 where !PresentedScreenshotFrames.matchesSurface(wide, canvas.confirmedPreviewFrame() ?? first) { drainCanvasDisplay() }
                try require(!canvas.usingMetalConversion && PresentedScreenshotFrames.matchesSurface(wide, canvas.confirmedPreviewFrame() ?? first),
                            "P3 did not present through AVFoundation")
                try offer(newest, 5)
                canvas.presentPendingFrame()
                canvas.reset()
                drainCanvasDisplay()
                try require(canvas.displayedFrame == nil && canvas.confirmedPreviewFrame() == nil, "Retired GPU work restored a cleared surface")
            }

            run("Metal video retries the same sample when the last output surface is still in use") {
                let bounds = NSRect(x: 60, y: 100, width: 160, height: 100)
                let panel = NSPanel(contentRect: bounds, styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
                panel.title = "QuietDesk Metal Fallback (Synthetic State)"
                panel.isReleasedWhenClosed = false
                let system = CanvasDisplayLayerProbe()
                let canvas = RemoteCanvas(frame: panel.contentView!.bounds, videoLayer: system, mouseAssociator: SystemMouseCursorAssociator(),
                                          metalRenderer: MetalVideoRenderer(maximumBuffers: 1))
                panel.contentView = canvas
                panel.orderFrontRegardless()
                defer { canvas.reset(); panel.close() }
                prepareCanvasWindows(panel)
                let probe = CanvasDecoderProbe()
                let receive = canvas.makeVideoReceiver(makeDecoder: { _ in probe })
                let stream = MediaStreamID(sessionID: UUID(), transportEpoch: 1, codecEpoch: 1)
                let first = try sdrVideoPixel(width: 160, height: 100, luma: 100)
                receive(try mediaFrame(stream: stream, id: 1, keyFrame: true).packet) {}
                probe.finish(1, .success(first))
                canvas.presentPendingFrame()
                drainCanvasDisplay()
                for _ in 0..<60 where system.displayedImage == nil { drainCanvasDisplay() }
                try require(canvas.usingMetalConversion && system.displayedFormats.count == 1, "GPU did not consume the only surface")
                let second = try sdrVideoPixel(width: 160, height: 100, luma: 140)
                receive(try mediaFrame(stream: stream, id: 2, keyFrame: false).packet) {}
                probe.finish(2, .success(second))
                canvas.presentPendingFrame()
                for _ in 0..<60 where system.displayedImage !== second { drainCanvasDisplay() }
                try require(!canvas.usingMetalConversion && system.displayedImage === second && system.displayedFormats.count == 2,
                            "Same-sample fallback lost or duplicated a frame")
            }

            run("Synthetic annotation rendering waits for pixels from the exact stream after a same-size rebind") {
                let panel = NSPanel(contentRect: NSRect(x: 30, y: 100, width: 160, height: 100),
                                    styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
                panel.title = "QuietDesk Canvas Checks (Synthetic State)"
                panel.isReleasedWhenClosed = false
                let display = AVSampleBufferDisplayLayer()
                let canvas = RemoteCanvas(frame: panel.contentView!.bounds, videoLayer: display, metalEnabled: metal)
                canvas.remoteSize = CGSize(width: 160, height: 100)
                panel.contentView = canvas
                panel.orderFrontRegardless()
                defer { canvas.reset(); panel.close() }
                prepareCanvasWindows(panel)
                let extensions = AppleSessionExtensions()
                let collaboration = MacCollaboration()
                collaboration.register(in: extensions, viewer: true) { _, _ in }
                extensions.registerOutbound(.sessionPermissions)
                let host = SessionCapabilities.viewer(hostAdvertised: true, local: [.sessionPermissions, .annotation])
                _ = extensions.beginViewer(hostAdvertised: true)
                guard let offer = host.initialOffer() else { throw CanvasCheckFailure("Missing fixture offer") }
                _ = try extensions.receive(offer) { _ in }
                collaboration.negotiated()
                let gate = SessionPermissionGate(binding: .init(actorID: "synthetic viewer", targetID: "synthetic host"),
                                                 permissions: [.view, .annotate])
                collaboration.updateSnapshot(gate.snapshot)
                collaboration.annotationConsent = true
                canvas.collaboration = collaboration
                defer { extensions.end() }

                let probes = CanvasLocked<[CanvasDecoderProbe]>([])
                let receiver = canvas.makeMediaReceiver(makeDecoder: { _ in
                    let probe = CanvasDecoderProbe(); probes.update { $0.append(probe) }; return probe
                })
                let session = UUID()
                let first = MediaStreamID(sessionID: session, transportEpoch: 1, codecEpoch: 1)
                let second = MediaStreamID(sessionID: session, transportEpoch: 1, codecEpoch: 2)
                @MainActor func declare(_ generation: UInt32, _ stream: MediaStreamID) {
                    canvas.declareAnnotationCanvas(.init(settings: .init(), width: 160, height: 100,
                                                         canvasGeneration: generation, canvasBinding: .init(stream)))
                }
                @MainActor func show(_ stream: MediaStreamID, index: Int, luma: UInt8) throws {
                    receiver.receive(try mediaFrame(stream: stream, id: 1, keyFrame: true)) { _ in }
                    let pixel = try (metal ? sdrVideoPixel : decoderLikePixel)(160, 100, luma)
                    probes.read()[index].finish(1, .success(pixel))
                    try require(receiver.commit(stream: stream), "Synthetic media could not commit")
                }
                @MainActor func waitForDrawing() throws {
                    for _ in 0..<50 where !collaboration.drawable { drainCanvasDisplay() }
                    if metal { try require(canvas.usingMetalConversion, "Annotation exercise bypassed Metal") }
                    try require(collaboration.drawable,
                        "The renderer did not present pixels from the bound stream: visible=\(panel.isVisible)/\(panel.occlusionState.contains(.visible)), ready=\(display.isReadyForDisplay), status=\(display.status.rawValue), retained=\(canvas.displayedFrame != nil), rendered=\(display.sampleBufferRenderer.displayedPixelBuffer() != nil), negotiated=\(collaboration.annotationAvailable)")
                }
                declare(1, first)
                try show(first, index: 0, luma: 40)
                try require(!collaboration.drawable, "Commit enabled drawing before pixel presentation")
                try waitForDrawing()

                declare(2, second)
                var forwarded = false
                canvas.canControl = true
                canvas.setAnnotationDrawing(true)
                canvas.onInput = { _ in forwarded = true }
                guard let press = NSEvent.mouseEvent(with: .leftMouseDown, location: CGPoint(x: 50, y: 50),
                    modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber, context: nil,
                    eventNumber: 1, clickCount: 1, pressure: 1) else {
                    throw CanvasCheckFailure("Could not create a synthetic annotation press")
                }
                canvas.mouseDown(with: press)
                try require(!forwarded, "A drawing press during rebind fell through to system input")
                canvas.setAnnotationDrawing(false)
                receiver.receive(try mediaFrame(stream: first, id: 2, keyFrame: false)) { _ in }
                probes.read()[0].finish(2, .success(try decoderLikePixel(width: 160, height: 100, luma: 85)))
                drainCanvasDisplay()
                try require(!collaboration.drawable, "Same-size retired pixels enabled the new generation")
                try show(second, index: 1, luma: 155)
                try require(!receiver.commit(stream: first), "The retired media stream recommitted")
                try waitForDrawing()
            }
        }

        run("Cursor metadata activates only with its displayed media binding and unknown shape keeps the mode active") {
            let canvas = RemoteCanvas(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            canvas.remoteSize = CGSize(width: 400, height: 200)
            let probes = CanvasLocked<[CanvasDecoderProbe]>([])
            let receiver = canvas.makeMediaReceiver(makeDecoder: { _ in
                let probe = CanvasDecoderProbe(); probes.update { $0.append(probe) }; return probe
            })
            defer { receiver.stop(); canvas.reset() }
            let cursorID = UUID(), requestID = UUID(), sessionID = UUID()
            let first = MediaStreamID(sessionID: sessionID, transportEpoch: 1, codecEpoch: 1)
            let second = MediaStreamID(sessionID: sessionID, transportEpoch: 2, codecEpoch: 2)
            var presentation: [(Bool, Bool)] = []
            canvas.onCursorPresentation = { presentation.append(($0, $1)) }
            canvas.receiveCursorStatus(CursorControl(.status, requestID: requestID, cursorID: cursorID, epoch: 1, enabled: true))
            canvas.receiveCursorBinding(CursorControl(.binding, cursorID: cursorID, epoch: 1, enabled: true, stream: first))
            canvas.receiveCursorShape(try CursorShape(cursorID: cursorID, epoch: 1, revision: 1, image: canvasCursorImage(canvasCursorPNG())))
            canvas.receiveCursorPosition(try CursorPosition(cursorID: cursorID, epoch: 1, sequence: 1, insideDisplay: true, x: 0.25, y: 0.25))
            drainCanvasDisplay()
            try require(!presentation.isEmpty && presentation.allSatisfy { !$0.0 }, "Metadata enabled a cursor before media committed")
            receiver.receive(try mediaFrame(stream: first, id: 1, keyFrame: true)) { _ in }
            probes.read()[0].finish(1, .success(try canvasPixel()))
            try require(receiver.commit(stream: first), "Cursor fixture media did not commit")
            try require(presentation.last?.0 == false, "Cursor mode changed before the queued display boundary")
            drainCanvasDisplay()
            try require(presentation.last?.0 == true && presentation.last?.1 == true,
                        "Matching displayed stream did not activate its known cursor")
            guard let overlay = canvas.subviews.first(where: { !$0.isHidden }) else {
                throw CanvasCheckFailure("Remote cursor overlay was not visible")
            }
            try require(overlay.frame == NSRect(x: 99, y: 98, width: 8, height: 6) && overlay.hitTest(.zero) == nil,
                        "Overlay ignored letterboxing/hotspot or intercepted input")
            canvas.receiveCursorShape(try CursorShape(cursorID: cursorID, epoch: 1, revision: 2, image: nil))
            try require(presentation.last?.0 == true && presentation.last?.1 == false && !overlay.isHidden,
                        "Unknown cursor shape hid the cursor or disabled independent mode")
            canvas.receiveCursorStatus(CursorControl(.status, requestID: UUID(), cursorID: cursorID, epoch: 2, enabled: false))
            canvas.receiveCursorBinding(CursorControl(.binding, cursorID: cursorID, epoch: 2, enabled: false, stream: second))
            try require(presentation.last?.0 == true, "Disable metadata changed the old displayed stream")
            receiver.receive(try mediaFrame(stream: second, id: 1, keyFrame: true)) { _ in }
            probes.read()[1].finish(1, .success(try canvasPixel()))
            try require(receiver.commit(stream: second), "Disable fixture stream did not commit")
            drainCanvasDisplay()
            try require(presentation.last?.0 == false && overlay.isHidden, "Disabled cursor mode did not follow its matching stream")
            canvas.receiveCursorBinding(CursorControl(.binding, cursorID: cursorID, epoch: 2, enabled: true, stream: first))
            try require(!receiver.commit(stream: first), "Old media stream committed again")
            drainCanvasDisplay()
            try require(presentation.last?.0 == false, "Late binding or old commit rolled cursor mode back")
        }

        run("Corrupted cursor pixels fall back to unknown while the committed mode stays enabled") {
            let canvas = RemoteCanvas(frame: NSRect(x: 0, y: 0, width: 400, height: 300)), decoder = CanvasDecoderProbe()
            let receiver = canvas.makeMediaReceiver(makeDecoder: { _ in decoder })
            defer { receiver.stop(); canvas.reset() }
            let stream = MediaStreamID(sessionID: UUID(), transportEpoch: 1, codecEpoch: 1), cursorID = UUID()
            var flags: (Bool, Bool)?
            canvas.onCursorPresentation = { flags = ($0, $1) }
            canvas.receiveCursorStatus(CursorControl(.status, requestID: UUID(), cursorID: cursorID, epoch: 1, enabled: true))
            canvas.receiveCursorBinding(CursorControl(.binding, cursorID: cursorID, epoch: 1, enabled: true, stream: stream))
            canvas.receiveCursorShape(try CursorShape(cursorID: cursorID, epoch: 1, revision: 1,
                image: canvasCursorImage(corruptCursorPixels(canvasCursorPNG()))))
            receiver.receive(try mediaFrame(stream: stream, id: 1, keyFrame: true)) { _ in }
            decoder.finish(1, .success(try canvasPixel()))
            try require(receiver.commit(stream: stream), "Corrupt-image fixture stream could not commit")
            drainCanvasDisplay()
            try require(flags?.0 == true && flags?.1 == false,
                        "Failed pixel decode did not use the enabled/unknown fallback: \(String(describing: flags))")
            let validCursor = try canvasCursorImage(canvasCursorPNG())
            let firstDecoded = CursorBitmap.image(validCursor)
            let secondDecoded = CursorBitmap.image(validCursor)
            try require(firstDecoded != nil && firstDecoded === secondDecoded, "CursorBitmap did not reuse cached NSImage instance")
            let brokenCursor = try canvasCursorImage(corruptCursorPixels(canvasCursorPNG()))
            try require(CursorBitmap.image(brokenCursor) == nil, "Corrupted cursor PNG unexpectedly decoded")
        }

        run("Initial independent cursor activates when binding arrives after static first frame or before window layout") {
            final class CursorRectSpyWindow: NSWindow {
                var invalidatedViews: [ObjectIdentifier] = []
                override func invalidateCursorRects(for aView: NSView) {
                    invalidatedViews.append(ObjectIdentifier(aView))
                    super.invalidateCursorRects(for: aView)
                }
            }
            for statusFirst in [true, false] {
                let canvas = RemoteCanvas(frame: .zero)
                canvas.remoteSize = CGSize(width: 400, height: 200)
                canvas.canControl = true
                let decoder = CanvasDecoderProbe()
                let receiver = canvas.makeMediaReceiver(makeDecoder: { _ in decoder })
                defer { receiver.stop(); canvas.reset() }
                let stream = MediaStreamID(sessionID: UUID(), transportEpoch: 1, codecEpoch: 1), cursorID = UUID()
                var flags: (Bool, Bool)?
                canvas.onCursorPresentation = { flags = ($0, $1) }
                receiver.receive(try mediaFrame(stream: stream, id: 1, keyFrame: true)) { _ in }
                decoder.finish(1, .success(try canvasPixel()))
                try require(receiver.commit(stream: stream), "Initial static stream did not commit")
                drainCanvasDisplay()
                try require(canvas.displayedFrame != nil && flags == nil,
                            "Displayed stream without cursor metadata unexpectedly changed cursor mode")
                if statusFirst {
                    let committedOnStatus = canvas.receiveCursorStatus(CursorControl(.status, requestID: UUID(), cursorID: cursorID, epoch: 1, enabled: true))
                    try require(!committedOnStatus && flags?.0 == false, "Status alone committed without stream binding")
                    canvas.receiveCursorBinding(CursorControl(.binding, cursorID: cursorID, epoch: 1, enabled: true, stream: stream))
                } else {
                    canvas.receiveCursorBinding(CursorControl(.binding, cursorID: cursorID, epoch: 1, enabled: true, stream: stream))
                    try require(flags == nil, "Binding before status activated cursor mode prematurely")
                    let committedOnStatus = canvas.receiveCursorStatus(CursorControl(.status, requestID: UUID(), cursorID: cursorID, epoch: 1, enabled: true))
                    try require(committedOnStatus, "Status after binding on already-displayed stream did not report immediate commit")
                }
                canvas.receiveCursorShape(try CursorShape(cursorID: cursorID, epoch: 1, revision: 1, image: canvasCursorImage(canvasCursorPNG())))
                canvas.receiveCursorPosition(try CursorPosition(cursorID: cursorID, epoch: 1, sequence: 1, insideDisplay: true, x: 0.25, y: 0.25))
                try require(flags?.0 == true && flags?.1 == true,
                            "Static first frame did not activate immediate cursor once status+binding arrived: \(String(describing: flags))")
                let window = CursorRectSpyWindow(contentRect: .zero,
                                                 styleMask: .borderless, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                defer { window.close() }
                window.contentView = canvas
                let invalidationsOnAttach = window.invalidatedViews.filter { $0 == ObjectIdentifier(canvas) }.count
                try require(invalidationsOnAttach >= 1, "Attaching RemoteCanvas to window did not invalidate cursor rects")
                window.setContentSize(NSSize(width: 400, height: 300))
                canvas.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
                canvas.layoutSubtreeIfNeeded()
                let invalidationsAfterLayout = window.invalidatedViews.filter { $0 == ObjectIdentifier(canvas) }.count
                try require(invalidationsAfterLayout > invalidationsOnAttach,
                            "Non-zero layout after 0x0 initial commit did not re-invalidate cursor rects")
                guard let overlay = canvas.subviews.first(where: { !$0.isHidden }) else {
                    throw CanvasCheckFailure("Remote cursor overlay did not become visible after delayed window layout")
                }
                try require(overlay.frame == NSRect(x: 99, y: 98, width: 8, height: 6),
                            "Delayed layout did not place cursor overlay in pictureRect: \(overlay.frame)")
            }
        }

        run("Native mouse moves use a monotonic pacing timer and retain the final position with identical event timestamps") {
            let canvas = RemoteCanvas(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            canvas.remoteSize = CGSize(width: 400, height: 300); canvas.canControl = true
            defer { canvas.reset() }
            let first = try mouse(.mouseMoved, point: CGPoint(x: 40, y: 60))
            let final = try mouse(.mouseMoved, point: CGPoint(x: 320, y: 240))
            let finalPoint = canvas.convert(final.locationInWindow, from: nil)
            try require(first.timestamp == final.timestamp, "Synthetic moves did not use identical timestamps")
            var inputs: [RemoteInput] = []
            canvas.onInput = { inputs.append($0) }
            canvas.mouseMoved(with: first)
            canvas.mouseMoved(with: final)
            try require(inputs.count == 1 && inputs[0].x == 0.1, "The first move was delayed or back-to-back moves were not paced")
            drainCanvasDisplay()
            try require(inputs.count == 2 && inputs[1].kind == .move && inputs[1].x == finalPoint.x / 400 && inputs[1].y == finalPoint.y / 300,
                        "A stopped mouse lost its final position: \(inputs.map { ($0.x, $0.y) }), expected \(finalPoint)")
        }

        run("Pending native moves flush before keyboard and drag events without a later replay") {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let canvas = RemoteCanvas(frame: window.contentView!.bounds)
            canvas.remoteSize = CGSize(width: 400, height: 300); canvas.canControl = true; window.contentView = canvas
            try require(window.makeFirstResponder(canvas), "Keyboard pacing fixture did not acquire focus")
            guard let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: "x", charactersIgnoringModifiers: "x",
                isARepeat: false, keyCode: 7) else { throw CanvasCheckFailure("Could not create a synthetic pacing key") }
            let first = try mouse(.mouseMoved, point: CGPoint(x: 40, y: 60))
            let second = try mouse(.mouseMoved, point: CGPoint(x: 320, y: 240))
            var inputs: [RemoteInput] = []
            canvas.onInput = { inputs.append($0) }
            canvas.mouseMoved(with: first); canvas.mouseMoved(with: second); canvas.keyDown(with: key)
            try require(inputs.map(\.kind) == [.move, .move, .keyDown] && inputs[1].x == 0.8,
                        "A pending move crossed the reliable key-down boundary")
            drainCanvasDisplay()
            try require(inputs.count == 3, "A flushed move replayed after key-down")
            canvas.releaseControl()
            inputs.removeAll()
            let drag = try mouse(.leftMouseDragged, point: CGPoint(x: 280, y: 210))
            canvas.mouseMoved(with: first); canvas.mouseMoved(with: second); canvas.mouseDragged(with: drag)
            try require(inputs.map(\.kind) == [.move, .move, .drag] && inputs[1].x == 0.8,
                        "A pending move crossed the drag boundary")
            drainCanvasDisplay()
            try require(inputs.count == 3, "A flushed move replayed after dragging")
        }

        run("Releasing, suspending, losing permission and resetting cancel old native move timers") {
            for action in ["release", "suspend", "permission", "reset", "focus"] {
                let canvas = RemoteCanvas(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
                canvas.remoteSize = CGSize(width: 400, height: 300); canvas.canControl = true
                defer { canvas.reset() }
                let first = try mouse(.mouseMoved, point: CGPoint(x: 40, y: 60))
                let pending = try mouse(.mouseMoved, point: CGPoint(x: 320, y: 240))
                var inputs: [RemoteInput] = []
                canvas.onInput = { inputs.append($0) }
                canvas.mouseMoved(with: first); canvas.mouseMoved(with: pending)
                switch action {
                case "release": canvas.releaseControl()
                case "suspend": canvas.pointerInputSuspended = true
                case "permission": canvas.canControl = false
                case "focus": _ = canvas.resignFirstResponder()
                default: canvas.reset()
                }
                drainCanvasDisplay()
                try require(inputs.count == 1, "Old movement replayed after \(action)")
                canvas.pointerInputSuspended = false; canvas.canControl = true
                canvas.mouseMoved(with: first)
                try require(inputs.count == 2 && inputs[1].x == 0.1, "Reentry after \(action) kept the old pacing state")
            }
        }

        run("Cursor metadata cannot enable independent mode without a successfully decoded media sample") {
            let canvas = RemoteCanvas(frame: NSRect(x: 0, y: 0, width: 400, height: 300)), decoder = CanvasDecoderProbe()
            let receiver = canvas.makeMediaReceiver(makeDecoder: { _ in decoder })
            defer { receiver.stop(); canvas.reset() }
            let stream = MediaStreamID(sessionID: UUID(), transportEpoch: 1, codecEpoch: 1), cursorID = UUID()
            var presentation: [(Bool, Bool)] = []
            canvas.onCursorPresentation = { presentation.append(($0, $1)) }
            canvas.receiveCursorStatus(CursorControl(.status, requestID: UUID(), cursorID: cursorID, epoch: 1, enabled: true))
            canvas.receiveCursorBinding(CursorControl(.binding, cursorID: cursorID, epoch: 1, enabled: true, stream: stream))
            try require(!receiver.commit(stream: stream), "Metadata allowed a commit without any media sample")
            receiver.receive(try mediaFrame(stream: stream, id: 1, keyFrame: true)) { _ in }
            try require(!receiver.commit(stream: stream), "An undecoded candidate activated cursor mode")
            decoder.finish(1, .failure(CanvasCheckFailure("Synthetic IDR decode failure")))
            try require(!receiver.commit(stream: stream), "A failed IDR decode committed its cursor binding")
            drainCanvasDisplay()
            try require(!presentation.isEmpty && presentation.allSatisfy { !$0.0 }, "Missing or failed media enabled independent cursor mode")
        }

        run("Frame capture uses the frame on screen, encodes decoder NV12 as PNG, stays local and ends with the session") {
            let display = CanvasDisplayLayerProbe()
            let canvas = RemoteCanvas(frame: NSRect(x: 0, y: 0, width: 400, height: 300), videoLayer: display)
            let decoder = CanvasDecoderProbe()
            let receiver = canvas.makeMediaReceiver(makeDecoder: { _ in decoder })
            let window = NSWindow(contentRect: canvas.bounds, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { receiver.stop(); canvas.reset(); window.close() }
            let stream = MediaStreamID(sessionID: UUID(), transportEpoch: 1, codecEpoch: 1)
            let shown = try decoderLikePixel(width: 64, height: 48, luma: 235), waiting = try decoderLikePixel(width: 64, height: 48, luma: 16)
            receiver.receive(try mediaFrame(stream: stream, id: 1, keyFrame: true)) { _ in }
            decoder.finish(1, .success(shown))
            try require(receiver.commit(stream: stream), "Decoded frame did not commit")
            drainCanvasDisplay()
            try require(canvas.displayedFrame === shown, "Capture does not use the frame handed to the display")
            display.acceptsFrames = false
            receiver.receive(try mediaFrame(stream: stream, id: 2, keyFrame: false)) { _ in }
            decoder.finish(2, .success(waiting))
            drainCanvasDisplay()
            try require(canvas.displayedFrame === shown, "Capture used a frame still waiting behind display backpressure")

            let snapshot = RemoteFrameSnapshot(frame: shown)
            guard let png = snapshot.pngData(), let bitmap = NSBitmapImageRep(data: png),
                  let color = bitmap.colorAt(x: 32, y: 24)?.usingColorSpace(.sRGB) else {
                throw CanvasCheckFailure("A decoder-style NV12 frame did not encode as PNG")
            }
            try require(snapshot.width == 64 && snapshot.height == 48 && bitmap.pixelsWide == 64 && bitmap.pixelsHigh == 48,
                        "Captured PNG size differs from the remote frame")
            try require(color.redComponent > 0.95 && color.greenComponent > 0.95 && color.blueComponent > 0.95,
                        "Captured PNG colors were not converted from video range: \(color)")

            window.contentView = canvas
            canvas.canControl = true
            try require(window.makeFirstResponder(canvas), "Canvas did not take fixture focus")
            var captures = 0, inputs: [RemoteInput] = []
            canvas.onCaptureFrame = { captures += 1 }
            canvas.onInput = { inputs.append($0) }
            @MainActor func key(_ type: NSEvent.EventType, _ code: UInt16, _ flags: NSEvent.ModifierFlags, _ text: String) throws -> NSEvent {
                guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text,
                    isARepeat: false, keyCode: code) else { throw CanvasCheckFailure("Could not create keyboard events") }
                return event
            }
            canvas.keyDown(with: try key(.keyDown, 1, [.control, .command], "s"))
            canvas.keyUp(with: try key(.keyUp, 1, [.control, .command], "s"))
            try require(captures == 1 && inputs.isEmpty, "The capture shortcut reached the remote Mac or did not capture")
            canvas.keyDown(with: try key(.keyDown, 1, [.command], "s"))
            try require(captures == 1 && inputs.count == 1 && inputs[0].keyCode == 1, "Plain ⌘S no longer reaches the remote Mac")
            canvas.reset()
            try require(canvas.displayedFrame == nil, "A capturable frame outlived the session")
        }

        run("Decode time leaves out the wait behind earlier frames of a burst") {
            let canvas = RemoteCanvas(frame: NSRect(x: 0, y: 0, width: 64, height: 48), videoLayer: CanvasDisplayLayerProbe())
            let decoder = CanvasDecoderProbe()
            let receiver = canvas.makeMediaReceiver(makeDecoder: { _ in decoder })
            defer { receiver.stop(); canvas.reset() }
            let times = CanvasLocked<[Double]>([])
            receiver.reportDecodeTime { value in times.update { $0.append(value) } }
            let stream = MediaStreamID(sessionID: UUID(), transportEpoch: 1, codecEpoch: 1)
            // Three frames arrive together; the decoder spends 40 ms on the first and finishes the rest at once.
            for id in 1...3 { receiver.receive(try mediaFrame(stream: stream, id: UInt64(id), keyFrame: id == 1)) { _ in } }
            Thread.sleep(forTimeInterval: 0.04)
            for id in 1...3 { decoder.finish(UInt32(id), .success(try decoderLikePixel(width: 64, height: 48, luma: 128))) }
            let measured = times.read()
            try require(measured.count == 3 && measured[0] >= 35 && measured[1] < 10 && measured[2] < 10,
                        "Waiting behind a burst counted as decode time: \(measured)")
            // An idle decoder measures from submission again.
            receiver.receive(try mediaFrame(stream: stream, id: 4, keyFrame: false)) { _ in }
            Thread.sleep(forTimeInterval: 0.02)
            decoder.finish(4, .failure(CanvasCheckFailure("Synthetic decode failure")))
            receiver.receive(try mediaFrame(stream: stream, id: 5, keyFrame: false)) { _ in }
            Thread.sleep(forTimeInterval: 0.02)
            decoder.finish(5, .success(try decoderLikePixel(width: 64, height: 48, luma: 128)))
            let later = times.read()
            try require(later.count == 4 && later[3] >= 15 && later[3] < 200, "A failed decode was timed or an idle frame lost its time: \(later)")
        }

        run("A layout before the queued display callback submits each decoded frame only once") {
            let layer = CanvasDisplayLayerProbe()
            let canvas = RemoteCanvas(frame: NSRect(x: 0, y: 0, width: 320, height: 240), videoLayer: layer)
            defer { canvas.reset() }
            let decoder = CanvasDecoderProbe()
            let receive = canvas.makeVideoReceiver(makeDecoder: { _ in decoder })
            let stream = MediaStreamID(sessionID: UUID(), transportEpoch: 1, codecEpoch: 1)
            for id in 1...2 {
                let frame = try mediaFrame(stream: stream, id: UInt64(id), keyFrame: id == 1)
                receive(frame.packet) {}
                decoder.finish(UInt32(id), .success(try canvasPixel()))
                canvas.layout()
                drainCanvasDisplay()
                try require(layer.displayedFormats.count == id, "Queued display replayed the retained frame after layout")
            }
        }

        run("A refresh presents the newest decoded sample once across a burst and a busy layer") {
            final class VisibleCanvasWindow: NSWindow {
                override var occlusionState: NSWindow.OcclusionState { [.visible] }
                override var isVisible: Bool { true }
            }
            let bounds = NSRect(x: 0, y: 0, width: 320, height: 240)
            let window = VisibleCanvasWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
            let layer = CanvasDisplayLayerProbe()
            let canvas = RemoteCanvas(frame: bounds, videoLayer: layer)
            window.contentView = canvas
            defer { canvas.reset(); window.contentView = nil }
            let decoder = CanvasDecoderProbe()
            let receive = canvas.makeVideoReceiver(makeDecoder: { _ in decoder })
            let stream = MediaStreamID(sessionID: UUID(), transportEpoch: 1, codecEpoch: 1)
            let frames = try (1...6).map { _ in try canvasPixel() }
            let packets = try (1...6).map { try mediaFrame(stream: stream, id: UInt64($0), keyFrame: $0 == 1).packet }
            let submit: (Int) -> Void = { i in
                receive(packets[i]) {}
                decoder.finish(UInt32(i + 1), .success(frames[i]))
            }
            submit(0)
            canvas.layout()
            // Drive the refresh synchronously. A real display tick between
            // the submissions would legitimately present the middle frame.
            submit(1)
            canvas.requestFramePresentation()
            submit(2)
            canvas.presentPendingFrame()
            try require(layer.displayedImage === frames[2], "First refresh missed the latest sample")
            canvas.presentPendingFrame()
            drainCanvasDisplay()
            try require(layer.displayedFormats.count == 2, "Expected the opener and one refresh, saw \(layer.displayedFormats.count) submissions")
            layer.acceptsFrames = false
            submit(3)
            canvas.presentPendingFrame()
            submit(4); submit(5)
            try require(layer.displayedImage === frames[2], "Backpressure replaced visible pixels before admission")
            layer.becomeReady(callbacks: 3)
            drainCanvasDisplay()
            try require(layer.displayedImage === frames[5] && layer.displayedFormats.count == 3, "Busy layer lost or replayed a sample")
        }

        run("Reattaching a canvas drains its pending burst even without further display ticks") {
            final class VisibleCanvasWindow: NSWindow {
                override var occlusionState: NSWindow.OcclusionState { [.visible] }
                override var isVisible: Bool { true }
            }
            // Wait for the enqueued work itself, without generating another display tick.
            @MainActor func drainPresentationQueue() throws {
                var drained = false
                DispatchQueue.main.async { drained = true }
                let deadline = ContinuousClock.now + .seconds(2)
                while !drained && ContinuousClock.now < deadline {
                    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01))
                }
                try require(drained, "The main queue did not drain during canvas reattachment")
            }
            let bounds = NSRect(x: 0, y: 0, width: 320, height: 240)
            let stream = MediaStreamID(sessionID: UUID(), transportEpoch: 1, codecEpoch: 1)
            let packets = try (1...4).map { try mediaFrame(stream: stream, id: UInt64($0), keyFrame: $0 == 1).packet }
            let frames = try packets.map { _ in try canvasPixel() }
            for count in [2, 3] {
                let source = VisibleCanvasWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
                let destination = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
                let layer = CanvasDisplayLayerProbe()
                let canvas = RemoteCanvas(frame: bounds, videoLayer: layer)
                source.contentView = canvas
                defer { canvas.reset(); canvas.removeFromSuperview() }
                let decoder = CanvasDecoderProbe()
                let receive = canvas.makeVideoReceiver(makeDecoder: { _ in decoder })
                // Drain frame 1 from layout. Queue frame 2 for VSync, then reparent while it
                // is pending, with and without a newer frame replacing it in the mailbox.
                receive(packets[0]) {}
                decoder.finish(1, .success(frames[0]))
                canvas.layout()
                receive(packets[1]) {}
                decoder.finish(2, .success(frames[1]))
                DispatchQueue.main.async {
                    if count == 3 {
                        receive(packets[2]) {}
                        decoder.finish(3, .success(frames[2]))
                    }
                    source.contentView = nil
                    destination.contentView = canvas
                    canvas.layout()
                }
                try drainPresentationQueue()
                try require(canvas.window === destination, "Canvas did not move to the destination window")
                try require(layer.displayedImage === frames[count - 1], "Window replacement stranded the last frame")
                receive(packets[3]) {}
                decoder.finish(4, .success(frames[3]))
                try drainPresentationQueue()
                try require(layer.displayedImage === frames[3], "Window replacement stranded subsequent frames")
            }
        }

        run("RemoteCanvas reuses CMVideoFormatDescription across matching frames and refreshes on dimension change") {
            let display = CanvasDisplayLayerProbe()
            let canvas = RemoteCanvas(frame: NSRect(x: 0, y: 0, width: 400, height: 300), videoLayer: display)
            let decoder = CanvasDecoderProbe()
            let receiver = canvas.makeMediaReceiver(makeDecoder: { _ in decoder })
            defer { receiver.stop(); canvas.reset() }
            let stream = MediaStreamID(sessionID: UUID(), transportEpoch: 1, codecEpoch: 1)
            let frame1 = try decoderLikePixel(width: 64, height: 48, luma: 100)
            let frame2 = try decoderLikePixel(width: 64, height: 48, luma: 180)
            let resized = try decoderLikePixel(width: 96, height: 64, luma: 210)
            receiver.receive(try mediaFrame(stream: stream, id: 1, keyFrame: true)) { _ in }
            decoder.finish(1, .success(frame1))
            try require(receiver.commit(stream: stream), "Initial stream did not commit")
            drainCanvasDisplay()
            receiver.receive(try mediaFrame(stream: stream, id: 2, keyFrame: false)) { _ in }
            decoder.finish(2, .success(frame2))
            drainCanvasDisplay()
            receiver.receive(try mediaFrame(stream: stream, id: 3, keyFrame: false)) { _ in }
            decoder.finish(3, .success(resized))
            drainCanvasDisplay()
            try require(display.displayedFormats.count == 3, "Expected three enqueued sample buffers")
            try require(display.displayedFormats[0] === display.displayedFormats[1],
                        "Matching consecutive frames recreated CMVideoFormatDescription instead of reusing the cached instance")
            try require(display.displayedFormats[1] !== display.displayedFormats[2],
                        "Resized frame reused a stale CMVideoFormatDescription")
            let resizedDimensions = CMVideoFormatDescriptionGetDimensions(display.displayedFormats[2])
            try require(resizedDimensions.width == 96 && resizedDimensions.height == 64,
                        "Resized format description had wrong dimensions: \(resizedDimensions)")
            // Ensure routine layout passes do not create and re-enqueue duplicate sample buffers when no new frame arrived.
            canvas.layout()
            canvas.layout()
            try require(display.displayedFormats.count == 3,
                        "Layout passes redundantly re-enqueued an already displayed frame: \(display.displayedFormats.count)")
        }

        run("Original 1:1 scaling centers smaller remote pictures without upscaling and maps pointer coordinates accurately") {
            let canvas = RemoteCanvas(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            canvas.remoteSize = CGSize(width: 200, height: 100)
            canvas.canControl = true
            defer { canvas.reset() }
            try require(canvas.pictureRect(for: canvas.bounds) == CGRect(x: 0, y: 50, width: 400, height: 200),
                        "Fit-window mode did not scale up to fill the width")
            canvas.scalingMode = .original1To1
            canvas.layout()
            try require(canvas.pictureRect(for: canvas.bounds) == CGRect(x: 100, y: 100, width: 200, height: 100),
                        "Original 1:1 mode did not preserve 1:1 dimensions centered in the view: \(canvas.pictureRect(for: canvas.bounds))")
            var inputs: [RemoteInput] = []
            canvas.onInput = { inputs.append($0) }
            // Outside the 1:1 picture rect (x=50 is inside fit-window rect, but outside 1:1 rect x=100..300)
            canvas.mouseDown(with: try mouse(.leftMouseDown, point: CGPoint(x: 50, y: 150)))
            try require(inputs.isEmpty, "Click outside 1:1 picture margin was not ignored")
            // Center of the 1:1 picture rect (x=200, y=150 -> normalized 0.5, 0.5)
            canvas.mouseDown(with: try mouse(.leftMouseDown, point: CGPoint(x: 200, y: 150)))
            try require(inputs.count == 1 && inputs[0].x == 0.5 && inputs[0].y == 0.5,
                        "Click inside 1:1 picture rect did not map to (0.5, 0.5): \(inputs)")
            // When the remote size is larger than the window, 1:1 mode still fits within bounds without clipping
            canvas.remoteSize = CGSize(width: 800, height: 400)
            try require(canvas.pictureRect(for: canvas.bounds) == CGRect(x: 0, y: 50, width: 400, height: 200),
                        "Oversized remote picture in 1:1 mode overflowed the window bounds")
        }

        run("Fit to window reports the drawable backing pixels independently of the remote picture") {
            final class ViewportCheckWindow: NSWindow {
                var liveResizeActive = false
                override var inLiveResize: Bool { liveResizeActive }
            }
            let frame = NSRect(x: 0, y: 0, width: 400, height: 300)
            let window = ViewportCheckWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let content = NSView(frame: frame)
            window.contentView = content
            let initialSize = content.convertFromBacking(CGSize(width: 401, height: 301))
            let canvas = RemoteCanvas(frame: CGRect(origin: .zero, size: initialSize))
            defer { canvas.reset(); window.close() }
            var changes: [VideoViewport?] = []
            canvas.onVideoViewportChange = { [weak canvas] in changes.append(canvas?.videoViewport) }
            try require(canvas.videoViewport == nil, "Detached canvas advertised a viewport")

            content.addSubview(canvas)
            let initial = VideoViewport(width: 400, height: 300)
            try require(changes == [initial], "Attached canvas did not report its backing pixel size: \(changes)")
            canvas.remoteSize = CGSize(width: 1440, height: 2560)
            canvas.layout()
            try require(changes == [initial], "A remote size change changed the reported viewport: \(changes)")

            window.liveResizeActive = true
            canvas.setFrameSize(content.convertFromBacking(CGSize(width: 503, height: 305)))
            canvas.layout()
            try require(changes == [initial], "A live drag updated the viewport before the window settled: \(changes)")
            window.liveResizeActive = false
            canvas.viewDidEndLiveResize()
            canvas.scalingMode = .original1To1
            canvas.scalingMode = .fitWindow
            canvas.removeFromSuperview()
            let resized = VideoViewport(width: 502, height: 304)
            try require(changes == [initial, resized, nil, resized, nil],
                        "Resize, 1:1 mode or detachment lost the viewport transition: \(changes)")
        }

        run("Retina 1:1 displays one backing pixel per source pixel and hit-tests the displayed picture") {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let display = CanvasDisplayLayerProbe()
            let canvas = RemoteCanvas(frame: window.contentView!.bounds, videoLayer: display)
            defer { canvas.reset(); window.close() }
            window.contentView = canvas
            // Exercise two backing pixels per view point on both standard and Retina test displays.
            let pixels = canvas.convertToBacking(canvas.bounds)
            canvas.bounds.size = CGSize(width: pixels.width / 2, height: pixels.height / 2)
            canvas.remoteSize = CGSize(width: 201, height: 101)
            canvas.scalingMode = .original1To1
            canvas.canControl = true
            canvas.layout()
            let picture = display.frame
            let backing = canvas.convertToBacking(picture)
            try require(backing.size == canvas.remoteSize && backing.origin.x == backing.origin.x.rounded()
                        && backing.origin.y == backing.origin.y.rounded(),
                        "Source pixels did not land on individual backing pixels: \(backing)")
            var inputs: [RemoteInput] = []
            canvas.onInput = { inputs.append($0) }
            let target = NSPoint(x: picture.minX + picture.width * 0.75, y: picture.midY)
            canvas.mouseDown(with: try mouse(.leftMouseDown, point: canvas.convert(target, to: nil)))
            try require(inputs.count == 1 && abs(inputs[0].x - 0.75) < 0.001 && abs(inputs[0].y - 0.5) < 0.001,
                        "Input disagreed with the Retina video layer's geometry: \(inputs)")
        }

        run("Side mouse buttons and hardware relative pointer deltas map to scaled remote desktop coordinates") {
            let canvas = RemoteCanvas(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            canvas.remoteSize = CGSize(width: 800, height: 400) // pictureRect is 400x200 -> 2x scale on X and Y
            canvas.canControl = true
            defer { canvas.reset() }
            var inputs: [RemoteInput] = []
            canvas.onInput = { inputs.append($0) }

            @MainActor
            func sideMouse(_ type: CGEventType, buttonNumber: UInt32, dx: Int64 = 0, dy: Int64 = 0) throws -> NSEvent {
                guard let cg = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: .zero,
                                       mouseButton: CGMouseButton(rawValue: buttonNumber)!) else {
                    throw CanvasCheckFailure("Could not construct side-button mouse event")
                }
                cg.setIntegerValueField(.mouseEventButtonNumber, value: Int64(buttonNumber))
                cg.setIntegerValueField(.mouseEventClickState, value: 1)
                cg.setIntegerValueField(.mouseEventDeltaX, value: dx)
                cg.setIntegerValueField(.mouseEventDeltaY, value: dy)
                return try nativeEvent(cg, point: CGPoint(x: 200, y: 150))
            }

            canvas.otherMouseDown(with: try sideMouse(.otherMouseDown, buttonNumber: 3))
            canvas.otherMouseDragged(with: try sideMouse(.otherMouseDragged, buttonNumber: 3, dx: 7, dy: -5))
            canvas.otherMouseUp(with: try sideMouse(.otherMouseUp, buttonNumber: 3))
            canvas.otherMouseDown(with: try sideMouse(.otherMouseDown, buttonNumber: 4))
            canvas.otherMouseUp(with: try sideMouse(.otherMouseUp, buttonNumber: 4))

            try require(inputs.map(\.kind) == [.down, .drag, .up, .down, .up],
                        "Side-button event sequence was dropped or reordered")
            try require(inputs.map(\.button) == [3, 3, 3, 4, 4],
                        "Mouse4/Mouse5 button numbers were clamped to middle button: \(inputs.map(\.button))")
            try require(inputs[1].pointerDeltaX == 14 && inputs[1].pointerDeltaY == -10,
                        "Hardware drag delta did not scale to remoteSize/pictureRect: (\(String(describing: inputs[1].pointerDeltaX)), \(String(describing: inputs[1].pointerDeltaY)))")
            try require(inputs[0].pointerDeltaX == nil && inputs[2].pointerDeltaX == nil,
                        "Button down/up acquired pointer deltas")
            try inputs.forEach { try $0.validate() }
        }

        run("Canvas drag-and-drop highlights valid local files using an isolated drag pasteboard and forwards URLs") {
            @MainActor
            final class SyntheticDraggingInfo: NSObject, NSDraggingInfo {
                let draggingPasteboard: NSPasteboard
                let draggingDestinationWindow: NSWindow?
                init(pasteboard: NSPasteboard, window: NSWindow? = nil) {
                    self.draggingPasteboard = pasteboard
                    self.draggingDestinationWindow = window
                }
                var draggingSourceOperationMask: NSDragOperation { .copy }
                var draggingLocation: NSPoint { NSPoint(x: 120, y: 90) }
                var draggedImageLocation: NSPoint { .zero }
                var draggedImage: NSImage? { nil }
                var draggingSource: Any? { nil }
                var draggingSequenceNumber: Int { 1 }
                func slideDraggedImage(to screenPoint: NSPoint) {}
                var animatesToDestination: Bool = false
                var draggingFormation: NSDraggingFormation = .default
                var numberOfValidItemsForDrop: Int = 1
                func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions = [],
                                            for view: NSView?, classes classArray: [AnyClass],
                                            searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
                                            using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
                var springLoadingHighlight: NSSpringLoadingHighlight { .none }
                func resetSpringLoading() {}
            }

            let dragPasteboard = NSPasteboard.withUniqueName()
            defer { dragPasteboard.releaseGlobally() }
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("quietdesk-drop-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let fileA = tempDir.appendingPathComponent("report.pdf")
            let fileB = tempDir.appendingPathComponent("slides.key")
            try Data([1, 2, 3]).write(to: fileA)
            try Data([4, 5, 6]).write(to: fileB)

            let canvas = RemoteCanvas(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            defer { canvas.reset() }
            try require(canvas.registeredDraggedTypes.contains(.fileURL),
                        "Canvas did not register for .fileURL drag-and-drop")

            var acceptedCheckCount = 0
            var droppedBatches: [[URL]] = []
            var activityCount = 0
            canvas.canAcceptFileDrop = { urls in
                acceptedCheckCount += 1
                return !urls.isEmpty
            }
            canvas.onDropFiles = { urls in
                droppedBatches.append(urls)
                return true
            }
            canvas.onUserActivity = { activityCount += 1 }

            // Plain text on drag pasteboard should be rejected without targeting highlight
            dragPasteboard.clearContents()
            dragPasteboard.setString("not-a-file", forType: .string)
            let textDrag = SyntheticDraggingInfo(pasteboard: dragPasteboard)
            try require(canvas.draggingEntered(textDrag) == [] && !canvas.isFileDropTargeted,
                        "Non-file drag targeted canvas")

            // Duplicate file URLs on isolated drag pasteboard are deduplicated and accepted
            dragPasteboard.clearContents()
            dragPasteboard.writeObjects([fileA as NSURL, fileB as NSURL, fileA as NSURL])
            let fileDrag = SyntheticDraggingInfo(pasteboard: dragPasteboard)
            try require(canvas.draggingEntered(fileDrag) == .copy && canvas.isFileDropTargeted,
                        "Valid file drag did not enter targeted copy state")
            canvas.draggingExited(fileDrag)
            try require(!canvas.isFileDropTargeted, "draggingExited did not clear drop highlight")

            try require(canvas.draggingEntered(fileDrag) == .copy && canvas.isFileDropTargeted,
                        "Re-entering file drag did not restore highlight")
            try require(canvas.performDragOperation(fileDrag), "performDragOperation failed for valid files")
            try require(!canvas.isFileDropTargeted && activityCount == 1 && acceptedCheckCount >= 2,
                        "performDragOperation left highlight active or skipped user activity")
            try require(droppedBatches.count == 1 && droppedBatches[0] == [fileA.standardizedFileURL, fileB.standardizedFileURL],
                        "Dropped URLs were not standardized and deduplicated: \(droppedBatches)")

            // Suspended input rejects drag operations and clears highlight
            _ = canvas.draggingEntered(fileDrag)
            canvas.pointerInputSuspended = true
            try require(!canvas.isFileDropTargeted && canvas.draggingEntered(fileDrag) == []
                        && !canvas.performDragOperation(fileDrag),
                        "Suspended canvas accepted file drop")
        }

        run("Relative mouse cursor lock engages on click, scales unbounded deltas and immediately unlocks on every escape hatch") {
            @MainActor
            final class MockMouseAssociator: MouseCursorAssociating {
                var associated = true
                var hidden = false
                var warpedPoints: [CGPoint] = []
                func setCursorAssociated(_ associated: Bool) { self.associated = associated }
                func warpCursor(to quartzScreenPoint: CGPoint) { warpedPoints.append(quartzScreenPoint) }
                func setCursorHidden(_ hidden: Bool) { self.hidden = hidden }
            }

            final class SyntheticKeyWindow: NSWindow {
                var syntheticKey = true
                override var isKeyWindow: Bool { syntheticKey }
                override var canBecomeKey: Bool { true }
            }

            let associator = MockMouseAssociator()
            var appActive = true
            let window = SyntheticKeyWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                                            styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }

            let canvas = RemoteCanvas(
                frame: NSRect(x: 0, y: 0, width: 400, height: 300),
                videoLayer: AVSampleBufferDisplayLayer(),
                mouseAssociator: associator,
                isApplicationActive: { appActive }
            )
            defer { canvas.reset() }
            canvas.remoteSize = CGSize(width: 800, height: 600) // 2x scale vs 400x300 canvas
            canvas.canControl = true
            canvas.supportsRelativeMouse = true
            canvas.relativeMouseEnabled = true
            window.contentView = canvas

            var inputs: [RemoteInput] = []
            var captureStates: [Bool] = []
            canvas.onInput = { inputs.append($0) }
            canvas.onRelativeMouseCaptureChanged = { captureStates.append($0) }

            // Before focusing the canvas, cursor must remain associated and visible.
            try require(!canvas.isRelativeMouseCaptured && associator.associated && !associator.hidden,
                        "Cursor locked before user clicked into canvas")

            // Clicking at window (300, 225) -> flipped canvas (300, 75) sends initial absolute click (0.75, 0.25) and locks cursor.
            let initialClick = try mouse(.leftMouseDown, point: CGPoint(x: 300, y: 225), clicks: 1)
            canvas.mouseDown(with: initialClick)
            try require(inputs.count == 1 && inputs[0].kind == .down && inputs[0].relativeMouse == nil
                        && abs(inputs[0].x - 0.75) < 0.001 && abs(inputs[0].y - 0.25) < 0.001,
                        "Initial click before lock lost exact target coordinates: \(inputs)")
            try require(canvas.isRelativeMouseCaptured && !associator.associated && associator.hidden
                        && !associator.warpedPoints.isEmpty && captureStates.last == true,
                        "Canvas click did not engage relative mouse capture")
            canvas.mouseUp(with: try mouse(.leftMouseUp, point: CGPoint(x: 200, y: 150), clicks: 1))

            // While locked, a mouseMoved with hardware delta (+40, -15) scales 2x to (+80, -30) with relativeMouse=true.
            inputs.removeAll()
            guard let cgMove = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: .zero, mouseButton: .left) else {
                throw CanvasCheckFailure("Could not construct relative mouse CGEvent")
            }
            cgMove.setIntegerValueField(.mouseEventDeltaX, value: 40)
            cgMove.setIntegerValueField(.mouseEventDeltaY, value: -15)
            let relMove = try nativeEvent(cgMove, point: CGPoint(x: 200, y: 150))
            canvas.mouseMoved(with: relMove)
            try require(inputs.count == 1 && inputs[0].kind == .move && inputs[0].relativeMouse == true
                        && inputs[0].pointerDeltaX == 80 && inputs[0].pointerDeltaY == -30,
                        "Locked relative move did not emit scaled relativeMouse deltas: \(inputs)")

            // Escape hatch 1: ⌃⌥Esc (keyCode 53) immediately unlocks cursor.
            guard let escCG = CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: true) else {
                throw CanvasCheckFailure("Could not construct Escape CGEvent")
            }
            escCG.flags = [.maskControl, .maskAlternate]
            guard let escEvent = NSEvent(cgEvent: escCG) else { throw CanvasCheckFailure("Could not bridge Escape NSEvent") }
            canvas.keyDown(with: escEvent)
            try require(!canvas.isRelativeMouseCaptured && associator.associated && !associator.hidden,
                        "⌃⌥Esc did not immediately unlock relative mouse")

            // Re-lock and verify Escape hatch 2: pointerInputSuspended = true
            canvas.mouseDown(with: initialClick)
            try require(canvas.isRelativeMouseCaptured && !associator.associated, "Failed to re-lock for suspend test")
            canvas.pointerInputSuspended = true
            try require(!canvas.isRelativeMouseCaptured && associator.associated && !associator.hidden,
                        "pointerInputSuspended=true did not unlock relative mouse")
            canvas.pointerInputSuspended = false
            try require(canvas.isRelativeMouseCaptured && !associator.associated,
                        "Resuming pointer input while still focused did not re-engage lock")

            // Escape hatch 3: NSWindow.didResignKeyNotification
            window.syntheticKey = false
            NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
            try require(!canvas.isRelativeMouseCaptured && associator.associated && !associator.hidden,
                        "Window resigning key did not unlock relative mouse")

            // Re-lock and verify Escape hatch 4: NSApplication.didResignActiveNotification
            window.syntheticKey = true
            canvas.mouseDown(with: initialClick)
            try require(canvas.isRelativeMouseCaptured, "Failed to re-lock for app deactivation test")
            appActive = false
            NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
            try require(!canvas.isRelativeMouseCaptured && associator.associated && !associator.hidden,
                        "Application deactivation did not unlock relative mouse")

            // Re-lock and verify Escape hatch 5 & 6: relativeMouseEnabled=false and canControl=false
            appActive = true
            canvas.mouseDown(with: initialClick)
            try require(canvas.isRelativeMouseCaptured, "Failed to re-lock for toggle test")
            canvas.relativeMouseEnabled = false
            try require(!canvas.isRelativeMouseCaptured && associator.associated && !associator.hidden,
                        "Disabling relativeMouseEnabled did not unlock cursor")
            canvas.relativeMouseEnabled = true
            try require(canvas.isRelativeMouseCaptured, "Re-enabling relativeMouseEnabled while focused did not lock")
            canvas.canControl = false
            try require(!canvas.isRelativeMouseCaptured && associator.associated && !associator.hidden,
                        "canControl=false did not unlock cursor")
        }

        run("Trackpad magnify, rotate and smartMagnify gestures gate on capability and cancel cleanly on exit") {
            @MainActor
            func gestureEvent(hidType: Int64, value: Double?, phase: Int64, point: CGPoint = CGPoint(x: 100, y: 150)) throws -> NSEvent {
                guard let cg = CGEvent(source: nil) else { throw CanvasCheckFailure("Could not create gesture CGEvent") }
                cg.type = CGEventType(rawValue: 29)!
                cg.flags = .maskCommand
                cg.setIntegerValueField(CGEventField(rawValue: 110)!, value: hidType)
                if let value { cg.setDoubleValueField(CGEventField(rawValue: 113)!, value: value) }
                cg.setIntegerValueField(CGEventField(rawValue: 132)!, value: phase)
                return try nativeEvent(cg, point: point)
            }

            let canvas = RemoteCanvas(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            defer { canvas.reset() }
            canvas.remoteSize = CGSize(width: 400, height: 200)
            canvas.canControl = true
            var inputs: [RemoteInput] = []
            canvas.onInput = { inputs.append($0) }

            // Legacy host (forwardsTrackpadGestures == false): zero gesture inputs may be sent!
            canvas.magnify(with: try gestureEvent(hidType: 8, value: 0.25, phase: 2))
            canvas.rotate(with: try gestureEvent(hidType: 5, value: 15.0, phase: 2))
            canvas.smartMagnify(with: try gestureEvent(hidType: 22, value: nil, phase: 4))
            try require(inputs.isEmpty, "Legacy host received unnegotiated trackpad gestures: \(inputs)")

            // Negotiated host (forwardsTrackpadGestures == true): gestures carry exact coordinates, values & phases
            canvas.forwardsTrackpadGestures = true
            canvas.magnify(with: try gestureEvent(hidType: 8, value: 0.5, phase: 1))
            canvas.magnify(with: try gestureEvent(hidType: 8, value: 0.25, phase: 2))
            canvas.rotate(with: try gestureEvent(hidType: 5, value: -30.0, phase: 1))
            canvas.smartMagnify(with: try gestureEvent(hidType: 22, value: nil, phase: 4))
            try require(inputs.map(\.kind) == [.magnify, .magnify, .rotate, .smartMagnify],
                        "Unexpected gesture kinds: \(inputs.map(\.kind))")
            try require(inputs[0].x == 0.25 && inputs[0].y == 0.5 && inputs[0].gesturePhase == .began && inputs[0].magnification == 0.5
                        && inputs[1].gesturePhase == .changed && inputs[1].magnification == 0.25
                        && inputs[2].gesturePhase == .began && inputs[2].rotation == -30.0,
                        "Gesture metadata or letterboxing mapping was altered: \(inputs)")
            try inputs.forEach { try $0.validate() }

            // Leaving the picture cancels both active magnify and rotate gestures explicitly
            inputs.removeAll()
            let outside = try mouse(.mouseMoved, point: CGPoint(x: 350, y: 10)) // inside letterboxing (pictureRect y is 50..250)
            canvas.mouseMoved(with: outside)
            try require(inputs.count == 2
                        && inputs[0].kind == .magnify && inputs[0].magnification == 0 && inputs[0].gesturePhase == .cancelled
                        && inputs[1].kind == .rotate && inputs[1].rotation == 0 && inputs[1].gesturePhase == .cancelled,
                        "Entering letterboxing did not cancel open magnify and rotate gestures: \(inputs)")
            try inputs.forEach { try $0.validate() }
        }

        do {
            let size = CGSize(width: 900, height: 600)
            let canvas = RemoteCanvas(frame: NSRect(origin: .zero, size: size))
            canvas.remoteSize = size
            canvas.canControl = true
            var inputs: [RemoteInput.Kind] = [], exits = 0, canary = 0, bar = CGRect.zero
            canvas.onInput = { inputs.append($0.kind) }
            let controller = FullScreenToolbarController()
            let interaction = OffscreenInteraction(size: size, content: ToolbarRoutingFixture(
                controller: controller, canvas: canvas, size: size, leaveFullScreen: { exits += 1 },
                canary: { canary += 1 }, measured: { bar = $0 }))
            defer { interaction.close() }
            let name = "The full-screen toolbar takes clicks only on itself and only while it shows"
            try? interaction.click(at: CGPoint(x: 10, y: 10))
            if canary != 1 {
                print("SKIP \(name): this session delivers no pointer events to an off-screen SwiftUI window")
            } else {
                run(name) {
                    // Points are given from the top-left corner, as the layout is; events count from the bottom.
                    @MainActor func click(x: CGFloat, fromTop: CGFloat) throws -> [RemoteInput.Kind] {
                        inputs.removeAll()
                        try interaction.click(at: CGPoint(x: x, y: size.height - fromTop))
                        return inputs
                    }
                    let pressed: [RemoteInput.Kind] = [.down, .up]
                    let middle = FullScreenToolbarReveal.toolbarTop + FullScreenToolbarReveal.toolbarHeight / 2
                    // Hidden, nothing lies over the picture: where the toolbar will be and the edge that brings it.
                    let hiddenMiddle = try click(x: size.width / 2, fromTop: middle)
                    let hiddenEdge = try click(x: size.width / 2, fromTop: 1)
                    try require(hiddenMiddle == pressed && hiddenEdge == pressed && exits == 0,
                                "A hidden toolbar kept clicks from the remote picture: \(hiddenMiddle), \(hiddenEdge)")
                    controller.sample(.edge, buttonPressed: false, now: 100)
                    controller.sample(.edge, buttonPressed: false, now: 101)
                    interaction.settle()
                    try require(controller.revealed && bar.width > 120 && bar.width < 420
                                && abs(bar.midX - size.width / 2) < 1 && abs(bar.minY - FullScreenToolbarReveal.toolbarTop) < 1
                                && abs(bar.height - FullScreenToolbarReveal.toolbarHeight) < 1,
                                "The toolbar did not appear centred below the top edge: \(bar)")
                    // Its first button answers, and neither that click nor one on its rim reaches the picture.
                    let onButton = try click(x: bar.minX + 40, fromTop: bar.midY)
                    try require(onButton.isEmpty && exits == 1,
                                "The toolbar button did not answer, or the picture received its click: \(exits), \(onButton)")
                    let onRim = try click(x: bar.minX + 3, fromTop: bar.midY)
                    try require(onRim.isEmpty && exits == 1,
                                "A click on the rim of the toolbar went through to the picture or pressed a button: \(exits), \(onRim)")
                    // Beside it, below it and at the edge above it the picture is still in reach.
                    let beside = try click(x: bar.minX - 12, fromTop: bar.midY)
                    let below = try click(x: bar.midX, fromTop: bar.maxY + 10)
                    let above = try click(x: bar.midX, fromTop: 1)
                    try require(beside == pressed && below == pressed && above == pressed && exits == 1,
                                "The toolbar kept clicks around it from the remote picture: \(beside), \(below), \(above)")
                    let pin = try click(x: bar.maxX - 20, fromTop: bar.midY)
                    try require(pin.isEmpty, "Pinning the toolbar leaked input to the remote picture")
                    controller.stop()
                    interaction.settle()
                    try require(abs(bar.minY) < 1, "The pinned toolbar was not flush with the top: \(bar)")
                    let pinnedRim = try click(x: bar.minX + 3, fromTop: bar.midY)
                    try require(pinnedRim.isEmpty, "The pinned toolbar no longer intercepted clicks")
                    let handle = try click(x: bar.minX + 18, fromTop: bar.midY)
                    try require(handle.isEmpty && exits == 1, "A handle click reached the picture or pressed another control")
                    let unpin = try click(x: bar.maxX - 20, fromTop: bar.midY)
                    try require(unpin.isEmpty, "Unpinning the toolbar leaked input to the remote picture")
                    interaction.settle()
                    let afterwards = try click(x: bar.midX, fromTop: bar.midY)
                    try require(!controller.revealed && afterwards == pressed,
                                "A toolbar that left still kept clicks from the remote picture: \(afterwards)")
                }
            }
        }

        if !activationOnly {
            let size = CGSize(width: 1100, height: 420)
            let canvas = RemoteCanvas(frame: NSRect(origin: .zero, size: size))
            canvas.remoteSize = size
            canvas.canControl = true
            var inputs: [RemoteInput.Kind] = [], canary = 0, bar = CGRect.zero, strip = CGRect.zero
            canvas.onInput = { inputs.append($0.kind) }
            let eight = FullScreenToolbarMetricsConfig(enabled: FullScreenToolbarMetric.allCases)
            let interaction = OffscreenInteraction(size: size, content: PinnedToolbarMetricsFixture(
                canvas: canvas, size: size, config: eight, canary: { canary += 1 },
                measured: { bar = $0 }, stripMeasured: { strip = $0 }))
            defer { interaction.close() }
            let name = "Pinned toolbar keeps the route capsule within 36pt and intercepts its clicks"
            try? interaction.click(at: CGPoint(x: 10, y: 10))
            if canary != 1 {
                print("SKIP \(name): this session delivers no pointer events to an off-screen SwiftUI window")
            } else {
                run(name) {
                    interaction.settle()
                    try require(abs(bar.minY) < 1 && abs(bar.height - FullScreenToolbarReveal.toolbarHeight) < 1
                                && strip.width > 160 && strip.height <= FullScreenToolbarReveal.toolbarHeight,
                                "Route capsule broke toolbar height or geometry: bar=\(bar), strip=\(strip)")
                    inputs.removeAll()
                    try interaction.click(at: CGPoint(x: strip.midX, y: size.height - strip.midY))
                    try require(inputs.isEmpty, "Clicking the integrated toolbar metrics leaked input to the remote picture: \(inputs)")
                    inputs.removeAll()
                    try interaction.click(at: CGPoint(x: strip.midX, y: size.height - (bar.maxY + 12)))
                    try require(inputs == [.down, .up], "Picture below the integrated toolbar did not receive clicks: \(inputs)")
                }
            }
        }

        if !activationOnly {
            let size = CGSize(width: 1100, height: 640)
            let canvas = RemoteCanvas(frame: NSRect(origin: .zero, size: size))
            canvas.remoteSize = size
            canvas.canControl = true
            let state = FourEdgeDockFixture.StateBox()
            var inputs: [RemoteInput.Kind] = []
            var controlsClicks = 0, canary = 0
            var bar = CGRect.zero, controlsFrame = CGRect.zero, metricsFrame = CGRect.zero
            canvas.onInput = { inputs.append($0.kind) }
            let eight = FullScreenToolbarMetricsConfig(enabled: FullScreenToolbarMetric.allCases)
            let interaction = OffscreenInteraction(size: size, content: FourEdgeDockFixture(
                state: state, canvas: canvas, size: size, config: eight,
                onControls: { controlsClicks += 1 },
                onCanary: { canary += 1 },
                measuredBar: { bar = $0 },
                measuredControls: { controlsFrame = $0 },
                measuredMetrics: { metricsFrame = $0 }
            ))
            defer { interaction.close() }
            let name = "Full-screen toolbar docks to all 4 edges, switches vertically on left/right, and routes integrated controls cleanly"
            try? interaction.click(at: CGPoint(x: 10, y: 10))
            if canary != 1 {
                print("SKIP \(name): this session delivers no pointer events to an off-screen SwiftUI window")
            } else {
                run(name) {
                    interaction.settle()
                    // 1. Starts horizontally docked flush to top edge.
                    try require(abs(bar.minY) < 1 && abs(bar.height - FullScreenToolbarReveal.toolbarHeight) < 1
                                && bar.width > bar.height,
                                "Initial top toolbar was not horizontal and flush at top: \(bar)")

                    // 2. Dragging the handle from top edge across to the right edge snaps to trailing (vertical).
                    let handlePoint = CGPoint(x: bar.minX + 12, y: size.height - bar.midY)
                    try interaction.send(.leftMouseDown, at: handlePoint)
                    let targetDrag = CGPoint(x: size.width - 14, y: size.height / 2)
                    for step in 1...8 {
                        let t = CGFloat(step) / 8
                        let pt = CGPoint(
                            x: handlePoint.x + (targetDrag.x - handlePoint.x) * t,
                            y: handlePoint.y + (targetDrag.y - handlePoint.y) * t
                        )
                        try interaction.send(.leftMouseDragged, at: pt)
                    }
                    try interaction.send(.leftMouseUp, at: targetDrag)
                    interaction.settle()
                    try require(state.edge == .trailing && abs(bar.maxX - size.width) < 2 && bar.height > bar.width && bar.width <= 84,
                                "Dragging toolbar to right edge did not snap vertically flush to trailing edge: edge=\(state.edge), bar=\(bar)")

                    // 3. Integrated controls button & vertical 8-metric strip work and never leak input to RemoteCanvas.
                    inputs.removeAll()
                    try interaction.click(at: CGPoint(x: controlsFrame.midX, y: size.height - controlsFrame.midY))
                    try require(controlsClicks == 1 && inputs.isEmpty,
                                "Integrated controls button in vertical toolbar did not fire cleanly: clicks=\(controlsClicks), inputs=\(inputs)")
                    inputs.removeAll()
                    try interaction.click(at: CGPoint(x: metricsFrame.midX, y: size.height - metricsFrame.midY))
                    try require(inputs.isEmpty, "Clicking vertical metrics strip leaked input to remote picture: \(inputs)")
                    inputs.removeAll()
                    try interaction.click(at: CGPoint(x: bar.minX - 24, y: size.height - bar.midY))
                    try require(inputs == [.down, .up], "Canvas beside vertical trailing toolbar did not receive clicks: \(inputs)")

                    // 4. Switching to leading (vertical left) and bottom (horizontal bottom) docks flush to each edge.
                    state.edge = .leading
                    state.position = 0.5
                    interaction.settle()
                    try require(abs(bar.minX) < 2 && bar.height > bar.width && bar.width <= 84,
                                "Leading edge toolbar did not dock vertically flush to left: \(bar)")

                    state.edge = .bottom
                    state.position = 0.5
                    interaction.settle()
                    try require(abs(bar.maxY - size.height) < 2 && abs(bar.height - FullScreenToolbarReveal.toolbarHeight) < 1
                                && bar.width > bar.height,
                                "Bottom edge toolbar did not dock horizontally flush to bottom: \(bar)")
                }
            }
        }

        if !activationOnly {
            let size = CGSize(width: 960, height: 540)
            let canvas = RemoteCanvas(frame: NSRect(origin: .zero, size: CGSize(width: 960, height: 476)))
            canvas.remoteSize = CGSize(width: 1920, height: 1080)
            canvas.canControl = true
            var inputs: [RemoteInput.Kind] = []
            var selectedTab2 = 0, openedControls = 0, bottomCanary = 0
            var tab2Frame = CGRect.zero, controlsFrame = CGRect.zero, bottomFrame = CGRect.zero
            canvas.onInput = { inputs.append($0.kind) }

            let window = NSWindow(
                contentRect: NSRect(origin: .zero, size: size),
                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.titlebarSeparatorStyle = .none
            window.toolbar = nil
            let hosting = NSHostingView(rootView: WindowedChromeFixture(
                canvas: canvas,
                onSelectSecondDisplay: { selectedTab2 += 1 },
                onOpenControls: { openedControls += 1 },
                onCanary: { bottomCanary += 1 },
                onMeasureTab2: { tab2Frame = $0 },
                onMeasureControls: { controlsFrame = $0 },
                onMeasureBottomBar: { bottomFrame = $0 }
            ))
            window.contentView = hosting
            window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
            window.orderFrontRegardless()
            defer { window.close() }

            func settleWindow() {
                for _ in 0..<4 {
                    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
                    hosting.layoutSubtreeIfNeeded()
                }
            }
            var eventNumber = 0
            func clickWindow(at point: CGPoint) throws {
                for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
                    eventNumber += 1
                    guard let event = NSEvent.mouseEvent(
                        with: type, location: point, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, eventNumber: eventNumber, clickCount: 1,
                        pressure: type == .leftMouseUp ? 0 : 1
                    ) else { throw CanvasCheckFailure("Could not build windowed chrome click") }
                    window.sendEvent(event)
                    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.02))
                }
                settleWindow()
            }

            settleWindow()
            let contentHeight = hosting.bounds.height
            let name = "Hidden-titlebar windowed chrome exposes clickable display tabs, right controls, and bottom status bar"
            if bottomFrame.height > 0 {
                try? clickWindow(at: CGPoint(x: 40, y: contentHeight - bottomFrame.midY))
            }
            if bottomCanary != 1 {
                print("SKIP \(name): this session delivers no pointer events to an off-screen titled SwiftUI window (bottom=\(bottomFrame), tab2=\(tab2Frame), controls=\(controlsFrame))")
            } else {
                run(name) {
                    let zoomMaxX = window.standardWindowButton(.zoomButton).map { $0.convert($0.bounds, to: nil).maxX } ?? 0
                    try require(window.titleVisibility == .hidden && window.titlebarAppearsTransparent
                                && window.styleMask.contains(.fullSizeContentView) && window.toolbar == nil,
                                "Window chrome lost hidden transparent full-size titlebar settings")
                    try require(tab2Frame.minY >= 0 && tab2Frame.maxY <= 37 && tab2Frame.minX >= zoomMaxX,
                                "Display tab 2 was occluded or collided with traffic lights: tab2=\(tab2Frame), zoomMaxX=\(zoomMaxX)")
                    try require(controlsFrame.minY >= 0 && controlsFrame.maxY <= 37 && controlsFrame.maxX <= size.width,
                                "Right control button was not inside the 36pt fused titlebar: \(controlsFrame)")
                    try require(abs(bottomFrame.height - 28) < 1 && abs(bottomFrame.maxY - contentHeight) < 2,
                                "Bottom real-time status bar was not anchored at bottom: \(bottomFrame) vs height \(contentHeight)")
                    inputs.removeAll()
                    try clickWindow(at: CGPoint(x: tab2Frame.midX, y: contentHeight - tab2Frame.midY))
                    try require(selectedTab2 == 1 && inputs.isEmpty,
                                "Clicking display tab 2 in the fused titlebar did not fire or leaked to canvas: selected=\(selectedTab2), inputs=\(inputs), tab2=\(tab2Frame), hit=\(String(describing: window.contentView?.superview?.hitTest(CGPoint(x: tab2Frame.midX, y: contentHeight - tab2Frame.midY))))")
                    inputs.removeAll()
                    try clickWindow(at: CGPoint(x: controlsFrame.midX, y: contentHeight - controlsFrame.midY))
                    try require(openedControls == 1 && inputs.isEmpty,
                                "Clicking right controls in the fused titlebar did not fire or leaked to canvas: opened=\(openedControls), inputs=\(inputs), controls=\(controlsFrame), hit=\(String(describing: window.contentView?.superview?.hitTest(CGPoint(x: controlsFrame.midX, y: contentHeight - controlsFrame.midY))))")
                    inputs.removeAll()
                    try clickWindow(at: CGPoint(x: size.width / 2, y: contentHeight / 2))
                    try require(inputs == [.down, .up],
                                "Remote canvas between fused top bar and bottom status bar did not receive clicks: \(inputs)")
                }
            }
        }

        run("A session window takes the shape of the remote picture when it becomes known and after an edge is dragged") {
            // A window that is never shown: 28 pt of title bar above the picture and 40 pt of status bar below it.
            let screen = CGRect(x: 0, y: 0, width: 1728, height: 1050)
            let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 1220, height: 750),
                                  styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.minSize = NSSize(width: 720, height: 580)
            defer { window.close() }
            let content = NSView(frame: NSRect(x: 0, y: 0, width: 1220, height: 750))
            let canvas = RemoteCanvas(frame: NSRect(x: 0, y: 40, width: 1220, height: 710))
            canvas.autoresizingMask = [.width, .height]
            content.addSubview(canvas)
            window.contentView = content
            let chrome = window.frame.height - canvas.bounds.height
            var enabled = false
            let fit = SessionWindowFit()
            fit.enabled = { enabled }
            fit.visibleFrame = { _ in screen }
            canvas.onRemoteSizeChange = { fit.pictureChanged() }
            canvas.onLayout = { fit.canvasLaidOut() }
            fit.attach(window: window, canvas: canvas)
            func area() -> CGSize { canvas.bounds.size }
            func drag(_ change: (inout CGRect) -> Void) {
                NotificationCenter.default.post(name: NSWindow.willStartLiveResizeNotification, object: window)
                var frame = window.frame
                change(&frame)
                window.setFrame(frame, display: false)
                NotificationCenter.default.post(name: NSWindow.didEndLiveResizeNotification, object: window)
            }
            let start = window.frame

            // Before the session shows a picture the window is left alone; the layout pass after it connects fits it.
            canvas.remoteSize = CGSize(width: 3840, height: 2160)
            try require(window.frame == start, "The window moved before the session showed a picture: \(window.frame)")
            enabled = true
            canvas.needsLayout = true
            content.layoutSubtreeIfNeeded()
            // The fit follows the layout pass rather than resizing the window inside it.
            try require(window.frame == start, "The window was resized inside the layout pass")
            var fitQueueDrained = false
            DispatchQueue.main.async { fitQueueDrained = true }
            let deadline = ContinuousClock.now + .seconds(2)
            while !fitQueueDrained && ContinuousClock.now < deadline {
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01))
            }
            try require(fitQueueDrained, "The main queue did not drain after the layout pass")
            try require(area() == CGSize(width: 1220, height: 686), "A 16:9 picture did not set the height: \(area())")
            try require(window.frame.minX == start.minX && window.frame.maxY == start.maxY && window.frame.width == start.width,
                        "Fitting moved the top-left corner or the width: \(window.frame)")
            try require(abs(window.frame.height - area().height - chrome) < 0.5, "What surrounds the picture changed its size")

            // The host switches to a screen of another shape: the width stays and the height follows.
            canvas.remoteSize = CGSize(width: 3024, height: 1964)
            try require(area() == CGSize(width: 1220, height: 792) && window.frame.maxY == start.maxY, "A narrower picture did not grow the height: \(area())")
            let fittedBacking = canvas.convertToBacking(area())
            let expectedViewport = VideoViewport(width: 2 * Int(fittedBacking.width / 2), height: 2 * Int(fittedBacking.height / 2))
            try require(canvas.videoViewport == expectedViewport,
                        "SessionWindowFit did not synchronously update videoViewport after resizing: \(String(describing: canvas.videoViewport)) vs \(expectedViewport)")
            // The same screen at another scale is the same shape: nothing moves.
            let settled = window.frame
            canvas.remoteSize = CGSize(width: 1920, height: 1247)
            try require(window.frame == settled, "Another scale of the same screen moved the window: \(window.frame)")
            canvas.remoteSize = CGSize(width: 3840, height: 2160)
            try require(area() == CGSize(width: 1220, height: 686), "Returning to the first screen did not restore its shape: \(area())")

            // The right edge dragged out by 180 pt: the height follows, downwards, and the window grows.
            var before = window.frame
            drag { $0.size.width += 180 }
            try require(area() == CGSize(width: 1400, height: 788), "A wider drag did not grow the height: \(area())")
            try require(window.frame.minX == before.minX && window.frame.maxY == before.maxY, "A drag of the right edge moved the top-left corner")
            // The left edge dragged in by 200 pt: the right edge stays where it is.
            before = window.frame
            drag { $0.origin.x += 200; $0.size.width -= 200 }
            try require(area() == CGSize(width: 1200, height: 675) && window.frame.maxX == before.maxX && window.frame.maxY == before.maxY,
                        "A drag of the left edge lost the right or the top edge: \(window.frame), \(area())")
            // The bottom edge dragged up by 75 pt: the width follows and the left edge stays.
            before = window.frame
            drag { $0.origin.y += 75; $0.size.height -= 75 }
            try require(area() == CGSize(width: 1067, height: 600) && window.frame.minX == before.minX && window.frame.maxY == before.maxY,
                        "A drag of the bottom edge did not set the width: \(window.frame), \(area())")
            // Dragged wider than the screen can show in that shape: the largest area that fits, kept on the screen.
            drag { $0.size.width = 1728 }
            try require(window.frame.width <= screen.width && window.frame.height <= screen.height && window.frame.minY >= screen.minY
                        && WindowAspectFit.fills(area(), aspect: 16.0 / 9), "A drag past the screen left it or lost the shape: \(window.frame)")

            // Switched off, with 1:1 scaling, or while the session shows no picture, a drag is left as it is.
            drag { $0.size = CGSize(width: 1220, height: 780) }
            let fitted = window.frame
            enabled = false
            drag { $0.size.width += 150 }
            try require(window.frame.width == fitted.width + 150 && window.frame.height == fitted.height, "A window that does not follow the picture was resized")
            enabled = true
            canvas.scalingMode = .original1To1
            drag { $0.size.width += 50 }
            try require(window.frame.width == fitted.width + 200 && window.frame.height == fitted.height, "1:1 scaling resized the window")
            // Back to fitting: the next change of the picture's size sets the shape again.
            canvas.scalingMode = .fitWindow
            fit.pictureChanged()
            try require(WindowAspectFit.fills(area(), aspect: 16.0 / 9) && window.frame.width == fitted.width + 200,
                        "Returning to fitting did not set the shape at the width in use: \(window.frame), \(area())")
            // A window that was detached is no longer touched.
            fit.detach()
            let detached = window.frame
            canvas.remoteSize = CGSize(width: 1000, height: 1000)
            drag { $0.size.width += 40 }
            try require(window.frame.height == detached.height, "A detached window was still resized")

            // If Hello already set remoteSize before the dedicated session window attached, fitNow fits immediately and updates videoViewport.
            canvas.remoteSize = CGSize(width: 1920, height: 1080)
            fit.attach(window: window, canvas: canvas, fitNow: true)
            let lateBacking = canvas.convertToBacking(area())
            let lateViewport = VideoViewport(width: 2 * Int(lateBacking.width / 2), height: 2 * Int(lateBacking.height / 2))
            try require(WindowAspectFit.fills(area(), aspect: 16.0 / 9) && canvas.videoViewport == lateViewport,
                        "Late attach with fitNow did not immediately fit window and update videoViewport: \(area()), \(String(describing: canvas.videoViewport))")
        }

        print("\(passed) passed, \(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }
}
