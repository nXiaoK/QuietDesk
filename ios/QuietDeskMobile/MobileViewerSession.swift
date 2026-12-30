import Combine
import CoreGraphics
import CoreVideo
import Foundation
import Network
import QuietDeskCore
#if os(iOS)
import UIKit
#endif

/// Full viewer session state machine shared by the iOS/iPadOS SwiftUI app and macOS interop checks.
@MainActor
public final class MobileViewerSession: ObservableObject {
    public enum Phase: Equatable, Sendable {
        case idle
        case connecting(attempt: Int)
        case awaitingUnattendedPIN(incorrect: Bool)
        case connected
        case reconnecting(attempt: Int, secondsRemaining: Int, reason: String)
        case ended(reason: String)
    }

    public struct Target: Sendable {
        public let recordID: UUID?
        public let displayTitle: String
        public let host: String
        public let port: UInt16
        public let key: PairingKey?
        public let preferredSettings: StreamSettings?
        public let preferredChroma: VideoChromaSubsampling?
        public let udpEnabled: Bool
        public let autoReconnect: Bool
        public let handshakeTimeout: TimeInterval
        public let relay: RelayConnectionInfo?
        public let relayAccessKey: Data?
        public let relayCertificate: RelayNodeCertificate?
        public let relayLeafPin: RelayLeafPin?
        public let accountRelayID: String?
        public let relayPeerAssist: RelayPeerAssistMode
        public let accountDeviceID: UUID?
        public let applicationOnly: Bool

        public init(
            recordID: UUID? = nil,
            displayTitle: String,
            host: String,
            port: UInt16,
            key: PairingKey?,
            preferredSettings: StreamSettings? = nil,
            preferredChroma: VideoChromaSubsampling? = nil,
            udpEnabled: Bool = true,
            autoReconnect: Bool = true,
            handshakeTimeout: TimeInterval = 12,
            relay: RelayConnectionInfo? = nil,
            relayAccessKey: Data? = nil,
            relayCertificate: RelayNodeCertificate? = nil,
            relayLeafPin: RelayLeafPin? = nil,
            accountRelayID: String? = nil,
            relayPeerAssist: RelayPeerAssistMode = .automatic,
            accountDeviceID: UUID? = nil,
            applicationOnly: Bool = false
        ) {
            self.recordID = recordID
            self.displayTitle = displayTitle
            self.host = host
            self.port = port
            self.key = key
            self.preferredSettings = preferredSettings
            self.preferredChroma = preferredChroma
            self.udpEnabled = udpEnabled
            self.autoReconnect = autoReconnect
            self.handshakeTimeout = handshakeTimeout
            self.relay = relay
            self.relayAccessKey = relayAccessKey
            self.relayCertificate = relayCertificate
            self.relayLeafPin = relayLeafPin
            self.accountRelayID = accountRelayID
            self.relayPeerAssist = relayPeerAssist
            self.accountDeviceID = accountDeviceID
            self.applicationOnly = applicationOnly
        }
    }

    #if targetEnvironment(simulator)
    static let diagnosticEnvironment = DiagnosticExport.Environment.simulator
    #else
    static let diagnosticEnvironment = DiagnosticExport.Environment.unknown
    #endif
    var diagnosticExport: DiagnosticExportRecorder?
    var reportReason: ConnectionReportRecorder.Reason = .unknown
    var reportTraffic: TrafficTotals?

    private func finishReporting(_ reason: ConnectionReportRecorder.Reason) {
        diagnosticExport?.finishReporting(reason, traffic: reportTraffic)
        diagnosticExport = nil
        reportTraffic = nil
    }

    @Published public private(set) var phase: Phase = .idle {
        didSet {
            switch phase {
            case .idle:
                finishReporting(.local)
            case .connected:
                break
            case .connecting, .awaitingUnattendedPIN:
                diagnosticExport?.update { $0.state = .connecting }
            case .reconnecting:
                diagnosticExport?.update { $0.state = .reconnecting; $0.failure = $0.connectedMilliseconds == nil ? .connectionFailed : .interrupted }
            case .ended:
                diagnosticExport?.update {
                    $0.state = .ended
                    if $0.failure == nil && !diagnosticEndingLocally && !hostEndedExplicitly {
                        $0.failure = $0.connectedMilliseconds == nil ? .connectionFailed : .interrupted
                    }
                }
                finishReporting(diagnosticEndingLocally ? .local : hostEndedExplicitly ? .remote : reportReason)
            }
        }
    }
    func transition(to newPhase: Phase) { phase = newPhase }

    var diagnosticEndingLocally = false
    @Published public internal(set) var requestingConnectionApproval = false
    @Published public internal(set) var comparisonCode: String?
    @Published public internal(set) var comparisonConfirmed = false
    @Published public internal(set) var hostName: String = ""
    @Published public internal(set) var canControl: Bool = false
    @Published public internal(set) var videoWidth: Int = 1920
    @Published public internal(set) var videoHeight: Int = 1080
    @Published public internal(set) var appliedSettings: StreamSettings = .automaticLocalDefault
    @Published public internal(set) var appliedCodec: VideoCodec = .h264
    @Published public internal(set) var mediaPathLabel: String = "直连协商中"
    @Published public internal(set) var roundTripMilliseconds: Double?
    public internal(set) var decodedFrameCount: Int = 0
    @Published var hasDecodedVideo = false
    @Published var hasPresentedDesktop = false

    var diagnosticVideo: (width: Int, height: Int, codec: VideoCodec)?
    @Published public internal(set) var isPaused: Bool = false {
        didSet { if isPaused != oldValue { screenshotEpoch &+= 1 } }
    }
    @Published var isResuming = false

    // M-WP3 interactive input, cursor & peripheral state
    @Published public var touchMode: MobileTouchMode = .directTouch {
        didSet {
            if touchMode != oldValue {
                drivingVirtualMouse = false
                if let button = inputState.draggingButton { setMouseDown(false, button: button) }
            }
        }
    }
    @Published var compactViewing = false

    @Published public var viewOnly: Bool = false {
        didSet {
            if viewOnly {
                releaseAllInputs()
            }
            refreshCollaboration()
        }
    }
    @Published public var stickyModifiers = MobileStickyModifiers()
    @Published public internal(set) var cursorEnabled: Bool = false
    @Published public internal(set) var cursorImage: CursorImage?
    @Published public internal(set) var localCursorX: Double = 0.5
    @Published public internal(set) var localCursorY: Double = 0.5
    // An earlier host echo must not replace the origin of the next local drag delta.
    var drivingVirtualMouse = false
    @Published public internal(set) var supportsTypeText: Bool = false
    @Published var hostSupportsRelativeMouse = false
    public var supportsRelativeMouse: Bool { hostSupportsRelativeMouse && !remoteApplications.scoped }
    @Published public internal(set) var supportsTrackpadGestures: Bool = false
    @Published public internal(set) var supportsInputActions: Bool = false
    @Published public internal(set) var lastInputFeedback: String?
    @Published public internal(set) var lastTypeTextResult: TypeTextResult?
    @Published var typingNotice: String?
    lazy var textTransmission = MobileTextTransmission(
        report: { [weak self] message in self?.typingNotice = message },
        tapKey: { [weak self] code in
            guard let self, self.effectiveCanControl, let peer = self.inputPeer else { return }
            self.sendKeyEdge(code, down: true, flags: 0, peer: peer)
            self.sendKeyEdge(code, down: false, flags: 0, peer: peer)
        }
    )

    // Applied session capabilities and tool state
    @Published public internal(set) var supportsRemoteAudio: Bool = false
    @Published public internal(set) var remoteAudioEnabled: Bool = false
    @Published public internal(set) var remoteAudioPending: Bool = false
    @Published public internal(set) var remoteAudioError: String?
    @Published public internal(set) var supportsDisplaySwitching: Bool = false
    @Published public internal(set) var displays: [RemoteDisplayInfo] = []
    @Published public internal(set) var selectedDisplayID: UInt32?
    @Published public internal(set) var supportsHEVC: Bool = false
    @Published public internal(set) var supportsHEVC444: Bool = false
    @Published public internal(set) var appliedChroma: VideoChromaSubsampling = .yuv420
    @Published public internal(set) var supportsSessionEffects: Bool = false
    @Published public internal(set) var supportsSessionLock: Bool = false
    @Published public internal(set) var supportsDisplayDimming: Bool = false
    @Published public internal(set) var builtInDisplayDimmable: Bool = false
    @Published public internal(set) var sessionEffects = SessionEffectsState()
    @Published public internal(set) var sessionEffectsError: String?
    @Published public internal(set) var supportsSessionUnlock: Bool = false
    @Published public internal(set) var remoteScreenLocked: Bool = false {
        didSet { if remoteScreenLocked != oldValue { screenshotEpoch &+= 1 } }
    }
    @Published public internal(set) var lastUnlockResult: SessionUnlockResult?
    public enum AutoUnlock: String, Sendable { case off, ask, direct }
    /// Whether a saved lock screen password unlocks this computer when a connection finds it locked.
    @Published public internal(set) var autoUnlock: AutoUnlock = .off
    /// True while the user is being asked whether to unlock with the saved password.
    @Published public var autoUnlockOffered = false
    /// True when the last failed unlock used the saved password, which is then probably out of date.
    @Published public internal(set) var savedUnlockPasswordRejected = false
    var autoUnlockRequestID: UUID?
    var autoUnlockKey: String? { gameKeyProfileID.map { "autoUnlock." + $0 } }
    @Published public internal(set) var supportsDesktopActions: Bool = false
    @Published public internal(set) var supportsShowDesktop: Bool = false
    @Published public internal(set) var supportsLockScreenAction: Bool = false
    @Published public internal(set) var supportsRestartSystem: Bool = false
    @Published public internal(set) var supportsShutDownSystem: Bool = false
    @Published public internal(set) var lastDesktopActionError: String?
    @Published public internal(set) var hostPlatform: String?
    @Published public internal(set) var supportsClipboardSync: Bool = false
    @Published public internal(set) var remoteClipboardManifest: ClipboardManifest?
    @Published public internal(set) var lastReceivedClipboardText: String?
    @Published public internal(set) var lastReceivedClipboardPNG: Data?
    @Published public internal(set) var pendingFileOffer: ClipboardFileOffer?
    @Published var fileReview: MobileFileReview?
    @Published var fileReviewFailure: String?
    var fileLookup: Task<Void, Never>?
    var fileAuthorization: UInt64 = 0
    @Published public internal(set) var savedFileURLs: [URL] = []
    @Published public internal(set) var clipboardStatusMessage: String?

    // Relay control and video may take different paths.
    @Published public internal(set) var usingRelayTransport: Bool = false
    @Published public internal(set) var relayPeerPathState: RelayPeerPathState = .relay

    @Published public internal(set) var accountLineLabel: String?
    @Published var relayBudgetWarning: String?
    @Published var accountRouteSelectionReason: DiagnosticRoute.SelectionReason?
    var accountRequiresProxy = false

    @Published public internal(set) var awaitingIDConfirmation = false
    @Published public internal(set) var needsIDCode = false
    @Published var savedIDRecordID: UUID?

    public internal(set) var idAddress: AccountAddress?
    var existingIDRecord: UUID? { target?.recordID }
    var gameKeyProfileID: String? {
        guard let target else { return nil }
        return target.recordID?.uuidString ?? target.accountDeviceID?.uuidString ?? "\(target.host):\(target.port)"
    }

    public let mailbox = LatestMobileFrameMailbox()
    let store: MobileDeviceStore?
    let portMappingTraffic: PortMappingTraffic?
    let account: MobileAccountManager?
    let relayStore: MobileRelayStore?
    var accountObservation: AnyCancellable?
    var accountTask: Task<Void, Never>?
    var activeAccountRoute: MobileAccountRoute?
    var selectedRelayNode: MobileRelaySelection?
    var restoreRelayNode: MobileRelaySelection?
    @Published var relaySwitchAllowed = false
    var nextAccountLinePathProbe: TimeInterval = 0
    var usageProbe: Task<Void, Never>?
    @Published var exchangeUsage: AccountExchangeRelay.Usage?

    var accountSessionStartedAt: Int64?
    var sessionMembership: MobileAccountMembership?
    var idSecret: String?
    var idSessionStarting = false
    var accountTargetID: UUID?
    var accountSessionPreviouslyEstablished = false
    var knownAccountRevocations: [UUID: Int64] = [:]
    let audioPlayer: MobileAudioPlayer
    let clipboardBaseDirectory: URL?
    var clipboardCoordinator: MobileClipboardCoordinator?
    var effectsMemory = SessionEffectsMemory() {
        didSet {
            guard effectsMemory.remembered != oldValue.remembered, let key = effectsMemoryKey else { return }
            if effectsMemory.connectionState == nil { UserDefaults.standard.removeObject(forKey: key) }
            else if let data = try? JSONEncoder().encode(effectsMemory.remembered) { UserDefaults.standard.set(data, forKey: key) }
        }
    }
    /// Effects are remembered per controlled device, so one computer's privacy screen does not follow to another.
    var effectsMemoryKey: String? { gameKeyProfileID.map { "rememberedSessionEffects." + $0 } }
    var pendingAudioRequestID: UUID?
    var pendingDisplayRequestID: UUID?
    var screenshotEpoch: UInt64 = 0
    var relayBridge: RelayViewerBridge?
    var directProxy: OutboundProxy?
    var activeDialHost: String = ""
    var activeDialPort: UInt16 = 0
    var forceRelayNextAttempt = false
    var networkMonitor: NWPathMonitor?
    var lastNetworkSignature: String?

    var target: Target?
    // Retain a host-enforced restriction across a manual retry or an alternate account route.
    var requiresApplicationOnly = false
    var sessionPairingKey: PairingKey?
    var approvalTask: Task<Void, Never>?
    var pendingApprovedConnection: ApprovedConnectionCredential?
    var nearbySession: MobileNearbySession?
    var openFilesWhenReady = false
    var attemptGeneration: UInt64 = 0
    var controlPeer: Peer?
    var extensions: AppleSessionExtensions?
    let collaboration = MobileCollaboration()
    #if os(iOS)
    let terminal = MobileTerminal()
    var canUseTerminal: Bool {
        effectiveCanControl && assistanceInput == nil && hostPlatform == "macos" &&
            extensions?.capabilities?.negotiated.contains(.interactiveTerminal) == true &&
            sessionTools.snapshot?.permissions.contains([.view, .input]) == true
    }
    let pushToTalk: MobilePushToTalk
    private var talkObservation: AnyCancellable?
    #endif
    private var collaborationObservation: AnyCancellable?
    var collaborationGeometry: VideoStreamState?
    var presentedFrame: (width: Int, height: Int, stream: MediaStreamID)?
    var declaredCollaborationCanvas: UInt32? { collaborationGeometry?.canvasGeneration }
    var newestCanvas: UInt32 = 0
    var newestCanvasBinding: CursorStreamBinding?
    let sessionTools = ViewerSessionTools()
    let remoteApplications = RemoteApplicationViewer()
    @Published var awaitingCapabilityOffer = false
    private var toolsObservation: AnyCancellable?
    var queuedQualityPresetID: String?
    var mediaSession: MediaSession?
    var decoder = VideoDecoder()
    @Published var tuning: VideoTuningSession?
    @Published var videoOptions: MobileVideoOptions?
    @Published var codecPreference = MobileCodecPreference()
    var relayQuality: MobileRelayQuality?
    var committedVideoPath: MediaSession.DiagnosticVideoPath = .preparing
    var committedVideoStream: MediaStreamID?
    var relayVideo: MobileRelayVideo {
        .init(path: committedVideoPath, peer: relayPeerPathState, privateLAN: relayBridge?.isDirectPrivateLAN == true)
    }
    public var desiredSettings: StreamSettings { relayQuality?.policy.preferred ?? tuning?.desired ?? appliedSettings }
    public var desiredCodec: VideoCodec { tuning?.desiredCodec ?? appliedCodec }
    public var desiredChroma: VideoChromaSubsampling { tuning?.desiredChroma ?? appliedChroma }
    var cursorState = CursorPresentationState()
    var pendingCursorRequestID: UUID?
    var cursorRequested = false
    var hostSupportsIndependentCursor = false

    var inputState = MobileViewerInputState()
    var backoff = RetryBackoff()
    var reconnectTask: Task<Void, Never>?
    var connectedAtUptime: TimeInterval?
    var hostSupportsPause = false
    var pauseTransmission = SessionPauseTransmission()
    var pauseDeadline: Task<Void, Never>?
    var freshFrameAfter: TimeInterval?
    var needsReconnectFrame = false
    @Published public internal(set) var hostSupportsLiveSettings = false
    var hostEndReason: String?
    var hostEndedExplicitly: Bool { hostEndReason != nil }
    var hostUpdateRestartStartedAt: TimeInterval?
    @Published var isBackgrounded = false
    /// The system picture-in-picture window is showing this session outside the app.
    public var pictureFloating = false
    var deferredReconnectReason: String?

    public init(
        store: MobileDeviceStore? = nil,
        portMappingTraffic: PortMappingTraffic? = nil,
        enableHardwareAudioOutput: Bool = true,
        clipboardBaseDirectory: URL? = nil,
        account: MobileAccountManager? = nil,
        relayStore: MobileRelayStore? = nil
    ) {
        self.store = store
        self.portMappingTraffic = portMappingTraffic
        self.account = account
        self.relayStore = relayStore
        self.audioPlayer = MobileAudioPlayer(enableHardwareOutput: enableHardwareAudioOutput)
        #if os(iOS)
        pushToTalk = MobilePushToTalk(enableHardwareOutput: enableHardwareAudioOutput)
        #endif
        self.clipboardBaseDirectory = clipboardBaseDirectory
        collaborationObservation = collaboration.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
        #if os(iOS)
        talkObservation = pushToTalk.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
        collaboration.onAudioEffect = { [weak self] effect in
            guard let self else { return }
            self.pushToTalk.receive(effect) { [weak self] in self?.collaboration.expire() }
        }
        #endif
        toolsObservation = sessionTools.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
    }

    public var decodedAudioChunks: Int {
        audioPlayer.decodedChunks
    }

    var assistanceInput: (() -> Peer?)?

    /// A sentence about the host lock that the session view shows once, such as the state found after an unconfirmed lock.
    @Published public internal(set) var lockReport: String?
    var exitLock: (id: UUID, report: (String?) -> Void, timeout: Task<Void, Never>)?
    /// Set while "lock on disconnect" is on and no disconnect has confirmed the lock yet.
    var lockUnconfirmedKey: String? { gameKeyProfileID.map { "lockOnDisconnectUnconfirmed." + $0 } }

    @Published var cellularPath = false

}
