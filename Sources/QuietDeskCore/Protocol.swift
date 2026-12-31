import Foundation
import Security

public enum DeskError: LocalizedError {
    case invalid(String)
    case system(String, Int32)

    public var errorDescription: String? {
        switch self {
        case .invalid(let message): return message
        case .system(let message, let code): return "\(message)（\(code)）"
        }
    }
}

// BEGIN WIRE REGISTRY
public enum MessageKind: UInt8, Sendable {
    case hello = 1
    case video = 2
    case acknowledgement = 3
    case input = 4
    case ping = 5
    case pong = 6
    case clipboard = 7
    case requestClipboard = 8
    case releaseInput = 9
    case inputStatus = 10
    case clipboardSettings = 11
    case clipboardBegin = 12
    case clipboardEntry = 13
    case clipboardChunk = 14
    case clipboardEnd = 15
    case clipboardReceipt = 16
    case clipboardCancel = 17
    case streamSettingsRequest = 18
    case streamSettingsResult = 19
    case controlStatus = 20
    case deviceIdentity = 21
    case sessionEffectsRequest = 22
    case sessionEffectsResult = 23
    case sessionPauseRequest = 24
    case sessionPauseResult = 25
    case mediaControl = 26
    case mediaFrame = 27
    case mediaFeedback = 28
    case cursorControl = 29
    case cursorShape = 30
    case cursorPosition = 31
    case sessionUnlockRequest = 32
    case sessionUnlockResult = 33
    case sessionTermination = 34
    case desktopActionRequest = 35
    case desktopActionResult = 36
    case displayControl = 37
    case audioControl = 38
    case audioFrame = 39
    case qualityProbeControl = 40
    case clipboardManifest = 41
    case clipboardPull = 42
    case mappingControl = 43
    case mappingData = 44
    case mappingEOF = 45
    case typeTextRequest = 46
    case typeTextResult = 47
    case hostUpdateRestart = 48
    case fileControl = 49
    case fileData = 50
    case capabilityOffer = 51
    case sessionPermissions = 52
    case sessionChat = 53
    case recordingRequest = 54
    case recordingDecision = 55
    case recordingStop = 56
    case sessionSystemSummaryRequest = 57
    case sessionSystemSummaryResult = 58
    case annotationUpdate = 59
    case penUpdate = 60
    case touchUpdate = 61
    case talkControl = 62
    case talkFrame = 63
    case cameraControl = 64
    case cameraJPEG = 65
    case pdfPrintControl = 66
    case pdfPrintFile = 67
    case terminalSession = 68
    case gamepadState = 69
    case gamepadFeedback = 70
    case participantPointer = 71
    case controlHandoff = 72
    case reverseShareControl = 73
    case reverseShareVideo = 74
    case serialBridge = 75
    case presentation = 76
    case sessionMicrophone = 77
    case desktopTransition = 78
    case remoteApplication = 79
    case directPaste = 80
    case applicationCandidates = 81
    case inputBlockNotice = 82
}
// END WIRE REGISTRY

public struct Message: Sendable {
    public let kind: MessageKind
    public let payload: Data
    public init(_ kind: MessageKind, _ payload: Data = Data()) {
        self.kind = kind
        self.payload = payload
    }

    public func framed() throws -> Data {
        guard payload.count + 1 <= Wire.maximumMessageBytes else {
            throw DeskError.invalid("消息过大")
        }
        var result = Data()
        result.put(UInt32(payload.count + 1))
        result.append(kind.rawValue)
        result.append(payload)
        return result
    }
}

public enum Wire {
    public static let version = 1
    public static let maximumMessageBytes = 16 * 1024 * 1024
    public static let maximumClipboardBytes = 1 * 1024 * 1024
    public static let maximumControlBytes = 4096

    public static func decodeBody(_ body: Data) throws -> Message {
        guard body.count <= maximumMessageBytes else { throw DeskError.invalid("消息过大") }
        guard let byte = body.first, let kind = MessageKind(rawValue: byte) else {
            throw DeskError.invalid("无法识别的消息类型")
        }
        return Message(kind, body.dropFirst())
    }

    public static func json<T: Encodable>(_ kind: MessageKind, _ value: T) throws -> Message {
        Message(kind, try JSONEncoder().encode(value))
    }

    public static func readJSON<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        guard data.count <= maximumControlBytes else { throw DeskError.invalid("控制消息过大") }
        return try JSONDecoder().decode(type, from: data)
    }
}

public enum ConnectionCredentialScope: String, Codable, Sendable {
    case desktop, full
}

public struct PairingKey: Sendable {
    public let data: Data
    public let approvedConnectionID: UUID?
    public let scope: ConnectionCredentialScope
    public var code: String {
        let hex = data.map { String(format: "%02X", $0) }.joined()
        return stride(from: 0, to: hex.count, by: 8).map { offset in
            let start = hex.index(hex.startIndex, offsetBy: offset)
            return String(hex[start..<hex.index(start, offsetBy: 8)])
        }.joined(separator: "-")
    }

    public init(code: String) throws {
        let clean = code.filter { !$0.isWhitespace && $0 != "-" }
        guard clean.count == 64, clean.utf8.allSatisfy({
            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
        }) else { throw DeskError.invalid("配对码应为完整的 64 位十六进制字符，可保留横线") }
        var bytes = Data()
        var cursor = clean.startIndex
        while cursor < clean.endIndex {
            let end = clean.index(cursor, offsetBy: 2)
            guard let value = UInt8(clean[cursor..<end], radix: 16) else {
                throw DeskError.invalid("配对码格式错误")
            }
            bytes.append(value)
            cursor = end
        }
        self.init(data: bytes)
    }

    public static func generate() throws -> PairingKey {
        var bytes = [UInt8](repeating: 0, count: 32)
        let result = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard result == errSecSuccess else { throw DeskError.system("无法生成配对码", result) }
        return PairingKey(data: Data(bytes))
    }

    init(data: Data, approvedConnectionID: UUID? = nil, scope: ConnectionCredentialScope = .desktop) {
        self.data = data
        self.approvedConnectionID = approvedConnectionID
        self.scope = scope
    }
}

public struct StreamSettings: Codable, Equatable, Sendable {
    public static let legacyLongestEdges = [1280, 1920, 2560, 3840]
    public static let nativeLongestEdge = 8192
    public static let longestEdges = legacyLongestEdges + [nativeLongestEdge]
    public static let legacyFrameRates = [10, 15, 30]
    public static let highRefreshFrameRates = legacyFrameRates + [60]
    public static let frameRates = highRefreshFrameRates + [75, 90, 120, 144, 165, 240]
    public static let legacyBitRates = [1, 2, 3, 5, 8, 12]
    public static let extendedBitRates = legacyBitRates + [30]
    public static let bitRates = extendedBitRates + [60, 100]
    // Finer automatic steps for hosts that negotiated adaptiveVideoV1. Manual choices keep the coarse list.
    public static let adaptiveBitRates = [1, 2, 3, 4, 5, 6, 8, 10, 12, 15, 20, 25, 30, 40, 50, 60, 80, 100]
    public static let highest = StreamSettings(longestEdge: nativeLongestEdge, framesPerSecond: 60, megabits: 100)
    /// What a host whose owner chose no default quality offers every viewer: 30 fps at the bitrate that keeps
    /// about the bits per frame of the earlier 15 fps default, for a path nobody has measured yet.
    public static let automaticDefault = StreamSettings(longestEdge: 1920, framesPerSecond: 30, megabits: 5)
    /// What a viewer uses instead of `automaticDefault` when it dialled such a host at a local address.
    /// The encoder's rate limit and the send pacer both follow this bitrate, so it has to cover full-screen
    /// motion such as a film at 1080p60; a local link has the room.
    public static let automaticLocalDefault = StreamSettings(longestEdge: 1920, framesPerSecond: 60, megabits: 30)
    public var longestEdge: Int
    public var framesPerSecond: Int
    public var megabits: Int
    /// Session-only refinement of the 1 Mbps rung when both ends support
    /// sub-megabit video. Omitted for all regular streams and preferences.
    public var relayVideoKbpsV1: Int?
    public var videoKbps: Int { relayVideoKbpsV1 ?? min(100, max(1, megabits)) * 1000 }
    public var bitrateLabel: String { relayVideoKbpsV1.map { "\($0) kbps" } ?? "\(megabits) Mbps" }
    public init(longestEdge: Int = 1920, framesPerSecond: Int = 15, megabits: Int = 3) {
        self.longestEdge = longestEdge
        self.framesPerSecond = framesPerSecond
        self.megabits = megabits
    }

    public func validateControlValues() throws {
        guard Self.longestEdges.contains(longestEdge), Self.frameRates.contains(framesPerSecond),
              Self.adaptiveBitRates.contains(megabits) else { throw DeskError.invalid("不支持的画质参数") }
        if let relayVideoKbpsV1, megabits != 1 || !(1...999).contains(relayVideoKbpsV1) {
            throw DeskError.invalid("不支持的中继视频码率")
        }
    }

    public static func resolutionLabel(_ longestEdge: Int) -> String {
        longestEdge == nativeLongestEdge ? "原分辨率（上限 8K）" : "\(longestEdge)"
    }

    public var summary: String { "\(Self.resolutionLabel(longestEdge)) / \(framesPerSecond) fps / \(bitrateLabel)" }

    public var legacyCompatible: StreamSettings {
        StreamSettings(longestEdge: min(longestEdge, Self.legacyLongestEdges.last!),
                       framesPerSecond: min(framesPerSecond, 30), megabits: min(megabits, Self.legacyBitRates.last!))
    }

    public var extendedCompatible: StreamSettings {
        StreamSettings(longestEdge: longestEdge, framesPerSecond: min(framesPerSecond, 30), megabits: min(megabits, 30))
    }

    public var highRefreshCompatible: StreamSettings {
        StreamSettings(longestEdge: longestEdge, framesPerSecond: min(framesPerSecond, 60), megabits: megabits)
    }

    public func dimensions(width: Int, height: Int, viewport: VideoViewport? = nil) -> (Int, Int) {
        let sourceWidth = Double(max(1, width)), sourceHeight = Double(max(1, height))
        var scale = min(1, Double(min(longestEdge, Self.nativeLongestEdge)) / max(sourceWidth, sourceHeight),
                        sqrt(36_000_000 / (sourceWidth * sourceHeight)))
        if let viewport {
            scale = min(scale, Double(viewport.width) / sourceWidth, Double(viewport.height) / sourceHeight)
        }
        return (max(2, Int(Double(width) * scale) / 2 * 2),
                max(2, Int(Double(height) * scale) / 2 * 2))
    }
}

public struct Hello: Codable, Sendable {
    public var presentationV1: Bool?
    /// An immutable restriction on this connection, including the time before its first video frame.
    public var applicationOnlyV1: Bool?
    /// Scoped keyboard actions are independent of the legacy desktop inputActions flag.
    public var applicationInputActionsV1: Bool?
    public var version: Int = Wire.version
    public let name: String
    public let width: Int
    public let height: Int
    public let settings: StreamSettings
    public let canControl: Bool
    public let inputActions: Bool?
    public let clipboardSync: Bool?
    public let physicalFilePasteV1: Bool?
    public let liveSettings: Bool?
    public let controlStatusUpdates: Bool?
    public let extendedVideoSettings: Bool?
    public let preferredSettings: StreamSettings?
    public let deviceID: UUID?
    public let deviceIdentityExchange: Bool?
    public let highRefreshVideoSettings: Bool?
    public let preferredHighRefreshSettings: StreamSettings?
    public let sessionEffects: Bool?
    public let sessionPause: Bool?
    public let mediaTransportV1: Bool?
    public let independentCursorV1: Bool?
    public let relayTransportV1: Bool?
    public let relayDeviceID: UUID?
    public let sessionLockV1: Bool?
    // The host accepts adaptiveBitRates, applies bitrate-only changes to the running encoder without a new
    // keyframe, and reports frame delivery delay in media stats.
    public let adaptiveVideoV1: Bool?
    public var subMegabitVideoV1: Bool?
    // The host types a lock screen password the viewer sends, and reports whether it was locked when this hello was sent.
    public let sessionUnlockV1: Bool?
    public let screenLocked: Bool?
    // Rates above 60 fps use separate optional fields so existing high-refresh viewers still receive a valid default.
    public let maximumVideoSettings: StreamSettings?
    public let higherFrameRateVideoV1: Bool?
    public let preferredHigherFrameRateSettings: StreamSettings?
    // The host understands SessionEffectsState.dimBuiltInDisplay, and reports whether it was a laptop whose
    // built-in display brightness could be changed when this hello was sent.
    public let displayDimmingV1: Bool?
    public let builtInDisplayDimmable: Bool?
    public let sessionTerminationV1: Bool?
    public let desktopActionsV1: Bool?
    // The host accepts the additional showDesktop action in DesktopActionRequest.
    public let showDesktopV1: Bool?
    // The host accepts immediate lockScreen / restartSystem / shutDownSystem in DesktopActionRequest.
    public let lockScreenActionV1: Bool?
    public let restartSystemV1: Bool?
    public let shutDownSystemV1: Bool?
    // Optional platform hint for viewer input labels, never a source of capabilities.
    public let hostPlatform: String?
    // The host has a hardware HEVC encoder and switches to it when a stream settings request asks for HEVC.
    public let av1VideoV1: Bool?
    public let main10EncodeColorV1: VideoColorProfile?
    public let hevcVideoV1: Bool?
    // The host briefly awaits the viewer's initial stream settings/codec before starting capture once.
    public let initialStreamNegotiationV1: Bool?
    // The host has a hardware HEVC Main 4:4:4 encoder and accepts chromaSubsampling == .yuv444.
    public let hevc444VideoV1: Bool?
    // The host supports in-session multi-display switching and seamless screen-parameter hot updates.
    public let displaySwitchingV1: Bool?
    public let displayWindowsV1: Bool?
    public let displays: [RemoteDisplayInfo]?
    public let selectedDisplayID: UInt32?
    // The host supports ScreenCaptureKit native system audio capture encoded as low-latency 48 kHz Opus.
    public let remoteAudioV1: Bool?
    // The host supports relative mouse cursor-lock mode, advancing its virtual cursor by pointerDeltaX/pointerDeltaY.
    public let relativeMouseV1: Bool?
    public let inputOnlyV1: Bool?
    // The host supports trackpad pinch-to-zoom, two-finger rotation, and smart-magnify gesture replay.
    public let trackpadGesturesV1: Bool?
    // The host accepts cursorRequestID + independentCursor in the initial StreamSettingsRequest so capture starts once without cursor reconfiguration.
    public let initialCursorNegotiationV1: Bool?
    // The host supports bounded continuous test-frame generation during manual route quality benchmarks even on a static desktop.
    public let qualityProbeV1: Bool?
    // The host supports typing bounded viewer-supplied text directly as simulated keystrokes without touching the remote clipboard.
    public let typeTextV1: Bool?
    // The settings in this hello are the host's automatic default, not a choice of its owner: a viewer without a
    // saved choice may use StreamSettings.automaticLocalDefault instead when it reaches the host over a local network.
    public let automaticDefaultQualityV1: Bool?
    // The host accepts a dynamic StreamSettingsRequest.viewport in backing pixels.
    public let videoViewportV1: Bool?
    public let hostUpdateRestartV1: Bool?
    public private(set) var capabilityNegotiationV1: Bool?
    public let relayNodeDigests: [String]?
    public init(name: String, width: Int, height: Int, settings: StreamSettings, canControl: Bool, inputActions: Bool? = true, clipboardSync: Bool? = true, liveSettings: Bool? = true, controlStatusUpdates: Bool? = true, extendedVideoSettings: Bool? = true, preferredSettings: StreamSettings? = nil, deviceID: UUID? = nil, deviceIdentityExchange: Bool? = nil, highRefreshVideoSettings: Bool? = nil, preferredHighRefreshSettings: StreamSettings? = nil, sessionEffects: Bool? = nil, sessionPause: Bool? = nil, mediaTransportV1: Bool? = nil, independentCursorV1: Bool? = nil, relayTransportV1: Bool? = nil, relayDeviceID: UUID? = nil, sessionLockV1: Bool? = nil, adaptiveVideoV1: Bool? = nil, sessionUnlockV1: Bool? = nil, screenLocked: Bool? = nil, higherFrameRateVideoV1: Bool? = nil, preferredHigherFrameRateSettings: StreamSettings? = nil, displayDimmingV1: Bool? = nil, builtInDisplayDimmable: Bool? = nil, sessionTerminationV1: Bool? = nil, desktopActionsV1: Bool? = nil, hevcVideoV1: Bool? = nil, initialStreamNegotiationV1: Bool? = nil, hevc444VideoV1: Bool? = nil, displaySwitchingV1: Bool? = nil, displayWindowsV1: Bool? = nil, displays: [RemoteDisplayInfo]? = nil, selectedDisplayID: UInt32? = nil, remoteAudioV1: Bool? = nil, relativeMouseV1: Bool? = nil, trackpadGesturesV1: Bool? = nil, initialCursorNegotiationV1: Bool? = nil, qualityProbeV1: Bool? = nil, typeTextV1: Bool? = nil, physicalFilePasteV1: Bool? = nil, automaticDefaultQualityV1: Bool? = nil, videoViewportV1: Bool? = nil, hostUpdateRestartV1: Bool? = nil, relayNodeDigests: [String]? = nil, showDesktopV1: Bool? = nil, lockScreenActionV1: Bool? = nil, restartSystemV1: Bool? = nil, shutDownSystemV1: Bool? = nil, hostPlatform: String? = nil, capabilityNegotiationV1: Bool? = nil, av1VideoV1: Bool? = nil, main10EncodeColorV1: VideoColorProfile? = nil, maximumVideoSettings: StreamSettings? = nil, inputOnlyV1: Bool? = nil) {
        self.maximumVideoSettings = maximumVideoSettings
        self.capabilityNegotiationV1 = capabilityNegotiationV1
        self.name = name
        self.width = width
        self.height = height
        self.settings = settings
        self.canControl = canControl
        self.inputActions = inputActions
        self.clipboardSync = clipboardSync
        self.physicalFilePasteV1 = physicalFilePasteV1
        self.liveSettings = liveSettings
        self.controlStatusUpdates = controlStatusUpdates
        self.extendedVideoSettings = extendedVideoSettings
        self.preferredSettings = preferredSettings
        self.deviceID = deviceID
        self.deviceIdentityExchange = deviceIdentityExchange
        self.highRefreshVideoSettings = highRefreshVideoSettings
        self.preferredHighRefreshSettings = preferredHighRefreshSettings
        self.sessionEffects = sessionEffects
        self.sessionPause = sessionPause
        self.mediaTransportV1 = mediaTransportV1
        self.independentCursorV1 = independentCursorV1
        self.relayTransportV1 = relayTransportV1
        self.relayDeviceID = relayDeviceID
        self.sessionLockV1 = sessionLockV1
        self.adaptiveVideoV1 = adaptiveVideoV1
        self.sessionUnlockV1 = sessionUnlockV1
        self.screenLocked = screenLocked
        self.higherFrameRateVideoV1 = higherFrameRateVideoV1
        self.preferredHigherFrameRateSettings = preferredHigherFrameRateSettings
        self.displayDimmingV1 = displayDimmingV1
        self.builtInDisplayDimmable = builtInDisplayDimmable
        self.sessionTerminationV1 = sessionTerminationV1
        self.desktopActionsV1 = desktopActionsV1
        self.showDesktopV1 = showDesktopV1
        self.lockScreenActionV1 = lockScreenActionV1
        self.restartSystemV1 = restartSystemV1
        self.shutDownSystemV1 = shutDownSystemV1
        self.hostPlatform = hostPlatform
        self.av1VideoV1 = av1VideoV1
        self.main10EncodeColorV1 = main10EncodeColorV1
        self.hevcVideoV1 = hevcVideoV1
        self.initialStreamNegotiationV1 = initialStreamNegotiationV1
        self.hevc444VideoV1 = hevc444VideoV1
        self.displaySwitchingV1 = displaySwitchingV1
        self.displayWindowsV1 = displayWindowsV1
        self.displays = displays
        self.selectedDisplayID = selectedDisplayID
        self.remoteAudioV1 = remoteAudioV1
        self.relativeMouseV1 = relativeMouseV1
        self.inputOnlyV1 = inputOnlyV1
        self.trackpadGesturesV1 = trackpadGesturesV1
        self.initialCursorNegotiationV1 = initialCursorNegotiationV1
        self.qualityProbeV1 = qualityProbeV1
        self.typeTextV1 = typeTextV1
        self.automaticDefaultQualityV1 = automaticDefaultQualityV1
        self.videoViewportV1 = videoViewportV1
        self.hostUpdateRestartV1 = hostUpdateRestartV1
        self.relayNodeDigests = relayNodeDigests
    }

    public func announceCapabilities() throws -> (message: Message, advertised: Bool) {
        var hello = self
        hello.capabilityNegotiationV1 = true
        let extended = try Wire.json(.hello, hello)
        if extended.payload.count <= Wire.maximumControlBytes {
            return (extended, true)
        }
        hello.capabilityNegotiationV1 = nil
        return (try Wire.json(.hello, hello), false)
    }

    public func validate() throws {
        guard version == Wire.version, (2...8192).contains(width), (2...8192).contains(height),
              width * height <= 36_000_000,
              (1...60).contains(settings.framesPerSecond), (1...30).contains(settings.megabits) else {
            throw DeskError.invalid("远端版本或画面参数不兼容")
        }
        if applicationOnlyV1 == true {
            guard hostPlatform == "macos", mediaTransportV1 == true, capabilityNegotiationV1 == true,
                  presentationV1 != true, displays == nil, selectedDisplayID == nil, displaySwitchingV1 != true,
                  displayWindowsV1 != true, desktopActionsV1 != true, inputOnlyV1 != true, inputActions != true,
                  clipboardSync != true, sessionUnlockV1 != true, sessionEffects != true, remoteAudioV1 != true,
                  sessionLockV1 != true, relativeMouseV1 != true, qualityProbeV1 != true else {
                throw DeskError.invalid("仅应用会话声明无效")
            }
        }
        // Even inactive preferences can seed the viewer's initial selection. Keep
        // the historical Hello range for peers that omit the optional refinement.
        for case let value? in [settings, preferredSettings, preferredHighRefreshSettings,
                               preferredHigherFrameRateSettings, maximumVideoSettings]
            where value.relayVideoKbpsV1 != nil {
            guard subMegabitVideoV1 == true else { throw DeskError.invalid("对端未声明低码率视频支持") }
            try value.validateControlValues()
        }
        try maximumVideoSettings?.validateControlValues()
        if extendedVideoSettings == true, let preferredSettings { try preferredSettings.validateControlValues() }
        if highRefreshVideoSettings == true, let preferredHighRefreshSettings { try preferredHighRefreshSettings.validateControlValues() }
        guard extendedVideoSettings != true || (preferredSettings?.framesPerSecond ?? 0) <= 60,
              highRefreshVideoSettings != true || (preferredHighRefreshSettings?.framesPerSecond ?? 0) <= 60 else {
            throw DeskError.invalid("兼容画质字段的帧率不能超过 60 fps")
        }
        if higherFrameRateVideoV1 == true, let preferredHigherFrameRateSettings { try preferredHigherFrameRateSettings.validateControlValues() }
        if let relayNodeDigests,
           relayNodeDigests.count > RelayNodeNaming.maximumNodeDigests || !relayNodeDigests.allSatisfy(RelayNodeNaming.isEndpointDigest) {
            throw DeskError.invalid("远端中继节点摘要无效")
        }
        if let displays {
            try RemoteDisplayInfo.validateList(displays, selectedDisplayID: selectedDisplayID)
        } else if let selectedDisplayID, selectedDisplayID == 0 {
            throw DeskError.invalid("远端当前共享显示器标识无效")
        }
    }
}

public struct ControlStatus: Codable, Sendable {
    public let canControl: Bool

    public init(canControl: Bool) {
        self.canControl = canControl
    }
}

public struct RemoteInput: Codable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case move, drag, down, up, scroll, magnify, rotate, smartMagnify, keyDown, keyUp, flags, switchInputSource, toggleCapsLock
    }
    /// A trackpad-style gesture phase, numbered as CGScrollPhase / CGGesturePhase.
    public enum ScrollPhase: Int, Codable, Sendable {
        case began = 1, changed = 2, ended = 4, cancelled = 8, mayBegin = 128
    }
    /// The phase of system momentum after a gesture, numbered as CGMomentumScrollPhase.
    public enum MomentumPhase: Int, Codable, Sendable {
        case began = 1, changed = 2, ended = 3
    }
    public static let maximumLineDelta = 250.0
    public static let maximumPointerDelta = 10_000.0
    public static let maximumButtonNumber = 31
    public static let maximumMagnification = 10.0
    public static let maximumRotation = 3_600.0
    public var kind: Kind
    public var x: Double = 0
    public var y: Double = 0
    public var button: Int = 0
    public var keyCode: UInt16 = 0
    public var flags: UInt64 = 0
    public var deltaX: Double = 0
    public var deltaY: Double = 0
    public var clicks: Int = 1
    public var isRepeat: Bool = false
    /// Only after negotiating remoteApplication, while a non-desktop source is active.
    public var applicationEpoch: UUID?
    /// Committed local input only, never preedit text. Requires capability 30 and a single window.
    public var applicationText: String?
    public static let maximumApplicationTextUnits = 20
    public var independentCapsLock: Bool?
    // Scroll detail for hosts that apply it; older hosts ignore it and inject deltaX/deltaY as pixels.
    // A wheel without precise deltas sends its line deltas; a trackpad or similar device sends its phases.
    public var lineDeltaX: Double?
    public var lineDeltaY: Double?
    public var scrollPhase: ScrollPhase?
    public var momentumPhase: MomentumPhase?
    // Relative pointer motion in remote display points for move/drag events; older hosts ignore it.
    public var pointerDeltaX: Double?
    public var pointerDeltaY: Double?
    // Monotonic per-session sequence for pointer events, guarding causal order across UDP and TCP paths.
    public var pointerSequence: UInt64?
    // True when the viewer locked cursor association and the host should advance/anchor its virtual cursor.
    public var relativeMouse: Bool?
    // Trackpad pinch magnification, rotation degrees, and gesture phase (sent only when trackpadGesturesV1 is negotiated).
    public var magnification: Double?
    public var rotation: Double?
    public var gesturePhase: ScrollPhase?
    // Only after negotiating reliableInputV1: the order of inputs that may arrive on the datagram or the control path.
    public var reliableSequence: UInt64?
    /// Preserved on TLS handoff so an old click cannot target a new display.
    public var inputStreamV1: CursorStreamBinding?

    public init(kind: Kind) { self.kind = kind }

    public var isContinuousPhasedScroll: Bool {
        guard kind == .scroll, lineDeltaX == nil, lineDeltaY == nil else { return false }
        return (scrollPhase == .changed && momentumPhase == nil)
            || (scrollPhase == nil && momentumPhase == .changed)
    }

    public func accumulatingScrollDelta(from earlier: RemoteInput) -> RemoteInput? {
        guard isContinuousPhasedScroll, earlier.isContinuousPhasedScroll,
              scrollPhase == earlier.scrollPhase,
              momentumPhase == earlier.momentumPhase,
              button == earlier.button,
              clicks == earlier.clicks,
              flags == earlier.flags,
              independentCapsLock == earlier.independentCapsLock,
              relativeMouse == earlier.relativeMouse,
              applicationEpoch == earlier.applicationEpoch else {
            return nil
        }
        if let prevSeq = earlier.pointerSequence, let nextSeq = pointerSequence, nextSeq <= prevSeq {
            return nil
        }
        let dx = earlier.deltaX + deltaX
        let dy = earlier.deltaY + deltaY
        guard dx.isFinite, dy.isFinite, abs(dx) <= 3000, abs(dy) <= 3000 else {
            return nil
        }
        var merged = self
        merged.deltaX = dx
        merged.deltaY = dy
        return merged
    }

    public func accumulatingPointerDelta(from earlier: RemoteInput?) -> RemoteInput {
        guard let earlier,
              earlier.pointerDeltaX != nil || earlier.pointerDeltaY != nil
              || pointerDeltaX != nil || pointerDeltaY != nil else {
            return self
        }
        var merged = self
        let limit = Self.maximumPointerDelta
        let dx = (earlier.pointerDeltaX ?? 0) + (pointerDeltaX ?? 0)
        let dy = (earlier.pointerDeltaY ?? 0) + (pointerDeltaY ?? 0)
        if dx.isFinite, dy.isFinite {
            merged.pointerDeltaX = min(limit, max(-limit, dx))
            merged.pointerDeltaY = min(limit, max(-limit, dy))
        }
        return merged
    }

    public func validate() throws {
        guard x.isFinite, y.isFinite, (0...1).contains(x), (0...1).contains(y),
              (0...Self.maximumButtonNumber).contains(button), keyCode <= 127, (0...3).contains(clicks),
              deltaX.isFinite, deltaY.isFinite, abs(deltaX) <= 3000, abs(deltaY) <= 3000 else {
            throw DeskError.invalid("远端输入参数无效")
        }
        if let applicationText {
            guard kind == .keyDown, keyCode == 0, flags == 0, !isRepeat, independentCapsLock == nil,
                  applicationEpoch != nil, !applicationText.isEmpty,
                  applicationText.utf16.count <= Self.maximumApplicationTextUnits,
                  !applicationText.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
            else { throw DeskError.invalid("独立窗口输入无效") }
        }
        guard reliableSequence != 0,
              reliableSequence == nil || ![.move, .drag, .switchInputSource].contains(kind),
              inputStreamV1.map({ $0.codecEpoch > 0 && $0.transportEpoch > 0 }) ?? true
        else { throw DeskError.invalid("远端输入序号或画面标识无效") }
        let isPointerOrGestureKind = [.move, .drag, .down, .up, .scroll, .magnify, .rotate, .smartMagnify].contains(kind)
        if let pointerSequence {
            guard pointerSequence > 0, isPointerOrGestureKind else {
                throw DeskError.invalid("远端指针序号无效")
            }
        }
        let pointerDeltas = [pointerDeltaX, pointerDeltaY].compactMap { $0 }
        guard pointerDeltas.isEmpty || ([.move, .drag].contains(kind) && pointerDeltas.count == 2
                                        && pointerDeltas.allSatisfy { $0.isFinite && abs($0) <= Self.maximumPointerDelta }) else {
            throw DeskError.invalid("远端指针增量参数无效")
        }
        if let relativeMouse {
            guard isPointerOrGestureKind else {
                throw DeskError.invalid("相对鼠标参数无效")
            }
            if relativeMouse, kind == .move || kind == .drag {
                guard pointerDeltas.count == 2 else {
                    throw DeskError.invalid("相对鼠标移动缺少增量参数")
                }
            }
        }
        let lines = [lineDeltaX, lineDeltaY].compactMap { $0 }
        guard kind == .scroll || (lines.isEmpty && scrollPhase == nil && momentumPhase == nil),
              lines.isEmpty || (lines.count == 2 && scrollPhase == nil && momentumPhase == nil
                                && lines.allSatisfy { $0.isFinite && abs($0) <= Self.maximumLineDelta }) else {
            throw DeskError.invalid("远端滚动参数无效")
        }
        switch kind {
        case .magnify:
            guard rotation == nil,
                  let magnification, magnification.isFinite, abs(magnification) <= Self.maximumMagnification else {
                throw DeskError.invalid("远端缩放手势参数无效")
            }
        case .rotate:
            guard magnification == nil,
                  let rotation, rotation.isFinite, abs(rotation) <= Self.maximumRotation else {
                throw DeskError.invalid("远端旋转手势参数无效")
            }
        case .smartMagnify:
            guard magnification == nil, rotation == nil else {
                throw DeskError.invalid("远端智能缩放手势参数无效")
            }
        default:
            guard magnification == nil, rotation == nil, gesturePhase == nil else {
                throw DeskError.invalid("非手势事件不能携带触控板手势参数")
            }
        }
    }
}

// HEVC is sent only after the viewer asked for it in a stream settings request, so an older peer never receives it.
public enum VideoCodec: String, Codable, Sendable {
    case h264, hevc, av1

    public var displayName: String { self == .h264 ? "H.264" : rawValue.uppercased() }
}

public enum VideoChromaSubsampling: String, Codable, Equatable, Sendable {
    case yuv420, yuv444
}

public enum VideoColorSpace: String, Codable, Equatable, Sendable {
    case sRGB, displayP3
}

public struct VideoPacket: Sendable {
    // Local encoder feedback only. Never serialized or inferred from received data.
    public internal(set) var lumaMSE: Double?
    public let sequence: UInt32
    public let codec: VideoCodec
    // Parameter sets travel with keyframes only; HEVC adds a video parameter set that H.264 does not have.
    public let vps: Data
    public let sps: Data
    public let pps: Data
    public let avcc: Data
    // A scroll patch is only serialized by the negotiated media transport.
    // Leave avcc empty so it can never be mistaken for a movie sample or a NAL.
    let scrollPatch: ScreenScrollPatch?
    public var isScrollPatch: Bool { scrollPatch != nil }
    public var scrollDisplacement: Int { scrollPatch?.shift ?? 0 }
    public var payloadBytes: Int { scrollPatch?.byteCount ?? avcc.count }

    init(sequence: UInt32, scrollPatch: ScreenScrollPatch) {
        self.sequence = sequence
        codec = .hevc
        vps = Data()
        sps = Data()
        pps = Data()
        avcc = Data()
        self.scrollPatch = scrollPatch
    }

    public init(sequence: UInt32, sps: Data, pps: Data, avcc: Data) {
        self.init(sequence: sequence, codec: .h264, vps: Data(), sps: sps, pps: pps, avcc: avcc)
    }

    public init(sequence: UInt32, codec: VideoCodec, vps: Data, sps: Data, pps: Data, avcc: Data) {
        self.sequence = sequence
        self.codec = codec
        self.vps = vps
        self.sps = sps
        self.pps = pps
        self.avcc = avcc
        scrollPatch = nil
    }

    /// Every parameter set the codec needs to start decoding is present.
    public var hasParameterSets: Bool { !sps.isEmpty && (codec == .av1 || (!pps.isEmpty && (codec == .h264 || !vps.isEmpty))) }

    // An HEVC packet sets the top bit of the SPS length and adds a VPS length after the PPS length. Earlier
    // builds reject that length, so a misrouted HEVC packet fails instead of being decoded as H.264.
    private static let hevcFlag: UInt16 = 0x8000
    private static let av1Flag: UInt16 = 0x4000

    public func encode() throws -> Data {
        let overhead = codec == .hevc ? 12_299 : 8201
        guard vps.count <= 4096, sps.count <= 4096, pps.count <= 4096, codec == .hevc || vps.isEmpty, codec != .av1 || pps.isEmpty, !avcc.isEmpty,
              avcc.count < Wire.maximumMessageBytes - overhead else {
            throw DeskError.invalid("编码帧大小无效")
        }
        if codec == .av1 { _ = try AV1Video.validate(self) }
        var data = Data()
        data.put(sequence)
        let flag = codec == .hevc ? Self.hevcFlag : (codec == .av1 ? Self.av1Flag : 0)
        data.put(UInt16(sps.count) | flag)
        data.put(UInt16(pps.count))
        if codec == .hevc {
            data.put(UInt16(vps.count))
            data.append(vps)
        }
        data.append(sps)
        data.append(pps)
        data.append(avcc)
        return data
    }

    public static func decode(_ data: Data) throws -> VideoPacket {
        guard data.count < Wire.maximumMessageBytes else { throw DeskError.invalid("视频帧过大") }
        var reader = ByteReader(data)
        let sequence: UInt32 = try reader.take()
        let spsField: UInt16 = try reader.take()
        let ppsLength: UInt16 = try reader.take()
        let codec: VideoCodec
        switch spsField & (hevcFlag | av1Flag) {
        case 0: codec = .h264
        case hevcFlag: codec = .hevc
        case av1Flag: codec = .av1
        default: throw DeskError.invalid("视频编码标记无效")
        }
        let spsLength = spsField & ~(hevcFlag | av1Flag)
        let vpsLength: UInt16 = try codec == .hevc ? reader.take() : 0
        guard spsLength <= 4096, ppsLength <= 4096, vpsLength <= 4096,
              (codec == .av1 ? ppsLength == 0 : (spsLength == 0) == (ppsLength == 0)),
              codec != .hevc || (vpsLength == 0) == (spsLength == 0) else {
            throw DeskError.invalid("视频参数无效")
        }
        let vps = try reader.bytes(Int(vpsLength))
        let sps = try reader.bytes(Int(spsLength))
        let pps = try reader.bytes(Int(ppsLength))
        let avcc = try reader.bytes(reader.remaining)
        guard !avcc.isEmpty else { throw DeskError.invalid("空视频帧") }
        let packet = VideoPacket(sequence: sequence, codec: codec, vps: vps, sps: sps, pps: pps, avcc: avcc)
        if codec == .av1 {
            _ = try AV1Video.validate(packet)
            return packet
        }
        var nalReader = ByteReader(avcc)
        while nalReader.remaining > 0 {
            let length: UInt32 = try nalReader.take()
            guard length > 0, length <= nalReader.remaining else {
                throw DeskError.invalid(codec == .hevc ? "HEVC 数据损坏" : "H.264 数据损坏")
            }
            try nalReader.skip(Int(length))
        }
        return packet
    }
}

public struct ByteReader {
    private let data: Data
    private var offset = 0
    public var remaining: Int { data.count - offset }
    public init(_ data: Data) { self.data = data }

    public mutating func take<T: FixedWidthInteger>() throws -> T {
        let count = MemoryLayout<T>.size
        guard remaining >= count else { throw DeskError.invalid("消息被截断") }
        var value: T = 0
        let start = data.startIndex + offset
        for byte in data[start..<(start + count)] { value = (value << 8) | T(truncatingIfNeeded: byte) }
        offset += count
        return value
    }

    public mutating func bytes(_ count: Int) throws -> Data {
        guard count >= 0, remaining >= count else { throw DeskError.invalid("消息被截断") }
        defer { offset += count }
        let start = data.startIndex + offset
        return data[start..<(start + count)]
    }

    public mutating func skip(_ count: Int) throws {
        guard count >= 0, remaining >= count else { throw DeskError.invalid("消息被截断") }
        offset += count
    }
}

public extension Data {
    mutating func put<T: FixedWidthInteger>(_ value: T) {
        var big = value.bigEndian
        Swift.withUnsafeBytes(of: &big) { append(contentsOf: $0) }
    }
}
