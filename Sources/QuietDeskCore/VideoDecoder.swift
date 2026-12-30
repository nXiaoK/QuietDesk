import CoreMedia
import Foundation
import os
import VideoToolbox

public struct VideoHDRDecodeError: LocalizedError {
    let underlying: Error
    public var errorDescription: String? { underlying.localizedDescription }
}

public final class VideoDecoder {
    private let queue = DispatchQueue(label: "quietdesk.decode", qos: .userInteractive)
    private var session: VTDecompressionSession?
    private var format: CMFormatDescription?
    private let samples = VideoSamples()
    private var stopped = false
    private let diagnostics: PerformanceDiagnostics?
    private let maximumWidth: Int32
    private let maximumHeight: Int32
    private let timingLock = NSLock()
    private var timings: [UUID: PerformanceDiagnostics.Token] = [:]
    private var timingStopped = false
    private var hardwareChecked = false
    private var hardware: Bool?

    // Only the latest submission can become a patch reference. A late VT
    // callback fills its own slot and cannot replace a newer picture.
    private final class ScrollReference: @unchecked Sendable {
        let sequence: UInt32
        private let lock = NSLock()
        private var image: CVPixelBuffer?
        init(_ sequence: UInt32) { self.sequence = sequence }
        func store(_ value: CVPixelBuffer) { lock.withLock { image = value } }
        func load() -> CVPixelBuffer? { lock.withLock { image } }
    }
    private let allowsScrollPatches: Bool
    private var scrollReference: ScrollReference?
    private var scrollPool: CVPixelBufferPool?

    public init(diagnostics: PerformanceDiagnostics? = nil, maximumWidth: Int32 = 8192, maximumHeight: Int32 = 8192,
                allowsScrollPatches: Bool = false) {
        self.diagnostics = diagnostics
        self.maximumWidth = maximumWidth
        self.maximumHeight = maximumHeight
        self.allowsScrollPatches = allowsScrollPatches
    }

    /// A viewer asks for HEVC only when it decodes it in hardware; software decoding would cost the frame rate HEVC buys.
    public static var hardwareHEVCAvailable: Bool { VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) }

    public static let hardwareAV1Available: Bool = {
        guard VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1) else { return false }
        guard let sample = try? VideoSamples().sample(for: AV1Video.probePacket),
              let format = CMSampleBufferGetFormatDescription(sample) else { return false }
        return decodesProbe(sample, format: format) { image in
            CVPixelBufferGetWidth(image) == 128 && CVPixelBufferGetHeight(image) == 128
        }
    }()

    static func decodesProbe(_ sample: CMSampleBuffer, format: CMFormatDescription, outputAttributes: CFDictionary? = nil,
                             matches: @escaping @Sendable (CVPixelBuffer) -> Bool) -> Bool {
        var decoder: VTDecompressionSession?
        let created = VTDecompressionSessionCreate(allocator: nil, formatDescription: format,
            decoderSpecification: hardwareDecoderSpecification, imageBufferAttributes: outputAttributes,
            outputCallback: nil, decompressionSessionOut: &decoder)
        guard created == noErr, let decoder else { return false }
        defer { VTDecompressionSessionInvalidate(decoder) }
        let received = OSAllocatedUnfairLock(initialState: false)
        let status = VTDecompressionSessionDecodeFrame(decoder, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { status, _, image, _, _ in
            if status == noErr, let image, matches(image) {
                received.withLock { $0 = true }
            }
        }
        return status == noErr && VTDecompressionSessionWaitForAsynchronousFrames(decoder) == noErr && received.withLock { $0 }
    }

    static var hardwareDecoderSpecification: CFDictionary {
        [kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: kCFBooleanTrue,
         kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: kCFBooleanTrue] as CFDictionary
    }

    /// Whether this Mac decodes HEVC Main 4:4:4 in hardware.
    public static let hardwareHEVC444Available: Bool = {
        #if arch(arm64)
        let vps: [UInt8] = [64, 1, 12, 1, 255, 255, 4, 8, 0, 0, 3, 0, 190, 8, 0, 0, 3, 0, 0, 123, 23, 2, 64]
        let sps: [UInt8] = [66, 1, 1, 4, 8, 0, 0, 3, 0, 190, 8, 0, 0, 3, 0, 0, 123, 144, 0, 120, 16, 2, 32,
                            248, 156, 64, 189, 200, 178, 41, 127, 229, 207, 226, 127, 83, 80, 192, 208, 16, 8]
        let pps: [UInt8] = [68, 1, 192, 114, 240, 83, 36]
        let joined = vps + sps + pps
        let sizes = [vps.count, sps.count, pps.count]
        var format: CMFormatDescription?
        let status = joined.withUnsafeBufferPointer { bytes -> OSStatus in
            var offset = 0
            let pointers = sizes.map { size -> UnsafePointer<UInt8> in
                defer { offset += size }
                return bytes.baseAddress! + offset
            }
            return pointers.withUnsafeBufferPointer { pointerBuffer in
                sizes.withUnsafeBufferPointer { sizeBuffer in
                    CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                        allocator: nil, parameterSetCount: 3, parameterSetPointers: pointerBuffer.baseAddress!,
                        parameterSetSizes: sizeBuffer.baseAddress!, nalUnitHeaderLength: 4, extensions: nil,
                        formatDescriptionOut: &format
                    )
                }
            }
        }
        guard status == noErr, let format else { return false }
        var session: VTDecompressionSession?
        let created = VTDecompressionSessionCreate(
            allocator: nil, formatDescription: format,
            decoderSpecification: [
                kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: kCFBooleanTrue,
                kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: kCFBooleanTrue
            ] as CFDictionary,
            imageBufferAttributes: nil, outputCallback: nil, decompressionSessionOut: &session
        )
        if let session { VTDecompressionSessionInvalidate(session) }
        return created == noErr && session != nil
        #else
        return false
        #endif
    }()

    public func decode(_ packet: VideoPacket, completion: @escaping (Result<CVPixelBuffer, Error>) -> Void) {
        #if QUIETDESK_LAN_CHECK
        let completion = { [diagnostics, codec = packet.codec] (result: Result<CVPixelBuffer, Error>) in
            if case .success(let image) = result {
                diagnostics?.checkDecoded?(CVPixelBufferGetWidth(image), CVPixelBufferGetHeight(image), codec)
            }
            completion(result)
        }
        #endif
        let timingID: UUID? = diagnostics?.start().flatMap { token in
            timingLock.withLock {
                guard !timingStopped, timings.count < 3 else { return nil }
                let id = UUID()
                timings[id] = token
                return id
            }
        }
        queue.async { [self] in
            guard !stopped else { return }
            let preparationStarted = diagnostics?.start()
            var prepared = false
            if let timingID {
                diagnostics?.record(.decodeQueue, since: timingLock.withLock { timings[timingID] },
                                    kind: .video, identifier: UInt64(packet.sequence))
            }
            var main10PQ = false
            do {
                if let patch = packet.scrollPatch {
                    let reference = scrollReference
                    scrollReference = nil
                    guard allowsScrollPatches, let session, let reference, reference.sequence &+ 1 == packet.sequence else {
                        throw DeskError.invalid("滚动画面缺少连续参考帧")
                    }
                    if reference.load() == nil { VTDecompressionSessionWaitForAsynchronousFrames(session) }
                    guard let old = reference.load() else { throw DeskError.invalid("滚动画面参考帧尚未解码") }
                    let image = try patch.apply(to: old, pool: &scrollPool)
                    scrollReference = ScrollReference(packet.sequence)
                    scrollReference?.store(image)
                    if let timingID {
                        diagnostics?.record(.decode, since: timingLock.withLock { timings.removeValue(forKey: timingID) },
                                            kind: .video, identifier: UInt64(packet.sequence))
                    }
                    completion(.success(image))
                    return
                }
                scrollReference = nil
                let sample = try samples.sample(for: packet)
                guard let description = CMSampleBufferGetFormatDescription(sample) else { throw DeskError.invalid("缺少视频格式") }
                let isHDR = packet.codec == .hevc && VideoColorProfile.hasPQTransfer(description)
                main10PQ = isHDR
                if format == nil || !CMFormatDescriptionEqual(format!, otherFormatDescription: description) {
                    let size = CMVideoFormatDescriptionGetDimensions(description)
                    guard size.width > 0, size.width <= maximumWidth, size.height > 0, size.height <= maximumHeight else {
                        throw DeskError.invalid("视频超过会话允许的分辨率")
                    }
                    if let session { VTDecompressionSessionWaitForAsynchronousFrames(session); VTDecompressionSessionInvalidate(session) }
                    session = nil
                    format = nil
                    scrollPool = nil
                    if main10PQ {
                        guard Self.hardwareMain10PQAvailable, VideoColorProfile.matchesFormat(description) else {
                            throw DeskError.invalid("不支持此 HDR 视频格式")
                        }
                    }
                    let specification = packet.codec == .av1 || main10PQ ? Self.hardwareDecoderSpecification
                        : [kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: kCFBooleanTrue] as CFDictionary
                    let result = VTDecompressionSessionCreate(allocator: nil, formatDescription: description,
                        decoderSpecification: specification,
                        imageBufferAttributes: main10PQ ? Self.main10OutputAttributes
                            : [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary,
                        outputCallback: nil, decompressionSessionOut: &session)
                    guard result == noErr, let created = session else { throw DeskError.system("创建视频解码器失败", result) }
                    _ = VTSessionSetProperty(created, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
                    format = description
                    hardwareChecked = false
                    hardware = nil
                }
                guard let session else { throw DeskError.invalid("视频解码器不可用") }
                if diagnostics?.isEnabled == true {
                    if !hardwareChecked {
                        var value: Unmanaged<CFTypeRef>?
                        let status = VTSessionCopyProperty(session,
                            key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,
                            allocator: nil, valueOut: &value)
                        if status == noErr { hardware = (value?.takeRetainedValue() as? NSNumber)?.boolValue }
                        hardwareChecked = true
                    }
                    if let hardware { diagnostics?.recordValue(.decoderHardware, hardware ? 1 : 0) }
                }
                diagnostics?.record(.decodePrepare, since: preparationStarted, kind: .video, identifier: UInt64(packet.sequence))
                prepared = true
                if let timingID {
                    let token = diagnostics?.start()
                    timingLock.withLock {
                        if timings[timingID] != nil { timings[timingID] = token }
                    }
                }
                let reference = allowsScrollPatches && packet.codec == .hevc && !isHDR ? ScrollReference(packet.sequence) : nil
                scrollReference = reference
                let result = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample,
                    flags: [._EnableAsynchronousDecompression], infoFlagsOut: nil) { [weak self] status, _, image, _, _ in
                        if let self, let timingID {
                            self.diagnostics?.record(.decode, since: self.timingLock.withLock { self.timings.removeValue(forKey: timingID) },
                                                     kind: .video, identifier: UInt64(packet.sequence))
                        }
                        if status == noErr, let image {
                            if isHDR && !VideoColorProfile.isPQDecoded(image) {
                                completion(.failure(VideoHDRDecodeError(underlying: DeskError.invalid("HDR 解码未保留位深和色彩标签"))))
                            } else {
                                reference?.store(image)
                                completion(.success(image))
                            }
                        }
                        else {
                            let error = DeskError.system("视频解码失败", status)
                            completion(.failure(isHDR ? VideoHDRDecodeError(underlying: error) : error))
                        }
                    }
                guard result == noErr else { throw DeskError.system("提交视频解码失败", result) }
            } catch {
                if !prepared {
                    diagnostics?.record(.decodePrepare, since: preparationStarted, kind: .video, identifier: UInt64(packet.sequence))
                }
                if let timingID { _ = timingLock.withLock { timings.removeValue(forKey: timingID) } }
                completion(.failure(main10PQ ? VideoHDRDecodeError(underlying: error) : error))
            }
        }
    }

    var realTimeMode: Bool? {
        queue.sync {
            guard let session else { return nil }
            var value: Unmanaged<CFTypeRef>?
            guard VTSessionCopyProperty(session, key: kVTDecompressionPropertyKey_RealTime,
                                        allocator: nil, valueOut: &value) == noErr else { return nil }
            return (value?.takeRetainedValue() as? NSNumber)?.boolValue
        }
    }

    public func stop() {
        timingLock.withLock { timingStopped = true; timings.removeAll() }
        queue.async { [self] in
            stopped = true
            scrollReference = nil
            scrollPool = nil
            if let session { VTDecompressionSessionWaitForAsynchronousFrames(session); VTDecompressionSessionInvalidate(session) }
            session = nil
        }
    }
    deinit { if let session { VTDecompressionSessionInvalidate(session) } }
}

// A busy or hidden window retains one decoded frame, never a queue of pixel buffers.
public final class LatestFrameMailbox {
    private let lock = NSLock()
    private var frame: CVPixelBuffer?
    private var sampleBuffer: CMSampleBuffer?
    private var scheduled = false
    private var latestSequence: UInt32?
    private var frameSequence: UInt32?
    private var frameCodec: VideoCodec?
    private let diagnostics: PerformanceDiagnostics?
    private var decodedAt: PerformanceDiagnostics.Token?
    private var timingStopped = false
    public init(diagnostics: PerformanceDiagnostics? = nil) { self.diagnostics = diagnostics }
    public var hasPendingFrame: Bool { lock.withLock { scheduled } }
    public func offer(_ frame: CVPixelBuffer, sequence: UInt32? = nil) -> Bool {
        offer(frame, sampleBuffer: nil, sequence: sequence)
    }
    public func offer(_ frame: CVPixelBuffer, sampleBuffer: CMSampleBuffer?, sequence: UInt32? = nil, codec: VideoCodec? = nil) -> Bool {
        lock.withLock {
            if let sequence {
                if let latestSequence {
                    // Keep the watermark after take; late decode callbacks must not regress the display.
                    let distance = sequence &- latestSequence
                    guard distance > 0, distance < 0x8000_0000 else { return false }
                }
                latestSequence = sequence
            }
            if scheduled, !timingStopped { diagnostics?.recordValue(.displayReplaced, 1) }
            self.frame = frame
            self.sampleBuffer = sampleBuffer
            frameSequence = sequence
            frameCodec = codec
            decodedAt = timingStopped ? nil : diagnostics?.start()
            if scheduled { return false }
            scheduled = true
            return true
        }
    }
    public func take() -> CVPixelBuffer? {
        takeWithTiming()?.frame
    }
    public func takeWithTiming() -> (frame: CVPixelBuffer, decodedAt: PerformanceDiagnostics.Token?, sequence: UInt32?)? {
        guard let taken = takeSampleWithTiming() else { return nil }
        return (taken.frame, taken.decodedAt, taken.sequence)
    }
    public func takeSampleWithTiming() -> (frame: CVPixelBuffer, sampleBuffer: CMSampleBuffer?, decodedAt: PerformanceDiagnostics.Token?, sequence: UInt32?, codec: VideoCodec?)? {
        lock.withLock {
            defer { scheduled = false; decodedAt = nil }
            guard let frame else { return nil }
            return (frame, sampleBuffer, decodedAt, frameSequence, frameCodec)
        }
    }
    public func stopDiagnostics() {
        lock.withLock { timingStopped = true; decodedAt = nil }
    }
}
