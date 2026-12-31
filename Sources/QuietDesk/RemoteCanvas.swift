import AppKit
import AVFoundation
import ImageIO
import IOSurface
import QuietDeskCore
import SwiftUI
import VideoToolbox

protocol MediaCanvasDecoding: AnyObject {
    func decode(_ packet: VideoPacket, completion: @escaping (Result<CVPixelBuffer, Error>) -> Void)
    func stop()
}

extension VideoDecoder: MediaCanvasDecoding {}

enum CursorBitmap {
    private struct CacheKey: Hashable {
        let png: Data
        let pixelWidth: Int
        let pixelHeight: Int
        let logicalWidthBits: UInt64
        let logicalHeightBits: UInt64
    }

    private static let cacheLock = NSLock()
    private static var cachedImages: [CacheKey: NSImage] = [:]
    private static var cachedOrder: [CacheKey] = []
    private static let maximumCachedImages = 16

    private static let crcTable: [UInt32] = (0...255).map { value in
        var crc = UInt32(value)
        for _ in 0..<8 { crc = crc & 1 == 0 ? crc >> 1 : (crc >> 1) ^ 0xEDB88320 }
        return crc
    }

    // ImageIO may return a partial image even when compressed pixels are damaged.
    // Verify bounded PNG chunks before accepting it as a known cursor shape.
    private static func validChunks(_ data: Data) -> Bool {
        var reader = ByteReader(Data(data.dropFirst(8)))
        var header = false, pixels = false
        do {
            while reader.remaining >= 12 {
                let length: UInt32 = try reader.take()
                guard Int(length) <= reader.remaining - 8 else { return false }
                let kind = try reader.bytes(4), payload = try reader.bytes(Int(length))
                let expected: UInt32 = try reader.take()
                var crc = UInt32.max
                for bytes in [kind, payload] {
                    for byte in bytes { crc = crcTable[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
                }
                guard crc ^ UInt32.max == expected else { return false }
                if kind == Data("IHDR".utf8) {
                    guard !header, length == 13 else { return false }
                    header = true
                } else if !header { return false }
                if kind == Data("IDAT".utf8) { pixels = true }
                if kind == Data("IEND".utf8) { return pixels && length == 0 && reader.remaining == 0 }
            }
        } catch { return false }
        return false
    }

    static func image(_ value: CursorImage) -> NSImage? {
        let key = CacheKey(png: value.png, pixelWidth: value.pixelWidth, pixelHeight: value.pixelHeight,
                           logicalWidthBits: value.logicalWidth.bitPattern, logicalHeightBits: value.logicalHeight.bitPattern)
        if let cached = cacheLock.withLock({ cachedImages[key] }) { return cached }
        guard validChunks(value.png),
              let source = CGImageSourceCreateWithData(value.png as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue == value.pixelWidth,
              (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue == value.pixelHeight,
              let image = CGImageSourceCreateImageAtIndex(source, 0,
                  [kCGImageSourceShouldCache: true, kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              image.width == value.pixelWidth, image.height == value.pixelHeight else { return nil }
        let decoded = NSImage(cgImage: image, size: NSSize(width: value.logicalWidth, height: value.logicalHeight))
        cacheLock.withLock {
            if cachedImages[key] == nil {
                if cachedOrder.count >= maximumCachedImages, let oldest = cachedOrder.first {
                    cachedOrder.removeFirst()
                    cachedImages.removeValue(forKey: oldest)
                }
                cachedOrder.append(key)
                cachedImages[key] = decoded
            }
        }
        return decoded
    }
}

@MainActor
private final class CursorOverlayView: NSView {
    private var cachedCGImage: CGImage?
    var image: NSImage? {
        didSet {
            guard image !== oldValue else { return }
            cachedCGImage = image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
            needsDisplay = true
        }
    }
    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func updateLayer() {
        layer?.contentsGravity = .resize
        layer?.contents = cachedCGImage
    }
}

private final class DisplayLinkTarget: NSObject {
    weak var canvas: RemoteCanvas?
    init(_ canvas: RemoteCanvas) { self.canvas = canvas }
    @objc func step(_ link: CADisplayLink) {
        MainActor.assumeIsolated {
            guard let canvas else { link.invalidate(); return }
            canvas.displayLinkFired(link)
        }
    }
}

// The authenticated media coordinator supplies ordered, complete frames. Each stream has
// its own decoder; an uncommitted candidate can decode and acknowledge without drawing.
final class MediaCanvasReceiver: @unchecked Sendable {
    private final class Stream {
        let id: MediaStreamID
        let decoder: MediaCanvasDecoding
        let mailbox: LatestFrameMailbox
        private let sampleLock = NSLock()
        private var sampleCache = VideoDisplayFormatCache()
        var pending: [UUID: (Bool) -> Void] = [:]
        var submittedAt: [UUID: TimeInterval] = [:]
        var lastCompletedAt: TimeInterval?
        var lastSubmitted: UInt64?
        var lastDecoded: UInt64?
        var hasDecodedIDR = false
        var displayScheduled = false

        init(id: MediaStreamID, decoder: MediaCanvasDecoding, diagnostics: PerformanceDiagnostics?) {
            self.id = id; self.decoder = decoder
            mailbox = LatestFrameMailbox(diagnostics: diagnostics)
        }

        func prepareSample(_ image: CVPixelBuffer) -> CMSampleBuffer? {
            sampleLock.withLock { sampleCache.sampleBuffer(for: image) }
        }
    }

    // Outer fence acquired only by commit, stop and main-actor presentation so 60-240 fps
    // receive/decode callbacks never contend with UI display work.
    private let displayFence = NSLock()
    private let lock = NSLock()
    private let diagnostics: PerformanceDiagnostics?
    private let makeDecoder: (PerformanceDiagnostics?) -> MediaCanvasDecoding
    private let display: @MainActor (LatestFrameMailbox) -> Void
    private let willDisplay: @MainActor (MediaStreamID) -> Void
    private let hdrFailure: (@MainActor () -> Void)?
    private let av1Failure: (@MainActor () -> Void)?
    private var active: Stream?
    private var candidate: Stream?
    private var newestStream: MediaStreamID?
    private var stopped = false
    private var decodeTime: ((Double) -> Void)?

    init(diagnostics: PerformanceDiagnostics? = nil,
         makeDecoder: @escaping (PerformanceDiagnostics?) -> MediaCanvasDecoding = { VideoDecoder(diagnostics: $0) },
         willDisplay: @escaping @MainActor (MediaStreamID) -> Void = { _ in },
         onAV1Failure: (@MainActor () -> Void)? = nil, onHDRFailure: (@MainActor () -> Void)? = nil,
         display: @escaping @MainActor (LatestFrameMailbox) -> Void) {
        self.diagnostics = diagnostics; self.makeDecoder = makeDecoder; self.display = display; self.willDisplay = willDisplay
        self.av1Failure = onAV1Failure
        self.hdrFailure = onHDRFailure
    }

    func receive(_ frame: MediaFrame, completion: @escaping (Bool) -> Void) {
        var retired: Stream?
        let submission: (Stream, UUID)? = lock.withLock {
            guard !stopped else { return nil }
            let stream: Stream
            let id = frame.header.stream
            if let active, active.id == id { stream = active }
            else if let candidate, candidate.id == id { stream = candidate }
            else {
                guard frame.header.isIDR else { return nil }
                if let newestStream {
                    guard id.sessionID == newestStream.sessionID,
                          id.transportEpoch > newestStream.transportEpoch
                            || (id.transportEpoch == newestStream.transportEpoch && id.codecEpoch > newestStream.codecEpoch) else { return nil }
                }
                stream = Stream(id: id, decoder: makeDecoder(diagnostics), diagnostics: diagnostics)
                retired = candidate
                candidate = stream; newestStream = id
            }
            guard stream.pending.count < 3,
                  stream.lastSubmitted.map({ frame.header.frameID > $0 }) ?? true else { return nil }
            let token = UUID()
            stream.lastSubmitted = frame.header.frameID
            stream.pending[token] = completion
            stream.submittedAt[token] = SessionClock.now
            return (stream, token)
        }
        if let retired { retire(retired) }
        guard let (stream, token) = submission else { completion(false); return }
        stream.decoder.decode(frame.packet) { [weak self, stream] result in
            self?.decoded(result, frame: frame, stream: stream, token: token)
        }
    }

    @discardableResult
    func commit(stream id: MediaStreamID) -> Bool {
        var retired: Stream?
        var alreadyActive = false
        let committed: Stream? = displayFence.withLock {
            lock.withLock {
                guard !stopped else { return nil }
                if let active, active.id == id { alreadyActive = true; return nil }
                guard let candidate, candidate.id == id, candidate.hasDecodedIDR else { return nil }
                retired = active; active = candidate; self.candidate = nil
                return candidate
            }
        }
        if let retired { retire(retired) }
        guard let committed else { return alreadyActive }
        scheduleDisplay(committed)
        return true
    }

    func stop() {
        let retired: [Stream] = displayFence.withLock {
            lock.withLock {
                guard !stopped else { return [] }
                stopped = true
                let streams = [active, candidate].compactMap { $0 }
                active = nil; candidate = nil; newestStream = nil
                return streams
            }
        }
        for stream in retired { retire(stream) }
    }

    /// Milliseconds the decoder spent on each decoded frame: from when it could start the frame (its submission,
    /// or the previous frame's completion while still busy) to its completion. Waiting behind earlier frames of a
    /// burst is not decode time, so this measures what the decoder sustains.
    func reportDecodeTime(_ handler: ((Double) -> Void)?) { lock.withLock { decodeTime = handler } }

    private func decoded(_ result: Result<CVPixelBuffer, Error>, frame: MediaFrame, stream: Stream, token: UUID) {
        let completedAt = SessionClock.now
        let preparedSample: CMSampleBuffer?
        if case .success(let image) = result { preparedSample = stream.prepareSample(image) }
        else { preparedSample = nil }
        var success = false
        var shouldDisplay = false
        var av1Failed = false
        var hdrFailed = false
        var serviceTime: (Double, (Double) -> Void)?
        let completion: ((Bool) -> Void)? = lock.withLock {
            guard let completion = stream.pending.removeValue(forKey: token) else { return nil }
            let submittedAt = stream.submittedAt.removeValue(forKey: token)
            guard !stopped, active === stream || candidate === stream else { return completion }
            if case .success(let image) = result {
                if let submittedAt, let decodeTime {
                    serviceTime = (max(0, completedAt - max(submittedAt, stream.lastCompletedAt ?? submittedAt)) * 1_000, decodeTime)
                }
                stream.lastCompletedAt = completedAt
                success = true
                if frame.header.isIDR { stream.hasDecodedIDR = true }
                if stream.lastDecoded.map({ frame.header.frameID > $0 }) ?? true {
                    stream.lastDecoded = frame.header.frameID
                    // The media envelope has a 64-bit frame ID. Its watermark above owns
                    // ordering; the legacy packet's independent 32-bit sequence is not reused.
                    let offered = stream.mailbox.offer(image, sampleBuffer: preparedSample, codec: frame.packet.codec)
                    shouldDisplay = active === stream && offered
                }
            } else if case .failure(let error) = result {
                hdrFailed = error is VideoHDRDecodeError
                av1Failed = frame.packet.codec == .av1
            }
            return completion
        }
        if let (milliseconds, report) = serviceTime { report(milliseconds) }
        // ACK/failure delivery does not wait for the main queue, visibility or layer readiness.
        completion?(success)
        if av1Failed, let av1Failure { DispatchQueue.main.async { av1Failure() } }
        if hdrFailed, let hdrFailure { DispatchQueue.main.async { hdrFailure() } }
        if shouldDisplay { scheduleDisplay(stream) }
    }

    private func scheduleDisplay(_ stream: Stream) {
        let scheduled = lock.withLock {
            guard !stopped, active === stream, !stream.displayScheduled else { return false }
            stream.displayScheduled = true
            return true
        }
        guard scheduled else { return }
        DispatchQueue.main.async { [weak self, stream] in
            MainActor.assumeIsolated {
                guard let self else { return }
                // Keep commit/stop serialized against presentation without blocking decode/receive callbacks.
                self.displayFence.withLock {
                    let ready: (MediaStreamID, LatestFrameMailbox)? = self.lock.withLock {
                        stream.displayScheduled = false
                        guard !self.stopped, self.active === stream else { return nil }
                        return (stream.id, stream.mailbox)
                    }
                    guard let (id, mailbox) = ready else { return }
                    self.willDisplay(id)
                    self.display(mailbox)
                }
            }
        }
    }

    private func retire(_ stream: Stream) {
        let completions = lock.withLock {
            let pending = Array(stream.pending.values)
            stream.pending.removeAll()
            stream.submittedAt.removeAll()
            return pending
        }
        stream.mailbox.stopDiagnostics()
        stream.decoder.stop()
        for completion in completions { completion(false) }
    }

    deinit { stop() }
}

struct VideoDisplayFormatCache {
    private var cached: (width: Int, height: Int, pixelFormat: OSType, description: CMVideoFormatDescription)?
    private(set) var hits = 0
    private(set) var misses = 0

    mutating func formatDescription(for image: CVPixelBuffer) -> CMVideoFormatDescription? {
        let width = CVPixelBufferGetWidth(image)
        let height = CVPixelBufferGetHeight(image)
        let pixelFormat = CVPixelBufferGetPixelFormatType(image)
        if let cached,
           cached.width == width,
           cached.height == height,
           cached.pixelFormat == pixelFormat,
           CMVideoFormatDescriptionMatchesImageBuffer(cached.description, imageBuffer: image) {
            hits += 1
            return cached.description
        }
        var created: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: image,
                                                           formatDescriptionOut: &created) == noErr,
              let format = created else { return nil }
        cached = (width, height, pixelFormat, format)
        misses += 1
        return format
    }

    mutating func sampleBuffer(for image: CVPixelBuffer) -> CMSampleBuffer? {
        var sample: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        guard let format = formatDescription(for: image),
              CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: image,
                formatDescription: format, sampleTiming: &timing, sampleBufferOut: &sample) == noErr,
              let sample else { return nil }
        if let array = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) {
            let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(array, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dictionary, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sample
    }

    mutating func reset() {
        cached = nil
    }
}

enum RemoteCanvasScalingMode: String, CaseIterable, Equatable {
    case fitWindow
    case original1To1

    var title: String {
        switch self {
        case .fitWindow: return "适应窗口"
        case .original1To1: return "原始比例 1:1"
        }
    }
}

@MainActor
protocol MouseCursorAssociating: AnyObject {
    func setCursorAssociated(_ associated: Bool)
    func warpCursor(to quartzScreenPoint: CGPoint)
    func setCursorHidden(_ hidden: Bool)
}

@MainActor
final class SystemMouseCursorAssociator: MouseCursorAssociating {
    private var cursorDisassociated = false
    private var cursorHidden = false

    func setCursorAssociated(_ associated: Bool) {
        guard cursorDisassociated == associated else { return }
        cursorDisassociated = !associated
        _ = CGAssociateMouseAndMouseCursorPosition(associated ? 1 : 0)
    }

    func warpCursor(to quartzScreenPoint: CGPoint) {
        _ = CGWarpMouseCursorPosition(quartzScreenPoint)
    }

    func setCursorHidden(_ hidden: Bool) {
        guard cursorHidden != hidden else { return }
        cursorHidden = hidden
        if hidden { NSCursor.hide() } else { NSCursor.unhide() }
    }

    deinit {
        if cursorDisassociated {
            _ = CGAssociateMouseAndMouseCursorPosition(1)
        }
        if cursorHidden {
            if Thread.isMainThread { NSCursor.unhide() }
            else { DispatchQueue.main.async { NSCursor.unhide() } }
        }
    }
}

@MainActor
final class RemoteCanvas: NSView {
    private let videoLayer: AVSampleBufferDisplayLayer
    private var metalRenderer: MetalVideoRenderer?
    private struct ConvertedFrame {
        let image: CVPixelBuffer
        let codec: VideoCodec?
        let submitted: @Sendable () -> Void
    }
    private var convertedFrame: ConvertedFrame?
    private(set) var usingMetalConversion = false
    private var displayLink: CADisplayLink?
    private var lastPresentedAt: TimeInterval = 0
    // The mailbox remains the sole owner of the pending sample until the
    // refresh or layer-readiness callback actually consumes it.
    private var awaitingDisplayTick = false
    private var decoder: MediaCanvasDecoding = VideoDecoder()
    private var mailbox = LatestFrameMailbox()
    private var formatCache = VideoDisplayFormatCache()
    private let toneMapper = VideoSDRToneMapper()
    private var displayUsesHDR = false
    private var diagnostics: PerformanceDiagnostics?
    private var mediaReceiver: MediaCanvasReceiver?
    private var mediaReceiverID: UUID?
    private var displayStream: MediaStreamID?
    weak var collaboration: MacCollaboration?
    private var annotationDrawing: Bool { collaboration?.drawingEnabled == true }

    func setAnnotationDrawing(_ enabled: Bool) {
        if enabled { releaseControl() }
        annotationPrevious = nil
        collaboration?.drawingEnabled = enabled
        reconcileRelativeMouseCapture()
    }
    private var annotationPrevious: CollaborationPoint?
    private var annotationGesture = false
    private var penDevices: Set<Int> = []
    private var pressedPen: Int?

    override func tabletProximity(with event: NSEvent) {
        if event.isEnteringProximity, event.pointingDeviceType == .pen {
            penDevices.insert(event.deviceID)
        } else {
            penDevices.remove(event.deviceID)
            if pressedPen == event.deviceID { collaboration?.endPen() }
        }
        collaboration?.setTabletDetected(!penDevices.isEmpty)
    }

    override func tabletPoint(with event: NSEvent) {
        guard pressedPen == event.deviceID else { return }
        updatePenPoint(event)
    }

    private func penPoint(_ event: NSEvent) -> CollaborationPoint? {
        let tilt = event.tilt
        let pressure = event.pressure
        guard tilt.x.isFinite, tilt.y.isFinite, pressure.isFinite,
              let point = normalizedAnnotationPoint(convert(event.locationInWindow, from: nil),
                                                    in: pictureRect, flipped: isFlipped) else { return nil }
        return .init(id: 0, x: point.x, y: point.y,
                     pressure: UInt16((min(1, max(0, pressure)) * 10000).rounded()),
                     tiltX: Int16((min(1, max(-1, tilt.x)) * 9000).rounded()),
                     tiltY: Int16((min(1, max(-1, tilt.y)) * 9000).rounded()))
    }

    private func updatePenPoint(_ event: NSEvent) {
        guard let point = penPoint(event) else { collaboration?.endPen(); return }
        collaboration?.updatePen(point)
    }
    private let displayWindowCover = CALayer()
    var onDisplayWindowReadyChanged: (() -> Void)?
    private var confirmedDisplayWindowSelection = false
    var requiresDisplayWindowBinding = false {
        didSet {
            confirmedDisplayWindowSelection = false
            updateDisplayWindowCover()
        }
    }

    var displayWindowReady: Bool {
        guard requiresDisplayWindowBinding else { return true }
        guard confirmedDisplayWindowSelection, let state = annotationDeclaration,
              let stream = displayStream, state.canvasBinding?.stream == stream,
              let geometry = provedAnnotationGeometry else { return false }
        return geometry.stream == stream && geometry.width == state.width && geometry.height == state.height
    }

    func confirmDisplayWindowSelection() {
        confirmedDisplayWindowSelection = true
        updateDisplayWindowCover()
    }

    private func updateDisplayWindowCover() {
        let ready = displayWindowReady
        guard displayWindowCover.isHidden != ready else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayWindowCover.isHidden = ready
        CATransaction.commit()
        onDisplayWindowReadyChanged?()
    }

    private var annotationDeclaration: VideoStreamState?
    private var annotationDisplayCandidates: [CVPixelBuffer] = []
    private var provedAnnotationGeometry: (stream: MediaStreamID, width: Int, height: Int)?
    private let localAnnotations = CAShapeLayer()
    private let remoteAnnotations = CAShapeLayer()
    private var participantLabels: [UUID: CATextLayer] = [:]

    func declareAnnotationCanvas(_ state: VideoStreamState?) {
        guard annotationDeclaration != state else { return }
        if let old = annotationDeclaration?.canvasGeneration, let new = state?.canvasGeneration,
           new <= old { return }
        annotationDeclaration = state?.canvasBinding != nil ? state : nil
        collaboration?.setCanvas(0)
        updateDisplayWindowCover()
        updateAnnotationReadiness()
        if waitingForAnnotationPresentation { ensureDisplayLink()?.isPaused = false }
    }

    private func updateAnnotationReadiness() {
        guard window?.isVisible == true,
              let stream = displayStream,
              let frame = annotationDisplayCandidates.last else { return }
        let width = CVPixelBufferGetWidth(frame)
        let height = CVPixelBufferGetHeight(frame)
        if provedAnnotationGeometry?.stream != stream || provedAnnotationGeometry?.width != width
            || provedAnnotationGeometry?.height != height {
            if #available(macOS 14.4, *) {
                guard displayedPreviewCandidate(width: width, height: height) != nil else { return }
            } else {
                // macOS 14.0–14.3 lacks a presented-surface API; this frame was enqueued after the old stream was flushed.
                guard requiresDisplayWindowBinding, displayedFrame === frame else { return }
            }
            provedAnnotationGeometry = (stream, width, height)
        }
        guard let state = annotationDeclaration, state.canvasBinding?.stream == stream,
              state.width == width, state.height == height else { return }
        updateDisplayWindowCover()
        if displayWindowReady, #available(macOS 14.4, *) { collaboration?.setCanvas(state.canvasGeneration ?? 0) }
    }

    private var screenshotCandidates = PresentedScreenshotFrames()

    func confirmedScreenshotFrame() -> CVPixelBuffer? {
        guard window?.isKeyWindow == true else { return nil }
        return confirmedPreviewFrame()
    }

    func confirmedPreviewFrame() -> CVPixelBuffer? {
        guard #available(macOS 14.4, *), displayWindowReady, !isHiddenOrHasHiddenAncestor,
              window?.isVisible == true, window?.isMiniaturized == false,
              videoLayer.status == .rendering,
              let presented = videoLayer.sampleBufferRenderer.displayedPixelBuffer() else { return nil }
        return screenshotCandidates.confirmed(presented, now: SessionClock.uptime)
    }

    struct DisplayPreview {
        let frame: CVPixelBuffer
        let stream: MediaStreamID
    }

    func presentedDisplayPreview() -> DisplayPreview? {
        guard #available(macOS 14.4, *), displayWindowReady,
              let stream = displayStream, let state = annotationDeclaration, state.canvasBinding?.stream == stream,
              let geometry = provedAnnotationGeometry, geometry.stream == stream,
              geometry.width == state.width, geometry.height == state.height,
              SessionClock.uptime - lastPresentedAt < 3,
              let frame = displayedPreviewCandidate(width: geometry.width, height: geometry.height) else { return nil }
        return DisplayPreview(frame: frame, stream: stream)
    }

    @available(macOS 14.4, *)
    private func displayedPreviewCandidate(width: Int, height: Int) -> CVPixelBuffer? {
        guard let frame = videoLayer.sampleBufferRenderer.displayedPixelBuffer(),
              CVPixelBufferGetWidth(frame) == width, CVPixelBufferGetHeight(frame) == height else { return nil }
        return annotationDisplayCandidates.contains { PresentedScreenshotFrames.matchesSurface($0, frame) } ? frame : nil
    }

    private var waitingForAnnotationPresentation: Bool {
        guard let state = annotationDeclaration, state.canvasBinding?.stream == displayStream,
              window?.isVisible == true, !annotationDisplayCandidates.isEmpty else { return false }
        return provedAnnotationGeometry?.stream != displayStream
            || provedAnnotationGeometry?.width != state.width || provedAnnotationGeometry?.height != state.height
    }

    func updateAnnotationLayers() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        localAnnotations.frame = bounds
        remoteAnnotations.frame = bounds
        let isFlipped = layer?.isGeometryFlipped == true
        localAnnotations.path = annotationPath(collaboration?.localLayer ?? [], in: pictureRect, flipped: isFlipped)
        remoteAnnotations.path = annotationPath(collaboration?.remoteLayer ?? [], in: pictureRect, flipped: isFlipped)
        let pointers = collaboration?.participantPointers ?? [:]
        for id in participantLabels.keys.filter({ pointers[$0] == nil }) {
            participantLabels.removeValue(forKey: id)?.removeFromSuperlayer()
        }
        for (id, pointer) in pointers {
            let label = participantLabels[id] ?? CATextLayer()
            if participantLabels[id] == nil {
                label.fontSize = 13
                label.cornerRadius = 4
                label.foregroundColor = participantColor(id).cgColor
                label.backgroundColor = NSColor.black.withAlphaComponent(0.85).cgColor
                label.isWrapped = false
                label.truncationMode = .end
                label.contentsScale = window?.backingScaleFactor ?? 1
                label.zPosition = 5
                layer?.addSublayer(label)
                participantLabels[id] = label
            }
            let text = " ◆  " + pointer.displayText + " "
            let width = min(pictureRect.width, ceil((text as NSString).size(withAttributes: [
                .font: NSFont.systemFont(ofSize: 13)
            ]).width) + 6)
            let x = pictureRect.minX + pictureRect.width * CGFloat(pointer.point.x) / 10000
            let normalizedY = isFlipped ? pointer.point.y : 10000 - pointer.point.y
            let y = pictureRect.minY + pictureRect.height * CGFloat(normalizedY) / 10000
            label.string = text
            label.frame = CGRect(x: min(x, pictureRect.maxX - width),
                                 y: max(pictureRect.minY, min(y, pictureRect.maxY - 19)), width: width, height: 19)
        }
        CATransaction.commit()
    }

    private func annotationPointer(_ event: NSEvent) {
        guard let collaboration, collaboration.drawable,
              let point = normalizedAnnotationPoint(convert(event.locationInWindow, from: nil),
                                                    in: pictureRect, flipped: isFlipped) else {
            annotationPrevious = nil
            return
        }
        if collaboration.pointerMode { collaboration.point(point); return }
        if collaboration.draw(annotationPrevious.map { [$0, point] } ?? [point]) {
            annotationPrevious = point
        }
    }
    private var displayReadinessRequest: UUID?
    /// The decoded frame most recently handed to the display layer; the curtain is never part of it.
    private(set) var displayedFrame: CVPixelBuffer?
    private var tracking: NSTrackingArea?
    private var observers: [NSObjectProtocol] = []
    private var movePacer = PointerMovePacer()
    private var dragPacer = PointerMovePacer(allowsDrag: true)
    private var scrollPacer = ScrollInputPacer()
    private var moveTimer: Timer?
    private var dragTimer: Timer?
    private var scrollTimer: Timer?
    private var moveGeneration = UUID()
    private var dragGeneration = UUID()
    private var scrollGeneration = UUID()
    private(set) var isFlushingPointerMoves = false
    private var activeScroll: RemoteInput?
    private var activeMagnify: RemoteInput?
    private var activeRotate: RemoteInput?
    private let mouseAssociator: MouseCursorAssociating
    private let isApplicationActive: @MainActor () -> Bool
    private(set) var isRelativeMouseCaptured = false
    var onRelativeMouseCaptureChanged: ((Bool) -> Void)?
    var supportsRelativeMouse = false {
        didSet {
            guard oldValue != supportsRelativeMouse else { return }
            flushPointerMoves()
            reconcileRelativeMouseCapture()
        }
    }
    var relativeMouseEnabled = false {
        didSet {
            guard oldValue != relativeMouseEnabled else { return }
            flushPointerMoves()
            reconcileRelativeMouseCapture()
        }
    }
    /// Multiplies relative mouse movement; 1 keeps the movement unchanged.
    var relativeMouseSensitivity = 1.0
    /// With the remote picture off the user watches the remote display itself, so movement is sent in
    /// screen points instead of being stretched by the ratio between the remote picture and this window.
    var relativeMouseIgnoresPictureScale = false
    var forwardsTrackpadGestures = false {
        didSet {
            if !forwardsTrackpadGestures {
                activeMagnify = nil
                activeRotate = nil
            }
        }
    }
    private var cursorState = CursorPresentationState()
    private var cursorImage: NSImage?
    private var localCursor = NSCursor.arrow
    private var cursorHotSpot = NSCursor.arrow.hotSpot
    private let remoteCursorView = CursorOverlayView()
    private var localPointerInside = false
    private var cursorPublished: (Bool, Bool)?
    private var lastInvalidatedCursorRect: NSRect = .null
    var onCursorPresentation: ((Bool, Bool) -> Void)?
    var pointerInputSuspended = false {
        didSet {
            if pointerInputSuspended {
                cancelComposition()
                collaboration?.endPen()
                disengageRelativeMouseCapture()
                cancelPointerMoves()
                activeScroll = nil
                activeMagnify = nil
                activeRotate = nil
                setFileDropTargeted(false)
            } else {
                reconcileRelativeMouseCapture()
            }
            window?.invalidateCursorRects(for: self)
            updateCursorPresentation()
        }
    }
    private var localShortcutKeys = Set<UInt16>()
    let composition = ApplicationWindowInput()
    var localInputEpoch: UUID? {
        willSet {
            if newValue != localInputEpoch {
                cancelComposition()
                composition.anchor = nil
            }
        }
        didSet {
            if oldValue != localInputEpoch { reconcileSystemShortcutCapture() }
        }
    }

    override var inputContext: NSTextInputContext? {
        localInputEpoch == nil ? nil : super.inputContext
    }

    override func doCommand(by selector: Selector) {
        if composition.handling != nil {
            composition.command = true
            return
        }
        super.doCommand(by: selector)
    }

    override func insertText(_ string: Any) {
        guard localInputEpoch != nil else { super.insertText(string); return }
        insertText(string, replacementRange: NSRange(location: NSNotFound, length: 0))
    }
    let capsLockMonitor = CapsLockMonitor()
    private let systemShortcutMonitor = SystemShortcutMonitor()
    private var shortcutSessionActive = false
    private var missingShortcutPermission: PermissionGuide.Kind?
    private var shortcutStartAttempted = false
    private var shortcutStatus: (String, Bool)?
    var onSystemShortcutStatus: ((String, Bool) -> Void)? {
        didSet { if let shortcutStatus { onSystemShortcutStatus?(shortcutStatus.0, shortcutStatus.1) } }
    }
    var onInput: ((RemoteInput) -> Void)?
    var onUserActivity: (() -> Void)?
    var onPaste: ((RemoteInput) -> Void)?
    var onDirectPaste: (() -> Bool)?
    var onRemoteCopyOrCut: (() -> Void)?
    var synchronizesClipboard = false
    /// Windows / Linux / Android 被控端以 Ctrl+V / Ctrl+C / Ctrl+X 为粘贴和复制快捷键。
    var remoteHostUsesControlPaste = false
    /// false 时粘贴快捷键不等剪贴板，按普通按键送到远端。
    var holdsPaste: (() -> Bool)?
    private(set) var interactionRevision: UInt64 = 0
    var onRelease: (() -> Void)?
    var onExplicitRelease: (() -> Void)?
    var onFocus: ((Bool) -> Void)?
    var onFailure: ((String) -> Void)?
    var onFullScreen: ((Bool) -> Void)?
    var onToggleFullScreen: (() -> Void)?
    var onDecodedFormat: ((SessionDecodedColor, VideoCodec) -> Void)?
    var onCaptureFrame: (() -> Void)?
    var onLocalShortcutAction: ((LocalControlShortcut) -> Void)?
    var onMediaFrameEnqueued: ((MediaStreamID) -> Void)?
    /// One shot for the current desktop, including peers using legacy video.
    var onFirstFrameEnqueued: (() -> Void)?
    var canAcceptFileDrop: (([URL]) -> Bool)?
    var onDropFiles: (([URL]) -> Bool)?
    private(set) var isFileDropTargeted = false
    private let dropHighlightLayer = CALayer()
    var remoteSize = CGSize(width: 16, height: 10) {
        didSet {
            guard oldValue != remoteSize else { return }
            needsLayout = true
            updateLayerFrame()
            window?.invalidateCursorRects(for: self)
            updateCursorPresentation()
            onRemoteSizeChange?()
        }
    }
    /// The size of the remote picture changed; its shape may have.
    var onRemoteSizeChange: (() -> Void)?
    /// The canvas was laid out, in a window or at a new size.
    var onLayout: (() -> Void)?
    private(set) var videoViewport: VideoViewport? {
        didSet {
            if oldValue != videoViewport { onVideoViewportChange?() }
        }
    }
    var onVideoViewportChange: (() -> Void)?
    var scalingMode: RemoteCanvasScalingMode = .fitWindow {
        didSet {
            guard oldValue != scalingMode else { return }
            needsLayout = true
            updateLayerFrame()
            window?.invalidateCursorRects(for: self)
            updateCursorPresentation()
            updateVideoViewport()
        }
    }
    var canControl = false {
        didSet {
            if !canControl {
                cancelComposition()
                collaboration?.endPen()
                disengageRelativeMouseCapture()
                cancelPointerMoves()
                activeScroll = nil
                activeMagnify = nil
                activeRotate = nil
            } else {
                reconcileRelativeMouseCapture()
            }
            reconcileSystemShortcutCapture()
            window?.invalidateCursorRects(for: self)
            updateCursorPresentation()
        }
    }
    var usesCapsLockActions = false

    override var acceptsFirstResponder: Bool { canControl }
    override var isFlipped: Bool { true }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        guard let event, canControl, !pointerInputSuspended, !annotationDrawing,
              window?.attachedSheet == nil else { return false }
        return pictureRect.contains(convert(event.locationInWindow, from: nil))
    }

    override convenience init(frame frameRect: NSRect) {
        self.init(frame: frameRect, videoLayer: AVSampleBufferDisplayLayer(),
                  metalEnabled: ProcessInfo.processInfo.environment["QUIETDESK_METAL_VIEWER"] == "1")
    }

    convenience init(frame frameRect: NSRect, videoLayer: AVSampleBufferDisplayLayer, metalEnabled: Bool = false) {
        self.init(
            frame: frameRect,
            videoLayer: videoLayer,
            mouseAssociator: SystemMouseCursorAssociator(),
            metalRenderer: metalEnabled ? MetalVideoRenderer() : nil,
            isApplicationActive: { NSApp?.isActive == true }
        )
    }

    init(
        frame frameRect: NSRect,
        videoLayer: AVSampleBufferDisplayLayer,
        mouseAssociator: MouseCursorAssociating,
        metalRenderer: MetalVideoRenderer? = nil,
        isApplicationActive: @escaping @MainActor () -> Bool = { MainActor.assumeIsolated { NSApp?.isActive == true } }
    ) {
        self.videoLayer = videoLayer
        self.metalRenderer = metalRenderer
        self.mouseAssociator = mouseAssociator
        self.isApplicationActive = isApplicationActive
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        videoLayer.videoGravity = .resizeAspect
        layer?.addSublayer(videoLayer)
        displayWindowCover.backgroundColor = NSColor.black.cgColor
        displayWindowCover.zPosition = 2
        displayWindowCover.isHidden = true
        layer?.addSublayer(displayWindowCover)
        for (shape, color) in [(remoteAnnotations, NSColor.systemOrange), (localAnnotations, NSColor.systemCyan)] {
            shape.strokeColor = color.cgColor
            shape.fillColor = nil
            shape.lineWidth = 3
            shape.lineCap = .round
            layer?.addSublayer(shape)
        }

        remoteCursorView.isHidden = true
        remoteCursorView.wantsLayer = true
        remoteCursorView.layer?.zPosition = 1
        addSubview(remoteCursorView)
        dropHighlightLayer.borderWidth = 3
        dropHighlightLayer.cornerRadius = 8
        dropHighlightLayer.borderColor = NSColor.controlAccentColor.cgColor
        dropHighlightLayer.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.08).cgColor
        dropHighlightLayer.isHidden = true
        dropHighlightLayer.zPosition = 2
        layer?.addSublayer(dropHighlightLayer)
        registerForDraggedTypes([.fileURL])
        capsLockMonitor.isActive = { [weak self] in
            guard let self else { return false }
            return self.usesCapsLockActions && self.canControl && self.window?.isKeyWindow == true
                && self.window?.firstResponder === self
        }
        capsLockMonitor.onAction = { [weak self] kind in self?.onInput?(RemoteInput(kind: kind)) }
        systemShortcutMonitor.scope = { [weak self] in self?.shortcutScope ?? SystemShortcutScope() }
        systemShortcutMonitor.preferences = { [weak self] in self?.shortcutPreferences ?? SystemShortcutPreferences() }
        systemShortcutMonitor.onLocalException = { [weak self] in
            self?.clearRemoteModifiersForLocalException()
        }
        systemShortcutMonitor.onEvent = { [weak self] event in
            guard let self else { return }
            switch event.type {
            case .keyDown: self.keyDown(with: event)
            case .keyUp: self.keyUp(with: event)
            case .flagsChanged: self.flagsChanged(with: event)
            default: break
            }
        }
        systemShortcutMonitor.onFailure = { [weak self] message in
            guard let self else { return }
            let token = self.systemShortcutMonitor.generation
            DispatchQueue.main.async { [weak self] in
                guard let self, self.systemShortcutMonitor.generation == token else { return }
                self.releaseControl()
                self.publishShortcutStatus(message, running: false)
            }
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func isInputTarget(of event: NSEvent) -> Bool {
        guard let window, event.window === window else { return false }
        switch event.type {
        case .keyDown, .keyUp, .flagsChanged:
            return window.firstResponder === self
        default:
            guard let content = window.contentView,
                  let hit = content.hitTest(content.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow) else { return false }
            return hit === self || hit.isDescendant(of: self)
        }
    }

    override func layout() {
        super.layout()
        onLayout?()
        updateVideoViewport()
        updateLayerFrame()
        updateAnnotationLayers()
        updateAnnotationReadiness()
        if videoLayer.status == .failed || displayedFrame == nil || (!awaitingDisplayTick && mailbox.hasPendingFrame) {
            showLatestFrame()
        }
        let currentPictureRect = pictureRect
        if currentPictureRect != lastInvalidatedCursorRect {
            lastInvalidatedCursorRect = currentPictureRect
            window?.invalidateCursorRects(for: self)
        }
        updateCursorPresentation()
    }

    private func updateVideoViewport() {
        guard let window, scalingMode == .fitWindow else {
            videoViewport = nil
            return
        }
        guard !window.inLiveResize else { return }
        let size = convertToBacking(bounds.size)
        guard size.width.isFinite, size.height.isFinite, size.width >= 2, size.height >= 2 else {
            videoViewport = nil
            return
        }
        let maximum = CGFloat(StreamSettings.nativeLongestEdge)
        let width = 2 * Int(min(size.width, maximum) / 2)
        let height = 2 * Int(min(size.height, maximum) / 2)
        videoViewport = VideoViewport(width: width, height: height)
    }

    private func updateLayerFrame() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer.frame = scalingMode == .fitWindow ? bounds : pictureRect
        videoLayer.contentsScale = window?.backingScaleFactor ?? 1
        displayWindowCover.frame = bounds
        dropHighlightLayer.frame = bounds.insetBy(dx: 4, dy: 4)
        CATransaction.commit()
    }

    nonisolated static func extractDroppedFileURLs(from pasteboard: NSPasteboard) -> [URL] {
        guard let objects = pasteboard.readObjects(forClasses: [NSURL.self],
                                                   options: [.urlReadingFileURLsOnly: true]) as? [URL] else {
            return []
        }
        var seen = Set<String>()
        var urls: [URL] = []
        for url in objects where url.isFileURL && !url.path.isEmpty {
            let standardized = url.standardizedFileURL
            let key = standardized.path.precomposedStringWithCanonicalMapping
            if seen.insert(key).inserted {
                urls.append(standardized)
            }
        }
        return urls
    }

    private func setFileDropTargeted(_ targeted: Bool) {
        guard isFileDropTargeted != targeted else { return }
        isFileDropTargeted = targeted
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dropHighlightLayer.borderColor = NSColor.controlAccentColor.cgColor
        dropHighlightLayer.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.08).cgColor
        dropHighlightLayer.isHidden = !targeted
        CATransaction.commit()
    }

    private func validateFileDrop(_ sender: any NSDraggingInfo) -> [URL]? {
        guard !pointerInputSuspended, let canAcceptFileDrop else { return nil }
        let urls = Self.extractDroppedFileURLs(from: sender.draggingPasteboard)
        guard !urls.isEmpty, canAcceptFileDrop(urls) else { return nil }
        return urls
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let accepted = validateFileDrop(sender) != nil
        setFileDropTargeted(accepted)
        return accepted ? .copy : []
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let accepted = validateFileDrop(sender) != nil
        setFileDropTargeted(accepted)
        return accepted ? .copy : []
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        setFileDropTargeted(false)
    }

    override func concludeDragOperation(_ sender: (any NSDraggingInfo)?) {
        setFileDropTargeted(false)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        setFileDropTargeted(false)
        guard let urls = validateFileDrop(sender), let onDropFiles else { return false }
        onUserActivity?()
        return onDropFiles(urls)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
        updateVideoViewport()
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        needsLayout = true
        updateVideoViewport()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        displayLink?.invalidate()
        displayLink = nil
        disengageRelativeMouseCapture()
        cancelScrollGesture()
        cancelTrackpadGestures()
        cancelPointerMoves()
        setFileDropTargeted(false)
        needsLayout = true
        updateVideoViewport()
        if systemShortcutMonitor.isRunning { releaseControl() }
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        systemShortcutMonitor.stop()
        shortcutStartAttempted = false
        guard let window else { publishShortcutStatus(shortcutIdleStatus, running: false); return }
        window.acceptsMouseMovedEvents = true
        observers.append(NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification,
            object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.disengageRelativeMouseCapture()
                    self?.releaseControl()
                    self?.updateCursorPresentation()
                }
            })
        observers.append(NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification,
            object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.reconcileSystemShortcutCapture()
                    self?.reconcileRelativeMouseCapture()
                    self?.updateCursorPresentation()
                }
            })
        observers.append(NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification,
            object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.resumeFramePresentation() }
            })
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification,
            object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.disengageRelativeMouseCapture()
                    self?.releaseControl()
                    self?.updateCursorPresentation()
                }
            })
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
            object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.reconcileSystemShortcutCapture()
                    self?.reconcileRelativeMouseCapture()
                    self?.updateCursorPresentation()
                }
            })
        for name in [NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.onFullScreen?(self.window?.styleMask.contains(.fullScreen) == true)
                    self.reconcileSystemShortcutCapture()
                    self.reconcileRelativeMouseCapture()
                }
            })
        }
        onFullScreen?(window.styleMask.contains(.fullScreen))
        reconcileSystemShortcutCapture()
        reconcileRelativeMouseCapture()
        lastInvalidatedCursorRect = pictureRect
        window.invalidateCursorRects(for: self)
        updateCursorPresentation()
        resumeFramePresentation()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        tracking = area
        addTrackingArea(area)
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if cursorState.enabled, !isRelativeMouseCaptured, canControl, !pointerInputSuspended {
            addCursorRect(pictureRect, cursor: localCursor)
        }
    }

    @discardableResult
    func receiveCursorStatus(_ control: CursorControl) -> Bool {
        guard cursorState.status(control) else { return false }
        if commitDisplayedStreamCursorIfReady() { return true }
        refreshCursorImage()
        return false
    }
    func receiveCursorBinding(_ control: CursorControl) {
        guard cursorState.bind(control) else { return }
        _ = commitDisplayedStreamCursorIfReady()
    }
    func receiveCursorShape(_ shape: CursorShape) { if cursorState.update(shape) { refreshCursorImage() } }
    func receiveCursorPosition(_ position: CursorPosition) { if cursorState.update(position) { updateCursorPresentation() } }

    private func commitDisplayedStreamCursorIfReady() -> Bool {
        guard displayedFrame != nil, displayReadinessRequest == nil, let displayStream,
              cursorState.commit(displayStream) else { return false }
        refreshCursorImage(forcePublish: true)
        return true
    }

    private func refreshCursorImage(forcePublish: Bool = false) {
        let decoded = cursorState.image.flatMap(CursorBitmap.image)
        cursorImage = decoded ?? NSCursor.arrow.image
        if let value = cursorState.image, let decoded {
            cursorHotSpot = NSPoint(x: value.hotSpotX, y: value.hotSpotY)
            localCursor = NSCursor(image: decoded, hotSpot: cursorHotSpot)
        } else { localCursor = .arrow; cursorHotSpot = NSCursor.arrow.hotSpot }
        let flags = (cursorState.enabled, decoded != nil)
        if forcePublish || cursorPublished?.0 != flags.0 || cursorPublished?.1 != flags.1 {
            cursorPublished = flags
            onCursorPresentation?(flags.0, flags.1)
        }
        window?.invalidateCursorRects(for: self)
        updateCursorPresentation()
    }

    private func updateCursorPresentation() {
        let localOwnsPointer = !isRelativeMouseCaptured && localPointerInside
            && window?.isKeyWindow == true && canControl && !pointerInputSuspended
        guard cursorState.enabled, !localOwnsPointer, let position = cursorState.position, position.insideDisplay else {
            if !remoteCursorView.isHidden { remoteCursorView.isHidden = true }
            return
        }
        let image = cursorImage ?? NSCursor.arrow.image
        let hotSpot = cursorHotSpot
        let rect = pictureRect
        remoteCursorView.image = image
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        remoteCursorView.frame = NSRect(x: rect.minX + position.x * rect.width - hotSpot.x,
                                       y: rect.minY + position.y * rect.height - hotSpot.y,
                                       width: image.size.width, height: image.size.height)
        remoteCursorView.isHidden = false
        CATransaction.commit()
    }

    func setPointerFrameRate(_ framesPerSecond: Int) {
        let interval = PointerMovePacer.interval(forFramesPerSecond: framesPerSecond)
        movePacer.setInterval(interval)
        dragPacer.setInterval(interval)
        scrollPacer.setInterval(ScrollInputPacer.interval(forFramesPerSecond: framesPerSecond))
        if moveTimer != nil { moveTimer?.invalidate(); moveTimer = nil; moveGeneration = UUID(); schedulePointerMove() }
        if dragTimer != nil { dragTimer?.invalidate(); dragTimer = nil; dragGeneration = UUID(); schedulePointerDrag() }
        if scrollTimer != nil { scrollTimer?.invalidate(); scrollTimer = nil; scrollGeneration = UUID(); scheduleScroll() }
    }

    private func schedulePointerMove() {
        guard moveTimer == nil, let delay = movePacer.nextDelay(now: SessionClock.now) else { return }
        let token = moveGeneration
        let timer = Timer(timeInterval: max(0.0001, delay), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.moveGeneration == token else { return }
                self.moveTimer = nil
                if let input = self.movePacer.takeDue(now: SessionClock.now), self.canControl, !self.pointerInputSuspended {
                    self.onInput?(input)
                }
                self.schedulePointerMove()
            }
        }
        timer.tolerance = 0.001
        moveTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func schedulePointerDrag() {
        guard dragTimer == nil, let delay = dragPacer.nextDelay(now: SessionClock.now) else { return }
        let token = dragGeneration
        let timer = Timer(timeInterval: max(0.0001, delay), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.dragGeneration == token else { return }
                self.dragTimer = nil
                if let input = self.dragPacer.takeDue(now: SessionClock.now), self.canControl, !self.pointerInputSuspended {
                    self.onInput?(input)
                }
                self.schedulePointerDrag()
            }
        }
        timer.tolerance = 0.001
        dragTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func scheduleScroll() {
        guard scrollTimer == nil, let delay = scrollPacer.nextDelay(now: SessionClock.now) else { return }
        let token = scrollGeneration
        let timer = Timer(timeInterval: max(0.0001, delay), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.scrollGeneration == token else { return }
                self.scrollTimer = nil
                if let input = self.scrollPacer.takeDue(now: SessionClock.now), self.canControl, !self.pointerInputSuspended {
                    self.onInput?(input)
                }
                self.scheduleScroll()
            }
        }
        timer.tolerance = 0.001
        scrollTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func emitFlushedPointer(_ input: RemoteInput?) {
        guard let input, canControl, !pointerInputSuspended else { return }
        let previous = isFlushingPointerMoves
        isFlushingPointerMoves = true
        defer { isFlushingPointerMoves = previous }
        onInput?(input)
    }

    private func flushMovePacerOnly() {
        moveTimer?.invalidate(); moveTimer = nil; moveGeneration = UUID()
        emitFlushedPointer(movePacer.flush(now: SessionClock.now))
    }

    private func flushDragPacerOnly() {
        dragTimer?.invalidate(); dragTimer = nil; dragGeneration = UUID()
        emitFlushedPointer(dragPacer.flush(now: SessionClock.now))
    }

    private func flushScrollPacerOnly() {
        scrollTimer?.invalidate(); scrollTimer = nil; scrollGeneration = UUID()
        if let input = scrollPacer.flush(now: SessionClock.now), canControl, !pointerInputSuspended {
            onInput?(input)
        }
    }

    private func flushPointerMoves() {
        flushMovePacerOnly()
        flushDragPacerOnly()
        flushScrollPacerOnly()
    }

    private func cancelPointerMoves() {
        moveTimer?.invalidate(); moveTimer = nil; moveGeneration = UUID(); movePacer.cancel()
        dragTimer?.invalidate(); dragTimer = nil; dragGeneration = UUID(); dragPacer.cancel()
        scrollTimer?.invalidate(); scrollTimer = nil; scrollGeneration = UUID(); scrollPacer.cancel()
    }

    func makeVideoReceiver(diagnostics: PerformanceDiagnostics? = nil,
                           onAV1Failure: (() -> Void)? = nil, onHDRFailure: (() -> Void)? = nil,
                           makeDecoder: (PerformanceDiagnostics?) -> MediaCanvasDecoding = { VideoDecoder(diagnostics: $0) }) -> (VideoPacket, @escaping () -> Void) -> Void {
        mediaReceiverID = nil
        displayStream = nil
        retireMetal()
        screenshotCandidates.removeAll()
        annotationDisplayCandidates.removeAll()
        provedAnnotationGeometry = nil
        collaboration?.setCanvas(0)
        mediaReceiver?.stop()
        mediaReceiver = nil
        decoder.stop()
        mailbox.stopDiagnostics()
        awaitingDisplayTick = false
        cancelDisplayReadiness()
        decoder = makeDecoder(diagnostics)
        mailbox = LatestFrameMailbox(diagnostics: diagnostics)
        self.diagnostics = diagnostics
        let inbox = mailbox
        let decoder = decoder
        let sampleLock = NSLock()
        var sampleCache = VideoDisplayFormatCache()
        return { [weak self] packet, acknowledged in
            decoder.decode(packet) { [weak self] result in
                switch result {
                case .success(let image):
                    let prepared = sampleLock.withLock { sampleCache.sampleBuffer(for: image) }
                    if inbox.offer(image, sampleBuffer: prepared, sequence: packet.sequence, codec: packet.codec) {
                        DispatchQueue.main.async {
                            guard let self, self.mailbox === inbox else { return }
                            self.requestFramePresentation()
                        }
                    }
                    // Decode completion is independent of window visibility and display readiness.
                    acknowledged()
                case .failure(let error):
                    DispatchQueue.main.async {
                        guard let self, self.mailbox === inbox else { return }
                        if error is VideoHDRDecodeError, let onHDRFailure { onHDRFailure() }
                        else if packet.codec == .av1, let onAV1Failure { onAV1Failure() }
                        else { self.onFailure?(error.localizedDescription) }
                    }
                }
            }
        }
    }

    func makeMediaReceiver(diagnostics: PerformanceDiagnostics? = nil,
                           onAV1Failure: (@MainActor () -> Void)? = nil, onHDRFailure: (@MainActor () -> Void)? = nil,
                           clearRetainedImage: @escaping @MainActor () -> Bool = { false },
                           makeDecoder: @escaping (PerformanceDiagnostics?) -> MediaCanvasDecoding = { VideoDecoder(diagnostics: $0) }) -> MediaCanvasReceiver {
        mediaReceiver?.stop()
        self.diagnostics = diagnostics
        let token = UUID()
        mediaReceiverID = token
        let receiver = MediaCanvasReceiver(diagnostics: diagnostics, makeDecoder: makeDecoder, willDisplay: { [weak self] stream in
            guard let self, self.mediaReceiverID == token, self.displayStream != stream else { return }
            self.displayStream = stream
            self.annotationPrevious = nil
            self.screenshotCandidates.removeAll()
            self.annotationDisplayCandidates.removeAll()
            self.provedAnnotationGeometry = nil
            let clear = self.requiresDisplayWindowBinding || clearRetainedImage()
            self.retireMetal()
            if clear { self.videoLayer.flushAndRemoveImage() }
            self.updateDisplayWindowCover()
            self.collaboration?.setCanvas(0)
        }, onAV1Failure: onAV1Failure, onHDRFailure: onHDRFailure) { [weak self] inbox in
            guard let self, self.mediaReceiverID == token else { return }
            if self.mailbox !== inbox {
                self.decoder.stop()
                self.mailbox.stopDiagnostics()
                self.awaitingDisplayTick = false
                self.cancelDisplayReadiness()
                self.screenshotCandidates.removeAll()
                self.videoLayer.flush()
                self.displayedFrame = nil
                self.formatCache.reset()
                self.mailbox = inbox
                self.showLatestFrame()
                return
            }
            self.requestFramePresentation()
        }
        mediaReceiver = receiver
        return receiver
    }

    private func ensureDisplayLink() -> CADisplayLink? {
        let maxFPS = max(60, window?.screen?.maximumFramesPerSecond ?? 60)
        if let displayLink {
            if maxFPS > 60 {
                displayLink.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: Float(maxFPS), preferred: Float(maxFPS))
            }
            return displayLink
        }
        guard window != nil else { return nil }
        let target = DisplayLinkTarget(self)
        let link = self.displayLink(target: target, selector: #selector(DisplayLinkTarget.step(_:)))
        if maxFPS > 60 {
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: Float(maxFPS), preferred: Float(maxFPS))
        }
        link.isPaused = true
        link.add(to: .main, forMode: .common)
        displayLink = link
        return link
    }

    fileprivate func displayLinkFired(_ link: CADisplayLink) {
        guard displayLink === link else { return }
        updateAnnotationReadiness()
        presentPendingFrame()
    }

    func presentPendingFrame() {
        awaitingDisplayTick = false
        guard mailbox.hasPendingFrame else {
            displayLink?.isPaused = !waitingForAnnotationPresentation
            return
        }
        showLatestFrame()
    }

    private func resumeFramePresentation() {
        // A link bound to the old window may never tick again. An occupied
        // mailbox coalesces future notifications until we drain it.
        presentPendingFrame()
        if waitingForAnnotationPresentation { ensureDisplayLink()?.isPaused = false }
    }

    func requestFramePresentation() {
        // Layout or reattachment can consume this notification first.
        // The mailbox retains the last sample for display-layer recovery.
        guard mailbox.hasPendingFrame else { return }
        guard let window, window.isVisible, window.occlusionState.contains(.visible), displayedFrame != nil else {
            showLatestFrame()
            return
        }
        let maxFPS = max(60, window.screen?.maximumFramesPerSecond ?? 60)
        let vsyncInterval = 1.0 / Double(maxFPS)
        let now = SessionClock.uptime
        if !awaitingDisplayTick, now - lastPresentedAt >= vsyncInterval * 0.85 {
            showLatestFrame()
            return
        }
        if let link = ensureDisplayLink() {
            awaitingDisplayTick = true
            link.isPaused = false
        } else {
            showLatestFrame()
        }
    }

    private func cancelDisplayReadiness() {
        guard displayReadinessRequest != nil else { return }
        displayReadinessRequest = nil
        videoLayer.stopRequestingMediaData()
    }

    private func retireMetal() {
        metalRenderer?.retire()
        convertedFrame = nil
        usingMetalConversion = false
    }

    private func showLatestFrame() {
        // The mailbox coalesces further decodes while the GPU owns a draw.
        // Its completion wakes us even when this is the last frame.
        if metalRenderer?.busy == true {
            displayLink?.isPaused = !waitingForAnnotationPresentation
            return
        }
        if videoLayer.status == .failed { videoLayer.flush() }
        guard videoLayer.isReadyForMoreMediaData else {
            if displayReadinessRequest == nil {
                let request = UUID()
                displayReadinessRequest = request
                videoLayer.requestMediaDataWhenReady(on: .main) { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.displayReadinessRequest == request else { return }
                        self.showLatestFrame()
                    }
                }
            }
            return
        }
        cancelDisplayReadiness()
        awaitingDisplayTick = false
        displayLink?.isPaused = !waitingForAnnotationPresentation
        if let ready = convertedFrame {
            convertedFrame = nil
            if let sample = formatCache.sampleBuffer(for: ready.image) {
                usingMetalConversion = true
                commitPresentedCursor()
                videoLayer.enqueue(sample)
                ready.submitted()
                recordDisplayedFrame(ready.image, codec: ready.codec, hdr: false, useHDR: false)
                if mailbox.hasPendingFrame { requestFramePresentation() }
                return
            }
            metalRenderer = nil
        }
        // An offer racing this take either wins this tick or schedules
        // exactly one new notification. Never hold an older frame aside.
        guard let received = mailbox.takeSampleWithTiming() else { return }
        let enqueueStarted = diagnostics?.start()
        guard let input = received.sampleBuffer ?? formatCache.sampleBuffer(for: received.frame) else { return }
        let hdr = VideoColorProfile.isPQDecoded(received.frame)
        if #available(macOS 26, *) { videoLayer.preferredDynamicRange = hdr ? .high : .standard }
        else { videoLayer.wantsExtendedDynamicRangeContent = hdr }
        let useHDR = hdr && (window?.screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1) > 1
        guard let sample = hdr && !useHDR ? toneMapper.sample(for: input) : input,
              let image = CMSampleBufferGetImageBuffer(sample) else { return }
        if useHDR != displayUsesHDR {
            videoLayer.flushAndRemoveImage()
            displayUsesHDR = useHDR
        }
        let submitted: @Sendable () -> Void = { [diagnostics, decodedAt = received.decodedAt, sequence = received.sequence] in
            // Preserve the same diagnostics endpoint for both renderers.
            diagnostics?.record(.decodeToDisplay, since: decodedAt, kind: .video, identifier: sequence.map(UInt64.init))
            diagnostics?.record(.displayEnqueue, since: enqueueStarted, kind: .video, identifier: sequence.map(UInt64.init))
        }
        if !hdr, let renderer = metalRenderer, window?.isVisible == true,
           window?.isMiniaturized == false, !isHiddenOrHasHiddenAncestor, let format = MetalVideoFormat(image) {
            renderer.convert(image, format: format) { [weak self, weak renderer, codec = received.codec] output in
                guard let self, let renderer, self.metalRenderer === renderer else { return }
                if let output {
                    self.convertedFrame = ConvertedFrame(image: output, codec: codec, submitted: submitted)
                } else {
                    // The retained decoder sample is still valid. Retry it
                    // through the system renderer without a decoder reset.
                    self.metalRenderer = nil
                }
                self.showLatestFrame()
            }
            return
        }
        usingMetalConversion = false
        commitPresentedCursor()
        videoLayer.enqueue(sample)
        submitted()
        recordDisplayedFrame(image, codec: received.codec, hdr: hdr, useHDR: useHDR)
    }

    private func commitPresentedCursor() {
        // Keep the old cursor mode while the layer is busy or sample creation fails.
        // Clear its retained image before changing modes so a burned-in old cursor
        // cannot remain visible underneath the immediate local cursor.
        let previousCursorMode = cursorState.enabled
        if let displayStream, cursorState.commit(displayStream) {
            if cursorState.enabled != previousCursorMode { videoLayer.flushAndRemoveImage() }
            refreshCursorImage(forcePublish: true)
        }
    }

    private func recordDisplayedFrame(_ image: CVPixelBuffer, codec: VideoCodec?, hdr: Bool, useHDR: Bool) {
        screenshotCandidates.append(image, at: SessionClock.uptime)
        if let codec { onDecodedFormat?(hdr ? (useHDR ? .pq : .toneMappedPQ) : .sdr, codec) }
        let firstEnqueueInStream = displayedFrame == nil
        displayedFrame = image
        if firstEnqueueInStream, let displayStream { onMediaFrameEnqueued?(displayStream) }
        if let ready = onFirstFrameEnqueued {
            onFirstFrameEnqueued = nil
            ready()
        }
        if (requiresDisplayWindowBinding || annotationDeclaration != nil || collaboration?.surfaceAvailable == true), displayStream != nil {
            if let last = annotationDisplayCandidates.last,
               CVPixelBufferGetWidth(last) != CVPixelBufferGetWidth(image)
                || CVPixelBufferGetHeight(last) != CVPixelBufferGetHeight(image) {
                annotationDisplayCandidates.removeAll()
                provedAnnotationGeometry = nil
                collaboration?.setCanvas(0)
            }
            annotationDisplayCandidates.append(image)
            if annotationDisplayCandidates.count > 4 { annotationDisplayCandidates.removeFirst() }
            updateAnnotationReadiness()
            if waitingForAnnotationPresentation { ensureDisplayLink()?.isPaused = false }
        }
        lastPresentedAt = SessionClock.uptime
    }

    func reset() {
        onFirstFrameEnqueued = nil
        onMediaFrameEnqueued = nil
        localInputEpoch = nil
        displayLink?.invalidate()
        displayLink = nil
        lastPresentedAt = 0
        awaitingDisplayTick = false
        disengageRelativeMouseCapture()
        cancelPointerMoves()
        activeScroll = nil
        activeMagnify = nil
        activeRotate = nil
        supportsRelativeMouse = false
        relativeMouseEnabled = false
        forwardsTrackpadGestures = false
        setFileDropTargeted(false)
        movePacer.setInterval(PointerMovePacer.interval)
        dragPacer.setInterval(PointerMovePacer.interval)
        scrollPacer.setInterval(ScrollInputPacer.interval)
        cursorState = CursorPresentationState(); cursorImage = nil; localCursor = .arrow
        cursorPublished = nil; localPointerInside = false; lastInvalidatedCursorRect = .null
        refreshCursorImage()
        shortcutSessionActive = false
        releaseControl()
        canControl = false
        remoteHostUsesControlPaste = false
        mediaReceiverID = nil
        displayStream = nil
        annotationDeclaration = nil
        confirmedDisplayWindowSelection = false
        updateDisplayWindowCover()
        screenshotCandidates.removeAll()
        annotationDisplayCandidates.removeAll()
        provedAnnotationGeometry = nil
        annotationPrevious = nil
        annotationGesture = false
        penDevices.removeAll()
        pressedPen = nil
        collaboration?.setCanvas(0)
        collaboration = nil
        updateAnnotationLayers()
        mediaReceiver?.stop()
        mediaReceiver = nil
        decoder.stop()
        mailbox.stopDiagnostics()
        decoder = VideoDecoder()
        mailbox = LatestFrameMailbox()
        diagnostics = nil
        cancelDisplayReadiness()
        retireMetal()
        videoLayer.flushAndRemoveImage()
        if #available(macOS 26, *) { videoLayer.preferredDynamicRange = .standard }
        else { videoLayer.wantsExtendedDynamicRangeContent = false }
        displayUsesHDR = false
        displayedFrame = nil
        formatCache.reset()
    }

    func releaseControl() {
        cancelComposition()
        collaboration?.endPen()
        disengageRelativeMouseCapture()
        cancelPointerMoves()
        activeScroll = nil
        activeMagnify = nil
        activeRotate = nil
        interactionRevision &+= 1
        if window?.firstResponder === self, window?.makeFirstResponder(nil) == true { return }
        systemShortcutMonitor.stop()
        shortcutStartAttempted = false
        publishShortcutStatus(shortcutIdleStatus, running: false)
        capsLockMonitor.reset()
        localShortcutKeys.removeAll()
        onRelease?()
        onFocus?(false)
    }

    override func becomeFirstResponder() -> Bool {
        capsLockMonitor.reset(); localShortcutKeys.removeAll(); onFocus?(true)
        // NSWindow assigns firstResponder after this callback returns.
        DispatchQueue.main.async { [weak self] in
            self?.reconcileSystemShortcutCapture()
            self?.reconcileRelativeMouseCapture()
        }
        return true
    }
    override func resignFirstResponder() -> Bool {
        cancelComposition()
        collaboration?.endPen()
        disengageRelativeMouseCapture()
        cancelPointerMoves()
        activeScroll = nil
        activeMagnify = nil
        activeRotate = nil
        systemShortcutMonitor.stop()
        shortcutStartAttempted = false
        publishShortcutStatus(shortcutIdleStatus, running: false)
        capsLockMonitor.reset(); localShortcutKeys.removeAll(); onRelease?(); onFocus?(false)
        return true
    }

    private var shouldCaptureRelativeMouse: Bool {
        let rect = pictureRect
        return relativeMouseEnabled
            && supportsRelativeMouse
            && !annotationDrawing
            && canControl
            && !pointerInputSuspended
            && window != nil
            && window?.isKeyWindow == true
            && window?.firstResponder === self
            && isApplicationActive()
            && rect.width > 0
            && rect.height > 0
    }

    func reconcileRelativeMouseCapture() {
        if shouldCaptureRelativeMouse {
            guard !isRelativeMouseCaptured else { return }
            flushPointerMoves()
            isRelativeMouseCaptured = true
            warpCursorToPictureCenter()
            mouseAssociator.setCursorHidden(true)
            mouseAssociator.setCursorAssociated(false)
            window?.invalidateCursorRects(for: self)
            updateCursorPresentation()
            onRelativeMouseCaptureChanged?(true)
        } else {
            disengageRelativeMouseCapture()
        }
    }

    private func disengageRelativeMouseCapture() {
        guard isRelativeMouseCaptured else {
            mouseAssociator.setCursorAssociated(true)
            mouseAssociator.setCursorHidden(false)
            return
        }
        flushPointerMoves()
        isRelativeMouseCaptured = false
        mouseAssociator.setCursorAssociated(true)
        mouseAssociator.setCursorHidden(false)
        window?.invalidateCursorRects(for: self)
        updateCursorPresentation()
        onRelativeMouseCaptureChanged?(false)
    }

    private func warpCursorToPictureCenter() {
        guard let window else { return }
        let rect = pictureRect
        guard rect.width > 0, rect.height > 0 else { return }
        let windowPoint = convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
        let appKitScreenPoint = window.convertPoint(toScreen: windowPoint)
        let mainHeight = NSScreen.screens.first?.frame.height ?? CGDisplayBounds(CGMainDisplayID()).height
        let quartzPoint = CGPoint(x: appKitScreenPoint.x, y: mainHeight - appKitScreenPoint.y)
        mouseAssociator.warpCursor(to: quartzPoint)
    }

    func updateSystemShortcutCapture(sessionActive: Bool, accessibility: Bool, inputMonitoring: Bool, retry: Bool = false) {
        shortcutSessionActive = sessionActive
        let previous = missingShortcutPermission
        missingShortcutPermission = .missingKeyboardPermission(accessibility: accessibility, inputMonitoring: inputMonitoring)
        reconcileSystemShortcutCapture(retry: retry || previous != missingShortcutPermission)
    }

    /// System shortcuts are captured in a window as well, not only in full screen; the viewer's choice.
    var capturesSystemShortcuts = true {
        didSet {
            guard oldValue != capturesSystemShortcuts else { return }
            reconcileSystemShortcutCapture(retry: true)
        }
    }
    var shortcutPreferences = SystemShortcutPreferences() {
        didSet {
            guard oldValue != shortcutPreferences else { return }
            reconcileSystemShortcutCapture(retry: false)
        }
    }
    var capturesSystemShortcutsInWindow = false {
        didSet {
            guard oldValue != capturesSystemShortcutsInWindow else { return }
            reconcileSystemShortcutCapture(retry: true)
        }
    }

    private var shortcutScope: SystemShortcutScope {
        SystemShortcutScope(sessionActive: shortcutSessionActive, canControl: canControl,
            fullScreen: window?.styleMask.contains(.fullScreen) == true,
            keyWindow: isApplicationActive() && window?.isKeyWindow == true,
            canvasFocused: window?.firstResponder === self,
            capturesInWindow: capturesSystemShortcutsInWindow,
            capturesSystemShortcuts: capturesSystemShortcuts && localInputEpoch == nil)
    }

    private var shortcutIdleStatus: String {
        guard capturesSystemShortcuts else { return "已关闭：系统快捷键保留在本机执行" }
        // Opening settings releases focus. Keep the missing permission visible there until it takes effect.
        if let missingShortcutPermission { return missingShortcutPermission.shortcutStatus }
        let exceptionNote = shortcutPreferences.localExceptions.isEmpty ? "" : "（已配置 \(shortcutPreferences.localExceptions.count) 项例外）"
        return capturesSystemShortcutsInWindow
            ? "控制画面获得焦点后转发系统快捷键\(exceptionNote)"
            : "全屏控制画面获得焦点后转发系统快捷键\(exceptionNote)"
    }

    private var shortcutRunningStatus: String {
        let releaseText = shortcutPreferences.combo(for: .releaseControl)?.displayString ?? "⌃⌥⎋"
        let exceptionNote = shortcutPreferences.localExceptions.isEmpty ? "" : "（已排除 \(shortcutPreferences.localExceptions.count) 项例外）"
        if window?.styleMask.contains(.fullScreen) == true {
            let fullScreenText = shortcutPreferences.combo(for: .toggleFullScreen)?.displayString ?? "⌃⌘F"
            return "系统快捷键正在转发\(exceptionNote)；\(releaseText) 释放，\(fullScreenText) 退出全屏"
        }
        return "系统快捷键正在转发\(exceptionNote)；\(releaseText) 释放控制后恢复本机快捷键"
    }

    private func clearRemoteModifiersForLocalException() {
        guard canControl, window?.firstResponder === self else { return }
        var clear = RemoteInput(kind: .flags)
        clear.flags = 0
        onInput?(clear)
    }

    private func reconcileSystemShortcutCapture(retry: Bool = false) {
        guard shortcutScope.isActive else {
            let wasCapturing = systemShortcutMonitor.isRunning || (shortcutStatus?.1 == true)
            systemShortcutMonitor.stop()
            shortcutStartAttempted = false
            if wasCapturing { activeScroll = nil; onRelease?() }
            if retry || shortcutStatus?.1 != false {
                publishShortcutStatus(shortcutIdleStatus, running: false)
            }
            return
        }
        if let missingShortcutPermission {
            if systemShortcutMonitor.isRunning { releaseControl() }
            else { systemShortcutMonitor.stop() }
            shortcutStartAttempted = false
            publishShortcutStatus(missingShortcutPermission.shortcutStatus, running: false)
            return
        }
        guard !SystemShortcutMonitor.secureInputActive else {
            if systemShortcutMonitor.isRunning { releaseControl() }
            else { systemShortcutMonitor.stop() }
            shortcutStartAttempted = false
            publishShortcutStatus("本机安全输入已开启，系统快捷键转发暂不可用", running: false)
            return
        }
        if systemShortcutMonitor.isRunning { publishShortcutStatus(shortcutRunningStatus, running: true); return }
        guard retry || !shortcutStartAttempted else {
            if shortcutStatus?.1 == true { publishShortcutStatus("系统快捷键转发已暂停，请重新检测", running: false) }
            return
        }
        if shortcutStartAttempted { activeScroll = nil; onRelease?() }
        shortcutStartAttempted = true
        do {
            try systemShortcutMonitor.start()
            publishShortcutStatus(shortcutRunningStatus, running: true)
        } catch {
            systemShortcutMonitor.stop()
            publishShortcutStatus(error.localizedDescription, running: false)
        }
    }

    private func publishShortcutStatus(_ message: String, running: Bool) {
        guard shortcutStatus?.0 != message || shortcutStatus?.1 != running else { return }
        shortcutStatus = (message, running)
        onSystemShortcutStatus?(message, running)
    }

    func pictureRect(for bounds: CGRect) -> CGRect {
        if scalingMode == .original1To1 {
            let size = window == nil ? remoteSize : convertFromBacking(remoteSize)
            if size.width <= bounds.width, size.height <= bounds.height {
                let rect = CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
                                  width: size.width, height: size.height)
                guard window != nil else { return rect }
                return backingAlignedRect(rect, options: [.alignMinXNearest, .alignMinYNearest,
                                                          .alignWidthNearest, .alignHeightNearest])
            }
        }
        let scale = min(bounds.width / max(1, remoteSize.width), bounds.height / max(1, remoteSize.height))
        let size = CGSize(width: remoteSize.width * scale, height: remoteSize.height * scale)
        return CGRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2,
                      width: size.width, height: size.height)
    }

    private var pictureRect: CGRect { pictureRect(for: bounds) }

    private func pointer(_ event: NSEvent, _ kind: RemoteInput.Kind) {
        guard canControl, !pointerInputSuspended, !annotationDrawing, window?.attachedSheet == nil else { return }
        if kind == .down, localInputEpoch != nil {
            cancelComposition()
            composition.anchor = convert(event.locationInWindow, from: nil)
        }
        if kind == .move {
            flushDragPacerOnly()
        } else if kind == .drag {
            flushMovePacerOnly()
            flushScrollPacerOnly()
        } else if kind == .scroll {
            flushMovePacerOnly()
            flushDragPacerOnly()
        } else {
            flushPointerMoves()
        }
        let point = convert(event.locationInWindow, from: nil)
        let rect = pictureRect
        let relativeLocked = isRelativeMouseCaptured
        localPointerInside = relativeLocked || rect.contains(point)
        updateCursorPresentation()
        if !localPointerInside {
            let modifierBits = UInt64(event.modifierFlags.rawValue)
            cancelScrollGesture(flags: modifierBits)
            cancelTrackpadGestures(flags: modifierBits)
        }
        guard rect.width > 0, rect.height > 0 else { return }
        if !relativeLocked && kind != .up && kind != .drag && !rect.contains(point) { return }
        var input = RemoteInput(kind: kind)
        input.x = relativeLocked ? 0.5 : min(1, max(0, (point.x - rect.minX) / rect.width))
        input.y = relativeLocked ? 0.5 : min(1, max(0, (point.y - rect.minY) / rect.height))
        input.flags = UInt64(event.modifierFlags.rawValue)
        if relativeLocked {
            input.relativeMouse = true
        }
        if kind == .move || kind == .drag {
            let rawDX = Double(event.deltaX)
            let rawDY = Double(event.deltaY)
            if rawDX.isFinite, rawDY.isFinite, rawDX != 0 || rawDY != 0 {
                let scale = RelativeMouseSensitivity.scale(
                    captured: relativeLocked, ignoresPictureScale: relativeMouseIgnoresPictureScale,
                    sensitivity: relativeMouseSensitivity,
                    picture: CGSize(width: Double(max(1, remoteSize.width) / rect.width),
                                    height: Double(max(1, remoteSize.height) / rect.height)))
                let scaleX = Double(scale.width)
                let scaleY = Double(scale.height)
                let limit = RemoteInput.maximumPointerDelta
                input.pointerDeltaX = min(limit, max(-limit, rawDX * scaleX))
                input.pointerDeltaY = min(limit, max(-limit, rawDY * scaleY))
            } else if relativeLocked {
                return
            }
        }
        onUserActivity?()
        if kind == .down || kind == .scroll { interactionRevision &+= 1 }
        if localPointerInside {
            if activeScroll != nil {
                activeScroll?.x = input.x; activeScroll?.y = input.y; activeScroll?.flags = input.flags
                activeScroll?.relativeMouse = input.relativeMouse
            }
            if activeMagnify != nil {
                activeMagnify?.x = input.x; activeMagnify?.y = input.y; activeMagnify?.flags = input.flags
                activeMagnify?.relativeMouse = input.relativeMouse
            }
            if activeRotate != nil {
                activeRotate?.x = input.x; activeRotate?.y = input.y; activeRotate?.flags = input.flags
                activeRotate?.relativeMouse = input.relativeMouse
            }
        }
        if kind == .down || kind == .up || kind == .drag {
            input.button = min(RemoteInput.maximumButtonNumber, max(0, event.buttonNumber))
            input.clicks = min(3, max(1, event.clickCount))
        }
        if kind == .scroll {
            let multiplier: Double = event.hasPreciseScrollingDeltas ? 1 : 12
            input.deltaX = min(3000, max(-3000, event.scrollingDeltaX * multiplier))
            input.deltaY = min(3000, max(-3000, event.scrollingDeltaY * multiplier))
            // Newer hosts replay a wheel as lines and a trackpad gesture with its phases; older ones use the pixels.
            if event.hasPreciseScrollingDeltas {
                input.scrollPhase = RemoteInput.ScrollPhase(event.phase)
                input.momentumPhase = RemoteInput.MomentumPhase(event.momentumPhase)
            } else {
                let limit = RemoteInput.maximumLineDelta
                input.lineDeltaX = min(limit, max(-limit, event.scrollingDeltaX))
                input.lineDeltaY = min(limit, max(-limit, event.scrollingDeltaY))
            }
            if let phase = input.scrollPhase {
                activeScroll = phase == .ended || phase == .cancelled ? nil : input
            } else if let momentum = input.momentumPhase {
                activeScroll = momentum == .ended ? nil : input
            } else { activeScroll = nil }
        }
        if kind == .move {
            if let ready = movePacer.offer(input, now: SessionClock.now) { onInput?(ready) }
            schedulePointerMove()
        } else if kind == .drag {
            if let pendingButton = dragPacer.pendingButton, pendingButton != input.button {
                flushDragPacerOnly()
            }
            if let ready = dragPacer.offer(input, now: SessionClock.now) { onInput?(ready) }
            schedulePointerDrag()
        } else if kind == .scroll {
            for ready in scrollPacer.offer(input, now: SessionClock.now) { onInput?(ready) }
            scheduleScroll()
        } else { onInput?(input) }
    }

    private func trackpadGesture(_ event: NSEvent, _ kind: RemoteInput.Kind) {
        guard forwardsTrackpadGestures, canControl, !pointerInputSuspended, !annotationDrawing else { return }
        flushPointerMoves()
        let point = convert(event.locationInWindow, from: nil)
        let rect = pictureRect
        let relativeLocked = isRelativeMouseCaptured
        localPointerInside = relativeLocked || rect.contains(point)
        updateCursorPresentation()
        if !localPointerInside {
            let modifierBits = UInt64(event.modifierFlags.rawValue)
            cancelScrollGesture(flags: modifierBits)
            cancelTrackpadGestures(flags: modifierBits)
            return
        }
        guard rect.width > 0, rect.height > 0 else { return }
        onUserActivity?()
        interactionRevision &+= 1
        var input = RemoteInput(kind: kind)
        input.x = relativeLocked ? 0.5 : min(1, max(0, (point.x - rect.minX) / rect.width))
        input.y = relativeLocked ? 0.5 : min(1, max(0, (point.y - rect.minY) / rect.height))
        input.flags = UInt64(event.modifierFlags.rawValue)
        if relativeLocked {
            input.relativeMouse = true
        }
        input.gesturePhase = RemoteInput.ScrollPhase(event.phase)
        switch kind {
        case .magnify:
            let raw = Double(event.magnification)
            guard raw.isFinite else { return }
            let limit = RemoteInput.maximumMagnification
            input.magnification = min(limit, max(-limit, raw))
            if let phase = input.gesturePhase {
                activeMagnify = (phase == .ended || phase == .cancelled) ? nil : input
            } else {
                activeMagnify = nil
            }
        case .rotate:
            let raw = Double(event.rotation)
            guard raw.isFinite else { return }
            let limit = RemoteInput.maximumRotation
            input.rotation = min(limit, max(-limit, raw))
            if let phase = input.gesturePhase {
                activeRotate = (phase == .ended || phase == .cancelled) ? nil : input
            } else {
                activeRotate = nil
            }
        case .smartMagnify:
            break
        default:
            return
        }
        onInput?(input)
    }

    override func mouseDown(with event: NSEvent) {
        pressedPen = nil
        guard window?.attachedSheet == nil else { return }
        if annotationDrawing {
            annotationGesture = true
            annotationPrevious = nil
            annotationPointer(event)
            return
        }
        guard let tookFocus = focusForPointerDown(event) else { return }
        if !pointerInputSuspended, !isRelativeMouseCaptured, window?.isKeyWindow == true,
           event.subtype == .tabletPoint, penDevices.contains(event.deviceID), let point = penPoint(event),
           collaboration?.beginPen(point) == true {
            cancelPointerMoves()
            pressedPen = event.deviceID
            return
        }
        pointer(event, .down)
        if tookFocus { reconcileRelativeMouseCapture() }
    }
    override func mouseUp(with event: NSEvent) {
        if pressedPen != nil {
            collaboration?.endPen()
            pressedPen = nil
            return
        }
        if annotationGesture {
            annotationGesture = false
            annotationPrevious = nil
            return
        }
        pointer(event, .up)
    }
    override func rightMouseDown(with event: NSEvent) {
        forwardPointerDown(event)
    }
    override func rightMouseUp(with event: NSEvent) { pointer(event, .up) }
    override func otherMouseDown(with event: NSEvent) {
        forwardPointerDown(event)
    }

    private func forwardPointerDown(_ event: NSEvent) {
        guard let tookFocus = focusForPointerDown(event) else { return }
        pointer(event, .down)
        if tookFocus { reconcileRelativeMouseCapture() }
    }

    private func focusForPointerDown(_ event: NSEvent) -> Bool? {
        guard canControl, !annotationDrawing, window?.attachedSheet == nil,
              isRelativeMouseCaptured || pictureRect.contains(convert(event.locationInWindow, from: nil)) else { return nil }
        guard let window, window.firstResponder !== self else { return false }
        guard window.makeFirstResponder(self), window.firstResponder === self else { return nil }
        return true
    }
    override func otherMouseUp(with event: NSEvent) { pointer(event, .up) }
    override func mouseDragged(with event: NSEvent) {
        if let pressedPen {
            if event.subtype == .tabletPoint, event.deviceID == pressedPen { updatePenPoint(event) }
            return
        }
        if annotationGesture { annotationPointer(event) }
        else { pointer(event, .drag) }
    }
    override func rightMouseDragged(with event: NSEvent) { pointer(event, .drag) }
    override func otherMouseDragged(with event: NSEvent) { pointer(event, .drag) }
    override func scrollWheel(with event: NSEvent) { pointer(event, .scroll) }
    override func magnify(with event: NSEvent) { trackpadGesture(event, .magnify) }
    override func rotate(with event: NSEvent) { trackpadGesture(event, .rotate) }
    override func smartMagnify(with event: NSEvent) { trackpadGesture(event, .smartMagnify) }
    override func mouseMoved(with event: NSEvent) {
        pointer(event, .move)
    }
    override func mouseEntered(with event: NSEvent) {
        localPointerInside = isRelativeMouseCaptured || pictureRect.contains(convert(event.locationInWindow, from: nil))
        updateCursorPresentation()
    }
    override func mouseExited(with event: NSEvent) {
        guard !isRelativeMouseCaptured else { return }
        localPointerInside = false; flushPointerMoves(); updateCursorPresentation()
        let modifierBits = UInt64(event.modifierFlags.rawValue)
        cancelScrollGesture(flags: modifierBits)
        cancelTrackpadGestures(flags: modifierBits)
    }

    // A quiet trackpad can still be touched. End its remote gesture only when its input target is lost;
    // zero deltas leave older hosts unchanged, while newer hosts receive an explicit phase ending.
    private func cancelScrollGesture(flags: UInt64? = nil) {
        guard var input = activeScroll else { return }
        activeScroll = nil
        flushPointerMoves()
        input.deltaX = 0; input.deltaY = 0
        if input.scrollPhase != nil { input.scrollPhase = .cancelled }
        else { input.momentumPhase = .ended }
        if let flags { input.flags = flags }
        onInput?(input)
    }

    private func cancelTrackpadGestures(flags: UInt64? = nil) {
        let magnifyToCancel = activeMagnify
        let rotateToCancel = activeRotate
        activeMagnify = nil
        activeRotate = nil
        guard magnifyToCancel != nil || rotateToCancel != nil else { return }
        flushPointerMoves()
        if var mag = magnifyToCancel {
            mag.magnification = 0
            mag.gesturePhase = .cancelled
            if let flags { mag.flags = flags }
            onInput?(mag)
        }
        if var rot = rotateToCancel {
            rot.rotation = 0
            rot.gesturePhase = .cancelled
            if let flags { rot.flags = flags }
            onInput?(rot)
        }
    }

    private func keyboard(_ event: NSEvent, _ kind: RemoteInput.Kind) {
        guard canControl, window?.firstResponder === self, event.keyCode <= 127 else { return }
        flushPointerMoves()
        var input = RemoteInput(kind: kind)
        input.keyCode = event.keyCode
        input.flags = UInt64(event.modifierFlags.rawValue)
        if localInputEpoch != nil { input.flags &= ~UInt64(NSEvent.ModifierFlags.capsLock.rawValue) }
        if kind == .keyDown { input.isRepeat = event.isARepeat }
        onInput?(input)
    }

    private func isRemotePasteShortcut(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> Bool {
        guard keyCode == 9 else { return false }
        if remoteHostUsesControlPaste {
            return modifiers.contains(.control) && !modifiers.contains(.command) && !modifiers.contains(.option)
        }
        return modifiers.contains(.command) && !modifiers.contains(.control) && !modifiers.contains(.option)
    }

    private func isRemoteCopyOrCutShortcut(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> Bool {
        guard keyCode == 8 || keyCode == 7 else { return false }
        if remoteHostUsesControlPaste {
            return modifiers.contains(.control) && !modifiers.contains(.command) && !modifiers.contains(.option)
        }
        return modifiers.contains(.command) && !modifiers.contains(.control) && !modifiers.contains(.option) && !modifiers.contains(.shift)
    }

    override func keyDown(with event: NSEvent) {
        onUserActivity?()
        if !event.isARepeat { interactionRevision &+= 1 }
        let rawFlags = UInt64(event.modifierFlags.rawValue)
        if shortcutPreferences.isLocalException(keyCode: event.keyCode, flags: rawFlags) {
            clearRemoteModifiersForLocalException()
            super.keyDown(with: event)
            return
        }
        if let action = shortcutPreferences.localAction(keyCode: event.keyCode, flags: rawFlags) {
            if action == .releaseControl {
                onExplicitRelease?()
                releaseControl()
            } else {
                localShortcutKeys.insert(event.keyCode)
                if !event.isARepeat {
                    switch action {
                    case .toggleFullScreen: onToggleFullScreen?()
                    case .captureRemoteFrame: onCaptureFrame?()
                    default: onLocalShortcutAction?(action)
                    }
                }
            }
            return
        }
        let modifiers = event.modifierFlags.intersection([.control, .command, .option, .shift])
        if localInputEpoch != nil, modifiers.contains(.command) { cancelComposition() }
        if canControl, !pointerInputSuspended, !remoteHostUsesControlPaste, modifiers == [.command],
           event.keyCode == 9, window?.firstResponder === self {
            if localShortcutKeys.contains(9) { return }
            if !event.isARepeat, onDirectPaste?() == true {
                localShortcutKeys.insert(9)
                return
            }
        }
        if synchronizesClipboard, isRemotePasteShortcut(keyCode: event.keyCode, modifiers: modifiers),
           window?.firstResponder === self,
           localShortcutKeys.contains(9) || (!event.isARepeat && holdsPaste?() != false) {
            localShortcutKeys.insert(9)
            if !event.isARepeat {
                var input = RemoteInput(kind: .keyDown)
                input.keyCode = 9
                input.flags = UInt64(event.modifierFlags.rawValue)
                onPaste?(input)
            }
            return
        }
        if synchronizesClipboard || onDirectPaste != nil, isRemoteCopyOrCutShortcut(keyCode: event.keyCode, modifiers: modifiers),
           window?.firstResponder === self, !event.isARepeat {
            onRemoteCopyOrCut?()
        }
        if (usesCapsLockActions || localInputEpoch != nil) && event.keyCode == 57 { return }
        if localInputEpoch != nil, !modifiers.contains(.command), !modifiers.contains(.control) {
            flushPointerMoves()
            if processLocalInput(event) {
                localShortcutKeys.insert(event.keyCode)
                return
            }
        }
        keyboard(event, .keyDown)
    }
    override func keyUp(with event: NSEvent) {
        if localShortcutKeys.remove(event.keyCode) != nil { return }
        if (usesCapsLockActions || localInputEpoch != nil) && event.keyCode == 57 { return }
        keyboard(event, .keyUp)
    }
    override func flagsChanged(with event: NSEvent) {
        onUserActivity?()
        if localInputEpoch != nil { _ = inputContext?.handleEvent(event) }
        if (usesCapsLockActions || localInputEpoch != nil) && event.keyCode == 57 { return }
        keyboard(event, .flags)
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard canControl, window?.firstResponder === self, event.type == .keyDown else {
            return super.performKeyEquivalent(with: event)
        }
        if shortcutPreferences.isLocalException(keyCode: event.keyCode, flags: UInt64(event.modifierFlags.rawValue)) {
            clearRemoteModifiersForLocalException()
            return super.performKeyEquivalent(with: event)
        }
        keyDown(with: event)
        return true
    }

    deinit {
        if displayReadinessRequest != nil { videoLayer.stopRequestingMediaData() }
        displayLink?.invalidate()
        moveTimer?.invalidate()
        dragTimer?.invalidate()
        scrollTimer?.invalidate()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }
}

private extension RemoteInput.ScrollPhase {
    init?(_ phase: NSEvent.Phase) {
        if phase.contains(.mayBegin) { self = .mayBegin }
        else if phase.contains(.began) { self = .began }
        else if phase.contains(.changed) { self = .changed }
        else if phase.contains(.ended) { self = .ended }
        else if phase.contains(.cancelled) { self = .cancelled }
        else { return nil }
    }
}

private extension RemoteInput.MomentumPhase {
    init?(_ phase: NSEvent.Phase) {
        if phase.contains(.began) { self = .began }
        else if phase.contains(.changed) { self = .changed }
        else if phase.contains(.ended) || phase.contains(.cancelled) { self = .ended }
        else { return nil }
    }
}

struct CanvasView: NSViewRepresentable {
    let canvas: RemoteCanvas
    func makeNSView(context: Context) -> RemoteCanvas { canvas }
    func updateNSView(_ nsView: RemoteCanvas, context: Context) {}
}
