import Foundation

/// The available picture area on the viewer, in backing pixels.
public struct VideoViewport: Codable, Equatable, Sendable {
    public let width: Int
    public let height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    fileprivate func validate() throws {
        let dimensions = 2...StreamSettings.nativeLongestEdge
        guard dimensions.contains(width), dimensions.contains(height) else {
            throw DeskError.invalid("控制端画面范围无效")
        }
    }
}

public struct VideoStreamState: Codable, Equatable, Sendable {
    public let settings: StreamSettings
    public let width: Int
    public let height: Int
    public let canvasGeneration: UInt32?
    public let canvasBinding: CursorStreamBinding?

    public init(settings: StreamSettings, width: Int, height: Int, canvasGeneration: UInt32? = nil,
                canvasBinding: CursorStreamBinding? = nil) {
        self.settings = settings; self.width = width; self.height = height
        self.canvasGeneration = canvasGeneration
        self.canvasBinding = canvasBinding
    }
    public func validate() throws {
        try settings.validateControlValues()
        if let canvasBinding {
            guard canvasGeneration != nil, canvasBinding.transportEpoch > 0, canvasBinding.codecEpoch > 0 else {
                throw DeskError.invalid("协作画布绑定无效")
            }
        }
        guard canvasGeneration != 0, (2...8192).contains(width), (2...8192).contains(height), width % 2 == 0, height % 2 == 0,
              width * height <= 36_000_000 else { throw DeskError.invalid("画质回复的分辨率无效") }
    }
}

public struct StreamSettingsRequest: Codable, Sendable {
    public let id: UUID
    public let settings: StreamSettings
    // A named codec requires its corresponding host advertisement. Missing means H.264, which an older viewer can decode.
    public let codec: VideoCodec?
    // Sent only to a host that advertised hevc444VideoV1. Missing means 4:2:0.
    public let chromaSubsampling: VideoChromaSubsampling?
    // Sent only during initial startup negotiation when the host advertised initialCursorNegotiationV1.
    public let cursorRequestID: UUID?
    public let independentCursor: Bool?
    // A viewer that can keep decoding after an in-place bitrate change opts in.
    public let inPlaceBitrateV1: Bool?
    // Sent only to a host that advertised videoViewportV1. Missing clears the limit.
    public let viewport: VideoViewport?
    public let main10DecodeColorV1: VideoColorProfile?
    private var presetID: String?

    public init(id: UUID = UUID(), settings: StreamSettings, codec: VideoCodec? = nil,
                chromaSubsampling: VideoChromaSubsampling? = nil,
                cursorRequestID: UUID? = nil, independentCursor: Bool? = nil, inPlaceBitrateV1: Bool? = nil,
                viewport: VideoViewport? = nil, main10DecodeColorV1: VideoColorProfile? = nil) {
        self.id = id
        self.settings = settings
        self.codec = codec
        self.chromaSubsampling = chromaSubsampling
        self.cursorRequestID = cursorRequestID
        self.independentCursor = independentCursor
        self.inPlaceBitrateV1 = inPlaceBitrateV1
        self.viewport = viewport
        self.main10DecodeColorV1 = main10DecodeColorV1
    }
    /// Tag a request with its selected preset. The concrete settings remain authoritative.
    public mutating func setPresetID(_ id: String?, using capabilities: SessionCapabilities) {
        presetID = Self.presetIdentifier(id, using: capabilities)
    }

    public func negotiatedPresetID(using capabilities: SessionCapabilities) -> String? {
        Self.presetIdentifier(presetID, using: capabilities)
    }

    private static func presetIdentifier(_ id: String?, using capabilities: SessionCapabilities) -> String? {
        guard capabilities.negotiated.contains(.qualityPreset), let id,
              (1...64).contains(id.utf8.count), id.utf8.allSatisfy({ byte in
                  switch byte {
                  case 45, 46, 48...57, 65...90, 95, 97...122: true
                  default: false
                  }
              }) else { return nil }
        return id
    }

    public func validate() throws {
        try settings.validateControlValues()
        try viewport?.validate()
        guard (cursorRequestID == nil) == (independentCursor == nil) else {
            throw DeskError.invalid("初始光标协商字段不完整")
        }
    }
}

public struct StreamSettingsResult: Codable, Sendable {
    public let id: UUID
    public let state: VideoStreamState
    public let error: String?
    // The codec the host encodes with, echoed only to a request that named one; missing means H.264.
    public let codec: VideoCodec?
    // The chroma subsampling the host encodes with, echoed only to a request that named one; missing means 4:2:0.
    public let chromaSubsampling: VideoChromaSubsampling?
    // False when the host updated its running encoder and capture interval in place without restarting the media epoch.
    public let restartsStream: Bool?
    public init(id: UUID, state: VideoStreamState, error: String? = nil, codec: VideoCodec? = nil,
                chromaSubsampling: VideoChromaSubsampling? = nil, restartsStream: Bool? = nil) {
        self.id = id
        self.state = state
        self.error = error
        self.codec = codec
        self.chromaSubsampling = chromaSubsampling
        self.restartsStream = restartsStream
    }
}

// One request in flight; edits made while waiting coalesce into the latest choice.
public struct VideoTuningSession {
    public private(set) var applied: VideoStreamState
    public private(set) var desired: StreamSettings
    public private(set) var pending: StreamSettingsRequest?
    public private(set) var appliedCodec: VideoCodec = .h264
    public private(set) var desiredCodec: VideoCodec = .h264
    public private(set) var appliedChroma: VideoChromaSubsampling = .yuv420
    public private(set) var desiredChroma: VideoChromaSubsampling = .yuv420
    public private(set) var appliedViewport: VideoViewport?
    public private(set) var desiredViewport: VideoViewport?
    private var pendingInitialCursor: (requestID: UUID, enabled: Bool)?
    public private(set) var viewAllowed = true
    private var needsConfirmation = false
    public private(set) var acceptsMain10PQ = false
    public private(set) var colorPreferenceChanged = false
    private let supportsInPlaceBitrate: Bool
    public init(applied: VideoStreamState, preferred: StreamSettings? = nil, supportsInPlaceBitrate: Bool = false) throws {
        try applied.validate()
        if let preferred { try preferred.validateControlValues() }
        self.applied = applied
        self.desired = preferred ?? applied.settings
        self.supportsInPlaceBitrate = supportsInPlaceBitrate
    }
    public mutating func choose(_ settings: StreamSettings) throws {
        try settings.validateControlValues()
        desired = settings
    }
    public mutating func chooseViewport(_ viewport: VideoViewport?) {
        desiredViewport = viewport
    }
    /// True when changing from an uncapped viewport to `next` cannot shrink the applied picture
    /// and no other settings change is pending, so sending a viewport-only request would be a no-op.
    public func isNoOpViewportUpdate(_ next: VideoViewport?) -> Bool {
        guard pending == nil,
              appliedViewport == nil,
              desiredViewport == nil,
              let next,
              desired == applied.settings,
              desiredCodec == appliedCodec,
              desiredChroma == appliedChroma,
              !colorPreferenceChanged else {
            return false
        }
        return next.width >= applied.width + 2 && next.height >= applied.height + 2
    }
    /// Asks for this codec from the next request on; only for a host that advertised it.
    public mutating func chooseCodec(_ codec: VideoCodec) {
        desiredCodec = codec
        if codec != .hevc { desiredChroma = .yuv420 }
    }
    /// Asks for 4:4:4 or 4:2:0 chroma subsampling from the next request on; 4:4:4 implies HEVC.
    public mutating func chooseChromaSubsampling(_ chroma: VideoChromaSubsampling) {
        desiredChroma = chroma
        if chroma == .yuv444 { desiredCodec = .hevc }
    }
    /// Attaches one-shot initial independent cursor negotiation onto the first startup StreamSettingsRequest.
    public mutating func chooseInitialCursor(requestID: UUID, enabled: Bool) {
        pendingInitialCursor = (requestID, enabled)
    }
    /// A host may discard settings while viewing is withdrawn. Retire the
    /// request ID so a late reply cannot complete the next permission epoch.
    /// Keep the latest choice and let the caller apply any new route limits.
    @discardableResult
    public mutating func setViewAllowed(_ allowed: Bool) -> Bool {
        guard allowed != viewAllowed else { return false }
        viewAllowed = allowed
        if !allowed {
            needsConfirmation = needsConfirmation || pending != nil || pendingInitialCursor != nil
            pending = nil
            pendingInitialCursor = nil
        }
        return true
    }
    public mutating func acceptMain10PQ(_ enabled: Bool) {
        guard acceptsMain10PQ != enabled else { return }
        acceptsMain10PQ = enabled
        colorPreferenceChanged = true
    }
    public mutating func nextRequest() -> StreamSettingsRequest? {
        guard viewAllowed, pending == nil,
              needsConfirmation || desired != applied.settings || desiredCodec != appliedCodec || desiredChroma != appliedChroma
                || desiredViewport != appliedViewport || colorPreferenceChanged else {
            return nil
        }
        return makeRequest()
    }
    /// Confirms initial settings to a host awaiting single-start negotiation even when desired matches hello.
    public mutating func initialConfirmationRequest() -> StreamSettingsRequest? {
        guard viewAllowed, pending == nil else { return nil }
        if let request = nextRequest() { return request }
        return makeRequest()
    }
    private mutating func makeRequest() -> StreamSettingsRequest {
        needsConfirmation = false
        // H.264 / 4:2:0 on both sides keeps the request exactly as older hosts know it.
        let effectiveChroma: VideoChromaSubsampling = desiredCodec == .hevc ? desiredChroma : .yuv420
        let initialCursor = pendingInitialCursor
        pendingInitialCursor = nil
        let request = StreamSettingsRequest(
            settings: desired,
            codec: desiredCodec == .h264 && appliedCodec == .h264 ? nil : desiredCodec,
            chromaSubsampling: effectiveChroma == .yuv420 && appliedChroma == .yuv420 ? nil : effectiveChroma,
            cursorRequestID: initialCursor?.requestID,
            independentCursor: initialCursor?.enabled,
            inPlaceBitrateV1: supportsInPlaceBitrate ? true : nil,
            viewport: desiredViewport,
            main10DecodeColorV1: acceptsMain10PQ ? .main10PQ : nil
        )
        colorPreferenceChanged = false
        pending = request
        return request
    }
    public mutating func receive(_ result: StreamSettingsResult, maximumFrameRate: Int = StreamSettings.frameRates.last!) throws -> Bool {
        try completeRequest(result, maximumFrameRate: maximumFrameRate) != nil
    }
    public mutating func completeRequest(_ result: StreamSettingsResult, maximumFrameRate: Int = StreamSettings.frameRates.last!,
                                         enforceRequestedCeiling: Bool = false) throws -> StreamSettingsRequest? {
        guard let pending, pending.id == result.id else { return nil }
        try result.state.validate()
        guard result.state.settings.framesPerSecond <= maximumFrameRate else { throw DeskError.invalid("画质回复超过已协商的帧率上限") }
        if result.error == nil, enforceRequestedCeiling {
            let selected = pending.settings
            let actual = result.state.settings
            guard actual.longestEdge <= selected.longestEdge, actual.framesPerSecond <= selected.framesPerSecond,
                  actual.videoKbps <= selected.videoKbps else { throw DeskError.invalid("画质回复超过所请求的上限") }
        }
        if result.error == nil, let cap = pending.settings.relayVideoKbpsV1, result.state.settings.videoKbps > cap {
            throw DeskError.invalid("主机未应用已协商的中继视频码率")
        }
        if result.error == nil, let viewport = pending.viewport,
           result.state.width > viewport.width || result.state.height > viewport.height {
            throw DeskError.invalid("画质回复超过控制端画面范围")
        }
        applied = result.state
        if desired == pending.settings { desired = result.state.settings }
        if result.error == nil { appliedViewport = pending.viewport }
        if desiredViewport == pending.viewport { desiredViewport = appliedViewport }
        // A host that kept H.264 or 4:2:0 (no hardware support at this size, or a failed change) is not asked again.
        appliedCodec = result.codec ?? .h264
        if desiredCodec == (pending.codec ?? .h264) { desiredCodec = appliedCodec }
        appliedChroma = appliedCodec == .hevc ? (result.chromaSubsampling ?? .yuv420) : .yuv420
        if desiredChroma == (pending.chromaSubsampling ?? .yuv420) { desiredChroma = appliedChroma }
        if desiredCodec == .h264 { desiredChroma = .yuv420 }
        self.pending = nil
        return pending
    }

    /// Updates the confirmed host stream state when a display switch or screen mode hot-update changes dimensions.
    public mutating func synchronizeHostState(_ state: VideoStreamState) throws {
        try state.validate()
        applied = state
    }
}
