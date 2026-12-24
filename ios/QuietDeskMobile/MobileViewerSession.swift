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
    private var diagnosticExport: DiagnosticExportRecorder?
    private var reportReason: ConnectionReportRecorder.Reason = .unknown
    private var reportTraffic: TrafficTotals?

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
    private var diagnosticEndingLocally = false
    @Published public private(set) var requestingConnectionApproval = false
    @Published public private(set) var comparisonCode: String?
    @Published public private(set) var comparisonConfirmed = false
    @Published public private(set) var hostName: String = ""
    @Published public private(set) var canControl: Bool = false
    @Published public private(set) var videoWidth: Int = 1920
    @Published public private(set) var videoHeight: Int = 1080
    @Published public private(set) var appliedSettings: StreamSettings = .automaticLocalDefault
    @Published public private(set) var appliedCodec: VideoCodec = .h264
    @Published public private(set) var mediaPathLabel: String = "直连协商中"
    @Published public private(set) var roundTripMilliseconds: Double?
    public private(set) var decodedFrameCount: Int = 0
    @Published private(set) var hasDecodedVideo = false
    @Published private(set) var hasPresentedDesktop = false

    func presentedFirstPicture(connection: UInt64) {
        guard phase == .connected, !hasPresentedDesktop, connection == mailbox.activeConnectionToken else { return }
        hasPresentedDesktop = true
        refreshCollaboration()
        if assistanceInput == nil { offerAutoUnlockIfLocked() }
    }
    private var diagnosticVideo: (width: Int, height: Int, codec: VideoCodec)?
    @Published public private(set) var isPaused: Bool = false {
        didSet { if isPaused != oldValue { screenshotEpoch &+= 1 } }
    }
    @Published private(set) var isResuming = false

    // M-WP3 interactive input, cursor & peripheral state
    @Published public var touchMode: MobileTouchMode = .directTouch {
        didSet {
            if touchMode != oldValue {
                drivingVirtualMouse = false
                if let button = isDraggingButton { setMouseDown(false, button: button) }
            }
        }
    }
    @Published private(set) var compactViewing = false

    func setCompactViewing(_ compact: Bool) {
        guard compact != compactViewing, !compact || (phase == .connected && hasPresentedDesktop) else { return }
        releaseAllInputs()
        if compact {
            screenshotEpoch &+= 1
            collaboration.select(.mouse)
            #if os(iOS)
            pushToTalk.release()
            #endif
        }
        compactViewing = compact
        refreshCollaboration()
    }

    @Published public var viewOnly: Bool = false {
        didSet {
            if viewOnly {
                releaseAllInputs()
            }
            refreshCollaboration()
        }
    }
    @Published public var stickyModifiers = MobileStickyModifiers()
    @Published public private(set) var cursorEnabled: Bool = false
    @Published public private(set) var cursorImage: CursorImage?
    @Published public private(set) var localCursorX: Double = 0.5
    @Published public private(set) var localCursorY: Double = 0.5
    // An earlier host echo must not replace the origin of the next local drag delta.
    var drivingVirtualMouse = false
    @Published public private(set) var supportsTypeText: Bool = false
    @Published private var hostSupportsRelativeMouse = false
    public var supportsRelativeMouse: Bool { hostSupportsRelativeMouse && !remoteApplications.scoped }
    @Published public private(set) var supportsTrackpadGestures: Bool = false
    @Published public private(set) var supportsInputActions: Bool = false
    @Published public private(set) var lastInputFeedback: String?
    @Published public private(set) var lastTypeTextResult: TypeTextResult?
    @Published private(set) var typingNotice: String?
    private lazy var textTransmission = MobileTextTransmission(
        report: { [weak self] message in self?.typingNotice = message },
        tapKey: { [weak self] code in
            guard let self, self.effectiveCanControl, let peer = self.inputPeer else { return }
            self.sendKeyEdge(code, down: true, flags: 0, peer: peer)
            self.sendKeyEdge(code, down: false, flags: 0, peer: peer)
        }
    )

    // M-WP4 audio, displays, quality, effects, unlock, desktop actions & on-demand clipboard/files
    @Published public private(set) var supportsRemoteAudio: Bool = false
    @Published public private(set) var remoteAudioEnabled: Bool = false
    @Published public private(set) var remoteAudioPending: Bool = false
    @Published public private(set) var remoteAudioError: String?
    @Published public private(set) var supportsDisplaySwitching: Bool = false
    @Published public private(set) var displays: [RemoteDisplayInfo] = []
    @Published public private(set) var selectedDisplayID: UInt32?
    @Published public private(set) var supportsHEVC: Bool = false
    @Published public private(set) var supportsHEVC444: Bool = false
    @Published public private(set) var appliedChroma: VideoChromaSubsampling = .yuv420
    @Published public private(set) var supportsSessionEffects: Bool = false
    @Published public private(set) var supportsSessionLock: Bool = false
    @Published public private(set) var supportsDisplayDimming: Bool = false
    @Published public private(set) var builtInDisplayDimmable: Bool = false
    @Published public private(set) var sessionEffects = SessionEffectsState()
    @Published public private(set) var sessionEffectsError: String?
    @Published public private(set) var supportsSessionUnlock: Bool = false
    @Published public private(set) var remoteScreenLocked: Bool = false
    @Published public private(set) var lastUnlockResult: SessionUnlockResult?
    public enum AutoUnlock: String, Sendable { case off, ask, direct }
    /// Whether a saved lock screen password unlocks this computer when a connection finds it locked.
    @Published public private(set) var autoUnlock: AutoUnlock = .off
    /// True while the user is being asked whether to unlock with the saved password.
    @Published public var autoUnlockOffered = false
    /// True when the last failed unlock used the saved password, which is then probably out of date.
    @Published public private(set) var savedUnlockPasswordRejected = false
    private var autoUnlockRequestID: UUID?
    private var autoUnlockKey: String? { gameKeyProfileID.map { "autoUnlock." + $0 } }
    @Published public private(set) var supportsDesktopActions: Bool = false
    @Published public private(set) var supportsShowDesktop: Bool = false
    @Published public private(set) var supportsLockScreenAction: Bool = false
    @Published public private(set) var supportsRestartSystem: Bool = false
    @Published public private(set) var supportsShutDownSystem: Bool = false
    @Published public private(set) var lastDesktopActionError: String?
    @Published public private(set) var hostPlatform: String?
    @Published public private(set) var supportsClipboardSync: Bool = false
    @Published public private(set) var remoteClipboardManifest: ClipboardManifest?
    @Published public private(set) var lastReceivedClipboardText: String?
    @Published public private(set) var lastReceivedClipboardPNG: Data?
    @Published public private(set) var pendingFileOffer: ClipboardFileOffer?
    @Published public private(set) var savedFileURLs: [URL] = []
    @Published public private(set) var clipboardStatusMessage: String?

    // M-WP5 self-hosted relay & QDP1 P2P hole-punching state
    @Published public private(set) var usingRelayTransport: Bool = false
    @Published public private(set) var relayPeerPathState: RelayPeerPathState = .relay

    // M-WP6 embedded Tailscale / Headscale state
    @Published public private(set) var activeTailnetBridge: MobileTailnetManager.OpenedBridge?
    @Published public private(set) var accountLineLabel: String?
    @Published private(set) var accountRouteSelectionReason: DiagnosticRoute.SelectionReason?
    private var accountRequiresProxy = false

    var accountRouteSelectionLabel: String? {
        switch accountRouteSelectionReason {
        case .accountPlan: "账号线路顺序"
        case .accountMeasuredQuality: "近期建连耗时与会话延迟"
        case .accountRecentFailure: "避开近期连接失败的线路"
        case .routeFallback: "已切换到可用备选线路"
        default: nil
        }
    }
    @Published public private(set) var awaitingIDConfirmation = false
    @Published public private(set) var needsIDCode = false
    @Published private var savedIDRecordID: UUID?

    public private(set) var idAddress: AccountAddress?
    var existingIDRecord: UUID? { target?.recordID }
    var gameKeyProfileID: String? {
        guard let target else { return nil }
        return target.recordID?.uuidString ?? target.accountDeviceID?.uuidString ?? "\(target.host):\(target.port)"
    }

    public let mailbox = LatestMobileFrameMailbox()
    private let store: MobileDeviceStore?
    private let tailnet: MobileTailnetManager?
    private let portMappingTraffic: PortMappingTraffic?
    private let account: MobileAccountManager?
    private let relayStore: MobileRelayStore?
    private var accountObservation: AnyCancellable?
    private var accountTask: Task<Void, Never>?
    private var activeAccountRoute: MobileAccountRoute?
    private var selectedRelayNode: String?
    private var restoreRelayNode: String?
    @Published private var relaySwitchAllowed = false
    private var nextAccountLinePathProbe: TimeInterval = 0
    @Published private var accountLinePath: AccountConnectionPath?

    var accountConnectionPathSummary: String? {
        guard let route = activeAccountRoute else { return nil }
        switch route.kind {
        case .lan, .publicDirect: return AccountConnectionPath.direct.title
        case .line: return accountLinePath?.title
        case .relay:
            if relayVideo.punched { return AccountConnectionPath.relay.summary(video: .p2p) }
            return AccountConnectionPath.relay.title
        }
    }

    var switchablePlatformNode: String? {
        guard phase == .connected, !remoteApplications.scoped, !isBackgrounded, teamDevice == nil, hostUpdateRestartStartedAt == nil,
              relaySwitchAllowed, let route = activeAccountRoute, route.offer == nil, route.credential.scope == .full,
              route.kind == .relay, accountTargetID == route.target.uuid,
              account?.snapshot?.allowsRelaySwitch(toDevice: route.target.uuid) == true else { return nil }
        return route.relayNode
    }

    func relayNodeOptions() async throws -> [AccountIDConnection.RelayNode] {
        guard let account, let device = accountTargetID, switchablePlatformNode != nil else { throw CancellationError() }
        return try await AccountIDConnection.relayNodes(for: device, through: account)
    }

    func switchPlatformRelay(to node: String, unattendedPIN: String) async throws {
        guard let account, let original = activeAccountRoute, let current = switchablePlatformNode,
              current != node, target != nil else { throw CancellationError() }
        let generation = attemptGeneration
        let route = try await account.openRoute(to: original.target.uuid, reuse: false, unattendedPIN: unattendedPIN,
            onProxy: { _ in }, requireProxy: accountRequiresProxy, selectedRelay: node)
        guard !Task.isCancelled, generation == attemptGeneration, activeAccountRoute === original,
              switchablePlatformNode == current, route.relayNode == node, route.target.nid == original.target.nid,
              route.membership == original.membership else {
            route.close()
            throw CancellationError()
        }
        if let scope = route.desktop?.proxyScope, !OutboundProxyRouting.required(scope) {
            route.close()
            throw OutboundProxy.Failure.configuration
        }
        releaseAllInputs()
        restoreRelayNode = current
        selectedRelayNode = node
        dialAttempt(attemptNumber: 1) {
            try account.validate(route)
            return route
        }
    }

    private func refreshAccountLinePath() {
        let now = SessionClock.uptime
        guard let route = activeAccountRoute, route.kind == .line, let account,
              now >= nextAccountLinePathProbe else { return }
        nextAccountLinePathProbe = now + 5
        Task { [weak self] in
            let path = await route.linePath(through: account)
            guard let self, activeAccountRoute === route else { return }
            if accountLinePath != path { accountLinePath = path }
        }
    }
    private var accountSessionStartedAt: Int64?
    private var teamDevice: AccountTeamDevice?
    private var sessionMembership: MobileAccountMembership?
    private var idSecret: String?
    private var idSessionStarting = false
    private var accountTargetID: UUID?
    private var accountSessionPreviouslyEstablished = false
    private var knownAccountRevocations: [UUID: Int64] = [:]
    private let audioPlayer: MobileAudioPlayer
    private let clipboardBaseDirectory: URL?
    private var clipboardCoordinator: MobileClipboardCoordinator?
    private var effectsMemory = SessionEffectsMemory() {
        didSet {
            guard effectsMemory.remembered != oldValue.remembered, let key = effectsMemoryKey else { return }
            if effectsMemory.connectionState == nil { UserDefaults.standard.removeObject(forKey: key) }
            else if let data = try? JSONEncoder().encode(effectsMemory.remembered) { UserDefaults.standard.set(data, forKey: key) }
        }
    }
    /// Effects are remembered per controlled device, so one computer's privacy screen does not follow to another.
    private var effectsMemoryKey: String? { gameKeyProfileID.map { "rememberedSessionEffects." + $0 } }
    private var pendingAudioRequestID: UUID?
    private var pendingDisplayRequestID: UUID?
    private var screenshotEpoch: UInt64 = 0
    private var managedScreenshotLocked = false
    private var lockedScreenshotStream: MediaStreamID?
    private var relayBridge: RelayViewerBridge?
    private var directProxy: OutboundProxy?
    private var activeDialHost: String = ""
    private var activeDialPort: UInt16 = 0
    private var forceRelayNextAttempt = false
    private var networkMonitor: NWPathMonitor?
    private var lastNetworkSignature: String?

    private var target: Target?
    // Retain a host-enforced restriction across a manual retry or an alternate account route.
    private(set) var requiresApplicationOnly = false
    private var sessionPairingKey: PairingKey?
    private var approvalTask: Task<Void, Never>?
    private var pendingApprovedConnection: ApprovedConnectionCredential?
    private var attemptGeneration: UInt64 = 0
    private var controlPeer: Peer?
    private var extensions: AppleSessionExtensions?
    let collaboration = MobileCollaboration()
    #if os(iOS)
    let terminal = MobileTerminal()
    var canUseTerminal: Bool {
        effectiveCanControl && assistanceInput == nil && teamDevice == nil && hostPlatform == "macos" &&
            extensions?.capabilities?.negotiated.contains(.interactiveTerminal) == true &&
            sessionTools.snapshot?.permissions.contains([.view, .input]) == true
    }
    let pushToTalk: MobilePushToTalk
    private var talkObservation: AnyCancellable?
    #endif
    private var collaborationObservation: AnyCancellable?
    private var collaborationGeometry: VideoStreamState?
    private var presentedFrame: (width: Int, height: Int, stream: MediaStreamID)?
    var declaredCollaborationCanvas: UInt32? { collaborationGeometry?.canvasGeneration }
    private var newestCanvas: UInt32 = 0
    private var newestCanvasBinding: CursorStreamBinding?
    let sessionTools = ViewerSessionTools()
    let remoteApplications = RemoteApplicationViewer()
    @Published private var awaitingCapabilityOffer = false
    private var toolsObservation: AnyCancellable?
    private var queuedQualityPresetID: String?
    private var mediaSession: MediaSession?
    private var decoder = VideoDecoder()
    private var tuning: VideoTuningSession?
    private var relayQuality: MobileRelayQuality?
    private var committedVideoPath: MediaSession.DiagnosticVideoPath = .preparing
    private var relayVideo: MobileRelayVideo {
        .init(path: committedVideoPath, peer: relayPeerPathState, privateLAN: relayBridge?.isDirectPrivateLAN == true)
    }
    public var desiredSettings: StreamSettings { relayQuality?.policy.preferred ?? tuning?.desired ?? appliedSettings }
    public var desiredCodec: VideoCodec { tuning?.desiredCodec ?? appliedCodec }
    public var desiredChroma: VideoChromaSubsampling { tuning?.desiredChroma ?? appliedChroma }
    private var cursorState = CursorPresentationState()
    private var pendingCursorRequestID: UUID?
    private var cursorRequested = false
    private var hostSupportsIndependentCursor = false
    private var pointerSequence: UInt64 = 0
    private var physicalModifierFlags: UInt64 = 0
    private var isDraggingButton: Int?

    private var backoff = RetryBackoff()
    private var reconnectTask: Task<Void, Never>?
    private var connectedAtUptime: TimeInterval?
    private var hostSupportsPause = false
    private var pauseTransmission = SessionPauseTransmission()
    private var pauseDeadline: Task<Void, Never>?
    private var freshFrameAfter: TimeInterval?
    private var needsReconnectFrame = false
    @Published public private(set) var hostSupportsLiveSettings = false
    private var hostEndReason: String?
    private var hostEndedExplicitly: Bool { hostEndReason != nil }
    private var hostUpdateRestartStartedAt: TimeInterval?
    @Published private var isBackgrounded = false
    /// The system picture-in-picture window is showing this session outside the app.
    public var pictureFloating = false
    private var deferredReconnectReason: String?

    public init(
        store: MobileDeviceStore? = nil,
        tailnet: MobileTailnetManager? = nil,
        portMappingTraffic: PortMappingTraffic? = nil,
        enableHardwareAudioOutput: Bool = true,
        clipboardBaseDirectory: URL? = nil,
        account: MobileAccountManager? = nil,
        relayStore: MobileRelayStore? = nil
    ) {
        self.store = store
        self.tailnet = tailnet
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

    private var assistanceInput: (() -> Peer?)?

    private var inputPeer: Peer? {
        if let assistanceInput { return assistanceInput() }
        return controlPeer
    }

    func configureAssistanceInput(_ transport: @escaping () -> Peer?) {
        assistanceInput = transport
        touchMode = .directTouch
    }

    func updateAssistanceInput(hello: Hello) {
        videoWidth = hello.width
        videoHeight = hello.height
        hostPlatform = hello.hostPlatform
    }

    func updateAssistanceFrame(width: Int, height: Int) {
        if videoWidth != width { videoWidth = width }
        if videoHeight != height { videoHeight = height }
        if phase != .connected { phase = .connected }
    }

    func updateAssistanceControl(_ allowed: Bool) {
        canControl = allowed
        if !allowed { releaseAllInputs() }
    }

    func clearAssistanceFrame() {
        phase = .idle
        mailbox.clear()
    }

    public var effectiveCanControl: Bool {
        #if os(iOS)
        guard assistanceInput != nil || hasPresentedDesktop else { return false }
        #endif
        return phase == .connected && !remoteApplications.blocksInput && canControl && permitsSessionOperation(.input) && !compactViewing && !viewOnly && !isPaused && !isResuming && !isBackgrounded
    }

    func permitsSessionOperation(_ permission: SessionPermission) -> Bool {
        guard !awaitingCapabilityOffer else { return false }
        if extensions?.capabilities?.negotiated.contains(.sessionPermissions) == true {
            return sessionTools.allows(permission)
        }
        return true
    }

    #if os(iOS)
    var screenshotContext: MobileScreenshotContext? {
        guard #available(iOS 17.4, *), assistanceInput == nil, hostPlatform == "macos",
              phase == .connected, !isPaused, !isResuming, !isBackgrounded, !remoteScreenLocked, !managedScreenshotLocked, pendingDisplayRequestID == nil, !remoteApplications.busy,
              tuning?.pending == nil, let permission = sessionTools.snapshot,
              permission.permissions.contains([.view, .screenshot]),
              let display = selectedDisplayID, let geometry = collaborationGeometry,
              let canvas = geometry.canvasGeneration, let stream = geometry.canvasBinding?.stream,
              stream != lockedScreenshotStream, let frame = presentedFrame, frame.stream == stream,
              frame.width == geometry.width, frame.height == geometry.height,
              geometry.width == videoWidth, geometry.height == videoHeight else { return nil }
        let connection = mailbox.activeConnectionToken
        guard mailbox.matches(connection: connection, stream: stream) else { return nil }
        return MobileScreenshotContext(connection: connection, epoch: screenshotEpoch, permission: permission,
                                       display: display, canvas: canvas, stream: stream,
                                       width: geometry.width, height: geometry.height)
    }
    #endif

    var usesWindowsKeyboard: Bool { hostPlatform == "windows" }

    private func didDecodeVideo(width: Int, height: Int, codec: VideoCodec, receivedAt: TimeInterval) {
        let sizeChanged = videoWidth != width || videoHeight != height
        if videoWidth != width { videoWidth = width }
        if videoHeight != height { videoHeight = height }
        if sizeChanged && (collaboration.canvas != 0 || presentedFrame != nil) { refreshCollaboration() }
        if appliedCodec != codec && (appliedCodec == .av1 || codec == .av1) { appliedCodec = codec }
        decodedFrameCount += 1
        if let threshold = freshFrameAfter, receivedAt >= threshold, let token = pauseTransmission.freshFrameToken,
           pauseTransmission.decodedFreshFrame(token: token) {
            needsReconnectFrame = false
            updatePauseState()
        }
        if decodedFrameCount == 1 { hasDecodedVideo = true }
        if diagnosticVideo == nil { diagnosticExport?.firstFrame() }
        if let prior = diagnosticVideo, prior.width == width, prior.height == height, prior.codec == codec { return }
        diagnosticVideo = (width, height, codec)
        diagnosticExport?.update(settings: appliedSettings) {
            $0.width = width
            $0.height = height
            $0.codec = codec
        }
    }

    public func start(_ target: Target) { start(target, idAddress: nil, secret: nil) }

    public func startID(_ target: Target, address: AccountAddress, secret: String? = nil) {
        start(target, idAddress: address, secret: secret)
    }

    func startTeam(_ target: Target, device: AccountTeamDevice) {
        start(target, idAddress: nil, secret: nil, team: device)
    }

    private func start(_ target: Target, idAddress: AccountAddress?, secret: String?, team: AccountTeamDevice? = nil) {
        stopInternal(reason: nil, resetTarget: true)
        self.idAddress = idAddress
        teamDevice = team
        sessionMembership = idAddress == nil ? nil : MobileAccountMembership(account?.snapshot)
        idSecret = secret
        self.target = target
        requiresApplicationOnly = target.applicationOnly
        self.sessionPairingKey = target.key
        let savedEffects = effectsMemoryKey.flatMap { UserDefaults.standard.data(forKey: $0) }
            .flatMap { try? JSONDecoder().decode(SessionEffectsState.self, from: $0) }
        effectsMemory = SessionEffectsMemory(remembered: savedEffects ?? SessionEffectsState())
        autoUnlock = autoUnlockKey.flatMap { UserDefaults.standard.string(forKey: $0) }.flatMap(AutoUnlock.init) ?? .off
        if autoUnlock != .off, gameKeyProfileID.flatMap(MobileUnlockPasswordStore.load) == nil { autoUnlock = .off }
        autoUnlockOffered = false
        self.hostName = target.displayTitle
        self.backoff.reset()
        lastTypeTextResult = nil
        typingNotice = nil
        self.decodedFrameCount = 0
        mailbox.beginUsage()
        if hasDecodedVideo { hasDecodedVideo = false }
        diagnosticVideo = nil
        self.hostEndReason = nil
        self.hostUpdateRestartStartedAt = nil
        self.deferredReconnectReason = nil
        self.forceRelayNextAttempt = false
        startNetworkMonitor()
        dialAttempt(attemptNumber: 1)
    }

    public func retryNow() {
        guard target != nil else { return }
        reconnectTask?.cancel()
        reconnectTask = nil
        deferredReconnectReason = nil
        dialAttempt(attemptNumber: max(1, backoff.attempt))
    }

    func submitUnattendedPIN(_ pin: String) {
        guard case .awaitingUnattendedPIN = phase else { return }
        dialAttempt(attemptNumber: max(1, backoff.attempt), unattendedPIN: pin)
    }

    /// True while an account connection is being set up and an enabled account line is not connected yet.
    public var accountLinesReconnecting: Bool {
        guard idAddress != nil || target?.accountDeviceID != nil, let lines = account?.snapshot?.lines else { return false }
        return lines.contains { $0.enabled && ($0.state == .starting || $0.state == .needsLogin || $0.state == .error
            || ($0.state == .running && !$0.message.isEmpty)) }
    }

    /// A sentence about the host lock that the session view shows once, such as the state found after an unconfirmed lock.
    @Published public private(set) var lockReport: String?
    private var exitLock: (id: UUID, report: (String?) -> Void, timeout: Task<Void, Never>)?
    /// Set while "lock on disconnect" is on and no disconnect has confirmed the lock yet.
    private var lockUnconfirmedKey: String? { gameKeyProfileID.map { "lockOnDisconnectUnconfirmed." + $0 } }

    /// Disconnects and tells `report` whether the host locked, when "lock on disconnect" is on; nil when it is off.
    /// The host locks by itself after the connection is gone, so the lock is asked for and acknowledged first.
    public func disconnectReportingLock(_ report: @escaping (String?) -> Void) {
        guard exitLock == nil else { return }
        guard phase == .connected, supportsSessionLock, sessionEffects.lockOnDisconnect else {
            disconnect()
            report(nil)
            return
        }
        let request = DesktopActionRequest(action: .lockScreen)
        guard effectiveCanControl, supportsDesktopAction(.lockScreen), let peer = controlPeer,
              let message = try? Wire.json(.desktopActionRequest, request) else {
            disconnect()
            report("已断开。被控端会在断开后自行锁屏，但此连接无法确认结果；下次连接时会显示它是否处于锁屏。")
            return
        }
        let timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.finishExitLock(id: request.id, "已断开。未收到被控端的锁屏回执，无法确认是否已锁屏；下次连接时会显示它是否处于锁屏。")
        }
        exitLock = (request.id, report, timeout)
        peer.send(message)
    }

    private func finishExitLock(id: UUID, _ message: String, confirmed: Bool = false) {
        guard let pending = exitLock, pending.id == id else { return }
        exitLock = nil
        pending.timeout.cancel()
        if confirmed, let key = lockUnconfirmedKey { UserDefaults.standard.removeObject(forKey: key) }
        disconnect()
        pending.report(message)
    }

    public func disconnect() {
        diagnosticEndingLocally = true
        stopInternal(reason: "已断开连接", resetTarget: true)
    }

    public func confirmConnectionComparisonCode() {
        guard requestingConnectionApproval, comparisonCode != nil else { return }
        comparisonConfirmed = true
        finishApprovedConnectionIfReady()
    }

    public func releaseAllInputs() {
        drivingVirtualMouse = false
        textTransmission.cancel()
        collaboration.releaseContact()
        stickyModifiers.clearAll()
        physicalModifierFlags = 0
        isDraggingButton = nil
        inputPeer?.send(Message(.releaseInput))
    }

    // MARK: - Pointer & Gesture Input (M-WP3)

    public func moveTrackpad(dxPoints: Double, dyPoints: Double, dtSeconds: Double, dragging: Bool) {
        guard effectiveCanControl else { return }
        let delta = MobileInputMapDelta(dxPoints: dxPoints, dyPoints: dyPoints, dtSeconds: dtSeconds)
        localCursorX = min(1.0, max(0.0, localCursorX + delta.normDX))
        localCursorY = min(1.0, max(0.0, localCursorY + delta.normDY))

        var input = RemoteInput(kind: dragging ? .drag : .move)
        input.x = localCursorX
        input.y = localCursorY
        input.button = isDraggingButton ?? 0
        input.flags = activeModifierFlags()
        input.pointerDeltaX = min(RemoteInput.maximumPointerDelta, max(-RemoteInput.maximumPointerDelta, delta.pixelDX))
        input.pointerDeltaY = min(RemoteInput.maximumPointerDelta, max(-RemoteInput.maximumPointerDelta, delta.pixelDY))
        dispatchPointer(input, flush: false)
    }

    public func moveDirectTouch(normX: Double, normY: Double, dragging: Bool) {
        guard effectiveCanControl else { return }
        localCursorX = min(1.0, max(0.0, normX))
        localCursorY = min(1.0, max(0.0, normY))
        var input = RemoteInput(kind: dragging ? .drag : .move)
        input.x = localCursorX
        input.y = localCursorY
        input.button = isDraggingButton ?? 0
        input.flags = activeModifierFlags()
        dispatchPointer(input, flush: false)
    }

    public func sendRelativeMouseDelta(dx: Double, dy: Double, dragging: Bool, pointerLocked: Bool = true) {
        guard effectiveCanControl else { return }
        let w = Double(max(320, videoWidth))
        let h = Double(max(240, videoHeight))
        localCursorX = min(1.0, max(0.0, localCursorX + dx / w))
        localCursorY = min(1.0, max(0.0, localCursorY + dy / h))

        var input = RemoteInput(kind: dragging ? .drag : .move)
        input.x = localCursorX
        input.y = localCursorY
        input.button = isDraggingButton ?? 0
        input.flags = activeModifierFlags()
        input.pointerDeltaX = min(RemoteInput.maximumPointerDelta, max(-RemoteInput.maximumPointerDelta, dx))
        input.pointerDeltaY = min(RemoteInput.maximumPointerDelta, max(-RemoteInput.maximumPointerDelta, dy))
        if supportsRelativeMouse && pointerLocked {
            input.relativeMouse = true
        }
        dispatchPointer(input, flush: false)
    }

    public func setMouseDown(_ down: Bool, button: Int = 0, normX: Double? = nil, normY: Double? = nil, clicks: Int = 1) {
        guard effectiveCanControl else { return }
        if let normX, let normY {
            localCursorX = min(1.0, max(0.0, normX))
            localCursorY = min(1.0, max(0.0, normY))
        }
        isDraggingButton = down ? button : nil
        var input = RemoteInput(kind: down ? .down : .up)
        input.x = localCursorX
        input.y = localCursorY
        input.button = min(RemoteInput.maximumButtonNumber, max(0, button))
        input.clicks = min(3, max(1, clicks))
        input.flags = activeModifierFlags()
        dispatchPointer(input, flush: true)
        if !down {
            stickyModifiers.consumeOneShot()
        }
    }

    public func click(button: Int = 0, clicks: Int = 1, normX: Double? = nil, normY: Double? = nil) {
        guard effectiveCanControl else { return }
        if let normX, let normY {
            moveDirectTouch(normX: normX, normY: normY, dragging: false)
        }
        setMouseDown(true, button: button, clicks: clicks)
        setMouseDown(false, button: button, clicks: clicks)
    }

    public func sendScroll(
        deltaX: Double,
        deltaY: Double,
        phase: RemoteInput.ScrollPhase? = nil,
        momentum: RemoteInput.MomentumPhase? = nil
    ) {
        guard effectiveCanControl else { return }
        var input = RemoteInput(kind: .scroll)
        input.x = localCursorX
        input.y = localCursorY
        input.deltaX = min(3000, max(-3000, deltaX))
        input.deltaY = min(3000, max(-3000, deltaY))
        input.flags = activeModifierFlags()
        input.scrollPhase = phase
        input.momentumPhase = momentum
        let isBoundary = phase == .began || phase == .ended || phase == .cancelled || momentum == .ended
        dispatchPointer(input, flush: isBoundary)
    }

    public func sendMagnify(magnification: Double, phase: RemoteInput.ScrollPhase) {
        guard effectiveCanControl, supportsTrackpadGestures else { return }
        var input = RemoteInput(kind: .magnify)
        input.x = localCursorX
        input.y = localCursorY
        input.magnification = min(RemoteInput.maximumMagnification, max(-RemoteInput.maximumMagnification, magnification))
        input.gesturePhase = phase
        dispatchPointer(input, flush: phase != .changed)
    }

    // MARK: - Keyboard & Text Typing (M-WP3)

    public func sendPhysicalKey(keyCode: UInt16, down: Bool, isRepeat: Bool = false, extraFlags: UInt64 = 0) {
        guard effectiveCanControl, let peer = inputPeer else { return }
        if keyCode == 57 { // Caps Lock
            if down && supportsInputActions {
                sendInputAction(.toggleCapsLock)
            }
            return
        }
        if let modBits = MobileKeyMap.modifierBits(for: keyCode) {
            if down {
                physicalModifierFlags |= modBits
            } else {
                physicalModifierFlags &= ~modBits
            }
            sendModifierFlags(keyCode: keyCode, flags: activeModifierFlags() | extraFlags, peer: peer)
            return
        }
        var input = RemoteInput(kind: down ? .keyDown : .keyUp)
        input.applicationEpoch = remoteApplications.selection?.epoch
        input.keyCode = keyCode
        input.isRepeat = down && isRepeat
        input.flags = activeModifierFlags() | extraFlags | MobileKeyMap.intrinsicFlags(for: keyCode)
        if (try? input.validate()) != nil, let msg = try? Wire.json(.input, input) {
            peer.send(msg)
        }
        if !down {
            stickyModifiers.consumeOneShot()
        }
    }

    func sendGameKey(_ code: UInt16, down: Bool) {
        guard effectiveCanControl, let peer = inputPeer else { return }
        sendKeyEdge(code, down: down, flags: 0, peer: peer)
    }

    private func sendKeyEdge(_ code: UInt16, down: Bool, flags: UInt64, peer: Peer) {
        var input = RemoteInput(kind: down ? .keyDown : .keyUp)
        input.applicationEpoch = remoteApplications.selection?.epoch
        input.keyCode = code
        input.flags = MobileKeyMap.intrinsicFlags(for: code) | flags
        if let message = try? Wire.json(.input, input) { peer.send(message) }
    }

    public func tapQuickKey(_ quickKey: MobileKeyMap.QuickKey) {
        tapKey(quickKey.keyCode, extraFlags: quickKey.extraFlags)
    }

    func tapKey(_ keyCode: UInt16, extraFlags: UInt64 = 0) {
        guard effectiveCanControl, let peer = inputPeer else { return }
        if textTransmission.busy {
            guard extraFlags == 0, activeModifierFlags() == 0, MobileKeyMap.modifierBits(for: keyCode) == nil else {
                typingNotice = "正在键入，快捷键未发送"
                return
            }
            textTransmission.enqueueEditingKey(keyCode)
            return
        }
        if let flags = MobileKeyMap.modifierBits(for: keyCode) {
            guard physicalModifierFlags & flags != flags else { return }
            sendModifierFlags(keyCode: keyCode, flags: physicalModifierFlags | flags, peer: peer)
            sendModifierFlags(keyCode: keyCode, flags: physicalModifierFlags, peer: peer)
            return
        }
        var synthetic: [(code: UInt16, flags: UInt64)] = []
        if usesWindowsKeyboard {
            let requested = activeModifierFlags() | extraFlags
            var sentFlags = physicalModifierFlags
            let modifiers: [(UInt16, UInt64)] = [
                (59, MobileKeyMap.flagControl), (56, MobileKeyMap.flagShift), (58, MobileKeyMap.flagOption), (54, 0x10)
            ]
            for (code, requestedBit) in modifiers {
                guard let flags = MobileKeyMap.modifierBits(for: code),
                      requested & requestedBit != 0, sentFlags & flags != flags else { continue }
                sentFlags |= flags
                synthetic.append((code, flags))
                sendModifierFlags(keyCode: code, flags: sentFlags, peer: peer)
            }
        }
        sendPhysicalKey(keyCode: keyCode, down: true, extraFlags: extraFlags)
        sendPhysicalKey(keyCode: keyCode, down: false, extraFlags: extraFlags)
        while let modifier = synthetic.popLast() {
            let flags = synthetic.reduce(physicalModifierFlags) { $0 | $1.flags }
            sendModifierFlags(keyCode: modifier.code, flags: flags, peer: peer)
        }
    }

    private func sendModifierFlags(keyCode: UInt16, flags: UInt64, peer: Peer) {
        var input = RemoteInput(kind: .flags)
        input.applicationEpoch = remoteApplications.selection?.epoch
        input.keyCode = keyCode
        input.flags = flags
        if let message = try? Wire.json(.input, input) { peer.send(message) }
    }

    var canSwitchInputSource: Bool {
        effectiveCanControl && supportsInputActions && remoteApplications.allowsInputSourceSwitch
    }

    public func sendInputAction(_ kind: RemoteInput.Kind) {
        guard effectiveCanControl, supportsInputActions, let peer = inputPeer else { return }
        guard (kind == .switchInputSource && canSwitchInputSource) || kind == .toggleCapsLock else { return }
        var input = RemoteInput(kind: kind)
        input.applicationEpoch = remoteApplications.selection?.epoch
        input.independentCapsLock = true
        if let msg = try? Wire.json(.input, input) {
            peer.send(msg)
        }
    }

    /// Routes local text commits without carrying shortcut modifiers into IME candidates.
    public func sendCommittedText(_ text: String, submitReturn: Bool = false, composed: Bool = false) {
        guard effectiveCanControl, !text.isEmpty, let peer = inputPeer else { return }

        if !composed, text.count == 1, let onlyChar = text.first, let (code, needsShift) = MobileKeyMap.asciiKey(for: onlyChar) {
            if stickyModifiers.hasNonShiftActive || !supportsTypeText {
                guard !textTransmission.busy else {
                    typingNotice = "正在键入，快捷键未发送"
                    return
                }
                let shiftFlag = needsShift ? MobileKeyMap.flagShift : 0
                tapKey(code, extraFlags: shiftFlag)
                if submitReturn {
                    tapKey(0x24)
                }
                return
            }
        }

        if supportsTypeText {
            do {
                try textTransmission.enqueue(text, submitReturn: submitReturn, peer: peer, hostPlatform: hostPlatform,
                                             applicationEpoch: remoteApplications.selection?.epoch)
                stickyModifiers.consumeOneShot()
            } catch { typingNotice = error.localizedDescription }
            return
        }

        guard text.allSatisfy({ MobileKeyMap.asciiKey(for: $0) != nil }) else {
            typingNotice = "远端旧版本仅支持 ASCII 键入，本次文字未发送"
            return
        }
        func sendAsciiKey(_ code: UInt16, flags: UInt64 = 0) {
            if composed {
                sendKeyEdge(code, down: true, flags: flags, peer: peer)
                sendKeyEdge(code, down: false, flags: flags, peer: peer)
            } else {
                tapKey(code, extraFlags: flags)
            }
        }
        for ch in text {
            guard let (code, needsShift) = MobileKeyMap.asciiKey(for: ch) else { continue }
            sendAsciiKey(code, flags: needsShift ? MobileKeyMap.flagShift : 0)
        }
        if submitReturn { sendAsciiKey(0x24) }
        if composed { stickyModifiers.consumeOneShot() }
    }

    public func sendSecurePassword(_ password: String, submitReturn: Bool) throws {
        guard effectiveCanControl, let peer = controlPeer else {
            throw DeskError.invalid("当前会话尚未就绪或处于仅观看模式")
        }
        if supportsTypeText {
            var req = try TypeTextRequest(text: password, submitReturn: submitReturn)
            req.applicationEpoch = remoteApplications.selection?.epoch
            try textTransmission.sendSecure(req, peer: peer, hostPlatform: hostPlatform)
            return
        }
        guard password.allSatisfy({ MobileKeyMap.asciiKey(for: $0) != nil }) else {
            throw DeskError.invalid("远端旧版本不支持直接键入非 ASCII 字符密码")
        }
        for ch in password {
            guard let (code, needsShift) = MobileKeyMap.asciiKey(for: ch) else { continue }
            let shiftFlag = needsShift ? MobileKeyMap.flagShift : 0
            tapKey(code, extraFlags: shiftFlag)
        }
        if submitReturn { tapKey(0x24) }
    }

    // MARK: - Audio, Displays, Quality, Effects, Unlock & Clipboard (M-WP4)

    public func setRemoteAudioEnabled(_ enabled: Bool) {
        guard phase == .connected, supportsRemoteAudio, let peer = controlPeer else { return }
        let reqID = UUID()
        pendingAudioRequestID = reqID
        remoteAudioPending = true
        remoteAudioError = nil
        if !enabled {
            audioPlayer.stop()
            remoteAudioEnabled = false
        }
        if let msg = try? RemoteAudioControl.request(id: reqID, enabled: enabled, redundantOpus: enabled ? true : nil).message() {
            peer.send(msg)
        }
    }

    public func selectDisplay(_ displayID: UInt32) {
        guard phase == .connected, !remoteApplications.scoped, supportsDisplaySwitching, selectedDisplayID != displayID, let peer = controlPeer else { return }
        releaseAllInputs()
        let reqID = UUID()
        screenshotEpoch &+= 1
        pendingDisplayRequestID = reqID
        refreshCollaboration()
        if let msg = try? DisplayControl.select(id: reqID, displayID: displayID).message() {
            peer.send(msg)
        }
    }

    public func chooseQuality(
        settings: StreamSettings,
        codec: VideoCodec? = nil,
        chroma: VideoChromaSubsampling? = nil,
        presetID: String? = nil
    ) throws {
        guard hostSupportsLiveSettings, let peer = controlPeer, var videoTuning = tuning, videoTuning.viewAllowed else { return }
        _ = try relayQuality?.policy.chooseManually(settings, now: SessionClock.now)
        try videoTuning.choose(relayQuality?.policy.settingsForRoute(settings) ?? settings)
        if let codec {
            if codec == .hevc && supportsHEVC && VideoDecoder.hardwareHEVCAvailable {
                videoTuning.chooseCodec(.hevc)
            } else {
                videoTuning.chooseCodec(.h264)
            }
        }
        if let chroma {
            if chroma == .yuv444 && supportsHEVC444 && VideoDecoder.hardwareHEVC444Available {
                videoTuning.chooseChromaSubsampling(.yuv444)
            } else {
                videoTuning.chooseChromaSubsampling(.yuv420)
            }
        }
        queuedQualityPresetID = presetID
        try sendNextQualityRequest(&videoTuning, via: peer)
        tuning = videoTuning
    }

    private func sendNextQualityRequest(_ videoTuning: inout VideoTuningSession, via peer: Peer) throws {
        try relayQuality?.policy.constrainNextRequest(&videoTuning)
        if let request = videoTuning.nextRequest() {
            try sendQualityRequest(request, via: peer)
        } else if videoTuning.pending == nil {
            queuedQualityPresetID = nil
        }
    }

    private func sendQualityRequest(_ request: StreamSettingsRequest, via peer: Peer) throws {
        var request = request
        if let capabilities = extensions?.capabilities {
            request.setPresetID(queuedQualityPresetID, using: capabilities)
        }
        queuedQualityPresetID = nil
        screenshotEpoch &+= 1
        peer.send(try Wire.json(.streamSettingsRequest, request))
    }

    public func setSessionEffects(_ next: SessionEffectsState) {
        guard !viewOnly, phase == .connected, supportsSessionEffects, let peer = controlPeer else { return }
        sessionEffectsError = nil
        let sanitized = SessionEffectsState(
            muted: next.muted,
            privacy: next.privacy,
            lockOnDisconnect: supportsSessionLock ? next.lockOnDisconnect : false,
            dimBuiltInDisplay: (supportsDisplayDimming && builtInDisplayDimmable) ? next.dimBuiltInDisplay : false
        )
        let req = SessionEffectsRequest(state: sanitized)
        effectsMemory.requested(req, from: sessionEffects)
        if let msg = try? Wire.json(.sessionEffectsRequest, req) {
            peer.send(msg)
        }
    }

    public func unlockRemoteScreen(password: String) throws {
        try sendUnlock(password: password, saved: false)
    }

    private func sendUnlock(password: String, saved: Bool) throws {
        guard phase == .connected, !remoteApplications.scoped, supportsSessionUnlock, effectiveCanControl, let peer = controlPeer else {
            throw DeskError.invalid("当前连接不支持远端锁屏解锁或尚未开放控制权限")
        }
        let req = try SessionUnlockRequest(password: password)
        autoUnlockRequestID = saved ? req.id : nil
        peer.send(try Wire.json(.sessionUnlockRequest, req))
    }

    /// Saves `password` for this computer and switches automatic unlocking on; `direct` skips the question.
    public func enableAutoUnlock(password: String, direct: Bool) throws {
        guard let device = gameKeyProfileID, let key = autoUnlockKey else { throw DeskError.invalid("此连接无法保存锁屏密码") }
        try MobileUnlockPasswordStore.save(password, for: device)
        autoUnlock = direct ? .direct : .ask
        UserDefaults.standard.set(autoUnlock.rawValue, forKey: key)
        savedUnlockPasswordRejected = false
    }

    /// Keeps the saved password and changes only whether the user is asked first.
    public func setAutoUnlockDirect(_ direct: Bool) {
        guard autoUnlock != .off, let key = autoUnlockKey else { return }
        autoUnlock = direct ? .direct : .ask
        UserDefaults.standard.set(autoUnlock.rawValue, forKey: key)
    }

    public func disableAutoUnlock() {
        if let device = gameKeyProfileID { MobileUnlockPasswordStore.remove(for: device) }
        if let key = autoUnlockKey { UserDefaults.standard.removeObject(forKey: key) }
        autoUnlock = .off
        autoUnlockOffered = false
    }

    /// Types the saved password on the locked computer.
    public func unlockWithSavedPassword() {
        autoUnlockOffered = false
        guard let password = gameKeyProfileID.flatMap(MobileUnlockPasswordStore.load) else { return }
        try? sendUnlock(password: password, saved: true)
    }

    private func offerAutoUnlockIfLocked() {
        guard !viewOnly, remoteScreenLocked, supportsSessionUnlock, canControl, autoUnlock != .off else { return }
        if autoUnlock == .direct { unlockWithSavedPassword() } else { autoUnlockOffered = true }
    }

    public func supportsDesktopAction(_ action: RemoteDesktopAction) -> Bool {
        guard !remoteApplications.scoped, supportsDesktopActions else { return false }
        switch action {
        case .previousSpace, .nextSpace, .missionControl: return true
        case .showDesktop: return supportsShowDesktop
        case .lockScreen: return supportsLockScreenAction
        case .restartSystem: return supportsRestartSystem
        case .shutDownSystem: return supportsShutDownSystem
        }
    }

    public var supportsAnySystemQuickAction: Bool {
        !remoteApplications.scoped && (supportsLockScreenAction || supportsRestartSystem || supportsShutDownSystem)
    }

    @discardableResult
    public func sendDesktopAction(_ action: RemoteDesktopAction) -> Bool {
        guard effectiveCanControl, let peer = controlPeer,
              supportsDesktopAction(action) else { return false }
        let req = DesktopActionRequest(action: action)
        guard let msg = try? Wire.json(.desktopActionRequest, req) else { return false }
        lastDesktopActionError = nil
        peer.send(msg)
        return true
    }

    public func pushClipboardText(_ text: String) {
        guard permitsSessionOperation(.clipboardToHost) else { return }
        clipboardCoordinator?.pushText(text)
    }

    public func pushClipboardPNG(_ pngData: Data) {
        guard permitsSessionOperation(.clipboardToHost) else { return }
        clipboardCoordinator?.pushPNG(pngData)
    }

    public func pullRemoteClipboard() {
        guard permitsSessionOperation(.clipboardToViewer) else { return }
        clipboardCoordinator?.pullRemoteClipboard()
    }

    public func sendFiles(_ urls: [URL]) {
        guard permitsSessionOperation(.filesToHost) else { return }
        clipboardCoordinator?.sendFiles(urls)
    }

    func sendFiles(_ files: MobileOutgoingFiles, connection: UInt64) {
        guard phase == .connected, mailbox.activeConnectionToken == connection,
              let clipboardCoordinator else {
            clipboardStatusMessage = "连接已更改，未发送文件，请重新选择"
            return
        }
        clipboardCoordinator.sendFiles(files, permits: permitsSessionOperation) { [weak self] success in
            guard !success else { return }
            Task { @MainActor [weak self] in
                guard let self, self.mailbox.activeConnectionToken == connection else { return }
                self.clipboardStatusMessage = self.permitsSessionOperation(.filesToHost)
                    ? "文件发送未完成，请检查连接和对端接收状态" : "对端未授权发送文件"
            }
        }
    }

    public func respondToFileOffer(accept: Bool) {
        guard let offer = pendingFileOffer else { return }
        pendingFileOffer = nil
        clipboardCoordinator?.respondToFileOffer(id: offer.id, accept: accept && permitsSessionOperation(.filesToViewer))
    }

    private func activeModifierFlags() -> UInt64 {
        var stickyFlags = stickyModifiers.macFlags
        if usesWindowsKeyboard && stickyModifiers.command.isActive {
            // Right Command carries the explicit Windows key regardless of the host's Command-as-Control setting.
            stickyFlags = (stickyFlags & ~0x08) | 0x10
        }
        return physicalModifierFlags | stickyFlags
    }

    private func MobileInputMapDelta(dxPoints: Double, dyPoints: Double, dtSeconds: Double) -> (normDX: Double, normDY: Double, pixelDX: Double, pixelDY: Double) {
        MobileKeyMap.trackpadDelta(
            dxPoints: dxPoints,
            dyPoints: dyPoints,
            dtSeconds: dtSeconds,
            remoteWidth: videoWidth,
            remoteHeight: videoHeight
        )
    }

    private func dispatchPointer(_ base: RemoteInput, flush: Bool) {
        guard let peer = inputPeer else { return }
        pointerSequence &+= 1
        var input = base
        input.applicationEpoch = remoteApplications.selection?.epoch
        input.pointerSequence = pointerSequence
        guard (try? input.validate()) != nil else { return }

        if !flush,
           (input.kind == .move || input.kind == .drag || input.kind == .scroll),
           mediaSession?.sendInteractiveInput(input) == true {
            return
        }
        if let msg = try? Wire.json(.input, input) {
            peer.send(msg)
        }
    }

    private func refreshCollaboration(allowListening: Bool = true) {
        var local: SessionPermission = compactViewing ? [.view] : [.view, .annotate]
        if effectiveCanControl { local.formUnion([.input, .pen, .touch]) }
        #if os(iOS)
        if phase == .connected && !isBackgrounded {
            if !compactViewing { local.insert(.talkToHost) }
            if pushToTalk.listening && allowListening { local.insert(.talkToViewer) }
        }
        #endif
        var canvas: UInt32 = 0
        if pendingDisplayRequestID == nil, let geometry = collaborationGeometry, let frame = presentedFrame,
           frame.stream == geometry.canvasBinding?.stream, frame.width == geometry.width,
           frame.height == geometry.height, frame.width == videoWidth, frame.height == videoHeight {
            remoteApplications.presented()
            canvas = geometry.canvasGeneration ?? 0
        }
        collaboration.configure(snapshot: sessionTools.snapshot, available: local, canvas: canvas)
        #if os(iOS)
        if terminal.running && !canUseTerminal { terminal.stop() }
        pushToTalk.synchronize()
        #endif
    }

    #if os(iOS)
    func toggleCollaborationListening() {
        pushToTalk.listening.toggle()
        refreshCollaboration()
    }
    #endif

    func presentedCollaborationFrame(width: Int, height: Int, stream: MediaStreamID?) {
        if let stream {
            if let frame = presentedFrame, frame.stream == stream, frame.width == width, frame.height == height { return }
            objectWillChange.send()
            presentedFrame = (width, height, stream)
        } else {
            guard presentedFrame != nil else { return }
            objectWillChange.send()
            presentedFrame = nil
        }
        refreshCollaboration()
    }

    private func updateCollaborationGeometry(_ state: VideoStreamState?) {
        if let canvas = state?.canvasGeneration {
            newestCanvas = canvas
            if let binding = state?.canvasBinding { newestCanvasBinding = binding }
        }
        collaborationGeometry = state
    }

    func selectCollaborationMode(_ mode: MobileCollaboration.Mode) {
        releaseAllInputs()
        collaboration.select(mode)
    }

    // MARK: - Scene Lifecycle & Transport

    public func setSceneBackgrounded(_ backgrounded: Bool) {
        guard isBackgrounded != backgrounded else { return }
        isBackgrounded = backgrounded
        if backgrounded { screenshotEpoch &+= 1 }
        updateIdleTimer()

        if backgrounded {
            releaseAllInputs()
            if case .reconnecting(_, _, let reason) = phase {
                reconnectTask?.cancel()
                reconnectTask = nil
                deferredReconnectReason = reason
            }
        } else if deferredReconnectReason != nil, target != nil {
            deferredReconnectReason = nil
            dialAttempt(attemptNumber: max(1, backoff.attempt))
            return
        }
        synchronizeScenePause()
    }

    private func synchronizeScenePause() {
        guard !remoteApplications.needsSelection else { return }
        pauseTransmission.choose(paused: isBackgrounded && hostSupportsPause)
        if !isBackgrounded, needsReconnectFrame, !pauseTransmission.inputSuspended {
            pauseTransmission.requireFreshFrame()
        }
        updatePauseState()
    }

    private func updatePauseState() {
        pauseDeadline?.cancel()
        pauseDeadline = nil
        if let peer = controlPeer, hostSupportsPause, let request = pauseTransmission.nextRequest() {
            do { peer.send(try Wire.json(.sessionPauseRequest, request)) }
            catch { peer.close(error.localizedDescription); return }
        }
        freshFrameAfter = pauseTransmission.freshFrameToken == nil ? nil : SessionClock.uptime
        isPaused = pauseTransmission.appliedPaused
        isResuming = !isBackgrounded && pauseTransmission.inputSuspended
        refreshCollaboration()
        guard isResuming, let peer = controlPeer else { return }
        pauseDeadline = Task { [weak self, weak peer] in
            do { try await Task.sleep(for: .seconds(25)) } catch { return }
            guard let self, let peer, self.controlPeer === peer, self.isResuming else { return }
            peer.close("恢复画面超时，请重新连接", retryable: true)
        }
    }

    private func receiveScenePause(_ result: SessionPauseResult, peer: Peer) {
        guard hostSupportsPause, let request = pauseTransmission.pending, pauseTransmission.receive(result) else { return }
        if result.paused != request.paused && (result.error == nil || !isBackgrounded && result.paused) {
            peer.close("无法确认远端画面状态，请重新连接", retryable: true)
            return
        }
        mediaSession?.setPaused(result.paused)
        if !isBackgrounded && !result.paused { pauseTransmission.requireFreshFrame() }
        updatePauseState()
    }

    private func dialAttempt(attemptNumber: Int, unattendedPIN: String = "", reopenAccountRoute: (@MainActor () async throws -> MobileAccountRoute)? = nil) {
        guard let target else { return }
        teardownActiveTransport()
        reportReason = .unknown
        let trimmedHost = target.host.trimmingCharacters(in: .whitespacesAndNewlines)
        let usesAccount = teamDevice != nil || idAddress != nil || target.accountDeviceID != nil || AccountAddress.hasPrefix(trimmedHost)
        if diagnosticExport == nil {
            // Retries during an active connection share its history. A manual
            // retry after a terminal failure checks consent again.
            diagnosticEndingLocally = false
            diagnosticVideo = nil
            // Directory devices also use qd: addresses. Only startID enters the explicit ID flow.
            let entry: ConnectionReportRecorder.Entry = idAddress != nil ? .id
                : (usesAccount ? .account : (target.relay == nil ? .manual : .relay))
            let upload = account.flatMap { ConnectionReportRecorder($0.snapshot, through: $0, role: .viewer, entry: entry) }
            diagnosticExport = .begin(platform: .iOS, environment: Self.diagnosticEnvironment, upload: upload)
        }
        attemptGeneration &+= 1
        let generation = attemptGeneration
        phase = .connecting(attempt: attemptNumber)
        needsIDCode = false
        roundTripMilliseconds = nil
        connectedAtUptime = nil
        hostEndReason = nil
        cursorState = CursorPresentationState()
        pendingCursorRequestID = nil
        cursorRequested = false
        cursorEnabled = false
        cursorImage = nil
        pointerSequence = 0
        physicalModifierFlags = 0
        isDraggingButton = nil
        decoder = VideoDecoder()
        relayPeerPathState = .relay

        if let reopenAccountRoute {
            mediaPathLabel = "正在建立账号连接…"
            updateIdleTimer()
            openAccountRoute(target: target, generation: generation, open: reopenAccountRoute)
            return
        }
        if usesAccount {
            dialAccount(target: target, generation: generation, unattendedPIN: unattendedPIN)
            return
        }
        let hasDirectEndpoint = !trimmedHost.isEmpty && target.port > 0
        let shouldDialViaRelay: Bool = {
            guard let relay = target.relay, target.accountRelayID != nil || target.relayAccessKey != nil else { return false }
            switch relay.strategy {
            case .direct:
                return false
            case .relay:
                return true
            case .automatic:
                return !hasDirectEndpoint || forceRelayNextAttempt
            }
        }()

        if shouldDialViaRelay, let relay = target.relay {
            usingRelayTransport = true
            mediaPathLabel = OutboundProxyRouting.required(.relay) ? "正在通过中继代理接通…" : "正在通过中继接通…"
            do {
                let current: RelayConfiguredCredentials
                if let id = target.accountRelayID {
                    guard let found = try relayStore?.credentials(for: relay.endpoint, requiring: id) else {
                        throw DeskError.invalid("来自账号的中继节点已不可用")
                    }
                    current = found
                } else {
                    guard let accessKey = target.relayAccessKey else { throw RelayServiceError.unauthorized }
                    current = RelayConfiguredCredentials(accessKey: accessKey, certificate: target.relayCertificate,
                                                        leafPin: target.relayLeafPin)
                }
                let bridge = try RelayViewerBridge(
                    endpoint: relay.endpoint,
                    credential: .accessKey(current.accessKey),
                    deviceID: relay.deviceID,
                    udpEnabled: target.udpEnabled,
                    trustedCertificate: current.certificate,
                    leafPin: current.leafPin,
                    peerAssist: target.relayPeerAssist
                )
                self.relayBridge = bridge
                self.bindRelayPath(bridge, generation: generation)
                bridge.onReady = { [weak self, weak bridge] localPort in
                    Task { @MainActor [weak self, weak bridge] in
                        guard let self, let bridge, self.relayBridge === bridge, self.attemptGeneration == generation else { return }
                        self.beginPeerConnection(
                            host: "127.0.0.1",
                            port: localPort,
                            handshakeTimeout: target.handshakeTimeout,
                            target: target,
                            generation: generation
                        )
                    }
                }
                bridge.onClose = { [weak self, weak bridge] error in
                    let setupFailed = bridge?.failedBeforeDesktopStream == true
                    Task { @MainActor [weak self, weak bridge] in
                        guard let self, let bridge, self.relayBridge === bridge, self.attemptGeneration == generation, setupFailed else { return }
                        let retryable: Bool = {
                            if let svc = error as? RelayServiceError { return svc.retryable }
                            if let tr = error as? RelayTransportError { return tr.retryable }
                            return true
                        }()
                        self.handlePeerClosed(reason: error.localizedDescription, peerRetryable: retryable)
                    }
                }
                bridge.start()
            } catch {
                reportReason = .classify(error)
                phase = .ended(reason: error.localizedDescription)
                updateIdleTimer()
            }
            return
        }

        usingRelayTransport = false
        let directTimeout = (target.relay?.strategy == .automatic && (target.accountRelayID != nil || target.relayAccessKey != nil))
            ? min(3.5, target.handshakeTimeout)
            : target.handshakeTimeout

        if TailnetAddress.hasPrefix(trimmedHost) {
            guard let tailnet else {
                phase = .ended(reason: "当前会话未配置内置 Tailscale 管理器")
                updateIdleTimer()
                return
            }
            mediaPathLabel = "正在通过内置 Tailscale 建立隧道…"
            let preferredSource = target.recordID.flatMap { id in
                store?.records().first(where: { $0.id == id })?.tailnetSource
            }
            Task { @MainActor [weak self] in
                guard let self, self.attemptGeneration == generation else { return }
                do {
                    let opened = try await tailnet.openBridge(
                        address: trimmedHost,
                        remotePort: target.port,
                        preferredSource: preferredSource
                    )
                    guard self.attemptGeneration == generation else {
                        tailnet.closeBridge(opened)
                        return
                    }
                    self.activeTailnetBridge = opened
                    self.mediaPathLabel = opened.routeLabel
                    self.beginPeerConnection(
                        host: "127.0.0.1",
                        port: opened.localPort,
                        handshakeTimeout: directTimeout,
                        target: target,
                        generation: generation
                    )
                } catch {
                    guard self.attemptGeneration == generation else { return }
                    self.handlePeerClosed(reason: error.localizedDescription, peerRetryable: true)
                }
            }
            return
        }

        mediaPathLabel = target.udpEnabled ? "TLS 控制 + DTLS 协商中" : "TLS 仅 TCP 模式"
        beginPeerConnection(
            host: trimmedHost,
            port: target.port,
            direct: true,
            handshakeTimeout: directTimeout,
            target: target,
            generation: generation
        )
    }

    private func dialAccount(target: Target, generation: UInt64, unattendedPIN: String) {
        let secret = idSecret
        idSecret = nil
        guard let account, account.snapshot?.phase == .loggedIn else {
            phase = .ended(reason: account?.snapshot?.phase == .suspended ? "账号已停用" : "请先登录账号")
            return
        }
        if let bound = sessionMembership, MobileAccountMembership(account.snapshot) != bound {
            stopInternal(reason: "账号状态已更改，请重新发起连接。", resetTarget: true)
            return
        }
        if teamDevice == nil { sessionMembership = MobileAccountMembership(account.snapshot) }
        let address = idAddress
        let directoryID = accountTargetID ?? (address == nil ? target.accountDeviceID ?? (try? AccountAddress.parsed(target.host)).flatMap { parsed in
            account.snapshot?.devices.first(where: { $0.nid == parsed.nid })?.uuid
        } : nil)
        guard teamDevice != nil || address != nil || directoryID != nil else {
            phase = .ended(reason: "未在本账号目录中找到该设备")
            return
        }

        accountTargetID = directoryID
        if accountObservation == nil {
            knownAccountRevocations = account.snapshot?.revocationCutoffs ?? [:]
            accountObservation = account.$snapshot.sink { [weak self] state in
                Task { @MainActor [weak self] in self?.handleAccountState(state) }
            }
        }
        usingRelayTransport = false
        sessionPairingKey = nil
        mediaPathLabel = "正在建立账号连接…"
        let approval = secret == nil ? (target.recordID ?? savedIDRecordID).flatMap { store?.loadIDApproval(for: $0) } : nil
        let waitForHost: @Sendable () async -> Void = { @MainActor [weak self] in
            guard let self, self.attemptGeneration == generation else { return }
            self.awaitingIDConfirmation = true
        }
        let team = teamDevice
        let requireProxy = accountRequiresProxy
        if let directoryID, account.snapshot?.allowsRelaySwitch(toDevice: directoryID) != true { selectedRelayNode = nil }
        let selected = selectedRelayNode
        let onProxy: @MainActor (UUID) -> Void = { [weak self] device in
            guard let self, !Task.isCancelled else { return }
            self.accountTargetID = device
            self.accountRequiresProxy = true
        }
        openAccountRoute(target: target, generation: generation) {
            if let team {
                return try await account.openTeamRoute(to: team, onAwaitingHostResult: waitForHost)
            }
            if let directoryID {
                return try await account.openRoute(to: directoryID, reuse: unattendedPIN.isEmpty, unattendedPIN: unattendedPIN,
                                                   onProxy: onProxy, requireProxy: requireProxy, selectedRelay: selected)
            }
            if let address {
                return try await account.openIDRoute(to: address, secret: secret, approval: approval,
                                                     onAwaitingHostResult: waitForHost, onProxy: onProxy,
                                                     requireProxy: requireProxy)
            }
            throw CancellationError()
        }
    }

    private func openAccountRoute(target: Target, generation: UInt64,
                                  open: @escaping @MainActor () async throws -> MobileAccountRoute) {
        accountTask = Task { @MainActor [weak self] in
            do {
                let route = try await open()
                guard let self, self.attemptGeneration == generation, !Task.isCancelled else {
                    route.close()
                    return
                }
                self.accountTask = nil
                self.awaitingIDConfirmation = false
                if let desktop = route.desktop, let scope = desktop.proxyScope {
                    guard OutboundProxyRouting.required(scope) else {
                        route.close()
                        throw OutboundProxy.Failure.configuration
                    }
                    self.accountRequiresProxy = true
                }
                self.activeAccountRoute = route
                self.relaySwitchAllowed = self.account?.snapshot?.allowsRelaySwitch(toDevice: route.target.uuid) == true
                self.accountRouteSelectionReason = route.desktop?.reason
                if route.offer == nil && self.teamDevice == nil { self.accountTargetID = route.target.uuid }
                self.accountLineLabel = route.lineName
                self.sessionPairingKey = route.credential.pairingKey
                self.relayBridge = route.relayBridge
                self.usingRelayTransport = route.relayBridge != nil
                // Configure the bridge before the first DTLS packet opens its UDP lease, including
                // after credential refresh, route fallback and an explicit platform node switch.
                if let desktop = route.desktop {
                    route.relayBridge?.setPeerAssistMode(desktop.relayAssist(target.relayPeerAssist,
                        viewerUDP: target.udpEnabled, routeUDP: route.udpEnabled))
                }
                if let bridge = route.relayBridge { self.bindRelayPath(bridge, generation: generation) }
                let timeout = route.reusedCredential ? min(3.5, target.handshakeTimeout) : target.handshakeTimeout
                self.beginPeerConnection(host: route.endpoint.host, port: route.endpoint.port,
                                         direct: route.isDirect,
                                         handshakeTimeout: timeout, target: target, generation: generation)
            } catch {
                guard let self, self.attemptGeneration == generation, !Task.isCancelled else { return }
                self.accountTask = nil
                self.awaitingIDConfirmation = false
                if let challenge = error as? MobileUnattendedPINRequired {
                    self.accountTargetID = challenge.device
                    self.phase = .awaitingUnattendedPIN(incorrect: challenge.incorrect)
                    return
                }
                let kernelError = error as? AccountKernelError
                if self.selectedRelayNode != nil, kernelError?.code == "no_route", target.autoReconnect,
                   self.accountSessionPreviouslyEstablished {
                    self.selectedRelayNode = nil
                    self.scheduleReconnect(reason: error.localizedDescription, hadEstablishedSession: true, peerRetryable: true)
                    return
                }
                let awaitingHostUpdate = self.hostUpdateRestartStartedAt.map {
                    HostUpdateRestartNotice.reconnectDelay(startedAt: $0, now: SessionClock.uptime) != nil
                } ?? false
                if (self.accountSessionPreviouslyEstablished && kernelError?.code == "network")
                    || (awaitingHostUpdate && HostUpdateRestartNotice.shouldRetryAccountSetupError(error)) {
                    self.scheduleReconnect(reason: error.localizedDescription, hadEstablishedSession: true, peerRetryable: true)
                } else {
                    if error is MobileIDCodeRequired || kernelError?.code == "bad_secret" {
                        self.needsIDCode = true
                    }
                    self.reportReason = self.needsIDCode ? .auth : .classify(error)
                    self.phase = .ended(reason: error.localizedDescription)
                }
            }
        }
    }

    private func handleAccountState(_ state: AccountStateSnapshot?) {
        let allowed = accountTargetID.map { state?.allowsRelaySwitch(toDevice: $0) == true } ?? false
        if relaySwitchAllowed != allowed { relaySwitchAllowed = allowed }
        if let teamDevice, AccountTeamScope(state) != teamDevice.scope {
            stopInternal(reason: "账号状态已更改，请重新发起连接。", resetTarget: true)
            return
        }
        guard let state else { return }
        if state.phase == .loggedOut {
            stopInternal(reason: "此设备已被移出账号，需要重新登录。", resetTarget: true)
        } else if state.phase == .suspended {
            stopInternal(reason: "账号已停用", resetTarget: true)
        } else if let sessionMembership, MobileAccountMembership(state) != sessionMembership {
            stopInternal(reason: "账号状态已更改，请重新发起连接。", resetTarget: true)
        } else if let offer = activeAccountRoute?.offer, state.endedSessions?.contains(offer.id) == true {
            stopInternal(reason: "连接已结束，请重新发起。", resetTarget: false)
        } else if let id = accountTargetID {
            let newlyRevoked = state.revocations(newerThan: knownAccountRevocations)
            knownAccountRevocations = state.revocationCutoffs
            if newlyRevoked.contains(id) || (state.phase == .loggedIn && !state.devices.contains(where: { $0.uuid == id })) {
                stopInternal(reason: "对端设备已从账号中移除", resetTarget: true)
            }
        }
    }

    public var canSaveIDConnection: Bool {
        phase == .connected && idAddress != nil && activeAccountRoute != nil && store != nil && savedIDRecordID == nil
    }

    public func saveIDConnection() throws {
        guard canSaveIDConnection, let idAddress, let route = activeAccountRoute, let store else {
            throw DeskError.invalid("此连接已经结束")
        }
        try account?.validate(route)
        let existing = target?.recordID.flatMap { id in store.records().first { $0.id == id && $0.address == idAddress.canonicalAddress } }
        let approval: MobileIDApproval?
        if route.offer != nil && route.credential.persistent {
            let credential = ApprovedConnectionCredential(id: route.credential.id, key: route.credential.pairingKey)
            approval = MobileIDApproval(membership: route.membership, target: route.target, credential: credential)
        } else {
            approval = nil
        }
        let record = try store.upsert(id: existing?.id, address: idAddress.canonicalAddress, port: 5908,
                                      name: existing?.name ?? hostName, code: "",
                                      tcpOnly: existing.map { store.isTCPOnly($0.id) } ?? false,
                                      deviceID: route.target.uuid, idApproval: approval, replaceIDApproval: true)
        savedIDRecordID = record.id
    }

    private func confirmIDControl(_ message: Message, hello: Hello, peer: Peer, target: Target, generation: UInt64,
                                  route: MobileAccountRoute, offer: MobileIDOffer) {
        guard !idSessionStarting else { return }
        idSessionStarting = true
        accountTask = Task { @MainActor [weak self] in
            do {
                try await offer.begin(route: route.relayBridge == nil ? .line : .relay)
                guard let self, self.attemptGeneration == generation, self.activeAccountRoute === route,
                      self.controlPeer === peer, !Task.isCancelled else { return }
                self.accountTask = nil
                self.handleControlMessage(message, peer: peer, target: target, generation: generation, validatedIDHello: hello)
            } catch {
                guard let self, self.attemptGeneration == generation, self.activeAccountRoute === route,
                      self.controlPeer === peer, !Task.isCancelled else { return }
                self.stopInternal(reason: error.localizedDescription, resetTarget: false)
            }
        }
    }

    private func beginPeerConnection(
        host: String,
        port: UInt16,
        direct: Bool = false,
        handshakeTimeout: TimeInterval,
        target: Target,
        generation: UInt64
    ) {
        do {
            guard !host.isEmpty, let nwPort = NWEndpoint.Port(rawValue: port) else {
                throw DeskError.invalid("目标端口无效")
            }
            directProxy = direct ? try OutboundProxyRouting.proxy(.direct) : nil
            activeDialHost = host
            activeDialPort = port
            guard let key = sessionPairingKey else {
                beginConnectionApproval(endpoint: .hostPort(host: NWEndpoint.Host(host), port: nwPort), target: target, generation: generation)
                return
            }
            let tlsParams = try MediaSecureTransport.tlsParameters(key: key, roles: [requiresApplicationOnly ? .applicationOnly : .control])
            let endpoint = try directProxy?.endpoint(for: host, port: nwPort, using: tlsParams)
                ?? .hostPort(host: NWEndpoint.Host(host), port: nwPort)
            let connection = NWConnection(to: endpoint, using: tlsParams)
            let peer = Peer(connection: connection, handshakeTimeout: handshakeTimeout, usesProxy: directProxy != nil,
                            requireApplicationOnly: requiresApplicationOnly)
            self.controlPeer = peer
            let extensions = AppleSessionExtensions()
            extensions.registerLegacy(.controlStatus) { [weak self] message in
                let status = try Wire.readJSON(ControlStatus.self, message.payload)
                guard let self else { return }
                if let locked = status.managedIdleLocked, locked != self.managedScreenshotLocked {
                    self.managedScreenshotLocked = locked
                    self.screenshotEpoch &+= 1
                    if locked {
                        self.lockedScreenshotStream = self.collaborationGeometry?.canvasBinding?.stream ?? self.presentedFrame?.stream
                    }
                }
                if self.canControl && !status.canControl { self.releaseAllInputs() }
                self.canControl = status.canControl
                self.refreshCollaboration()
            }
            if teamDevice == nil && assistanceInput == nil {
                remoteApplications.register(in: extensions, send: { [weak peer] in peer?.send($0) },
                    canSwitch: { [weak self] in
                        guard let self else { return false }
                        return self.phase == .connected && !self.isPaused && !self.isResuming && !self.isBackgrounded
                            && !self.compactViewing && self.pendingDisplayRequestID == nil && self.sessionTools.allows(.view)
                    }, canLaunch: { [weak self] in
                        guard let self else { return false }
                        return self.canControl && !self.viewOnly && self.sessionTools.allows(.input)
                    }, onTimeout: { [weak peer] in
                        peer?.close("远程应用画面未就绪，连接已结束", retryable: false)
                    }, change: { [weak self] change in
                        guard let self else { return }
                        if change == .preparing || self.remoteApplications.selection?.focused == false {
                            self.releaseAllInputs()
                        }
                        if change == .accepted {
                            if self.isBackgrounded { self.synchronizeScenePause() }
                            self.screenshotEpoch &+= 1
                            self.updateCollaborationGeometry(nil)
                            self.localCursorX = 0.5
                            self.localCursorY = 0.5
                        }
                        self.objectWillChange.send()
                        self.refreshCollaboration()
                    })
            }
            sessionTools.register(in: extensions, send: { [weak peer] in peer?.send($0) }) { [weak self] removed in
                guard let self else { return }
                self.remoteApplications.permissionsChanged(mayView: (self.supportsDisplaySwitching || self.remoteApplications.applicationOnly)
                    && self.sessionTools.allows(.view))
                self.refreshCollaboration()
                if removed.contains(.input) { self.releaseAllInputs() }
                if removed.contains(.filesToViewer) { self.respondToFileOffer(accept: false) }
                self.videoViewPermissionChanged()
            }
            #if os(iOS)
            terminal.register(extensions, allowed: { [weak self] in self?.canUseTerminal == true }) { [weak peer] payload in
                peer?.send(Message(.terminalSession, payload))
            }
            if #available(iOS 17.4, *) {
                extensions.register(.annotationUpdate, requiring: .annotation, consent: {
                    .init(hostAllows: true, viewerAllows: true)
                }) { [weak self] message in try self?.collaboration.receive(message) }
            }
            for kind in [MessageKind.talkControl, .talkFrame] {
                extensions.register(kind, requiring: .talkToViewer, consent: {
                    .init(hostAllows: true, viewerAllows: true)
                }) { [weak self] message in try self?.collaboration.receive(message) }
            }
            #endif
            self.extensions = extensions

            peer.onRoundTripMilliseconds = { [weak self] ms in
                Task { @MainActor [weak self] in
                    guard let self, self.attemptGeneration == generation else { return }
                    if self.connectedAtUptime != nil { self.activeAccountRoute?.desktop?.record(.roundTrip(ms)) }
                    self.roundTripMilliseconds = ms
                    self.refreshAccountLinePath()
                    self.diagnosticExport?.update { $0.roundTripMilliseconds = ms }
                }
            }

            var authenticatedControl = false
            peer.onReady = { authenticatedControl = true }
            peer.onClose = { [weak self, weak peer] reason in
                let authenticated = authenticatedControl
                let retryable = peer?.closeIsRetryable ?? false
                let allowsAlternate = peer?.closeAllowsAlternateRoute ?? false
                let handshakeTimedOut = peer?.closeHandshakeTimedOut ?? false
                let securityFailure = peer?.closeIsSecurityFailure ?? false
                let proxyFailure = peer?.closeOutboundProxyFailure
                DispatchQueue.main.async { [weak self, weak peer] in
                    guard let self, let peer, self.attemptGeneration == generation, self.controlPeer === peer else { return }
                    if self.remoteApplications.scoped {
                        self.handlePeerClosed(reason: reason, peerRetryable: false)
                        return
                    }
                    if self.handleAccountControlFailure(reason: reason, retryable: retryable, authenticated: authenticated,
                                                        allowsAlternate: allowsAlternate, securityFailure: securityFailure,
                                                        proxyFailure: proxyFailure, handshakeTimedOut: handshakeTimedOut) { return }
                    if self.handleIDControlFailure(reason: reason, retryable: retryable,
                                                   authenticated: authenticated, allowsAlternate: allowsAlternate) { return }
                    if self.usingRelayTransport,
                       let bridge = self.relayBridge,
                       bridge.failedBeforeDesktopStream,
                       let upstream = bridge.lastFailure {
                        let upRetry: Bool = {
                            if let svc = upstream as? RelayServiceError { return svc.retryable }
                            if let tr = upstream as? RelayTransportError { return tr.retryable }
                            return retryable
                        }()
                        self.handlePeerClosed(reason: upstream.localizedDescription, peerRetryable: upRetry)
                        return
                    }
                    self.handlePeerClosed(reason: reason, peerRetryable: retryable)
                }
            }

            peer.onMessage = { [weak self, weak peer] message in
                DispatchQueue.main.async { [weak self, weak peer] in
                    guard let self, let peer, self.attemptGeneration == generation, self.controlPeer === peer else { return }
                    self.handleControlMessage(message, peer: peer, target: target, generation: generation)
                }
            }

            peer.start()
        } catch {
            teardownActiveTransport(result: "failed", reason: error.localizedDescription)
            reportReason = .classify(error)
            phase = .ended(reason: error.localizedDescription)
            updateIdleTimer()
        }
    }

    private func beginConnectionApproval(endpoint: NWEndpoint, target: Target, generation: UInt64) {
        guard let store, let recordID = target.recordID, store.usesConnectionApproval(recordID) else {
            phase = .ended(reason: "该连接记录缺少配对凭据。请返回设备列表检查连接设置。")
            teardownActiveTransport()
            return
        }
        requestingConnectionApproval = true
        approvalTask = Task { @MainActor [weak self] in
            do {
                let credential = try await ConnectionApproval.request(
                    endpoint: endpoint,
                    name: store.localIdentity.name,
                    outboundProxy: self?.directProxy
                ) { [weak self] code in
                    Task { @MainActor [weak self] in
                        guard let self, self.attemptGeneration == generation, self.requestingConnectionApproval else { return }
                        self.comparisonCode = code
                    }
                }
                guard let self, self.attemptGeneration == generation, !Task.isCancelled else { return }
                self.approvalTask = nil
                let completedRelay = self.relayBridge
                self.relayBridge = nil
                completedRelay?.stop()
                if let bridge = self.activeTailnetBridge {
                    self.activeTailnetBridge = nil
                    self.tailnet?.closeBridge(bridge)
                }
                self.pendingApprovedConnection = credential
                self.finishApprovedConnectionIfReady()
            } catch {
                guard let self, self.attemptGeneration == generation, !Task.isCancelled else { return }
                self.approvalTask = nil
                self.teardownActiveTransport()
                self.reportReason = .classify(error)
                self.phase = .ended(reason: error.localizedDescription)
            }
        }
    }

    private func finishApprovedConnectionIfReady() {
        guard comparisonConfirmed, let credential = pendingApprovedConnection,
              let store, let recordID = target?.recordID else { return }
        do {
            try store.saveApprovedConnection(credential, for: recordID)
            sessionPairingKey = credential.pairingKey
            // Approval used its own stream. Reopen the route for the authenticated desktop.
            dialAttempt(attemptNumber: 1)
        } catch {
            teardownActiveTransport()
            reportReason = .classify(error)
            phase = .ended(reason: error.localizedDescription)
        }
    }

    private func matchesAccountNativeDeviceID(_ id: UUID, route: MobileAccountRoute) -> Bool {
        guard let snapshot = account?.snapshot, MobileAccountMembership(snapshot) == route.membership else { return false }
        return snapshot.devices.contains {
            $0.uuid == route.target.uuid && $0.nid == route.target.nid && $0.nativeDeviceID == id
        }
    }

    private func handleControlMessage(_ message: Message, peer: Peer, target: Target, generation: UInt64,
                                      validatedIDHello: Hello? = nil) {
        if mediaSession?.receive(message) == true { return }
        if clipboardCoordinator?.receive(message) == true { return }
        do {
            if try extensions?.receive(message, reply: { peer.send($0) }) == true {
                if message.kind == .capabilityOffer, let capabilities = extensions?.capabilities {
                    try remoteApplications.validateAgreement()
                    awaitingCapabilityOffer = false
                    collaboration.connect(capabilities) { [weak peer] in peer?.send($0) }
                    #if os(iOS)
                    if !capabilities.negotiated.isDisjoint(with: [.talkToHost, .talkToViewer]) {
                        pushToTalk.connect(revision: { [weak self] in self?.collaboration.outboundTalkRevision() },
                                           send: { [weak peer] message, completion in
                                               guard let peer else { completion?(false); return }
                                               peer.send(message, completion: completion)
                                           }, onAudioLoss: { [weak self] in
                                               self?.refreshCollaboration(allowListening: false)
                                               self?.refreshCollaboration()
                                           })
                    }
                    #endif
                    refreshCollaboration()
                }
                return
            }
            switch message.kind {
            case .hello:
                guard connectedAtUptime == nil else { throw DeskError.invalid("重复的会话信息") }
                let hello: Hello
                if let validatedIDHello {
                    hello = validatedIDHello
                } else {
                    hello = try Wire.readJSON(Hello.self, message.payload)
                    try hello.validateApplicationMode(requested: requiresApplicationOnly)
                    if let route = activeAccountRoute, let offer = route.offer, phase != .connected {
                        confirmIDControl(message, hello: hello, peer: peer, target: target,
                                         generation: generation, route: route, offer: offer)
                        return
                    }
                }
                if let route = activeAccountRoute, route.desktop != nil,
                   let deviceID = hello.deviceID, deviceID != route.target.uuid,
                   !matchesAccountNativeDeviceID(deviceID, route: route) {
                    throw DeskError.invalid("对端返回的设备身份无效")
                }
                try remoteApplications.configure(hello: hello, requested: requiresApplicationOnly)
                if remoteApplications.applicationOnly {
                    requiresApplicationOnly = true
                    needsReconnectFrame = false
                    mailbox.clear()
                }
                var outboundTools: Set<SessionCapability> = hello.liveSettings == true ? [.qualityPreset] : []
                #if os(iOS)
                if #available(iOS 17.4, *) {
                    outboundTools.formUnion(MobileCollaboration.outboundSurfaceCapabilities)
                    if UIDevice.current.userInterfaceIdiom != .pad { outboundTools.remove(.penInput) }
                }
                outboundTools.insert(.talkToHost)
                #endif
                if let offer = extensions?.beginViewer(hostAdvertised: hello.capabilityNegotiationV1 == true,
                                                        outbound: outboundTools) {
                    awaitingCapabilityOffer = true
                    peer.send(offer)
                }
                activeAccountRoute?.desktop?.record(.connected)
                restoreRelayNode = nil
                connectedAtUptime = SessionClock.uptime
                if teamDevice == nil && activeAccountRoute?.offer == nil && activeAccountRoute != nil {
                    accountSessionStartedAt = Int64(Date().timeIntervalSince1970)
                    accountSessionPreviouslyEstablished = true
                }
                hostUpdateRestartStartedAt = nil
                hostName = hello.name
                canControl = hello.canControl
                videoWidth = hello.width
                videoHeight = hello.height
                appliedSettings = hello.settings
                hostSupportsPause = hello.sessionPause == true
                hostSupportsLiveSettings = hello.liveSettings == true
                hostSupportsIndependentCursor = hello.independentCursorV1 == true && hello.mediaTransportV1 == true
                supportsTypeText = hello.typeTextV1 == true
                hostSupportsRelativeMouse = hello.relativeMouseV1 == true
                supportsTrackpadGestures = hello.trackpadGesturesV1 == true
                supportsInputActions = hello.supportsInputActions
                supportsRemoteAudio = hello.remoteAudioV1 == true
                supportsDisplaySwitching = hello.displaySwitchingV1 == true
                displays = hello.displays ?? []
                selectedDisplayID = hello.selectedDisplayID ?? hello.displays?.first?.id
                supportsHEVC = hello.hevcVideoV1 == true
                supportsHEVC444 = hello.hevc444VideoV1 == true
                supportsSessionEffects = hello.sessionEffects == true
                supportsSessionLock = hello.sessionLockV1 == true
                supportsDisplayDimming = hello.displayDimmingV1 == true
                builtInDisplayDimmable = hello.builtInDisplayDimmable == true
                sessionEffects = SessionEffectsState()
                sessionEffectsError = nil
                supportsSessionUnlock = hello.sessionUnlockV1 == true
                remoteScreenLocked = hello.screenLocked == true
                supportsDesktopActions = hello.desktopActionsV1 == true
                supportsShowDesktop = supportsDesktopActions && hello.showDesktopV1 == true
                supportsLockScreenAction = supportsDesktopActions && hello.lockScreenActionV1 == true
                supportsRestartSystem = supportsDesktopActions && hello.restartSystemV1 == true
                supportsShutDownSystem = supportsDesktopActions && hello.shutDownSystemV1 == true
                lastDesktopActionError = nil
                hostPlatform = hello.hostPlatform
                supportsClipboardSync = hello.clipboardSync == true
                diagnosticVideo = nil
                diagnosticExport?.update {
                    $0.mediaRoute = .negotiating
                    $0.routeSelectionReason = accountRouteSelectionReason
                    $0.controlRoute = activeAccountRoute?.diagnosticControlRoute ?? (activeTailnetBridge != nil ? .tailnet : usingRelayTransport ? .relay : .direct)
                }
                diagnosticExport?.connected(hello: hello)
                phase = .connected
                portMappingTraffic?.setDesktopActive(true)
                updateIdleTimer()

                if let recordID = target.recordID {
                    do {
                        try store?.updateConfirmedHost(
                            recordID: recordID,
                            remoteName: hello.name,
                            remoteDeviceID: activeAccountRoute?.target.uuid ?? hello.deviceID,
                            remoteRelayDeviceID: hello.relayDeviceID,
                            remoteRelayNodeDigests: hello.relayNodeDigests
                        )
                    } catch {
                        lastDesktopActionError = error.localizedDescription
                    }
                }
                if teamDevice == nil, activeAccountRoute?.offer == nil, hello.deviceIdentityExchange == true, let identity = store?.localIdentity {
                    peer.send(try Wire.json(.deviceIdentity, identity))
                }
                if hello.sessionTerminationV1 == true {
                    let sub = SessionTermination(
                        .subscribe,
                        supportsUpdateRestart: hello.hostUpdateRestartV1 == true ? true : nil
                    )
                    peer.send(try sub.message())
                }
                if hello.controlStatusUpdates == true {
                    peer.send(Message(.controlStatus))
                }
                if hello.providesDisplayState {
                    let needsPresentedFrameBinding: Bool? = hello.hostPlatform == "macos" ? true : nil
                    peer.send(try DisplayControl.subscribe(presentationBinding: needsPresentedFrameBinding).message())
                }
                if !viewOnly, hello.sessionEffects == true,
                   let supported = effectsMemory.automaticConnectionState(
                       hostPlatform: hello.hostPlatform,
                       supportsSessionLock: supportsSessionLock,
                       hostDisplayDimmable: supportsDisplayDimming && builtInDisplayDimmable
                   ) {
                    peer.send(try Wire.json(.sessionEffectsRequest, SessionEffectsRequest(state: supported)))
                }
                if let key = lockUnconfirmedKey, UserDefaults.standard.bool(forKey: key) {
                    UserDefaults.standard.removeObject(forKey: key)
                    lockReport = hello.screenLocked == true ? "上次断开后的自动锁屏已生效：被控端处于锁屏状态。"
                        : "上次断开后被控端当前未处于锁屏状态，自动锁屏可能没有生效。"
                }
                #if !os(iOS)
                offerAutoUnlockIfLocked()
                #endif

                if hello.clipboardSync == true {
                    let clip = MobileClipboardCoordinator(baseDirectory: clipboardBaseDirectory) { [weak peer] msg in
                        peer?.send(msg)
                    }
                    clip.onStatus = { [weak self] status in
                        Task { @MainActor [weak self] in
                            guard let self, self.attemptGeneration == generation else { return }
                            self.clipboardStatusMessage = status
                        }
                    }
                    clip.onRemoteManifest = { [weak self] manifest in
                        Task { @MainActor [weak self] in
                            guard let self, self.attemptGeneration == generation else { return }
                            self.remoteClipboardManifest = manifest
                        }
                    }
                    clip.onReceivedText = { [weak self] text in
                        Task { @MainActor [weak self] in
                            guard let self, self.attemptGeneration == generation else { return }
                            self.lastReceivedClipboardText = text
                        }
                    }
                    clip.onReceivedPNG = { [weak self] png in
                        Task { @MainActor [weak self] in
                            guard let self, self.attemptGeneration == generation else { return }
                            self.lastReceivedClipboardPNG = png
                        }
                    }
                    clip.onFileOffer = { [weak self] offer in
                        Task { @MainActor [weak self] in
                            guard let self, self.attemptGeneration == generation else { return }
                            if let offer, !self.permitsSessionOperation(.filesToViewer) {
                                self.clipboardCoordinator?.respondToFileOffer(id: offer.id, accept: false)
                            } else {
                                self.pendingFileOffer = offer
                            }
                        }
                    }
                    clip.onFilesSaved = { [weak self] urls in
                        Task { @MainActor [weak self] in
                            guard let self, self.attemptGeneration == generation else { return }
                            self.savedFileURLs.append(contentsOf: urls)
                        }
                    }
                    self.clipboardCoordinator = clip
                    clip.greetPeer()
                }

                let preferred = MobileRelayQuality.preference(
                    hello: hello, saved: target.preferredSettings, localPeer: peer.isLocalNetwork,
                    relay: usingRelayTransport, proxy: directProxy != nil)
                relayQuality = try MobileRelayQuality(hello: hello, preferred: preferred, relay: usingRelayTransport,
                                                      ticketKbps: relayBridge?.ticketRateLimitKbps, now: SessionClock.now)
                let initialDesired = relayQuality?.policy.startingSettings(maximumMegabits:
                    target.preferredSettings?.megabits ?? MediaQualityPolicy.relayStartingMegabits) ?? preferred

                let appliedState = VideoStreamState(settings: hello.settings, width: hello.width, height: hello.height)
                var videoTuning = try VideoTuningSession(
                    applied: appliedState,
                    preferred: initialDesired,
                    supportsInPlaceBitrate: hello.adaptiveVideoV1 == true
                )
                if hello.av1VideoV1 == true && hello.liveSettings == true
                    && (target.preferredChroma != .yuv444 || hello.hevc444VideoV1 != true || !VideoDecoder.hardwareHEVC444Available)
                    && ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue
                    && VideoDecoder.hardwareAV1Available {
                    videoTuning.chooseCodec(.av1)
                } else if hello.hevcVideoV1 == true && VideoDecoder.hardwareHEVCAvailable {
                    videoTuning.chooseCodec(.hevc)
                    if target.preferredChroma == .yuv444
                        && hello.hevc444VideoV1 == true
                        && VideoDecoder.hardwareHEVC444Available {
                        videoTuning.chooseChromaSubsampling(.yuv444)
                    }
                }
                if hello.main10EncodeColorV1 == .main10PQ && VideoDecoder.hardwareMain10PQAvailable {
                    videoTuning.acceptMain10PQ(true)
                }
                if hostSupportsIndependentCursor && hello.initialCursorNegotiationV1 == true && hello.liveSettings == true {
                    let cursorReqID = UUID()
                    videoTuning.chooseInitialCursor(requestID: cursorReqID, enabled: true)
                    pendingCursorRequestID = cursorReqID
                    cursorRequested = true
                }
                if hello.liveSettings == true {
                    let req = hello.initialStreamNegotiationV1 == true
                        ? videoTuning.initialConfirmationRequest()
                        : videoTuning.nextRequest()
                    if let req {
                        peer.send(try Wire.json(.streamSettingsRequest, req))
                    }
                }
                self.tuning = videoTuning

                if hello.mediaTransportV1 == true, let key = sessionPairingKey {
                    let viaRelay = self.usingRelayTransport
                    let media = try MediaSession.viewer(
                        control: peer,
                        key: key,
                        host: self.activeDialHost,
                        port: self.activeDialPort,
                        settings: initialDesired,
                        udpEnabled: target.udpEnabled && activeAccountRoute?.udpEnabled != false &&
                            (!viaRelay || self.relayBridge?.datagramsAvailable == true),
                        relayRouting: viaRelay,
                        relayedDatagram: viaRelay && (target.udpEnabled && activeAccountRoute?.udpEnabled != false),
                        outboundProxy: self.directProxy
                    )
                    let activeDecoder = self.decoder
                    let frameMailbox = self.mailbox
                    let frameToken = frameMailbox.activeConnectionToken
                    let activeRelayBridge = self.relayBridge
                    if viaRelay {
                        bindRelayQuality(media, generation: generation)
                        media.onDatagramPathRetired = { [weak activeRelayBridge] in
                            activeRelayBridge?.retireDatagramPath()
                        }
                        media.onRelayMediaLink = { [weak activeRelayBridge] link in
                            activeRelayBridge?.attachMediaLink(link)
                        }
                        media.onRelayedDatagramAuthenticated = { [weak activeRelayBridge] endpoint, secret in
                            activeRelayBridge?.enablePeerAssist(secret: secret, for: endpoint)
                        }
                        media.onPeerAssistCapability = { [weak activeRelayBridge, weak media] endpoint, supported in
                            let sendCands: (Data, [RelayCandidate]) -> Void = { [weak media] id, cands in
                                media?.sendPeerAssistCandidates(datagramID: id, candidates: cands)
                            }
                            activeRelayBridge?.setPeerControlSupported(supported, for: endpoint, onDirectCandidates: sendCands)
                        }
                        media.onPeerAssistCandidates = { [weak activeRelayBridge] id, cands in
                            activeRelayBridge?.receiveDirectPeerCandidates(datagramID: id, candidates: cands)
                        }
                    }
                    media.onPathDiagnostic = { [report = diagnosticExport] in report?.recordMediaPath($0) }
                    media.onDiagnosticVideoPath = { [weak self, weak media] path in
                        guard case .committed = path else { return }
                        DispatchQueue.main.async {
                            guard let self, let media, self.mediaSession === media, self.attemptGeneration == generation else { return }
                            self.commitVideoPath(path)
                        }
                    }
                    media.onState = { [weak self, weak media] state in
                        DispatchQueue.main.async {
                            guard let self, let media, self.mediaSession === media, self.attemptGeneration == generation else { return }
                            if self.usingRelayTransport {
                                if self.committedVideoPath == .preparing { self.mediaPathLabel = "中继 · " + state }
                            } else {
                                self.mediaPathLabel = self.directProxy == nil ? state : "出站代理 · 代理端 DNS · " + state
                            }
                        }
                    }
                    media.onCommitStream = { [weak self] streamID, _ in
                        Task { @MainActor [weak self] in
                            guard let self, self.attemptGeneration == generation else { return }
                            if self.cursorState.commit(streamID) {
                                self.syncPublishedCursorState(fromRemoteMove: false)
                            }
                            self.requestIndependentCursorIfNeeded()
                        }
                    }
                    media.onCursorPosition = { [weak self] pos in
                        Task { @MainActor [weak self] in
                            guard let self, self.attemptGeneration == generation else { return }
                            if self.cursorState.update(pos) {
                                self.syncPublishedCursorState(fromRemoteMove: true)
                            }
                        }
                    }
                    media.onReliableData = { [weak self] bulkMsg in
                        Task { @MainActor [weak self] in
                            guard let self, self.attemptGeneration == generation else { return }
                            _ = self.clipboardCoordinator?.receive(bulkMsg)
                        }
                    }
                    media.onAudioPacket = { [audioPlayer = self.audioPlayer] packet in
                        audioPlayer.push(packet)
                    }
                    media.onVideoConfirmed = { [weak self] frame, receivedAt in
                        DispatchQueue.main.async { [weak self] in
                            guard let self, self.attemptGeneration == generation, !frame.packet.isScrollPatch else { return }
                            self.sessionTools.record(frame.packet, stream: frame.header.stream,
                                                     frameID: frame.header.frameID, receivedAt: receivedAt)
                        }
                    }
                    media.onVideo = { [weak self, weak media] frame, ack in
                        let receivedAt = SessionClock.uptime
                        frameMailbox.received(frame.packet, connection: frameToken)
                        if frame.packet.codec == .av1,
                           ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue {
                            ack(false)
                            Task { @MainActor [weak self] in self?.fallbackFromAV1(generation: generation) }
                            return
                        }
                        activeDecoder.decode(frame.packet) { result in
                            switch result {
                            case .success(let pixelBuffer):
                                if viaRelay { media?.recordComputeTiming(decodeMilliseconds: (SessionClock.uptime - receivedAt) * 1_000) }
                                let w = CVPixelBufferGetWidth(pixelBuffer)
                                let h = CVPixelBufferGetHeight(pixelBuffer)
                                let offered = frameMailbox.offerDecoded(pixelBuffer, stream: frame.header.stream,
                                                                        connectionToken: frameToken, frameID: frame.header.frameID)
                                ack(offered.decodedSuccessfully)
                                guard offered == .enqueued else { return }
                                Task { @MainActor [weak self] in
                                    guard let self, self.attemptGeneration == generation else { return }
                                    self.didDecodeVideo(width: w, height: h, codec: frame.packet.codec, receivedAt: receivedAt)
                                }
                            case .failure(let error):
                                ack(false)
                                if error is VideoHDRDecodeError {
                                    Task { @MainActor [weak self] in self?.fallbackFromHDR(generation: generation) }
                                } else if frame.packet.codec == .av1 {
                                    Task { @MainActor [weak self] in self?.fallbackFromAV1(generation: generation) }
                                }
                            }
                        }
                    }
                    self.mediaSession = media
                    self.clipboardCoordinator?.bindMediaSession(media)
                    media.start()
                } else {
                    commitVideoPath(.committed(.shared, relayedUDP: false))
                    if !usingRelayTransport {
                        mediaPathLabel = directProxy == nil ? "TLS 控制通道兼容流" : "出站代理 · 代理端 DNS · TLS 控制通道"
                    }
                }

                synchronizeScenePause()

            case .streamSettingsResult:
                let res = try Wire.readJSON(StreamSettingsResult.self, message.payload)
                if var videoTuning = tuning, let request = try videoTuning.completeRequest(res) {
                    if relayQuality != nil {
                        let inPlace = res.restartsStream.map { !$0 } ?? (
                            appliedSettings.longestEdge == res.state.settings.longestEdge &&
                            appliedSettings.framesPerSecond == res.state.settings.framesPerSecond &&
                            appliedCodec == videoTuning.appliedCodec && appliedChroma == videoTuning.appliedChroma)
                        mediaSession?.updateSettings(res.state.settings, restartsStream: !inPlace)
                        relayQuality?.policy.receiveSettingsResult(res, for: request.settings,
                                                                 viewport: videoTuning.appliedViewport, now: SessionClock.now)
                        relayQuality?.policy.synchronizeTrueColor(videoTuning.appliedChroma == .yuv444)
                    }
                    appliedSettings = videoTuning.applied.settings
                    appliedCodec = videoTuning.appliedCodec
                    appliedChroma = videoTuning.appliedChroma
                    videoWidth = videoTuning.applied.width
                    videoHeight = videoTuning.applied.height
                    diagnosticExport?.update(settings: appliedSettings) { $0.codec = appliedCodec }
                    refreshCollaboration()
                    if relayQuality?.policy.rejectedRouteLimit(res, request: request, tuning: videoTuning) != true {
                        try sendNextQualityRequest(&videoTuning, via: peer)
                    } else {
                        queuedQualityPresetID = nil
                    }
                    tuning = videoTuning
                    requestIndependentCursorIfNeeded()
                }

            case .displayControl:
                guard supportsDisplaySwitching || remoteApplications.applicationOnly, !remoteApplications.needsSelection else { return }
                let ctrl = try DisplayControl.read(message.payload)
                if let next = ctrl.videoState?.canvasGeneration {
                    guard next >= newestCanvas else { return }
                    if next > newestCanvas, let binding = ctrl.videoState?.canvasBinding,
                       binding == newestCanvasBinding { return }
                }
                defer { refreshCollaboration() }
                switch ctrl.operation {
                case .state:
                    if let selected = ctrl.selectedDisplayID, selected != selectedDisplayID {
                        updateCollaborationGeometry(nil)
                    }
                    if let list = ctrl.displays { displays = list }
                    if let sel = ctrl.selectedDisplayID { selectedDisplayID = sel }
                    if let vs = ctrl.videoState {
                        try? synchronizeDisplayState(vs)
                    }
                case .result:
                    guard ctrl.id == pendingDisplayRequestID else { return }
                    pendingDisplayRequestID = nil
                    if let list = ctrl.displays { displays = list }
                    if let sel = ctrl.selectedDisplayID, sel != selectedDisplayID {
                        updateCollaborationGeometry(nil)
                        selectedDisplayID = sel
                    }
                    if ctrl.error == nil, let vs = ctrl.videoState {
                        try? synchronizeDisplayState(vs)
                    }
                default:
                    break
                }

            case .audioControl:
                guard supportsRemoteAudio else { return }
                let ctrl = try RemoteAudioControl.read(message.payload)
                guard ctrl.operation == .status else { return }
                if let reqID = ctrl.requestID, reqID != pendingAudioRequestID { return }
                pendingAudioRequestID = nil
                remoteAudioPending = false
                if ctrl.enabled, let epoch = ctrl.epoch {
                    do {
                        try audioPlayer.start(epoch: epoch, magicCookie: ctrl.magicCookie)
                        remoteAudioEnabled = true
                        remoteAudioError = nil
                    } catch {
                        remoteAudioEnabled = false
                        remoteAudioError = error.localizedDescription
                    }
                } else {
                    audioPlayer.stop()
                    remoteAudioEnabled = false
                    remoteAudioError = ctrl.error
                }

            case .audioFrame:
                guard supportsRemoteAudio, remoteAudioEnabled, !isPaused, !isBackgrounded else { return }
                let pkt = try RemoteAudioPacket.decode(message.payload)
                audioPlayer.push(pkt)

            case .sessionEffectsResult:
                guard supportsSessionEffects else { return }
                let res = try Wire.readJSON(SessionEffectsResult.self, message.payload)
                effectsMemory.confirmed(res)
                sessionEffects = res.state
                sessionEffectsError = res.error
                if let key = lockUnconfirmedKey {
                    if res.state.lockOnDisconnect { UserDefaults.standard.set(true, forKey: key) }
                    else { UserDefaults.standard.removeObject(forKey: key) }
                }

            case .sessionUnlockResult:
                guard supportsSessionUnlock else { return }
                let res = try Wire.readJSON(SessionUnlockResult.self, message.payload)
                savedUnlockPasswordRejected = res.outcome == .failed && res.id == autoUnlockRequestID
                autoUnlockRequestID = nil
                lastUnlockResult = res
                if res.outcome == .unlocked || res.outcome == .notLocked {
                    remoteScreenLocked = false
                }

            case .desktopActionResult:
                guard supportsDesktopActions else { return }
                let res = try Wire.readJSON(DesktopActionResult.self, message.payload)
                if let pending = exitLock, pending.id == res.id {
                    if let error = res.error {
                        finishExitLock(id: res.id, "已断开，但锁屏指令未成功：\(error)。被控端仍会在断开后自行锁屏，下次连接时会显示它是否处于锁屏。")
                    } else {
                        finishExitLock(id: res.id, "已断开，被控端已锁屏。", confirmed: true)
                    }
                    return
                }
                lastDesktopActionError = res.error

            case .cursorControl:
                guard hostSupportsIndependentCursor else { return }
                let ctrl = try CursorControl.read(message.payload)
                switch ctrl.operation {
                case .status:
                    guard ctrl.requestID == pendingCursorRequestID else { return }
                    pendingCursorRequestID = nil
                    if cursorState.status(ctrl) {
                        syncPublishedCursorState(fromRemoteMove: false)
                    }
                case .binding:
                    if cursorState.bind(ctrl) {
                        syncPublishedCursorState(fromRemoteMove: false)
                    }
                case .request:
                    throw DeskError.invalid("光标控制消息方向无效")
                }

            case .cursorShape:
                guard hostSupportsIndependentCursor else { return }
                let shape = try CursorShape.decode(message.payload)
                if cursorState.update(shape) {
                    syncPublishedCursorState(fromRemoteMove: false)
                }

            case .cursorPosition:
                guard hostSupportsIndependentCursor else { return }
                let pos = try CursorPosition.decode(message.payload)
                if cursorState.update(pos) {
                    syncPublishedCursorState(fromRemoteMove: true)
                }

            case .inputStatus:
                let feedback = try Wire.readJSON(InputFeedback.self, message.payload)
                lastInputFeedback = feedback.message
                if remoteApplications.selection != nil && effectiveCanControl { typingNotice = String(feedback.message.prefix(160)) }

            case .typeTextResult:
                guard supportsTypeText else { return }
                guard effectiveCanControl else { textTransmission.cancel(); return }
                let result = try Wire.readJSON(TypeTextResult.self, message.payload)
                if textTransmission.receive(result, peer: peer, hostPlatform: hostPlatform) { lastTypeTextResult = result }

            case .sessionPauseResult:
                receiveScenePause(try Wire.readJSON(SessionPauseResult.self, message.payload), peer: peer)

            case .sessionTermination:
                let term = try SessionTermination.read(message.payload)
                if term.operation == .ended {
                    hostEndReason = term.endReason
                }

            case .hostUpdateRestart:
                _ = try HostUpdateRestartNotice.read(message.payload)
                hostUpdateRestartStartedAt = SessionClock.uptime
                if let id = accountTargetID {
                    account?.invalidateCredential(for: id)
                }

            case .video:
                guard !requiresApplicationOnly else { throw DeskError.invalid("仅应用模式不能接收未绑定的视频") }
                let receivedAt = SessionClock.uptime
                let packet = try VideoPacket.decode(message.payload)
                let activeDecoder = self.decoder
                let frameMailbox = self.mailbox
                let frameToken = frameMailbox.activeConnectionToken
                frameMailbox.received(packet, connection: frameToken)
                if packet.codec == .av1,
                   ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue {
                    fallbackFromAV1(generation: generation)
                    return
                }
                activeDecoder.decode(packet) { [weak self, weak peer] result in
                    if case .success(let pixelBuffer) = result {
                        let w = CVPixelBufferGetWidth(pixelBuffer)
                        let h = CVPixelBufferGetHeight(pixelBuffer)
                        guard frameMailbox.offer(pixelBuffer, connectionToken: frameToken) else { return }
                        if let peer {
                            var ack = Data()
                            ack.put(packet.sequence)
                            peer.send(Message(.acknowledgement, ack))
                        }
                        Task { @MainActor [weak self] in
                            guard let self, self.attemptGeneration == generation else { return }
                            self.didDecodeVideo(width: w, height: h, codec: packet.codec, receivedAt: receivedAt)
                            self.sessionTools.record(packet, receivedAt: receivedAt)
                        }
                    } else if case .failure(let error) = result {
                        if error is VideoHDRDecodeError {
                            Task { @MainActor [weak self] in self?.fallbackFromHDR(generation: generation) }
                        } else if packet.codec == .av1 {
                            Task { @MainActor [weak self] in self?.fallbackFromAV1(generation: generation) }
                        }
                    }
                }

            default:
                break
            }
        } catch {
            peer.close(error.localizedDescription)
        }
    }

    private func synchronizeDisplayState(_ state: VideoStreamState) throws {
        try tuning?.synchronizeHostState(state)
        try relayQuality?.policy.synchronizeApplied(state.settings, size: (state.width, state.height), now: SessionClock.now)
        if relayQuality != nil, appliedSettings != state.settings { mediaSession?.updateSettings(state.settings) }
        updateCollaborationGeometry(state)
        videoWidth = state.width
        videoHeight = state.height
        appliedSettings = state.settings
        diagnosticExport?.update(settings: appliedSettings) { $0.codec = appliedCodec }
    }

    private func fallbackFromHDR(generation: UInt64) {
        guard attemptGeneration == generation, let peer = controlPeer,
              var videoTuning = tuning, videoTuning.acceptsMain10PQ else { return }
        videoTuning.acceptMain10PQ(false)
        try? sendNextQualityRequest(&videoTuning, via: peer)
        tuning = videoTuning
    }

    private func fallbackFromAV1(generation: UInt64) {
        guard attemptGeneration == generation, let peer = controlPeer,
              var videoTuning = tuning, videoTuning.desiredCodec == .av1 else { return }
        videoTuning.chooseCodec(.h264)
        try? sendNextQualityRequest(&videoTuning, via: peer)
        tuning = videoTuning
    }

    private func videoViewPermissionChanged() {
        let allowed = sessionTools.allows(.view)
        guard tuning?.setViewAllowed(allowed) == true else { return }
        if !allowed {
            relayQuality?.policy.rejectPending(now: SessionClock.now)
            queuedQualityPresetID = nil
            if pendingCursorRequestID != nil {
                pendingCursorRequestID = nil
                cursorRequested = false
            }
            return
        }
        if hostSupportsLiveSettings, let peer = controlPeer, var videoTuning = tuning {
            do { try sendNextQualityRequest(&videoTuning, via: peer) }
            catch { peer.close(error.localizedDescription) }
            tuning = videoTuning
        }
        if tuning?.pending == nil { requestIndependentCursorIfNeeded() }
    }

    private func requestIndependentCursorIfNeeded() {
        guard hostSupportsIndependentCursor, sessionTools.snapshot?.permissions.contains(.view) != false,
              !cursorRequested,
              tuning?.pending == nil,
              let peer = controlPeer else {
            return
        }
        let reqID = UUID()
        if let msg = try? CursorControl(.request, requestID: reqID, enabled: true).message() {
            cursorRequested = true
            pendingCursorRequestID = reqID
            peer.send(msg)
        }
    }

    private func syncPublishedCursorState(fromRemoteMove: Bool) {
        cursorEnabled = cursorState.enabled
        cursorImage = cursorState.image
        if fromRemoteMove, touchMode == .directTouch, !drivingVirtualMouse,
           let pos = cursorState.position, pos.insideDisplay {
            localCursorX = pos.x
            localCursorY = pos.y
        }
    }

    private func handleAccountControlFailure(reason: String, retryable: Bool, authenticated: Bool,
                                             allowsAlternate: Bool, securityFailure: Bool, proxyFailure: OutboundProxy.Failure?,
                                             handshakeTimedOut: Bool) -> Bool {
        guard let route = activeAccountRoute, let desktop = route.desktop, let target, !hostEndedExplicitly else { return false }
        let established = connectedAtUptime != nil
        let setupFailure = (proxyFailure as (any Error)?) ?? route.relayBridge?.setupFailure
        if route.kind == .publicDirect && !established && !isBackgrounded, let alternate = route.takeAlternate() {
            desktop.record(.failed)
            reopenAccountAfterFailure(alternate, reason: reason)
            return true
        }
        if !authenticated, (securityFailure || handshakeTimedOut), setupFailure == nil,
           let refresh = desktop.refreshCredential, !isBackgrounded {
            account?.invalidateCredential(for: route.target.uuid)
            reopenAccountAfterFailure({ try await refresh(!securityFailure) }, reason: reason)
            return true
        }
        let recoverable = !securityFailure && (setupFailure.map { MobileAccountRouteExecutor.canTryAlternate(after: $0) }
            ?? (established ? retryable || allowsAlternate : !authenticated && allowsAlternate))
        if recoverable {
            desktop.record(.failed)
            if let previous = restoreRelayNode, !established, !isBackgrounded {
                restoreRelayNode = nil
                selectedRelayNode = previous
                dialAttempt(attemptNumber: 1)
                return true
            }
            if !isBackgrounded, (!established || target.autoReconnect), let alternate = route.takeAlternate() {
                reopenAccountAfterFailure(alternate, reason: reason)
                return true
            }
            return false
        }
        let message = setupFailure?.localizedDescription ?? reason
        stopInternal(reason: message, resetTarget: false)
        return true
    }

    private func reopenAccountAfterFailure(_ open: @escaping @MainActor () async throws -> MobileAccountRoute, reason: String) {
        teardownActiveTransport(result: "failed", reason: reason)
        dialAttempt(attemptNumber: max(1, backoff.attempt)) { [weak account] in
            let route = try await open()
            guard let account else { route.close(); throw CancellationError() }
            try account.validate(route)
            return route
        }
    }

    private func handleIDControlFailure(reason: String, retryable: Bool, authenticated: Bool, allowsAlternate: Bool) -> Bool {
        guard let route = activeAccountRoute, route.offer != nil, route.reusedCredential,
              connectedAtUptime == nil, !idSessionStarting, let target else { return false }
        let setupFailed = route.relayBridge?.setupFailure != nil
        if !authenticated, allowsAlternate || setupFailed, let alternate = route.takeAlternate() {
            teardownActiveTransport(result: "failed", reason: reason)
            attemptGeneration &+= 1
            openAccountRoute(target: target, generation: attemptGeneration) { [weak account] in
                let route = try await alternate()
                guard let account else { route.close(); throw CancellationError() }
                try account.validate(route)
                return route
            }
        } else if !setupFailed {
            let message = retryable && !authenticated ? reason : MobileIDCodeRequired(previouslyAuthorized: true).localizedDescription
            stopInternal(reason: message, resetTarget: false)
            needsIDCode = true
        } else {
            return false
        }
        return true
    }

    private func handlePeerClosed(reason: String, peerRetryable: Bool) {
        defer { updateIdleTimer() }
        if let connectedSince = connectedAtUptime, SessionClock.uptime - connectedSince >= 30 {
            backoff.reset()
        }
        let applicationWasActive = remoteApplications.scoped
        let hadEstablishedSession = connectedAtUptime != nil
        let failedDirectAutomaticAttempt = !hadEstablishedSession
            && !usingRelayTransport
            && target?.relay?.strategy == .automatic
            && (target?.accountRelayID != nil || target?.relayAccessKey != nil)
            && (directProxy == nil || OutboundProxyRouting.required(.relay))
        let retainMandatoryRelay = usingRelayTransport && target?.relay?.strategy == .automatic
            && OutboundProxyRouting.required(.relay) && !OutboundProxyRouting.required(.direct)
        let idRoute = activeAccountRoute?.offer != nil
        let reusedAccountCredential = !idRoute && activeAccountRoute?.reusedCredential == true
        let usesAccountRouteSelection = activeAccountRoute?.desktop != nil
        reportReason = peerRetryable ? .network : .unknown
        teardownActiveTransport(result: hostEndedExplicitly ? "ok" : "failed", reason: reason)

        if applicationWasActive {
            mailbox.clear()
            phase = .ended(reason: hostEndReason ?? reason)
            return
        }
        if !hadEstablishedSession, reusedAccountCredential, !usesAccountRouteSelection, let id = accountTargetID {
            account?.invalidateCredential(for: id)
            if !isBackgrounded {
                dialAttempt(attemptNumber: max(1, backoff.attempt))
                return
            }
        }

        guard target != nil else {
            phase = .idle
            return
        }
        guard sessionPairingKey != nil else {
            phase = .ended(reason: reason)
            return
        }
        if let hostEndReason {
            mailbox.clear()
            phase = .ended(reason: hostEndReason)
            return
        }
        if idRoute, (target?.recordID ?? savedIDRecordID).flatMap({ store?.loadIDApproval(for: $0) }) == nil {
            needsIDCode = true
            phase = .ended(reason: reason)
            return
        }
        if failedDirectAutomaticAttempt {
            forceRelayNextAttempt = true
            dialAttempt(attemptNumber: max(1, backoff.attempt))
            return
        }
        if hostUpdateRestartStartedAt != nil, let id = accountTargetID {
            account?.invalidateCredential(for: id)
        }
        forceRelayNextAttempt = retainMandatoryRelay
        scheduleReconnect(reason: reason, hadEstablishedSession: hadEstablishedSession, peerRetryable: peerRetryable)
    }

    private func scheduleReconnect(reason: String, hadEstablishedSession: Bool, peerRetryable: Bool) {
        if teamDevice != nil {
            stopInternal(reason: reason, resetTarget: true)
            return
        }
        guard let target else { return }
        let shouldRetry = target.autoReconnect && (peerRetryable || hadEstablishedSession || hostUpdateRestartStartedAt != nil)
        guard shouldRetry else {
            phase = .ended(reason: reason)
            return
        }

        let delaySeconds: TimeInterval
        if let restartStart = hostUpdateRestartStartedAt,
           let fastDelay = HostUpdateRestartNotice.reconnectDelay(startedAt: restartStart, now: SessionClock.uptime) {
            delaySeconds = fastDelay
        } else {
            delaySeconds = backoff.next()
        }
        let attempt = max(1, backoff.attempt)
        let rounded = max(1, Int(ceil(delaySeconds)))

        if isBackgrounded {
            deferredReconnectReason = reason
            phase = .reconnecting(attempt: attempt, secondsRemaining: rounded, reason: reason)
            return
        }

        phase = .reconnecting(attempt: attempt, secondsRemaining: rounded, reason: reason)
        reconnectTask?.cancel()
        reconnectTask = Task { @MainActor [weak self] in
            var remaining = rounded
            while remaining > 0 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if Task.isCancelled { return }
                remaining -= 1
                if remaining > 0 {
                    self?.phase = .reconnecting(attempt: attempt, secondsRemaining: remaining, reason: reason)
                }
            }
            guard !Task.isCancelled else { return }
            self?.dialAttempt(attemptNumber: attempt + 1)
        }
    }

    private func bindRelayPath(_ bridge: RelayViewerBridge, generation: UInt64) {
        bridge.onPeerProbe = { [report = diagnosticExport] in report?.recordPeerProbe($0) }
        bridge.onPeerPath = { [weak self, weak bridge] state in
            DispatchQueue.main.async {
                guard let self, let bridge, self.relayBridge === bridge, self.attemptGeneration == generation else { return }
                self.relayPeerPathState = state
                self.mediaSession?.outerPeerPathChanged(direct: state.isDirect, localLAN: bridge.isDirectPrivateLAN, bridge: bridge)
                self.syncRelayBudget()
                self.refreshRelayPathLabel()
            }
        }
        bridge.onTicketRateLimit = { [weak self, weak bridge] _ in
            DispatchQueue.main.async {
                guard let self, let bridge, self.relayBridge === bridge, self.attemptGeneration == generation else { return }
                self.syncRelayBudget()
            }
        }
        bridge.onDatagramFailure = { [weak self, weak bridge] _ in
            DispatchQueue.main.async {
                guard let self, let bridge, self.relayBridge === bridge, self.attemptGeneration == generation else { return }
                self.mediaSession?.networkPathChanged()
            }
        }
    }

    private func bindRelayQuality(_ media: MediaSession, generation: UInt64) {
        media.onPathSwitch = { [weak self] _, _ in
            DispatchQueue.main.async {
                guard let self, self.attemptGeneration == generation else { return }
                self.relayQuality?.policy.resetObservation(now: SessionClock.now)
            }
        }
        media.onLocalNetwork = { [weak self] local in
            DispatchQueue.main.async {
                guard let self, self.attemptGeneration == generation else { return }
                self.relayQuality?.policy.setLocalNetwork(local, now: SessionClock.now)
            }
        }
        media.onReduceLoad = { [weak self] cause in
            DispatchQueue.main.async {
                guard let self, self.attemptGeneration == generation,
                      let next = self.relayQuality?.policy.reduceLoad(for: cause, severe: cause == .network,
                                                                    now: SessionClock.now) else { return }
                self.applyRelayQuality(next)
            }
        }
        media.onSample = { [weak self] sample in
            DispatchQueue.main.async {
                guard let self, self.attemptGeneration == generation else { return }
                let peer = self.relayVideo.punched
                self.relayBridge?.observeMediaLoss(peer ? sample.measuredLoss : nil)
                if let next = self.relayQuality?.policy.observe(sample, now: SessionClock.now) {
                    self.applyRelayQuality(next)
                }
            }
        }
    }

    private func syncRelayBudget() {
        if let next = relayQuality?.updateRoute(committedUDP: committedVideoPath.usesRelayDatagrams,
            direct: relayPeerPathState.isDirect, ticketKbps: relayBridge?.ticketRateLimitKbps, now: SessionClock.now) {
            applyRelayQuality(next)
        }
    }

    private func applyRelayQuality(_ settings: StreamSettings) {
        guard let peer = controlPeer, var videoTuning = tuning,
              relayQuality?.apply(settings, to: &videoTuning, now: SessionClock.now) == true else { return }
        do { try sendNextQualityRequest(&videoTuning, via: peer) }
        catch { peer.close(error.localizedDescription) }
        tuning = videoTuning
    }

    private func commitVideoPath(_ path: MediaSession.DiagnosticVideoPath) {
        committedVideoPath = path
        if usingRelayTransport {
            syncRelayBudget()
            refreshRelayPathLabel()
        } else {
            let tailnet = activeTailnetBridge != nil || activeAccountRoute?.kind == .line
            diagnosticExport?.update { $0.mediaRoute = path.diagnosticMedia(relayControl: false, directPeer: false, tailnet: tailnet) }
        }
    }

    private func refreshRelayPathLabel() {
        guard usingRelayTransport, case .committed = committedVideoPath else { return }
        let video = relayVideo
        mediaPathLabel = video.label
        diagnosticExport?.update { $0.mediaRoute = video.media }
    }

    @Published private(set) var cellularPath = false

    private func startNetworkMonitor() {
        stopNetworkMonitor()
        let monitor = NWPathMonitor()
        networkMonitor = monitor
        monitor.pathUpdateHandler = { [weak self, weak monitor] path in
            let sig = "\(path.status):" + path.availableInterfaces.map { "\($0.type)-\($0.name)" }.joined(separator: ",")
            let cellular = path.status == .satisfied && path.usesInterfaceType(.cellular) &&
                !path.usesInterfaceType(.wifi) && !path.usesInterfaceType(.wiredEthernet)
            Task { @MainActor [weak self, weak monitor] in
                guard let self, let monitor, self.networkMonitor === monitor else { return }
                if self.cellularPath != cellular { self.cellularPath = cellular }
                let previous = self.lastNetworkSignature
                self.lastNetworkSignature = sig
                guard previous != nil, previous != sig, path.status == .satisfied else { return }
                if self.phase == .connected {
                    self.mediaSession?.networkPathChanged()
                } else if case .reconnecting = self.phase, !self.isBackgrounded {
                    self.retryNow()
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "quietdesk.mobile.pathmonitor"))
    }

    private func stopNetworkMonitor() {
        networkMonitor?.cancel()
        networkMonitor = nil
        if cellularPath { cellularPath = false }
        lastNetworkSignature = nil
    }

    private func teardownActiveTransport(result: String = "ok", reason: String = "") {
        textTransmission.cancel()
        if phase == .connected { needsReconnectFrame = true }
        pauseDeadline?.cancel()
        pauseDeadline = nil
        pauseTransmission = SessionPauseTransmission()
        freshFrameAfter = nil
        hostSupportsPause = false
        isPaused = false
        isResuming = false
        #if os(iOS)
        pushToTalk.disconnect()
        #endif
        collaboration.disconnect()
        updateCollaborationGeometry(nil)
        presentedFrame = nil
        managedScreenshotLocked = false
        lockedScreenshotStream = nil
        newestCanvas = 0
        newestCanvasBinding = nil
        if hasPresentedDesktop { hasPresentedDesktop = false }
        if compactViewing { compactViewing = false }
        mailbox.retireConnection()
        let oldExtensions = extensions
        extensions = nil
        awaitingCapabilityOffer = false
        oldExtensions?.end()
        accountTask?.cancel()
        accountTask = nil
        let accountRoute = activeAccountRoute
        activeAccountRoute = nil
        accountLineLabel = nil
        accountLinePath = nil
        nextAccountLinePathProbe = 0
        accountRouteSelectionReason = nil
        if let accountRoute, accountRoute.offer == nil, let started = accountSessionStartedAt, let account {
            let report = MobileAccountSessionReport(peer: accountRoute.target.uuid.uuidString.lowercased(),
                                                    route: accountRoute.auditRoute, startedAt: started,
                                                    endedAt: max(started, Int64(Date().timeIntervalSince1970)),
                                                    result: result, reason: String(reason.prefix(42)))
            Task { let _: MobileAccountReportReply? = try? await account.call("account.session.report", params: report) }
        }
        accountSessionStartedAt = nil
        idSessionStarting = false
        awaitingIDConfirmation = false
        approvalTask?.cancel()
        approvalTask = nil
        pendingApprovedConnection = nil
        requestingConnectionApproval = false
        comparisonCode = nil
        comparisonConfirmed = false
        let media = mediaSession
        let peer = controlPeer
        if let peer, diagnosticExport != nil {
            var total = reportTraffic ?? TrafficTotals()
            try? total.add(peer.trafficMeter.snapshot().totals)
            reportTraffic = total
        }
        let clip = clipboardCoordinator
        let bridge = relayBridge
        let tnBridge = activeTailnetBridge
        mediaSession = nil
        controlPeer = nil
        clipboardCoordinator = nil
        relayBridge = nil
        activeTailnetBridge = nil
        tuning = nil
        relayQuality = nil
        committedVideoPath = .preparing
        queuedQualityPresetID = nil
        pendingAudioRequestID = nil
        pendingDisplayRequestID = nil
        effectsMemory.cancel()
        if !diagnosticEndingLocally, supportsSessionLock, sessionEffects.lockOnDisconnect {
            lockReport = "连接已中断，无法确认锁屏结果；重新连接后会显示被控端是否处于锁屏。"
        }
        sessionEffects = SessionEffectsState()
        sessionEffectsError = nil
        audioPlayer.stop()
        remoteAudioEnabled = false
        remoteAudioPending = false
        pendingFileOffer = nil
        portMappingTraffic?.setDesktopActive(false)
        clip?.stop()
        media?.stop()
        peer?.close("会话结束")
        if accountRoute?.relayBridge == nil { bridge?.stop() }
        if let tnBridge {
            tailnet?.closeBridge(tnBridge)
        }
        accountRoute?.close(result: result == "ok" && connectedAtUptime != nil ? .ok : .failed)
        decoder.stop()
    }

    private func stopInternal(reason: String?, resetTarget: Bool) {
        attemptGeneration &+= 1
        reconnectTask?.cancel()
        reconnectTask = nil
        deferredReconnectReason = nil
        if resetTarget {
            idAddress = nil
            sessionMembership = nil
            teamDevice = nil
            idSecret = nil
            needsIDCode = false
            savedIDRecordID = nil
            target = nil
            sessionPairingKey = nil
            accountTargetID = nil
            selectedRelayNode = nil
            restoreRelayNode = nil
            relaySwitchAllowed = false
            knownAccountRevocations.removeAll()
            accountSessionPreviouslyEstablished = false
            accountRequiresProxy = false
            accountObservation?.cancel()
            accountObservation = nil
            stopNetworkMonitor()
        }
        stickyModifiers.clearAll()
        physicalModifierFlags = 0
        isDraggingButton = nil
        teardownActiveTransport()
        mailbox.clear()
        needsReconnectFrame = false
        usingRelayTransport = false
        relayPeerPathState = .relay
        phase = reason.map { .ended(reason: $0) } ?? .idle
        updateIdleTimer()
    }

    private func updateIdleTimer() {
        #if os(iOS)
        let keepAwake = !isBackgrounded && phase == .connected
        if UIApplication.shared.isIdleTimerDisabled != keepAwake {
            UIApplication.shared.isIdleTimerDisabled = keepAwake
        }
        #endif
    }
}

private struct MobileAccountSessionReport: Encodable {
    let peer: String
    let role = "viewer"
    let mode = "account"
    let route: String
    let startedAt: Int64
    let endedAt: Int64
    let result: String
    let reason: String
}

private struct MobileAccountReportReply: Decodable {
    let ok: Bool
}
