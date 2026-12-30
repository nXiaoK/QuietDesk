import Foundation
import VideoToolbox
import CoreMedia
import CoreVideo

/// VT assigns bits based in part on elapsed presentation time. An outage must not
/// become a large reservoir of bits for the first picture that has to cross it.
/// This clock only feeds the compressor. Motion detection still uses capture time.
struct ScreenCompressionClock {
    private var previous: CMTime?
    private var skipped = CMTime.zero

    mutating func next(_ time: CMTime, limitGapAt fps: Int?) -> CMTime {
        guard time.isNumeric else { return time }
        defer { previous = time }
        if let previous, let fps, fps > 0 {
            let gap = CMTimeSubtract(time, previous)
            let step = CMTime(value: 1, timescale: CMTimeScale(fps))
            // Leave ordinary capture jitter alone. Only discard credit for missed frames.
            if gap > CMTimeMultiplyByRatio(step, multiplier: 3, divisor: 2) {
                skipped = CMTimeAdd(skipped, CMTimeSubtract(gap, step))
            }
        }
        return skipped == .zero ? time : CMTimeSubtract(time, skipped)
    }
}

public final class VideoEncoder {
    private typealias SetProperty = (CFString, CFTypeRef) throws -> Void
    public static let hevcMain444AutoLevel: CFString = "HEVC_Main444_AutoLevel" as CFString
    private var session: VTCompressionSession?
    private let writeProperty: (VTCompressionSession, CFString, CFTypeRef?) -> OSStatus
    public let codec: VideoCodec
    public let chromaSubsampling: VideoChromaSubsampling
    public let colorSpace: VideoColorSpace
    public let main10PQ: Bool
    private var configuredSettings: StreamSettings
    private let screenRateLimits: Bool
    private let lowLatencyScreenHEVC: Bool
    public private(set) var requiresScreenFrameDrain = false
    private var measuresQuality = false
    // Carry eligibility with each asynchronous submission above the 32-bit sequence.
    private static let qualityFlag = UInt(1) << 32
    private var motionQPToRestore: NSNumber?
    private var supportsMotionQP = true
    private var motionFrameRateHint: Int?
    private var supportsMotionFrameRateHint = true
    private var shortWindowAccepted = false
    private var lastDataRateLimits: CFTypeRef?
    private var refinementBoostActive = false
    private var qualityToRestore: NSNumber?
    private var compressionClock = ScreenCompressionClock()
    private var recoveryRateActive = false
    private var fullChromaOnset: Double?
    private var fullChromaBurstUntil: Double?
    private var minimumQPToRestore: (value: NSNumber, clearFloor: Bool)?
    private var tightMotionStart: Double?
    private var videoSendBacklogLimited = false
    private var scrollControl = ScreenScrollRateControl()
    private var scrollPatches = ScreenScrollPatchEncoder()
    public var needsScrollReference: Bool { scrollPatches.needsReference }
    private var supportsScrollRateChanges = true
    // Only VideoToolbox and the capture queue touch this table. The opaque
    // tokens never travel on the wire or come from an acknowledgement.
    private let referenceLock = NSLock()
    private var pendingReferences: [(sequence: UInt32, token: NSNumber)] = []
    private var acknowledgedReference: NSNumber?
    private var referenceEnabled = false
    public var canRefreshReference: Bool { referenceLock.withLock { acknowledgedReference != nil } }

    @discardableResult
    public func enableLongTermReferences() -> Bool {
        guard let session, !main10PQ else { return false }
        if !referenceEnabled {
            referenceEnabled = writeProperty(session, kVTCompressionPropertyKey_EnableLTR, kCFBooleanTrue) == noErr
        }
        return referenceEnabled
    }

    // Called only for a positive, authenticated decode receipt. Expiration,
    // local cancellation and reassembly receipts merely release frame credit.
    public func confirmDecodedReference(_ sequence: UInt32) {
        referenceLock.withLock {
            guard let index = pendingReferences.firstIndex(where: { $0.sequence == sequence }) else { return }
            acknowledgedReference = pendingReferences[index].token
            pendingReferences.removeFirst(index + 1)
        }
    }

    private func rememberReference(_ sample: CMSampleBuffer, sequence: UInt32, keyFrame: Bool) {
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let token = attachments?.first?[kVTSampleAttachmentKey_RequireLTRAcknowledgementToken] as? NSNumber
        guard token != nil || keyFrame else { return }
        referenceLock.withLock {
            if keyFrame { pendingReferences.removeAll(); acknowledgedReference = nil }
            if let token {
                if pendingReferences.count >= 32 { pendingReferences.removeFirst() }
                pendingReferences.append((sequence, token))
            }
        }
    }
    /// A transient limit in Mbps. The negotiated settings remain authoritative.
    public private(set) var scrollBitrateLimit: Int?
    public var onOutput: ((Result<VideoPacket, Error>) -> Void)?
    public var onDropped: ((UInt32) -> Void)?

    /// Whether this Mac can switch a share to HEVC. Apple silicon's media engine encodes it about 1.5 to 1.8 times
    /// as fast as H.264 at the same size; an Intel Mac keeps H.264, and a software HEVC encoder would be far slower.
    public static let hardwareHEVCAvailable: Bool = {
        #if arch(arm64)
        var specification: [CFString: Any] = [:]
        if #available(macOS 14.0, iOS 17.4, *) {
            specification[kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder] = true
        }
        var created: VTCompressionSession?
        let status = VTCompressionSessionCreate(allocator: nil, width: 1280, height: 720, codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: specification.isEmpty ? nil : specification as CFDictionary,
            imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
            compressionSessionOut: &created)
        guard status == noErr, let created else { return false }
        defer { VTCompressionSessionInvalidate(created) }
        return VTCompressionSessionPrepareToEncodeFrames(created) == noErr
        #else
        return false
        #endif
    }()

    /// Whether Apple silicon's hardware media engine supports HEVC Main 4:4:4 true-color encoding.
    public static let hardwareHEVC444Available: Bool = {
        #if arch(arm64)
        var specification: [CFString: Any] = [:]
        if #available(macOS 14.0, iOS 17.4, *) {
            specification[kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder] = true
            specification[kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder] = true
        }
        var created: VTCompressionSession?
        let status = VTCompressionSessionCreate(allocator: nil, width: 1280, height: 720, codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: specification.isEmpty ? nil : specification as CFDictionary,
            imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
            compressionSessionOut: &created)
        guard status == noErr, let created else { return false }
        defer { VTCompressionSessionInvalidate(created) }
        guard VTSessionSetProperty(created, key: kVTCompressionPropertyKey_ProfileLevel, value: hevcMain444AutoLevel) == noErr else {
            return false
        }
        return VTCompressionSessionPrepareToEncodeFrames(created) == noErr
        #else
        return false
        #endif
    }()

    #if os(macOS)
    /// Media Foundation can buffer four frames even with reordering disabled if the H.264
    /// stream omits the zero-reorder constraint. VideoToolbox's low-latency mode signals it.
    public static func screenH264(width: Int, height: Int, settings: StreamSettings, colorSpace: VideoColorSpace) throws -> VideoEncoder {
        try screen(width: width, height: height, settings: settings, codec: .h264, colorSpace: colorSpace)
    }

    public static func screen(width: Int, height: Int, settings: StreamSettings, codec: VideoCodec,
                              chromaSubsampling: VideoChromaSubsampling = .yuv420, colorSpace: VideoColorSpace = .sRGB,
                              main10PQ: Bool = false) throws -> VideoEncoder {
        func make(lowLatency: Bool) throws -> VideoEncoder {
            try VideoEncoder(width: width, height: height, settings: settings, codec: codec,
                             chromaSubsampling: chromaSubsampling, colorSpace: colorSpace, main10PQ: main10PQ,
                             lowLatencyRateControl: lowLatency, screenRateLimits: true, writeProperty: VTSessionSetProperty)
        }
        // Low-latency HEVC can accept a Main 4:4:4 profile yet emit 8-bit
        // 4:2:0. Preserve the negotiated chroma and bit depth for full-color
        // and HDR screens, retaining both rate windows on the profile encoder.
        if chromaSubsampling == .yuv444 || main10PQ { return try make(lowLatency: false) }
        // Retry the same codec and profile before capture considers a format change.
        do { return try make(lowLatency: true) }
        catch { return try make(lowLatency: false) }
    }
    #endif

    public convenience init(width: Int, height: Int, settings: StreamSettings, codec: VideoCodec = .h264,
                            chromaSubsampling: VideoChromaSubsampling = .yuv420,
                            colorSpace: VideoColorSpace = .sRGB, h264Baseline: Bool = false,
                            main10PQ: Bool = false) throws {
        try self.init(width: width, height: height, settings: settings, codec: codec,
                      chromaSubsampling: chromaSubsampling, colorSpace: colorSpace, h264Baseline: h264Baseline,
                      main10PQ: main10PQ, writeProperty: VTSessionSetProperty)
    }

    init(width: Int, height: Int, settings: StreamSettings, codec: VideoCodec = .h264,
         chromaSubsampling: VideoChromaSubsampling = .yuv420, colorSpace: VideoColorSpace = .sRGB,
         h264Baseline: Bool = false, main10PQ: Bool = false, lowLatencyRateControl: Bool = false, screenRateLimits: Bool = false,
         allowHardwareAcceleration: Bool = true,
         writeProperty: @escaping (VTCompressionSession, CFString, CFTypeRef?) -> OSStatus) throws {
        guard codec != .av1 else { throw DeskError.invalid("AV1 编码器不可用") }
        if settings.relayVideoKbpsV1 != nil { try settings.validateControlValues() }
        guard chromaSubsampling == .yuv420 || codec == .hevc else {
            throw DeskError.invalid("4:4:4 真彩模式需要 HEVC 编码")
        }
        guard !main10PQ || (codec == .hevc && chromaSubsampling == .yuv420) else {
            throw DeskError.invalid("HDR 需要 HEVC Main10 4:2:0")
        }
        self.screenRateLimits = screenRateLimits
        lowLatencyScreenHEVC = screenRateLimits && lowLatencyRateControl && codec == .hevc
            && chromaSubsampling == .yuv420 && !main10PQ
        self.main10PQ = main10PQ
        self.codec = codec
        self.chromaSubsampling = chromaSubsampling
        self.colorSpace = colorSpace
        self.configuredSettings = settings
        self.writeProperty = writeProperty
        var specification: [CFString: Any] = [:]
        if #available(macOS 14.0, iOS 17.4, *) {
            specification[kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder] = allowHardwareAcceleration
            if codec == .hevc || lowLatencyRateControl {
                specification[kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder] = true
            }
            #if os(macOS)
            if lowLatencyRateControl { specification[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true }
            #endif
        }
        var created: VTCompressionSession?
        let status = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
            codecType: codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
            encoderSpecification: specification.isEmpty ? nil : specification as CFDictionary,
            imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: { context, frameContext, status, info, sample in
                guard let context else { return }
                let encoder = Unmanaged<VideoEncoder>.fromOpaque(context).takeUnretainedValue()
                let submission = UInt(bitPattern: frameContext)
                let sequence = UInt32(truncatingIfNeeded: submission)
                switch VideoEncoder.output(status: status, info: info, sample: sample, sequence: sequence, codec: encoder.codec,
                                           main10PQ: encoder.main10PQ, reportQuality: submission & VideoEncoder.qualityFlag != 0) {
                case .success(let packet?):
                    if let sample { encoder.rememberReference(sample, sequence: sequence, keyFrame: packet.hasParameterSets) }
                    encoder.onOutput?(.success(packet))
                case .success(nil): encoder.onDropped?(sequence)
                case .failure(let error): encoder.onOutput?(.failure(error))
                }
            }, refcon: Unmanaged.passUnretained(self).toOpaque(), compressionSessionOut: &created)
        guard status == noErr, let created else {
            throw DeskError.system(codec == .hevc ? "无法创建 HEVC 编码器" : "无法创建 H.264 编码器", status)
        }
        session = created
        let set: SetProperty = { try self.set($0, $1, on: created) }
        do {
            try set(kVTCompressionPropertyKey_RealTime,
                    Self.usesRealTimeMode(framesPerSecond: settings.framesPerSecond) ? kCFBooleanTrue : kCFBooleanFalse)
            try set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
            let profile: CFString = codec == .h264
                ? (h264Baseline ? kVTProfileLevel_H264_ConstrainedBaseline_AutoLevel : kVTProfileLevel_H264_High_AutoLevel)
                : (main10PQ ? kVTProfileLevel_HEVC_Main10_AutoLevel
                    : (chromaSubsampling == .yuv444 ? Self.hevcMain444AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel))
            try set(kVTCompressionPropertyKey_ProfileLevel, profile)
            if main10PQ {
                for (key, _, _, value) in VideoColorProfile.formatTags { try set(key, value) }
            } else {
                Self.applyColorSpaceTags(colorSpace) { key, value in
                    _ = self.writeProperty(created, key, value)
                }
            }
            try set(kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: settings.framesPerSecond))
            // Probe the second window only at creation. A failed live update must
            // still roll back both properties rather than silently change modes.
            if screenRateLimits {
                try set(kVTCompressionPropertyKey_AverageBitRate, NSNumber(value: settings.videoKbps * 1000))
                shortWindowAccepted = settings.relayVideoKbpsV1 == nil
                do { try set(kVTCompressionPropertyKey_DataRateLimits, limits(for: settings.megabits)) }
                catch {
                    shortWindowAccepted = false
                    try set(kVTCompressionPropertyKey_DataRateLimits, limits(for: settings.megabits))
                }
            } else {
                try setBitrate(settings.megabits, using: set)
            }
            try Self.setKeyFrameInterval(framesPerSecond: settings.framesPerSecond, using: set)
            if #available(macOS 14.4, iOS 17.4, *), screenRateLimits, codec == .hevc, !main10PQ,
               !lowLatencyScreenHEVC, settings.framesPerSecond >= 30, width * height >= 1920 * 1080 {
                measuresQuality = writeProperty(created, kVTCompressionPropertyKey_CalculateMeanSquaredError, kCFBooleanTrue) == noErr
            }
            let prepared = VTCompressionSessionPrepareToEncodeFrames(created)
            guard prepared == noErr else { throw DeskError.system("无法准备视频编码器", prepared) }
            // The fallback H.264 compressor can buffer several submissions even with
            // reordering disabled. Screen capture serializes IDRs and can have only
            // one frame in flight. A software compressor may omit the hardware flag.
            requiresScreenFrameDrain = screenRateLimits && codec == .h264 && !lowLatencyRateControl
                && hardwareAccelerationStatus != true
        } catch {
            VTCompressionSessionInvalidate(created)
            session = nil
            throw error
        }
    }

    // Real-time mode lets VideoToolbox slow the encoder toward the expected rate to save energy. At 60 fps and above
    // that throttle holds a native share well below the hardware's speed, and after a still screen the sparse capture
    // timestamps can leave it slow while motion continues. Lower rates keep the energy saving.
    static func usesRealTimeMode(framesPerSecond: Int) -> Bool { framesPerSecond < 60 }

    var realTimeMode: Bool? {
        guard let session else { return nil }
        var value: Unmanaged<CFTypeRef>?
        guard VTSessionCopyProperty(session, key: kVTCompressionPropertyKey_RealTime, allocator: nil, valueOut: &value) == noErr else { return nil }
        return (value?.takeRetainedValue() as? NSNumber)?.boolValue
    }

    static func output(status: OSStatus, info: VTEncodeInfoFlags, sample: CMSampleBuffer?,
                       sequence: UInt32, codec: VideoCodec = .h264, main10PQ: Bool = false,
                       reportQuality: Bool = false) -> Result<VideoPacket?, Error> {
        guard status == noErr else { return .failure(DeskError.system("视频编码失败", status)) }
        // Real-time rate control may intentionally produce no compressed sample.
        guard !info.contains(.frameDropped), let sample else { return .success(nil) }
        do { return .success(try packet(from: sample, sequence: sequence, codec: codec, main10PQ: main10PQ, reportQuality: reportQuality)) }
        catch { return .failure(error) }
    }

    private func set(_ key: CFString, _ value: CFTypeRef?, on session: VTCompressionSession) throws {
        let result = writeProperty(session, key, value)
        guard result == noErr else { throw DeskError.system("设置视频参数失败：\(key)", result) }
        if key == kVTCompressionPropertyKey_DataRateLimits { lastDataRateLimits = value }
    }

    private func updateProperties(_ change: (SetProperty) throws -> Void) throws {
        guard let session else { throw DeskError.invalid("编码器已停止") }
        var previous: [(key: CFString, value: CFTypeRef?)] = []
        do {
            try change { key, value in
                var saved: Unmanaged<CFTypeRef>?
                let status = VTSessionCopyProperty(session, key: key, allocator: nil, valueOut: &saved)
                let oldValue: CFTypeRef?
                if status == kVTPropertyNotSupportedErr, key == kVTCompressionPropertyKey_DataRateLimits,
                   let limits = self.lastDataRateLimits {
                    // The low-latency H.264 encoder accepts DataRateLimits but cannot read them back.
                    oldValue = limits
                } else {
                    guard status == noErr else { throw DeskError.system("读取视频参数失败：\(key)", status) }
                    oldValue = saved?.takeRetainedValue()
                }
                try self.set(key, value, on: session)
                previous.append((key, oldValue))
            }
        } catch {
            do {
                for property in previous.reversed() { try set(property.key, property.value, on: session) }
            } catch let rollbackError {
                stop()
                onOutput?(.failure(rollbackError))
                throw rollbackError
            }
            throw error
        }
    }

    public func updateBitrate(megabits: Int, relayVideoKbpsV1: Int? = nil) throws {
        var next = configuredSettings
        next.megabits = megabits
        next.relayVideoKbpsV1 = relayVideoKbpsV1
        if relayVideoKbpsV1 != nil { try next.validateControlValues() }
        try updateProperties { try self.setBitrate(effectiveBitrate(megabits), settings: next, using: $0) }
        configuredSettings = next
        resetScrollRate()
    }

    public func setVideoSendBacklogLimited(_ limited: Bool) throws {
        guard limited != videoSendBacklogLimited else { return }
        let target = configuredSettings.megabits
        let megabits = limited ? backlogBitrate(target) : target
        try updateProperties { try self.setBitrate(megabits, using: $0) }
        videoSendBacklogLimited = limited
        resetScrollRate(keepBurstDeadline: true)
    }

    private func effectiveBitrate(_ megabits: Int) -> Int {
        videoSendBacklogLimited ? backlogBitrate(megabits) : megabits
    }

    private func backlogBitrate(_ megabits: Int) -> Int {
        // An abrupt 5 -> 2 Mbps cut can exhaust the hardware rate window
        // for the next several pictures. Still reduce every target above 1.
        if lowLatencyScreenHEVC && (3...5).contains(megabits) { return min(3, megabits - 1) }
        return max(1, megabits / 2)
    }

    // Under a tight rate window VT can drop a long run of pictures rather
    // than use a coarser QP. Keep rate control and LTR enabled. Only relax
    // the automatic limit, never an explicit ceiling, and restore it before
    // the next still pass, forced picture, recording or higher-rate frame.
    private func updateLowRateMotion(_ session: VTCompressionSession, moving: Bool) throws {
        let key = kVTCompressionPropertyKey_MaxAllowedFrameQP
        guard moving, lowLatencyScreenHEVC, configuredSettings.megabits <= 6 else {
            if motionFrameRateHint != nil {
                try set(kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: configuredSettings.framesPerSecond), on: session)
                motionFrameRateHint = nil
            }
            if let previous = motionQPToRestore {
                try set(key, previous, on: session)
                motionQPToRestore = nil
            }
            return
        }
        // In a tight rate window VT may drop several frames, then spend their
        // combined budget on one large delta. Use a conservative planning rate
        // for continuous motion. Neither the capture cadence, timestamps nor
        // the negotiated average/peak rate change. The first frame out of a
        // still pass must restore the normal properties first.
        // With a 2 Mbps target, even short scroll bursts can exhaust VT's
        // rate window at the 3 Mbps hint. Keep this tier tied to the target,
        // not the transient sender brake, to avoid changing it on every drain.
        let hint: Int
        switch configuredSettings.megabits {
        case 2: hint = 8
        case ...3: hint = 10
        default: hint = 15
        }
        if !refinementBoostActive, motionFrameRateHint != hint, supportsMotionFrameRateHint {
            if writeProperty(session, kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: hint)) == noErr {
                motionFrameRateHint = hint
            } else {
                // A rejected second hint leaves the first one installed. Keep
                // its restore obligation until leaving low-rate motion.
                supportsMotionFrameRateHint = false
            }
        }
        guard motionQPToRestore == nil, supportsMotionQP else { return }
        var stored: Unmanaged<CFTypeRef>?
        guard VTSessionCopyProperty(session, key: key, allocator: nil, valueOut: &stored) == noErr,
              let previous = stored?.takeRetainedValue() as? NSNumber, previous.intValue == -1,
              writeProperty(session, key, NSNumber(value: 50)) == noErr else {
            supportsMotionQP = false
            return
        }
        motionQPToRestore = previous
    }

    public func updateEncodingParameters(settings: StreamSettings) throws {
        if settings.relayVideoKbpsV1 != nil { try settings.validateControlValues() }
        try updateProperties { set in
            try set(kVTCompressionPropertyKey_RealTime,
                    Self.usesRealTimeMode(framesPerSecond: settings.framesPerSecond) ? kCFBooleanTrue : kCFBooleanFalse)
            try set(kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: settings.framesPerSecond))
            try self.setBitrate(effectiveBitrate(settings.megabits), settings: settings, using: set)
            try Self.setKeyFrameInterval(framesPerSecond: settings.framesPerSecond, using: set)
        }
        configuredSettings = settings
        motionFrameRateHint = nil // The successful transaction installed the new expected frame rate.
        resetScrollRate()
    }

    private static func applyColorSpaceTags(_ colorSpace: VideoColorSpace, using write: (CFString, CFTypeRef) -> Void) {
        switch colorSpace {
        case .displayP3:
            write(kVTCompressionPropertyKey_ColorPrimaries, kCMFormatDescriptionColorPrimaries_P3_D65)
            write(kVTCompressionPropertyKey_TransferFunction, kCMFormatDescriptionTransferFunction_sRGB)
            write(kVTCompressionPropertyKey_YCbCrMatrix, kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2)
        case .sRGB:
            write(kVTCompressionPropertyKey_ColorPrimaries, kCMFormatDescriptionColorPrimaries_ITU_R_709_2)
            write(kVTCompressionPropertyKey_TransferFunction, kCMFormatDescriptionTransferFunction_ITU_R_709_2)
            write(kVTCompressionPropertyKey_YCbCrMatrix, kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2)
        }
    }

    public static func refinementParameters(for settings: StreamSettings, pass: Int) -> (megabits: Int, expectedFPS: Int, quality: Double) {
        let clampedPass = min(max(1, pass), 4)
        let boostedMegabits = min(StreamSettings.bitRates.last!, max(settings.megabits, min(settings.megabits * 2, settings.megabits + 24)))
        let expectedFPS = max(1, min(settings.framesPerSecond, 15))
        let baseQuality = settings.megabits >= 8 ? 0.78 : 0.72
        let quality = min(0.96, baseQuality + Double(clampedPass) * 0.04)
        return (boostedMegabits, expectedFPS, quality)
    }

    public static func dataRateLimitBytes(megabits: Int) -> Int {
        max(1, megabits) * 150_000
    }

    private func limits(for megabits: Int, settings: StreamSettings? = nil) -> CFArray {
        if let kbps = (settings ?? configuredSettings).relayVideoKbpsV1, (1...999).contains(kbps) {
            return [kbps * 125, 1] as CFArray
        }
        let rate = max(1, megabits)
        // Non-desktop encoders (including recording and cameras) retain their original window.
        let bytes = screenRateLimits ? Self.dataRateLimitBytes(megabits: rate) : rate * 187_500
        var values = [NSNumber(value: bytes), NSNumber(value: 1)]
        if shortWindowAccepted {
            values += [NSNumber(value: rate * 39_062), NSNumber(value: 0.25)]
        }
        return values as CFArray
    }

    private func setBitrate(_ megabits: Int, settings: StreamSettings? = nil, using set: SetProperty) throws {
        let rate = (settings ?? configuredSettings).relayVideoKbpsV1.map { $0 * 1000 } ?? megabits * 1_000_000
        try set(kVTCompressionPropertyKey_AverageBitRate, NSNumber(value: rate))
        try set(kVTCompressionPropertyKey_DataRateLimits, limits(for: megabits, settings: settings))
    }

    private static func setKeyFrameInterval(framesPerSecond: Int, using set: SetProperty) throws {
        func interval(seconds: Int) throws {
            try set(kVTCompressionPropertyKey_MaxKeyFrameInterval, NSNumber(value: framesPerSecond * seconds))
            try set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, NSNumber(value: seconds))
        }
        // An hour avoids periodic bursts. Some encoders only accept the original four-second interval.
        do { try interval(seconds: 3_600) }
        catch { try interval(seconds: 4) }
    }

    private static func restorableQuality(of session: VTCompressionSession) -> NSNumber? {
        var saved: Unmanaged<CFTypeRef>?
        // Some bitrate-controlled hardware encoders report -1 and reject both -1 and nil on restore.
        guard VTSessionCopyProperty(session, key: kVTCompressionPropertyKey_Quality, allocator: nil, valueOut: &saved) == noErr,
              let quality = saved?.takeRetainedValue() as? NSNumber, (0...1).contains(quality.doubleValue) else { return nil }
        return quality
    }

    // Only clear the applied limit when a settings update or a refinement
    // takes over rate control. A rejected settings update leaves it in force.
    private func resetScrollRate(keepBurstDeadline: Bool = false) {
        if !keepBurstDeadline {
            fullChromaOnset = nil
            fullChromaBurstUntil = nil
            tightMotionStart = nil
        }
        recoveryRateActive = false
        scrollBitrateLimit = nil
        scrollControl.reset()
        scrollPatches = ScreenScrollPatchEncoder()
    }

    // A single predictive 4:4:4 picture can consume several hundred ms of the
    // target. Waiting until an IDR is requested is too late for VT's rate window.
    // Absorb the burst across credit waits, without multiplying backlog cuts.
    private func fullChromaBurstRate(_ buffer: CVPixelBuffer, at time: Double, previousBytes: Int?, moving: Bool) -> Int? {
        guard moving, supportsScrollRateChanges, time.isFinite else {
            fullChromaOnset = nil
            fullChromaBurstUntil = nil
            return nil
        }
        let target = configuredSettings.megabits
        // Spend this allowance once after stillness. A backlog transition may
        // clear the previous frame size but must not reopen or cancel the window.
        if let start = fullChromaOnset, time >= start, time - start < 0.3,
           let previousBytes, previousBytes >= 128_000 {
            let cost = Double(previousBytes) / (125_000 * Double(target))
            if cost >= 0.12 {
                fullChromaOnset = nil
                fullChromaBurstUntil = time + min(0.6, max(0.3, 2 * cost))
            }
        }
        guard let until = fullChromaBurstUntil, time < until else { return nil }
        let pixels = CVPixelBufferGetWidth(buffer) * CVPixelBufferGetHeight(buffer)
        let floor = Double(pixels) * Double(configuredSettings.framesPerSecond)
            * MediaQualityPolicy.minimumBitsPerPixel * 1.5 / 1_000_000
        let rate = max((target + 2) / 3, Int(ceil(floor)))
        return rate < effectiveBitrate(target) ? rate : nil
    }

    private func updateScrollRate(_ buffer: CVPixelBuffer, time: CMTime, previousFrameBytes: Int?, paceMotion: Bool) throws {
        var limit: Int?
        if let previousFrameBytes, supportsScrollRateChanges, !videoSendBacklogLimited, !main10PQ {
            limit = scrollControl.limit(for: buffer, at: time.seconds, settings: configuredSettings,
                                        codec: codec, previousFrameBytes: previousFrameBytes,
                                        continuingPatches: scrollPatches.canContinue(at: time.seconds))
        } else {
            scrollControl.reset()
            limit = nil
        }
        let burst = fullChromaBurstRate(buffer, at: time.seconds, previousBytes: previousFrameBytes, moving: paceMotion)
        if let burst { limit = min(burst, limit ?? burst) }
        guard limit != scrollBitrateLimit else { return }
        do {
            let rate = limit ?? effectiveBitrate(configuredSettings.megabits)
            // Full chroma can spend almost an entire second of credit at once.
            // Halve that credit only for the short post-refinement phase.
            let onset = limit != nil && limit != burst && chromaSubsampling == .yuv444
                && rate < (configuredSettings.megabits + 1) / 2
            try updateProperties { set in
                if onset {
                    try set(kVTCompressionPropertyKey_AverageBitRate, NSNumber(value: rate * 1_000_000))
                    try set(kVTCompressionPropertyKey_DataRateLimits, [Self.dataRateLimitBytes(megabits: rate) / 2, 1] as CFArray)
                } else {
                    try self.setBitrate(rate, using: set)
                }
            }
            scrollBitrateLimit = limit
        } catch {
            // After a successful rollback, skip further reductions. If the
            // rejected change was a restore, retry it on the next submission.
            guard session != nil else { throw error }
            supportsScrollRateChanges = false
        }
    }

    private func raiseMinimumQP(_ qp: Int, on session: VTCompressionSession) {
        let key = kVTCompressionPropertyKey_MinAllowedFrameQP
        var stored: Unmanaged<CFTypeRef>?
        guard minimumQPToRestore == nil,
              VTSessionCopyProperty(session, key: key, allocator: nil, valueOut: &stored) == noErr,
              let previous = stored?.takeRetainedValue() as? NSNumber, previous.intValue < qp,
              writeProperty(session, key, NSNumber(value: qp)) == noErr else { return }
        // Some low-latency HEVC sessions report -1 (automatic) and accept
        // writing it back but keep enforcing the last floor on still passes.
        // A zero floor releases the full QP range. Preserve explicit limits
        // and keep the original value as a fallback for other encoders.
        let clearFloor = previous.intValue == -1 && lowLatencyScreenHEVC && configuredSettings.megabits <= 2
        minimumQPToRestore = (previous, clearFloor)
    }

    // Only a replacement IDR, never the initial picture. A minimum QP works on
    // low-latency HEVC. The full-chroma compressor can accept it but ignore it,
    // so use its live rate controls instead. Neither is a hard byte ceiling.
    private func prepareRecoveryPicture(_ session: VTCompressionSession, pixels: Int) throws {
        let rate = effectiveBitrate(configuredSettings.megabits)
        if chromaSubsampling == .yuv420 {
            // Recovery blocks new predictions until the receiver commits.
            // Save another step only while the sender is already backlogged.
            // A temporary brake on a faster stream must not select this tier.
            let dense = pixels >= 1920 * 1080
            let qp: Int
            if dense && configuredSettings.megabits == 2 && lowLatencyScreenHEVC {
                qp = videoSendBacklogLimited ? 46 : 45
            } else if dense && configuredSettings.megabits <= 2 {
                qp = 44
            } else {
                qp = pixels > rate * 240_000 ? 42 : 38
            }
            raiseMinimumQP(qp, on: session)
        } else if rate > 1 {
            do {
                try updateProperties { try self.setBitrate(max(1, rate / 3), using: $0) }
                recoveryRateActive = true
            } catch {
                // A rejected optional limit rolls back. Never use an invalidated session.
                if self.session == nil { throw error }
            }
        }
    }

    /// Desktop capture opts into scroll adaptation with the latest completed
    /// predictive frame size. Other sources keep the configured rate.
    public func encode(_ buffer: CVPixelBuffer, time: CMTime, sequence: UInt32, forceKeyFrame: Bool = false,
                       refinementPass: Int? = nil, previousScreenFrameBytes: Int? = nil,
                       scrollReferenceSequence: UInt32? = nil, refreshReference: Bool = false,
                       recoveryFrame: Bool = false, paceScreenMotion: Bool = false,
                       drainedScreenRetry: Bool = false) throws {
        guard let session else { throw DeskError.invalid("编码器已停止") }
        let fps = configuredSettings.framesPerSecond
        let paceMotion = paceScreenMotion && screenRateLimits && codec == .hevc && !main10PQ && fps >= 30
            && !forceKeyFrame && !refreshReference && CVPixelBufferGetWidth(buffer) * CVPixelBufferGetHeight(buffer) >= 1920 * 1080
        let tightMotion = paceMotion && refinementPass == nil && lowLatencyScreenHEVC
            && configuredSettings.megabits <= 2 && time.seconds.isFinite
        if let start = tightMotionStart, !tightMotion || time.seconds < start || time.seconds - start >= 0.30 {
            tightMotionStart = nil
        }
        if tightMotionStart == nil, let previous = minimumQPToRestore {
            let key = kVTCompressionPropertyKey_MinAllowedFrameQP
            if !previous.clearFloor || writeProperty(session, key, NSNumber(value: 0)) != noErr {
                try set(key, previous.value, on: session)
            }
            minimumQPToRestore = nil
        }
        if recoveryRateActive {
            try setBitrate(effectiveBitrate(configuredSettings.megabits)) { try self.set($0, $1, on: session) }
            recoveryRateActive = false
        }
        let reference = referenceLock.withLock { acknowledgedReference }
        if refreshReference {
            guard referenceEnabled, reference != nil, !forceKeyFrame, refinementPass == nil else {
                throw DeskError.invalid("没有可用的已确认参考帧")
            }
            scrollPatches = ScreenScrollPatchEncoder()
        }
        try updateLowRateMotion(session, moving: paceMotion && refinementPass == nil)
        let leavingStillness = refinementBoostActive
        if let pass = refinementPass, !forceKeyFrame, !videoSendBacklogLimited, configuredSettings.relayVideoKbpsV1 == nil {
            resetScrollRate()
            if paceMotion {
                scrollControl.prime(buffer, at: time.seconds, fps: fps, still: true)
            }
            let boost = Self.refinementParameters(for: configuredSettings, pass: pass)
            _ = writeProperty(session, kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: boost.expectedFPS))
            _ = writeProperty(session, kVTCompressionPropertyKey_AverageBitRate, NSNumber(value: boost.megabits * 1_000_000))
            try? set(kVTCompressionPropertyKey_DataRateLimits,
                     limits(for: boost.megabits), on: session)
            if let original = qualityToRestore ?? Self.restorableQuality(of: session),
               writeProperty(session, kVTCompressionPropertyKey_Quality, NSNumber(value: boost.quality)) == noErr {
                qualityToRestore = original
            }
            refinementBoostActive = true
        } else if refinementBoostActive {
            // Live settings can change during stillness. Resume motion using the latest negotiated settings.
            try set(kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: configuredSettings.framesPerSecond), on: session)
            try self.setBitrate(effectiveBitrate(configuredSettings.megabits)) { try self.set($0, $1, on: session) }
            if let qualityToRestore {
                try set(kVTCompressionPropertyKey_Quality, qualityToRestore, on: session)
                self.qualityToRestore = nil
            }
            refinementBoostActive = false
            if paceMotion && !videoSendBacklogLimited {
                if chromaSubsampling == .yuv444 { fullChromaOnset = time.seconds }
                scrollControl.prime(buffer, at: time.seconds, fps: fps, still: false)
            } else {
                scrollControl.reset()
            }
        } else {
            try updateScrollRate(buffer, time: time, previousFrameBytes: forceKeyFrame || refreshReference ? nil : previousScreenFrameBytes,
                                 paceMotion: paceMotion)
        }
        // At 2 Mbps, 16,667 bytes occupy two 30 Hz intervals. Limit the
        // first predictions after stillness and react to another such burst.
        // A credit wait or a retained retry alone never restarts the window.
        if tightMotion, tightMotionStart == nil {
            let twoMbps = configuredSettings.megabits == 2
            let largePrediction = twoMbps && (previousScreenFrameBytes ?? 0) >= 16_667
            if leavingStillness || largePrediction {
                let qp = largePrediction && videoSendBacklogLimited ? 47 : (twoMbps ? 45 : 40)
                raiseMinimumQP(qp, on: session)
                if minimumQPToRestore != nil { tightMotionStart = time.seconds }
            }
        }
        if let scrollReferenceSequence, let hint = scrollControl.patchHint, supportsScrollRateChanges,
           !forceKeyFrame, refinementPass == nil, codec == .hevc, chromaSubsampling == .yuv420, !main10PQ {
            if let patch = scrollPatches.submit(buffer, sequence: sequence, completed: scrollReferenceSequence,
                                                shift: hint.shift, frameBudget: hint.frameBudget,
                                                fastTime: scrollBitrateLimit == nil ? nil : time.seconds) {
                // No VT submission for this frame. Both native reference chains
                // still end on the same last HEVC picture when motion resumes.
                onOutput?(.success(VideoPacket(sequence: sequence, scrollPatch: patch)))
                return
            }
        } else {
            scrollPatches = ScreenScrollPatchEncoder()
        }
        var options: [CFString: Any] = [:]
        if forceKeyFrame {
            options[kVTEncodeFrameOptionKey_ForceKeyFrame] = true
        } else if referenceEnabled, let reference {
            options[kVTEncodeFrameOptionKey_AcknowledgedLTRTokens] = [reference]
            if refreshReference { options[kVTEncodeFrameOptionKey_ForceLTRRefresh] = true }
        }
        let properties = options.isEmpty ? nil : options as CFDictionary
        let recovering = recoveryFrame && forceKeyFrame && screenRateLimits && !main10PQ
            && (codec == .hevc || configuredSettings.relayVideoKbpsV1 != nil)
        if recovering, let kbps = configuredSettings.relayVideoKbpsV1 {
            // Only a measured oversized IDR is retried. Applying this floor
            // to normal opening pictures would blur stationary text.
            raiseMinimumQP(kbps < 250 ? 46 : 44, on: session)
        } else if recovering {
            try prepareRecoveryPicture(session, pixels: CVPixelBufferGetWidth(buffer) * CVPixelBufferGetHeight(buffer))
        } else if drainedScreenRetry, videoSendBacklogLimited, screenRateLimits, codec == .hevc,
                  chromaSubsampling == .yuv444, !main10PQ, !forceKeyFrame, !refreshReference, refinementPass == nil {
            // The sender keeps its brake for a second after draining. Once
            // every preceding picture is acknowledged, let a retained delta
            // use the negotiated peak window, keeping the reduced average and
            // wire pacing. Restore the current brake on the next submission.
            let peak = limits(for: configuredSettings.megabits)
            if writeProperty(session, kVTCompressionPropertyKey_DataRateLimits, peak) == noErr {
                lastDataRateLimits = peak
                recoveryRateActive = true
            }
        }
        // Profile HEVC budgets future motion from recent frame gaps. Give a still
        // pass its planned interval without banking the entire wait as credit.
        let gapFPS: Int?
        if paceMotion, let pass = refinementPass, !lowLatencyScreenHEVC {
            gapFPS = Self.refinementParameters(for: configuredSettings, pass: pass).expectedFPS
        } else {
            gapFPS = recovering || (paceMotion && refinementPass == nil) ? fps : nil
        }
        let timestamp = screenRateLimits ? compressionClock.next(time, limitGapAt: gapFPS) : time
        let submission = UInt(sequence) | (paceMotion && measuresQuality ? Self.qualityFlag : 0)
        let status = VTCompressionSessionEncodeFrame(session, imageBuffer: buffer, presentationTimeStamp: timestamp,
            duration: .invalid, frameProperties: properties,
            sourceFrameRefcon: UnsafeMutableRawPointer(bitPattern: submission), infoFlagsOut: nil)
        guard status == noErr else { throw DeskError.system("提交视频帧失败", status) }
        // The screen capture worker drains this submission before accepting another.
        if requiresScreenFrameDrain { try completePendingFrames() }
    }

    /// Finish a finite batch without invalidating the reference chain. A software
    /// compressor may otherwise wait for more input before delivering its first frame.
    func completePendingFrames() throws {
        guard let session else { throw DeskError.invalid("编码器已停止") }
        let status = VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        guard status == noErr else { throw DeskError.system("完成视频帧编码失败", status) }
    }

    public func stop() {
        scrollPatches = ScreenScrollPatchEncoder()
        guard let session else { return }
        try? completePendingFrames()
        VTCompressionSessionInvalidate(session)
        self.session = nil
    }

    public var usesHardware: Bool {
        hardwareAccelerationStatus ?? false
    }

    public var hardwareAccelerationStatus: Bool? {
        guard let session else { return nil }
        if #available(macOS 14.0, iOS 17.4, *) {
            var value: Unmanaged<CFTypeRef>?
            guard VTSessionCopyProperty(session, key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
                                        allocator: nil, valueOut: &value) == noErr else { return nil }
            return (value?.takeRetainedValue() as? NSNumber)?.boolValue
        }
        return nil
    }

    private static func packet(from sample: CMSampleBuffer, sequence: UInt32, codec: VideoCodec, main10PQ: Bool,
                               reportQuality: Bool) throws -> VideoPacket {
        guard let format = CMSampleBufferGetFormatDescription(sample),
              let block = CMSampleBufferGetDataBuffer(sample) else {
            throw DeskError.invalid("编码输出为空")
        }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let isKeyFrame = attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool != true
        if isKeyFrame, main10PQ, !VideoColorProfile.matchesFormat(format) {
            throw DeskError.invalid("HEVC Main10 编码输出色彩格式不符")
        }
        var vps = Data(), sps = Data(), pps = Data()
        if isKeyFrame, codec == .h264 {
            for index in 0..<2 {
                var pointer: UnsafePointer<UInt8>?
                var size = 0
                var count = 0
                var header: Int32 = 0
                let result = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: index,
                    parameterSetPointerOut: &pointer, parameterSetSizeOut: &size,
                    parameterSetCountOut: &count, nalUnitHeaderLengthOut: &header)
                guard result == noErr, let pointer, header == 4 else {
                    throw DeskError.system("无法提取 H.264 参数", result)
                }
                if index == 0 { sps = Data(bytes: pointer, count: size) }
                else { pps = Data(bytes: pointer, count: size) }
            }
        } else if isKeyFrame {
            // VideoToolbox lists VPS, SPS and PPS; anything else it may add stays out of the decoder's format.
            var count = 0
            var header: Int32 = 0
            var index = 0
            repeat {
                var pointer: UnsafePointer<UInt8>?
                var size = 0
                let result = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: index,
                    parameterSetPointerOut: &pointer, parameterSetSizeOut: &size,
                    parameterSetCountOut: &count, nalUnitHeaderLengthOut: &header)
                guard result == noErr, let pointer, size >= 2, header == 4 else {
                    throw DeskError.system("无法提取 HEVC 参数", result)
                }
                let set = Data(bytes: pointer, count: size)
                switch (pointer[0] >> 1) & 0x3F {
                case 32 where vps.isEmpty: vps = set
                case 33 where sps.isEmpty: sps = set
                case 34 where pps.isEmpty: pps = set
                default: break
                }
                index += 1
            } while index < count
            guard !vps.isEmpty, !sps.isEmpty, !pps.isEmpty else { throw DeskError.invalid("HEVC 关键帧缺少参数集") }
        }
        let size = CMBlockBufferGetDataLength(block)
        var bytes = Data(count: size)
        let result = bytes.withUnsafeMutableBytes {
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: size, destination: $0.baseAddress!)
        }
        guard result == noErr else { throw DeskError.system("无法读取视频帧", result) }
        var packet = VideoPacket(sequence: sequence, codec: codec, vps: vps, sps: sps, pps: pps, avcc: bytes)
        if #available(macOS 14.4, iOS 17.4, *), reportQuality,
           let metrics = attachments?.first?[kVTSampleAttachmentKey_QualityMetrics] as? [CFString: Any],
           let value = metrics[kVTSampleAttachmentQualityMetricsKey_LumaMeanSquaredError],
           let number = (value as? NSNumber) ?? (value as? [NSNumber])?.first {
            let mse = number.doubleValue
            if mse.isFinite && mse >= 0 { packet.lumaMSE = mse }
        }
        return packet
    }

    deinit { stop() }
}

public final class VideoSamples {
    private final class BlockStorage {
        let data: NSData
        private let lock = NSLock()
        private var released = false

        init(_ data: NSData) { self.data = data.copy() as! NSData }

        func releaseBlockRetain() {
            // A failed creation may already have disposed its temporary block.
            let shouldRelease = lock.withLock {
                guard !released else { return false }
                released = true
                return true
            }
            if shouldRelease { Unmanaged.passUnretained(self).release() }
        }
    }

    private var format: CMVideoFormatDescription?
    private var formatCodec = VideoCodec.h264
    public init() {}

    static func block(for data: NSData, allocator: CFAllocator? = nil) throws -> CMBlockBuffer {
        guard data.length > 0 else { throw DeskError.invalid("空视频帧") }
        let storage = BlockStorage(data)
        var source = CMBlockBufferCustomBlockSource()
        source.version = UInt32(kCMBlockBufferCustomBlockSourceVersion)
        source.refCon = Unmanaged.passRetained(storage).toOpaque()
        source.FreeBlock = { context, _, _ in
            guard let context else { return }
            Unmanaged<BlockStorage>.fromOpaque(context).takeUnretainedValue().releaseBlockRetain()
        }
        var block: CMBlockBuffer?
        let status = withExtendedLifetime(storage) {
            CMBlockBufferCreateWithMemoryBlock(allocator: allocator,
                memoryBlock: UnsafeMutableRawPointer(mutating: storage.data.bytes),
                blockLength: storage.data.length, blockAllocator: kCFAllocatorNull, customBlockSource: &source,
                offsetToData: 0, dataLength: storage.data.length, flags: 0, blockBufferOut: &block)
        }
        guard status == noErr, let block else {
            if block == nil { storage.releaseBlockRetain() }
            throw DeskError.system("无法创建视频缓冲", status)
        }
        return block
    }

    public func sample(for packet: VideoPacket) throws -> CMSampleBuffer {
        if packet.codec == .av1 && packet.hasParameterSets {
            format = try AV1Video.format(sequence: packet.sps)
            formatCodec = .av1
        } else if !packet.sps.isEmpty {
            guard packet.hasParameterSets else { throw DeskError.invalid("视频参数不完整") }
            let sets = packet.codec == .hevc ? [packet.vps, packet.sps, packet.pps] : [packet.sps, packet.pps]
            let joined = sets.reduce(into: [UInt8]()) { $0.append(contentsOf: $1) }
            let sizes = sets.map(\.count)
            var created: CMFormatDescription?
            let status = joined.withUnsafeBufferPointer { bytes -> OSStatus in
                var offset = 0
                let pointers = sizes.map { size -> UnsafePointer<UInt8> in defer { offset += size }; return bytes.baseAddress! + offset }
                return pointers.withUnsafeBufferPointer { pointerBuffer in
                    sizes.withUnsafeBufferPointer { sizeBuffer in
                        packet.codec == .hevc
                            ? CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil,
                                parameterSetCount: sets.count, parameterSetPointers: pointerBuffer.baseAddress!,
                                parameterSetSizes: sizeBuffer.baseAddress!, nalUnitHeaderLength: 4, extensions: nil,
                                formatDescriptionOut: &created)
                            : CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil,
                                parameterSetCount: sets.count, parameterSetPointers: pointerBuffer.baseAddress!,
                                parameterSetSizes: sizeBuffer.baseAddress!, nalUnitHeaderLength: 4,
                                formatDescriptionOut: &created)
                    }
                }
            }
            guard status == noErr, let created else { throw DeskError.system("视频参数解析失败", status) }
            let dimensions = CMVideoFormatDescriptionGetDimensions(created)
            guard dimensions.width >= 2, dimensions.height >= 2, dimensions.width <= 8192,
                  dimensions.height <= 8192, Int64(dimensions.width) * Int64(dimensions.height) <= 36_000_000 else {
                throw DeskError.invalid("视频分辨率过大")
            }
            format = created
            formatCodec = packet.codec
        }
        guard let format else { throw DeskError.invalid("尚未收到视频关键帧") }
        // A frame can only continue the stream its keyframe started; a codec switch always begins with a keyframe.
        guard packet.codec == formatCodec else { throw DeskError.invalid("视频编码格式变化前缺少关键帧") }
        // NSData owns a stable immutable pointer; bridging may itself copy some Data representations.
        let block = try Self.block(for: packet.avcc as NSData)
        var sample: CMSampleBuffer?
        var size = packet.avcc.count
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        let status = CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
        guard status == noErr, let sample else { throw DeskError.system("无法创建视频样本", status) }
        if let array = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) {
            let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(array, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dictionary,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            if packet.sps.isEmpty {
                CFDictionarySetValue(dictionary,
                    Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                    Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            }
        }
        return sample
    }
}
