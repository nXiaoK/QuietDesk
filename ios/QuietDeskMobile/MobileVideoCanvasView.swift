import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import QuietDeskCore
#if os(iOS)
import IOSurface
import SwiftUI
import UIKit
#endif

/// Coalesces decoded `CVPixelBuffer` frames so UI stalls never delay media decode acknowledgements
/// and the display layer always renders the freshest picture.
public final class LatestMobileFrameMailbox: @unchecked Sendable {
    private let lock = NSLock()
    private var formatCache: (width: Int, height: Int, pixelFormat: OSType, format: CMVideoFormatDescription)?
    private var latestSample: CMSampleBuffer?
    private var latestDimensions: (width: Int, height: Int) = (0, 0)
    private var generation: UInt64 = 0
    private var sampleStream: MediaStreamID?
    private var latestFrameID: UInt64?
    private var connectionToken: UInt64 = 0
    private var pictureBytes: UInt64 = 0

    // Count complete encoded payloads at delivery, independent of presentation and decoder retries.
    // Reconnects retire a connection token without resetting the current viewer's total.
    var receivedPictureBytes: UInt64 { lock.withLock { pictureBytes } }
    func beginUsage() { lock.withLock { pictureBytes = 0 } }
    func received(_ packet: VideoPacket, connection: UInt64) {
        let count = UInt64(packet.vps.count + packet.sps.count + packet.pps.count + packet.avcc.count)
        lock.withLock {
            guard connection == connectionToken else { return }
            pictureBytes += min(count, UInt64.max - pictureBytes)
        }
    }

    var activeConnectionToken: UInt64 { lock.withLock { connectionToken } }

    func matches(connection: UInt64, stream: MediaStreamID) -> Bool {
        lock.withLock { connectionToken == connection && sampleStream == stream }
    }

    func retireConnection() {
        lock.withLock {
            connectionToken &+= 1
            latestSample = nil
            formatCache = nil
            sampleStream = nil
            latestFrameID = nil
        }
    }

    public init() {}

    enum OfferResult {
        case enqueued, superseded, rejected
        var decodedSuccessfully: Bool { self != .rejected }
    }

    @discardableResult
    public func offer(_ pixelBuffer: CVPixelBuffer, stream: MediaStreamID? = nil,
                      connectionToken: UInt64? = nil, frameID: UInt64? = nil) -> Bool {
        offerDecoded(pixelBuffer, stream: stream, connectionToken: connectionToken, frameID: frameID) == .enqueued
    }

    func offerDecoded(_ pixelBuffer: CVPixelBuffer, stream: MediaStreamID?,
                      connectionToken: UInt64?, frameID: UInt64?) -> OfferResult {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)

        return lock.withLock {
            if let connectionToken, connectionToken != self.connectionToken { return .rejected }
            if let stream, let previous = sampleStream {
                guard stream.sessionID == previous.sessionID else { return .rejected }
                if stream == previous {
                    // A later prediction has already produced pixels. This older
                    // decode remains a successful reference for the stream.
                    if let frameID, let latestFrameID, frameID <= latestFrameID { return .superseded }
                } else {
                    guard stream.transportEpoch > previous.transportEpoch
                        || (stream.transportEpoch == previous.transportEpoch && stream.codecEpoch > previous.codecEpoch)
                    else { return .rejected }
                }
            }
            let description: CMVideoFormatDescription
            if let cached = formatCache,
               cached.width == width, cached.height == height, cached.pixelFormat == pixelFormat,
               CMVideoFormatDescriptionMatchesImageBuffer(cached.format, imageBuffer: pixelBuffer) {
                description = cached.format
            } else {
                var created: CMVideoFormatDescription?
                guard CMVideoFormatDescriptionCreateForImageBuffer(
                    allocator: kCFAllocatorDefault,
                    imageBuffer: pixelBuffer,
                    formatDescriptionOut: &created
                ) == noErr, let created else {
                    return .rejected
                }
                formatCache = (width, height, pixelFormat, created)
                description = created
            }

            var timing = CMSampleTimingInfo(
                duration: .invalid,
                presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                decodeTimeStamp: .invalid
            )
            var sample: CMSampleBuffer?
            guard CMSampleBufferCreateForImageBuffer(
                allocator: kCFAllocatorDefault,
                imageBuffer: pixelBuffer,
                dataReady: true,
                makeDataReadyCallback: nil,
                refcon: nil,
                formatDescription: description,
                sampleTiming: &timing,
                sampleBufferOut: &sample
            ) == noErr, let sample else {
                return .rejected
            }
            if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
               CFArrayGetCount(attachments) > 0 {
                let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
                CFDictionarySetValue(
                    dict,
                    Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                    Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
                )
            }
            latestSample = sample
            sampleStream = stream
            latestFrameID = frameID
            latestDimensions = (width, height)
            generation &+= 1
            return .enqueued
        }
    }

    public func takeLatest() -> (sample: CMSampleBuffer, width: Int, height: Int, generation: UInt64, stream: MediaStreamID?)? {
        lock.withLock {
            guard let sample = latestSample else { return nil }
            latestSample = nil
            return (sample, latestDimensions.width, latestDimensions.height, generation, sampleStream)
        }
    }

    public func clear() {
        lock.withLock {
            latestSample = nil
            formatCache = nil
        }
    }
}

#if os(iOS)
final class MobileSampleBufferUIView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }

    var sampleLayer: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
    var onDisplayedGeometry: ((Int, Int, MediaStreamID?) -> Void)?
    var onFirstPicture: ((UInt64) -> Void)?
    private var waitingForPicture = false
    private var reportedConnection: UInt64?
    private var submittedGeometry: (width: Int, height: Int, stream: MediaStreamID)?
    private var submittedFrames: [(pixel: CVPixelBuffer, time: TimeInterval)] = []
    private var provedGeometry = false
    private var displayLink: CADisplayLink?
    private weak var mailbox: LatestMobileFrameMailbox?
    private let toneMapper = VideoSDRToneMapper(preserveDesktopWhite: true)
    private var displayUsesHDR = false
    private var displayConnectionToken: UInt64?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        sampleLayer.videoGravity = .resizeAspect
        sampleLayer.backgroundColor = UIColor.black.cgColor
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func attach(mailbox: LatestMobileFrameMailbox) {
        self.mailbox = mailbox
        guard displayLink == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(stepDisplayLink))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    // Leave only the already displayed image on the layer for the dismissal animation.
    // Detaching the view still flushes the layer, and reconnects still clear stale frames.
    func stopPresentationUpdates() {
        displayLink?.invalidate()
        displayLink = nil
        mailbox = nil
        picture.end()
        invalidateDisplayedGeometry()
    }

    func detach() {
        stopPresentationUpdates()
        if #available(iOS 18.0, *) {
            sampleLayer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        } else {
            sampleLayer.flushAndRemoveImage()
        }
    }

    private(set) lazy var picture = MobilePictureInPicture(view: self)

    /// Frames while the scene is in the background, where the display link does not run.
    func showNewestFrame() {
        if window?.windowScene?.activationState != .foregroundActive { stepDisplayLink() }
    }

    @objc private func stepDisplayLink() {
        guard let mailbox else { return }
        let connection = mailbox.activeConnectionToken
        if displayConnectionToken != connection {
            displayConnectionToken = connection
            resetVideoImage()
            setExtendedRange(false)
            displayUsesHDR = false
        }
        if waitingForPicture, let displayConnectionToken, displayConnectionToken == connection {
            let ready: Bool
            if #available(iOS 17.4, *) {
                ready = sampleLayer.isReadyForDisplay
            } else {
                // 17.0–17.3 expose renderer status, but no displayed-pixel query.
                ready = sampleLayer.status == .rendering
            }
            if ready {
                reportedConnection = connection
                waitingForPicture = false
                onFirstPicture?(connection)
            }
        }
        confirmDisplayedGeometry()
        guard let item = mailbox.takeLatest(), let image = CMSampleBufferGetImageBuffer(item.sample) else { return }
        let hdr = VideoColorProfile.isPQDecoded(image)
        setExtendedRange(hdr)
        let useHDR = hdr && (window?.windowScene?.screen.currentEDRHeadroom ?? 1) > 1
        guard let sample = hdr && !useHDR ? toneMapper.sample(for: item.sample) : item.sample else { return }
        if useHDR != displayUsesHDR || (submittedGeometry != nil && submittedGeometry?.stream != item.stream) {
            resetVideoImage()
            displayUsesHDR = useHDR
        }
        if #available(iOS 18.0, *) {
            let renderer = sampleLayer.sampleBufferRenderer
            if renderer.status == .failed {
                invalidateDisplayedGeometry()
                renderer.flush()
            }
            if renderer.isReadyForMoreMediaData {
                renderer.enqueue(sample)
                trackSubmission(sample, width: item.width, height: item.height, stream: item.stream)
            }
        } else {
            if sampleLayer.status == .failed {
                invalidateDisplayedGeometry()
                sampleLayer.flush()
            }
            if sampleLayer.isReadyForMoreMediaData {
                sampleLayer.enqueue(sample)
                trackSubmission(sample, width: item.width, height: item.height, stream: item.stream)
            }
        }
    }

    private func setExtendedRange(_ enabled: Bool) {
        if #available(iOS 26.0, *) { sampleLayer.preferredDynamicRange = enabled ? .high : .standard }
        else { sampleLayer.wantsExtendedDynamicRangeContent = enabled }
    }

    private func resetVideoImage() {
        waitingForPicture = false
        invalidateDisplayedGeometry()
        sampleLayer.flushAndRemoveImage()
    }

    private func trackSubmission(_ sample: CMSampleBuffer, width: Int, height: Int, stream: MediaStreamID?) {
        waitingForPicture = reportedConnection != displayConnectionToken
        guard onDisplayedGeometry != nil else { return }
        guard let stream else {
            invalidateDisplayedGeometry()
            return
        }
        if submittedGeometry?.stream != stream || submittedGeometry?.width != width || submittedGeometry?.height != height {
            invalidateDisplayedGeometry()
            submittedGeometry = (width, height, stream)
        }
        guard let pixel = CMSampleBufferGetImageBuffer(sample) else { return }
        submittedFrames.append((pixel, SessionClock.uptime))
        if submittedFrames.count > 4 { submittedFrames.removeFirst() }
    }

    private func invalidateDisplayedGeometry() {
        if provedGeometry { onDisplayedGeometry?(0, 0, nil) }
        submittedGeometry = nil
        submittedFrames.removeAll()
        provedGeometry = false
    }

    private func confirmDisplayedGeometry() {
        guard !provedGeometry, let geometry = submittedGeometry else { return }
        if #available(iOS 17.4, *) {
            guard confirmedDisplayedFrame() != nil else { return }
        } else {
            // Older iOS exposes renderer status only. On stream changes we flush before the first enqueue.
            guard !submittedFrames.isEmpty, sampleLayer.status == .rendering else { return }
        }
        provedGeometry = true
        onDisplayedGeometry?(geometry.width, geometry.height, geometry.stream)
    }

    func screenshotFrame(for context: MobileScreenshotContext) -> CVPixelBuffer? {
        guard window?.windowScene?.activationState == .foregroundActive,
              displayConnectionToken == context.connection, let geometry = submittedGeometry,
              geometry.stream == context.stream, geometry.width == context.width, geometry.height == context.height
        else { return nil }
        return confirmedDisplayedFrame(maxAge: 3)
    }

    private func confirmedDisplayedFrame(maxAge: TimeInterval = .infinity) -> CVPixelBuffer? {
        guard #available(iOS 17.4, *), !submittedFrames.isEmpty,
              let displayed = sampleLayer.sampleBufferRenderer.displayedPixelBuffer() else { return nil }
        let displayedSurface = surfaceID(displayed)
        let now = SessionClock.uptime
        guard submittedFrames.contains(where: {
            now - $0.time < maxAge && ($0.pixel === displayed || (displayedSurface != nil && surfaceID($0.pixel) == displayedSurface))
        }) else { return nil }
        return displayed
    }

    private func surfaceID(_ pixel: CVPixelBuffer) -> IOSurfaceID? {
        CVPixelBufferGetIOSurface(pixel).map { IOSurfaceGetID($0.takeUnretainedValue()) }
    }

    deinit {
        displayLink?.invalidate()
    }
}

struct MobileVideoCanvasRepresentable: UIViewRepresentable {
    let mailbox: LatestMobileFrameMailbox

    func makeUIView(context: Context) -> MobileSampleBufferUIView {
        let view = MobileSampleBufferUIView()
        view.attach(mailbox: mailbox)
        return view
    }

    func updateUIView(_ uiView: MobileSampleBufferUIView, context: Context) {
        uiView.attach(mailbox: mailbox)
    }

    static func dismantleUIView(_ uiView: MobileSampleBufferUIView, coordinator: ()) {
        uiView.detach()
    }
}
#endif
