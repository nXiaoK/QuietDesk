import CoreGraphics
import Foundation
import QuietDeskCore

final class HostInputGate: @unchecked Sendable {
    struct Snapshot {
        var closed = false
        var sessionReady = false
        var canInject = false
        var desktopActionRunning = false
        var permissions: SessionPermissionGate?
        var injector: InputInjector?
        var application: MacApplicationInput?
        var allowsApplicationText = false
        var onApplicationKey: (@MainActor @Sendable (UUID) -> Void)?
        var onScrollBegan: (@Sendable () -> Void)?
        var switchingApplicationInputSource = false
        var unlocker: HostScreenUnlocker?
        var textTyper: HostTextTyper?
    }

    private let lock = NSLock()
    private var state = Snapshot()
    private var idleLock: ManagedDesktopIdleLock?

    func armIdleLock(seconds: Int) {
        lock.withLock { idleLock = ManagedDesktopIdleLock(seconds: seconds, now: .now) }
    }

    func allowsManagedTraffic() -> Bool {
        lock.withLock { !state.closed && (idleLock?.evaluate(at: .now) ?? true) }
    }

    func idleChallenge() -> UUID? {
        lock.withLock {
            idleLock?.evaluate(at: .now)
            return idleLock?.challenge
        }
    }

    func resumeIdleLock(_ challenge: UUID) -> Bool {
        lock.withLock { !state.closed && idleLock?.resume(challenge: challenge, at: .now) == true }
    }

    func update(_ body: (inout Snapshot) -> Void) {
        lock.withLock { body(&state) }
    }

    func snapshot() -> Snapshot {
        lock.withLock { state }
    }

    func authorizeInput(epoch: UUID?, applicationEpoch: UUID? = nil) -> SessionPermissionTicket? {
        lock.withLock {
            guard state.canInject, !state.desktopActionRunning, state.application?.epoch == applicationEpoch,
                  let gate = state.permissions,
                  let ticket = gate.authorize(.input, for: gate.binding),
                  idleLock?.recordInput(at: .now, epoch: epoch) ?? true else { return nil }
            return ticket
        }
    }

    func receiveImmediate(_ item: HostImmediateInputQueue.Item) throws -> InputFeedback? {
        // AppKit hit-testing can need the main thread. Never wait on it inside either
        // the input lock or the permission gate. Revalidate the session and scope below.
        let candidate = item.permission != nil && item.input.applicationEpoch != nil ? snapshot().application : nil
        let destination = candidate?.destination(for: item.input)
        return try lock.withLock {
            let input = item.input
            // TCP waits for the source switch. Ignore concurrent motion datagrams while
            // the input-context panel temporarily owns focus, without releasing the keyboard.
            guard state.sessionReady, !state.desktopActionRunning, !state.switchingApplicationInputSource else { return nil }
            if (state.unlocker?.typing == true || state.textTyper?.typing == true),
               [.keyDown, .keyUp, .flags].contains(input.kind) { return nil }
            if input.kind == .scroll {
                DiagnosticLog.shared.count(.scrollReceived)
                if !state.canInject { DiagnosticLog.shared.count(.scrollSuppressed) }
            }
            guard state.canInject, idleLock?.evaluate(at: .now) ?? true, let gate = state.permissions, let ticket = item.permission else { return nil }
            var feedback: InputFeedback?
            try gate.perform(ticket, requiring: .input) {
                guard state.application?.epoch == input.applicationEpoch else { return }
                if let application = state.application, application !== candidate || destination == nil {
                    state.injector?.releaseAllOnInputQueue()
                    return
                }
                if input.applicationText != nil {
                    guard state.allowsApplicationText, state.application?.layout.windowID != nil, !item.fromDatagram else { return }
                }
                let target = destination.map { InputInjector.PointerTarget(id: $0.id, bounds: $0.bounds) }
                feedback = try state.injector?.receiveImmediateOnInputQueue(input, validated: true, fromDatagram: item.fromDatagram,
                                                                             target: target)
                if input.kind == .scroll, input.scrollPhase == .began, state.injector != nil {
                    state.onScrollBegan?()
                }
                if input.kind == .keyDown, input.applicationText == nil, let epoch = input.applicationEpoch,
                   !(state.allowsApplicationText && state.application?.layout.windowID != nil),
                   CGEventFlags(rawValue: input.flags).intersection([.maskCommand, .maskControl]).isEmpty,
                   let notify = state.onApplicationKey, state.injector != nil {
                    Task { @MainActor in notify(epoch) }
                }
            }
            return feedback
        }
    }

    func close() {
        lock.withLock { state = Snapshot(closed: true) }
    }
}

// These resources belong to one connection. Reconnect intent and UI state live in DeskModel.
@MainActor
final class HostSession {
    let directPaste = MacDirectPaste(host: true)
    let candidates = MacApplicationCandidates()
    let extensions = AppleSessionExtensions()
    let collaboration = MacCollaboration()
    let controlHandoff = MacControlHandoff()
    let reverseShare = MacReverseShare(role: .originalHost)
    let camera = MacSessionCamera(source: AVSessionCameraSource())
    let pdfPrint = MacSessionPDFPrint(host: true)
    let serialBridge = MacSerialBridge(host: true)
    var serialPanel: MacSerialBridgePanel?
    let terminal = MacInteractiveTerminal(host: true)
    var terminalPanel: MacInteractiveTerminalPanel?
    var tools: MacHostSessionTools?
    var recordingNoticePanel: RecordingNoticePanel?
    var appliedPreset: SessionQualityPreset?
    let inputGate: HostInputGate
    let applications: MacApplicationSources
    private let key: PairingKey?
    var authenticatedCredentialID: UUID? { key?.approvedConnectionID }
    private(set) var peer: Peer?
    private(set) var canControl = false
    var controlStatusSubscribed = false
    private(set) var captureCleanup: Task<Void, Never>?

    init(peer: Peer? = nil, key: PairingKey? = nil,
         inputGate: HostInputGate = HostInputGate(), applicationOnly: Bool = false) {
        applications = MacApplicationSources(applicationOnly: applicationOnly)
        self.peer = peer
        self.key = key
        self.inputGate = inputGate
    }
    let startupDeadline = ConnectionStartupDeadline()
    var startupPhase = DiagnosticLog.StartupPhase.sessionPreparation
    var terminationSubscribed = false
    var presentationID: UUID?
    var screenWall = false
    var connectionID: UUID?
    var inboundLabel = "控制端"
    var updateCheckReady = false
    var qualityProbeActive = false
    var viewerSupportsUpdateRestart = false
    var usesRelayControl = false
    var media: MediaSession?
    var mediaPrepared = false
    let cursorID = UUID()
    var cursorEpoch: UInt32 = 0
    var cursorEnabled = false
    var cursorSubscribed = false
    var cursorTask: Task<Void, Never>?
    var cursorSampler: HostCursorSampler?
    var cursorShapeRevision: UInt64 = 0
    var cursorPositionSequence: UInt64 = 0
    var audioEpoch: UInt32 = 0
    var audioEnabled = false
    var audioTask: Task<Void, Never>?
    var audioTaskID: UUID?
    var audioSender: HostAudioSender?
    var streamer: ScreenStreamer?
    var injector: InputInjector?
    private(set) var captureTask: Task<Void, Never>?
    var capturedDisplay: DisplaySnapshot?
    var displayUpdatesSubscribed = false
    var preferredDisplayIDOverride: UInt32?
    var keepsDisplay = false
    var publishesDisplayBinding = false
    var displayTask: Task<Void, Never>?
    var displaySwitchRequestID: UUID?
    var pendingAutomaticDisplayRefresh = false
    var lastSentDisplays: [RemoteDisplayInfo] = []
    var settingsTask: Task<Void, Never>?
    var settingsRequestID: UUID?
    var videoViewport: VideoViewport?
    var effects: HostSessionEffects?
    var effectsTask: Task<Void, Never>?
    var pauseTask: Task<Void, Never>?
    var paused = false
    /// The controller paused picture and sound but keeps steering this Mac with its keyboard and pointer.
    var pausedKeepsInput = false
    var pauseBlocksInput: Bool { paused && !pausedKeepsInput }
    var deviceIdentityAdvertised = false
    var remoteDeviceID: UUID?
    var accountConnection: AccountHostSession?
    var connectionReport: ConnectionReportRecorder?
    /// The viewer got in with the unattended password, so its input stands in for someone at this Mac.
    var unattendedOperator = false
    var organizationPolicy: OrganizationSessionPolicy?
    var managedIdleTask: Task<Void, Never>?
    var managedIdleNotice: ManagedDesktopRecovery?
    var managedIdleLocked = false
    var managedInputEpoch: UUID?
    var qualityProbeRequested = false
    var desktopActions: RemoteDesktopActionExecutor?
    var desktopActionTask: Task<Void, Never>?
    var lastDesktopActionResult: DesktopActionResult?
    var unlocker: HostScreenUnlocker?
    var unlockTask: Task<Void, Never>?
    var textTyper: HostTextTyper?
    var typeTextRequestID: UUID?
    var typeTextTask: Task<Void, Never>?
    private var initialSettingsContinuation: CheckedContinuation<StreamSettingsRequest?, Never>?
    private var initialSettingsTimeout: Task<Void, Never>?

    @discardableResult
    func updateControl(accessibilityGranted: Bool, locallyAllowed: Bool) -> Bool {
        let allowed = accessibilityGranted && permitsRemoteControl(locallyAllowed: locallyAllowed)
        guard allowed != canControl else { return false }
        canControl = allowed
        return true
    }

    func permitsRemoteControl(locallyAllowed: Bool) -> Bool {
        presentationID == nil && !screenWall && !managedIdleLocked && locallyAllowed && organizationPolicy?.denyControl != true
    }

    nonisolated func acceptsAuxiliary(key: PairingKey) -> Bool {
        !inputGate.snapshot().closed && self.key?.data == key.data
            && self.key?.approvedConnectionID == key.approvedConnectionID
    }

    func prepareCapture(after effectsCleanup: Task<Void, Never>?, and captureCleanup: Task<Void, Never>?,
                        perform: @escaping @MainActor (HostSession) async -> Void) {
        captureTask = Task { [weak self] in
            await effectsCleanup?.value
            await captureCleanup?.value
            guard let self else { return }
            defer { self.startupDeadline.cancel(); self.captureTask = nil }
            guard !self.inputGate.snapshot().closed else { return }
            await perform(self)
        }
    }

    func syncInput(ready: Bool, approvalBlocksInput: Bool) {
        inputGate.update { snapshot in
            guard !snapshot.closed else { return }
            let ready = ready && peer != nil
            snapshot.sessionReady = ready
            snapshot.canInject = ready && canControl && !pauseBlocksInput && pauseTask == nil && displayTask == nil && !approvalBlocksInput
            if applications.needsSelection || applications.awaitingBinding || applications.active?.focused == false
                || (applications.scoped && paused) { snapshot.canInject = false }
            snapshot.desktopActionRunning = desktopActionTask != nil
            snapshot.permissions = tools?.gate
            snapshot.application = applications.active?.input
            snapshot.allowsApplicationText = extensions.capabilities?.negotiated.isSuperset(of: [
                .sessionPermissions, .remoteApplication, .applicationText
            ]) == true
            snapshot.injector = injector
            snapshot.onScrollBegan = { [weak streamer] in streamer?.noteScrollBegan() }
            snapshot.unlocker = unlocker
            snapshot.textTyper = textTyper
        }
    }

    private var sourceSwitchTask: Task<InputFeedback?, Error>?
    var pendingInputCleanup: [Task<Void, Never>] {
        var tasks = [desktopActionTask, unlockTask, typeTextTask].compactMap { $0 }
        if let sourceSwitchTask {
            tasks.append(Task { _ = await sourceSwitchTask.result })
        }
        return tasks
    }

    func switchInputSource(_ input: RemoteInput, permission: SessionPermissionTicket?,
                           applicationAllowed: @escaping @MainActor () -> Bool) async throws -> InputFeedback? {
        let state = inputGate.snapshot()
        guard input.kind == .switchInputSource, sourceSwitchTask == nil, let permission,
              let injector = state.injector, state.application?.epoch == input.applicationEpoch else { return nil }
        let application = state.application
        func authorized() -> Bool {
            let current = inputGate.snapshot()
            guard current.canInject, !current.desktopActionRunning, inputGate.allowsManagedTraffic(),
                  current.injector === injector, current.application === application,
                  current.permissions?.perform(permission, requiring: .input, {}) == true else { return false }
            if application == nil { return !applications.scoped }
            return applications.active?.input === application && applications.active?.focused == true
                && !applications.awaitingBinding && !applications.switching
                && current.textTyper?.typing != true && current.unlocker?.typing != true && applicationAllowed()
        }
        guard authorized() else { return nil }
        if application != nil {
            candidates.stop()
            inputGate.update { $0.switchingApplicationInputSource = true }
        }
        let task = Task<InputFeedback?, Error> { @MainActor in
            try Task.checkCancellation()
            guard authorized() else { return nil }
            return try await injector.receive(input, validated: true) {
                authorized() && (application?.accepts(input) ?? true)
            }
        }
        sourceSwitchTask = task
        defer {
            sourceSwitchTask = nil
            if application != nil { inputGate.update { $0.switchingApplicationInputSource = false } }
        }
        let feedback = try await task.value
        return authorized() ? feedback : nil
    }

    func suspendInput() {
        candidates.stop()
        directPaste.cancel()
        sourceSwitchTask?.cancel()
        desktopActionTask?.cancel()
        desktopActions?.cancel()
        unlockTask?.cancel()
        typeTextTask?.cancel()
        injector?.releaseAll()
    }

    func end(lockAfterSession: Bool) {
        guard peer != nil else { return }
        peer = nil
        inputGate.close()
        applications.end()
        managedIdleTask?.cancel()
        canControl = false
        suspendInput()
        extensions.end()
        startupDeadline.cancel()
        media?.stop()
        cursorTask?.cancel()
        cursorSampler?.stop()
        pauseTask?.cancel()
        effectsTask?.cancel()
        settingsTask?.cancel()
        captureTask?.cancel()
        cancelInitialSettingsWait()
        displayTask?.cancel()
        audioTask?.cancel()
        audioSender?.stop()

        if let lock = effects?.endSession(lockRequested: lockAfterSession) {
            Task {
                let failure = await lock.value
                DiagnosticLog.shared.record(.screenLock, role: .host, state: failure == nil ? .succeeded : .failed)
            }
        }
        if let streamer {
            DiagnosticLog.shared.record(.captureStopped, role: .host)
            let startup = captureTask
            captureCleanup = Task {
                await streamer.stop()
                await startup?.value
            }
        }
    }

    var isAwaitingInitialSettings: Bool {
        initialSettingsContinuation != nil
    }

    func awaitInitialSettings(grace: Duration) async -> StreamSettingsRequest? {
        cancelInitialSettingsWait()
        return await withCheckedContinuation { continuation in
            initialSettingsContinuation = continuation
            initialSettingsTimeout = Task { [weak self] in
                do { try await Task.sleep(for: grace) } catch { return }
                self?.resolveInitialSettings(nil)
            }
        }
    }

    func resolveInitialSettings(_ request: StreamSettingsRequest?) {
        initialSettingsTimeout?.cancel()
        initialSettingsTimeout = nil
        guard let continuation = initialSettingsContinuation else { return }
        initialSettingsContinuation = nil
        continuation.resume(returning: request)
    }

    func cancelInitialSettingsWait() {
        resolveInitialSettings(nil)
    }
}

extension SessionPauseTransmission {
    var viewerAcknowledgedPauseStatus: String {
        if inputOnly { return "" }
        if desiredPaused { return "空闲暂停 · 加密会话仍保持" }
        if freshFrameToken != nil { return "正在等待恢复后的新画面…" }
        return isResuming ? "正在恢复画面…" : ""
    }

    func viewerPausePresentation(mayView: Bool, status: String) -> (title: String, detail: String, canResume: Bool) {
        guard mayView else { return ("等待观看权限", "正在等待共享端恢复观看权限", false) }
        let title = isResuming ? "正在恢复连接画面…" : "空闲暂停"
        let detail = status.isEmpty ? "窗口离开前台已满 10 分钟，已暂停画面与自动剪贴板。" : status
        return (title, detail, pending == nil && freshFrameToken == nil && !isResuming)
    }

    mutating func leaveUnavailableInputOnly(available: Bool) -> Bool {
        guard inputOnly, !available else { return false }
        choose(paused: false)
        return true
    }

    mutating func nextViewerRequest(mayView: Bool) -> SessionPauseRequest? {
        guard desiredPaused || mayView else { return nil }
        return nextRequest()
    }
}

@MainActor
final class ViewerSession {
    let directPaste = MacDirectPaste(host: false)
    let applications = RemoteApplicationViewer()
    let tools = ViewerSessionTools()
    let camera = MacSessionCamera()
    let pdfPrint = MacSessionPDFPrint(host: false)
    let serialBridge = MacSerialBridge(host: false)
    var serialPanel: MacSerialBridgePanel?
    let terminal = MacInteractiveTerminal(host: false)
    var terminalPanel: MacInteractiveTerminalPanel?
    var presetCapabilities: SessionPresetCapabilities?
    var selectedPreset: SessionQualityPreset?
    var selectedPresetPlan: SessionPresetPlan?
    var didChooseVideoManually = false
    var pendingVideoUsesPresetCeiling = false
    var pendingPreset: (preset: SessionQualityPreset, settings: StreamSettings)?
    let extensions = AppleSessionExtensions()
    let collaboration = MacCollaboration()
    let controlHandoff = MacControlHandoff()
    let reverseShare = MacReverseShare(role: .originalViewer)
    struct HostUpdateWait {
        let version: String
        let startedAt: TimeInterval
        var deadline: TimeInterval { startedAt + HostUpdateRestartNotice.maximumWaitSeconds }
        var status: String { "被控端正在更新至 v\(version) 并重启，等待自动重连…" }
    }

    let helloDeadline = ConnectionStartupDeadline()
    // Keep the authenticated mapping identity available if the saved route is deleted while connected.
    var mappingRecordID: UUID?
    var mappingHostDeviceID: UUID?
    var relayBridge: RelayViewerBridge?
    var mediaRelayBridge: RelayViewerBridge?
    var directProxy: OutboundProxy?
    var usesRelayControl = false
    var closeTailnetBridge: (() -> Void)?
    var tailnetBridge: EmbeddedTailnet.Bridge?
    var transportHost: String?
    var transportPort: UInt16?
    var relayTargetVerified = false
    var relayFallbackRequested = false
    var cursorRequestID: UUID?
    var cursorRequestedEnabled = false
    var cursorConfigured = false
    var cursorTimeout: Task<Void, Never>?
    var audioRequestID: UUID?
    var audioRequestedEnabled = false
    var audioTimeout: Task<Void, Never>?
    var audioPlayer: ViewerAudioPlayer?
    var media: MediaSession?
    var mediaReceiver: MediaCanvasReceiver?
    var mediaCommitted = false
    var pointerSequence: UInt64 = 0
    var managedInputEpoch: UUID?
    var mediaQuality: MediaQualityPolicy?
    var videoPath: MediaSession.DiagnosticVideoPath = .preparing
    var videoRoute: MediaSession.VideoRoute?
    var supportsSubMegabitVideo = false
    var manualVideoChoice: StreamSettings?
    /// Identifies this session's video route for the starting-bitrate memory; nil when it takes no part.
    var startingBitrateRoute: String?
    var automaticVideoSettings: StreamSettings?
    var automaticVideoAdjustment: MediaQualityPolicy.Adjustment?
    var terminationSubscribed = false
    var hostUpdateRestartNegotiated = false
    var awaitingHostUpdate: HostUpdateWait?
    var helloReceived = false
    var stableTask: Task<Void, Never>?
    var clipboardPullTimeout: Task<Void, Never>?
    var clipboardPullPending = false
    var videoDebounceTask: Task<Void, Never>?
    var videoViewportTask: Task<Void, Never>?
    var initialViewportSettleTask: Task<Void, Never>?
    var awaitingInitialViewport = false
    var expectsInitialVideoConfirmation = false
    var supportsVideoViewport = false
    var videoRequestTimeout: Task<Void, Never>?
    var pendingVideoPreferenceCanSave = true
    var effectsRequestID: UUID?
    var effectsRequestTimeout: Task<Void, Never>?
    var pauseRequestTimeout: Task<Void, Never>?
    var lastLatencyAt: TimeInterval?
    var restoreCanvasFocusAfterIdle = false
    var desktopActionRequest: DesktopActionRequest?
    var desktopActionTimeout: Task<Void, Never>?
    var displayUpdatesSubscribed = false
    var displaySwitchRequestID: UUID?
    var displaySwitchTimeout: Task<Void, Never>?
    var unlockRequestID: UUID?
    var unlockAutomatic = false
    var unlockStateTask: Task<Void, Never>?
    var unlockTask: Task<Void, Never>?
    var unlockTimeout: Task<Void, Never>?
    var typeTextRequestID: UUID?
    var typeTextCharacterCount = 0
    var typeTextTimeout: Task<Void, Never>?
}
