import AppKit
import Combine
import CryptoKit
import Network
import ScreenCaptureKit
import UniformTypeIdentifiers
import IOKit.hid
import ImageIO
@preconcurrency import QuietDeskCore

@MainActor
final class DeskModel: ObservableObject, Identifiable {
    enum Mode: String, CaseIterable { case viewer = "连接家里 Mac", host = "共享这台 Mac" }
    let sessionID = UUID()
    nonisolated var id: UUID { sessionID }
    /// Each model keeps one role for its lifetime; multiple viewer session models may run alongside the host.
    let mode: Mode
    unowned let services: DeskServices
    @Published var address = UserDefaults.standard.string(forKey: "remoteAddress") ?? ""
    @Published var port = UserDefaults.standard.string(forKey: "remotePort") ?? "5908"
    @Published var viewerCode = ""
    @Published var viewerApplicationOnly = false
    var usesApplicationOnly: Bool { viewerApplications.applicationOnly || lastSessionLaunch?.applicationOnly == true }
    @Published private(set) var relayEnabled = UserDefaults.standard.bool(forKey: "relayEnabled")
    /// Relay nodes this Mac registers on while sharing and may connect through. The first is also kept
    /// under the single-node key, so an older version still finds a node.
    @Published private(set) var manualRelayNodes = DeskModel.loadRelayNodes()
    @Published private(set) var manualRelayNodeNames = DeskModel.loadRelayNodeNames()
    @Published private var syncedRelayNodes: [AccountRelayConfig] = []
    private var relayAccountScope: RelayAccountScope?
    var accountRelayNodes: [AccountRelayConfig] {
        syncedRelayNodes.filter { config in
            guard let endpoint = try? config.endpoint() else { return false }
            return !manualRelayNodes.contains(endpoint.address)
        }
    }
    var relayNodes: [String] {
        manualRelayNodes + accountRelayNodes.compactMap { try? $0.endpoint().address }
    }
    var relayNodeNames: [String: String] {
        accountRelayNodes.reduce(into: manualRelayNodeNames) { result, config in
            if let endpoint = try? config.endpoint() {
                result[endpoint.address] = RelayNodeNaming.sanitize(config.name)
            }
        }
    }
    typealias RelayNodeInformation = (versionStatus: RelayNodeVersionStatus, serverVersion: String?, capabilities: Set<String>)
    @Published private(set) var relayNodeInfos: [String: RelayNodeInformation] = [:]
    @Published private(set) var targetRelayOnlineByNode: [UUID: [String: Bool?]] = [:]
    private var targetRelayInspectionErrors: [UUID: [String: String]] = [:]
    private var targetRelayMeasuredAt: [UUID: TimeInterval] = [:]
    private var relayProbeRequests = Set<UUID?>()
    private var relayConfigurationRevision = UUID()
    private var relaySelectionTask: Task<Void, Never>?
    var relayAddress: String { relayNodes.first ?? "" }
    /// The viewer's node choice: empty picks the node with the best measured connection.
    var relayNodeChoice: String {
        get { services.relayNodeChoice }
        set { services.setRelayNodeChoice(newValue, manual: manualRelayNodes.contains(newValue)) }
    }
    @Published private(set) var relayNodeMeasurements: [String: RelayNodeProbe.Measurement] = [:]
    @Published private(set) var relayProbing = false
    private var relayMeasuredAt: TimeInterval?
    @Published private(set) var relayDeviceID = UserDefaults.standard.string(forKey: "relayDeviceID") ?? ""
    @Published var targetRelayDeviceID = UserDefaults.standard.string(forKey: "targetRelayDeviceID") ?? ""
    @Published var relayStrategy = RelayConnectionStrategy(rawValue: UserDefaults.standard.string(forKey: "relayStrategy") ?? "") ?? .direct
    @Published private(set) var relayHostStatus = "未开启中继共享"
    @Published private(set) var controlTransportStatus = "尚未连接"
    @Published var hostCode = ""
    @Published private(set) var hostCodeNeedsSetup = false
    @Published private(set) var approvedConnectionDevices: [ApprovedConnectionDevice] = []
    @Published private(set) var approvedConnectionStorageError: String?
    @Published var hostPort = UserDefaults.standard.string(forKey: "listenPort") ?? "5908" {
        didSet { UserDefaults.standard.set(hostPort, forKey: "listenPort") }
    }
    @Published private(set) var accountPublicEndpoint: AccountPublicDirectEndpoint? = {
        let defaults = UserDefaults.standard
        guard let ip = defaults.string(forKey: "accountPublicDirectIP"),
              let port = UInt16(exactly: defaults.integer(forKey: "accountPublicDirectPort")) else { return nil }
        return AccountPublicDirectEndpoint(ip: ip, port: port)
    }()

    func setAccountPublicEndpoint(_ endpoint: AccountPublicDirectEndpoint?) {
        accountPublicEndpoint = endpoint
        UserDefaults.standard.set(endpoint?.ip, forKey: "accountPublicDirectIP")
        UserDefaults.standard.set(endpoint.map { Int($0.port) }, forKey: "accountPublicDirectPort")
        services.resetReverseDirectBackoff()
        publishAccountHost()
    }
    /// The default quality of new sessions the owner chose; nil leaves it to `StreamSettings.automaticDefault`
    /// and to viewers on a local network, which are told so.
    @Published private(set) var chosenSettings: StreamSettings?
    var settings: StreamSettings {
        get { chosenSettings ?? .automaticDefault }
        set {
            chosenSettings = newValue
            if let data = try? JSONEncoder().encode(newValue.highRefreshCompatible) { UserDefaults.standard.set(data, forKey: "streamSettings") }
            if newValue.framesPerSecond > 60, let data = try? JSONEncoder().encode(newValue) {
                UserDefaults.standard.set(data, forKey: "higherFrameRateStreamSettings")
            } else { UserDefaults.standard.removeObject(forKey: "higherFrameRateStreamSettings") }
        }
    }
    /// Returns the default quality of new sessions to the automatic one.
    func useAutomaticDefaultQuality() {
        guard chosenSettings != nil else { return }
        chosenSettings = nil
        UserDefaults.standard.removeObject(forKey: "streamSettings")
        UserDefaults.standard.removeObject(forKey: "higherFrameRateStreamSettings")
    }
    @Published var displayID = CGMainDisplayID()
    @Published private(set) var displayFallbackNotice: String?
    @Published private(set) var screens: [(id: CGDirectDisplayID, name: String)] = []
    @Published var active = false {
        didSet {
            if mode == .host, active != oldValue {
                refreshFileTransferHost()
                publishAccountHost()
            }
        }
    }
    @Published var working = false
    @Published var connected = false {
        didSet {
            if mode == .viewer, !screenWallViewer, connected != oldValue { services.notifyMappingSessionsChanged(excluding: self) }
        }
    }
    @Published private(set) var mappingHosting = false
    @Published private(set) var mappingHostingStatus = "独立映射服务已关闭"
    @Published var hostFileTransferEnabled = UserDefaults.standard.object(forKey: "hostFileTransferEnabled") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(hostFileTransferEnabled, forKey: "hostFileTransferEnabled")
            if !hostFileTransferEnabled { setFileTransferHosting(false) }
            refreshFileTransferHost()
        }
    }
    @Published var hostFileTransferRestrictedToReceivedFiles = UserDefaults.standard.bool(forKey: "hostFileTransferRestrictedToReceivedFiles") {
        didSet {
            guard hostFileTransferRestrictedToReceivedFiles != oldValue else { return }
            UserDefaults.standard.set(hostFileTransferRestrictedToReceivedFiles, forKey: "hostFileTransferRestrictedToReceivedFiles")
            disableFileTransferHost()
            refreshFileTransferHost()
        }
    }
    @Published private(set) var fileTransferSharedFolder = UserDefaults.standard.url(forKey: "fileTransferSharedFolder")

    func setFileTransferSharedFolder(_ folder: URL?) {
        fileTransferSharedFolder = folder
        UserDefaults.standard.set(folder, forKey: "fileTransferSharedFolder")
        disableFileTransferHost()
        refreshFileTransferHost()
    }

    @Published private(set) var fileTransferHosting = false
    @Published private(set) var fileTransferHostingStatus = "独立文件传输服务已关闭"
    struct DistributionApproval: Identifiable {
        let request: FileDistributionRequest
        var id: UUID { request.id }
        var approvedPath: String?
        var respond: (@Sendable (String?) -> Void)?
    }

    @Published private(set) var distributionApprovals: [DistributionApproval] = []

    func respondToDistribution(_ id: UUID, path: String?) {
        guard let index = distributionApprovals.firstIndex(where: { $0.id == id }),
              let respond = distributionApprovals[index].respond else { return }
        if path != nil { distributionApprovals[index].respond = nil }
        else { distributionApprovals.remove(at: index) }
        respond(path)
    }

    func revokeDistribution(_ id: UUID) {
        fileTransferIngress.host?.revokeDistribution(id)
    }

    @Published private(set) var activeIncomingFileTransfers = 0

    /// When the current viewer connection received the host's hello; an automatic reconnect starts a new one.
    @Published private(set) var connectedSince: Date?
    @Published var controlling = false
    @Published var status = "准备就绪"
    @Published var error: String?
    @Published private(set) var connectionError: String?
    var connectionFailure: String? {
        guard mode == .viewer, !active, !working, !connected else { return nil }
        return connectionError
    }
    let metrics = SessionMetrics()
    let portMappings: PortMappingManager
    let trafficHistory: TrafficHistoryFeed
    let connectionReportHistory: ConnectionReportHistoryFeed
    let connectionReportHistoryStore: ConnectionReportHistoryStore
    @Published private(set) var trafficHistoryStatus = "按网址/IP＋端口累计；旧版按设备统计单独保留。"
    @Published private(set) var mediaTransportStatus = "TCP 兼容模式"
    @Published private(set) var supportsMediaTransport = false
    /// Speed of the relative mouse, also used by input-only control. Applies to every connection.
    @Published var relativeMouseSensitivity = RelativeMouseSensitivity.stored() {
        didSet {
            let value = RelativeMouseSensitivity.clamped(relativeMouseSensitivity)
            guard value == relativeMouseSensitivity else { relativeMouseSensitivity = value; return }
            UserDefaults.standard.set(value, forKey: RelativeMouseSensitivity.defaultsKey)
            canvas.relativeMouseSensitivity = value
            NotificationCenter.default.post(name: Self.relativeMouseSensitivityChanged, object: self)
        }
    }
    private static let relativeMouseSensitivityChanged = Notification.Name("QuietDesk.relativeMouseSensitivityChanged")
    private var relativeMouseSensitivityObservation: AnyCancellable?
    @Published private(set) var supportsIndependentCursor = false
    @Published private(set) var cursorStatus = "视频光标"
    @Published var lowLatencyCursorEnabled = UserDefaults.standard.object(forKey: "lowLatencyCursorEnabled") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(lowLatencyCursorEnabled, forKey: "lowLatencyCursorEnabled")
            if oldValue != lowLatencyCursorEnabled { sendCursorRequest() }
        }
    }
    /// Under compute pressure, lower the frame rate before the picture size. One preference for every session.
    @Published var videoPrefersSharpness = UserDefaults.standard.bool(forKey: "videoPrefersSharpness") {
        didSet {
            guard oldValue != videoPrefersSharpness else { return }
            UserDefaults.standard.set(videoPrefersSharpness, forKey: "videoPrefersSharpness")
            viewerSession.mediaQuality?.setPrefersSharpness(videoPrefersSharpness, now: SessionClock.now)
            for other in services.otherModels(excluding: self) { other.videoPrefersSharpness = videoPrefersSharpness }
        }
    }
    @Published var canvasScalingMode = RemoteCanvasScalingMode(rawValue: UserDefaults.standard.string(forKey: "canvasScalingMode") ?? "") ?? .fitWindow {
        didSet {
            UserDefaults.standard.set(canvasScalingMode.rawValue, forKey: "canvasScalingMode")
            canvas.scalingMode = canvasScalingMode
            if oldValue != canvasScalingMode { sessionWindowFit.pictureChanged() }
        }
    }
    /// A session window takes the shape of the remote picture, when it becomes known and after an edge was dragged.
    @Published var windowFollowsPicture = UserDefaults.standard.object(forKey: "windowFollowsPicture") as? Bool ?? true {
        didSet {
            guard oldValue != windowFollowsPicture else { return }
            UserDefaults.standard.set(windowFollowsPicture, forKey: "windowFollowsPicture")
            for other in services.otherModels(excluding: self) where other.windowFollowsPicture != windowFollowsPicture {
                other.windowFollowsPicture = windowFollowsPicture
            }
            if windowFollowsPicture { sessionWindowFit.pictureChanged() }
        }
    }
    private let sessionWindowFit = SessionWindowFit()
    private static let sendSystemShortcutsKey = "sendSystemShortcutsToRemote"
    private static let shortcutPreferencesKey = "systemShortcutPreferencesV1"
    private static let shortcutPreferencesChanged = Notification.Name("QuietDesk.systemShortcutPreferencesChanged")
    private var shortcutPreferencesObservation: AnyCancellable?
    /// 开启时，系统快捷键（如 Command+Tab）将传给被控端；可通过「配置快捷键」设置例外按键。
    @Published var sendSystemShortcutsToRemote: Bool = {
        if let saved = UserDefaults.standard.object(forKey: DeskModel.sendSystemShortcutsKey) as? Bool {
            return saved
        }
        if let legacy = UserDefaults.standard.object(forKey: "systemShortcutsInWindow") as? Bool {
            return legacy
        }
        return true
    }() {
        didSet {
            guard oldValue != sendSystemShortcutsToRemote else { return }
            UserDefaults.standard.set(sendSystemShortcutsToRemote, forKey: Self.sendSystemShortcutsKey)
            UserDefaults.standard.set(sendSystemShortcutsToRemote, forKey: "systemShortcutsInWindow")
            applyKeyboardShortcutOverride()
            for other in services.otherModels(excluding: self) where other.sendSystemShortcutsToRemote != sendSystemShortcutsToRemote {
                other.sendSystemShortcutsToRemote = sendSystemShortcutsToRemote
            }
        }
    }
    /// 保留旧属性名兼容引用，与统一总开关同步。
    var systemShortcutsInWindow: Bool {
        get { sendSystemShortcutsToRemote }
        set { sendSystemShortcutsToRemote = newValue }
    }
    @Published var shortcutPreferences: SystemShortcutPreferences = {
        guard let data = UserDefaults.standard.data(forKey: DeskModel.shortcutPreferencesKey),
              let decoded = try? JSONDecoder().decode(SystemShortcutPreferences.self, from: data) else {
            return SystemShortcutPreferences()
        }
        return decoded
    }() {
        didSet {
            guard oldValue != shortcutPreferences else { return }
            if let data = try? JSONEncoder().encode(shortcutPreferences) {
                UserDefaults.standard.set(data, forKey: Self.shortcutPreferencesKey)
            }
            canvas.shortcutPreferences = shortcutPreferences
            NotificationCenter.default.post(name: Self.shortcutPreferencesChanged, object: self)
        }
    }
    var onOpenFileTransferShortcut: (() -> Void)?

    @discardableResult
    func addLocalShortcutException(_ combo: KeyboardShortcutCombo) -> Bool {
        var next = shortcutPreferences
        guard next.addLocalException(combo) else { return false }
        shortcutPreferences = next
        return true
    }

    func removeLocalShortcutException(_ combo: KeyboardShortcutCombo) {
        var next = shortcutPreferences
        next.removeLocalException(combo)
        shortcutPreferences = next
    }

    func setLocalFunctionShortcut(_ combo: KeyboardShortcutCombo?, for action: LocalControlShortcut) {
        var next = shortcutPreferences
        next.setFunctionShortcut(combo, for: action)
        shortcutPreferences = next
    }

    func resetShortcutPreferences() {
        var next = shortcutPreferences
        next.resetToDefault()
        shortcutPreferences = next
    }

    func cycleRemoteDisplay(step: Int) {
        guard connected, supportsDisplaySwitching, !displaySwitchWorking,
              displayWindowTarget == nil, remoteDisplays.count > 1,
              let currentIndex = remoteDisplays.firstIndex(where: { $0.id == remoteSelectedDisplayID }) else { return }
        let count = remoteDisplays.count
        for offset in 1..<count {
            let index = ((currentIndex + step * offset) % count + count) % count
            let candidate = remoteDisplays[index]
            if canSelectRemoteDisplay(candidate.id) {
                selectRemoteDisplay(candidate.id)
                return
            }
        }
    }

    private func performLocalShortcutAction(_ action: LocalControlShortcut) {
        switch action {
        case .releaseControl:
            releaseControlByChoice()
        case .toggleFullScreen:
            toggleFullScreen()
        case .captureRemoteFrame:
            saveRemoteScreenshot()
        case .previousDisplay:
            cycleRemoteDisplay(step: -1)
        case .nextDisplay:
            cycleRemoteDisplay(step: 1)
        case .toggleRemoteAudio:
            guard connected, supportsRemoteAudio else { return }
            setRemoteAudioEnabled(!remoteAudioEnabled)
        case .hideApplication:
            releaseControlForLocalUI()
            NSApp.hide(nil)
        case .openFileTransfer:
            releaseControlForLocalUI()
            onOpenFileTransferShortcut?()
        case .togglePrivacyCurtain:
            guard connected, supportsSessionEffects else { return }
            setRemotePrivacy(!sessionEffects.privacy)
        }
    }
    @Published private(set) var keyboardShortcutOverride: Bool?

    private var keyboardPresetTarget: (record: UUID, scope: String)? {
        guard let record = viewerSession.mappingRecordID ?? currentRecordID, activeRouteBenchmarkOverride == nil else { return nil }
        if let attempt = accountAttempt {
            let destination = attempt.destination
            guard destination.teamDevice == nil, destination.matches(services.account.snapshot),
                  let verifiedHost = attempt.cache?.host.uuid else { return nil }
            return (record, "\(destination.accountID)/\(destination.installationID)/\(verifiedHost)/\(destination.serverURL)")
        }
        return (record, "local")
    }

    var canEditDeviceKeyboardPreset: Bool {
        connected && keyboardPresetTarget != nil
    }

    func setDeviceKeyboardShortcutOverride(_ value: Bool?) {
        guard let target = keyboardPresetTarget, connected else { return }
        do {
            try updateConnectionRecord(target.record) { record in
                var presets = record.keyboardShortcutOverrides ?? [:]
                presets[target.scope] = value
                record.keyboardShortcutOverrides = presets.isEmpty ? nil : presets
            }
            reloadDeviceKeyboardPreset()
        } catch { self.error = error.localizedDescription }
    }

    private func reloadDeviceKeyboardPreset() {
        if let target = keyboardPresetTarget {
            let record = connections.first { $0.id == target.record }
            keyboardShortcutOverride = record?.keyboardShortcutOverrides?[target.scope]
        } else {
            keyboardShortcutOverride = nil
        }
        applyKeyboardShortcutOverride()
    }

    var forwardsSystemShortcuts: Bool { keyboardShortcutOverride ?? sendSystemShortcutsToRemote }

    var missingShortcutPermission: PermissionGuide.Kind? {
        guard forwardsSystemShortcuts else { return nil }
        return .missingKeyboardPermission(accessibility: localAccessibility, inputMonitoring: localInputMonitoring)
    }

    private func applyKeyboardShortcutOverride() {
        canvas.capturesSystemShortcuts = forwardsSystemShortcuts
        canvas.capturesSystemShortcutsInWindow = forwardsSystemShortcuts
    }

    func openMissingShortcutPermission() {
        guard let missing = missingShortcutPermission else { return }
        releaseControlByChoice()
        openPermissionSettings(missing)
    }

    private func refreshSystemShortcutCapture(retry: Bool = false) {
        canvas.updateSystemShortcutCapture(
            sessionActive: mode == .viewer && connected && effectiveViewerCanControl && !sessionInputSuspended && !desktopActionWorking,
            accessibility: localAccessibility, inputMonitoring: localInputMonitoring, retry: retry
        )
    }

    var mediaTCPOnly: Bool {
        get { services.mediaTCPOnly }
        set { services.setMediaTCPOnly(newValue) }
    }
    var reverseDirectEnabled: Bool {
        get { services.reverseDirectEnabled }
        set { services.setReverseDirectEnabled(newValue) }
    }
    // Live UDP leases can use the desktop control exchange. Host registration is refreshed when idle.
    @Published var relayPeerAssist = RelayPeerAssistMode(rawValue: UserDefaults.standard.string(forKey: "relayPeerAssist") ?? "") ?? .automatic {
        didSet {
            UserDefaults.standard.set(relayPeerAssist.rawValue, forKey: "relayPeerAssist")
            guard oldValue != relayPeerAssist else { return }
            for other in services.otherModels(excluding: self) {
                other.relayPeerAssist = relayPeerAssist
            }
            if activeRouteBenchmarkOverride == nil {
                sessionPeerAssistOverride = nil
                viewerSession.relayBridge?.setPeerAssistMode(relayPeerAssist)
                viewerSession.mediaRelayBridge?.setPeerAssistMode(relayPeerAssist)
            }
            relayHostRegistrations.forEach { $0.setPeerAssistMode(relayPeerAssist) }
            platformRelay?.setPeerAssistMode(relayPeerAssist)
            for registration in extraPlatformRelays.values { registration.setPeerAssistMode(relayPeerAssist) }
            refreshRelayPeerStatus()
        }
    }
    @Published private(set) var relayPeerStatus = ""
    // Share of UDP video fragments that missed the reorder window over about five seconds; empty off UDP.
    @Published private(set) var mediaLoss = ""
    @Published private(set) var localNetworkQuality = false
    private var mediaLossFraction: Double?
    var activeVideoFormatBadge: String {
        if activeVideoCodec == .av1 { return "AV1" }
        guard activeVideoCodec == .hevc else { return "" }
        return activeVideoChroma == .yuv444 ? "HEVC 4:4:4" : "HEVC"
    }
    var activeVideoFormatSuffix: String {
        let badge = activeVideoFormatBadge
        return (badge.isEmpty ? "" : " · " + badge) + legacyRelayRateNote
    }
    private var legacyRelayRateNote: String {
        guard !viewerSession.supportsSubMegabitVideo,
              let rate = activeRelayVideoBudget(for: viewerSession, ladder: viewerBitRates)?.fractional else { return "" }
        return " · 中继视频预算 \(rate) kbps，旧主机最低 1 Mbps"
    }
    // Applied frame rate and bitrate next to the video size; automatic changes never exceed the chosen ceiling.
    var videoQualitySummary: String {
        guard let settings = activeVideoState?.settings else { return "" }
        let summary = "\(settings.framesPerSecond) fps · \(settings.bitrateLabel)" + legacyRelayRateNote
        let badge = activeVideoFormatBadge
        return badge.isEmpty ? summary : badge + " · " + summary
    }
    var videoQualityHelp: String {
        guard mode == .viewer, supportsMediaTransport else { return "当前编码帧率上限与目标码率" }
        let help = localNetworkQuality
            ? "局域网优先保持所选画质：\(viewerSettings.summary)。连续测得至少 80 ms 延迟才降码率：视频交付约 2 秒，TCP 心跳需连续多次测量。之后画面有活动且延迟低于 50 ms 时逐档回升；实际帧率仍受屏幕和硬件限制。"
            : "当前生效的帧率上限与目标码率，按网络丢包、延迟和编解码速度自动调整，不超过所选：\(viewerSettings.summary)"
        let codec = activeVideoCodec == .hevc
            ? (activeVideoChroma == .yuv444
               ? "\n两端均支持硬件 HEVC Main 4:4:4，已开启真彩采样，消除彩色文字细线模糊。"
               : "\n两端都有 HEVC 硬件编解码，已使用 HEVC：同样分辨率下编码更快。")
            : ""
        return (automaticQualityNote.isEmpty ? help : help + "\n" + automaticQualityNote) + codec
    }
    /// Why the applied quality is below the choice, after an automatic reduction; empty otherwise.
    private(set) var automaticQualityNote = ""

    /// `withoutTrueColor`: this adjustment has the stream in 4:2:0 although 4:4:4 is the choice.
    static func qualityNote(_ adjustment: MediaQualityPolicy.Adjustment?, applied: StreamSettings,
                            withoutTrueColor: Bool = false) -> String {
        switch adjustment {
        case .localLatency?:
            return "局域网连续测得至少 80 ms 延迟，已自动调整为 \(applied.summary)"
        case .network?:
            return "网络丢包或延迟升高，已自动调整为 \(applied.summary)"
        case .compute(let cause, let milliseconds?)? where milliseconds.isFinite && milliseconds > 0:
            let side = cause == .encoder ? "被控端编码" : "本机解码"
            let change = withoutTrueColor ? "已自动改用 4:2:0 色度并保持画面尺寸（\(applied.summary)）；有余量后自动恢复 4:4:4"
                : "已自动调整为 \(applied.summary)"
            return String(format: "%@每帧约 %.1f ms，最多约 %d fps，%@", side, milliseconds, Int(1_000 / milliseconds), change)
        case .compute?:
            return "视频解码未完成，已自动调整为 \(applied.summary)"
        case .sustainedSize?:
            return "上次连接时编解码跟不上所选画质，本次从 \(applied.summary)\(withoutTrueColor ? " · 4:2:0 色度" : "") 起步；"
                + "编解码有余量后自动恢复，重新选择画质可立即重试"
        case .raise?, nil:
            return ""
        }
    }
    var mediaRouteSummary: String { mediaLoss.isEmpty ? mediaTransportStatus : mediaTransportStatus + " · " + mediaLoss }
    /// UDP loss at the level adaptive quality counts as congestion once delay grows with it; the full-screen status shows it in red.
    var mediaLossHigh: Bool { (mediaLossFraction ?? 0) >= MediaPathSample.corroboratedLoss }
    private var mediaRouteValue = ""
    private var relayAutoSwitch = RelayAutoSwitchPolicy()
    @Published var relayAutoSwitchEnabled = UserDefaults.standard.object(forKey: "relayAutoSwitchEnabled") as? Bool ?? true {
        didSet { UserDefaults.standard.set(relayAutoSwitchEnabled, forKey: "relayAutoSwitchEnabled") }
    }
    private var peerPathState = RelayPeerPathState.relay
    // Keys, clicks and scrolls currently leave on the media datagram path instead of the control connection.
    @Published private var reliableInputOverDatagrams = false
    private var peerPathDiagnostic: RelayPeerPathDiagnostic?
    @Published var connectionDiagnosticsEnabled = UserDefaults.standard.bool(forKey: "connectionDiagnosticsEnabled") {
        didSet { services.updateConnectionReportPopup(connectionDiagnosticsEnabled) }
    }
    var onConnectionDiagnosticReport: ((ConnectionDiagnosticReport) -> Void)?
    private var connectionDiagnostics: ViewerConnectionDiagnostics?

    struct RouteBenchmarkAttemptSnapshot {
        let report: ConnectionDiagnosticReport?
        let connectMilliseconds: Double?
        let firstFrameMilliseconds: Double?
        let finalRouteLabel: String
        let appliedQualitySummary: String
        let hostSupportsQualityProbe: Bool
        let failureReason: String?
    }

    private struct RouteBenchmarkOverride {
        let mediaTCPOnly: Bool
        let relayPeerAssist: RelayPeerAssistMode
        let probeDurationSeconds: Int
        let startedAt: TimeInterval
        var helloAt: TimeInterval?
        var firstFrameAt: TimeInterval?
        var hostSupportsQualityProbe = false
        var lastRouteLabel = ""
        var lastAppliedQualitySummary = ""
    }

    @Published private var routeBenchmarkRunID: UUID?
    var isRunningRouteBenchmark: Bool { routeBenchmarkRunID != nil }
    private var activeRouteBenchmarkOverride: RouteBenchmarkOverride?
    private var lastRouteBenchmarkReport: ConnectionDiagnosticReport?
    private var sessionPeerAssistOverride: RelayPeerAssistMode?
    var effectiveMediaTCPOnly: Bool { activeRouteBenchmarkOverride?.mediaTCPOnly ?? lastSessionLaunch?.mediaTCPOnly ?? mediaTCPOnly }
    private var effectiveRelayPeerAssist: RelayPeerAssistMode { activeRouteBenchmarkOverride?.relayPeerAssist ?? sessionPeerAssistOverride ?? relayPeerAssist }
    private var effectiveAutoReconnect: Bool { !viewerApplications.scoped && !viewerInPresentation && screenWallTile == nil && activeRouteBenchmarkOverride == nil && accountAttempt?.destination.teamDevice == nil && autoReconnect }
    @Published private(set) var performanceDiagnosticsEnabled = false
    @Published var showFullScreenStatistics = UserDefaults.standard.bool(forKey: "showFullScreenStatistics") {
        didSet { UserDefaults.standard.set(showFullScreenStatistics, forKey: "showFullScreenStatistics") }
    }
    @Published var fullScreenStatusCompact = UserDefaults.standard.object(forKey: "fullScreenStatusCompact") as? Bool ?? true {
        didSet { UserDefaults.standard.set(fullScreenStatusCompact, forKey: "fullScreenStatusCompact") }
    }
    private static let fullScreenToolbarMetricsKey = "fullScreenToolbarMetrics"
    private static let fullScreenToolbarMetricsChanged = Notification.Name("QuietDesk.fullScreenToolbarMetricsChanged")
    private var fullScreenToolbarMetricsObservation: AnyCancellable?
    @Published var fullScreenToolbarMetrics = FullScreenToolbarMetricsConfig(
        rawValues: UserDefaults.standard.stringArray(forKey: DeskModel.fullScreenToolbarMetricsKey)
    ) {
        didSet {
            guard oldValue != fullScreenToolbarMetrics else { return }
            UserDefaults.standard.set(fullScreenToolbarMetrics.rawValues, forKey: Self.fullScreenToolbarMetricsKey)
            NotificationCenter.default.post(name: Self.fullScreenToolbarMetricsChanged, object: self)
        }
    }
    func setFullScreenToolbarMetric(_ metric: FullScreenToolbarMetric, enabled: Bool) {
        var next = fullScreenToolbarMetrics
        guard next.setEnabled(metric, enabled) else { return }
        fullScreenToolbarMetrics = next
    }
    func resetFullScreenToolbarMetrics() {
        var next = fullScreenToolbarMetrics
        next.resetToDefault()
        fullScreenToolbarMetrics = next
    }
    // The vertical status starts from its bottom-right default; a position saved for the old single row
    // ("fullScreenStatusPosition") is left for older versions and not reused.
    private static let fullScreenStatusPositionKey = "fullScreenStatusPositionV2"
    @Published var fullScreenStatusPosition: CGPoint? = UserDefaults.standard.data(forKey: DeskModel.fullScreenStatusPositionKey)
        .flatMap { try? JSONDecoder().decode(CGPoint.self, from: $0) } {
        didSet {
            if let fullScreenStatusPosition, let data = try? JSONEncoder().encode(fullScreenStatusPosition) {
                UserDefaults.standard.set(data, forKey: Self.fullScreenStatusPositionKey)
            } else { UserDefaults.standard.removeObject(forKey: Self.fullScreenStatusPositionKey) }
        }
    }
    /// Full screen shows the session toolbar while the pointer rests at the top edge. On unless turned off.
    @Published var fullScreenToolbarEnabled = UserDefaults.standard.object(forKey: "fullScreenToolbarEnabled") as? Bool ?? true {
        didSet { UserDefaults.standard.set(fullScreenToolbarEnabled, forKey: "fullScreenToolbarEnabled") }
    }
    /// Where the viewer dragged the full-screen controls button along the trailing edge (0 top, 1 bottom);
    /// nil keeps it centred.
    @Published var fullScreenControlsPosition = UserDefaults.standard.object(forKey: "fullScreenControlsPosition") as? Double {
        didSet {
            if let fullScreenControlsPosition { UserDefaults.standard.set(fullScreenControlsPosition, forKey: "fullScreenControlsPosition") }
            else { UserDefaults.standard.removeObject(forKey: "fullScreenControlsPosition") }
        }
    }
    // Opacity of the black background behind the white status text; missing means the default. The text opacity
    // saved before the background existed ("fullScreenStatusOpacity") is left for older versions and not reused.
    private static let fullScreenStatusBackgroundOpacityKey = "fullScreenStatusBackgroundOpacity"
    @Published var fullScreenStatusBackgroundOpacity = UserDefaults.standard.object(forKey: DeskModel.fullScreenStatusBackgroundOpacityKey) as? Double {
        didSet { UserDefaults.standard.set(fullScreenStatusBackgroundOpacity, forKey: Self.fullScreenStatusBackgroundOpacityKey) }
    }
    var fullScreenStatusEffectiveBackgroundOpacity: Double {
        if let value = fullScreenStatusBackgroundOpacity, value.isFinite { return min(1, max(0, value)) }
        return FullScreenStatusPlacement.defaultBackgroundOpacity
    }
    @Published var resolution = ""
    @Published var remoteName = ""
    @Published var clipboardStatus = ""
    @Published private(set) var pendingFileOffer: ClipboardFileOffer?
    @Published private(set) var receivingFileID: UUID?
    @Published private(set) var receivedFilesKeptInFolder = false
    @Published private(set) var fileTransferNotice: FileTransferNotice?
    @Published var canControl = false
    @Published private(set) var localAccessibility = false
    @Published private(set) var localInputMonitoring = false
    @Published private(set) var localScreenRecording = false
    @Published private(set) var capsLockRunning = false
    @Published var isFullScreen = false {
        didSet { if oldValue != isFullScreen { reconcileInputOnly() } }
    }
    @Published private(set) var capsLockEnabled = UserDefaults.standard.bool(forKey: "capsLockActions")
    private var supportsInputActions = false
    @Published private(set) var supportsLiveSettings = false
    @Published private(set) var supportsExtendedVideoSettings = false
    @Published private(set) var supportsHighRefreshVideoSettings = false
    @Published private(set) var supportsHigherFrameRateVideo = false
    @Published private(set) var supportsHEVC444Video = false
    @Published private(set) var supportsSessionEffects = false
    @Published private(set) var supportsSessionLock = false
    // The host understands the brightness switch (displayDimmingV1) and, when it sent its hello, was a laptop
    // whose built-in display brightness could be turned down.
    @Published private(set) var supportsDisplayDimming = false
    @Published private(set) var hostDisplayDimmable = false
    // The host takes fine automatic bitrate steps live and reports delivery delay (adaptiveVideoV1).
    @Published private(set) var supportsAdaptiveVideo = false
    @Published private(set) var sessionEffects = SessionEffectsState()
    @Published private(set) var sessionEffectsWorking = false
    @Published private(set) var sessionEffectsStatus = ""
    @Published private(set) var sessionEffectsMemory = SessionEffectsMemory() {
        didSet {
            guard sessionEffectsMemory.remembered != oldValue.remembered,
                  let key = sessionEffectsMemoryKey else { return }
            if sessionEffectsMemory.remembered == SessionEffectsState() {
                UserDefaults.standard.removeObject(forKey: key)
            } else if let data = try? JSONEncoder().encode(sessionEffectsMemory.remembered) {
                UserDefaults.standard.set(data, forKey: key)
            }
        }
    }

    private var sessionEffectsMemoryKey: String? {
        guard activeRouteBenchmarkOverride == nil else { return nil }
        if let attempt = accountAttempt {
            if let key = attempt.destination.videoPreferenceKey {
                return "rememberedSessionEffects.account." + key
            }
            if let id = viewerSession.mappingRecordID ?? attempt.destination.recordID {
                return "rememberedSessionEffects.record." + id.uuidString
            }
            return nil
        }
        guard let id = viewerSession.mappingRecordID ?? currentRecordID ?? target?.recordID ?? selectedConnectionID else { return nil }
        return "rememberedSessionEffects.record." + id.uuidString
    }

    private func reloadSessionEffectsMemory() {
        if let key = sessionEffectsMemoryKey,
           let data = UserDefaults.standard.data(forKey: key),
           let saved = try? JSONDecoder().decode(SessionEffectsState.self, from: data) {
            sessionEffectsMemory = SessionEffectsMemory(remembered: saved)
        } else {
            sessionEffectsMemory = SessionEffectsMemory()
        }
    }
    @Published private(set) var supportsDesktopActions = false
    private var supportsShowDesktop = false
    private var supportsLockScreenAction = false
    private var supportsRestartSystem = false
    private var supportsShutDownSystem = false
    @Published private(set) var desktopActionWorking = false
    @Published private(set) var desktopActionStatus = ""
    /// Briefly shown over the picture when the window toolbar's action is refused or unconfirmed.
    @Published private(set) var desktopActionNotice: String?
    private var desktopActionNoticeTask: Task<Void, Never>?
    @Published private(set) var supportsDisplaySwitching = false
    @Published private(set) var remoteDisplays: [RemoteDisplayInfo] = []
    @Published private(set) var remoteSelectedDisplayID: UInt32 = 0
    @Published private(set) var displaySwitchWorking = false
    @Published private(set) var supportsDisplayWindows = false
    private(set) var displayWindowTarget: UInt32?
    var displayWindowLaunch: SessionLaunch? {
        guard !usesApplicationOnly, let launch = repeatedLaunch else { return nil }
        if case .account(let account) = launch.destination, account.peer == nil, account.teamDevice == nil {
            guard let recordID = account.recordID, let trusted = try? TrustedIDHost.load(record: recordID),
                  trusted.owner == AccountInstallationBinding(snapshot: services.account.snapshot),
                  trusted.peer.nid == account.nid else { return nil }
        }
        return launch
    }
    private var previewDisplayBinding: (display: RemoteDisplayInfo, stream: MediaStreamID)?

    func previewFrame(for display: RemoteDisplayInfo) -> RemoteCanvas.DisplayPreview? {
        guard previewDisplayBinding?.display == display, let preview = canvas.presentedDisplayPreview(),
              preview.stream == previewDisplayBinding?.stream else { return nil }
        return preview
    }

    private func updatePreviewDisplayBinding(_ state: VideoStreamState?) {
        let display = remoteDisplays.first { $0.id == remoteSelectedDisplayID }
        if let display, let stream = state?.canvasBinding?.stream {
            // A changed display configuration must commit a different stream before exposing pixels.
            if let previous = previewDisplayBinding, previous.stream == stream,
               previous.display.id != display.id || previous.display.bounds != display.bounds
                    || previous.display.width != display.width || previous.display.height != display.height { return }
            previewDisplayBinding = (display, stream)
        } else if state != nil || previewDisplayBinding?.display != display {
            previewDisplayBinding = nil
        }
    }

    var displayWindowGroup = UUID()
    var displayAvailableInWindow: ((UInt32) -> Bool)?
    private var displayWindowConfirmed = false
    private var displayWindowHostID: UUID?
    var authenticatedDisplayHostID: UUID? { viewerSession.mappingHostDeviceID }
    private(set) var pendingRemoteDisplayID: UInt32?
    @Published private(set) var displaySwitchStatus = ""
    @Published private(set) var supportsRemoteAudio = false
    @Published private(set) var remoteAudioEnabled = UserDefaults.standard.bool(forKey: "remoteAudioEnabled")
    @Published private(set) var remoteAudioStreaming = false
    @Published private(set) var remoteAudioWorking = false
    @Published private(set) var remoteAudioStatus = ""
    @Published private(set) var supportsRelativeMouse = false
    @Published private(set) var supportsTrackpadGestures = false
    @Published private(set) var relativeMouseEnabled = false
    @Published private(set) var relativeMouseCaptured = false
    @Published private(set) var supportsInputOnly = false
    /// The remote picture and sound are off and this Mac's keyboard and pointer steer the host directly.
    @Published private(set) var inputOnlyActive = false
    private var inputOnlyRestoresRelativeMouse = false
    private var inputOnlyExitKeyAt: TimeInterval?
    /// Offered on the local network in full screen only: the user watches the host's own display instead of a picture.
    var inputOnlyAvailable: Bool {
        mode == .viewer && connected && !viewerApplications.scoped && supportsInputOnly && supportsRelativeMouse && supportsSessionPause
            && isFullScreen && localNetworkQuality && effectiveViewerCanControl && viewerMayViewVideo
            && !managedIdleLocked && !idlePolicy.isPaused
    }
    var inputOnlyUnavailableReason: String? {
        if inputOnlyAvailable { return nil }
        if !localNetworkQuality { return "仅键鼠控制需要局域网直连" }
        if !effectiveViewerCanControl { return "仅键鼠控制需要键鼠控制权限" }
        return "仅键鼠控制暂不可用"
    }
    @Published private(set) var hostAllowsRemoteControl = UserDefaults.standard.object(forKey: "hostAllowsRemoteControl") as? Bool ?? true
    @Published private(set) var viewerViewOnlyLock = UserDefaults.standard.bool(forKey: "viewerViewOnlyLock")
    private var viewerViewOnlyLockedForLaunch = false
    private var displayOverviewActive = false
    var effectiveViewerCanControl: Bool {
        !displayOverviewActive && !viewerApplications.blocksInput && canControl && !viewerViewOnlyLock && !viewerSession.controlHandoff.locallyWithdrawn && viewerSession.reverseShare.phase != .active && viewerPermits(.input) && !displaySwitchWorking && canvas.displayWindowReady
    }
    var desktopActionUnavailableReason: String? {
        if !connected { return "连接后可选择远端桌面" }
        if viewerApplications.applicationOnly { return "仅应用模式不能切换到桌面" }
        if viewerApplications.scoped { return "请先返回完整桌面再执行桌面操作" }
        if !supportsDesktopActions { return "被控端需更新后才能使用桌面操作" }
        if displayOverviewActive { return "返回会话后可操作远端桌面" }
        if !canControl { return "当前仅观看，需被控端允许控制且辅助功能生效" }
        if viewerViewOnlyLock { return "已开启本机仅观看防误触锁定，关闭后可操作远端桌面" }
        if sessionInputSuspended { return "画面暂停或恢复中，请稍候" }
        if unlockWorking { return "正在解锁远端，请稍候" }
        if desktopActionWorking { return "正在发送桌面操作…" }
        if remoteTypingWorking { return "正在模拟键入文字…" }
        return nil
    }
    @Published private(set) var supportsRemoteTextTyping = false
    @Published private(set) var remoteTypingWorking = false
    @Published private(set) var remoteTypingStatus = ""
    @Published private(set) var remoteTypingNotice: String?
    private var remoteTypingNoticeTask: Task<Void, Never>?
    @Published private(set) var applicationCandidates: CGImage?
    private var candidateTimeout: Task<Void, Never>?
    var remoteTypingUnavailableReason: String? {
        if !connected { return "连接后可使用模拟键入" }
        if viewerApplications.busy { return "正在切换画面…" }
        if viewerApplications.selection?.focused == false { return "应用已失去焦点，请重新选择" }
        if !supportsRemoteTextTyping { return "被控端需更新后才能使用模拟键入" }
        if displayOverviewActive { return "返回会话后可模拟键入" }
        if !canControl { return "当前仅观看，需被控端允许控制且辅助功能生效" }
        if viewerViewOnlyLock { return "已开启本机仅观看防误触锁定，关闭后可模拟键入" }
        if sessionInputSuspended { return "画面暂停或恢复中，请稍候" }
        if unlockWorking { return "正在解锁远端，请稍候" }
        if desktopActionWorking { return "正在发送桌面操作…" }
        if remoteTypingWorking { return "正在模拟键入文字…" }
        return nil
    }
    // Typing a saved lock screen password on the host after connecting (sessionUnlockV1).
    @Published private(set) var supportsSessionUnlock = false
    @Published private(set) var unlockWorking = false
    /// Shown over the remote picture while and after the host types the password.
    @Published private(set) var unlockNotice: String?
    /// The host was locked at connection and a password is saved without automatic entry; the user decides.
    @Published var unlockOffered = false
    @Published private(set) var unlockStatus = ""
    @Published private(set) var unlockPasswordSaved = false
    @Published private(set) var autoUnlockEnabled = false
    private var unlockNoticeTask: Task<Void, Never>?
    @Published private(set) var supportsSessionPause = false
    @Published private(set) var disableIdleAutoPause = UserDefaults.standard.bool(forKey: "disableIdleAutoPause")
    @Published private(set) var sessionPaused = false
    @Published private(set) var sessionPauseWorking = false
    @Published private(set) var sessionPauseStatus = ""
    var sessionResumingFromIdle: Bool { mode == .viewer && pauseTransmission.isResuming }
    var sessionPausePresentation: (title: String, detail: String, canResume: Bool) {
        pauseTransmission.viewerPausePresentation(mayView: viewerMayViewVideo, status: sessionPauseStatus)
    }
    @Published private(set) var managedIdleLocked = false
    @Published private(set) var managedIdleAwaitingFrame = false
    var managedIdleCanvasCovered: Bool { managedIdleLocked || managedIdleAwaitingFrame }
    @Published private(set) var managedIdleRecoveryURL: URL?
    var sessionInputSuspended: Bool { mode == .viewer && (managedIdleCanvasCovered || idlePolicy.isPaused || pauseTransmission.inputSuspended) }
    var remoteKeyboardNextStep: PermissionNextStep {
        .remoteKeyboard(connected: connected, reconnecting: reconnecting, canControl: canControl,
            livePermissionUpdates: mode == .host ? hostSession.controlStatusSubscribed : controlStatusUpdatesEnabled, supportsInputActions: supportsInputActions,
            inputSuspended: sessionInputSuspended, localViewOnly: viewerViewOnlyLock)
    }
    @Published private(set) var activeVideoState: VideoStreamState?
    // The host's running encoder; on the viewer, what the host last confirmed. A new connection starts with H.264.
    @Published private(set) var activeVideoCodec = VideoCodec.h264
    @Published private(set) var activeVideoChroma = VideoChromaSubsampling.yuv420
    @Published private(set) var videoTuning: VideoTuningSession?
    @Published private(set) var videoSettingsStatus = ""
    var viewerSettings: StreamSettings { viewerSession.mediaQuality?.upperBound ?? videoTuning?.desired ?? activeVideoState?.settings ?? StreamSettings() }
    @Published private var observedVideoColor: SessionDecodedColor?
    @Published private var observedVideoCodec: VideoCodec?
    var viewerMayViewVideo: Bool { viewerSession.tools.snapshot?.permissions.contains(.view) ?? true }
    var viewerMayTuneVideo: Bool { connected && supportsLiveSettings && viewerMayViewVideo }
    var sessionQualityReceipt: SessionQualityReceipt? {
        guard connected, viewerMayViewVideo,
              let state = activeVideoState else { return nil }
        return SessionQualityReceipt(state: state, codec: observedVideoCodec,
            chroma: observedVideoCodec == .hevc ? activeVideoChroma : .yuv420,
            color: observedVideoColor, audioActive: remoteAudioStreaming, audioAvailable: supportsRemoteAudio,
            preset: viewerSession.selectedPreset, selected: viewerSession.selectedPresetPlan?.settings ?? viewerSettings,
            selectedPlan: viewerSession.selectedPresetPlan,
            displayRefreshLimit: canvas.window?.screen?.maximumFramesPerSecond, adjustment: automaticQualityNote)
    }

    func viewerSettings(for preset: SessionQualityPreset) -> StreamSettings {
        if preset.isScenario, let caps = viewerSession.presetCapabilities { return caps.plan(for: preset).settings }
        return preset.resolvedSettings(longestEdges: viewerLongestEdges, frameRates: viewerFrameRates, bitRates: viewerBitRates)
    }
    /// The chosen chroma: 4:4:4 stays the choice while compute pressure has the stream in 4:2:0.
    var viewerTrueColor: Bool {
        (videoTuning?.desiredChroma ?? activeVideoChroma) == .yuv444 || viewerSession.mediaQuality?.leftTrueColor == true
    }
    var viewerLongestEdges: [Int] { supportsExtendedVideoSettings ? StreamSettings.longestEdges : StreamSettings.legacyLongestEdges }
    var viewerFrameRates: [Int] {
        supportsHigherFrameRateVideo ? StreamSettings.frameRates
            : supportsHighRefreshVideoSettings ? StreamSettings.highRefreshFrameRates : StreamSettings.legacyFrameRates
    }
    var viewerBitRates: [Int] { supportsHighRefreshVideoSettings ? StreamSettings.bitRates : supportsExtendedVideoSettings ? StreamSettings.extendedBitRates : StreamSettings.legacyBitRates }
    @Published var inputStatus = ""
    @Published private(set) var systemShortcutStatus = "控制画面获得焦点后转发系统快捷键"
    @Published private(set) var systemShortcutsRunning = false
    @Published private(set) var connections = ConnectionStore.load() {
        didSet { cachedPortMappingMachines = nil }
    }
    private var cachedPortMappingMachines: [RemoteMachineGroup]?
    private var previousAccountMappingRecords: [ConnectionRecord] = []
    var autoReconnect: Bool { services.autoReconnect }
    @Published var reconnecting = false
    @Published private(set) var reconnectWait: ReconnectWait?
    @Published var lastDisconnect = UserDefaults.standard.string(forKey: "lastDisconnect") ?? ""
    @Published var clipboardEnabled = UserDefaults.standard.object(forKey: "clipboardEnabled") as? Bool ?? true
    lazy var managedMac = ManagedMacLifecycle()
    @Published private(set) var managedMacRecovery = ManagedMacRecovery()
    func cancelManagedMacRecovery() { managedMacRecovery.cancel() }
    var managedMacSharingReady: Bool { active && hostListenerReady }

    @Published private(set) var loginEnabled = false
    @Published private(set) var loginNeedsApproval = false
    @Published var autoStartSharing = UserDefaults.standard.bool(forKey: "autoStartSharing") {
        didSet {
            UserDefaults.standard.set(autoStartSharing, forKey: "autoStartSharing")
            if !autoStartSharing { deferredAccountAutoStart = false }
        }
    }
    @Published var minimizeAtLogin = UserDefaults.standard.object(forKey: "minimizeAtLogin") as? Bool ?? true {
        didSet { UserDefaults.standard.set(minimizeAtLogin, forKey: "minimizeAtLogin") }
    }
    private static let preventHostSleepKey = "preventHostSleepOnExternalPower"
    @Published var preventHostSleepOnExternalPower = UserDefaults.standard.object(forKey: DeskModel.preventHostSleepKey) as? Bool ?? true {
        didSet {
            guard preventHostSleepOnExternalPower != oldValue else { return }
            UserDefaults.standard.set(preventHostSleepOnExternalPower, forKey: Self.preventHostSleepKey)
            refreshHostActivity()
        }
    }
    @Published var lanDiscoveryAdvertiseEnabled = UserDefaults.standard.bool(forKey: "lanDiscoveryAdvertise") {
        didSet {
            UserDefaults.standard.set(lanDiscoveryAdvertiseEnabled, forKey: "lanDiscoveryAdvertise")
            updateHostBonjourService()
        }
    }
    @Published private(set) var lanScanning = false
    @Published private(set) var discoveredLANHosts: [DiscoveredLANHost] = []
    @Published private(set) var lanScanStatus = ""
    @Published var wakeStatusNotice: String?
    private var lanScanner: BonjourLANScanner?
    private var lanScanStopTask: Task<Void, Never>?
    weak var mainWindow: NSWindow?
    let canvas = RemoteCanvas()

    private var hostListenerReady = false {
        didSet { if hostListenerReady != oldValue { publishAccountHost() } }
    }
    private lazy var accountHost = AccountHostAccess(managed: services.account.managedHostAccess)
    private var accountHostObservation: AnyCancellable?
    private var managedHostObservation: AnyCancellable?
    private var accountRelayObservation: AnyCancellable?
    private var hostNetworkMonitor: NWPathMonitor?
    private var hostAccountAddresses: [String] = []
    private var hostDatagramListener: NWListener?
    private var deferredAccountAutoStart = false
    private struct PendingAccountApproval {
        let id: UUID
        let peer: UUID
        let session: String?
        let panel: ConnectionApprovalPanel
        let reply: CheckedContinuation<AccountHostApproval, Never>
    }
    @Published private var pendingAccountApproval: PendingAccountApproval?
    private var hostApprovalBlocksInput: Bool { hostRoot.inboundApprovalPending }
    /// An unattended operator answers this Mac's own prompts, so they must not freeze its input.
    private var hostApprovalSuspendsInput: Bool {
        hostApprovalBlocksInput && !(hostSession.unattendedOperator && !hostRoot.managedMac.recoveryEnabled)
    }
    /// Injected input counts as a local confirmation only while every session able to inject is an unattended operator.
    private var unattendedOperatorControls: Bool {
        let controlling = inboundSessions.filter { $0.connected && $0.hostSession.canControl }
        return !controlling.isEmpty && controlling.allSatisfy { $0.hostSession.unattendedOperator } && !managedMac.recoveryEnabled
    }
    private var hostApprovalBlockReason: String {
        "本机正在确认连接、录制或文件请求"
    }
    private var mappingServer: PortMappingHost?
    private let fileTransferIngress = FileTransferHostIngress()
    private var fileTransferHostGeneration = UUID()
    private var listener: NWListener?
    private let approvedConnectionStore = KeyStore.approvedConnections
    private struct PendingConnectionApproval {
        let id: UUID
        let deviceName: String
        let deadline: TimeInterval
        let panel: ConnectionApprovalPanel
        let timeout: Task<Void, Never>
        let reply: CheckedContinuation<ApprovedConnectionCredential?, Never>
    }
    @Published private var pendingConnectionApproval: PendingConnectionApproval?
    private var relayHostRegistrations: [RelayHostRegistration] = []
    private var platformRelay: RelayHostRegistration?
    private var platformRelayNode: String?
    private var platformRelayOwner: AccountInstallationBinding?
    private var platformRelayEpoch: UInt64 = 0
    private var platformRelayPort: UInt16?
    private var platformRelayStartup: Task<Void, Never>?
    private var platformRelayOnline = false
    private var extraPlatformRelays: [String: RelayHostRegistration] = [:]
    private var extraPlatformTasks: [String: Task<Void, Never>] = [:]
    private var platformRegistrations: [RelayHostRegistration] {
        (platformRelay.map { [$0] } ?? []) + Array(extraPlatformRelays.values)
    }
    private var relayRegistrationStates: [RelayEndpoint: RelayRegistrationStatus] = [:]
    private var relaySelectedForTarget = false
    private var relayFallbackAttempted = false
    private var relayFallbackCooldown = RelayFallbackCooldown()
    private var peer: Peer? { mode == .host ? hostSession.peer : viewerPeer }
    private var viewerPeer: Peer? {
        didSet {
            // Reserve bandwidth from the control handshake onward, including the first keyframe.
            services.refreshDesktopActiveOnPortMappings()
        }
    }
    var hasActivePeerConnection: Bool { mode == .host ? hasIncomingControlConnection : peer != nil }
    private var dataChannel: SessionDataChannel?
    private var pending: [UUID: Peer] = [:]
    private var hostSession = HostSession()
    lazy var applicationSharing: MacApplicationSharing = {
        let sharing = MacApplicationSharing()
        sharing.onChange = { [weak self, weak sharing] in
            guard let self, let sharing else { return }
            for owner in self.inboundSessions {
                let host = owner.hostSession
                host.applications.clearCatalog()
                if host.applications.scoped || (sharing.forceApplicationOnly && host.accountConnection?.organization != true) {
                    owner.closeHostSession(host, reason: "本机已修改远程应用范围", notify: true)
                }
            }
        }
        return sharing
    }()
    private var inboundModels: [UUID: DeskModel] = [:]
    private weak var hostParent: DeskModel?
    private var hostRoot: DeskModel { hostParent ?? self }
    private var inboundControl = InboundControlPolicy()
    @Published private(set) var presentationRoom: PresentationRoom?
    @Published private(set) var viewerInPresentation = false
    @Published private(set) var viewerPresentation: PresentationSignal?
    private var pendingPresentationApproval: (id: UUID, finish: (Bool) -> Void)?

    var canStartPresentation: Bool {
        mode == .host && !active && !working && !hostingRequested && !screens.isEmpty
            && services.account.managedHostAccess.mode == .personal && !managedMac.recoveryEnabled
    }

    func startPresentation(displayID: UInt32) {
        guard canStartPresentation, screens.contains(where: { $0.id == displayID }) else { return }
        presentationRoom = PresentationRoom(displayID: displayID)
        startHosting()
        if !hostingRequested { presentationRoom = nil }
    }

    private func approvePresentationViewer(_ id: UUID, label: String) async -> Bool {
        guard !inboundApprovalPending, ScreenLockState.isUnlockedOnConsole else { return false }
        return await withCheckedContinuation { reply in
            let panel = ConnectionApprovalPanel(presentationViewer: label) { [weak self] allow in
                self?.finishPresentationApproval(id, allow: allow)
            }
            let timeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(20)) } catch { return }
                self?.finishPresentationApproval(id, allow: false)
            }
            pendingPresentationApproval = (id, { allowed in
                timeout.cancel()
                panel.dismiss()
                reply.resume(returning: allowed)
            })
            refreshHostApprovalInputGate()
            panel.present()
        }
    }

    private func finishPresentationApproval(_ id: UUID, allow: Bool) {
        guard let request = pendingPresentationApproval, request.id == id else { return }
        pendingPresentationApproval = nil
        refreshHostApprovalInputGate()
        request.finish(allow && ScreenLockState.isUnlockedOnConsole)
    }

    private func sendPresentationState(_ participant: UUID, to peer: Peer) throws {
        guard let room = hostRoot.presentationRoom, let raised = room.viewers[participant] else { return }
        peer.send(try PresentationSignal(room: room.id, participant: participant, raised: raised).message())
    }

    func setPresentationHand(raised: Bool) {
        guard let current = viewerPresentation, let peer,
              let message = try? PresentationSignal(room: current.room, participant: current.participant,
                                                    raised: raised).message() else { return }
        peer.send(message)
    }
    private var deferredInboundLock = false
    private var hostInputCleanup: Task<Void, Never>?
    private var handoffTask: Task<Void, Never>?
    private var inboundPanel: InboundSessionsPanel?
    private var inboundFileApproval = false
    private let sharedHostCapture = HostCapturePool()
    private var reversePlaybackOwner: UUID?
    private let presenterPointerID = UUID()
    private var presenterPointerOwner: UUID?

    private func publishParticipantPointer(_ point: ParticipantPointer?, source: HostSession,
                                           participant: UUID, label: String) {
        let display = source.capturedDisplay?.id
        guard point == nil || (reversePlaybackOwner == nil && display != nil && !source.paused) else { return }
        for owner in inboundSessions {
            let destination = owner.hostSession
            if point == nil || (destination.capturedDisplay?.id == display && !destination.paused) {
                destination.collaboration.publishPointer(point, participant: participant, label: label)
            }
        }
    }

    private var holdsInboundControl: Bool {
        hostSession.connectionID.map { hostRoot.inboundControl.holder == $0 } ?? false
    }

    private var mayInjectInboundInput: Bool {
        holdsInboundControl && hostRoot.hostAllowsRemoteControl && hostRoot.hostInputCleanup == nil
    }

    private var usesInboundClipboard: Bool {
        mode != .host || (!LoginWindowHost.active && !hostSession.applications.applicationOnly && hostSession.presentationID == nil && (!hostRoot.inboundControl.requiresExplicitGrant || holdsInboundControl))
    }

    private func refreshInboundClipboard() {
        for owner in inboundSessions where owner.connected {
            owner.updateClipboardSync()
            if owner.supportsClipboard, let peer = owner.peer {
                try? owner.sendClipboardPreference(to: peer)
            }
        }
    }

    private var inboundSessions: [DeskModel] {
        ([self] + Array(inboundModels.values)).filter { $0.hostSession.peer != nil }
    }

    private var inboundApprovalPending: Bool {
        pendingAccountApproval != nil || pendingConnectionApproval != nil || pendingPresentationApproval != nil || portMappings.hostApprovalPending
            || inboundSessions.contains {
                if case .requested = $0.hostSession.tools?.recordingNotice { return true }
                return $0.inboundFileApproval || $0.hostSession.camera.selecting || $0.hostSession.pdfPrint.selecting
                    || $0.hostSession.terminal.hasRequest
            }
    }

    private func inboundOwner(for candidate: Peer, id: UUID) -> DeskModel? {
        let owner = inboundModels[id] ?? self
        return owner.peer === candidate ? owner : nil
    }

    private func canAdmitDesktop() -> Bool {
        reversePlaybackOwner == nil
            && (presentationRoom?.hasSeat ?? (inboundSessions.count < InboundControlPolicy.maximumSessions))
            && effectsCleanupsRunning == 0
            && inboundSessions.allSatisfy { $0.hostSession.effectsTask == nil && $0.sessionEffects == .init() }
    }

    private func beginReversePlayback(_ id: UUID) -> Bool {
        guard reversePlaybackOwner == nil, !inboundApprovalPending, !hostRestartingForUpdate,
              !inboundSessions.isEmpty, inboundSessions.count == (presentationRoom?.viewers.count ?? inboundControl.count),
              inboundSessions.allSatisfy({
                  $0.connected && $0.hostSession.streamer != nil && $0.hostSession.effectsTask == nil
                      && !$0.sessionEffects.privacy && !$0.sessionEffects.dimBuiltInDisplay
              }) else { return false }
        reversePlaybackOwner = id
        revokeInboundControl()
        for owner in inboundSessions {
            owner.hostSession.streamer?.setLocalPresentationVisible(true)
            owner.hostSession.media?.setPaused(true)
        }
        publishInboundSessions()
        return true
    }

    private func endReversePlayback(_ id: UUID, window: CGWindowID) {
        Task { [weak self] in
            while window != 0 {
                guard self?.reversePlaybackOwner == id else { return }
                if let visibleWindows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]],
                   !visibleWindows.contains(where: { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == window }) {
                    break
                }
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
            }
            guard let self, reversePlaybackOwner == id else { return }
            for owner in inboundSessions {
                owner.hostSession.streamer?.setLocalPresentationVisible(false)
                owner.hostSession.media?.setPaused(owner.hostSession.paused)
            }
            reversePlaybackOwner = nil
            publishInboundSessions()
        }
    }

    private func publishInboundSessions() {
        objectWillChange.send()
        let rows = inboundSessionRows
        guard !rows.isEmpty, presentationRoom != nil || rows.count > 1 || inboundPanel != nil || rows.contains(where: { $0.controlRequested || $0.screenWall }) else {
            inboundPanel?.dismiss()
            inboundPanel = nil
            return
        }
        let panel = inboundPanel ?? InboundSessionsPanel()
        inboundPanel = panel
        panel.show(rows, handoffPending: handoffTask != nil, select: { [weak self] id in
            self?.selectInboundController(id)
        }, disconnect: { [weak self] id in
            self?.disconnectInboundSession(id)
        })
    }

    var inboundSessionRows: [InboundSessionRow] {
        inboundSessions.compactMap { model in
            let host = model.hostSession
            guard let id = host.connectionID else { return nil }
            let allowed = host.permitsRemoteControl(locallyAllowed: hostAllowsRemoteControl)
            return InboundSessionRow(id: id, name: host.inboundLabel,
                selected: model.holdsInboundControl && allowed, controlling: host.canControl,
                canSelect: reversePlaybackOwner == nil && model.connected && host.controlStatusSubscribed && allowed
                    && (!host.controlHandoff.available || host.controlHandoff.requested),
                controlRequested: host.controlHandoff.requested && !model.holdsInboundControl, screenWall: host.screenWall,
                presenting: host.presentationID != nil, handRaised: presentationRoom?.viewers[id] == true)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func selectInboundController(_ id: UUID?) {
        guard !ScreenLockState.isLockedOnConsole, let event = NSApp.currentEvent, let cg = event.cgEvent,
              PortMappingManager.acceptsApproval(type: event.type,
                  sourcePID: cg.getIntegerValueField(.eventSourceUnixProcessID),
                  timestamp: event.timestamp, requestedAt: 0),
              handoffTask == nil, id != inboundControl.holder else { return }
        if let id {
            guard hostAllowsRemoteControl, hostInputCleanup == nil, !inboundApprovalPending,
                  inboundSessionRows.contains(where: { $0.id == id && $0.canSelect }) else { return }
        }
        revokeInboundControl()
        let cleanup = hostInputCleanup
        handoffTask = Task { [weak self] in
            await cleanup?.value
            guard let self, !Task.isCancelled else { return }
            self.handoffTask = nil
            if let id, !self.inboundApprovalPending,
               let next = self.inboundSessions.first(where: { $0.hostSession.connectionID == id }),
               self.inboundSessionRows.contains(where: { $0.id == id && $0.canSelect }),
               next.hostSession.permitsRemoteControl(locallyAllowed: self.hostAllowsRemoteControl),
               next.hostSession.inputGate.snapshot().closed == false,
               self.inboundControl.grant(id) {
                next.refreshHostControl(accessibilityGranted: AXIsProcessTrusted(), refreshSharingStatus: true)
                next.hostSession.controlHandoff.grant()
                self.refreshInboundClipboard()
            }
            self.publishInboundSessions()
        }
        publishInboundSessions()
    }

    private func trackInboundInputCleanup(for host: HostSession) {
        let work = host.pendingInputCleanup
        guard !work.isEmpty else { return }
        let previous = hostInputCleanup
        hostInputCleanup = Task { [weak self] in
            await previous?.value
            for task in work { await task.value }
            guard let self else { return }
            self.hostInputCleanup = nil
            self.refreshPermissions()
            self.publishInboundSessions()
        }
    }

    private func revokeInboundControl() {
        let previous = inboundSessions.first(where: \.holdsInboundControl)
        if let previous { trackInboundInputCleanup(for: previous.hostSession) }
        inboundControl.revoke()
        if let previous {
            previous.hostSession.controlHandoff.reset()
            if !previous.hostSession.canControl { previous.hostSession.suspendInput() }
            previous.refreshHostControl(accessibilityGranted: AXIsProcessTrusted(), refreshSharingStatus: true)
        }
        refreshInboundClipboard()
    }

    func disconnectInboundSession(_ id: UUID) {
        guard !hostRestartingForUpdate, let owner = inboundSessions.first(where: { $0.hostSession.connectionID == id }) else { return }
        owner.closeHostSession(owner.hostSession, reason: owner.hostSession.presentationID == nil ? "已断开控制端" : "已移出演示", notify: true)
    }

    func inboundSessionNoteID(_ id: UUID) -> String? {
        guard let model = inboundSessions.first(where: { $0.hostSession.connectionID == id }), model.connected,
              let account = model.hostSession.accountConnection, !account.organization else { return nil }
        return account.session
    }

    func inboundTools(_ id: UUID) -> MacHostSessionTools? {
        inboundSessions.first { $0.hostSession.connectionID == id }?.hostSession.tools
    }
    func inboundPDFPrint(_ id: UUID) -> MacSessionPDFPrint? {
        inboundSessions.first { $0.hostSession.connectionID == id }?.hostSession.pdfPrint
    }

    func inboundSerialBridge(_ id: UUID) -> MacSerialBridge? {
        inboundSessions.first { $0.hostSession.connectionID == id }?.hostSession.serialBridge
    }

    func openInboundSerialBridge(_ id: UUID) {
        guard let owner = inboundSessions.first(where: { $0.hostSession.connectionID == id }),
              hasLocalDisplayConfirmation() else { return }
        let host = owner.hostSession
        let panel = host.serialPanel ?? MacSerialBridgePanel(bridge: host.serialBridge, peerName: host.inboundLabel) {
            [weak owner, weak host] device, since in
            guard let owner, let host, owner.hostSession === host, owner.hasLocalDisplayConfirmation(since: since),
                  !owner.hostApprovalBlocksInput else { return }
            host.serialBridge.approve(device)
        }
        host.serialPanel = panel
        panel.present()
    }

    var viewerSerialBridge: MacSerialBridge { viewerSession.serialBridge }

    func openViewerSerialBridge() {
        canvas.releaseControl()
        let viewer = viewerSession
        let panel = viewer.serialPanel ?? MacSerialBridgePanel(bridge: viewer.serialBridge, peerName: remoteName) {
            [weak self, weak viewer] device, since in
            guard let self, let viewer, self.viewerSession === viewer, self.hasLocalDisplayConfirmation(since: since) else { return }
            viewer.serialBridge.approve(device)
        }
        viewer.serialPanel = panel
        panel.present()
    }

    func chooseInboundPDF(_ id: UUID) {
        guard ScreenLockState.isUnlockedOnConsole, hasLocalDisplayConfirmation(), !hostApprovalBlocksInput else { return }
        inboundPDFPrint(id)?.choosePDF()
    }

    func inboundCamera(_ id: UUID) -> MacSessionCamera? {
        inboundSessions.first { $0.hostSession.connectionID == id }?.hostSession.camera
    }

    func chooseInboundCamera(_ id: UUID) {
        guard hasLocalDisplayConfirmation(), !hostApprovalBlocksInput, let camera = inboundCamera(id),
              !inboundSessions.contains(where: {
                  let other = $0.hostSession.camera
                  return other !== camera && (other.active || other.selecting)
              }) else { return }
        camera.chooseDevice(sessionName: inboundSessionRows.first(where: { $0.id == id })?.name ?? "控制端") {
            [weak self] since in self?.hasLocalDisplayConfirmation(since: since) == true
        }
    }

    private lazy var sessionDisplayMode = MacSessionDisplayMode()
    private var sessionDisplayModeExpiry: Task<Void, Never>?
    private var sessionDisplayRevision = 0
    @Published private(set) var sessionDisplayModeNotice: String?

    func canMatchSessionDisplay(_ id: UUID) -> Bool {
        guard hostAllowsRemoteControl, !hostRestartingForUpdate, !ScreenLockState.isLockedOnConsole,
              let model = inboundSessions.first(where: { $0.hostSession.connectionID == id }),
              model.connected, model.activeVideoState != nil else { return false }
        let host = model.hostSession
        return host.permitsRemoteControl(locallyAllowed: hostAllowsRemoteControl)
            && host.displayUpdatesSubscribed && host.capturedDisplay != nil && !host.applications.scoped
            && host.settingsTask == nil && host.displayTask == nil && host.pauseTask == nil
            && !host.paused && !host.qualityProbeRequested && host.effectsTask == nil && model.sessionEffects == .init()
    }

    private func hasLocalDisplayConfirmation(since: TimeInterval = 0) -> Bool {
        guard !ScreenLockState.isLockedOnConsole, let event = NSApp.currentEvent, let source = event.cgEvent else { return false }
        return PortMappingManager.acceptsApproval(type: event.type,
            sourcePID: source.getIntegerValueField(.eventSourceUnixProcessID),
            timestamp: event.timestamp, requestedAt: since)
    }

    func matchSessionDisplay(_ id: UUID) {
        guard hasLocalDisplayConfirmation(), canMatchSessionDisplay(id),
              let model = inboundSessions.first(where: { $0.hostSession.connectionID == id }),
              let state = model.activeVideoState, let captured = model.hostSession.capturedDisplay,
              let streamer = model.hostSession.streamer else { return }
        let display = captured.id
        if sessionDisplayMode.owner == id {
            restoreSessionDisplay(id)
            return
        }
        guard sessionDisplayMode.owner == nil else {
            sessionDisplayModeNotice = "另一会话正在临时使用本机显示模式"
            return
        }
        guard let proposal = MacSessionDisplayMode.propose(display: display, width: state.width, height: state.height,
                                                          fps: state.settings.framesPerSecond) else {
            sessionDisplayModeNotice = "没有可匹配当前画质的显示模式"
            return
        }
        guard proposal.original != proposal.target else {
            sessionDisplayModeNotice = "当前模式已适合会话画质：\(proposal.label)"
            return
        }
        let confirmation = NSAlert()
        confirmation.messageText = "临时匹配本机显示模式"
        confirmation.informativeText = "将正在共享的显示器设为 \(proposal.label)，最多 30 分钟。此操作也会影响正在观看同一显示器的其他会话。"
        confirmation.addButton(withTitle: "应用")
        confirmation.addButton(withTitle: "取消")
        let revision = sessionDisplayRevision
        let requestedAt = ProcessInfo.processInfo.systemUptime
        guard confirmation.runModal() == .alertFirstButtonReturn, hasLocalDisplayConfirmation(since: requestedAt),
              canMatchSessionDisplay(id), model.activeVideoState == state,
              model.hostSession.streamer === streamer, model.hostSession.capturedDisplay == captured,
              sessionDisplayRevision == revision else { return }
        let result = sessionDisplayMode.apply(proposal, owner: id, now: SessionClock.now)
        sessionDisplayModeNotice = result == .applied ? "已临时应用 \(proposal.label)" : "显示模式未能匹配，请检查本机显示设置"
        if let deadline = sessionDisplayMode.deadline, sessionDisplayMode.owner == id {
            sessionDisplayModeExpiry?.cancel()
            sessionDisplayModeExpiry = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(max(0, deadline - SessionClock.now))) } catch { return }
                self?.restoreSessionDisplay(id)
            }
        }
        if result == .applied, let peer = model.hostSession.peer {
            model.scheduleHostDisplayHotUpdate(targetDisplayID: display, requestID: nil, peer: peer,
                                               keepDisplay: model.hostSession.keepsDisplay)
        }
    }

    func ownsSessionDisplayMode(_ id: UUID) -> Bool { sessionDisplayMode.owner == id }

    func cancelSessionDisplayMatch(_ id: UUID) {
        guard hasLocalDisplayConfirmation() else { return }
        restoreSessionDisplay(id)
    }

    private func restoreSessionDisplay(_ id: UUID) {
        guard sessionDisplayMode.owner == id else { return }
        switch sessionDisplayMode.release(id) {
        case .restored: sessionDisplayModeNotice = "已恢复本机原显示模式"
        case .changedLocally: sessionDisplayModeNotice = "保留本机当前显示设置"
        case .failed: sessionDisplayModeNotice = "未能恢复本机原显示模式，请检查本机显示设置"
        default: break
        }
        if sessionDisplayMode.owner == nil { sessionDisplayModeExpiry?.cancel(); sessionDisplayModeExpiry = nil }
    }

    private func observeSessionDisplayMode() {
        sessionDisplayRevision += 1
        guard sessionDisplayMode.owner != nil else { return }
        sessionDisplayMode.observe()
        if sessionDisplayMode.owner == nil {
            sessionDisplayModeExpiry?.cancel()
            sessionDisplayModeExpiry = nil
            sessionDisplayModeNotice = "显示设备或模式已改变，保留本机当前设置"
        }
    }

    private var hostRestartingForUpdate = false
    private var hostCaptureCleanup: Task<Void, Never>?
    private var viewerSession = ViewerSession()
    private var startingBitrates = MediaStartingBitrate()
    private var generation = UUID()
    private var activity: NSObjectProtocol?
    private var hostPowerMonitor: HostPowerMonitor?
    private var hostActivity: HostActivityController?
    private var metricsTimer: Timer?
    #if QUIETDESK_LAN_CHECK
    var checkQuality: StreamSettings?
    var checkDiagnostics: ((PerformanceDiagnostics) -> Void)?
    var checkTransport: String? {
        guard viewerSession.media != nil else { return connected ? "shared" : nil }
        if case .committed(let path, _) = viewerSession.videoPath { return path.rawValue }
        return nil
    }
    #endif
    private var performanceDiagnostics: PerformanceDiagnostics?
    private let performanceQueue = DispatchQueue(label: "quietdesk.performance", qos: .utility)
    private var screenshotSavePending = false
    private let snapshotQueue = DispatchQueue(label: "quietdesk.remote-snapshot", qos: .userInitiated)
    private let hostInputQueue = DispatchQueue(label: "quietdesk.host-input", qos: .userInteractive)
    private var performanceTimer: DispatchSourceTimer?
    private var performanceConnectionID = 0
    private var performanceRole: DiagnosticLog.Role?
    private var performanceExport: DiagnosticExportRecorder?
    private var permissionTimer: Timer?
    private var permissionRefreshTask: Task<Void, Never>?
    private var permissionGuide: PermissionGuide?
    var updatePromptBlocked: Bool {
        permissionGuide?.isVisible == true || error != nil || pendingFileOffer != nil
            || hostApprovalBlocksInput || pendingConnectionApproval != nil
    }
    var hasIncomingControlConnection: Bool { mode == .host && !inboundSessions.isEmpty }
    var hasInboundController: Bool { inboundSessions.contains { $0.hostSession.canControl } }
    var accountControllerName: String? { hostSession.accountConnection?.peer.name }
    var currentHostConnectionID: UUID? { mode == .host ? inboundSessions.first?.hostSession.connectionID : nil }
    var isHostQualityProbeActive: Bool { mode == .host && inboundSessions.contains { $0.hostSession.qualityProbeActive } }
    var isHostUpdateCheckReady: Bool { mode == .host && !hostRestartingForUpdate && inboundSessions.allSatisfy { $0.hostSession.updateCheckReady } }
    var currentHostSharedScreen: NSScreen? {
        guard mode == .host else { return nil }
        let owner = inboundSessions.first(where: \.holdsInboundControl) ?? inboundSessions.first
        let sharedDisplayID = owner?.hostSession.capturedDisplay?.id ?? displayID
        return NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == sharedDisplayID
        } ?? NSScreen.main
    }
    /// This Mac is connecting to, connected to or about to reconnect to another Mac.
    var isControllingAnotherMac: Bool { mode == .viewer && (active || working || connected || reconnecting) }
    private var capsLockStartAttempted = false
    private var controlStatusUpdatesEnabled = false
    private var lastMetrics = SessionClock.now
    private var reconnectTask: Task<Void, Never>?
    private var hostUpdateDeadlineTask: Task<Void, Never>?
    private var hostRetryTask: Task<Void, Never>?
    private var retryBackoff = RetryBackoff()
    private var hostBackoff = RetryBackoff()
    private var hostingRequested = false {
        didSet { if hostingRequested != oldValue { publishAccountHost() } }
    }
    private var clipboardSync: ClipboardSync?
    private var supportsClipboard = false
    private var remoteClipboardEnabled = false
    private var remoteFileApproval = false
    private var remoteClipboardChunkWindow = false
    private var remoteDecoupledFileTransfer = false
    private var remoteOnDemandClipboard = false
    private var remotePhysicalFilePaste = false
    private var remoteProvidesFileRootNames = false
    private var remoteReceivesAutomaticClipboard = true
    private var remoteClipboardFocusAware = false
    private var remoteWantsCopyNotice = false
    private var remoteLocalCopySerial: UInt64?
    private var heldLocalCopySerial: UInt64 = 0
    private var lastClipboardReceivePreference: Bool?
    private var clipboardHandoffTask: Task<Void, Never>?
    private var clipboardFilePrompt: ClipboardFilePrompt?
    private var clipboardSession: UUID?
    /// 控制端自动重连前剪贴板已处理到的版本；手动断开或关闭同步后清空。
    private var clipboardHandledChange: Int?
    private var initialLaunchHandled = false
    private var loginWindowHandled = false
    private var shouldMinimizeOnLaunch = false
    enum SessionDestination {
        case legacy(Target)
        case account(AccountLaunchTarget)
    }

    struct SessionLaunch {
        let destination: SessionDestination
        var target: Target? {
            if case .legacy(let target) = destination { return target }
            return nil
        }
        let identity: RemoteSessionTargetIdentity
        let address: String
        let port: String
        let relayStrategy: RelayConnectionStrategy
        let targetRelayDeviceID: String
        let selectedConnectionID: UUID?
        let viewerCode: String
        var mediaTCPOnly: Bool
        var benchmarkKind: RouteBenchmarkKind?
        var applicationOnly = false
    }
    private var lastSessionLaunch: SessionLaunch?
    private var repeatedLaunch: SessionLaunch? {
        guard var launch = lastSessionLaunch else { return nil }
        if launch.benchmarkKind == nil { launch.mediaTCPOnly = mediaTCPOnly }
        return launch
    }
    var idCodeRequested: ((Int) -> Void)?

    @MainActor
    private final class AccountViewerAttempt {
        let destination: AccountLaunchTarget
        var cache: AccountRouteRunner.Cache?
        var lease: AccountRouteLease?
        var work: Task<Void, Never>?
        var switching: Task<Void, Never>?
        var selectedRelay: AccountRouteRunner.RelaySelection?
        var restoreRelay: AccountRouteRunner.RelaySelection?
        var relaySwitchAllowed = false
        var subscription: AnyCancellable?
        var startedAt: Date?
        var trafficBaseline: DiagnosticTrafficBreakdown?
        var finishedTraffic: DiagnosticTrafficBreakdown?
        var lastPathProbe: ContinuousClock.Instant?
        var linePath: String?
        var reusedCredential = false
        var requiresProxy = false
        var allowsPublicDirect = true
        var allowsReverseDirect = true
        var serviceSession: String?
        var secret: String?
        var label = ""

        init(_ destination: AccountLaunchTarget, secret: String?) {
            self.destination = destination
            self.secret = secret
        }
    }
    private let screenWallViewer: Bool
    weak var screenWallTile: ScreenWallTile?
    private var accountAttempt: AccountViewerAttempt?
    @Published private(set) var switchingRelayNode: String?
    struct Target {
        let address: String
        let port: UInt16
        let key: PairingKey
        var recordID: UUID?
        var trafficEndpoint: TrafficEndpoint
        var tailnetHost: String?
        var preferredTailnetSource: TailnetSource?
        var preferredTailnetControlURL: String?
        var relay: RelayConnectionInfo?
        var relayAccessKey: Data?
        var relayCertificate: RelayNodeCertificate?
        var relayLeafPin: RelayLeafPin?
        var accountRelayID: String?
        /// Every node this connection may use, best first; `relay` is the one in use.
        var relayRoutes: [RelayRoute] = []
        var relayRoutesOrdered = false
        var relayRouteRevision: UUID?
        /// Explicit switching changes the transport for this session without creating another device card.
        var reuseSavedRecord = false
        var expectedSavedHostID: UUID?
        var knownHostRelayDigests: Set<String> = []
        var routeSelectionReason: DiagnosticRoute.SelectionReason?

        func using(_ route: RelayRoute) -> Target {
            var next = self
            next.relay = route.info
            next.relayAccessKey = route.credentials.accessKey
            next.relayCertificate = route.credentials.certificate
            next.relayLeafPin = route.credentials.leafPin
            next.accountRelayID = route.credentials.accountRelayID
            if address.isEmpty, let endpoint = try? TrafficEndpoint(address: route.info.endpoint.host, port: route.info.endpoint.port) {
                next.trafficEndpoint = endpoint
            }
            return next
        }
    }
    struct RelayRoute {
        let info: RelayConnectionInfo
        let credentials: RelayConfiguredCredentials
    }
    private var target: Target?
    private(set) var selectedConnectionID: UUID?
    private var savedTarget = false
    private var viewerQualityPolicy = ViewerQualityPolicy()
    private var savedVideoPreset: SessionQualityPreset?
    private var savedChromaPreference: VideoChromaSubsampling?
    private var preferredDisplayID = CGMainDisplayID()
    private var screenObserver: NSObjectProtocol?
    private var powerObservers: [NSObjectProtocol] = []
    private var systemSleeping = false
    private var displayRefreshTask: Task<Void, Never>?
    private var hostPreparationTask: Task<Void, Never>?
    private let hostStartupDeadline = ConnectionStartupDeadline()
    private var hostStartupPhase = DiagnosticLog.StartupPhase.shareableContent
    private let trafficHistoryStore: TrafficHistoryStore
    let routeBenchmarkStore: RouteQualityBenchmarkStore
    private var trafficSession: TrafficSession?
    private var effectsCleanupTask: Task<Void, Never>?
    private var effectsCleanupsRunning = 0
    private var idlePolicy = SessionIdlePolicy(now: SessionClock.now)
    private var pauseTransmission = SessionPauseTransmission()
    private var wakeInputGate = SessionWakeInputGate()
    private var reconnectDeferredForIdle = false
    private var windowActivityMonitor: Any?
    private var sessionFocusObservers: [NSObjectProtocol] = []
    private var sessionWorkspaceObservers: [NSObjectProtocol] = []
    private var sessionLockObservers: [NSObjectProtocol] = []
    private var localScreensAsleep = false
    private var focusRefreshTask: Task<Void, Never>?
    private var suppressIdleFocusWake = false
    private var freshFrameRequiredOnReconnect = false
    private var controlResumption = ControlResumption()

    init(mode: Mode, services: DeskServices, hostParent: DeskModel? = nil, screenWallViewer: Bool = false) {
        self.screenWallViewer = screenWallViewer
        self.mode = mode
        self.services = services
        portMappings = services.portMappings
        trafficHistory = services.trafficHistory
        trafficHistoryStore = services.trafficHistoryStore
        connectionReportHistory = services.connectionReportHistory
        connectionReportHistoryStore = services.connectionReportHistoryStore
        routeBenchmarkStore = services.routeBenchmarkStore
        idlePolicy = SessionIdlePolicy(now: SessionClock.now, enabled: !disableIdleAutoPause)
        if let data = UserDefaults.standard.data(forKey: "streamSettings"),
           let saved = try? JSONDecoder().decode(StreamSettings.self, from: data),
           (try? saved.validateControlValues()) != nil {
            if let data = UserDefaults.standard.data(forKey: "higherFrameRateStreamSettings"),
               let higher = try? JSONDecoder().decode(StreamSettings.self, from: data),
               higher.framesPerSecond > 60, (try? higher.validateControlValues()) != nil,
               higher.highRefreshCompatible == saved { chosenSettings = higher }
            else { chosenSettings = saved }
        }
        if let id = UserDefaults.standard.object(forKey: "sharedDisplay") as? Int { preferredDisplayID = CGDirectDisplayID(clamping: id) }
        displayID = preferredDisplayID
        self.hostParent = hostParent
        if let hostParent {
            clipboardEnabled = hostParent.clipboardEnabled
            chosenSettings = hostParent.chosenSettings
            preferredDisplayID = hostParent.preferredDisplayID
            displayID = hostParent.displayID
            active = true
            hostingRequested = true
            return
        }
        if screenWallViewer { return }
        services.register(self)
        if mode == .host {
            let powerMonitor = HostPowerMonitor()
            let activityController = HostActivityController(
                readPowerEnvironment: { [weak powerMonitor] in
                    powerMonitor?.readEnvironment() ?? HostPowerMonitor.currentEnvironment()
                }
            )
            powerMonitor.onChange = { [weak self] in
                self?.refreshHostActivity()
            }
            powerMonitor.start()
            hostPowerMonitor = powerMonitor
            hostActivity = activityController
            portMappings.onApprovalVisibilityChanged = { [weak self] _ in self?.refreshHostApprovalInputGate() }
            managedHostObservation = services.account.$managedHostMode.dropFirst().sink { [weak self] mode in
                guard let self, mode == .organization || mode == .blocked && self.services.account.managedHostBound else { return }
                let reason = mode == .organization ? ManagedHostMode.reason : ManagedHostMode.unavailable
                let sharing = self.active || self.working
                self.setMappingHosting(false)
                self.setFileTransferHosting(false)
                if sharing { self.stop(reason: reason) }
                self.status = reason
            }
            accountHostObservation = services.account.$snapshot.sink { [weak self] snapshot in
                self?.accountHostStateChanged(snapshot)
            }
        }
        accountRelayObservation = services.account.$snapshot.sink { [weak self] snapshot in
            self?.applyAccountRelayConfiguration(snapshot)
        }
        refreshDisplays()
        if hostParent == nil {
            screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        if self.mode == .host { self.observeSessionDisplayMode() }
                        self.displayRefreshTask?.cancel()
                        self.displayRefreshTask = Task { [weak self] in
                            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                            guard let self, !Task.isCancelled else { return }
                            self.displayRefreshTask = nil
                            self.refreshDisplays()
                            for owner in self.inboundModels.values { owner.refreshDisplays() }
                            self.refreshHostActivity()
                        }
                    }
                }
        }

        let workspacePowerNotifications: [Notification.Name] = mode == .host
            ? [NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification,
               NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification]
            : [NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification]
        powerObservers = workspacePowerNotifications.map { name in
            NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    switch name {
                    case NSWorkspace.willSleepNotification: self?.systemWillSleep()
                    case NSWorkspace.didWakeNotification: self?.systemDidWake()
                    default: self?.refreshHostActivity()
                    }
                }
            }
        }

        canvas.scalingMode = canvasScalingMode
        canvas.onDisplayWindowReadyChanged = { [weak self] in
            guard let self else { return }
            if self.canvas.displayWindowReady { self.viewerApplications.presented() }
            self.refreshViewerControl()
            self.publishSessionPause()
        }
        canvas.onDecodedFormat = { [weak self] color, codec in
            guard let self, self.connected, self.viewerMayViewVideo else { return }
            if self.observedVideoColor != color { self.observedVideoColor = color }
            if self.observedVideoCodec != codec { self.observedVideoCodec = codec }
        }
        canvas.onVideoViewportChange = { [weak self] in self?.scheduleViewerVideoViewport() }
        canvas.shortcutPreferences = shortcutPreferences
        applyKeyboardShortcutOverride()
        shortcutPreferencesObservation = NotificationCenter.default.publisher(for: Self.shortcutPreferencesChanged)
            .sink { [weak self] note in
                guard let self, let other = note.object as? DeskModel, other !== self,
                      self.shortcutPreferences != other.shortcutPreferences else { return }
                self.shortcutPreferences = other.shortcutPreferences
            }
        canvas.onUserActivity = { [weak self] in self?.recordSessionActivity() }
        canvas.onInput = { [weak self] value in
            guard let self else { return }
            self.recordSessionActivity()
            let allowed = self.wakeInputGate.allows(value, suspended: self.sessionInputSuspended || self.desktopActionWorking || !self.connected)
            guard self.connected, self.effectiveViewerCanControl, allowed else {
                if value.kind == .scroll { DiagnosticLog.shared.count(.scrollSuppressed) }
                return
            }
            var input = value
            if input.applicationText != nil {
                guard let epoch = self.canvas.localInputEpoch, epoch == input.applicationEpoch,
                      self.viewerApplications.selection?.epoch == epoch else { return }
            }
            input.managedInputEpoch = self.viewerSession.managedInputEpoch
            input.applicationEpoch = self.viewerApplications.selection?.epoch
            if self.viewerApplications.scoped && input.relativeMouse == true { return }
            if input.kind == .switchInputSource && !self.viewerApplications.allowsInputSourceSwitch {
                self.showRemoteTypingNotice("更新被控 Mac 上的 QuietDesk 后，可在远程应用中切换输入法")
                return
            }
            if input.kind == .switchInputSource || input.kind == .toggleCapsLock {
                guard self.supportsInputActions else { return }
            }
            if [.magnify, .rotate, .smartMagnify].contains(input.kind) {
                guard self.supportsTrackpadGestures else { return }
            }
            if input.relativeMouse == true {
                guard self.supportsRelativeMouse else { return }
            }
            if self.canvas.usesCapsLockActions { input.independentCapsLock = true }
            if [.move, .drag, .down, .up, .scroll, .magnify, .rotate, .smartMagnify].contains(input.kind),
               self.viewerSession.pointerSequence < UInt64.max {
                self.viewerSession.pointerSequence += 1
                input.pointerSequence = self.viewerSession.pointerSequence
            }
            if (input.kind == .move || input.kind == .drag),
               !self.canvas.isFlushingPointerMoves,
               self.viewerSession.media?.sendInteractiveInput(input) == true {
                return
            }
            do {
                if input.kind != .move, input.kind != .drag, self.viewerSession.media?.sendReliableInput(input) == true {
                    if input.kind == .scroll { DiagnosticLog.shared.count(.scrollSent) }
                    return
                }
                let message = try Wire.json(.input, input)
                if input.kind == .scroll {
                    self.peer?.send(message) { success in
                        DiagnosticLog.shared.count(success ? .scrollSent : .scrollSuppressed)
                    }
                } else if input.kind == .switchInputSource, let media = self.viewerSession.media {
                    media.sendAfterReliableInput(message)
                } else { self.peer?.send(message) }
            } catch {
                self.recordDiagnosticFailure(.inputFailed, error: error)
                self.error = error.localizedDescription
            }
        }
        canvas.onRelease = { [weak self] in
            guard let self, self.mode == .viewer, self.connected else { return }
            if let media = self.viewerSession.media { media.sendAfterReliableInput(Message(.releaseInput)) }
            else { self.peer?.send(Message(.releaseInput)) }
        }
        canvas.onExplicitRelease = { [weak self] in
            self?.controlResumption.cancel()
            self?.cancelRemoteTypedText()
        }
        canvas.onFocus = { [weak self] focused in
            guard let self else { return }
            if self.controlling, !focused { self.beginClipboardHandoff() } else if focused { self.endClipboardHandoff() }
            if !focused { self.clearApplicationCandidates() }
            self.controlling = focused
            // The picture has the keyboard again, by the hand-back or a click; nothing is left to hand back.
            if focused { self.controlResumption.cancel() }
            self.refreshClipboardFocus()
        }
        canvas.relativeMouseSensitivity = relativeMouseSensitivity
        // Every open session has its own model; the setting is one for all of them.
        relativeMouseSensitivityObservation = NotificationCenter.default.publisher(for: Self.relativeMouseSensitivityChanged)
            .sink { [weak self] note in
                guard let self, let other = note.object as? DeskModel, other !== self,
                      self.relativeMouseSensitivity != other.relativeMouseSensitivity else { return }
                self.relativeMouseSensitivity = other.relativeMouseSensitivity
            }
        fullScreenToolbarMetricsObservation = NotificationCenter.default.publisher(for: Self.fullScreenToolbarMetricsChanged)
            .sink { [weak self] note in
                guard let self, let other = note.object as? DeskModel, other !== self,
                      self.fullScreenToolbarMetrics != other.fullScreenToolbarMetrics else { return }
                self.fullScreenToolbarMetrics = other.fullScreenToolbarMetrics
            }
        canvas.onRelativeMouseCaptureChanged = { [weak self] captured in
            self?.relativeMouseCaptured = captured
        }
        canvas.onFailure = { [weak self] message in
            DiagnosticLog.shared.record(.captureFailed, role: .viewer, state: .failed)
            self?.peer?.close(message, retryable: true)
        }
        canvas.holdsPaste = { [weak self] in self?.clipboardSync?.holdsPaste == true }
        canvas.onRemoteCopyOrCut = { [weak self] in
            self?.viewerSession.directPaste.copiedRemotely()
            self?.clipboardSync?.discardPendingLocalCopy()
        }
        canvas.onDirectPaste = { [weak self] in self?.pasteIntoCurrentWindow() == true }
        canvas.onPaste = { [weak self] input in
            guard let self, let peer = self.peer, self.connected else { return }
            self.recordSessionActivity()
            guard !self.sessionInputSuspended, !self.desktopActionWorking else { return }
            let interaction = self.canvas.interactionRevision
            let inputEpoch = self.viewerSession.managedInputEpoch
            let applicationEpoch = self.viewerApplications.selection?.epoch
            self.clipboardStatus = "正在等待剪贴板同步后粘贴…"
            self.clipboardSync?.prepareForPaste { [weak self, weak peer] success in
                guard let self, let peer, self.peer === peer, self.connected else { return }
                guard success, !self.sessionInputSuspended, !self.desktopActionWorking, self.canvas.interactionRevision == interaction,
                      self.viewerSession.managedInputEpoch == inputEpoch, self.effectiveViewerCanControl,
                      self.viewerApplications.selection?.epoch == applicationEpoch,
                      self.canvas.window?.firstResponder === self.canvas, self.canvas.window?.isKeyWindow == true else {
                    self.clipboardStatus = "粘贴未执行：同步失败、焦点离开或等待期间进行了其他操作"
                    return
                }
                do {
                    self.clipboardStatus = "剪贴板已就绪，已发送粘贴"
                    var down = input
                    down.managedInputEpoch = inputEpoch
                    down.applicationEpoch = applicationEpoch
                    if self.canvas.usesCapsLockActions { down.independentCapsLock = true }
                    var up = down
                    up.kind = .keyUp
                    up.flags = UInt64(NSEvent.modifierFlags.rawValue)
                    for key in [down, up] where self.viewerSession.media?.sendReliableInput(key) != true {
                        peer.send(try Wire.json(.input, key))
                    }
                } catch { self.clipboardStatus = error.localizedDescription }
            }
        }
        canvas.onToggleFullScreen = { [weak self] in self?.toggleFullScreen() }
        canvas.onCaptureFrame = { [weak self] in self?.saveRemoteScreenshot() }
        canvas.onLocalShortcutAction = { [weak self] action in self?.performLocalShortcutAction(action) }
        canvas.canAcceptFileDrop = { [weak self] urls in self?.canSendDroppedFiles(urls) == true }
        canvas.onDropFiles = { [weak self] urls in self?.sendDroppedFiles(urls) == true }
        canvas.onFullScreen = { [weak self] enabled in
            guard let self, self.isFullScreen != enabled else { return }
            self.isFullScreen = enabled
        }
        canvas.onSystemShortcutStatus = { [weak self] message, running in
            guard let self else { return }
            if self.systemShortcutStatus != message { self.systemShortcutStatus = message }
            if self.systemShortcutsRunning != running { self.systemShortcutsRunning = running }
        }
        canvas.capsLockMonitor.onFailure = { [weak self] message in
            let failedMonitor = self?.canvas.capsLockMonitor.generation
            DispatchQueue.main.async {
                guard let self, self.canvas.capsLockMonitor.generation == failedMonitor else { return }
                self.canvas.capsLockMonitor.stop()
                self.canvas.usesCapsLockActions = false
                self.capsLockRunning = false
                self.inputStatus = "\(message)；请点击重新检测，已勾选时可完全退出后重开，无需反复添加"
            }
        }
        if mode == .viewer {
            refreshPermissionsAsync(checkScreenCapture: false)
        } else {
            refreshPermissions(checkScreenCapture: true)
        }
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let guideVisible = self.permissionGuide?.isVisible == true
                guard self.connected || self.hasIncomingControlConnection || self.capsLockEnabled || guideVisible else { return }
                self.refreshPermissionsAsync(checkScreenCapture: guideVisible)
            }
        }
        if let permissionTimer { RunLoop.main.add(permissionTimer, forMode: .common) }
    }

    private var diagnosticRole: DiagnosticLog.Role { mode == .viewer ? .viewer : .host }

    func setPerformanceDiagnosticsEnabled(_ enabled: Bool) {
        guard performanceDiagnosticsEnabled != enabled else { return }
        if !enabled { flushPerformanceDiagnostics() }
        performanceDiagnosticsEnabled = enabled
        performanceDiagnostics?.setEnabled(enabled)
        DiagnosticLog.shared.record(.performanceDiagnosticsChanged, role: diagnosticRole,
            state: enabled ? .enabled : .disabled)
        if enabled, let activeVideoState { recordVideoConfiguration(activeVideoState) }
    }

    private func attachPerformanceDiagnostics(_ diagnostics: PerformanceDiagnostics, role: DiagnosticLog.Role) {
        performanceTimer?.cancel()
        performanceConnectionID += 1
        let connectionID = performanceConnectionID
        performanceRole = role
        #if QUIETDESK_LAN_CHECK
        checkDiagnostics?(diagnostics)
        #endif
        performanceDiagnostics = diagnostics
        diagnostics.setEnabled(performanceDiagnosticsEnabled)
        let timer = DispatchSource.makeTimerSource(queue: performanceQueue)
        timer.schedule(deadline: .now() + 5, repeating: 5)
        let export = connectionDiagnostics?.anonymousExport
        performanceExport = export
        timer.setEventHandler {
            for summary in diagnostics.drain() {
                export?.record(summary)
                DiagnosticLog.shared.recordPerformance(summary, role: role, connectionID: connectionID)
            }
        }
        performanceTimer = timer
        timer.resume()
    }

    func flushPerformanceDiagnostics() {
        guard let performanceDiagnostics, let performanceRole else { return }
        let connectionID = performanceConnectionID
        let export = performanceExport
        // Finish any timer drain and enqueue its rows before the log export can start.
        performanceQueue.sync {
            for summary in performanceDiagnostics.drain() {
                export?.record(summary)
                DiagnosticLog.shared.recordPerformance(summary, role: performanceRole, connectionID: connectionID)
            }
        }
    }

    private func recordDiagnosticFailure(_ event: DiagnosticLog.Event, error: Error) {
        var values: [DiagnosticLog.Field: Int] = [:]
        if let failure = error as? DeskError, case .system(_, let code) = failure {
            values[.statusCode] = Int(code)
        }
        DiagnosticLog.shared.record(event, role: diagnosticRole, state: .failed, values: values, error: error)
    }

    /// An automatic change also records why it was made: 1 network, 2 raised, 3 host encoder, 4 local decoder,
    /// 5 sustained LAN latency; with the slower codec's time per frame for compute pressure. `videoCodec` is
    /// 1 for H.264, 2 for HEVC 4:2:0, 3 for HEVC 4:4:4, and 4 for AV1.
    private func recordVideoConfiguration(_ state: VideoStreamState, succeeded: Bool = true,
                                          adjustment: MediaQualityPolicy.Adjustment? = nil) {
        var values: [DiagnosticLog.Field: Int] = [.width: state.width, .height: state.height, .fps: state.settings.framesPerSecond,
                                                   .targetBitrate: state.settings.videoKbps * 1000,
                                                   .maximumDimension: state.settings.longestEdge,
                                                   .videoCodec: activeVideoCodec == .av1 ? 4 : (activeVideoCodec == .hevc ? (activeVideoChroma == .yuv444 ? 3 : 2) : 1)]
        switch adjustment {
        case .localLatency?: values[.qualityCause] = 5
        case .network?: values[.qualityCause] = 1
        case .raise?: values[.qualityCause] = 2
        case .sustainedSize?: values[.qualityCause] = 6
        case .compute(let cause, let milliseconds)?:
            values[.qualityCause] = cause == .encoder ? 3 : 4
            if let milliseconds, milliseconds.isFinite { values[.computeMicroseconds] = Int(min(60_000, milliseconds) * 1_000) }
        case nil: break
        }
        DiagnosticLog.shared.record(.streamConfigured, role: diagnosticRole, state: succeeded ? .ready : .failed, values: values)
    }

    private func recordClipboardDiagnostic(_ event: ClipboardSync.DiagnosticEvent) {
        func payload(_ event: DiagnosticLog.Event, state: DiagnosticLog.State,
                     kind: ClipboardSync.PayloadKind, count: Int) {
            DiagnosticLog.shared.record(event, role: diagnosticRole, state: state,
                values: [.fileCount: count, .payloadType: kind == .text ? 0 : kind == .png ? 1 : 2])
        }
        switch event {
        case .sending(let kind, let count): payload(.clipboardOffered, state: .local, kind: kind, count: count)
        case .sent(let kind, let count): payload(.clipboardCompleted, state: .local, kind: kind, count: count)
        case .sendFailed(let kind, let count): payload(.clipboardFailed, state: .local, kind: kind, count: count)
        case .applied(let kind, let count): payload(.clipboardCompleted, state: .remote, kind: kind, count: count)
        case .applyFailed(let kind, let count): payload(.clipboardFailed, state: .remote, kind: kind, count: count)
        case .fileOfferReceived(let count, let bytes):
            DiagnosticLog.shared.record(.clipboardOfferReceived, role: diagnosticRole, state: .remote,
                values: [.fileCount: count, .totalBytes: Int(clamping: bytes)])
        case .fileOfferAccepted: DiagnosticLog.shared.record(.clipboardAccepted, role: diagnosticRole, state: .accepted)
        case .fileOfferRejected: DiagnosticLog.shared.record(.clipboardRejected, role: diagnosticRole, state: .rejected)
        case .staleFilesSuppressed: DiagnosticLog.shared.record(.clipboardEchoSuppressed, role: diagnosticRole)
        }
    }

    func flushTrafficHistory() {
        if let trafficSession, let peer { trafficSession.receive(peer.trafficMeter.snapshot()) }
        trafficHistoryStore.flush()
    }

    private func makeTrafficSession(for peer: Peer, endpoint: TrafficEndpoint? = nil) -> TrafficSession {
        let history = trafficHistoryStore
        let session = TrafficSession(connectionID: peer.trafficMeter.connectionID, endpoint: endpoint,
            onDelta: { endpoint, delta in history.record(endpoint, delta: delta) },
            onError: { history.reportCountingError($0) })
        peer.trafficMeter.onUpdate = session.receive
        return session
    }

    func toggleFullScreen() {
        guard let window = canvas.window ?? NSApp.keyWindow else { return }
        window.toggleFullScreen(nil)
    }

    /// Releases the remote keyboard and mouse for local session UI, remembering to hand them back.
    func releaseControlForLocalUI() {
        controlResumption.localUIOpened(controlling: controlling)
        canvas.releaseControl()
    }

    /// The local UI is gone: the keyboard goes back to the picture if it had it.
    func resumeControlAfterLocalUI() {
        controlResumption.localUIClosed(now: SessionClock.uptime)
        // The menu or panel finishes closing first; a window that is not key yet is asked again when it is.
        DispatchQueue.main.async { [weak self] in self?.resumeControlIfReady() }
    }

    /// Releases control because the user asked for it; it stays released.
    func releaseControlByChoice() {
        controlResumption.cancel()
        canvas.releaseControl()
    }

    private func resumeControlIfReady() {
        guard let window = canvas.window else { return }
        let ready = NSApp.isActive && window.isKeyWindow && window.attachedSheet == nil
            && (window.firstResponder == nil || window.firstResponder === window)
        guard controlResumption.takeResume(now: SessionClock.uptime,
                                           canControl: mode == .viewer && connected && effectiveViewerCanControl,
                                           ready: ready) else { return }
        window.makeFirstResponder(canvas)
    }

    func requestInputMonitoring() {
        if mode == .viewer { canvas.releaseControl() }
        openPermissionSettings(.inputMonitoring)
    }

    func setCapsLockEnabled(_ enabled: Bool) {
        capsLockEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "capsLockActions")
        refreshPermissions(retryCapsLock: true)
        if !enabled { inputStatus = "Caps Lock 转发已关闭" }
    }

    private var permissionRefreshRevision: (input: UInt64, screen: UInt64) = (0, 0)

    static func refreshPermissionsAfterActivation(for models: DeskModels) async {
        let revisions = Dictionary(uniqueKeysWithValues: models.all.map { ($0.sessionID, $0.permissionRefreshRevision) })
        let (accessibility, inputMonitoring, screenRecording) = await Task.detached {
            (AXIsProcessTrusted(),
             IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted,
             CGPreflightScreenCaptureAccess())
        }.value
        guard !Task.isCancelled else { return }
        for model in models.all {
            guard let revision = revisions[model.sessionID] else { continue }
            // Periodic and manual checks may have supplied newer results while the system calls ran.
            let useInputSample = model.permissionRefreshRevision.input == revision.input
            let useScreenSample = model.mode == .host && model.permissionRefreshRevision.screen == revision.screen
            model.applyPermissions(accessibility: useInputSample ? accessibility : model.localAccessibility,
                                   inputMonitoring: useInputSample ? model.mode == .viewer && inputMonitoring : model.localInputMonitoring,
                                   screenRecording: useScreenSample ? screenRecording : nil,
                                   retryCapsLock: true)
        }
    }

    func refreshPermissions(checkScreenCapture: Bool = false, retryCapsLock: Bool = false,
                            managedDesktop: ManagedMacDesktop? = nil) {
        #if !QUIETDESK_LAN_CHECK
        permissionRefreshTask?.cancel()
        permissionRefreshTask = nil
        let readScreen = checkScreenCapture && mode == .host
        applyPermissions(accessibility: managedDesktop?.accessibility ?? AXIsProcessTrusted(),
                         inputMonitoring: mode == .viewer && IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted,
                         screenRecording: readScreen ? managedDesktop?.screenRecording ?? CGPreflightScreenCaptureAccess() : nil,
                         retryCapsLock: retryCapsLock)
        #endif
    }

    private func refreshPermissionsAsync(checkScreenCapture: Bool = false, retryCapsLock: Bool = false) {
        #if !QUIETDESK_LAN_CHECK
        permissionRefreshTask?.cancel()
        let expectedRevision = permissionRefreshRevision
        let isHost = mode == .host
        let isViewer = mode == .viewer
        let readScreen = checkScreenCapture && isHost
        permissionRefreshTask = Task { [weak self] in
            let (accessibility, inputMonitoring, screenRecording) = await Task.detached(priority: .userInitiated) {
                (AXIsProcessTrusted(),
                 isViewer && IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted,
                 readScreen ? CGPreflightScreenCaptureAccess() : nil)
            }.value
            guard let self, !Task.isCancelled else { return }
            let useInputSample = self.permissionRefreshRevision.input == expectedRevision.input
            let useScreenSample = isHost && self.permissionRefreshRevision.screen == expectedRevision.screen
            self.applyPermissions(
                accessibility: useInputSample ? accessibility : self.localAccessibility,
                inputMonitoring: useInputSample ? (self.mode == .viewer && inputMonitoring) : self.localInputMonitoring,
                screenRecording: useScreenSample ? screenRecording : nil,
                retryCapsLock: retryCapsLock
            )
        }
        #endif
    }

    private func recordAccessibility(_ trusted: Bool) {
        permissionRefreshRevision.input &+= 1
        if localAccessibility != trusted { localAccessibility = trusted }
    }

    private func recordScreenRecording(_ allowed: Bool) {
        permissionRefreshRevision.screen &+= 1
        if localScreenRecording != allowed { localScreenRecording = allowed }
    }

    private func applyPermissions(accessibility: Bool, inputMonitoring: Bool, screenRecording: Bool?, retryCapsLock: Bool) {
        permissionGuide?.refreshStatus()
        if localAccessibility != accessibility || localInputMonitoring != inputMonitoring {
            DiagnosticLog.shared.record(.permissionChanged, role: diagnosticRole,
                values: [.accessibilityGranted: accessibility ? 1 : 0, .inputMonitoringGranted: inputMonitoring ? 1 : 0])
        }
        recordAccessibility(accessibility)
        if localInputMonitoring != inputMonitoring { localInputMonitoring = inputMonitoring }
        if let allowed = screenRecording {
            if localScreenRecording != allowed {
                DiagnosticLog.shared.record(.permissionChanged, role: .host, values: [.screenRecordingGranted: allowed ? 1 : 0])
            }
            recordScreenRecording(allowed)
        }

        if mode == .host {
            let sessions = inboundSessions.filter(\.connected)
            let controlled = sessions.contains(where: { $0.hostSession.canControl })
            for owner in sessions {
                owner.recordAccessibility(accessibility)
                if owner.hostSession.screenWall {
                    if !ScreenLockState.isUnlockedOnConsole {
                        owner.closeHostSession(owner.hostSession, reason: "本机已锁定", notify: true)
                    }
                } else {
                    owner.refreshHostControl(accessibilityGranted: accessibility)
                }
            }
            if controlled != sessions.contains(where: { $0.hostSession.canControl }) { publishInboundSessions() }
        }

        refreshSystemShortcutCapture(retry: retryCapsLock)
        guard mode == .viewer, capsLockEnabled else {
            canvas.capsLockMonitor.stop()
            canvas.usesCapsLockActions = false
            if capsLockRunning { capsLockRunning = false }
            capsLockStartAttempted = false
            return
        }
        guard accessibility, inputMonitoring else {
            canvas.capsLockMonitor.stop()
            canvas.usesCapsLockActions = false
            if capsLockRunning { capsLockRunning = false }
            capsLockStartAttempted = false
            let waiting = "Caps Lock 等待本机辅助功能和输入监控生效；已勾选时请完全退出后重开，无需反复添加"
            if inputStatus != waiting { inputStatus = waiting }
            return
        }
        if !canvas.capsLockMonitor.isRunning, retryCapsLock || !capsLockStartAttempted {
            capsLockStartAttempted = true
            do {
                try canvas.capsLockMonitor.start()
                inputStatus = "Caps Lock：短按切输入法，长按后松开切大写"
            } catch {
                canvas.capsLockMonitor.stop()
                inputStatus = "系统权限已允许，输入监听尚未就绪：\(error.localizedDescription)。请重新检测或完全退出后重开"
            }
        }
        if capsLockRunning != canvas.capsLockMonitor.isRunning { capsLockRunning = canvas.capsLockMonitor.isRunning }
        refreshCapsLockActions()
        let outdated = "远端版本较旧，请更新家里 Mac 后使用 Caps Lock 切换输入法"
        if connected, !supportsInputActions, inputStatus != outdated { inputStatus = outdated }
    }

    private func hostControlSharingStatus(effectiveControl: Bool, accessibilityGranted: Bool) -> String {
        if hostSession.applications.needsSelection { return "等待控制端选择应用" }
        if hostSession.managedIdleLocked { return "组织策略已锁定此空闲会话，等待观看者重新验证" }
        if effectiveControl { return "正在共享 · 允许键盘鼠标控制" }
        if hostSession.organizationPolicy?.denyControl == true { return "正在共享 · 组织策略已禁止远端键鼠控制" }
        if hostSession.presentationID != nil { return "正在演示 · 仅观看" }
        if !hostRoot.hostAllowsRemoteControl { return "正在共享 · 仅允许观看（已在本机禁止远端键鼠控制）" }
        return accessibilityGranted ? "正在共享 · 仅观看" : "正在共享 · 仅观看（辅助功能未生效）"
    }

    private func refreshHostControl(accessibilityGranted: Bool, refreshSharingStatus: Bool = false) {
        let host = hostSession
        guard host.updateControl(accessibilityGranted: accessibilityGranted, locallyAllowed: mayInjectInboundInput) else {
            if refreshSharingStatus {
                status = hostControlSharingStatus(effectiveControl: host.canControl, accessibilityGranted: accessibilityGranted)
            }
            return
        }
        let effective = host.canControl
        syncHostInputGate(host)
        if !effective { host.suspendInput() }
        canControl = effective
        refreshHostToolPermissions()
        status = hostControlSharingStatus(effectiveControl: effective, accessibilityGranted: accessibilityGranted)
        if host.controlStatusSubscribed, let peer = host.peer {
            do { peer.send(try Wire.json(.controlStatus, ControlStatus(canControl: effective))) }
            catch { peer.close(error.localizedDescription) }
        } else if effective {
            status = "控制权限已开启 · 旧版控制端需重新连接后操作"
        }
    }

    func setHostAllowsRemoteControl(_ allowed: Bool) {
        guard hostAllowsRemoteControl != allowed else { return }
        hostAllowsRemoteControl = allowed
        UserDefaults.standard.set(allowed, forKey: "hostAllowsRemoteControl")
        guard mode == .host else { return }
        let accessibility = AXIsProcessTrusted()
        recordAccessibility(accessibility)
        if !allowed {
            if inboundControl.requiresExplicitGrant {
                revokeInboundControl()
                handoffTask?.cancel()
                handoffTask = nil
            } else if let previous = inboundSessions.first(where: \.holdsInboundControl) {
                trackInboundInputCleanup(for: previous.hostSession)
                previous.hostSession.suspendInput()
            }
        }
        for owner in inboundSessions where owner.connected {
            owner.refreshHostControl(accessibilityGranted: accessibility, refreshSharingStatus: true)
        }
        refreshInboundClipboard()
        publishInboundSessions()
    }

    func setDisplayOverviewActive(_ active: Bool) {
        if active {
            cancelRemoteTypedText()
            canvas.releaseControl()
        }
        displayOverviewActive = active
        refreshViewerControl()
        publishSessionPause()
    }

    func setViewerViewOnlyLock(_ locked: Bool) {
        viewerViewOnlyLockedForLaunch = false
        applyViewerViewOnlyLock(locked, persist: true)
    }

    func applyInitialViewerViewOnly(_ requested: Bool) {
        if requested && !viewerViewOnlyLock {
            viewerViewOnlyLockedForLaunch = true
            applyViewerViewOnlyLock(true, persist: false)
        } else if !requested && viewerViewOnlyLockedForLaunch {
            viewerViewOnlyLockedForLaunch = false
            applyViewerViewOnlyLock(UserDefaults.standard.bool(forKey: "viewerViewOnlyLock"), persist: false)
        }
    }

    private func applyViewerViewOnlyLock(_ locked: Bool, persist: Bool) {
        guard viewerViewOnlyLock != locked else { return }
        viewerViewOnlyLock = locked
        viewerTerminal.accessChanged()
        viewerSerialBridge.accessChanged()
        if persist { UserDefaults.standard.set(locked, forKey: "viewerViewOnlyLock") }
        guard mode == .viewer else { return }
        if locked {
            cancelRemoteTypedText()
            canvas.releaseControl()
            if relativeMouseEnabled {
                setRelativeMouseEnabled(false)
            }
        }
        refreshViewerControl()
        if connected {
            status = locked
                ? "已连接 · 已开启本机仅观看防误触锁定"
                : (canControl ? "已连接 · 点击画面开始操作" : "已连接 · 仅观看（被控端未允许控制或辅助功能未生效）")
        }
    }

    func prepareHostCode() {
        guard hostCode.isEmpty else { return }
        do {
            if let key = try KeyStore.load() {
                hostCode = key.code
                portMappings.selectHostPairingKey(key)
                hostCodeNeedsSetup = false
            } else { hostCodeNeedsSetup = true }
        } catch {
            hostCodeNeedsSetup = false
            self.error = error.localizedDescription
        }
    }

    func refreshApprovedConnectionDevices() {
        guard mode == .host else { return }
        do {
            approvedConnectionDevices = try approvedConnectionStore.devices()
            approvedConnectionStorageError = nil
        } catch {
            approvedConnectionStorageError = error.localizedDescription
        }
    }

    func revokeApprovedConnectionDevice(id: UUID) {
        guard mode == .host else { return }
        do {
            try approvedConnectionStore.revoke(id: id)
            accountHost.credentials.remove(id, reason: "设备信任已撤销")
            refreshApprovedConnectionDevices()
            for owner in inboundSessions where owner.hostSession.authenticatedCredentialID == id {
                owner.closeHostSession(owner.hostSession, reason: "设备信任已撤销")
            }
        } catch {
            approvedConnectionStorageError = error.localizedDescription
        }
    }

    func regenerateKey() {
        guard !active, !working, !mappingHosting, !fileTransferHosting else { return }
        do {
            let key = try PairingKey.generate()
            try KeyStore.save(key)
            hostCode = key.code
            portMappings.selectHostPairingKey(key)
            hostCodeNeedsSetup = false
            status = "新配对码已保存，可以开启共享；旧配对码已失效"
        } catch { self.error = error.localizedDescription }
    }

    func restoreHostCode(_ code: String) -> Bool {
        guard !active, !working, !mappingHosting, !fileTransferHosting else { return false }
        do {
            let key = try PairingKey(code: code)
            try KeyStore.save(key)
            hostCode = key.code
            portMappings.selectHostPairingKey(key)
            hostCodeNeedsSetup = false
            status = "原配对码已保存，可以开启共享"
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    func copyHostCode() {
        prepareHostCode()
        guard !hostCode.isEmpty else { return }
        guard ClipboardPrivacy.copyPairingCode(hostCode) else {
            clipboardStatus = "配对码复制失败，请重试"
            return
        }
        clipboardStatus = "配对码已复制，仅在本机保留 60 秒，请通过可信渠道传递"
    }

    /// Copies this Mac's address, port and pairing code as one piece of text for another Mac to paste.
    /// It gives the same access as the pairing code, so it is kept off clipboard history and cleared the same way.
    func copyConnectionInvitation(address: String) -> String {
        prepareHostCode()
        guard let port = UInt16(hostPort), let key = try? PairingKey(code: hostCode),
              let invitation = try? ConnectionInvitation(address: address, port: port, key: key) else {
            return hostCode.isEmpty ? "还没有配对码，请先生成或输入" : "地址或端口无效，无法生成连接信息"
        }
        guard ClipboardPrivacy.copyPairingCode(invitation.text) else { return "连接信息复制失败，请重试" }
        return "已复制，包含配对码，仅在本机保留 60 秒；在另一台 Mac 的“新建连接”里粘贴"
    }

    func requestAccessibility() {
        if mode == .viewer { canvas.releaseControl() }
        openPermissionSettings(.accessibility)
    }

    func openScreenPermission() {
        if mode == .viewer { canvas.releaseControl() }
        openPermissionSettings(.screenRecording)
    }

    private func openPermissionSettings(_ kind: PermissionGuide.Kind) {
        if permissionGuide == nil {
            permissionGuide = PermissionGuide { [weak self] in
                self?.refreshPermissions(checkScreenCapture: true, retryCapsLock: true)
            }
        }
        permissionGuide?.present(for: kind)
        if let url = kind.settingsURL {
            NSWorkspace.shared.open(url)
        }
    }

    private func validPort(_ text: String? = nil) throws -> NWEndpoint.Port {
        guard let number = UInt16(text ?? port), number > 0, let value = NWEndpoint.Port(rawValue: number) else {
            throw DeskError.invalid("端口需为 1 到 65535 的整数")
        }
        return value
    }

    private func displaySnapshot(_ id: CGDirectDisplayID) -> DisplaySnapshot {
        ScreenStreamer.displaySnapshot(id)
    }

    private var effectiveHostPreferredDisplayID: CGDirectDisplayID {
        hostSession.preferredDisplayIDOverride ?? preferredDisplayID
    }

    private func hostRemoteDisplays(selectedID: UInt32, fallbackSnapshot: DisplaySnapshot? = nil) -> [RemoteDisplayInfo] {
        if hostSession.applications.applicationOnly {
            guard let active = hostSession.applications.active, let state = activeVideoState else { return [] }
            return [RemoteDisplayInfo(id: selectedID, name: active.target.name,
                                      width: state.width, height: state.height, isMain: true)]
        }
        let mainID = CGMainDisplayID()
        let pinned = hostRoot.presentationRoom?.displayID
        var seen = Set<UInt32>()
        var result: [RemoteDisplayInfo] = []
        for (index, screen) in screens.enumerated() {
            guard screen.id != 0, pinned == nil || screen.id == pinned, seen.insert(screen.id).inserted else { continue }
            let snapshot = screen.id == fallbackSnapshot?.id ? fallbackSnapshot! : displaySnapshot(screen.id)
            let width = min(16_384, max(2, snapshot.pixelWidth))
            let height = min(16_384, max(2, snapshot.pixelHeight))
            let trimmed = screen.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = trimmed.isEmpty ? "显示器 \(index + 1)" : trimmed
            result.append(RemoteDisplayInfo(id: screen.id, name: name, width: width, height: height,
                                            isMain: screen.id == mainID, bounds: RemoteDisplayBounds(rect: snapshot.bounds)))
        }
        if selectedID != 0, !seen.contains(selectedID) {
            let snapshot = fallbackSnapshot ?? displaySnapshot(selectedID)
            let width = min(16_384, max(2, snapshot.pixelWidth))
            let height = min(16_384, max(2, snapshot.pixelHeight))
            result.insert(RemoteDisplayInfo(id: selectedID, name: "当前显示器", width: width, height: height,
                                            isMain: selectedID == mainID, bounds: RemoteDisplayBounds(rect: snapshot.bounds)), at: 0)
        }
        if result.count > DisplayControl.maximumDisplays {
            var trimmed = Array(result.prefix(DisplayControl.maximumDisplays))
            if selectedID != 0, !trimmed.contains(where: { $0.id == selectedID }),
               let selected = result.first(where: { $0.id == selectedID }) {
                trimmed[trimmed.count - 1] = selected
            }
            result = trimmed
        }
        return result
    }

    func chooseDisplay(_ id: CGDirectDisplayID) {
        guard hostRoot.presentationRoom == nil else { return }
        preferredDisplayID = id
        UserDefaults.standard.set(Int(id), forKey: "sharedDisplay")
        guard !hostSession.keepsDisplay, !hostSession.applications.scoped else { return }
        hostSession.preferredDisplayIDOverride = nil
        displayID = id
        displayFallbackNotice = nil
        if mode == .host, hostingRequested, active, let peer, hostSession.streamer != nil,
           hostSession.capturedDisplay?.id != id {
            if hostSession.displayUpdatesSubscribed {
                scheduleHostDisplayHotUpdate(targetDisplayID: id, requestID: nil, peer: peer)
            } else {
                DiagnosticLog.shared.record(.displayChanged, role: .host, state: .requested)
                recoverHostDisplayFailure("已切换共享显示器，正在重新准备共享")
            }
        }
    }

    private func updateDisplayFallbackNotice() {
        if hostSession.preferredDisplayIDOverride != nil {
            displayFallbackNotice = nil
            return
        }
        guard displayID != preferredDisplayID else { displayFallbackNotice = nil; return }
        let name = screens.first(where: { $0.id == displayID }).map { "「\($0.name)」" } ?? "备用显示器"
        displayFallbackNotice = "首选显示器当前不可用，正在使用\(name)；恢复后下次开启共享时自动使用首选显示器"
    }

    private func refreshDisplays() {
        let current = NSScreen.screens.compactMap { screen -> (id: CGDirectDisplayID, name: String)? in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            return (number.uint32Value, screen.localizedName)
        }
        screens = current
        if let room = hostRoot.presentationRoom, !current.contains(where: { $0.id == room.displayID }) {
            let root = hostRoot
            let roomID = room.id
            Task { [weak root] in
                guard let root, root.presentationRoom?.id == roomID else { return }
                root.stop(reason: "演示显示器已断开")
            }
            return
        }
        let available = current.map { displaySnapshot($0.id) }
        if mode == .host, hostingRequested, active, let capturedDisplay = hostSession.capturedDisplay,
           let peer, hostSession.streamer != nil {
            if hostSession.applications.scoped {
                if DisplaySelection.requiresRestart(captured: capturedDisplay, available: available) {
                    closeHostSession(hostSession, reason: "显示器已变化，已结束远程应用", notify: true)
                }
                return
            }
            if !DisplaySelection.requiresRestart(captured: capturedDisplay, available: available) {
                displayID = capturedDisplay.id
                updateDisplayFallbackNotice()
                if hostSession.displayUpdatesSubscribed {
                    let displays = hostRemoteDisplays(selectedID: capturedDisplay.id, fallbackSnapshot: capturedDisplay)
                    if !displays.isEmpty, displays != hostSession.lastSentDisplays {
                        hostSession.lastSentDisplays = displays
                        if let message = try? DisplayControl.state(displays: displays, selectedDisplayID: capturedDisplay.id,
                                                                   videoState: nil).message() {
                            peer.send(message)
                        }
                    }
                }
                return
            }
            if hostSession.keepsDisplay, !available.contains(where: { $0.id == capturedDisplay.id && $0.pixelWidth > 0 && $0.pixelHeight > 0 }) {
                peer.close("当前分窗的显示器已断开", retryable: false)
                return
            }
            guard let nextSelection = DisplaySelection.select(preferred: effectiveHostPreferredDisplayID,
                                                              main: CGMainDisplayID(), available: available) else {
                DiagnosticLog.shared.record(.displayChanged, role: .host, state: .requested)
                recoverHostDisplayFailure("当前没有可共享的显示器，等待显示器恢复")
                return
            }
            displayID = nextSelection.id
            if hostSession.preferredDisplayIDOverride != nil,
               nextSelection.id != hostSession.preferredDisplayIDOverride {
                hostSession.preferredDisplayIDOverride = nil
            }
            updateDisplayFallbackNotice()
            let currentSettings = activeVideoState?.settings ?? settings.legacyCompatible
            let (newOutWidth, newOutHeight) = currentSettings.dimensions(width: nextSelection.pixelWidth,
                                                                         height: nextSelection.pixelHeight,
                                                                         viewport: hostSession.videoViewport)
            let sameOutputDimensions = activeVideoState.map {
                $0.width == newOutWidth && $0.height == newOutHeight
            } ?? false
            if hostSession.displayUpdatesSubscribed || sameOutputDimensions {
                scheduleHostDisplayHotUpdate(targetDisplayID: nextSelection.id, requestID: nil, peer: peer)
            } else {
                DiagnosticLog.shared.record(.displayChanged, role: .host, state: .requested)
                recoverHostDisplayFailure("共享显示器已变化，正在重新准备共享")
            }
            return
        }
        if mode == .host, hostingRequested, active, let capturedDisplay = hostSession.capturedDisplay,
           !DisplaySelection.requiresRestart(captured: capturedDisplay, available: available) {
            displayID = capturedDisplay.id
        } else if let selection = DisplaySelection.select(preferred: effectiveHostPreferredDisplayID,
                                                          main: CGMainDisplayID(), available: available) {
            displayID = selection.id
        }
        updateDisplayFallbackNotice()
        if mode == .host, hostingRequested, active, let capturedDisplay = hostSession.capturedDisplay,
           DisplaySelection.requiresRestart(captured: capturedDisplay, available: available) {
            DiagnosticLog.shared.record(.displayChanged, role: .host, state: .requested)
            recoverHostDisplayFailure("共享显示器已变化，正在重新准备共享")
        }
    }

    private func selectShareableDisplay(_ displays: [SCDisplay],
                                        preferredOverride: CGDirectDisplayID? = nil) throws -> (display: SCDisplay, snapshot: DisplaySnapshot) {
        if let room = hostRoot.presentationRoom {
            guard let display = displays.first(where: { $0.displayID == room.displayID }),
                  CGDisplayIsActive(room.displayID) != 0 else {
                throw DeskError.invalid("演示显示器不可用")
            }
            let snapshot = displaySnapshot(room.displayID)
            displayID = snapshot.id
            return (display, snapshot)
        }
        let preferred = preferredOverride ?? effectiveHostPreferredDisplayID
        guard let selection = DisplaySelection.select(preferred: preferred, main: CGMainDisplayID(),
            available: displays.filter { CGDisplayIsActive($0.displayID) != 0 }.map { displaySnapshot($0.displayID) }),
              let display = displays.first(where: { $0.displayID == selection.id }) else {
            throw DeskError.invalid("当前没有可共享的显示器，等待显示器恢复")
        }
        if displayID != selection.id { displayID = selection.id }
        updateDisplayFallbackNotice()
        return (display, selection)
    }

    func relayCertificate(for endpoint: RelayEndpoint) throws -> RelayNodeCertificate? {
        try RelayCertificateStore(defaults: .standard).load(for: endpoint)
    }

    func relayCredentials(for endpoint: RelayEndpoint, requiring accountRelayID: String? = nil) throws -> RelayConfiguredCredentials? {
        let synced = syncedRelayNodes.first { (try? $0.endpoint()) == endpoint }
        if let accountRelayID {
            guard let synced, let relayAccountScope,
                  relayAccountScope.reference(to: synced.id) == accountRelayID else {
                throw DeskError.invalid("来自账号的中继节点已不可用")
            }
            return try synced.credentials(scopedTo: relayAccountScope)
        }
        if !manualRelayNodes.contains(endpoint.address), let synced, let relayAccountScope {
            return try synced.credentials(scopedTo: relayAccountScope)
        }
        guard let access = try KeyStore.load(account: endpoint.credentialAccount) else { return nil }
        return RelayConfiguredCredentials(accessKey: access.data, certificate: try relayCertificate(for: endpoint))
    }

    private func applyAccountRelayConfiguration(_ snapshot: AccountStateSnapshot?) {
        let oldNodes = accountRelayNodes
        let scope = RelayAccountScope(snapshot)
        let configs = scope == nil ? [] : snapshot?.relayConfigs ?? []
        var seen = Set<RelayEndpoint>()
        let next = configs.filter { config in
            guard let endpoint = try? config.endpoint(), (try? config.credentials()) != nil else { return false }
            return seen.insert(endpoint).inserted
        }
        let scopeChanged = scope != relayAccountScope
        guard scopeChanged || next != syncedRelayNodes else { return }
        relayAccountScope = scope
        syncedRelayNodes = next
        let updatedNodes = accountRelayNodes
        services.updateAccountRelayRoutes(scope: next.isEmpty ? nil : scope, configs: next)
        let changedNodes = scopeChanged ? oldNodes + updatedNodes : oldNodes.filter { !updatedNodes.contains($0) } +
            updatedNodes.filter { !oldNodes.contains($0) }
        let changed = Set(changedNodes.compactMap { try? $0.endpoint() })
        guard !changed.isEmpty else { return }
        if !relayNodeChoice.isEmpty, !relayNodes.contains(relayNodeChoice) { relayNodeChoice = "" }
        resetRelayMeasurements()
        if mode == .host, hostListenerReady, let port = listener?.port?.rawValue {
            for registration in relayHostRegistrations where changed.contains(registration.endpoint) {
                registration.stop()
                relayRegistrationStates.removeValue(forKey: registration.endpoint)
            }
            relayHostRegistrations.removeAll { changed.contains($0.endpoint) }
            startRelayRegistration(localPort: port)
        }
    }

    /// The relay settings serve all roles and sessions, so they change only while none is sharing or connected.
    var relaySettingsLocked: Bool {
        services.anyModelBlocksRelaySettings
    }

    static func loadRelayNodes() -> [String] {
        let defaults = UserDefaults.standard
        let stored = defaults.stringArray(forKey: "relayNodes") ?? [defaults.string(forKey: "relayAddress") ?? ""]
        var seen = Set<String>()
        return stored.compactMap { try? RelayEndpoint(address: $0).address }.filter { seen.insert($0).inserted }
    }

    static func loadRelayNodeNames() -> [String: String] {
        normalizedRelayNodeNames(UserDefaults.standard.dictionary(forKey: "relayNodeNames") as? [String: String] ?? [:],
                                 addresses: Set(loadRelayNodes()))
    }

    private static func normalizedRelayNodeNames(_ names: [String: String], addresses: Set<String>) -> [String: String] {
        var normalized: [String: String] = [:]
        for rawAddress in names.keys.sorted() {
            guard let endpoint = try? RelayEndpoint(address: rawAddress), addresses.contains(endpoint.address),
                  let name = RelayNodeNaming.sanitize(names[rawAddress]) else { continue }
            if normalized[endpoint.address] == nil || rawAddress == endpoint.address { normalized[endpoint.address] = name }
        }
        return normalized
    }

    func relayNodeDisplayName(_ addressOrEndpoint: String) -> String {
        guard let endpoint = try? RelayEndpoint(address: addressOrEndpoint) else { return addressOrEndpoint }
        return RelayNodeNaming.shortTitle(for: endpoint, names: relayNodeNames)
    }

    /// Validates one node and stores its access code and trusted certificate, keyed by its address.
    /// Returns the normalized address; the node list itself is saved with `saveRelayConfiguration`.
    func saveRelayNode(address: String, accessCode: String, certificate: RelayNodeCertificate?) throws -> String {
        try saveRelayNodeCredentials(address: address, accessCode: accessCode, certificate: certificate)
    }

    func saveRelayNode(address: String, name: String?, accessCode: String, certificate: RelayNodeCertificate?) throws -> String {
        let normalized = try saveRelayNodeCredentials(address: address, accessCode: accessCode, certificate: certificate)
        if manualRelayNodes.contains(normalized) {
            var names = manualRelayNodeNames
            names[normalized] = RelayNodeNaming.sanitize(name)
            UserDefaults.standard.set(names, forKey: "relayNodeNames")
            for model in services.allModels { model.manualRelayNodeNames = names }
        }
        return normalized
    }

    private func saveRelayNodeCredentials(address: String, accessCode: String, certificate: RelayNodeCertificate?) throws -> String {
        guard !relaySettingsLocked else { throw DeskError.invalid("请先停止共享并断开连接，再修改中继设置") }
        let endpoint = try RelayEndpoint(address: address)
        let supplied = accessCode.trimmingCharacters(in: .whitespacesAndNewlines)
        if supplied.isEmpty {
            guard try KeyStore.load(account: endpoint.credentialAccount) != nil else {
                throw DeskError.invalid("请填写节点部署者提供的中继接入码，它不是 Mac 配对码")
            }
        } else { try KeyStore.save(try PairingKey(code: supplied), account: endpoint.credentialAccount) }
        if let certificate { try certificate.validate(for: endpoint) }
        try RelayCertificateStore(defaults: .standard).save(certificate, for: endpoint)
        services.invalidateRelayRoutes()
        return endpoint.address
    }

    func saveRelayConfiguration(enabled: Bool, nodes: [String], deviceID: String) throws {
        try saveRelayConfiguration(enabled: enabled, nodes: nodes, nodeNames: relayNodeNames, deviceID: deviceID)
    }

    func saveRelayConfiguration(enabled: Bool, nodes: [String], nodeNames: [String: String], deviceID: String) throws {
        guard !relaySettingsLocked else { throw DeskError.invalid("请先停止共享并断开连接，再修改中继设置") }
        let localID = deviceID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard localID.isEmpty || UUID(uuidString: localID) != nil else { throw DeskError.invalid("本机中继设备标识无效，请恢复配置或更换设备标识") }
        var seen = Set<String>()
        let endpoints = try nodes.map { try RelayEndpoint(address: $0) }.filter { seen.insert($0.address).inserted }
        if enabled {
            guard !endpoints.isEmpty || !accountRelayNodes.isEmpty else { throw DeskError.invalid("请至少添加一个自托管中继节点") }
            for endpoint in endpoints where try KeyStore.load(account: endpoint.credentialAccount) == nil {
                throw DeskError.invalid("节点 \(endpoint.address) 尚未保存接入码")
            }
            guard UUID(uuidString: localID) != nil else { throw DeskError.invalid("请先生成本机设备标识") }
        }
        let defaults = UserDefaults.standard
        defaults.set(Self.normalizedRelayNodeNames(nodeNames, addresses: Set(endpoints.map(\.address))), forKey: "relayNodeNames")
        defaults.set(endpoints.map(\.address), forKey: "relayNodes")
        defaults.set(endpoints.first?.address ?? "", forKey: "relayAddress")
        defaults.set(localID, forKey: "relayDeviceID")
        defaults.set(enabled, forKey: "relayEnabled")
        if !enabled { defaults.set(RelayConnectionStrategy.direct.rawValue, forKey: "relayStrategy") }
        if !endpoints.contains(where: { $0.address == relayNodeChoice }) { defaults.set("", forKey: "relayNodeChoice") }
        services.invalidateRelayRoutes()
        reloadRelayConfiguration()
        for other in services.otherModels(excluding: self) {
            other.reloadRelayConfiguration()
        }
    }

    /// Re-reads the relay settings, which either role may have saved.
    func reloadRelayConfiguration() {
        let defaults = UserDefaults.standard
        relayEnabled = defaults.bool(forKey: "relayEnabled")
        manualRelayNodes = Self.loadRelayNodes()
        manualRelayNodeNames = Self.loadRelayNodeNames()
        resetRelayMeasurements()
        relayDeviceID = defaults.string(forKey: "relayDeviceID") ?? ""
        relayStrategy = RelayConnectionStrategy(rawValue: defaults.string(forKey: "relayStrategy") ?? "") ?? .direct
        relayNodeChoice = defaults.string(forKey: "relayNodeChoice") ?? ""
        relayHostStatus = relayEnabled ? "下次开启共享时连接中继" : "中继已关闭"
    }

    private func resetRelayMeasurements() {
        relayConfigurationRevision = UUID()
        relayProbeRequests.removeAll()
        relayProbing = false
        relayMeasuredAt = nil
        targetRelayOnlineByNode.removeAll()
        targetRelayInspectionErrors.removeAll()
        targetRelayMeasuredAt.removeAll()
        let addresses = Set(relayNodes)
        relayNodeMeasurements = relayNodeMeasurements.filter { addresses.contains($0.key) }
        relayNodeInfos = relayNodeInfos.filter { addresses.contains($0.key) }
    }

    func measureRelayNodesIfStale() {
        guard relayEnabled, !relayNodes.isEmpty else { return }
        if let relayMeasuredAt, SessionClock.now - relayMeasuredAt < 60,
           relayNodes.allSatisfy({ relayNodeInfos[$0] != nil }) { return }
        measureRelayNodes()
    }

    func probeRelayNodes(for record: ConnectionRecord) {
        guard relayEnabled, let identity = resolvedRelayIdentity(for: record) else { return }
        if hasFreshRelayPresence(for: identity.deviceID) { return }
        measureRelayNodes(targetDeviceID: identity.deviceID)
    }

    func resolvedRelayIdentity(for record: ConnectionRecord) -> (deviceID: UUID, hostDigests: Set<String>, credentialRecordID: UUID)? {
        let related = portMappingMachineGroups().first { $0.contains(recordID: record.id) }?.routes ?? []
        let relatedIDs = Set(related.compactMap(\.effectiveRelayDeviceID))
        guard let deviceID = record.effectiveRelayDeviceID ?? (relatedIDs.count == 1 ? relatedIDs.first : nil),
              let credential = try? savedPairingCredential(for: record, related: related) else { return nil }
        let hostDigests = record.hostRelayNodeDigests
            ?? related.first { $0.effectiveRelayDeviceID == deviceID && $0.hostRelayNodeDigests != nil }?.hostRelayNodeDigests
        return (deviceID, Set(hostDigests ?? []), credential.recordID)
    }

    private func savedPairingCredential(for record: ConnectionRecord, related: [ConnectionRecord]) throws
        -> (recordID: UUID, key: PairingKey)? {
        if let key = try KeyStore.load(account: "remote." + record.id.uuidString) { return (record.id, key) }
        guard let host = record.deviceID else { return nil }
        var credential: (recordID: UUID, key: PairingKey)?
        for route in related where route.id != record.id && route.deviceID == host {
            guard let key = try KeyStore.load(account: "remote." + route.id.uuidString) else { continue }
            if let credential, credential.key.data != key.data { return nil }
            if credential == nil { credential = (route.id, key) }
        }
        return credential
    }

    private func hasFreshRelayPresence(for deviceID: UUID) -> Bool {
        guard let measured = targetRelayMeasuredAt[deviceID] else { return false }
        return SessionClock.now - measured < 60
    }

    private func relayPeerMatch(at endpoint: RelayEndpoint, deviceID: UUID, hostDigests: Set<String>) -> RelayPeerNodeMatch {
        let node = endpoint.address
        let fresh = hasFreshRelayPresence(for: deviceID)
        let online = targetRelayOnlineByNode[deviceID] ?? [:]
        return RelayPeerNodeMatch.evaluate(
            deviceOnline: fresh ? online[node].flatMap { $0 } : nil,
            isConfigured: hostDigests.contains(RelayNodeNaming.endpointDigest(endpoint)),
            versionStatus: relayNodeInfos[node]?.versionStatus ?? .unknown,
            failure: fresh ? targetRelayInspectionErrors[deviceID]?[node] : nil
        )
    }

    func switchableRelayOptions(for record: ConnectionRecord) -> [RelaySwitchableNodeOption] {
        guard relayEnabled, let identity = resolvedRelayIdentity(for: record) else { return [] }
        return relayNodes.compactMap { address in
            guard let endpoint = try? RelayEndpoint(address: address) else { return nil }
            let info = relayNodeInfos[endpoint.address]
            return RelaySwitchableNodeOption(
                endpoint: endpoint, customName: relayNodeNames[endpoint.address],
                latencyLabel: relayNodeMeasurements[endpoint.address]?.milliseconds.map { String(format: "%.0f ms", $0) },
                versionStatus: info?.versionStatus ?? .unknown, capabilities: info?.capabilities ?? [],
                peerMatch: relayPeerMatch(at: endpoint, deviceID: identity.deviceID, hostDigests: identity.hostDigests)
            )
        }
    }

    /// Measures TCP latency in parallel with authenticated version and presence queries.
    func measureRelayNodes(targetDeviceID: UUID? = nil) {
        guard !relayProbeRequests.contains(targetDeviceID) else { return }
        let endpoints = relayNodes.compactMap { try? RelayEndpoint(address: $0) }
        guard !endpoints.isEmpty else { return }
        let inputs: [(RelayEndpoint, Result<RelayConfiguredCredentials, Error>)] = endpoints.map { endpoint in
            (endpoint, Result {
                guard let credentials = try relayCredentials(for: endpoint) else {
                    throw DeskError.invalid("本机缺少此节点的中继接入码")
                }
                return credentials
            })
        }
        relayProbeRequests.insert(targetDeviceID)
        relayProbing = true
        let revision = relayConfigurationRevision
        let appVersion = Self.relayClientVersion
        Task { [weak self] in
            async let latencies = RelayNodeProbe.measure(endpoints, attempts: targetDeviceID == nil ? 3 : 1, timeout: 2)
            let inspections = await withTaskGroup(of: (RelayEndpoint, Result<RelayInspection, Error>).self) { group in
                for (endpoint, credentials) in inputs {
                    group.addTask {
                        switch credentials {
                        case .failure(let error): return (endpoint, .failure(error))
                        case .success(let credentials):
                            return (endpoint, await RelayNodeInspector.inspect(endpoint: endpoint,
                                credential: .accessKey(credentials.accessKey), trustedCertificate: credentials.certificate,
                                leafPin: credentials.leafPin, targetDeviceID: targetDeviceID, currentAppVersion: appVersion))
                        }
                    }
                }
                var output: [(RelayEndpoint, Result<RelayInspection, Error>)] = []
                for await result in group { output.append(result) }
                return output
            }
            let results = await latencies
            guard let self, self.relayConfigurationRevision == revision else { return }
            self.relayProbeRequests.remove(targetDeviceID)
            self.relayProbing = !self.relayProbeRequests.isEmpty
            self.record(results)
            var online: [String: Bool?] = [:]
            var errors: [String: String] = [:]
            for (endpoint, result) in inspections {
                switch result {
                case .success(let info):
                    self.publishRelayNodeInfo(endpoint, version: info.serverVersion, capabilities: info.capabilities)
                    online[endpoint.address] = .some(info.deviceOnline)
                case .failure(let error): errors[endpoint.address] = error.localizedDescription
                }
            }
            if let targetDeviceID {
                self.recordRelayPresence(for: targetDeviceID, online: online, errors: errors)
            }
        }
    }

    private typealias RelayInspection = (versionStatus: RelayNodeVersionStatus, serverVersion: String?,
                                         capabilities: Set<String>, deviceOnline: Bool?)
    private static var relayClientVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }

    private func publishRelayNodeInfo(_ endpoint: RelayEndpoint, version: String?, capabilities: Set<String>) {
        let status = RelayNodeVersionStatus.evaluate(serverVersion: version, currentAppVersion: Self.relayClientVersion)
        for model in services.allModels where model.relayNodes.contains(endpoint.address) {
            model.relayNodeInfos[endpoint.address] = (status, version, capabilities)
        }
    }

    private func recordRelayPresence(for device: UUID, online: [String: Bool?], errors: [String: String]) {
        if targetRelayMeasuredAt[device] == nil, targetRelayMeasuredAt.count >= 32,
           let oldest = targetRelayMeasuredAt.min(by: { $0.value < $1.value })?.key {
            targetRelayMeasuredAt[oldest] = nil
            targetRelayOnlineByNode[oldest] = nil
            targetRelayInspectionErrors[oldest] = nil
        }
        targetRelayMeasuredAt[device] = SessionClock.now
        targetRelayInspectionErrors[device] = errors
        targetRelayOnlineByNode[device] = online
    }

    private func record(_ results: [RelayEndpoint: RelayNodeProbe.Measurement]) {
        for (endpoint, measurement) in results { relayNodeMeasurements[endpoint.address] = measurement }
        relayMeasuredAt = SessionClock.now
    }

    /// Registers on every configured node, so another Mac can reach this one through whichever node suits it.
    private func startRelayRegistration(localPort: UInt16) {
        guard relayEnabled else { relayHostStatus = "中继已关闭"; return }
        let existing = Set(relayHostRegistrations.map(\.endpoint))
        var added: [RelayHostRegistration] = []
        var failures: [String] = []
        for address in relayNodes {
            do {
                let endpoint = try RelayEndpoint(address: address)
                guard !existing.contains(endpoint) else { continue }
                guard let deviceID = UUID(uuidString: relayDeviceID), let credentials = try relayCredentials(for: endpoint) else {
                    throw DeskError.invalid("请先保存中继地址、接入码和本机设备标识")
                }
                let account = endpoint.credentialAccount + ".owner." + deviceID.uuidString.lowercased()
                let owner: PairingKey
                if let saved = try KeyStore.load(account: account) { owner = saved }
                else { owner = try PairingKey.generate(); try KeyStore.save(owner, account: account) }
                let registration = try RelayHostRegistration(endpoint: endpoint, credential: .accessKey(credentials.accessKey),
                                                            deviceID: deviceID, ownerKey: owner.data, localPort: localPort,
                                                            trustedCertificate: credentials.certificate, leafPin: credentials.leafPin,
                                                            peerAssist: relayPeerAssist)
                relayHostRegistrations.append(registration)
                added.append(registration)
                registration.onPeerProbe = { DiagnosticLog.shared.recordPeerProbe($0, role: .host) }
                registration.onPeerPath = { [weak self, weak registration] state in
                    DispatchQueue.main.async {
                        guard let self, let registration, self.relayHostRegistrations.contains(where: { $0 === registration }) else { return }
                        self.setPeerPath(state, role: .host)
                    }
                }
                registration.onPeerPathDiagnostic = { [weak self, weak registration] diagnostic in
                    DispatchQueue.main.async {
                        guard let self, let registration, self.relayHostRegistrations.contains(where: { $0 === registration }) else { return }
                        self.setPeerPathDiagnostic(diagnostic)
                    }
                }
                registration.onServerInfo = { [weak self, weak registration] version, capabilities in
                    DispatchQueue.main.async {
                        guard let self, let registration,
                              self.relayHostRegistrations.contains(where: { $0 === registration }) else { return }
                        self.publishRelayNodeInfo(endpoint, version: version, capabilities: Set(capabilities))
                    }
                }
                registration.onStatus = { [weak self, weak registration] state in
                    DispatchQueue.main.async {
                        guard let self, let registration, self.hostingRequested || self.mappingHosting || self.fileTransferHosting,
                              self.relayHostRegistrations.contains(where: { $0 === registration }) else { return }
                        switch state {
                        case .connecting: DiagnosticLog.shared.record(.relayRegistration, role: .host, state: .requested)
                        case .online: DiagnosticLog.shared.record(.relayRegistration, role: .host, state: .ready)
                        case .failed(let error): DiagnosticLog.shared.record(.relayRegistration, role: .host, state: .failed, error: error)
                        }
                        self.relayRegistrationStates[endpoint] = state
                        self.publishRelayHostStatus()
                    }
                }
                relayRegistrationStates[endpoint] = .connecting
            } catch { failures.append("\(relayNodeDisplayName(address))：\(error.localizedDescription)") }
        }
        guard !relayHostRegistrations.isEmpty else {
            relayHostStatus = "中继未启动：" + (failures.first ?? "没有可用的中继节点")
            return
        }
        publishRelayHostStatus()
        added.forEach { $0.start() }
    }

    var registeredRelayNodeAddresses: [String] {
        relayHostRegistrations.compactMap { registration in
            guard case .online = relayRegistrationStates[registration.endpoint] else { return nil }
            return registration.endpoint.address
        }
    }

    private func publishRelayHostStatus() {
        let states = relayHostRegistrations.map { ($0.endpoint, relayRegistrationStates[$0.endpoint] ?? .connecting) }
        if states.count == 1, let (endpoint, state) = states.first {
            switch state {
            case .connecting: relayHostStatus = "正在连接中继服务…"
            case .online: relayHostStatus = "已在中继登记 · \(relayNodeDisplayName(endpoint.address))"
            case .failed(let error): relayHostStatus = "中继不可用：\(error.localizedDescription)"
            }
            return
        }
        var online: [String] = [], failed: [String] = [], connecting = 0
        for (endpoint, state) in states {
            switch state {
            case .connecting: connecting += 1
            case .online: online.append(relayNodeDisplayName(endpoint.address))
            case .failed(let error): failed.append("\(relayNodeDisplayName(endpoint.address)) 不可用：\(error.localizedDescription)")
            }
        }
        var parts = ["已在 \(online.count)/\(states.count) 个中继登记" + (online.isEmpty ? "" : " · " + online.joined(separator: "、"))]
        if connecting > 0 { parts.append("\(connecting) 个正在连接") }
        parts += failed
        relayHostStatus = parts.joined(separator: "；")
    }

    private static func loadShareableContent(onScreenWindowsOnly: Bool = true) async throws -> SCShareableContent {
        try await CallbackOperation.run { finish in
            SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: onScreenWindowsOnly) { content, error in
                if let error { finish(.failure(error)) }
                else if let content { finish(.success(content)) }
                else { finish(.failure(DeskError.invalid("系统未返回可共享的屏幕信息"))) }
            }
        }
    }

    private var canShareWithoutManualCode: Bool {
        hostCodeNeedsSetup && services.account.snapshot?.phase == .loggedIn
    }

    private func manualKeyForSharing() throws -> PairingKey? {
        if !hostCode.isEmpty { return try PairingKey(code: hostCode) }
        if canShareWithoutManualCode { return nil }
        throw DeskError.invalid("请先设置本机配对码")
    }

    func restoreAutomaticSharing() {
        prepareHostCode()
        if hostCodeNeedsSetup && hostCode.isEmpty && services.account.hasSavedConfiguration
            && services.account.snapshot == nil {
            deferredAccountAutoStart = true
            status = "正在恢复账号共享设置…"
            return
        }
        startHosting(interactive: false)
    }

    private func accountHostStateChanged(_ snapshot: AccountStateSnapshot?) {
        let changes = accountHost.apply(snapshot)
        if let request = pendingAccountApproval, changes.invalidatesEveryone ||
            (request.session == nil && (snapshot?.settings.accountDirect != true || changes.removedDevices.contains(request.peer))) ||
            (request.session.map { snapshot?.idConnect?.available != true || snapshot?.endedSessions?.contains($0) == true } ?? false) {
            finishAccountApproval(id: request.id, allowed: false)
        }
        for owner in inboundSessions {
            let host = owner.hostSession
            guard let account = host.accountConnection else { continue }
            guard let session = account.session else {
                if changes.invalidatesEveryone || snapshot?.settings.accountDirect != true
                    || changes.removedDevices.contains(account.peer.uuid) {
                    owner.closeHostSession(host, reason: "账号会话已结束")
                }
                continue
            }
            if !changes.invalidatesEveryone, let settings = snapshot?.idConnect {
                host.accountConnection?.lockAfterSession = settings.lockAfterSession
            }
            if changes.invalidatesEveryone || snapshot?.idConnect?.available != true || snapshot?.endedSessions?.contains(session) == true {
                owner.closeHostSession(host, reason: "账号会话已结束")
            }
        }
        reconcilePlatformRelay(snapshot)
        if deferredAccountAutoStart, snapshot != nil {
            Task { @MainActor [weak self] in
                guard let self, self.deferredAccountAutoStart else { return }
                self.startHosting(interactive: false)
            }
        }
    }

    var activeHostListenerPort: UInt16? {
        active && hostingRequested && hostListenerReady ? listener?.port?.rawValue : nil
    }

    private func publishAccountHost() {
        // Only the model that owns the listener speaks for this device; a model created for an
        // additional inbound session has no listener and would report the device as not sharing.
        guard mode == .host, hostParent == nil else { return }
        let port = activeHostListenerPort
        let udp = port.map { hostDatagramListener?.port?.rawValue == $0 } ?? false
        services.account.publishHost(AccountHostPublication(sharing: port != nil, port: port ?? 0,
                                                            udp: udp, lan: hostAccountAddresses,
                                                            publicDirect: port == nil ? nil : accountPublicEndpoint))
        reconcilePlatformRelay(services.account.snapshot)
    }

    private func reconcilePlatformRelay(_ snapshot: AccountStateSnapshot?) {
        guard let owner = AccountInstallationBinding(snapshot: snapshot), snapshot?.server.features.platformRelay == true,
              let port = activeHostListenerPort else {
            stopPlatformRelay()
            return
        }
        // Deletion and reinstallation can arrive in a single account snapshot.
        let epoch = snapshot?.relayEpoch ?? 0
        if platformRelayOwner == owner, platformRelayPort == port, platformRelayEpoch == epoch {
            if snapshot?.server.features.clientRouteSwitch == true, snapshot?.settings.accountDirect == true {
                for node in snapshot?.relayRequests ?? [] where node != platformRelayNode && extraPlatformTasks[node] == nil {
                    prepareExtraPlatformRelay(node, owner: owner, port: port)
                }
            }
            return
        }
        stopPlatformRelay()
        platformRelayOwner = owner
        platformRelayEpoch = epoch
        platformRelayPort = port
        let bridge = services.account.bridge
        platformRelayStartup = Task { [weak self] in
            var installed: AccountRelayRoute?
            while !Task.isCancelled {
                if installed != nil {
                    do { try await Task.sleep(for: .seconds(Int.random(in: 36...42))) }
                    catch { return }
                    guard let self, self.platformRelayOwner == owner, self.platformRelayPort == port else { return }
                    if self.platformRelayOnline { continue }
                }
                do {
                    let ticket = try await AccountIDConnection.hostTicket(through: bridge)
                    guard let self, !Task.isCancelled, self.platformRelayOwner == owner,
                          self.platformRelayPort == port, ticket.route.deviceID == owner.installation else { return }
                    if installed == ticket.route || self.platformRelayOnline { continue }
                    let registration = try AccountIDConnection.hostRegistration(for: ticket, localPort: port,
                        through: bridge, peerAssist: self.relayPeerAssist)
                    // An offline registration has already had its transport resume grace.
                    let retired = self.platformRelay
                    self.platformRelay = registration
                    self.platformRelayNode = ticket.route.node
                    installed = ticket.route
                    retired?.stop()
                    registration.onStatus = { [weak self, weak registration] status in
                        Task { @MainActor in
                            guard let self, let registration, self.platformRelay === registration else { return }
                            let online = if case .online = status { true } else { false }
                            self.platformRelayOnline = online
                            do {
                                try await AccountIDConnection.hostStatus(node: ticket.route.node, online: online,
                                    through: bridge, switchable: true, relayEpoch: epoch)
                            } catch {
                                if self.platformRelay === registration { self.platformRelayOnline = false }
                            }
                        }
                    }
                    registration.onPeerProbe = { DiagnosticLog.shared.recordPeerProbe($0, role: .host) }
                    registration.onPeerPath = { [weak self, weak registration] path in
                        Task { @MainActor in
                            guard let self, let registration, self.platformRelay === registration else { return }
                            self.setPeerPath(path, role: .host)
                        }
                    }
                    registration.start()
                } catch {
                    try? await Task.sleep(for: .seconds(4))
                }
            }
        }
    }

    private func prepareExtraPlatformRelay(_ node: String, owner: AccountInstallationBinding, port: UInt16) {
        guard extraPlatformTasks.count < 8 else { return }
        let bridge = services.account.bridge
        let epoch = platformRelayEpoch
        extraPlatformTasks[node] = Task { [weak self] in
            do {
                let ticket = try await AccountIDConnection.extraHostTicket(node: node, through: bridge)
                try Task.checkCancellation()
                guard let self, self.platformRelayOwner == owner, self.platformRelayPort == port,
                      self.services.account.snapshot?.server.features.clientRouteSwitch == true,
                      ticket.route.deviceID == owner.installation else { throw CancellationError() }
                let registration = try AccountIDConnection.hostRegistration(for: ticket, localPort: port,
                    through: bridge, peerAssist: self.relayPeerAssist, additional: true)
                self.extraPlatformRelays[node] = registration
                registration.onPeerProbe = { DiagnosticLog.shared.recordPeerProbe($0, role: .host) }
                registration.onStatus = { [weak self, weak registration] status in
                    Task { @MainActor in
                        guard let self, let registration, self.extraPlatformRelays[node] === registration else { return }
                        if case .failed = status, await registration.stopIfIdle() {
                            self.removeExtraRelay(node, registration)
                            return
                        }
                        guard case .online = status else { return }
                        do {
                            try await AccountIDConnection.hostStatus(node: node, online: true, through: bridge, additional: true, relayEpoch: epoch)
                        } catch {
                            if await registration.stopIfIdle() { self.removeExtraRelay(node, registration) }
                        }
                    }
                }
                registration.start()
                // Keep the registration during handshakes and active transfers. A failed
                // or abandoned switch must not leave an idle host on every tried node.
                while !Task.isCancelled {
                    try await Task.sleep(for: .seconds(60))
                    if await registration.stopIfIdle(grace: 20) {
                        self.removeExtraRelay(node, registration)
                        return
                    }
                }
            } catch {
                guard !Task.isCancelled, let self, self.platformRelayOwner == owner, self.platformRelayPort == port else { return }
                try? await AccountIDConnection.hostStatus(node: node, online: false, through: bridge, additional: true, relayEpoch: epoch)
                if !Task.isCancelled { self.extraPlatformTasks[node] = nil }
            }
        }
    }

    private func removeExtraRelay(_ node: String, _ registration: RelayHostRegistration) {
        guard extraPlatformRelays[node] === registration else { return }
        extraPlatformTasks.removeValue(forKey: node)?.cancel()
        extraPlatformRelays[node] = nil
        let epoch = platformRelayEpoch
        let bridge = services.account.bridge
        Task { try? await AccountIDConnection.hostStatus(node: node, online: false, through: bridge, additional: true, relayEpoch: epoch) }
    }

    private func stopPlatformRelay() {
        let epoch = platformRelayEpoch
        for task in extraPlatformTasks.values { task.cancel() }
        extraPlatformTasks.removeAll()
        for (node, registration) in extraPlatformRelays {
            registration.stop()
            if platformRelayOwner == AccountInstallationBinding(snapshot: services.account.snapshot) {
                let bridge = services.account.bridge
                Task { try? await AccountIDConnection.hostStatus(node: node, online: false, through: bridge, additional: true, relayEpoch: epoch) }
            }
        }
        extraPlatformRelays.removeAll()
        platformRelayStartup?.cancel()
        platformRelayStartup = nil
        platformRelay?.stop()
        platformRelay = nil
        platformRelayOnline = false
        if let node = platformRelayNode, platformRelayOwner == AccountInstallationBinding(snapshot: services.account.snapshot) {
            let bridge = services.account.bridge
            Task { try? await AccountIDConnection.hostStatus(node: node, online: false, through: bridge, relayEpoch: epoch) }
        }
        platformRelayNode = nil
        platformRelayOwner = nil
        platformRelayPort = nil
    }

    private func monitorHostAddresses() {
        hostAccountAddresses = Array(ConnectionInvitation.localAddresses().prefix(4))
        let monitor = NWPathMonitor()
        hostNetworkMonitor = monitor
        monitor.pathUpdateHandler = { [weak self, weak monitor] _ in
            DispatchQueue.main.async { [weak self, weak monitor] in
                guard let self, let monitor, self.hostNetworkMonitor === monitor else { return }
                self.hostAccountAddresses = Array(ConnectionInvitation.localAddresses().prefix(4))
                self.publishAccountHost()
            }
        }
        monitor.start(queue: DispatchQueue(label: "quietdesk.account.host.network"))
    }

    private func updateAccountHostDatagram(_ listener: NWListener, ready: Bool) {
        if ready { hostDatagramListener = listener }
        else if hostDatagramListener === listener { hostDatagramListener = nil }
        publishAccountHost()
    }

    struct HostListenerConfiguration {
        let manualKey: PairingKey?
        let port: NWEndpoint.Port
    }

    func hostListenerConfiguration() throws -> HostListenerConfiguration {
        try HostListenerConfiguration(manualKey: manualKeyForSharing(), port: validPort(hostPort))
    }

    /// Called after the host preparation task has selected an allowed capture display.
    func startPreparedHostListener(_ config: HostListenerConfiguration) throws {
        if managedMac.recoveryEnabled, !managedMac.permitsSharing {
            throw DeskError.invalid("等待现场解锁或批准屏幕录制")
        }
        if config.manualKey == nil && !canShareWithoutManualCode { throw DeskError.invalid("账号共享已停止") }
        let requested = hostingRequested
        hostingRequested = true
        do {
            try ensureHostListener(key: config.manualKey, port: config.port)
        } catch {
            hostingRequested = requested
            throw error
        }
        active = true
        updateHostBonjourService()
        refreshHostActivity()
        beginMetrics()
        if hostListenerReady { desktopListenerReady() }
    }

    func startHosting(interactive: Bool = true) {
        guard !active, !working, !systemSleeping else { return }
        RemoteOperatorTrust.provider = { [weak self] in self?.hostRoot.unattendedOperatorControls == true }
        guard services.account.managedHostAccess.mode != .blocked else {
            status = ManagedHostMode.unavailable
            return
        }
        if managedMac.recoveryEnabled, managedMac.currentSession != .foreground {
            managedMacRecovery.suspend(resume: !interactive)
            status = "等待现场解锁"
            return
        }
        managedMacRecovery.cancel()
        deferredAccountAutoStart = false
        prepareHostCode()
        guard !hostCode.isEmpty || canShareWithoutManualCode else {
            hostingRequested = false
            status = hostCodeNeedsSetup ? "请先输入原配对码，或选择生成新配对码，再开启共享" : "配对码未能读取，请检查本机凭据文件"
            return
        }
        if interactive { hostBackoff.reset() }
        DiagnosticLog.shared.record(.hostStarted, role: .host, state: .requested)
        hostRetryTask?.cancel()
        do {
            let config = try hostListenerConfiguration()
            guard CGPreflightScreenCaptureAccess() else {
                recordScreenRecording(false)
                if managedMac.recoveryEnabled { managedMacRecovery.suspend(resume: !interactive) }
                let failure = DeskError.invalid("请在系统设置中允许屏幕录制，权限实际生效后再开启共享")
                recordDiagnosticFailure(.hostStopped, error: failure)
                status = "共享未启动：\(failure.localizedDescription)"
                if interactive { openScreenPermission() }
                hostingRequested = false
                return
            }
            hostingRequested = true
            working = true
            status = "正在准备共享…"
            let token = UUID()
            generation = token
            hostStartupPhase = .shareableContent
            hostStartupDeadline.arm { [weak self] in
                guard let self, self.generation == token, self.hostingRequested else { return }
                DiagnosticLog.shared.record(.startupTimedOut, role: .host, state: .failed,
                    values: [.statusCode: self.hostStartupPhase.rawValue])
                self.restartHostAfterFailure("共享准备超过 30 秒未完成，正在重新开启共享")
            }
            hostPreparationTask = Task { [weak self] in
                guard let self else { return }
                defer { if self.generation == token { self.hostPreparationTask = nil } }
                do {
                    let content = try await Self.loadShareableContent()
                    guard self.generation == token, self.hostingRequested, !Task.isCancelled else { return }
                    self.refreshDisplays()
                    _ = try self.selectShareableDisplay(content.displays)
                    self.hostStartupPhase = .listener
                    await self.services.tailnet.waitForSharingChanges()
                    guard self.generation == token, self.hostingRequested, !Task.isCancelled else { return }
                    try self.startPreparedHostListener(config)
                } catch {
                    guard self.generation == token, self.hostingRequested, !Task.isCancelled else { return }
                    self.hostStartupDeadline.cancel()
                    self.working = false
                    self.recordDiagnosticFailure(.hostStopped, error: error)
                    self.status = "共享未启动：\(error.localizedDescription)"
                    if self.hostingRequested { self.scheduleHostRetry() }
                    if interactive { self.error = error.localizedDescription }
                }
            }
        } catch {
            hostingRequested = false
            working = false
            recordDiagnosticFailure(.hostStopped, error: error)
            status = "共享未启动：\(error.localizedDescription)"
            if interactive { self.error = error.localizedDescription }
        }
    }

    func setMappingHosting(_ enabled: Bool) {
        guard mode == .host, enabled != mappingHosting else { return }
        guard enabled else {
            mappingHosting = false
            mappingHostingStatus = "独立映射服务已关闭"
            if !active {
                if !fileTransferHosting { closeHostListener() }
                else { mappingServer = nil; portMappings.shutdownHost() }
            }
            return
        }
        guard services.account.managedHostAccess.mode == .personal else {
            mappingHostingStatus = ManagedHostMode.reason
            return
        }
        mappingHosting = true
        mappingHostingStatus = "正在开启监听…"
        services.tailnet.afterSharingChanges { [weak self] in
            guard let self, self.mappingHosting else { return }
            do {
                self.prepareHostCode()
                let key = try self.manualKeyForSharing()
                try self.ensureHostListener(key: key, port: self.validPort(self.hostPort))
                if self.mappingServer == nil { self.mappingServer = self.portMappings.makeHost(pairingKey: key) }
                if self.hostListenerReady, let port = self.listener?.port {
                    self.mappingHostingStatus = "已监听 · TCP \(port.rawValue)"
                }
            } catch {
                self.mappingHosting = false
                self.mappingHostingStatus = "开启失败：\(error.localizedDescription)"
            }
        }
    }

    func setFileTransferHosting(_ enabled: Bool) {
        guard mode == .host, enabled != fileTransferHosting else { return }
        guard enabled else {
            fileTransferHosting = false
            fileTransferHostingStatus = "独立文件传输服务已关闭"
            refreshFileTransferHost()
            if !active && !mappingHosting { closeHostListener() }
            else if !active { services.tailnet.setSharing(port: 0) }
            return
        }
        guard hostFileTransferEnabled else { return }
        guard services.account.managedHostAccess.mode == .personal else {
            fileTransferHostingStatus = ManagedHostMode.reason
            return
        }
        fileTransferHosting = true
        fileTransferHostingStatus = "正在开启监听…"
        services.tailnet.afterSharingChanges { [weak self] in
            guard let self, self.fileTransferHosting else { return }
            do {
                self.prepareHostCode()
                let key = try self.manualKeyForSharing()
                try self.ensureHostListener(key: key, port: self.validPort(self.hostPort))
                self.refreshFileTransferHost()
                if self.hostListenerReady, self.fileTransferIngress.host != nil, let port = self.listener?.port {
                    self.fileTransferHostingStatus = "已监听 · TCP \(port.rawValue)"
                    self.services.tailnet.setSharing(port: port.rawValue)
                }
            } catch {
                self.fileTransferHosting = false
                self.fileTransferHostingStatus = "开启失败：\(error.localizedDescription)"
                self.refreshFileTransferHost()
            }
        }
    }

    private func refreshFileTransferHost() {
        guard mode == .host else { return }
        guard !LoginWindowHost.active, listener != nil, FileTransferHostIngress.permits(
            enabled: hostFileTransferEnabled, desktopSharing: active, standalone: fileTransferHosting
        ) else { disableFileTransferHost(); return }
        guard fileTransferIngress.host == nil else { return }
        let scope: FileTransferAccessScope
        if let folder = fileTransferSharedFolder {
            scope = .directoryOnly(folder)
        } else if hostFileTransferRestrictedToReceivedFiles {
            let path = (ClipboardSync.receivingDirectory as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: path, isDirectory: true)
            do { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
            catch {
                fileTransferHostingStatus = "无法创建接收目录：\(error.localizedDescription)"
                return
            }
            scope = .directoryOnly(url)
        } else {
            scope = .userAndVolumes
        }
        let generation = fileTransferHostGeneration
        let host = FileTransferHost(scope: scope, hostName: Host.current().localizedName ?? "QuietDesk Mac",
                                    traffic: services.fileTransferTraffic, approveDistribution: { [weak self] request, respond in
            DispatchQueue.main.async {
                guard let self, self.fileTransferHostGeneration == generation else { respond(nil); return }
                self.distributionApprovals.append(.init(request: request, respond: respond))
            }
        }, onDistributionApproved: { [weak self] id, path in
            DispatchQueue.main.async {
                guard let self, let index = self.distributionApprovals.firstIndex(where: { $0.id == id }) else { return }
                self.distributionApprovals[index].approvedPath = path
            }
        }, onDistributionClosed: { [weak self] id in
            DispatchQueue.main.async { self?.distributionApprovals.removeAll { $0.id == id } }
        }, onActiveSessionsChanged: { [weak self] count in
            DispatchQueue.main.async {
                guard let self, self.fileTransferHostGeneration == generation else { return }
                self.activeIncomingFileTransfers = count
            }
        })
        fileTransferIngress.replace(with: host)
    }

    private func disableFileTransferHost() {
        fileTransferHostGeneration = UUID()
        distributionApprovals.removeAll()
        fileTransferIngress.replace(with: nil)
        activeIncomingFileTransfers = 0
    }

    private nonisolated static func unattendedFiles(for identity: AccountHostChannelIdentity,
                                                    credentials: AccountCredentialTable) -> @Sendable () -> FileTransferHost.UnattendedAccess {
        guard let entry = identity.account, entry.unattended else { return { .unconfigured } }
        return { .session(valid: { credentials.isCurrent(entry.credential.id) && ScreenLockState.isOnConsole }) }
    }

    /// Sharing from a signed-in Mac needs the six-digit password, so same-account devices never wait for someone here.
    var needsUnattendedPassword: Bool {
        guard services.account.snapshot?.phase == .loggedIn,
              let owner = AccountInstallationBinding(snapshot: services.account.snapshot) else { return false }
        return (try? UnattendedPassword.shared.load(owner))?.isCurrent() != true
    }

    func unattendedPasswordChanged(enabled: Bool) {
        if enabled {
            accountHost.credentials.removeMode(.account, reason: "无人值守密码已变更，请重新连接")
        } else {
            accountHost.credentials.removeUnattended()
        }
        fileTransferIngress.host?.refreshUnattendedAccess()
        for owner in inboundSessions { owner.hostSession.terminal.accessChanged() }
    }

    private func desktopListenerReady() {
        guard let port = listener?.port else { return }
        services.tailnet.setSharing(port: port.rawValue)
        hostStartupDeadline.cancel()
        DiagnosticLog.shared.record(.hostStarted, role: .host, state: .ready)
        working = false
        hostBackoff.reset()
        if peer == nil { status = "等待连接 · TCP \(port.rawValue)" }
    }

    private func closeHostListener() {
        cancelConnectionApproval()
        cancelAccountApproval()
        accountHost.stopSharing()
        services.reverseDirectHost.stopAll()
        stopPlatformRelay()
        hostDatagramListener = nil
        hostNetworkMonitor?.cancel()
        hostNetworkMonitor = nil
        hostAccountAddresses = []
        let previous = listener
        listener = nil
        let advertised = hostListenerReady
        hostListenerReady = false
        if !advertised { publishAccountHost() }
        if let previous {
            previous.service = nil
            services.tailnet.setSharing(port: 0) { previous.cancel() }
        }
        mappingServer = nil
        disableFileTransferHost()
        portMappings.shutdownHost()
        for candidate in pending.values { candidate.close() }
        pending.removeAll()
        relayHostRegistrations.forEach { $0.stop() }
        relayHostRegistrations.removeAll()
        relayRegistrationStates.removeAll()
        relayHostStatus = relayEnabled ? "中继共享已停止" : "中继已关闭"
    }

    private func ensureHostListener(key: PairingKey?, port: NWEndpoint.Port) throws {
        if listener != nil {
            if mappingServer == nil, active || hostingRequested || mappingHosting { mappingServer = portMappings.makeHost(pairingKey: key) }
            return
        }
        let credentialStore = approvedConnectionStore
        let sessionCredentials = accountHost.credentials
        let listenerKey = try key ?? PairingKey.generate()
        let parameters = try ConnectionApproval.serverParameters(legacyKey: listenerKey, lookup: { id in
            sessionCredentials.key(for: id) ?? (try? credentialStore.credential(for: id))
        })
        let server = try NWListener(using: parameters, on: port)
        let admission = PendingHandshakeGate()
        // Relay streams share a loopback source; give them a separate pending handshake budget.
        let relayAdmission = relayEnabled || services.account.snapshot?.server.features.platformRelay == true
            ? PendingHandshakeGate() : nil
        server.newConnectionHandler = { [weak self, weak server] connection in
            let address: String?
            if case .hostPort(let host, _) = connection.endpoint { address = host.debugDescription }
            else { address = nil }
            let gate = RelayHostRegistration.loopbackPort(of: connection.endpoint) != nil ? relayAdmission ?? admission : admission
            guard let id = gate.reserve(address: gate === admission ? address : nil, now: SessionClock.now) else {
                connection.cancel()
                return
            }
            DispatchQueue.main.async {
                guard let self, let server, self.listener === server, self.active || self.mappingHosting || self.fileTransferHosting else {
                    gate.release(id)
                    connection.cancel()
                    return
                }
                if self.active {
                    self.accept(connection, generation: self.generation, admission: gate, id: id,
                                listeningPort: server.port?.rawValue ?? port.rawValue)
                } else {
                    self.acceptStandalone(connection, admission: gate, id: id)
                }
            }
        }
        server.stateUpdateHandler = { [weak self, weak server] state in
            DispatchQueue.main.async {
                guard let self, let server, self.listener === server else { return }
                switch state {
                case .ready:
                    guard let boundPort = server.port?.rawValue else {
                        self.hostListenerFailed("无法读取共享监听端口")
                        return
                    }
                    self.hostListenerReady = true
                    if self.mappingHosting { self.mappingHostingStatus = "已监听 · TCP \(boundPort)" }
                    if self.fileTransferHosting {
                        if self.fileTransferIngress.host != nil { self.fileTransferHostingStatus = "已监听 · TCP \(boundPort)" }
                        if !self.active { self.services.tailnet.setSharing(port: boundPort) }
                    }
                    if self.hostingRequested, self.active { self.desktopListenerReady() }
                    self.startRelayRegistration(localPort: boundPort)
                case .failed(let error):
                    self.recordDiagnosticFailure(.hostStopped, error: error)
                    self.hostListenerFailed("监听失败：\(error.localizedDescription)")
                case .waiting:
                    self.services.tailnet.setSharing(port: 0)
                    self.hostListenerReady = false
                    if self.mappingHosting { self.mappingHostingStatus = "监听正在等待网络…" }
                    if self.fileTransferHosting { self.fileTransferHostingStatus = "监听正在等待网络…" }
                    guard self.hostingRequested, !self.hostStartupDeadline.isArmed else { return }
                    self.hostStartupPhase = .listener
                    self.hostStartupDeadline.arm { [weak self, weak server] in
                        guard let self, let server, self.listener === server, self.hostingRequested else { return }
                        DiagnosticLog.shared.record(.startupTimedOut, role: .host, state: .failed,
                            values: [.statusCode: DiagnosticLog.StartupPhase.listener.rawValue])
                        self.hostListenerFailed("监听等待网络超过 30 秒")
                    }
                case .cancelled:
                    self.hostListenerFailed("监听意外结束")
                default: break
                }
            }
        }
        if active || hostingRequested || mappingHosting { mappingServer = portMappings.makeHost(pairingKey: key) }
        listener = server
        monitorHostAddresses()
        refreshFileTransferHost()
        updateHostBonjourService()
        server.start(queue: DispatchQueue(label: "quietdesk.listener"))
    }

    private func updateHostBonjourService() {
        guard mode == .host, let listener else { return }
        if lanDiscoveryAdvertiseEnabled, (hostingRequested || active) {
            listener.service = BonjourDiscovery.nwListenerService(
                name: Host.current().localizedName ?? "QuietDesk Mac",
                deviceID: trafficHistoryStore.localDeviceID
            )
        } else {
            listener.service = nil
        }
    }

    private func hostListenerFailed(_ reason: String) {
        if mappingHosting {
            mappingHosting = false
            mappingHostingStatus = reason
        }
        if fileTransferHosting {
            fileTransferHosting = false
            fileTransferHostingStatus = reason
        }
        if hostingRequested { restartHostAfterFailure(reason) } else { closeHostListener() }
    }

    private var mayRequestConnectionApproval: Bool {
        services.account.managedHostAccess.mode == .personal && mayRequestAccountApproval && canAdmitDesktop() && pendingAccountApproval == nil
    }

    private var mayAcceptAccountHandshake: Bool {
        active && hostingRequested && hostListenerReady && !systemSleeping && !hostRestartingForUpdate
            && (!managedMac.recoveryEnabled || managedMac.permitsSharing)
    }

    private var mayRequestAccountApproval: Bool {
        mayAcceptAccountHandshake && !ScreenLockState.isLockedOnConsole
    }

    private func refreshHostApprovalInputGate() {
        let root = hostRoot
        for owner in root.inboundSessions {
            owner.syncHostInputGate()
            if owner.hostApprovalSuspendsInput, owner.holdsInboundControl { owner.hostSession.suspendInput() }
        }
    }

    private func requestAccountApproval(id: UUID, generation token: UUID,
                                        decision: AccountExchangeDecision) async -> AccountHostApproval {
        let device = decision.peer
        guard mayRequestAccountApproval, generation == token, pending[id] != nil,
              pendingConnectionApproval == nil, !hostApprovalBlocksInput, !Task.isCancelled,
              decision.mode == .account || peer == nil,
              let address = try? AccountAddress(nid: device.nid) else { return .deny }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { reply in
                let panel: ConnectionApprovalPanel
                if decision.mode == .code {
                    let visitActions = AccountIDLocalActions(account: services.account)?.actions(for: decision)
                    panel = ConnectionApprovalPanel(idDeviceName: device.name, account: device.account, deviceID: address,
                                                    visitActions: visitActions) {
                        [weak self] choice in self?.finishAccountApproval(id: id, choice: choice)
                    }
                } else if decision.mode == .organization {
                    panel = ConnectionApprovalPanel(organizationDeviceName: device.name, deviceID: address,
                                                    policy: decision.policy) { [weak self] allowed in
                        self?.finishAccountApproval(id: id, allowed: allowed)
                    }
                } else {
                    panel = ConnectionApprovalPanel(accountDeviceName: device.name, deviceID: address) { [weak self] allowed in
                        self?.finishAccountApproval(id: id, allowed: allowed)
                    }
                }
                pendingAccountApproval = PendingAccountApproval(id: id, peer: device.uuid, session: decision.session,
                                                                panel: panel, reply: reply)
                refreshHostApprovalInputGate()
                panel.present()
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.finishAccountApproval(id: id, allowed: false) }
        }
    }

    private func requestScreenWallApproval(id: UUID, generation token: UUID,
                                           account: AccountCredentialTable.Entry) async -> Bool {
        guard mayRequestAccountApproval, generation == token, pending[id] != nil, !inboundApprovalPending else { return false }
        let approval: AccountHostApproval = await withCheckedContinuation { reply in
            let panel = ConnectionApprovalPanel(screenWallDeviceName: account.peer.name, deviceID: account.peer.nid) { [weak self] allowed in
                self?.finishAccountApproval(id: id, allowed: allowed)
            }
            pendingAccountApproval = PendingAccountApproval(id: id, peer: account.peer.uuid, session: nil, panel: panel, reply: reply)
            refreshHostApprovalInputGate()
            panel.present()
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(25))
                self?.finishAccountApproval(id: id, allowed: false)
            }
        }
        return approval == .allow
    }

    private func finishAccountApproval(id: UUID, allowed: Bool) {
        finishAccountApproval(id: id, choice: allowed ? .allow : .deny)
    }

    private func finishAccountApproval(id: UUID, choice: AccountHostApproval) {
        guard let request = pendingAccountApproval, request.id == id else { return }
        pendingAccountApproval = nil
        request.panel.dismiss()
        refreshHostApprovalInputGate()
        request.reply.resume(returning: mayRequestAccountApproval && pending[id] != nil ? choice : .deny)
    }

    private func cancelAccountApproval() {
        guard let id = pendingAccountApproval?.id else { return }
        finishAccountApproval(id: id, allowed: false)
    }

    private func requestConnectionApproval(id: UUID, generation token: UUID, deviceName: String,
                                           verificationNumber: String) async -> ApprovedConnectionCredential? {
        guard mayRequestConnectionApproval, generation == token, pending[id] != nil,
              !inboundApprovalPending, !Task.isCancelled else { return nil }
        let deadline = SessionClock.now + 60
        return await withTaskCancellationHandler {
            await withCheckedContinuation { reply in
                let panel = ConnectionApprovalPanel(deviceName: deviceName, verificationNumber: verificationNumber) { [weak self] allowed in
                    self?.finishConnectionApproval(id: id, allowed: allowed)
                }
                let timeout = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(60)) }
                    catch { return }
                    self?.finishConnectionApproval(id: id, allowed: false)
                }
                pendingConnectionApproval = PendingConnectionApproval(id: id, deviceName: deviceName, deadline: deadline,
                                                                      panel: panel, timeout: timeout, reply: reply)
                refreshHostApprovalInputGate()
                panel.present()
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.finishConnectionApproval(id: id, allowed: false) }
        }
    }

    private func finishConnectionApproval(id: UUID, allowed: Bool) {
        guard let request = pendingConnectionApproval, request.id == id else { return }
        pendingConnectionApproval = nil
        request.timeout.cancel()
        request.panel.dismiss()
        refreshHostApprovalInputGate()
        guard allowed, SessionClock.now < request.deadline, mayRequestConnectionApproval, pending[id] != nil else {
            request.reply.resume(returning: nil)
            return
        }
        do {
            let credentialID = UUID()
            let key = try approvedConnectionStore.approve(id: credentialID, name: request.deviceName)
            refreshApprovedConnectionDevices()
            request.reply.resume(returning: ApprovedConnectionCredential(id: credentialID, key: key))
        } catch {
            approvedConnectionStorageError = error.localizedDescription
            self.error = "无法保存设备信任：\(error.localizedDescription)"
            request.reply.resume(returning: nil)
        }
    }

    private func cancelConnectionApproval() {
        guard let id = pendingConnectionApproval?.id else { return }
        finishConnectionApproval(id: id, allowed: false)
    }

    private func handleUnsecuredHostConnection(_ connection: NWConnection, candidate: Peer, generation token: UUID,
                                               id: UUID, reservation: AccountHostHandshakeReservation) async {
        var approved = false
        defer {
            reservation.finishRaw(approved: approved)
            candidate.close()
        }
        guard generation == token, pending[id] === candidate else { return }
        do {
            let first = try await AccountHostExchange.firstUnsecuredByte(on: connection)
            guard generation == token, pending[id] === candidate else { return }
            if first == ReverseDirect.firstByte {
                switch try await ReverseDirect.ingress(on: connection, firstByte: first) {
                case .link:
                    // A host dialled this Mac's published endpoint for a session this Mac started. The stream
                    // stays open for that session, so it leaves the pending handshake budget once it is proven.
                    await services.reverseDirectViewer.adopt(connection) { reservation.finishRaw(approved: true) }
                case .offer:
                    approved = try await serveReverseDirectOffer(on: connection, candidate: candidate, generation: token, id: id)
                }
                return
            }
            if first == AccountExchange.previewPrefix.first {
                guard let owner = AccountInstallationBinding(snapshot: services.account.snapshot) else { return }
                let exchange = accountHost.beginExchange()
                let host = AccountHostExchange(credentials: accountHost.credentials, owner: owner, unattendedPassword: .shared)
                try await host.servePreview(on: connection, firstByte: first, bridge: services.account.bridge,
                    requiresConfirmation: { self.services.account.snapshot?.settings.confirmAccountDirect != false },
                    authorize: { decision in
                        self.generation == token && self.pending[id] === candidate && self.mayShareDevicePreview
                            && AccountInstallationBinding(snapshot: self.services.account.snapshot) == owner
                            && self.accountHost.permits(decision, for: exchange)
                    }, capture: { try await self.captureDevicePreview() })
                approved = true
                return
            }
            if first == AccountExchange.prefix.first {
                guard mayAcceptAccountHandshake, services.account.snapshot?.phase == .loggedIn else { return }
                let exchange = accountHost.beginExchange()
                let owner = AccountInstallationBinding(snapshot: services.account.snapshot)
                let relay = platformRegistrations.contains { $0.ownsLocalEndpoint(connection.endpoint) }
                let line = RelayHostRegistration.loopbackPort(of: connection.endpoint) != nil &&
                    !relayHostRegistrations.contains { $0.ownsLocalEndpoint(connection.endpoint) } &&
                    !services.reverseDirectHost.ownsLocalEndpoint(connection.endpoint)
                let result = try await AccountHostExchange(credentials: accountHost.credentials, approvals: approvedConnectionStore,
                                                           owner: owner, unattendedPassword: managedMac.recoveryEnabled ? nil : .shared)
                    .serve(on: connection, firstByte: first, bridge: services.account.bridge,
                           authorize: { [weak self, weak candidate] decision in
                               guard let self, let candidate, self.generation == token,
                                     self.pending[id] === candidate, self.mayAcceptAccountHandshake else { return false }
                               guard decision.mode != .code || ((relay || line) && self.canAdmitDesktop()) else { return false }
                               return self.accountHost.permits(decision, for: exchange)
                           },
                           confirm: { [weak self] decision in
                               await self?.requestAccountApproval(id: id, generation: token, decision: decision) ?? .deny
                           })
                if case .approved(let credential, _) = result {
                    approved = true
                    if credential.persistent { refreshApprovedConnectionDevices() }
                }
            } else if first == 0, mayRequestConnectionApproval {
                try await ConnectionApproval.serve(connection: connection, name: Host.current().localizedName ?? "QuietDesk Mac",
                                                   firstByte: first) { [weak self] name, number in
                    await self?.requestConnectionApproval(id: id, generation: token, deviceName: name, verificationNumber: number)
                }
            }
        } catch {
            candidate.close(error.localizedDescription)
        }
    }

    /// A device of this account that reached this Mac through a relay or a line asks it to dial the
    /// requester's public endpoint. The link only forwards streams to the local listener; each of them
    /// still has to pass the session credential's TLS handshake there.
    private func serveReverseDirectOffer(on connection: NWConnection, candidate: Peer, generation token: UUID, id: UUID) async throws -> Bool {
        guard mayAcceptAccountHandshake, services.account.snapshot?.phase == .loggedIn else { return false }
        let credentials = accountHost.credentials
        let hub = services.reverseDirectHost
        var accepted = false
        try await ReverseDirect.serveOffer(on: connection, credentialKey: { credentials.reverseDirectKey(for: $0) }) {
            @MainActor [weak self, weak candidate] offer, credential in
            guard let self, let candidate, self.generation == token, self.pending[id] === candidate, self.mayAcceptAccountHandshake,
                  let port = self.activeHostListenerPort else { return .refused(.invalid) }
            guard self.services.allowsReverseDirect, !self.managedMac.recoveryEnabled else { return .refused(.disabled) }
            guard !OutboundProxyRouting.required(.direct) else { return .refused(.proxy) }
            // Revoking or expiring the credential ends the link with the sessions that used it.
            let attachment = UUID()
            guard let entry = credentials.attach(connection: attachment, credential: credential, close: { _ in
                hub.stop(link: offer.link, attemptID: attachment)
            }) else {
                return .refused(.invalid)
            }
            defer { if !accepted { credentials.detach(connection: attachment, credential: credential) } }
            @MainActor func stillAllowed() -> Bool {
                self.generation == token && self.pending[id] === candidate && self.mayAcceptAccountHandshake
                    && self.activeHostListenerPort == port && self.services.allowsReverseDirect && !self.managedMac.recoveryEnabled
                    && !OutboundProxyRouting.required(.direct) && credentials.isCurrent(credential)
            }
            guard await self.services.account.bridge.matchesDialBackEndpoint(offer.endpoint, for: entry.peer.uuid),
                  stillAllowed() else { return .refused(.invalid) }
            let reply = await hub.accept(offer, localPort: port, attemptID: attachment, isCurrent: { credentials.isCurrent(credential) }) {
                credentials.detach(connection: attachment, credential: credential)
            }
            if reply.ok {
                guard stillAllowed() else {
                    hub.stop(link: offer.link, attemptID: attachment)
                    return .refused(.invalid)
                }
                accepted = true
            }
            DiagnosticLog.shared.record(.reverseDirect, role: .host, state: reply.ok ? .succeeded : .failed,
                                        values: [.statusCode: DiagnosticLog.reverseDirectCode(reply)])
            return reply
        }
        return accepted
    }

    private var mayShareDevicePreview: Bool {
        !applicationSharing.forceApplicationOnly && mayAcceptAccountHandshake && services.account.managedHostAccess.mode == .personal && !managedMac.recoveryEnabled
            && presentationRoom == nil && canAdmitDesktop() && !inboundApprovalPending
            && ScreenLockState.isUnlockedOnConsole && CGPreflightScreenCaptureAccess()
    }

    private func captureDevicePreview() async throws -> Data {
        let content = try await Self.loadShareableContent()
        guard mayShareDevicePreview else { throw DeskError.invalid("设备预览已结束") }
        let display = try selectShareableDisplay(content.displays).display
        let scale = min(1, Double(AccountRouteRunner.previewLongestEdge) / Double(max(1, display.width, display.height)))
        let configuration = SCStreamConfiguration()
        configuration.width = max(1, Int(Double(display.width) * scale))
        configuration.height = max(1, Int(Double(display.height) * scale))
        configuration.showsCursor = false
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        guard mayShareDevicePreview, try selectShareableDisplay(content.displays).display.displayID == display.displayID else {
            throw DeskError.invalid("设备预览的共享目标已变更")
        }
        let data = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw DeskError.invalid("设备预览编码失败")
        }
        CGImageDestinationAddImage(writer, image, [kCGImageDestinationLossyCompressionQuality: 0.65] as CFDictionary)
        guard CGImageDestinationFinalize(writer) else { throw DeskError.invalid("设备预览编码失败") }
        return data as Data
    }

    /// Standalone service never installs desktop message handlers or creates a capture/input session.
    private func beginIDHostControl(session: String?, attestedPeer: AccountExchangeDecision.Peer,
                                    credentialID: UUID, route: AccountIDConnection.Route) async throws -> AccountHostSession {
        let bridge = services.account.bridge
        let id: String
        if let session { id = session }
        else {
            guard let accountID = attestedPeer.accountID else { throw DeskError.invalid("已信任设备的账号凭据无效") }
            id = try await AccountIDConnection.claimTrusted(uuid: attestedPeer.uuid, accountID: accountID, through: bridge)
        }
        do {
            try await AccountIDConnection.begin(id, role: .host, route: route, through: bridge)
        } catch {
            Task.detached { try? await AccountIDConnection.end(id, result: .failed, through: bridge) }
            throw error
        }
        return AccountHostSession(credentialID: credentialID, peer: attestedPeer,
                                  route: route == .relay ? .relay : .line, startedAt: Date(), session: id,
                                  lockAfterSession: services.account.snapshot?.idConnect?.lockAfterSession == true)
    }

    private func acceptStandalone(_ connection: NWConnection, admission: PendingHandshakeGate, id: UUID) {
        let candidate = Peer(connection: connection)
        let mapping = mappingHosting ? mappingServer : nil
        let files = fileTransferIngress
        let access = services.account.managedHostAccess
        let credentials = accountHost.credentials
        candidate.onUnsecuredReady = { connection in connection.cancel() }
        candidate.onReady = { [weak self, weak candidate] in
            admission.authenticated(id)
            guard let candidate else { return }
            candidate.onReady = nil
            defer { DispatchQueue.main.async { self?.pending.removeValue(forKey: id) } }
            guard access.mode == .personal,
                  let identity = AccountHostChannelIdentity.authenticate(connection, peer: candidate, connectionID: id,
                                                                         credentials: credentials, managed: access), identity.permitsStandalone else {
                candidate.close("独立服务凭据未获授权", retryable: false)
                return
            }
            switch MediaSecureTransport.negotiatedRole(on: connection) {
            case .fileTransfer:
                if let host = files.host {
                    host.accept(candidate, unattendedAccess: Self.unattendedFiles(for: identity, credentials: credentials))
                }
                else { candidate.close("独立文件传输服务未开启") }
            case .portMapping where mapping != nil:
                mapping?.accept(candidate, accountCredentialID: identity.account?.credential.id)
            default: candidate.close("桌面共享尚未开启")
            }
        }
        candidate.onClose = { [weak self] _ in
            admission.release(id)
            DispatchQueue.main.async { self?.pending.removeValue(forKey: id) }
        }
        pending[id] = candidate
        candidate.start()
    }

    private func accept(_ connection: NWConnection, generation token: UUID, admission: PendingHandshakeGate, id: UUID, listeningPort: UInt16) {
        let diagnostics = PerformanceDiagnostics()
        let ackStretchingDisabled = (connection.parameters.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options)?.disableAckStretching
        let loopback = RelayHostRegistration.loopbackPort(of: connection.endpoint) != nil
        let candidate = Peer(connection: connection, handshakeTimeout: peer == nil ? 15 : 5, diagnostics: diagnostics,
                             transportDiagnosticsSupported: !loopback)
        let channel = makeDataChannel(for: candidate)
        let session = makeTrafficSession(for: candidate)
        let history = trafficHistoryStore
        let mapping = mappingServer
        let files = fileTransferIngress
        let platformRegistrations = self.platformRegistrations
        let relayRegistrations = relayHostRegistrations + platformRegistrations
        let credentialStore = approvedConnectionStore
        let access = services.account.managedHostAccess
        let credentials = accountHost.credentials
        let dialBackLinks = services.reverseDirectHost
        let reservation = AccountHostHandshakeReservation(gate: admission, id: id)
        let immediateInputs = HostImmediateInputQueue()
        let reliableInputs = ReliableInputReceiver()
        let activeInputGate = HostInputGate()
        let inputQueue = hostInputQueue
        let flushImmediateInputsOnInputQueue: @Sendable () -> Bool = { [weak self, weak candidate] in
            let (items, resumes) = immediateInputs.drainItems()
            defer { for resume in resumes { resume() } }
            guard !items.isEmpty else { return true }
            let state = activeInputGate.snapshot()
            guard !state.closed else { return false }
            guard state.sessionReady else {
                DispatchQueue.main.async { [weak self, weak candidate] in
                    guard let root = self, let candidate, root.generation == token, root.active, let self = root.inboundOwner(for: candidate, id: id), !self.connected else { return }
                    candidate.close("屏幕共享尚未就绪", retryable: true)
                }
                return false
            }
            do {
                for item in items {
                    if let feedback = try activeInputGate.receiveImmediate(item),
                       activeInputGate.snapshot().canInject, let candidate {
                        candidate.send(try Wire.json(.inputStatus, feedback))
                    }
                }
                return true
            } catch {
                DispatchQueue.main.async { [weak self, weak candidate] in
                    guard let root = self, let candidate, root.generation == token, root.active, let self = root.inboundOwner(for: candidate, id: id) else { return }
                    self.recordDiagnosticFailure(.connectionFailed, error: error)
                    candidate.close(error.localizedDescription)
                }
                return false
            }
        }
        let scheduleImmediateInputs: @Sendable () -> Void = {
            if activeInputGate.snapshot().sessionReady {
                immediateInputs.scheduleFlush(on: inputQueue) { _ = flushImmediateInputsOnInputQueue() }
            } else {
                DispatchQueue.main.async { inputQueue.async { _ = flushImmediateInputsOnInputQueue() } }
            }
        }
        pending[id] = candidate
        candidate.onUnsecuredReady = { [weak self, weak candidate] connection in
            reservation.takeRaw()
            Task { @MainActor in
                guard let self, let candidate else {
                    reservation.finishRaw(approved: false)
                    connection.cancel()
                    return
                }
                await self.handleUnsecuredHostConnection(connection, candidate: candidate, generation: token,
                                                         id: id, reservation: reservation)
            }
        }
        candidate.onReady = { [weak self, weak candidate] in
            // The node that forwarded this control channel, if any; every node carries the same device ID.
            let relayRegistration = relayRegistrations.first { $0.ownsLocalEndpoint(connection.endpoint) }
            let relayed = relayRegistration != nil
            let platformRelayed = platformRegistrations.contains { $0 === relayRegistration }
            // This Mac dialled the viewer's public endpoint; the loopback stream is the local end of that link.
            let dialledBack = !relayed && dialBackLinks.ownsLocalEndpoint(connection.endpoint)
            if relayed { candidate?.setTransportDiagnosticsSupported(false) }
            let role = MediaSecureTransport.negotiatedRole(on: connection)
            guard let candidate,
                  let identity = AccountHostChannelIdentity.authenticate(connection, peer: candidate, connectionID: id,
                                                                         credentials: credentials, managed: access, approved: credentialStore) else {
                candidate?.close("账号会话凭据已失效", retryable: false)
                return
            }
            if role == .fileTransfer {
                admission.authenticated(id)
                if let host = files.host, identity.permitsStandalone {
                    host.accept(candidate, unattendedAccess: Self.unattendedFiles(for: identity, credentials: credentials))
                }
                else { candidate.close("此连接无法使用独立文件传输") }
                DispatchQueue.main.async { self?.pending.removeValue(forKey: id) }
                return
            }
            if role == .portMapping {
                admission.authenticated(id)
                candidate.onReady = nil
                candidate.onTraffic = nil
                candidate.trafficMeter.onUpdate = nil
                if let mapping, identity.permitsStandalone {
                    mapping.accept(candidate, accountCredentialID: identity.account?.credential.id)
                } else { candidate.close("此连接无法使用端口映射") }
                DispatchQueue.main.async { self?.pending.removeValue(forKey: id) }
                return
            }
            guard let key = ConnectionApproval.authenticatedKey(on: connection) else {
                candidate.close("无法确认连接身份")
                return
            }
            let screenWall = role == .screenWall
            if screenWall {
                candidate.onMessageHandled = { [weak candidate] message, resume in
                    defer { resume() }
                    do {
                        guard message.kind == .acknowledgement, try channel.receive(message) else {
                            throw DeskError.invalid("屏幕墙仅接受画面回执")
                        }
                    } catch { candidate?.close(error.localizedDescription, retryable: false) }
                }
            }
            if let role, role != .control, role != .applicationOnly, !screenWall {
                guard role == .video || role == .bulk else { candidate.close("辅助媒体通道角色无效"); return }
                candidate.onMessageHandled = { [weak self, weak candidate] message, resume in
                    Task { @MainActor in
                        defer { resume() }
                        guard let self, let candidate, self.pending.removeValue(forKey: id) === candidate,
                              self.generation == token, message.kind == .mediaControl,
                              let binding = try? MediaControl.read(message.payload), binding.operation == .bind,
                              binding.role == role, let sessionID = binding.sessionID,
                              let media = self.inboundSessions.lazy.map(\.hostSession).first(where: {
                                  $0.acceptsAuxiliary(key: key) && $0.media?.matchesHostBinding(sessionID) == true
                              })?.media else {
                            candidate?.close("媒体会话或凭据不匹配")
                            return
                        }
                        admission.authenticated(id)
                        candidate.configureDuringDelivery {
                            media.acceptAuxiliary(candidate, role: role, initialBinding: message)
                        }
                    }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self, weak candidate] in
                    guard let self, let candidate, self.pending[id] === candidate else { return }
                    candidate.close("媒体通道绑定超时")
                }
                return
            }
            Task { @MainActor in
                guard let root = self, root.pending[id] === candidate, !activeInputGate.snapshot().closed,
                      root.generation == token, root.active, root.hostingRequested,
                      access.permitsOrganization(identity.account?.mode == .organization) else { candidate.close("桌面共享尚未开启"); return }
                guard !root.hostRestartingForUpdate, root.canAdmitDesktop() else {
                    candidate.close("当前无法加入共享，或已达到连接上限", retryable: root.presentationRoom == nil)
                    return
                }
                let roomID = root.presentationRoom?.id
                let personal = identity.account?.mode != .organization
                let applicationOnly: Bool
                let revision = root.applicationSharing.revision
                let verifiedUnattended = identity.account.map {
                    $0.unattended && credentials.permitsUnattendedWindows($0.credential.id)
                } == true
                do {
                    applicationOnly = try root.applicationSharing.requiresApplicationSelection(
                        requested: role == .applicationOnly, personal: personal,
                        eligible: roomID == nil && !screenWall && !root.managedMac.recoveryEnabled
                            && identity.account?.policy == nil && (identity.account?.unattended != true || verifiedUnattended),
                        unattended: verifiedUnattended, unlocked: ScreenLockState.isUnlockedOnConsole)
                } catch {
                    candidate.close(error.localizedDescription, retryable: false)
                    return
                }
                if roomID != nil {
                    guard !screenWall, identity.account?.session == nil, identity.account?.mode != .organization else {
                        candidate.close("此连接方式不支持加入演示", retryable: false)
                        return
                    }
                    let name = identity.account?.peer.name ?? key.approvedConnectionID.flatMap { credentialID in
                        (try? credentialStore.devices())?.first { $0.id == credentialID }?.name
                    } ?? (try? TrafficEndpoint(remoteEndpoint: connection.endpoint, listeningPort: listeningPort))?.address
                        ?? "观看端"
                    let label = String(name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(64))
                    guard await root.approvePresentationViewer(id, label: "\(label) · \(id.uuidString.prefix(6))"),
                          root.presentationRoom?.id == roomID, root.pending[id] === candidate, root.generation == token,
                          !activeInputGate.snapshot().closed, root.canAdmitDesktop(),
                          root.services.account.managedHostAccess.mode == .personal else {
                        candidate.close("演示加入未获批准或已失效", retryable: false)
                        return
                    }
                }
                if screenWall {
                    if identity.account?.policy?.dataRules?.idleLockSeconds ?? 0 > 0 {
                        candidate.close("该组织会话要求空闲锁定，请使用桌面会话连接", retryable: false)
                        return
                    }
                    guard let account = identity.account, account.session == nil,
                          account.mode == .account || account.mode == .organization,
                          root.mayRequestAccountApproval, !root.inboundApprovalPending else {
                        candidate.closeAfterSessionTermination(notify: true, screenWallFailure: .approvalUnavailable)
                        return
                    }
                    guard await root.requestScreenWallApproval(id: id, generation: token, account: account) else {
                        candidate.closeAfterSessionTermination(notify: true, screenWallFailure: .approvalNotGranted)
                        return
                    }
                    guard root.pending[id] === candidate, root.generation == token,
                          root.canAdmitDesktop(), root.mayRequestAccountApproval,
                          !activeInputGate.snapshot().closed else {
                        candidate.closeAfterSessionTermination(notify: true, screenWallFailure: .approvalExpired)
                        return
                    }
                }
                var trustedIDViewer: TrustedIDViewer?
                if case .trusted = identity, let credentialID = key.approvedConnectionID {
                    guard (try? credentialStore.credential(for: credentialID))?.data == key.data else {
                        candidate.close("设备信任已撤销", retryable: false)
                        return
                    }
                    trustedIDViewer = try? credentialStore.idViewer(for: credentialID)
                }
                let host = HostSession(peer: candidate, key: key, inputGate: activeInputGate,
                                       applicationOnly: applicationOnly)
                host.screenWall = screenWall
                host.terminationSubscribed = screenWall
                host.organizationPolicy = identity.account?.policy
                host.unattendedOperator = identity.account?.unattended == true && !root.managedMac.recoveryEnabled
                if let account = identity.account, account.session == nil {
                    guard credentials.key(for: account.credential.id) != nil else {
                        candidate.close("账号会话凭据已失效", retryable: false)
                        return
                    }
                    host.accountConnection = AccountHostSession(
                        credentialID: account.credential.id, peer: account.peer,
                        route: relayed ? .relay : (loopback && !dialledBack ? .line : .lan), startedAt: Date(),
                        organization: account.mode == .organization
                    )
                } else if identity.account?.session != nil || trustedIDViewer != nil {
                    guard let id = key.approvedConnectionID, platformRelayed || (loopback && !relayed && !dialledBack),
                          root.services.account.snapshot?.idConnect?.available == true,
                          trustedIDViewer.map({ $0.owner == AccountInstallationBinding(snapshot: root.services.account.snapshot) }) ?? true,
                          let attestedPeer = identity.account?.peer ?? trustedIDViewer?.peer else {
                        candidate.close("ID 连接的会话或线路不可用", retryable: false)
                        return
                    }
                    do {
                        let hosted = try await root.beginIDHostControl(session: identity.account?.session, attestedPeer: attestedPeer,
                            credentialID: id, route: platformRelayed ? .relay : .line)
                        guard !activeInputGate.snapshot().closed, root.generation == token, root.mayAcceptAccountHandshake, root.canAdmitDesktop(),
                              root.services.account.snapshot?.idConnect?.available == true,
                              hosted.session.map({ root.services.account.snapshot?.endedSessions?.contains($0) != true }) ?? false,
                              (identity.account != nil ? credentials.key(for: id) : try? credentialStore.credential(for: id))?.data == key.data else {
                            hosted.report(using: root.services.account.bridge, success: false)
                            candidate.close("ID 会话已结束或设备信任已撤销", retryable: false)
                            return
                        }
                        host.accountConnection = hosted
                    } catch {
                        candidate.close(error.localizedDescription, retryable: false)
                        return
                    }
                }
                guard !personal || revision == root.applicationSharing.revision else {
                    host.accountConnection?.report(using: root.services.account.bridge, success: false)
                    candidate.close("本机已修改远程应用范围", retryable: false)
                    return
                }
                if roomID != nil {
                    guard root.presentationRoom?.admit(id) == true else {
                        candidate.close("演示席位已满", retryable: false)
                        return
                    }
                } else {
                    guard screenWall || root.inboundControl.join(id) else {
                        candidate.close("已达到三路连接上限")
                        return
                    }
                }
                admission.authenticated(id)
                root.sessionDisplayRevision += 1
                let owner = root.peer == nil && !screenWall ? root : DeskModel(mode: .host, services: root.services, hostParent: root)
                host.connectionID = id
                host.presentationID = roomID
                let approvedName = key.approvedConnectionID.flatMap { credentialID in
                    (try? credentialStore.devices())?.first { $0.id == credentialID }?.name
                }
                host.inboundLabel = host.accountConnection?.peer.name
                    ?? trustedIDViewer?.peer.name ?? approvedName
                    ?? (try? TrafficEndpoint(remoteEndpoint: connection.endpoint, listeningPort: listeningPort))?.address
                    ?? "观看端"
                host.inboundLabel += " · " + id.uuidString.prefix(6).uppercased()
                if owner !== root { root.inboundModels[id] = owner }
                DiagnosticLog.shared.record(.connectionReady, role: .host, state: .ready,
                    values: relayed ? [.relayControl: 1] : ackStretchingDisabled.map { [.tcpAckStretchingDisabled: $0 ? 1 : 0] } ?? [:])
                root.pending.removeValue(forKey: id)
                owner.hostSession = host
                root.refreshInboundClipboard()
                root.publishInboundSessions()
                owner.services.refreshDesktopActiveOnPortMappings()
                owner.attachPerformanceDiagnostics(diagnostics, role: .host)
                owner.dataChannel = channel
                owner.trafficSession = session
                do {
                    let endpoint: TrafficEndpoint
                    if relayed, let node = relayRegistration?.endpoint { endpoint = try TrafficEndpoint(address: node.host, port: node.port) }
                    else { endpoint = try TrafficEndpoint(remoteEndpoint: connection.endpoint, listeningPort: listeningPort) }
                    try session.bind(endpoint)
                    if relayed { owner.trafficHistoryStatus = "按中继节点地址＋端口累计：\(endpoint.label)" }
                    else if loopback { owner.trafficHistoryStatus = "按本机转接地址＋监听端口累计：\(endpoint.label)" }
                    else { owner.trafficHistoryStatus = "按控制端来源 IP＋本机监听端口累计：\(endpoint.label)" }
                    if let name = identity.account?.peer.name {
                        owner.trafficHistoryStatus = "\(name) · \(owner.trafficHistoryStatus)"
                    }
                } catch {
                    owner.trafficHistoryStatus = "当前连接的来源地址不可识别，未累计此连接的历史流量。"
                    history.reportCountingError(error.localizedDescription)
                }
                owner.status = "正在准备连接画面…"
                if screenWall {
                    owner.startScreenWallCapture(host, candidate: candidate, channel: channel, relayID: relayRegistration?.deviceID)
                    return
                }
                let toolBinding = SessionPermissionBinding(
                    actorID: host.accountConnection?.peer.uuid.uuidString
                        ?? host.authenticatedCredentialID?.uuidString ?? key.fingerprint,
                    targetID: owner.trafficHistoryStore.localDeviceID?.uuidString ?? "local-mac")
                let tools = MacHostSessionTools(binding: toolBinding)
                host.tools = tools
                tools.onRecordingNotice = { [weak self = owner, weak host] notice in
                    guard let self, let host else { return }
                    self.updateHostRecordingNotice(notice, host: host)
                }
                tools.register(in: host.extensions) { [weak candidate] message in candidate?.send(message) }
                if roomID == nil, host.organizationPolicy == nil, host.accountConnection?.organization != true,
                   !root.managedMac.recoveryEnabled {
                    host.directPaste.register(in: host.extensions, destination: { [weak owner, weak host] token in
                        guard let owner, let host else { return nil }
                        return owner.pasteDestination(host, token: token)
                    }) { [weak candidate] in candidate?.send($0) }
                }
                if #available(macOS 14.2, *), roomID == nil, host.organizationPolicy == nil,
                   host.accountConnection?.organization != true, !root.managedMac.recoveryEnabled {
                    if applicationOnly { host.extensions.registerOutbound(.applicationOnly) }
                    host.extensions.registerOutbound(.applicationCandidates)
                    host.extensions.registerOutbound(.applicationText)
                    host.inputGate.update { state in
                        state.onApplicationKey = { [weak owner, weak host, weak candidate] epoch in
                            guard let owner, let host, owner.hostSession === host, let candidate,
                                  host.peer === candidate, host.applications.active?.input.epoch == epoch,
                                  host.extensions.capabilities?.negotiated.contains(.applicationCandidates) == true,
                                  let input = host.applications.active?.input else { return }
                            host.candidates.key(input, allowed: { [weak owner, weak host] in
                                guard let owner, let host else { return false }
                                let state = host.inputGate.snapshot()
                                return state.canInject && state.application === input && !state.switchingApplicationInputSource
                                    && !host.applications.awaitingBinding && !host.applications.switching
                                    && host.applications.active?.input === input && host.applications.active?.focused == true
                                    && owner.applicationAccess(host, control: true)
                            }, send: { [weak candidate] in candidate?.send($0) })
                        }
                    }
                    host.extensions.register(.remoteApplication, requiring: .remoteApplication, consent: {
                        .init(hostAllows: true, viewerAllows: true)
                    }) { [weak owner, weak candidate, weak host] message in
                        guard let owner, owner.hostSession === host, let candidate else { return }
                        try owner.handleApplicationRequest(.read(message.payload), peer: candidate)
                    }
                }
                if !applicationOnly && roomID == nil && host.organizationPolicy == nil && host.accountConnection?.organization != true && identity.permitsStandalone {
                    host.pdfPrint.selectionChanged = { [weak self = owner] in self?.refreshHostApprovalInputGate() }
                    host.pdfPrint.register(in: host.extensions, allowed: { [weak self = owner, weak host] in
                        self?.connected == true && host?.paused == false
                            && host?.tools?.gate.snapshot.permissions.contains(.filesToViewer) == true
                    }, localConfirmation: { [weak owner] in
                        owner?.hasLocalDisplayConfirmation() == true
                    }) { [weak candidate] message in candidate?.send(message) }
                    host.camera.selectionChanged = { [weak self = owner] in self?.refreshHostApprovalInputGate() }
                    host.camera.register(in: host.extensions, allowed: { [weak self = owner, weak host] in
                        self?.connected == true && self?.sessionEffects.privacy == false
                            && self?.sessionEffects.dimBuiltInDisplay == false && host?.paused == false
                            && host?.tools?.gate.snapshot.permissions.contains(.view) == true
                    }) { [weak candidate] message in candidate?.send(message) }
                }
                if !applicationOnly, roomID == nil, identity.permitsStandalone,
                   host.organizationPolicy == nil, host.accountConnection?.organization != true {
                    host.terminal.register(in: host.extensions, allowed: { [weak owner, weak host] in
                        guard let owner, let host else { return false }
                        return owner.connected && host.canControl
                    }, mayRequest: { [weak owner] in
                        owner?.hostApprovalBlocksInput == false && ScreenLockState.isUnlockedOnConsole
                    }, unattendedApproval: { [weak root] in
                        guard let root, !root.managedMac.recoveryEnabled,
                              let entry = identity.account, entry.unattended else { return nil }
                        return (22, { [weak root] in
                            root?.accountHost.credentials.isCurrent(entry.credential.id) == true && ScreenLockState.isOnConsole
                        })
                    }, activity: { started in
                        DiagnosticLog.shared.recordTerminalActivity(started: started, role: .host)
                    }) { [weak candidate] message in candidate?.send(message) }
                    host.terminal.stateChanged = { [weak owner, weak host] in
                        guard let owner, let host else { return }
                        owner.updateHostTerminalPanel(host)
                    }
                }
                if !applicationOnly, identity.permitsStandalone, host.organizationPolicy == nil,
                   host.accountConnection?.organization != true, !root.managedMac.recoveryEnabled {
                    if roomID == nil {
                        host.serialBridge.register(in: host.extensions, allowed: { [weak owner, weak host, weak root] in
                            guard let owner, let host, let root else { return false }
                            return owner.connected && !root.managedMac.recoveryEnabled && !host.paused
                                && !owner.sessionEffects.privacy && !owner.sessionEffects.dimBuiltInDisplay
                                && ScreenLockState.isUnlockedOnConsole
                                && host.tools?.gate.snapshot.permissions.contains(.input) == true
                        }) { [weak candidate] in candidate?.send($0) }
                        host.serialBridge.sessionEnded = { [weak host] in
                            host?.serialPanel?.dismiss()
                            host?.serialPanel = nil
                        }
                    }
                    host.reverseShare.register(in: host.extensions, remoteLabel: host.inboundLabel,
                        localApproval: { [weak owner] since in
                            guard let owner, owner.connected, ScreenLockState.isUnlockedOnConsole else { return false }
                            return owner.hasLocalDisplayConfirmation(since: since)
                        }, beginReceiving: { [weak owner, weak host] in
                            guard let owner, let id = host?.connectionID else { return false }
                            return owner.hostRoot.beginReversePlayback(id)
                        }, endReceiving: { [weak root, weak host] window in
                            guard let id = host?.connectionID else { return }
                            root?.endReversePlayback(id, window: window)
                        }, onChange: {}) { [weak candidate] in candidate?.send($0) }
                }
                if roomID != nil {
                    host.extensions.register(.presentation, requiring: .presentation, consent: {
                        .init(hostAllows: true, viewerAllows: true)
                    }) { [weak root, weak candidate] message in
                        guard let root, let candidate else { return }
                        let signal = try PresentationSignal.read(message)
                        if root.presentationRoom?.setHand(signal, from: id) == true {
                            try root.sendPresentationState(id, to: candidate)
                            root.publishInboundSessions()
                        }
                    }
                } else {
                    host.controlHandoff.register(in: host.extensions, viewer: false, changed: { [weak owner] in
                        owner?.hostRoot.publishInboundSessions()
                    }, withdrawn: { [weak owner] in
                        guard let owner, owner.holdsInboundControl else { return }
                        owner.hostRoot.revokeInboundControl()
                    }) { [weak candidate] in candidate?.send($0) }
                }
                host.collaboration.register(in: host.extensions) { [weak candidate] message, completion in
                    guard let candidate, activeInputGate.allowsManagedTraffic() else { completion?(false); return }
                    candidate.send(message, completion: completion)
                }
                host.collaboration.forwardPointer = { [weak owner, weak host] point in
                    guard let owner, let host, let id = host.connectionID else { return }
                    let name = String(host.inboundLabel.unicodeScalars.filter {
                        !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0)
                    }.prefix(48))
                    owner.hostRoot.publishParticipantPointer(point, source: host, participant: id,
                        label: "\(name) · \(id.uuidString.prefix(6))")
                }
                host.collaboration.presenterPointer = { [weak owner, weak host] point in
                    guard let owner, let host, let id = host.connectionID else { return }
                    let root = owner.hostRoot
                    if point == nil {
                        guard root.presenterPointerOwner == id else { return }
                        root.presenterPointerOwner = nil
                    } else if root.presenterPointerOwner != id {
                        if root.presenterPointerOwner != nil {
                            root.publishParticipantPointer(nil, source: host, participant: root.presenterPointerID, label: "主持人")
                        }
                        root.presenterPointerOwner = id
                    }
                    root.publishParticipantPointer(point, source: host, participant: root.presenterPointerID, label: "主持人")
                }
                tools.onSnapshot = { [weak host] in host?.collaboration.updateSnapshot($0) }
                host.collaboration.consentChanged = { [weak self = owner] in self?.refreshHostToolPermissions() }
                host.extensions.registerOutbound(.qualityPreset)
                host.extensions.registerOutbound(.powerActionOutcome)
                host.extensions.registerLegacy(.controlStatus) { [weak self = owner, weak candidate] message in
                    guard let self, let candidate else { return }
                    try self.receiveControlStatusSubscription(message, peer: candidate)
                }
                host.startupDeadline.arm { [weak candidate, weak host] in
                    guard let candidate, let host, host.peer != nil else { return }
                    DiagnosticLog.shared.record(.startupTimedOut, role: .host, state: .failed,
                        values: [.statusCode: host.startupPhase.rawValue])
                    candidate.close("共享画面准备超过 30 秒未完成，重新建立会话", retryable: true)
                }
                host.usesRelayControl = relayed
                owner.controlTransportStatus = relayed ? "中继控制"
                    : dialledBack ? QuietDeskText.text("公网直连（回拨）") + " 控制" : (loopback ? "本机转接控制" : "直连控制")
                host.prepareCapture(after: root.effectsCleanupTask, and: root.hostCaptureCleanup) { [weak self = owner, weak candidate] host in
                    guard let self, let candidate else { return }
                    do {
                        if !applicationOnly && roomID == nil { self.installHostSessionEffects(for: candidate) }
                        host.startupPhase = .shareableContent
                        let content = try await Self.loadShareableContent()
                        guard !activeInputGate.snapshot().closed else { return }
                        host.startupPhase = .sessionPreparation
                        self.refreshDisplays()
                        let (display, snapshot) = try self.selectShareableDisplay(content.displays)
                        let preferredSettings = self.hostVideoBudget(self.settings)
                        let ownerChoseQuality = self.chosenSettings != nil
                        let settings = preferredSettings.legacyCompatible
                        // A display is a geometry reference only until an application has been selected.
                        if applicationOnly {
                            guard self.applicationCatalogAllowed(host), ScreenLockState.isUnlockedOnConsole else {
                                candidate.close("当前会话无法选择远程应用", retryable: false)
                                return
                            }
                        }
                        host.capturedDisplay = snapshot
                        self.connected = true
                        let accessibilityGranted = AXIsProcessTrusted()
                        self.recordAccessibility(accessibilityGranted)
                        host.updateControl(accessibilityGranted: accessibilityGranted, locallyAllowed: self.mayInjectInboundInput)
                        self.canControl = host.canControl
                        self.status = self.hostControlSharingStatus(
                            effectiveControl: self.canControl,
                            accessibilityGranted: accessibilityGranted
                        )
                        let picker = applicationOnly ? Hello.applicationPicker(
                            name: Host.current().localizedName ?? "Mac", settings: preferredSettings,
                            canControl: self.canControl, deviceID: self.trafficHistoryStore.localDeviceID,
                            relayDeviceID: platformRelayed ? relayRegistration?.deviceID
                                : (self.relayEnabled ? UUID(uuidString: self.relayDeviceID) : nil),
                            hevc: VideoEncoder.hardwareHEVCAvailable, hevc444: VideoEncoder.hardwareHEVC444Available) : nil
                        let capture = applicationOnly ? nil : ScreenStreamer.prepareCapture(display: display, settings: settings)
                        guard let width = picker?.width ?? capture?.width,
                              let height = picker?.height ?? capture?.height else { throw DeskError.invalid("画面尺寸无效") }
                        self.resolution = applicationOnly ? "" : "\(width) × \(height)"
                        let state = VideoStreamState(settings: settings, width: width, height: height)
                        self.activeVideoCodec = .h264
                        self.activeVideoChroma = .yuv420
                        self.activeVideoState = state
                        if !applicationOnly {
                            self.recordVideoConfiguration(state)
                            if roomID == nil { host.injector = InputInjector(displayID: display.displayID) }
                        }
                        self.syncHostInputGate(host)
                        host.deviceIdentityAdvertised = !applicationOnly && self.trafficHistoryStore.localDeviceID != nil
                        let streamer = ScreenStreamer(diagnostics: diagnostics, sharedCapture: applicationOnly ? nil : self.hostRoot.sharedHostCapture,
                            requiresOrganizationWatermark: host.organizationPolicy?.requireWatermark == true)
                        host.streamer = streamer
                        streamer.setRecordingRequested(host.tools?.recordingNotice != nil)
                        let idleSeconds = host.organizationPolicy?.dataRules?.idleLockSeconds ?? 0
                        let allowsSensitiveTraffic: (@Sendable () -> Bool)?
                        if idleSeconds > 0 {
                            allowsSensitiveTraffic = { activeInputGate.allowsManagedTraffic() }
                        } else {
                            allowsSensitiveTraffic = nil
                        }
                        let media = try MediaSession.host(control: candidate, key: key, port: listeningPort, settings: settings,
                                                          relayRouting: true, udpEnabled: self.hostParent == nil && (!relayed || !OutboundProxyRouting.required(.relay)),
                                                          applicationOnly: applicationOnly,
                                                          hostAllowsSensitiveTraffic: allowsSensitiveTraffic)
                        let tailnet = self.services.tailnet
                        let dialBackViewer = self.services.reverseDirectViewer
                        media.beforeHostDatagramBind = { begin in
                            // Inbound video keeps this port; a dial-back session this Mac started moves its video to TCP.
                            dialBackViewer.releaseDatagramPort(listeningPort) {
                                DispatchQueue.main.async { tailnet.afterSharingChanges(begin) }
                            }
                        }
                        media.onHostDatagramReadiness = { [weak self, weak host] listener, ready in
                            DispatchQueue.main.async {
                                guard let self, self.hostSession === host else { return }
                                tailnet.datagramReadiness(listener, ready: ready)
                                self.updateAccountHostDatagram(listener, ready: ready)
                            }
                        }
                        media.retireHostDatagramListener = { [weak self] listener in
                            DispatchQueue.main.async {
                                tailnet.retireDatagram(listener)
                                self?.updateAccountHostDatagram(listener, ready: false)
                            }
                        }
                        // Video may arrive through any node, also when control came directly.
                        media.onRelayMediaLink = { link in
                            for registration in relayRegistrations { registration.attachMediaLink(link) }
                        }
                        media.hostDatagramBinding = { endpoint in
                            for registration in relayRegistrations {
                                if let binding = registration.datagramBinding(for: endpoint) { return binding }
                            }
                            return nil
                        }
                        media.onPeerAssistCapability = { [weak media] endpoint, supported in
                            for registration in relayRegistrations {
                                registration.setPeerControlSupported(supported, for: endpoint) { [weak media] id, candidates in
                                    media?.sendPeerAssistCandidates(datagramID: id, candidates: candidates)
                                }
                            }
                        }
                        media.onPeerAssistCandidates = { id, candidates in
                            for registration in relayRegistrations {
                                registration.receiveDirectPeerCandidates(datagramID: id, candidates: candidates)
                            }
                        }
                        media.diagnostics = diagnostics
                        let fileTraffic = self.services.fileTransferTraffic
                        media.onVideoDeliveryDelay = { [weak mapping] delay in
                            mapping?.noteVideoDeliveryDelay(delay)
                            fileTraffic.noteVideoDeliveryDelay(delay)
                        }
                        media.onVideoSendBacklog = { [weak streamer] limited in streamer?.setVideoSendBacklogLimited(limited) }
                        media.hasRecentMappedPayload = { [weak mapping] in mapping?.hasRecentPayload == true }
                        streamer.onFrameCreditWait = { [weak media] in media?.recordFrameCreditWait() }
                        if idleSeconds > 0, let credential = host.authenticatedCredentialID {
                            activeInputGate.armIdleLock(seconds: idleSeconds)
                            self.watchManagedIdleLock(host, peer: candidate, credential: credential)
                        }
                        host.media = media
                        channel.configureMedia { [weak media] in media?.receive($0) ?? false }
                        channel.configureReliableData { [weak media] in media?.sendReliableData($0) }
                        media.onReliableData = { [weak candidate] message in
                            guard activeInputGate.allowsManagedTraffic() else { return }
                            do { _ = try channel.receive(message) }
                            catch { candidate?.close(error.localizedDescription) }
                        }
                        media.onInteractiveInput = { input in
                            guard let permission = activeInputGate.authorizeInput(epoch: input.managedInputEpoch, applicationEpoch: input.applicationEpoch) else { return }
                            if immediateInputs.enqueueDatagram(input, permission: permission) {
                                immediateInputs.scheduleFlush(on: inputQueue) { _ = flushImmediateInputsOnInputQueue() }
                            }
                        }
                        media.reliableInputReceiver = reliableInputs
                        media.onReliableInput = { input in
                            let permission = activeInputGate.authorizeInput(epoch: input.managedInputEpoch, applicationEpoch: input.applicationEpoch)
                            guard immediateInputs.enqueue(input, permission: permission, resume: {}) else { return }
                            scheduleImmediateInputs()
                        }
                        media.onReceiveFrameWindow = { [weak streamer] limit in streamer?.setReceiverFrameWindow(limit) }
                        media.onPrepareRecovery = { [weak self, weak streamer, weak host, weak candidate] completion in
                            Task { @MainActor in
                                if let startup = host?.captureTask { await startup.value }
                                guard let self, let streamer, let host, let candidate,
                                      self.hostSession === host, self.peer === candidate else { completion(false); return }
                                streamer.prepareMediaRecovery(completion: completion)
                            }
                        }
                        media.onPrepareStream = { [weak self, weak streamer, weak host, weak candidate] stream, completion in
                            Task { @MainActor in
                                guard let host else { completion(false); return }
                                let canvasConfiguration = host.collaboration.hostCanvasConfiguration
                                if let startup = host.captureTask { await startup.value }
                                guard let self, let streamer, let candidate,
                                      host.collaboration.hostCanvasConfiguration == canvasConfiguration,
                                      self.hostSession === host, self.peer === candidate else { completion(false); return }
                                streamer.prepareMediaRecovery { [weak self, weak host, weak candidate] ready in
                                    guard ready else { completion(false); return }
                                    DispatchQueue.main.async {
                                        guard let self, let host, let candidate, self.hostSession === host,
                                              self.peer === candidate,
                                              host.collaboration.hostCanvasConfiguration == canvasConfiguration else { completion(false); return }
                                        host.mediaPrepared = true
                                        if let state = self.activeVideoState {
                                            host.collaboration.prepareHostBinding(state, stream: stream)
                                        }
                                        if host.cursorSubscribed {
                                            guard let included = streamer.currentCursorIncluded else { completion(false); return }
                                            do {
                                                candidate.send(try CursorControl(.binding, cursorID: host.cursorID,
                                                    epoch: host.cursorEpoch, enabled: !included, stream: stream).message())
                                            } catch { candidate.close(error.localizedDescription); completion(false); return }
                                        }
                                        completion(true)
                                    }
                                }
                            }
                        }
                        media.onHostStreamPrepared = { [weak self, weak host, weak candidate] stream in
                            DispatchQueue.main.async {
                                guard let self, let host, let candidate, self.hostSession === host, self.peer === candidate,
                                      host.collaboration.commitHostBinding(stream: stream) else { return }
                                if host.applications.awaitingBinding {
                                    host.applications.awaitingBinding = false
                                    self.syncHostInputGate(host)
                                }
                                self.sendHostCollaborationCanvas(host, to: candidate)
                            }
                        }
                        media.onProduceRecoveryFrame = { [weak streamer] in streamer?.produceMediaRecoveryFrame() }
                        if !applicationOnly, roomID == nil {
                            media.onScrollPatchesNegotiated = { [weak streamer] in streamer?.enableScrollPatches() }
                            media.onReferencesNegotiated = { [weak streamer] in streamer?.enableReferenceRefresh() }
                            media.onDecodedReference = { [weak streamer] in streamer?.confirmDecodedReference($0) }
                            media.onRefreshReference = { [weak streamer] submitted in
                                guard let streamer else { submitted(nil); return }
                                streamer.refreshFromReference(submitted)
                            }
                        }
                        media.onResumeFrames = { [weak streamer] in streamer?.resumeMediaFrames() }
                        media.onAcknowledged = { [weak streamer] in streamer?.acknowledge($0) }
                        streamer.onEncodeDuration = { [weak media] seconds in
                            media?.recordComputeTiming(encodeMilliseconds: seconds * 1000)
                        }
                        media.onBytes = { channel.recordBytes($0) }
                        media.onFrameSent = { channel.recordFrame() }
                        media.onState = { [weak self, weak host] value in
                            DispatchQueue.main.async {
                                guard let self, let host, self.hostSession === host else { return }
                                self.setMediaRoute(Self.mediaRouteLabel(value, relayed: host.usesRelayControl, dialBack: dialledBack))
                                self.recordMediaRoute(value, role: .host, relayed: host.usesRelayControl, dialBack: dialledBack)
                            }
                        }
                        media.start()
                        let initialDisplays = self.hostRemoteDisplays(selectedID: snapshot.id, fallbackSnapshot: snapshot)
                        host.lastSentDisplays = initialDisplays
                        var announcement = picker ?? Hello(name: Host.current().localizedName ?? "家里 Mac",
                            width: width, height: height, settings: settings, canControl: self.canControl,
                            inputActions: roomID == nil ? true : nil, clipboardSync: roomID == nil ? true : nil,
                            preferredSettings: preferredSettings.extendedCompatible, deviceID: self.trafficHistoryStore.localDeviceID,
                            deviceIdentityExchange: host.deviceIdentityAdvertised ? true : nil,
                            highRefreshVideoSettings: true, preferredHighRefreshSettings: preferredSettings.highRefreshCompatible,
                            sessionEffects: roomID == nil ? true : nil, sessionPause: true, mediaTransportV1: true, independentCursorV1: true,
                            relayTransportV1: true, relayDeviceID: platformRelayed ? relayRegistration?.deviceID
                                : (self.relayEnabled ? UUID(uuidString: self.relayDeviceID) : nil),
                            sessionLockV1: true,
                            adaptiveVideoV1: true, sessionUnlockV1: roomID == nil && !self.hostRoot.managedMac.recoveryEnabled, screenLocked: ScreenLockState.isLockedOnConsole,
                            higherFrameRateVideoV1: true, preferredHigherFrameRateSettings: preferredSettings,
                            displayDimmingV1: true, builtInDisplayDimmable: host.effects?.canDimBuiltInDisplay == true,
                            sessionTerminationV1: true, desktopActionsV1: roomID == nil ? true : nil,
                            hevcVideoV1: VideoEncoder.hardwareHEVCAvailable ? true : nil,
                            initialStreamNegotiationV1: true,
                            hevc444VideoV1: VideoEncoder.hardwareHEVC444Available ? true : nil,
                            displaySwitchingV1: roomID == nil ? true : nil, displayWindowsV1: roomID == nil ? true : nil,
                            displays: initialDisplays.isEmpty ? nil : initialDisplays,
                            selectedDisplayID: initialDisplays.isEmpty ? nil : snapshot.id,
                            remoteAudioV1: roomID == nil ? true : nil,
                            relativeMouseV1: true,
                            trackpadGesturesV1: true,
                            initialCursorNegotiationV1: true,
                            qualityProbeV1: true,
                            typeTextV1: roomID == nil ? true : nil,
                            automaticDefaultQualityV1: ownerChoseQuality ? nil : true,
                            videoViewportV1: true,
                            hostUpdateRestartV1: true,
                            relayNodeDigests: self.relayEnabled ? Array(self.relayNodes
                                .compactMap { try? RelayEndpoint(address: $0) }
                                .prefix(RelayNodeNaming.maximumNodeDigests).map(RelayNodeNaming.endpointDigest)) : nil,
                            showDesktopV1: true, lockScreenActionV1: true,
                            restartSystemV1: true, shutDownSystemV1: true,
                            hostPlatform: "macos",
                            organizationWatermark: host.organizationPolicy?.requireWatermark == true ? true : nil,
                            main10EncodeColorV1: streamer.allowsMain10PQ ? .main10PQ : nil,
                            inputOnlyV1: roomID == nil ? true : nil)
                        announcement.presentationV1 = roomID == nil ? nil : true
                        announcement.applicationInputActionsV1 = roomID == nil ? true : nil
                        announcement.subMegabitVideoV1 = true
                        let hello = try announcement.announceCapabilities()
                        self.refreshHostToolPermissions()
                        host.extensions.beginHost(advertised: hello.advertised,
                            limitingTo: LoginWindowHost.active ? LoginWindowHost.capabilities : host.applications.allowedCapabilities)
                        candidate.send(hello.message)
                        self.hostRoot.publishInboundSessions()
                        candidate.setVideoPacing(VideoSendPacing(settings: settings))
                        // A legacy viewer may never subscribe. Its first validated frame acknowledgement
                        // establishes readiness after any ordered quality-probe request.
                        var acknowledgedInitialFrame = false
                        channel.configureAcknowledgement { [weak self, weak candidate, weak streamer] sequence in
                            streamer?.acknowledge(sequence)
                            guard !acknowledgedInitialFrame else { return }
                            acknowledgedInitialFrame = true
                            DispatchQueue.main.async {
                                guard let self, let candidate, self.peer === candidate else { return }
                                self.markHostUpdateCheckReady()
                            }
                        }
                        streamer.onFrame = { [weak media] packet in
                            if roomID == nil || !activeInputGate.snapshot().closed { media?.sendVideo(packet) }
                        }
                        streamer.onDiagnosticError = { [weak self, weak candidate, weak host] error in
                            DispatchQueue.main.async {
                                guard let self, let candidate, let host, self.peer === candidate, self.hostSession === host else { return }
                                self.recordDiagnosticFailure(.captureFailed, error: error)
                            }
                        }
                        streamer.onError = { [weak self, weak candidate, weak host] message in
                            DispatchQueue.main.async {
                                guard let self, let candidate, let host,
                                      self.peer === candidate, self.hostSession === host else { return }
                                if host.applications.scoped {
                                    self.closeHostSession(host, reason: "应用窗口采集已结束", notify: true)
                                    return
                                }
                                // A capture that dies while the control connection stays up leaves a live session with
                                // a frozen picture. Closing it lets the viewer reconnect instead of waiting forever.
                                self.recordDisconnect(message)
                                candidate.close(message, retryable: true)
                            }
                        }
                        streamer.onUserStop = { [weak self, weak candidate, weak host] in
                            DispatchQueue.main.async {
                                guard let self, let candidate, let host, self.peer === candidate, self.hostSession === host else { return }
                                self.recordDisconnect("用户从系统停止了屏幕共享")
                                self.stop()
                            }
                        }
                        guard let capture, !applicationOnly else {
                            host.applications.waitForSelection { [weak self, weak host] in
                                guard let self, let host, self.hostSession === host else { return }
                                self.closeHostSession(host, reason: "选择应用超时", notify: true)
                            }
                            return
                        }
                        let remoteTrafficAddress = (try? TrafficEndpoint(remoteEndpoint: connection.endpoint, listeningPort: listeningPort))?.address
                        let initialSettingsGrace: Duration = if host.usesRelayControl || loopback {
                            .milliseconds(750)
                        } else if let remoteTrafficAddress, !MediaQualityPolicy.isLikelyLocalHost(remoteTrafficAddress) {
                            .milliseconds(450)
                        } else {
                            .milliseconds(250)
                        }
                        let negotiatedInitial = await host.awaitInitialSettings(grace: initialSettingsGrace)
                        defer {
                            if let request = negotiatedInitial, host.settingsRequestID == request.id {
                                host.settingsRequestID = nil
                            }
                        }
                        guard !activeInputGate.snapshot().closed else { return }
                        var activeCapture = capture
                        var activeCodec: VideoCodec = .h264
                        var activeChroma: VideoChromaSubsampling = .yuv420
                        var initialIncludesCursor = true
                        if let request = negotiatedInitial {
                            activeCodec = request.codec == .hevc && VideoEncoder.hardwareHEVCAvailable ? .hevc : .h264
                            activeChroma = activeCodec == .hevc
                                && request.chromaSubsampling == .yuv444
                                && VideoEncoder.hardwareHEVC444Available ? .yuv444 : .yuv420
                            if request.settings != settings || request.viewport != nil {
                                activeCapture = ScreenStreamer.prepareCapture(display: display, settings: request.settings,
                                                                             viewport: request.viewport)
                            }
                            if let wantIndependent = request.independentCursor {
                                if !wantIndependent, let error = host.effects?.setIndependentCursor(false) {
                                    candidate.close("本机光标恢复失败，正在结束共享：\(error)", retryable: true)
                                    return
                                }
                                initialIncludesCursor = !wantIndependent
                            }
                        }
                        try await streamer.start(activeCapture, codec: activeCodec,
                                                 chromaSubsampling: activeChroma,
                                                 includesCursor: initialIncludesCursor,
                                                 main10PQ: negotiatedInitial?.main10DecodeColorV1 == .main10PQ)
                        guard !activeInputGate.snapshot().closed else { return }
                        if let request = negotiatedInitial {
                            host.videoViewport = request.viewport
                            if let cursorReqID = request.cursorRequestID, request.independentCursor != nil {
                                let actualIncluded = streamer.currentCursorIncluded ?? initialIncludesCursor
                                host.cursorEnabled = !actualIncluded
                                if let error = host.effects?.setIndependentCursor(host.cursorEnabled), !host.cursorEnabled {
                                    await streamer.stop()
                                    candidate.close("本机光标恢复失败，正在结束共享：\(error)", retryable: true)
                                    return
                                }
                                let cursorReason: CursorControl.Reason? = host.paused ? .waitingForResume : nil
                                host.cursorEpoch = 1
                                host.cursorSubscribed = true
                                host.cursorShapeRevision = 0
                                host.cursorPositionSequence = 0
                                candidate.send(try CursorControl(.status, requestID: cursorReqID, cursorID: host.cursorID,
                                    epoch: host.cursorEpoch, enabled: host.cursorEnabled, reason: cursorReason).message())
                                self.startHostCursorSampler(host, peer: candidate)
                            }
                            let updatedState = VideoStreamState(settings: request.settings,
                                                                width: activeCapture.width,
                                                                height: activeCapture.height)
                            if host.settingsRequestID == request.id { host.settingsRequestID = nil }
                            if updatedState != state || streamer.videoCodec != .h264 || streamer.videoChromaSubsampling != .yuv420 {
                                self.activeVideoState = updatedState
                                self.activeVideoCodec = streamer.videoCodec
                                self.activeVideoChroma = streamer.videoChromaSubsampling
                                self.resolution = "\(updatedState.width) × \(updatedState.height)"
                                self.recordVideoConfiguration(updatedState)
                                self.videoSettingsStatus = "控制端已调整：\(updatedState.settings.summary)" + self.activeVideoFormatSuffix
                                candidate.setVideoPacing(VideoSendPacing(settings: updatedState.settings))
                                media.updateSettings(updatedState.settings, restartsStream: false)
                            }
                            candidate.send(try Wire.json(.streamSettingsResult, StreamSettingsResult(
                                id: request.id,
                                state: updatedState,
                                error: nil,
                                codec: request.codec == nil ? nil : streamer.videoCodec,
                                chromaSubsampling: request.chromaSubsampling == nil ? nil : streamer.videoChromaSubsampling,
                                restartsStream: false
                            )))
                        }
                        DiagnosticLog.shared.record(.captureStarted, role: .host, state: .ready,
                            values: [.width: activeCapture.width, .height: activeCapture.height,
                                     .pixelWidth: activeCapture.sourceWidth, .pixelHeight: activeCapture.sourceHeight,
                                     .logicalWidth: Int(snapshot.bounds.width), .logicalHeight: Int(snapshot.bounds.height)])
                    } catch {
                        guard !activeInputGate.snapshot().closed else { return }
                        self.recordDiagnosticFailure(.captureFailed, error: error)
                        if !applicationOnly, host.capturedDisplay == nil, self.hostParent == nil, self.inboundControl.count == 1 { self.restartHostAfterFailure("共享准备失败：\(error.localizedDescription)") }
                        else { candidate.close(error.localizedDescription, retryable: true) }
                    }
                }
            }
        }
        candidate.onMessageHandled = { [weak self, weak candidate] message, resume in
            if !activeInputGate.allowsManagedTraffic(), message.kind != .mediaControl,
               message.kind != .mediaFeedback, message.kind != .acknowledgement,
               message.kind != .controlStatus, message.kind != .sessionTermination, message.kind != .sessionPauseRequest {
                resume()
                return
            }
            do {
                if try channel.receive(message) { resume(); return }
            } catch { candidate?.close(error.localizedDescription); resume(); return }
            let sourceSwitch: (RemoteInput, SessionPermissionTicket?)?
            if message.kind == .input {
                let decodedInput: RemoteInput
                do {
                    decodedInput = try Wire.readJSON(RemoteInput.self, message.payload)
                    try decodedInput.validate()
                } catch {
                    inputQueue.async {
                        _ = flushImmediateInputsOnInputQueue()
                        DispatchQueue.main.async {
                            defer { resume() }
                            guard let root = self, let candidate, root.generation == token, root.active, let self = root.inboundOwner(for: candidate, id: id) else { return }
                            self.recordDiagnosticFailure(.connectionFailed, error: error)
                            candidate.close(error.localizedDescription)
                        }
                    }
                    return
                }
                if decodedInput.reliableSequence != nil, decodedInput.kind != .switchInputSource {
                    var scheduleFlush = false
                    reliableInputs.accept(decodedInput) { input in
                        let permission = activeInputGate.authorizeInput(epoch: input.managedInputEpoch, applicationEpoch: input.applicationEpoch)
                        if immediateInputs.enqueue(input, permission: permission, resume: {}) { scheduleFlush = true }
                    }
                    if scheduleFlush {
                        scheduleImmediateInputs()
                    }
                    resume()
                    return
                }
                let permission = activeInputGate.authorizeInput(epoch: decodedInput.managedInputEpoch, applicationEpoch: decodedInput.applicationEpoch)
                if decodedInput.kind != .switchInputSource {
                    if immediateInputs.enqueue(decodedInput, permission: permission, resume: resume) {
                        scheduleImmediateInputs()
                    }
                    return
                }
                sourceSwitch = (decodedInput, permission)
            } else {
                sourceSwitch = nil
            }
            inputQueue.async {
                let flushed = flushImmediateInputsOnInputQueue()
                Task { @MainActor in
                    defer { resume() }
                    guard flushed else { return }
                    guard let root = self, let candidate, root.generation == token, root.active, let self = root.inboundOwner(for: candidate, id: id) else { return }
                    guard !activeInputGate.snapshot().closed else { return }
                    guard self.connected else {
                        if message.kind != .releaseInput { candidate.close("屏幕共享尚未就绪", retryable: true) }
                        return
                    }
                    do {
                        if let (input, permission) = sourceSwitch {
                            let host = self.hostSession
                            if let feedback = try await host.switchInputSource(input, permission: permission, applicationAllowed: {
                                self.applicationAccess(host, control: true)
                            }) {
                                candidate.send(try Wire.json(.inputStatus, feedback))
                            }
                        } else if activeInputGate.allowsManagedTraffic() || message.kind == .controlStatus || message.kind == .sessionTermination {
                            try self.handleHost(message, peer: candidate)
                        } else if message.kind == .sessionPauseRequest {
                            let request = try Wire.readJSON(SessionPauseRequest.self, message.payload)
                            candidate.send(try Wire.json(.sessionPauseResult, SessionPauseResult(id: request.id,
                                paused: self.hostSession.paused, error: "该空闲会话已锁定，请在组织控制台重新验证")))
                        }
                        if self.peer === candidate, message.kind != .capabilityOffer { self.markHostUpdateCheckReady() }
                    } catch {
                        self.recordDiagnosticFailure(.connectionFailed, error: error)
                        candidate.close(error.localizedDescription)
                    }
                }
            }
        }
        candidate.onClose = { [weak self, weak candidate] reason in
            activeInputGate.close()
            reservation.transportClosed()
            history.requestFlush()
            DispatchQueue.main.async {
                guard let self else { return }
                self.pending.removeValue(forKey: id)
                self.finishConnectionApproval(id: id, allowed: false)
                self.finishPresentationApproval(id, allow: false)
                self.finishAccountApproval(id: id, allowed: false)
                if let candidate, self.generation == token, let owner = self.inboundOwner(for: candidate, id: id) {
                    owner.recordDisconnect(reason)
                    owner.clearSession()
                    owner.status = owner.active ? "等待重新连接 · \(reason)" : "共享已停止"
                }
            }
        }
        candidate.onTraffic = { channel.recordBytes($0) }
        candidate.start()
    }

    private func startScreenWallCapture(_ host: HostSession, candidate: Peer, channel: SessionDataChannel, relayID: UUID?) {
        host.prepareCapture(after: hostRoot.effectsCleanupTask, and: hostRoot.hostCaptureCleanup) { [weak self, weak candidate] host in
            guard let self, let candidate else { return }
            do {
                let content = try await Self.loadShareableContent()
                guard self.hostSession === host, !host.inputGate.snapshot().closed,
                      ScreenLockState.isUnlockedOnConsole else {
                    candidate.closeAfterSessionTermination(notify: true, screenWallFailure: .approvalExpired)
                    return
                }
                let (display, snapshot) = try self.selectShareableDisplay(content.displays)
                let settings = ScreenWallStream.settings
                let plan = ScreenStreamer.prepareCapture(display: display, settings: settings)
                let watermark = host.organizationPolicy?.requireWatermark == true
                let streamer = ScreenStreamer(requiresOrganizationWatermark: watermark, allowsStaticRefinement: false)
                host.streamer = streamer
                host.capturedDisplay = snapshot
                channel.configureAcknowledgement { [weak streamer] in streamer?.acknowledge($0) }
                streamer.onFrame = { [weak candidate] packet in
                    guard let candidate else { return }
                    do {
                        let payload = try packet.encode()
                        guard payload.count <= ScreenWallStream.maximumPacketBytes else {
                            candidate.closeAfterSessionTermination(notify: true, screenWallFailure: .frameTooLarge)
                            return
                        }
                        candidate.send(Message(.video, payload))
                    } catch { candidate.closeAfterSessionTermination(notify: true, screenWallFailure: .captureUnavailable) }
                }
                streamer.onError = { [weak candidate] _ in
                    candidate?.closeAfterSessionTermination(notify: true, screenWallFailure: .captureUnavailable)
                }
                streamer.onUserStop = { [weak candidate] in candidate?.closeAfterSessionTermination(notify: true) }
                candidate.setVideoPacing(ScreenWallStream.pacing)
                let hello = Hello(name: Host.current().localizedName ?? "Mac", width: plan.width, height: plan.height,
                    settings: settings, canControl: false, inputActions: nil, clipboardSync: nil, liveSettings: nil,
                    controlStatusUpdates: nil, extendedVideoSettings: nil, relayDeviceID: relayID,
                    organizationWatermark: watermark ? true : nil)
                candidate.send(try Wire.json(.hello, hello))
                try await streamer.start(plan)
                guard self.hostSession === host else { return }
                self.connected = true
                self.status = "正在共享屏幕墙 · 仅观看"
            } catch { candidate.closeAfterSessionTermination(notify: true, screenWallFailure: .captureUnavailable) }
        }
    }

    func connect() {
        connect(savedRelayRoute: nil)
    }

    private func accountDestination(_ address: AccountAddress, recordID: UUID?, savesRecord: Bool,
                                    allowsID: Bool = false) throws -> AccountLaunchTarget {
        guard let state = services.account.snapshot, state.phase == .loggedIn, let account = state.account else {
            throw DeskError.invalid("请先登录 QuietDesk 账号")
        }
        let peer = state.devices.first(where: { !$0.isSelf && $0.nid == address.nid })
        if peer == nil {
            guard allowsID else { throw DeskError.invalid("通过设备 ID 建立的桌面会话无法使用此功能") }
            guard state.server.features.idConnect else { throw DeskError.invalid("账号服务未开放 ID 连接") }
        }
        if let peer, peer.status != .connectable {
            throw DeskError.invalid("无法连接「\(peer.name)」：\(peer.status.connectionMessage)")
        }
        return AccountLaunchTarget(peer: peer, nid: address.nid, accountID: account.id, installationID: state.device.uuid,
                                   serverURL: state.server.url, recordID: recordID, savesRecord: savesRecord, discoversByID: allowsID)
    }

    /// Resolve the identity before requiring any saved or manually entered legacy credential.
    private func formTarget(savedRelayRoute: RelayConnectionInfo? = nil) throws -> SessionDestination {
        if let address = try AccountAddress.parsed(self.address.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return .account(try accountDestination(address, recordID: selectedConnectionID, savesRecord: true, allowsID: true))
        }
        return .legacy(try formLegacyTarget(hubConnectionDraft, savedRelayRoute: savedRelayRoute))
    }

    private func formLegacyTarget(_ draft: ConnectionEntryDraft, savedRelayRoute: RelayConnectionInfo? = nil,
                                  useExactNode: Bool = false) throws -> Target {
        let enteredAddress = draft.address.trimmingCharacters(in: .whitespacesAndNewlines)
        let strategy = savedRelayRoute?.strategy ?? (relayEnabled ? draft.strategy : .direct)
        let tailnet = strategy == .relay ? nil : try TailnetAddress.parsed(enteredAddress)
        let tailnetHost = tailnet?.host
        if tailnetHost != nil, strategy != .direct {
            throw DeskError.invalid("Tailscale 连接请在连接方式中选择地址直连")
        }
        let routes: [RelayRoute]
        if let savedRelayRoute {
            guard relayEnabled else { throw DeskError.invalid("此记录需要中继，请先在中继设置中启用服务") }
            let saved = connections.first { $0.id == draft.recordID }
            if useExactNode {
                let selectedNode = savedRelayRoute.endpoint
                guard relayNodes.contains(selectedNode.address) else { throw DeskError.invalid("此节点已从中继设置中移除") }
                let required = saved?.relay?.endpoint == selectedNode ? saved?.accountRelayID : nil
                guard let credentials = try relayCredentials(for: selectedNode, requiring: required) else {
                    throw DeskError.invalid("此中继节点尚未保存接入码，请打开中继设置")
                }
                routes = [RelayRoute(info: savedRelayRoute, credentials: credentials)]
            } else {
                routes = try relayRoutes(deviceID: savedRelayRoute.deviceID, strategy: savedRelayRoute.strategy,
                                         preferred: savedRelayRoute.endpoint, requiring: saved?.accountRelayID)
            }
        } else if relayEnabled, draft.strategy != .direct {
            guard let id = UUID(uuidString: draft.deviceID.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                throw DeskError.invalid("请填写被控端显示的完整中继设备标识")
            }
            routes = try relayRoutes(deviceID: id, strategy: draft.strategy, preferred: nil)
        } else { routes = [] }
        let relay = routes.first?.info
        let address = relay?.strategy == .relay ? "" : tailnetHost.map(TailnetAddress.canonicalAddress(for:)) ?? enteredAddress
        guard (!address.isEmpty || relay != nil), !address.contains("://"), !address.contains("/") else {
            throw DeskError.invalid("请输入域名或 IP，端口填在单独的端口栏")
        }
        let key = try PairingKey(code: draft.code)
        let port: NWEndpoint.Port
        if address.isEmpty { port = 5908 } else { port = try validPort(draft.port) }
        let record = tailnetHost == nil
            ? ConnectionStore.matching(connections, address: address, port: port.rawValue, preferredID: draft.recordID, relay: relay)
            : connections.first { $0.id == draft.recordID && $0.relay == nil && $0.matches(address: address, port: port.rawValue) }
        let endpoint: TrafficEndpoint
        if address.isEmpty, let relay { endpoint = try TrafficEndpoint(address: relay.endpoint.host, port: relay.endpoint.port) }
        else { endpoint = try TrafficEndpoint(address: tailnetHost ?? address, port: port.rawValue) }
        var target = Target(address: address, port: port.rawValue, key: key, recordID: record?.id,
                            trafficEndpoint: endpoint, tailnetHost: tailnetHost,
                            preferredTailnetSource: tailnet?.explicitSource ?? (tailnetHost == nil ? nil : record?.tailnetSource),
                            preferredTailnetControlURL: tailnet?.explicitSource == nil && tailnetHost != nil ? record?.tailnetControlURL : nil,
                            relay: relay, relayAccessKey: routes.first?.credentials.accessKey,
                            relayCertificate: routes.first?.credentials.certificate, relayLeafPin: routes.first?.credentials.leafPin,
                            accountRelayID: routes.first?.credentials.accountRelayID)
        target.relayRoutes = routes
        if !routes.isEmpty { target.relayRouteRevision = services.relayRouteRevision }
        if tailnetHost != nil, record?.id == draft.recordID { target.expectedSavedHostID = record?.deviceID }
        return target
    }

    var currentMappingRecordID: UUID? {
        guard connected, activeRouteBenchmarkOverride == nil else { return nil }
        return viewerSession.mappingRecordID ?? accountAttempt?.destination.peer?.uuid ?? currentRecordID
    }

    func hasConnectedDesktopSession(for recordID: UUID) -> Bool {
        guard let group = portMappingMachineGroups().first(where: { $0.contains(recordID: recordID) }) else { return false }
        return desktopSessions(forMachine: group).contains { $0.currentMappingRecordID == recordID }
    }

    func portMappingRecord(for peer: AccountPeerState) -> ConnectionRecord? {
        let address = "qd:\(peer.nid)"
        return portMappingMachineGroups().lazy.flatMap(\.routes).first { $0.address == address }
    }

    func portMappingMachineGroups() -> [RemoteMachineGroup] {
        let accountRecords: [ConnectionRecord]
        if let state = services.account.snapshot, state.phase == .loggedIn {
            accountRecords = state.devices.compactMap { peer in
                let address = "qd:\(peer.nid)"
                guard !peer.isSelf, peer.status == .connectable,
                      !connections.contains(where: { $0.address == address }) else { return nil }
                return ConnectionRecord(id: peer.uuid, address: address, port: 5908, name: peer.name,
                    lastConnected: .distantPast, deviceID: services.nativeID(forAccountPeer: peer.uuid) ?? peer.uuid)
            }
        } else { accountRecords = [] }
        if let cachedPortMappingMachines, accountRecords == previousAccountMappingRecords { return cachedPortMappingMachines }
        var digests: [UUID: Data] = [:]
        var canCache = true
        for record in connections {
            do {
                if let key = try KeyStore.load(account: "remote." + record.id.uuidString) {
                    digests[record.id] = Data(SHA256.hash(data: key.data))
                }
            } catch { canCache = false }
        }
        let groups = PortMappingMachineResolver.group(records: connections + accountRecords, pairingIdentities: digests)
        if canCache {
            cachedPortMappingMachines = groups
            previousAccountMappingRecords = accountRecords
        }
        return groups
    }

    func machineGroup(for rule: PortMappingRule, in snapshot: [RemoteMachineGroup]? = nil) -> RemoteMachineGroup? {
        let groups = snapshot ?? portMappingMachineGroups()
        if let group = groups.first(where: { $0.contains(recordID: rule.deviceID) }) {
            guard let expected = rule.hostDeviceID, let actual = group.hostDeviceID else { return group }
            return expected == actual ? group : nil
        }
        guard let host = rule.hostDeviceID else { return nil }
        return groups.first { $0.hostDeviceID == host }
    }

    private func desktopSessions(forMachine group: RemoteMachineGroup) -> [DeskModel] {
        services.allModels.filter { model in
            guard model.mode == .viewer, model.connected, model.activeRouteBenchmarkOverride == nil else { return false }
            if let account = model.accountAttempt?.destination {
                return group.routes.contains { $0.address == account.address || $0.id == account.recordID }
            }
            if let expected = group.hostDeviceID, let actual = model.viewerSession.mappingHostDeviceID {
                return expected == actual
            }
            return model.currentMappingRecordID.map(group.contains(recordID:)) ?? false
        }
    }

    func connectedDesktopSession(forMachine group: RemoteMachineGroup) -> DeskModel? {
        desktopSessions(forMachine: group).first
    }

    func hasConnectedDesktopSession(forMachine group: RemoteMachineGroup) -> Bool {
        connectedDesktopSession(forMachine: group) != nil
    }

    var preferredMappingRecordID: UUID? {
        currentMappingRecordID
            ?? services.allModels.lazy.compactMap(\.currentMappingRecordID).first
    }

    func reloadSavedConnections() {
        connections = ConnectionStore.load()
        if connected { reloadDeviceKeyboardPreset() }
        if let selectedConnectionID, !connections.contains(where: { $0.id == selectedConnectionID }) {
            self.selectedConnectionID = nil
        }
    }

    func clearConnectionError() {
        connectionError = nil
    }

    var hubConnectionDraft: ConnectionEntryDraft {
        get {
            ConnectionEntryDraft(
                address: address, port: port, code: viewerCode, strategy: relayStrategy,
                deviceID: targetRelayDeviceID, recordID: selectedConnectionID
            )
        }
        set {
            address = newValue.address
            port = newValue.port
            viewerCode = newValue.code
            relayStrategy = newValue.strategy
            targetRelayDeviceID = newValue.deviceID
            selectedConnectionID = newValue.recordID
        }
    }

    var canRetryLastSessionLaunch: Bool {
        mode == .viewer && lastSessionLaunch != nil && !active && !working && !reconnecting
    }

    var sessionTargetIdentity: RemoteSessionTargetIdentity {
        if let accountAttempt {
            return accountAttempt.destination.identity
        }
        if let target {
            return RemoteSessionTargetIdentity(
                recordID: currentRecordID ?? target.recordID,
                address: target.address,
                port: target.port,
                relayDeviceID: target.relay?.deviceID
            )
        }
        if let launch = lastSessionLaunch {
            return launch.identity
        }
        let parsedPort = UInt16(port.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 5908
        let relayUUID = UUID(uuidString: targetRelayDeviceID.trimmingCharacters(in: .whitespacesAndNewlines))
        return RemoteSessionTargetIdentity(
            recordID: selectedConnectionID,
            address: address,
            port: parsedPort,
            relayDeviceID: relayUUID
        )
    }

    var sessionEndpointSubtitle: String {
        if let attempt = accountAttempt {
            return attempt.label.isEmpty ? attempt.destination.address : "\(attempt.destination.address) · \(attempt.label)"
        }
        if let target {
            if !target.address.isEmpty {
                return "\(target.address):\(target.port)"
            }
            if let relay = target.relay {
                return "中继 \(relayNodeDisplayName(relay.endpoint.address)) · \(relay.deviceID.uuidString.prefix(8).lowercased())…"
            }
        }
        if let launch = lastSessionLaunch {
            if case .account(let account) = launch.destination { return account.address }
            if let item = launch.target, !item.address.isEmpty {
                return "\(item.address):\(item.port)"
            }
            if let relay = launch.target?.relay {
                return "中继 \(relayNodeDisplayName(relay.endpoint.address)) · \(relay.deviceID.uuidString.prefix(8).lowercased())…"
            }
        }
        let cleanAddress = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanAddress.isEmpty {
            return "\(cleanAddress):\(port)"
        }
        let cleanRelay = targetRelayDeviceID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanRelay.isEmpty {
            return "设备 \(cleanRelay.prefix(8).lowercased())…"
        }
        return "远端 Mac"
    }

    var sessionWindowTitle: String {
        if let attempt = accountAttempt, remoteName.isEmpty { return attempt.destination.name }
        let recordID = currentRecordID ?? target?.recordID ?? lastSessionLaunch?.target?.recordID
        let record = recordID.flatMap { id in connections.first { $0.id == id } }
        if let customName = record?.customName { return customName }
        if !remoteName.isEmpty { return remoteName }
        if let record {
            return ConnectionEntryPresentation.title(record)
        }
        let cleanAddress = (target?.address ?? lastSessionLaunch?.target?.address ?? address)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanAddress.isEmpty { return cleanAddress }
        return "远端 Mac"
    }

    var activeSessionSummary: ActiveRemoteSessionSummary {
        let statusText: String
        if connected {
            var details: [String] = []
            if !mediaTransportStatus.isEmpty { details.append(mediaTransportStatus) }
            if !metrics.latency.isEmpty, metrics.latency != "— ms" { details.append(metrics.latency) }
            if !metrics.frameRate.isEmpty { details.append(metrics.frameRate) }
            statusText = details.isEmpty ? "已连接" : details.joined(separator: " · ")
        } else if reconnecting {
            statusText = sessionPaused ? "空闲暂停 · 待返回重连" : status
        } else if working {
            statusText = status
        } else {
            statusText = connectionFailure ?? status
        }
        return ActiveRemoteSessionSummary(
            id: sessionID,
            target: sessionTargetIdentity,
            title: sessionWindowTitle,
            endpointLabel: sessionEndpointSubtitle,
            statusLabel: statusText,
            connected: connected,
            reconnecting: reconnecting,
            working: working
        )
    }

    /// An explicitly saved endpoint may be paired for forwarding before its first desktop session.
    func savePortMappingDevice() throws -> UUID {
        guard mode == .viewer else { throw DeskError.invalid("请在连接设备页面保存目标") }
        let destination = try formTarget()
        if case .account(let account) = destination, let peer = account.peer {
            return try saveAccountRecord(account, name: peer.name, uuid: peer.uuid, connectedAt: nil).id
        }
        guard case .legacy(let target) = destination else { throw DeskError.invalid("连接目标不可用") }
        let candidate = target.tailnetHost.flatMap { _ in
            ConnectionStore.matching(connections, address: target.address, port: target.port,
                                     preferredTailnetSource: target.preferredTailnetSource)
        }
        if let id = target.recordID ?? candidate?.id, let index = connections.firstIndex(where: { $0.id == id }) {
            let account = "remote." + id.uuidString
            let addedKey: Bool
            if let existing = try KeyStore.load(account: account) {
                guard existing.data == target.key.data else {
                    throw DeskError.invalid("配对码与已有记录不同。请核对设备，或通过桌面连接更新配对码")
                }
                addedKey = false
            } else {
                try KeyStore.save(target.key, account: account)
                addedKey = true
            }
            var records = connections
            records[index].address = target.address
            records[index].port = target.port
            if records[index].relay?.endpoint != target.relay?.endpoint || records[index].accountRelayID == nil {
                records[index].accountRelayID = target.accountRelayID
            }
            records[index].relay = target.relay
            if let source = target.preferredTailnetSource, source != records[index].tailnetSource {
                records[index].tailnetSource = source
                records[index].tailnetControlURL = target.preferredTailnetControlURL
            }
            records[index].normalizeTailnetAddress()
            if records != connections {
                try ConnectionStore.save(records)
                connections = records
                services.notifyConnectionsChanged(excluding: self)
            } else if addedKey {
                cachedPortMappingMachines = nil
                objectWillChange.send()
                services.notifyConnectionsChanged(excluding: self)
            }
            selectedConnectionID = id
            return id
        }
        let name = target.address.isEmpty ? (target.relay?.deviceID.uuidString ?? "") : target.address
        let record = ConnectionRecord(address: target.address, port: target.port, name: name,
                                      lastConnected: .distantPast, relay: target.relay, tailnetSource: target.preferredTailnetSource,
                                      tailnetControlURL: target.preferredTailnetControlURL, accountRelayID: target.accountRelayID)
        let account = "remote." + record.id.uuidString
        let records = connections + [record]
        try KeyStore.save(target.key, account: account)
        do { try ConnectionStore.save(records) }
        catch { try? KeyStore.remove(account: account); throw error }
        connections = records
        services.notifyConnectionsChanged(excluding: self)
        selectedConnectionID = record.id
        return record.id
    }

    func startPortMapping(_ rule: PortMappingRule) throws {
        guard mode == .viewer, let group = machineGroup(for: rule) else {
            throw DeskError.invalid("请先保存远端设备的连接信息")
        }
        let sessions = desktopSessions(forMachine: group)
        if rule.scope == .session, sessions.isEmpty {
            throw DeskError.invalid("请先连接此设备的远控会话，或选择独立运行")
        }
        let candidates = try standaloneRouteCandidates(for: group, preferredRecordID: rule.deviceID,
            automatic: rule.routeMode == .automatic, sessions: sessions)
        try portMappings.start(rule, candidates: candidates)
    }

    var selectedFileTransferRecord: ConnectionRecord? {
        let id = currentMappingRecordID ?? target?.recordID ?? selectedConnectionID
        return connections.first { $0.id == id }
    }

    var activeAccountFileTransferTarget: FileTransferTarget? {
        guard let attempt = accountAttempt, attempt.destination.matches(services.account.snapshot),
              attempt.cache?.credential.scope == .full, connected else { return nil }
        return accountFileTarget(attempt.destination, cached: attempt.cache)
    }

    private func accountFileTarget(_ destination: AccountLaunchTarget, cached: AccountRouteRunner.Cache? = nil, recovering: Bool = false) -> FileTransferTarget {
        let identities = Set([destination.peer?.uuid.uuidString, destination.recordID?.uuidString].compactMap { $0 })
        let cache = recovering ? nil : (cached ?? services.allModels.compactMap(\.accountAttempt).first {
            $0.destination.peer?.uuid == destination.peer?.uuid && $0.destination.matches(services.account.snapshot)
                && $0.cache?.credential.scope == .full
        }?.cache)
        let owner = FileTransferTarget.accountOwner(server: destination.serverURL, account: destination.accountID,
                                                    installation: destination.installationID)
        return FileTransferTarget(identities: identities, title: destination.name,
                                  recoveryIdentity: destination.peer?.uuid.uuidString, recoveryOwner: owner) { [weak self] in
            guard let self else { throw DeskError.invalid("连接配置不可用") }
            return [self.accountToolCandidate(destination, cached: cache)]
        }
    }

    private func accountToolCandidate(_ destination: AccountLaunchTarget, cached: AccountRouteRunner.Cache? = nil) -> PortMappingManager.RouteCandidate {
        let label = cached.map {
            AccountRouteRunner.label($0.route, lines: services.account.snapshot?.lines ?? [])
        } ?? "账号自动选路"
        return .init(label: label, classifiedOpen: { [weak self] ready, failed in
            guard let self, let peer = destination.peer, destination.matches(self.services.account.snapshot),
                  self.services.account.snapshot?.devices.contains(where: { $0.uuid == peer.uuid }) == true else {
                throw PortMappingManager.RouteOpenFailure.terminal("账号设备已移除或登录已失效")
            }
            let runner = AccountRouteRunner(bridge: self.services.account.bridge)
            let originalCutoff = self.services.account.snapshot?.revocationCutoffs[peer.uuid] ?? 0
            var lease: AccountRouteLease?
            let work = Task { @MainActor [weak self] in
                do {
                    let resolved = try await runner.connect(destination, cached: cached)
                    guard !Task.isCancelled, let self, destination.matches(self.services.account.snapshot),
                          self.services.account.snapshot?.devices.contains(where: { $0.uuid == peer.uuid }) == true,
                          (self.services.account.snapshot?.revocationCutoffs[peer.uuid] ?? 0) <= originalCutoff else {
                        resolved.lease.close()
                        return
                    }
                    lease = resolved.lease
                    ready(resolved.lease.host, resolved.lease.port, resolved.cache.credential.pairingKey, resolved.lease.route.kind == .lan)
                } catch is CancellationError {
                    return
                } catch {
                    if !Task.isCancelled {
                        if (error as? AccountKernelError)?.code == "no_route",
                           !OutboundProxyRouting.required(.direct), !OutboundProxyRouting.required(.relay) {
                            failed(.network(error.localizedDescription))
                        } else {
                            failed(.terminal(error.localizedDescription))
                        }
                    }
                }
            }
            let subscription = self.services.account.$snapshot.dropFirst().sink { snapshot in
                Task { @MainActor in
                    guard !work.isCancelled else { return }
                    if !destination.matches(snapshot) || snapshot?.devices.contains(where: { $0.uuid == peer.uuid }) != true
                        || (snapshot?.revocationCutoffs[peer.uuid] ?? 0) > originalCutoff {
                        work.cancel()
                        lease?.close()
                        failed(.terminal("账号设备已移除或登录已失效"))
                    }
                }
            }
            return { subscription.cancel(); work.cancel(); lease?.close() }
        })
    }

    var activeFileTransferDraft: ConnectionEntryDraft? {
        guard mode == .viewer, let target, target.key.approvedConnectionID == nil else { return nil }
        return .init(address: target.address, port: String(target.port), code: target.key.code,
                     strategy: target.relay?.strategy ?? .direct, deviceID: target.relay?.deviceID.uuidString ?? "",
                     recordID: target.recordID)
    }

    var isDesktopIDSession: Bool { accountAttempt?.serviceSession != nil }

    func hasFileTransferPairing(for record: ConnectionRecord) -> Bool {
        if let address = try? AccountAddress.parsed(record.address) {
            return (try? accountDestination(address, recordID: record.id, savesRecord: false)) != nil
        }
        guard let group = portMappingMachineGroups().first(where: { $0.contains(recordID: record.id) }) else { return false }
        let live = desktopSessions(forMachine: group).first { $0.currentMappingRecordID == record.id }
        if live?.accountAttempt?.cache?.credential.scope == .full { return true }
        guard let key = try? portMappingPairingKey(for: record, in: group, currentSession: live) else { return false }
        return key.approvedConnectionID == nil || key.scope == .full
    }

    func fileTransferTarget(for peer: AccountPeerState, recovering: Bool = false) throws -> FileTransferTarget {
        accountFileTarget(try accountDestination(for: peer), recovering: recovering)
    }

    func fileTransferTarget(for record: ConnectionRecord, enteredKey: PairingKey? = nil, recovering: Bool = false) throws -> FileTransferTarget {
        if let account = try AccountAddress.parsed(record.address) {
            let destination = try accountDestination(account, recordID: record.id, savesRecord: false)
            return accountFileTarget(destination, recovering: recovering)
        }
        guard let group = portMappingMachineGroups().first(where: { $0.contains(recordID: record.id) }) else {
            throw DeskError.invalid("找不到此设备的连接记录")
        }
        let identities = Set(group.recordIDs.map(\.uuidString)).union([group.id])
        let recoveryIdentity = group.hostDeviceID.map { "device:" + $0.uuidString }
            ?? group.relayDeviceID.map { "relay:" + $0.uuidString }
            ?? "record:\(record.id):\(record.address):\(record.port):\(group.id)"
        return FileTransferTarget(identities: identities, title: ConnectionEntryPresentation.title(record),
                                  recoveryIdentity: recoveryIdentity) { [weak self] in
            guard let self else { throw DeskError.invalid("连接记录不可用") }
            let current = self.portMappingMachineGroups().first { $0.contains(recordID: record.id) } ?? group
            return try self.standaloneRouteCandidates(for: current, preferredRecordID: record.id, automatic: true,
                sessions: self.desktopSessions(forMachine: current), fileTransfer: true, enteredKey: enteredKey)
        }
    }

    func fileTransferTarget(for draft: ConnectionEntryDraft) throws -> FileTransferTarget {
        if let address = try AccountAddress.parsed(draft.address) {
            return accountFileTarget(try accountDestination(address, recordID: draft.recordID, savesRecord: false))
        }
        let key = try PairingKey(code: draft.code)
        if let record = connections.first(where: { $0.id == draft.recordID }) {
            return try fileTransferTarget(for: record, enteredKey: key)
        }
        let address = draft.address.trimmingCharacters(in: .whitespacesAndNewlines)
        let tailnet = draft.strategy == .relay ? nil : try TailnetAddress.parsed(address)
        let port = draft.strategy == .relay ? 5908 : try validPort(draft.port).rawValue
        let routes: [RelayRoute]
        if draft.strategy != .direct {
            guard relayEnabled, tailnet == nil, let id = UUID(uuidString: draft.deviceID.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                throw DeskError.invalid("请核对中继设置和设备标识")
            }
            routes = try relayRoutes(deviceID: id, strategy: draft.strategy, preferred: nil)
        } else { routes = [] }
        guard draft.strategy == .relay || (!address.isEmpty && !address.contains("://") && !address.contains("/")) else {
            throw DeskError.invalid("请输入域名或 IP，端口填在单独的端口栏")
        }
        let name = draft.strategy == .relay ? "中继设备" : address
        let identity = draft.strategy == .relay ? "relay:" + draft.deviceID.lowercased() : "endpoint:\(address.lowercased()):\(port)"
        let record = ConnectionRecord(address: address, port: port, name: name, tailnetSource: tailnet?.explicitSource)
        return FileTransferTarget(identities: [identity], title: name) { [weak self] in
            guard let self else { throw DeskError.invalid("连接配置不可用") }
            if let tailnet { return [self.mappingTailnetCandidate(record, host: tailnet.host, key: key)] }
            var result: [PortMappingManager.RouteCandidate] = []
            if draft.strategy != .relay {
                result.append(.init(label: RemoteMachineGroup.routeShortLabel(for: record), open: { ready, _ in
                    ready(record.address, record.port, key)
                    return {}
                }))
            }
            for route in routes {
                if let candidate = try self.mappingRelayCandidate(route.info, key: key, session: nil,
                                                                    requiring: route.credentials.accountRelayID) {
                    result.append(candidate)
                }
            }
            guard !result.isEmpty else { throw DeskError.invalid("没有可用的文件传输线路") }
            return result
        }
    }

    private func standaloneRouteCandidates(for group: RemoteMachineGroup, preferredRecordID: UUID,
        automatic: Bool, sessions: [DeskModel], fileTransfer: Bool = false, enteredKey: PairingKey? = nil
    ) throws -> [PortMappingManager.RouteCandidate] {
        let activeIDs = Set(sessions.compactMap(\.currentMappingRecordID))
        let tailnet = services.tailnet
        let tailnetRunning = tailnet.hasAnyRunningNode
        let records: [ConnectionRecord]
        if automatic {
            records = PortMappingMachineResolver.orderedCandidateRecords(
                for: group, preferredRecordID: preferredRecordID, activeConnectedRecordIDs: activeIDs,
                tailnetRunning: tailnetRunning, relayEnabled: relayEnabled
            )
        } else {
            guard let record = group.routes.first(where: { $0.id == preferredRecordID }) else {
                throw DeskError.invalid("原指定线路已移除，请重新选择连接线路")
            }
            records = [record]
        }

        var candidates: [PortMappingManager.RouteCandidate] = []
        var relayFallbacks: [PortMappingManager.RouteCandidate] = []
        var inactiveTailnet: [PortMappingManager.RouteCandidate] = []
        var missingPairing = false
        var missingRelayAccess = false
        for record in records {
            let live = sessions.first { $0.currentMappingRecordID == record.id }
            if let attempt = live?.accountAttempt, attempt.cache?.credential.scope == .full {
                candidates.append(accountToolCandidate(attempt.destination, cached: attempt.cache))
                continue
            }
            if let address = try AccountAddress.parsed(record.address) {
                if let destination = try? accountDestination(address, recordID: record.id, savesRecord: false) {
                    let cached = sessions.compactMap(\.accountAttempt).first { $0.destination.peer?.uuid == destination.peer?.uuid }?.cache
                    candidates.append(accountToolCandidate(destination, cached: cached))
                }
                continue
            }
            let key = record.id == preferredRecordID ? try enteredKey ?? portMappingPairingKey(for: record, in: group, currentSession: live)
                : try portMappingPairingKey(for: record, in: group, currentSession: live)
            guard let key, !fileTransfer || key.approvedConnectionID == nil || key.scope == .full else {
                missingPairing = true
                continue
            }
            let prioritize = activeIDs.contains(record.id) || record.id == preferredRecordID
            if let host = try TailnetAddress.host(in: record.address) {
                let candidate = mappingTailnetCandidate(record, host: host, key: key)
                if automatic, !tailnetRunning, !prioritize { inactiveTailnet.append(candidate) }
                else { candidates.append(candidate) }
                continue
            }

            let relay = record.relay
            var activeRelay: RelayConnectionInfo?
            if automatic, relayEnabled, live?.viewerSession.usesRelayControl == true,
               let actual = live?.target?.relay {
                if let candidate = try mappingRelayCandidate(actual, key: key, session: live?.target) {
                    candidates.append(candidate)
                    activeRelay = actual
                } else { missingRelayAccess = true }
            }
            var relayCandidate: PortMappingManager.RouteCandidate?
            if relayEnabled, let relay, relay.endpoint != activeRelay?.endpoint || relay.deviceID != activeRelay?.deviceID {
                relayCandidate = try mappingRelayCandidate(relay, key: key, session: live?.target, requiring: record.accountRelayID)
                if relayCandidate == nil { missingRelayAccess = true }
            }
            let relayOnly = record.address.isEmpty || relay?.strategy == .relay
            if !relayOnly {
                let host = record.address.contains(":") && !record.address.hasPrefix("[") ? "[\(record.address)]" : record.address
                candidates.append(.init(label: "直连 · \(host):\(record.port)", open: { ready, _ in
                    ready(record.address, record.port, key)
                    return {}
                }))
            }
            if let relayCandidate {
                if !automatic || (relayOnly && prioritize && activeRelay == nil) { candidates.append(relayCandidate) }
                else { relayFallbacks.append(relayCandidate) }
            }
        }
        candidates.append(contentsOf: relayFallbacks)
        candidates.append(contentsOf: inactiveTailnet)
        if candidates.isEmpty {
            if missingPairing { throw DeskError.invalid(fileTransfer ? "独立文件传输需要完整配对码" : "此设备缺少配对码，请在连接页面输入") }
            if missingRelayAccess { throw DeskError.invalid("缺少此中继的接入码，请检查中继设置") }
            if !relayEnabled, group.routes.contains(where: { $0.relay != nil }) {
                throw DeskError.invalid("请先启用此设备使用的中继服务")
            }
            throw DeskError.invalid(fileTransfer ? "此设备没有可用的文件传输线路" : "此设备没有可用的映射线路")
        }
        return candidates
    }

    private func mappingTailnetCandidate(_ record: ConnectionRecord, host: String, key: PairingKey,
                                         fallback: EmbeddedTailnet.BridgeCandidate? = nil) -> PortMappingManager.RouteCandidate {
        let tailnet = services.tailnet
        return .init(label: RemoteMachineGroup.routeShortLabel(for: record), key: key, openTailnet: { [weak self] ready, failed in
            let opened: (EmbeddedTailnet.Bridge) -> Void = { [weak self] bridge in
                var resolved = record
                resolved.tailnetSource = bridge.source
                let next = bridge.fallback.flatMap { self?.mappingTailnetCandidate(record, host: host, key: key, fallback: $0) }
                ready(bridge.localPort, .init(label: RemoteMachineGroup.routeShortLabel(for: resolved), fallback: next, confirmed: {
                    self?.rememberTailnetRoute(recordID: record.id, host: host, port: record.port, bridge: bridge)
                }))
            }
            if let fallback {
                return tailnet.bridge(host: host, port: record.port, candidate: fallback, ready: opened,
                                      failed: { failed(.network($0)) })
            }
            return tailnet.bridge(host: host, port: record.port, preferredSource: record.tailnetSource,
                preferredControlURL: record.tailnetControlURL, ready: opened, failed: { failed(.network($0)) })
        })
    }

    private func portMappingPairingKey(for record: ConnectionRecord, in group: RemoteMachineGroup,
                                       currentSession: DeskModel?) throws -> PairingKey? {
        if let key = try KeyStore.load(account: "remote." + record.id.uuidString) { return key }
        if currentSession?.accountAttempt == nil, let key = currentSession?.target?.key { return key }
        // A shared credential is safe only between routes that both confirmed the same physical ID.
        guard let host = group.hostDeviceID, record.deviceID == host else { return nil }
        var shared: PairingKey?
        for route in group.routes where route.id != record.id && route.deviceID == host {
            guard let key = try KeyStore.load(account: "remote." + route.id.uuidString) else { continue }
            if let shared, shared.data != key.data { return nil }
            shared = key
        }
        return shared
    }

    private func mappingRelayCandidate(_ relay: RelayConnectionInfo, key: PairingKey, session: Target?,
                                       requiring accountRelayID: String? = nil) throws -> PortMappingManager.RouteCandidate? {
        let endpoint = relay.endpoint
        let active = session?.relay?.endpoint == endpoint ? session : nil
        let required = accountRelayID ?? active?.accountRelayID
        let configured = try relayCredentials(for: endpoint, requiring: required)
        let scopedID = required ?? configured?.accountRelayID
        guard let access = active?.relayAccessKey ?? configured?.accessKey else { return nil }
        var openedBridge: RelayViewerBridge?
        return .init(label: "中继 · \(relayNodeDisplayName(endpoint.address))", viewerNetworkFailure: { message in
            // A loopback socket can report its closure before the bridge's upstream error reaches the main actor.
            guard let bridge = openedBridge, bridge.failedBeforeDesktopStream, let failure = bridge.lastFailure else {
                return OutboundProxyRouting.required(.relay) ? .terminal(message) : .network(message)
            }
            return Self.mappingRelayFailure(failure)
        }, classifiedOpen: { [weak self] ready, failed in
            guard let self, self.relayEnabled else { throw DeskError.invalid("请先启用此设备使用的中继服务") }
            let current = try scopedID.map { id in
                try self.relayCredentials(for: endpoint, requiring: id)
            } ?? nil
            let bridge = try RelayViewerBridge(endpoint: endpoint, credential: .accessKey(current?.accessKey ?? access),
                deviceID: relay.deviceID, udpEnabled: false,
                trustedCertificate: current == nil ? active?.relayCertificate ?? configured?.certificate : current?.certificate,
                leafPin: current == nil ? active?.relayLeafPin ?? configured?.leafPin : current?.leafPin)
            openedBridge = bridge
            bridge.onReady = { localPort in DispatchQueue.main.async { ready("127.0.0.1", localPort, key, false) } }
            bridge.onClose = { [weak bridge] error in
                // Once bytes are forwarded the viewer owns the end-to-end TLS and authorization result.
                guard bridge?.failedBeforeDesktopStream == true else { return }
                DispatchQueue.main.async { failed(Self.mappingRelayFailure(error)) }
            }
            bridge.start()
            return { bridge.stop() }
        })
    }

    private static func mappingRelayFailure(_ error: Error) -> PortMappingManager.RouteOpenFailure {
        if OutboundProxyRouting.required(.relay) { return .terminal(error.localizedDescription) }
        switch error {
        case RelayTransportError.network, RelayTransportError.timeout, RelayServiceError.offline, RelayServiceError.timeout:
            return .network(error.localizedDescription)
        default:
            return .terminal(error.localizedDescription)
        }
    }

    func switchPortMappingRoute(_ rule: PortMappingRule, to recordID: UUID, mode: PortMappingRouteMode) throws {
        guard let current = portMappings.rules.first(where: { $0.id == rule.id }),
              let group = machineGroup(for: current), group.contains(recordID: recordID) else {
            throw DeskError.invalid("这条连接线路不属于映射规则的目标设备")
        }
        let result = try portMappings.updateRuleRoute(id: current.id, recordID: recordID,
                                                       hostDeviceID: group.hostDeviceID ?? current.hostDeviceID, routeMode: mode)
        if result.wasRunning { try startPortMapping(result.updated) }
    }

    func switchMachinePortMappingsRoute(in group: RemoteMachineGroup, to recordID: UUID, mode: PortMappingRouteMode) throws {
        guard let current = portMappingMachineGroups().first(where: { $0.id == group.id }),
              current.contains(recordID: recordID) else {
            throw DeskError.invalid("此设备的线路已变更，请重新选择")
        }
        let rules = portMappings.rules.filter { machineGroup(for: $0)?.id == current.id }
        var failures: [String] = []
        for rule in rules {
            do { try switchPortMappingRoute(rule, to: recordID, mode: mode) }
            catch { failures.append("\(rule.name)：\(error.localizedDescription)") }
        }
        if !failures.isEmpty { throw DeskError.invalid(failures.joined(separator: "\n")) }
    }

    func prepareSessionLaunch(savedRelayRoute: RelayConnectionInfo?) -> SessionLaunch? {
        guard mode == .viewer, !isRunningRouteBenchmark else { return nil }
        stopLANScan()
        connectionError = nil
        do {
            let destination = try formTarget(savedRelayRoute: savedRelayRoute)
            if case .account(let account) = destination { return accountLaunch(account) }
            guard case .legacy(let target) = destination else { return nil }
            let address = target.address, relay = target.relay
            if !address.isEmpty {
                UserDefaults.standard.set(address, forKey: "remoteAddress")
                UserDefaults.standard.set(self.port, forKey: "remotePort")
            }
            UserDefaults.standard.set(relay?.strategy.rawValue ?? RelayConnectionStrategy.direct.rawValue, forKey: "relayStrategy")
            relayStrategy = relay?.strategy ?? .direct
            UserDefaults.standard.set(targetRelayDeviceID, forKey: "targetRelayDeviceID")
            let identity = RemoteSessionTargetIdentity(
                recordID: target.recordID,
                address: target.address,
                port: target.port,
                relayDeviceID: target.relay?.deviceID
            )
            return SessionLaunch(
                destination: .legacy(target),
                identity: identity,
                address: self.address,
                port: self.port,
                relayStrategy: self.relayStrategy,
                targetRelayDeviceID: self.targetRelayDeviceID,
                selectedConnectionID: self.selectedConnectionID,
                viewerCode: self.viewerCode,
                mediaTCPOnly: self.mediaTCPOnly, applicationOnly: viewerApplicationOnly
            )
        } catch {
            recordDiagnosticFailure(.connectionFailed, error: error)
            self.connectionError = error.localizedDescription
            return nil
        }
    }

    func accountDestination(for peer: AccountPeerState) throws -> AccountLaunchTarget {
        let address = try AccountAddress(nid: peer.nid)
        let record = connections.first { $0.deviceID == peer.uuid || $0.address == address.canonicalAddress }
        let destination = try accountDestination(address, recordID: record?.id, savesRecord: false)
        guard destination.peer?.uuid == peer.uuid else { throw DeskError.invalid("所选设备已从账号中移除") }
        return destination
    }

    func prepareAccountLaunch(_ peer: AccountPeerState) -> SessionLaunch? {
        do {
            return accountLaunch(try accountDestination(for: peer))
        } catch {
            connectionError = error.localizedDescription
            return nil
        }
    }

    func prepareTeamLaunch(_ device: AccountTeamDevice) -> SessionLaunch? {
        guard let snapshot = services.account.snapshot, snapshot.phase == .loggedIn, let account = snapshot.account else {
            connectionError = "请先登录账号"
            return nil
        }
        return accountLaunch(AccountLaunchTarget(peer: nil, nid: 0, accountID: account.id,
            installationID: snapshot.device.uuid, serverURL: snapshot.server.url, recordID: nil,
            savesRecord: false, teamDevice: device))
    }

    private func accountLaunch(_ account: AccountLaunchTarget) -> SessionLaunch {
        SessionLaunch(destination: .account(account), identity: account.identity,
                      address: account.address, port: "5908", relayStrategy: .direct, targetRelayDeviceID: "",
                      selectedConnectionID: account.recordID, viewerCode: "", mediaTCPOnly: mediaTCPOnly,
                      applicationOnly: viewerApplicationOnly && account.teamDevice == nil)
    }

    func prepareIDLaunch(_ address: AccountAddress, save: Bool) -> SessionLaunch? {
        do {
            let record = connections.first { $0.address == address.canonicalAddress }
            return accountLaunch(try accountDestination(address, recordID: record?.id, savesRecord: save, allowsID: true))
        } catch {
            connectionError = error.localizedDescription
            return nil
        }
    }

    func startLaunchedSession(_ launch: SessionLaunch, idSecret: String? = nil, displayWindow: UInt32? = nil, displayHostID: UUID? = nil) {
        guard mode == .viewer, !active, !working else { return }
        if case .account(let account) = launch.destination, !account.matches(services.account.snapshot) {
            connectionError = "请重新登录此设备所属的 QuietDesk 账号"
            return
        }
        stopLANScan()
        lastSessionLaunch = launch
        viewerApplicationOnly = launch.applicationOnly
        displayWindowTarget = displayWindow
        displayWindowHostID = displayHostID
        displayWindowConfirmed = false
        canvas.requiresDisplayWindowBinding = displayWindow != nil || launch.applicationOnly
        address = launch.address
        port = launch.port
        relayStrategy = launch.relayStrategy
        targetRelayDeviceID = launch.targetRelayDeviceID
        selectedConnectionID = launch.selectedConnectionID
        viewerCode = launch.viewerCode
        sessionPeerAssistOverride = launch.benchmarkKind?.relayPeerAssist
        remoteName = ""
        connectionError = nil
        let target = launch.target
        let preferenceID: UUID?
        let accountPreference: AccountVideoPreference?
        switch launch.destination {
        case .legacy(let legacy):
            preferenceID = legacy.recordID
            accountPreference = nil
        case .account(let account):
            preferenceID = account.recordID
            accountPreference = screenWallViewer || screenWallTile != nil
                ? nil : account.videoPreferenceKey.flatMap { AccountVideoPreferenceStore.load(forKey: $0) }
        }
        let record = preferenceID.flatMap { id in connections.first { $0.id == id } }
        let preference = record ?? target.flatMap { target in
            target.address.isEmpty ? nil : ConnectionStore.matching(connections, address: target.address, port: target.port,
                                                                     preferredID: selectedConnectionID)
        }
        self.target = target
        let relay = target?.relay
        relaySelectedForTarget = relay?.strategy == .relay || (relay != nil && target?.address.isEmpty == true)
        relayFallbackAttempted = false
        relayFallbackCooldown.reset()
        idlePolicy = SessionIdlePolicy(now: SessionClock.now, enabled: !disableIdleAutoPause)
        _ = idlePolicy.attentionChanged(now: SessionClock.now, attended: sessionWindowAttended, suppressWake: true)
        pauseTransmission = SessionPauseTransmission()
        wakeInputGate = SessionWakeInputGate()
        reconnectDeferredForIdle = false
        freshFrameRequiredOnReconnect = false
        clipboardHandledChange = nil
        #if QUIETDESK_LAN_CHECK
        let saved = checkQuality
        #else
        let saved = accountPreference?.videoSettings ?? preference?.videoSettings
        #endif
        viewerQualityPolicy = ViewerQualityPolicy(preferred: saved.flatMap { (try? $0.validateControlValues()) != nil ? $0 : nil })
        let savedPresetID = accountPreference != nil ? accountPreference?.videoPresetID : preference?.videoPresetID
        savedVideoPreset = savedPresetID.flatMap(SessionQualityPreset.init(rawValue:))
        savedChromaPreference = accountPreference != nil ? accountPreference?.chromaSubsampling : preference?.chromaSubsampling
        savedTarget = false
        retryBackoff.reset()
        generation = UUID()
        connectionDiagnostics = ViewerConnectionDiagnostics(anonymousExport: .begin(platform: .macOS))
        beginMetrics()
        switch launch.destination {
        case .legacy(let target):
            reloadSessionEffectsMemory()
            beginConnection(target)
        case .account(let destination):
            let attempt = AccountViewerAttempt(destination, secret: idSecret)
            let peerID = destination.peer?.uuid
            let originalCutoff = peerID.flatMap { services.account.snapshot?.revocationCutoffs[$0] } ?? 0
            accountAttempt = attempt
            reloadSessionEffectsMemory()
            attempt.subscription = services.account.$snapshot.sink { [weak self, weak attempt] snapshot in
                Task { @MainActor in
                    guard let self, let attempt, self.accountAttempt === attempt else { return }
                    if let device = attempt.cache?.host.uuid {
                        let allowed = snapshot?.allowsRelaySwitch(toDevice: device) == true
                        if attempt.relaySwitchAllowed != allowed {
                            attempt.relaySwitchAllowed = allowed
                            if !allowed { self.cancelRelaySwitch() }
                            self.objectWillChange.send()
                        }
                    }
                    let removed = peerID.map { id in
                        snapshot?.devices.contains(where: { $0.uuid == id }) != true
                            || (snapshot?.revocationCutoffs[id] ?? 0) > originalCutoff
                    } ?? false
                    let ended = attempt.serviceSession.map { snapshot?.endedSessions?.contains($0) == true } ?? false
                    if !attempt.destination.matches(snapshot) || removed || ended {
                        let message = ended ? "账号会话已结束" : "账号设备已移除或会话登录已失效"
                        self.stop(reason: message)
                        self.connectionError = message
                    }
                }
            }
            beginAccountConnection(attempt)
        }
    }

    private func beginAccountConnection(_ attempt: AccountViewerAttempt, reuseCredential: Bool = true) {
        guard attempt.destination.matches(services.account.snapshot), peer == nil, !systemSleeping,
              !expireHostUpdateWaitIfNeeded() else { return }
        attempt.work?.cancel()
        attempt.lease?.close()
        let runner = AccountRouteRunner(bridge: services.account.bridge)
        let token = generation
        let requested = attempt.destination
        let secret = attempt.secret
        attempt.secret = nil
        let snapshot = services.account.snapshot
        let trusted = requested.recordID.flatMap { try? TrustedIDHost.load(record: $0) }.flatMap { saved in
            saved.owner == AccountInstallationBinding(snapshot: snapshot) && saved.peer.nid == requested.nid ? saved : nil
        }
        active = true
        working = true
        status = viewerSession.awaitingHostUpdate?.status ?? (reconnecting ? "正在重新连接账号设备…" : "正在选择账号线路…")
        if activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "账号桌面连接")
        }
        // A host that is updating and restarting drops its in-memory account credentials; always renegotiate QDAX.
        let allowCachedCredential = reuseCredential && viewerSession.awaitingHostUpdate == nil
        if let selected = attempt.selectedRelay, snapshot?.allowsRelaySwitch(toDevice: selected.device) != true {
            attempt.selectedRelay = nil
        }
        attempt.work = Task { [weak self, weak attempt] in
            guard let self, let attempt else { return }
            do {
                let dialBack = attempt.allowsReverseDirect && screenWallTile == nil && activeRouteBenchmarkOverride == nil
                    ? services.reverseDirectOffering(tcpOnly: effectiveMediaTCPOnly) : nil
                let resolved = try await runner.connect(requested, cached: allowCachedCredential ? attempt.cache : nil,
                    secret: secret, trusted: trusted, peerAssist: screenWallTile == nil ? effectiveRelayPeerAssist : .off,
                    requireProxy: attempt.requiresProxy,
                    allowPublicDirect: attempt.allowsPublicDirect, selectedRelay: attempt.selectedRelay, reverseDirect: dialBack,
                    onMandatoryProxyAttempt: { [weak attempt] in attempt?.requiresProxy = true },
                    onAwaitingHostResult: { [weak self, weak attempt] in
                        await self?.waitingForIDResult(attempt, generation: token)
                    })
                guard !Task.isCancelled, generation == token, accountAttempt === attempt,
                      requested.matches(services.account.snapshot) else {
                    resolved.lease.close()
                    if let session = resolved.session {
                        let bridge = services.account.bridge
                        Task.detached { try? await AccountIDConnection.end(session, result: .failed, through: bridge) }
                    }
                    return
                }
                if let session = resolved.session, self.services.account.snapshot?.endedSessions?.contains(session) == true {
                    resolved.lease.close()
                    let bridge = services.account.bridge
                    Task.detached { try? await AccountIDConnection.end(session, result: .failed, through: bridge) }
                    let message = "账号会话已结束"
                    stop(reason: message)
                    connectionError = message
                    return
                }
                if expireHostUpdateWaitIfNeeded() {
                    resolved.lease.close()
                    if let session = resolved.session {
                        let bridge = services.account.bridge
                        Task.detached { try? await AccountIDConnection.end(session, result: .failed, through: bridge) }
                    }
                    return
                }
                let endpoint = try accountEndpoint(resolved)
                startAccountPeer(resolved, attempt: attempt, endpoint: endpoint)
            } catch is CancellationError {
                return
            } catch {
                guard generation == token, accountAttempt === attempt else { return }
                if expireHostUpdateWaitIfNeeded() { return }
                if let update = viewerSession.awaitingHostUpdate, target != nil,
                   HostUpdateRestartNotice.shouldRetryAccountSetupError(error) {
                    scheduleReconnect(update.status)
                    return
                }
                if reconnecting, (error as? AccountKernelError)?.code == "no_route", effectiveAutoReconnect, target != nil {
                    attempt.selectedRelay = nil
                    scheduleReconnect(error.localizedDescription)
                    return
                }
                let message = "无法连接「\(requested.name)」：\(error.localizedDescription)"
                stop(reason: message)
                connectionError = message
                status = message
                if (error as? AccountKernelError)?.code == "id_code_required" { idCodeRequested?(requested.nid) }
            }
        }
    }

    /// A dial-back link that never carried the session, or dropped it within a minute, is not tried again
    /// for this connection and rests for this device. Returns whether it failed before the session began.
    private func dialBackFailed(_ attempt: AccountViewerAttempt, wasConnected: Bool) -> Bool {
        guard attempt.lease?.reverse != nil else { return false }
        if !wasConnected || attempt.startedAt.map({ Date().timeIntervalSince($0) < 60 }) != false {
            attempt.allowsReverseDirect = false
            if let peer = attempt.destination.peer { services.recordReverseDirect(.failed, peer: peer) }
        }
        return !wasConnected
    }

    private func accountEndpoint(_ resolved: AccountRouteRunner.Resolved) throws -> TrafficEndpoint {
        // A dial-back link is a loopback port here; count its traffic under the address the host dialled from.
        if let remote = resolved.lease.reverse?.remoteEndpoint,
           let endpoint = try? TrafficEndpoint(remoteEndpoint: remote, listeningPort: resolved.lease.route.port) { return endpoint }
        do { return try TrafficEndpoint(address: resolved.lease.host, port: resolved.lease.port) }
        catch { resolved.lease.close(); throw error }
    }

    private func startAccountPeer(_ resolved: AccountRouteRunner.Resolved, attempt: AccountViewerAttempt, endpoint: TrafficEndpoint) {
        let requested = attempt.destination
        attempt.relaySwitchAllowed = services.account.snapshot?.allowsRelaySwitch(toDevice: resolved.cache.host.uuid) == true
        attempt.lease = resolved.lease
        attempt.requiresProxy = AccountRouteRunner.requiresProxy(resolved.lease.route)
        attempt.lastPathProbe = nil
        attempt.linePath = nil
        attempt.cache = resolved.cache
        attempt.serviceSession = resolved.session
        attempt.reusedCredential = resolved.reusedCredential
        attempt.startedAt = Date()
        attempt.trafficBaseline = connectionDiagnostics?.cumulativeTraffic()
        attempt.label = AccountRouteRunner.label(resolved.lease, lines: services.account.snapshot?.lines ?? [])
        let target = Target(address: requested.address, port: 5908, key: resolved.cache.credential.pairingKey,
                            recordID: requested.recordID, trafficEndpoint: endpoint,
                            routeSelectionReason: resolved.selectionReason)
        self.target = target
        remoteName = resolved.cache.host.name
        if let relay = resolved.lease.relay {
            viewerSession.relayBridge = relay
            observePeerPath(relay, viewer: viewerSession)
        }
        beginPeerConnection(target, host: resolved.lease.host, port: resolved.lease.port, viaRelay: resolved.lease.relay != nil)
    }

    var switchablePlatformNode: String? {
        guard mode == .viewer, connected, !systemSleeping, !viewerInPresentation, !viewerApplications.scoped, !isAwaitingHostUpdateRestart,
              !screenWallViewer, activeRouteBenchmarkOverride == nil, let attempt = accountAttempt,
              attempt.serviceSession == nil, attempt.destination.teamDevice == nil, attempt.destination.matches(services.account.snapshot),
              let cache = attempt.cache, cache.credential.scope == .full,
              services.account.snapshot?.allowsRelaySwitch(toDevice: cache.host.uuid) == true,
              let relay = attempt.lease?.route.relay, relay.deviceID == cache.host.uuid else { return nil }
        return relay.node
    }

    func relayNodeOptions() async throws -> [AccountIDConnection.RelayNode] {
        guard switchablePlatformNode != nil, let device = accountAttempt?.cache?.host.uuid else { throw CancellationError() }
        return try await AccountIDConnection.relayNodes(for: device, through: services.account.bridge)
    }

    func cancelRelaySwitch() {
        accountAttempt?.switching?.cancel()
        accountAttempt?.switching = nil
        switchingRelayNode = nil
    }

    /// Feeds the control round trip of a platform relay session and moves to another node when it stalls.
    private func considerRelayAutoSwitch(roundTrip: Double) {
        guard relayAutoSwitchEnabled, let current = switchablePlatformNode, let attempt = accountAttempt,
              attempt.switching == nil, switchingRelayNode == nil else { return }
        let now = SessionClock.now
        relayAutoSwitch.begin(node: current, at: now)
        guard relayAutoSwitch.observe(roundTrip: roundTrip, lossHigh: mediaLossHigh, at: now) else { return }
        relayAutoSwitch.rest(at: now)
        Task { [weak self, weak attempt] in
            guard let self, let nodes = try? await self.relayNodeOptions(), let attempt, self.accountAttempt === attempt,
                  self.switchablePlatformNode == current, attempt.switching == nil,
                  let node = self.relayAutoSwitch.target(among: nodes.map(\.id), at: SessionClock.now) else { return }
            self.showDesktopActionNotice("当前线路卡顿，正在自动切换到 \(nodes.first { $0.id == node }?.title ?? node)…")
            self.switchPlatformRelay(to: node)
        }
    }

    func switchPlatformRelay(to node: String) {
        guard let current = switchablePlatformNode, current != node, let oldPeer = peer,
              let attempt = accountAttempt, attempt.switching == nil, let device = attempt.cache?.host.uuid else { return }
        let selection = AccountRouteRunner.RelaySelection(device: device, node: node)
        let runner = AccountRouteRunner(bridge: services.account.bridge)
        let token = generation
        switchingRelayNode = node
        attempt.switching = Task { [weak self, weak attempt, weak oldPeer] in
            guard let self, let attempt, let oldPeer, !Task.isCancelled else { return }
            defer {
                if !Task.isCancelled, accountAttempt === attempt {
                    attempt.switching = nil
                    switchingRelayNode = nil
                }
            }
            do {
                // Keep the current desktop intact until the selected node is registered
                // and the same device has completed the account exchange through it.
                let resolved = try await runner.connect(attempt.destination, cached: nil, peerAssist: effectiveRelayPeerAssist,
                    requireProxy: attempt.requiresProxy, allowPublicDirect: false, selectedRelay: selection)
                guard !Task.isCancelled, generation == token, accountAttempt === attempt, peer === oldPeer,
                      switchablePlatformNode == current else {
                    resolved.lease.close()
                    return
                }
                let endpoint = try accountEndpoint(resolved)
                attempt.switching = nil
                canvas.releaseControl()
                generation = UUID()
                oldPeer.close()
                clearSession()
                attempt.restoreRelay = .init(device: device, node: current)
                attempt.selectedRelay = selection
                active = true
                working = true
                reconnecting = true
                status = "正在切换到平台中继 \(node)…"
                activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "账号桌面连接")
                startAccountPeer(resolved, attempt: attempt, endpoint: endpoint)
            } catch {
                guard !Task.isCancelled, generation == token, accountAttempt === attempt, peer === oldPeer else { return }
                showDesktopActionNotice("未切换，仍使用 \(current)。\(error.localizedDescription)")
            }
        }
    }

    private func waitingForIDResult(_ attempt: AccountViewerAttempt?, generation: UUID) {
        guard let attempt, accountAttempt === attempt, self.generation == generation else { return }
        status = "正在等待对方验证或确认…"
    }

    func retryLastSessionLaunch() {
        guard let launch = repeatedLaunch, !active, !working, !reconnecting else { return }
        startLaunchedSession(launch, displayWindow: displayWindowTarget, displayHostID: displayWindowHostID)
    }

    private func connect(savedRelayRoute: RelayConnectionInfo?) {
        guard !active, !working else { return }
        guard let launch = prepareSessionLaunch(savedRelayRoute: savedRelayRoute) else { return }
        startLaunchedSession(launch)
    }

    private func makeDataChannel(for peer: Peer) -> SessionDataChannel {
        let viewer = viewerSession
        let report = connectionDiagnostics?.anonymousExport
        let firstFrameClock: (() -> TimeInterval)? = (report == nil && activeRouteBenchmarkOverride == nil) ? nil : {
            report?.firstFrame()
            return SessionClock.now
        }
        return SessionDataChannel(send: { [weak peer] in peer?.send($0) },
                                  firstFrameClock: firstFrameClock) { [weak self, weak peer, weak viewer] token in
            DispatchQueue.main.async {
                guard let self, let peer, let viewer, self.peer === peer, self.viewerSession === viewer,
                      self.pauseTransmission.decodedFreshFrame(token: token) else { return }
                self.dataChannel?.expectFreshFrame(nil)
                if !self.managedIdleLocked { self.managedIdleAwaitingFrame = false }
                viewer.pauseRequestTimeout?.cancel()
                self.sessionPauseStatus = ""
                self.freshFrameRequiredOnReconnect = false
                self.publishSessionPause()
                if viewer.restoreCanvasFocusAfterIdle, self.sessionWindowFocused, self.effectiveViewerCanControl,
                   let window = self.mainWindow, NSApp.keyWindow === window,
                   window.firstResponder == nil || window.firstResponder === window || window.firstResponder === self.canvas {
                    window.makeFirstResponder(self.canvas)
                }
                viewer.restoreCanvasFocusAfterIdle = false
            }
        }
    }

    private func configureViewerMedia(peer: Peer, settings: StreamSettings, hostDefault: StreamSettings, preferred: StreamSettings,
                                      relayRouting: Bool, sustained: SustainedVideoSize?) throws {
        guard let target, let channel = dataChannel else { return }
        let viewer = viewerSession
        let renderer = canvas.makeMediaReceiver(diagnostics: performanceDiagnostics, onAV1Failure: { [weak self, weak viewer] in
            guard let self, let viewer, self.viewerSession === viewer else { return }
            self.fallbackFromAV1()
        }, onHDRFailure: { [weak self, weak viewer] in
            guard let self, let viewer, self.viewerSession === viewer else { return }
            self.fallbackFromHDR()
        }, clearRetainedImage: { [weak self] in
            self?.managedIdleCanvasCovered == true
        }, makeDecoder: { VideoDecoder(diagnostics: $0, allowsScrollPatches: true) })
        let dialBackLink = accountAttempt?.lease?.reverse
        let media = try MediaSession.viewer(control: peer, key: target.key, host: viewer.transportHost ?? target.address, port: viewer.transportPort ?? target.port,
                                            settings: settings, udpEnabled: !effectiveMediaTCPOnly && (!viewer.usesRelayControl || viewer.relayBridge?.datagramsAvailable == true)
                                                && dialBackLink?.offersDatagrams != false,
                                            relayRouting: relayRouting,
                                            relayedDatagram: viewer.usesRelayControl, outboundProxy: viewer.directProxy)
        if let dialBackLink {
            media.initialDatagramPathReady = { dialBackLink.datagramsAvailable }
        }
        media.acceptsScrollPatches = true
        media.acceptsReferenceRefresh = true
        media.diagnostics = performanceDiagnostics
        media.onDiagnosticVideoPath = { [weak self, weak viewer, diagnostics = connectionDiagnostics] path in
            diagnostics?.setVideoPath(path, on: channel)
            DispatchQueue.main.async {
                guard let self, let viewer, self.viewerSession === viewer else { return }
                viewer.videoPath = path
                self.syncRelayTicketBitrateLimit(for: viewer)
            }
        }
        if let diagnostics = connectionDiagnostics {
            media.onDiagnosticUDPRoundTrip = { diagnostics.recordVideoRTT($0, on: channel) }
            media.onDiagnosticUDPLoss = { channel.recordDiagnosticFragments(settled: $0, lost: $1) }
        }
        media.onDatagramLoss = { [weak self, weak viewer] fraction in
            DispatchQueue.main.async {
                guard let self, let viewer, self.viewerSession === viewer else { return }
                self.mediaLossFraction = fraction
                let label = fraction.map(Self.lossLabel) ?? ""
                if self.mediaLoss != label { self.mediaLoss = label }
            }
        }
        media.onRelayMediaLink = { [weak self, weak viewer] link in
            DispatchQueue.main.async {
                guard let self, let viewer, self.viewerSession === viewer else { return }
                viewer.relayBridge?.attachMediaLink(link)
                viewer.mediaRelayBridge?.attachMediaLink(link)
            }
        }
        media.onRelayedDatagramAuthenticated = { [weak self, weak viewer] endpoint, secret in
            DispatchQueue.main.async {
                guard let self, let viewer, self.viewerSession === viewer else { return }
                viewer.relayBridge?.enablePeerAssist(secret: secret, for: endpoint)
                viewer.mediaRelayBridge?.enablePeerAssist(secret: secret, for: endpoint)
            }
        }
        media.onPeerAssistCapability = { [weak self, weak viewer, weak media] endpoint, supported in
            DispatchQueue.main.async {
                guard let self, let viewer, self.viewerSession === viewer else { return }
                let sendCandidates: (Data, [RelayCandidate]) -> Void = { [weak media] id, candidates in
                    media?.sendPeerAssistCandidates(datagramID: id, candidates: candidates)
                }
                viewer.relayBridge?.setPeerControlSupported(supported, for: endpoint, onDirectCandidates: sendCandidates)
                viewer.mediaRelayBridge?.setPeerControlSupported(supported, for: endpoint, onDirectCandidates: sendCandidates)
            }
        }
        media.onPeerAssistCandidates = { [weak self, weak viewer] id, candidates in
            DispatchQueue.main.async {
                guard let self, let viewer, self.viewerSession === viewer else { return }
                viewer.relayBridge?.receiveDirectPeerCandidates(datagramID: id, candidates: candidates)
                viewer.mediaRelayBridge?.receiveDirectPeerCandidates(datagramID: id, candidates: candidates)
            }
        }
        viewer.media = media
        viewer.mediaReceiver = renderer
        canvas.onMediaFrameEnqueued = { [weak channel] stream in
            channel?.mediaStreamCommitted(stream, enqueued: true)
        }
        canvas.onCursorPresentation = { [weak self, weak viewer] enabled, known in
            guard let self, let viewer, self.viewerSession === viewer else { return }
            self.cursorStatus = enabled ? (known ? "本地即时光标" : "本地即时光标 · 通用指针") : "视频光标"
        }
        supportsMediaTransport = true
        // Keep the saved preference for reconnects; this session's ceiling must fit the host's capabilities.
        let bitRates = supportsAdaptiveVideo ? StreamSettings.adaptiveBitRates : viewerBitRates + [hostDefault.megabits]
        viewer.videoRoute = videoRoute(for: viewer)
        let budget = activeRelayVideoBudget(for: viewer, ladder: bitRates)
        viewer.mediaQuality = try MediaQualityPolicy(hostDefault: hostDefault, preferred: viewerQualityPolicy.preferred == nil ? nil : preferred,
                                                   applied: settings, bitRates: bitRates,
                                                   appliedSize: activeVideoState.map { ($0.width, $0.height) },
                                                   sustained: sustained, choosesTrueColor: videoTuning?.desiredChroma == .yuv444,
                                                   prefersSharpness: videoPrefersSharpness,
                                                   initialRouteBitrateLimit: budget?.rung,
                                                   initialSubMegabitKbps: viewer.supportsSubMegabitVideo ? budget?.fractional : nil,
                                                   now: SessionClock.now)
        channel.configureMedia { [weak media] in media?.receive($0) ?? false }
        channel.configureReliableData { [weak media] in media?.sendReliableData($0) }
        renderer.reportDecodeTime { [weak media] milliseconds in media?.recordComputeTiming(decodeMilliseconds: milliseconds) }
        let export = connectionDiagnostics?.anonymousExport
        media.onVideo = { [weak renderer] frame, completion in
            guard let renderer else { completion(false); return }
            channel.mediaFrameReceived(frame.header)
            renderer.receive(frame, completion: completion)
        }
        media.onVideoConfirmed = { [weak self, weak viewer] frame, receivedAt in
            guard channel.recordFrame() else { return }
            if frame.header.isIDR { export?.update { $0.codec = frame.packet.codec } }
            DispatchQueue.main.async { [weak self, weak viewer] in
                guard let self, let viewer, self.viewerSession === viewer else { return }
                if frame.header.isIDR { self.recordObservedAV1Codec(frame.packet.codec) }
                if !frame.packet.isScrollPatch {
                    viewer.tools.record(frame.packet, stream: frame.header.stream,
                                        frameID: frame.header.frameID, receivedAt: receivedAt)
                }
            }
        }
        media.onCommitStream = { [weak self, weak viewer, weak renderer] stream, _ in
            renderer?.commit(stream: stream)
            channel.mediaStreamCommitted(stream)
            DispatchQueue.main.async {
                guard let self, let viewer, self.viewerSession === viewer, !viewer.mediaCommitted else { return }
                viewer.mediaCommitted = true
                if !viewer.cursorConfigured || (viewer.cursorRequestID == nil && viewer.cursorRequestedEnabled != self.lowLatencyCursorEnabled) {
                    self.sendCursorRequest()
                }
            }
        }
        media.onChannelTraffic = { type, sent, received in
            if type != .mediaUDP { channel.recordChannelTraffic(type, sent: sent, received: received) }
        }
        media.onDatagramChannelTraffic = { relayed, sent, received in
            channel.recordDatagramTraffic(relayed: relayed, sent: sent, received: received)
        }
        media.onCursorPosition = { _ = channel.receiveCursorPosition($0) }
        media.onReliableInputPath = { [weak self, weak viewer] datagrams in
            DispatchQueue.main.async {
                guard let self, let viewer, self.viewerSession === viewer else { return }
                self.reliableInputOverDatagrams = datagrams
            }
        }
        media.onReliableData = { [weak peer] message in
            do { _ = try channel.receive(message) }
            catch { peer?.close(error.localizedDescription) }
        }
        media.onState = { [weak self, weak viewer, dialBack = dialBackLink != nil] value in
            DispatchQueue.main.async {
                guard let self, let viewer, self.viewerSession === viewer else { return }
                self.setMediaRoute(target.tailnetHost != nil
                    ? (viewer.tailnetBridge?.source.title ?? "Tailscale") + " " + value
                    : Self.mediaRouteLabel(value, relayed: viewer.usesRelayControl, dialBack: dialBack))
                self.recordMediaRoute(value, role: .viewer, relayed: viewer.usesRelayControl, dialBack: dialBack)
            }
        }
        media.onPathSwitch = { [weak self, weak viewer] value, cause in
            DispatchQueue.main.async {
                guard let self, let viewer, self.viewerSession === viewer else { return }
                viewer.mediaQuality?.resetObservation(now: SessionClock.now)
                self.recordMediaPathSwitch(value, cause: cause, relayed: viewer.usesRelayControl)
            }
        }
        media.onLocalNetwork = { [weak self, weak viewer] local in
            DispatchQueue.main.async {
                guard let self, let viewer, self.viewerSession === viewer else { return }
                self.localNetworkQuality = local
                self.reconcileInputOnly()
                viewer.mediaQuality?.setLocalNetwork(local, now: SessionClock.now)
                self.automaticQualityNote = ""
            }
        }
        media.onReduceLoad = { [weak self, weak viewer] cause in
            DispatchQueue.main.async {
                // Network reductions from the media session follow a keyframe that UDP could not deliver.
                guard let self, let viewer, self.viewerSession === viewer else { return }
                if cause == .network {
                    self.portMappings.noteVideoPressure()
                    self.services.fileTransferTraffic.noteVideoPressure()
                }
                guard let next = viewer.mediaQuality?.reduceLoad(for: cause, severe: cause == .network, now: SessionClock.now) else { return }
                self.applyAutomaticMediaSettings(next)
            }
        }
        media.onSample = { [weak self, weak viewer] sample in
            DispatchQueue.main.async {
                guard let self, let viewer, self.viewerSession === viewer else { return }
                if viewer.videoRoute == .peer {
                    (viewer.mediaRelayBridge ?? viewer.relayBridge)?.observeMediaLoss(sample.measuredLoss)
                } else {
                    (viewer.mediaRelayBridge ?? viewer.relayBridge)?.observeMediaLoss(nil)
                }
                self.portMappings.observeVideo(sample)
                guard let next = viewer.mediaQuality?.observe(sample, now: SessionClock.now) else { return }
                self.applyAutomaticMediaSettings(next)
            }
        }
        if relayRouting {
            if !viewer.usesRelayControl, viewer.directProxy == nil, viewer.relayTargetVerified, !OutboundProxyRouting.required(.relay),
               let relay = target.relay, relay.strategy == .automatic, let access = target.relayAccessKey {
                media.prepareAlternateDatagramPath = { [weak self, weak viewer, weak media] completion in
                    DispatchQueue.main.async {
                        guard let self, let viewer, self.viewerSession === viewer, self.active else { completion(nil); return }
                        do {
                            viewer.mediaRelayBridge?.stop()
                            let scoped = try target.accountRelayID.map { id in
                                try self.relayCredentials(for: relay.endpoint, requiring: id)
                            } ?? nil
                            let bridge = try RelayViewerBridge(endpoint: relay.endpoint,
                                credential: .accessKey(scoped?.accessKey ?? access), deviceID: relay.deviceID,
                                trustedCertificate: scoped == nil ? target.relayCertificate : scoped?.certificate,
                                leafPin: scoped == nil ? target.relayLeafPin : scoped?.leafPin,
                                peerAssist: self.effectiveRelayPeerAssist)
                            viewer.mediaRelayBridge = bridge
                            self.observePeerPath(bridge, viewer: viewer)
                            bridge.onReady = { [weak self, weak viewer, weak bridge] port in
                                DispatchQueue.main.async {
                                    guard let self, let viewer, let bridge, self.viewerSession === viewer,
                                          viewer.mediaRelayBridge === bridge, self.active else { completion(nil); return }
                                    guard bridge.datagramsAvailable else {
                                        viewer.mediaRelayBridge = nil; bridge.stop(); completion(nil); return
                                    }
                                    completion(MediaSession.DatagramEndpoint(host: "127.0.0.1", port: port,
                                                                             retire: { [weak bridge] in bridge?.retireDatagramPath() }))
                                }
                            }
                            bridge.onClose = { [weak self, weak viewer, weak bridge, weak media] _ in
                                DispatchQueue.main.async {
                                    guard let self, let viewer, let bridge, self.viewerSession === viewer,
                                          viewer.mediaRelayBridge === bridge else { return }
                                    viewer.mediaRelayBridge = nil
                                    media?.alternateDatagramPathClosed(); completion(nil)
                                }
                            }
                            bridge.onDatagramFailure = { [weak media] _ in media?.networkPathChanged() }
                            bridge.start()
                        } catch { completion(nil) }
                    }
                }
            }
            let controlBridge = viewer.relayBridge
            controlBridge?.onDatagramFailure = { [weak media] _ in media?.networkPathChanged() }
            media.onDatagramPathRetired = { [weak controlBridge] in controlBridge?.retireDatagramPath() }
            media.onReliablePathFailure = { [weak self, weak viewer, weak peer] in
                DispatchQueue.main.async {
                    guard let self, let viewer, let peer, self.viewerSession === viewer, self.peer === peer,
                          !self.systemSleeping, !self.idlePolicy.isPaused, !self.pauseTransmission.desiredPaused else { return }
                    if !viewer.usesRelayControl, (viewer.directProxy == nil || OutboundProxyRouting.required(.relay)),
                       viewer.relayTargetVerified, target.relay?.strategy == .automatic,
                       self.effectiveAutoReconnect || !viewer.mediaCommitted {
                        // A recent relay fallback failed: keep recovering over the direct route instead of alternating.
                        guard self.relayFallbackCooldown.allows(now: SessionClock.now) else { return }
                        viewer.relayFallbackRequested = true
                        peer.close("直连视频持续无法交付，改用可靠中继连接", retryable: true)
                    } else {
                        peer.close("视频持续无法交付，请检查网络或中继节点后重新连接")
                    }
                }
            }
        }
        media.start()
    }

    private static func mediaRouteLabel(_ value: String, relayed: Bool, dialBack: Bool) -> String {
        guard relayed else { return dialBack ? AccountRouteRunner.dialBackMediaLabel(value) : value }
        switch value {
        case "UDP 视频", "TCP 视频", "TCP 兼容模式": return "中继 " + value
        default: return value
        }
    }

    private func observePeerPath(_ bridge: RelayViewerBridge, viewer: ViewerSession) {
        // Account, private and media-only bridges all forward on the same
        // boundary. The channel alone cannot distinguish punched UDP bytes.
        connectionDiagnostics?.attachRelayTrafficCounter(bridge.peerTraffic)
        // A new lease starts on the relay even if its predecessor had confirmed a punched path.
        setPeerPathDiagnostic(nil)
        setPeerPath(.relay, role: .viewer)
        bridge.onPeerProbe = { DiagnosticLog.shared.recordPeerProbe($0, role: .viewer) }
        bridge.onPeerPath = { [weak self, weak viewer, weak bridge] state in
            DispatchQueue.main.async {
                guard let self, let viewer, let bridge, self.viewerSession === viewer,
                      viewer.relayBridge === bridge || viewer.mediaRelayBridge === bridge else { return }
                self.setPeerPath(state, role: .viewer)
            }
        }
        bridge.onPeerPathDiagnostic = { [weak self, weak viewer, weak bridge] diagnostic in
            DispatchQueue.main.async {
                guard let self, let viewer, let bridge, self.viewerSession === viewer,
                      viewer.relayBridge === bridge || viewer.mediaRelayBridge === bridge else { return }
                self.setPeerPathDiagnostic(diagnostic)
            }
        }
        bridge.onServerInfo = { [weak self, weak viewer, weak bridge] version, capabilities in
            DispatchQueue.main.async {
                guard let self, let viewer, let bridge, self.viewerSession === viewer,
                      viewer.relayBridge === bridge || viewer.mediaRelayBridge === bridge else { return }
                self.publishRelayNodeInfo(bridge.endpoint, version: version, capabilities: Set(capabilities))
            }
        }
        bridge.onTicketRateLimit = { [weak self, weak viewer, weak bridge] _ in
            DispatchQueue.main.async {
                guard let self, let viewer, let bridge, self.viewerSession === viewer,
                      viewer.relayBridge === bridge || viewer.mediaRelayBridge === bridge else { return }
                self.syncRelayTicketBitrateLimit(for: viewer)
            }
        }
    }

    private func videoRoute(for viewer: ViewerSession) -> MediaSession.VideoRoute {
        viewer.videoPath.videoRoute(relayControl: viewer.usesRelayControl, directPeer: peerPathState.isDirect)
    }

    private func activeRelayVideoBudget(for viewer: ViewerSession, ladder: [Int]) -> (rung: Int, fractional: Int?)? {
        guard activeRouteBenchmarkOverride == nil, viewer.videoRoute == .relay else { return nil }
        let kbps = (viewer.mediaRelayBridge ?? viewer.relayBridge)?.ticketRateLimitKbps
        return RelayTicketRateLimit.videoBudget(forTicketKbps: kbps, ladder: ladder)
    }

    private func syncRelayTicketBitrateLimit(for viewer: ViewerSession) {
        guard viewerSession === viewer, viewer.mediaQuality != nil else { return }
        let now = SessionClock.now
        let route = videoRoute(for: viewer)
        var fallbackMaximum: Int?
        if viewer.videoRoute != route {
            viewer.videoRoute = route
            viewer.mediaQuality?.videoRouteChanged(now: now)
            if route == .relay, activeRouteBenchmarkOverride == nil {
                fallbackMaximum = viewer.usesRelayControl ? viewer.startingBitrateRoute.map {
                    startingBitrates.maximum(route: $0, fallback: MediaQualityPolicy.relayStartingMegabits, now: now)
                } : nil
                fallbackMaximum = fallbackMaximum ?? MediaQualityPolicy.relayStartingMegabits
            }
        }
        let bitRates = supportsAdaptiveVideo ? StreamSettings.adaptiveBitRates : viewerBitRates
        let budget = activeRelayVideoBudget(for: viewer, ladder: bitRates)
        if let next = viewer.mediaQuality?.setRouteBitrateLimit(budget?.rung,
            subMegabitKbps: viewer.supportsSubMegabitVideo ? budget?.fractional : nil, fallbackMaximum: fallbackMaximum, now: now) {
            applyAutomaticMediaSettings(next)
        }
    }

    private static func lossLabel(_ fraction: Double) -> String {
        fraction > 0 && fraction < 0.001 ? "丢包 <0.1%" : String(format: "丢包 %.1f%%", fraction * 100)
    }

    private func setMediaRoute(_ label: String) {
        mediaRouteValue = label
        let status = Self.peerRouteLabel(label, peerPath: peerPathState)
        if mediaTransportStatus != status { mediaTransportStatus = status }
        refreshRelayPeerStatus()
    }

    // The bridge reports its outer path from real authenticated traffic; the label changes only once
    // the direct path was nominated and confirmed, and returns as soon as video is back on the node.
    private func setPeerPath(_ state: RelayPeerPathState, role: DiagnosticLog.Role) {
        guard state != peerPathState else { return }
        let wasDirect = peerPathState.isDirect
        let isDirect = state.isDirect
        peerPathState = state
        connectionDiagnostics?.setPeerPath(state)
        if role == .viewer {
            let activeBridge = viewerSession.mediaRelayBridge ?? viewerSession.relayBridge
            if wasDirect != isDirect {
                viewerSession.media?.outerPeerPathChanged(direct: isDirect,
                                                          localLAN: isDirect && activeBridge?.isDirectPrivateLAN == true)
            }
            syncRelayTicketBitrateLimit(for: viewerSession)
        } else if wasDirect != isDirect {
            hostSession.media?.outerPeerPathChanged(direct: isDirect)
        }
        refreshRelayPeerStatus()
        if !mediaRouteValue.isEmpty {
            let status = Self.peerRouteLabel(mediaRouteValue, peerPath: state)
            if mediaTransportStatus != status { mediaTransportStatus = status }
        }
        var values: [DiagnosticLog.Field: Int] = [.peerPath: state.diagnosticCode]
        if case .direct(let kind) = state { values[.candidateKind] = kind == .host ? 1 : kind == .srflx ? 2 : 3 }
        let phase: DiagnosticLog.State
        switch state {
        case .relay: phase = .disabled
        case .checking: phase = .requested
        case .direct: phase = .ready
        case .relayFaster: phase = .rejected
        case .unreachable: phase = .failed
        }
        DiagnosticLog.shared.record(.peerPathChanged, role: role, state: phase, values: values)
    }

    private func setPeerPathDiagnostic(_ diagnostic: RelayPeerPathDiagnostic?) {
        peerPathDiagnostic = diagnostic
        refreshRelayPeerStatus()
    }

    private func refreshRelayPeerStatus() {
        let description: String
        if mediaRouteValue != "中继 UDP 视频" {
            description = ""
        } else if effectiveRelayPeerAssist == .off {
            description = "已关闭打洞，视频经中继"
        } else if peerPathState == .unreachable, peerPathDiagnostic == .localNetworkBlocked {
            description = "局域网直连受阻，请检查系统「本地网络」权限、防火墙或路由器隔离（当前视频经中继）"
        } else if peerPathState == .relay, peerPathDiagnostic == .peerAndRelayUnsupported {
            description = "对端与中继节点版本较旧，未启用打洞辅助（视频经中继）"
        } else {
            description = Self.peerPathDescription(peerPathState)
        }
        if relayPeerStatus != description { relayPeerStatus = description }
    }

    private static func peerRouteLabel(_ label: String, peerPath: RelayPeerPathState) -> String {
        guard label == "中继 UDP 视频", case .direct = peerPath else { return label }
        return "P2P UDP 视频"
    }

    private static func peerPathDescription(_ state: RelayPeerPathState) -> String {
        switch state {
        case .relay: return "视频经中继"
        case .checking: return "正在尝试打洞…"
        case .direct(.host): return "P2P 已打通 · 网卡地址"
        case .direct(.srflx): return "P2P 已打通 · 公网映射"
        case .direct(.prflx): return "P2P 已打通 · 对端映射"
        case .relayFaster: return "中继延迟或丢包更低，视频保持中继"
        case .unreachable: return "未能打通或 P2P 中断，视频经中继，稍后重试"
        }
    }

    private static func mediaPathCode(_ value: String) -> Int? {
        switch value { case "UDP 视频", "中继 UDP 视频": return 1; case "TCP 视频": return 2; case "TCP 兼容模式": return 3; default: return nil }
    }

    private func recordMediaRoute(_ value: String, role: DiagnosticLog.Role, relayed: Bool, dialBack: Bool) {
        guard relayEnabled || relayed || dialBack, let path = Self.mediaPathCode(value) else { return }
        DiagnosticLog.shared.record(.mediaRouteChanged, role: role, state: .ready,
                                    values: [.relayControl: relayed ? 1 : 0, .relayVideo: relayed || value == "中继 UDP 视频" ? 1 : 0, .videoPath: path])
    }

    // Route changes are rare; their cause explains UDP/TCP alternation that route snapshots alone cannot.
    private func recordMediaPathSwitch(_ value: String, cause: MediaSwitchCause, relayed: Bool) {
        guard let path = Self.mediaPathCode(value) else { return }
        var values: [DiagnosticLog.Field: Int] = [.relayControl: relayed ? 1 : 0, .videoPath: path, .switchCause: cause.diagnosticCode]
        // UDP loss just before leaving UDP explains many fallbacks; absent when the previous path was TCP.
        if let mediaLossFraction { values[.lossPermille] = Int((mediaLossFraction * 1000).rounded()) }
        DiagnosticLog.shared.record(.mediaPathSwitch, role: .viewer, state: .requested, values: values)
    }

    private func applyAutomaticMediaSettings(_ settings: StreamSettings) {
        guard viewerMayTuneVideo, var tuning = videoTuning,
              tuning.pending == nil, tuning.desired == tuning.applied.settings, tuning.desiredChroma == tuning.appliedChroma else {
            viewerSession.mediaQuality?.rejectPending(now: SessionClock.now)
            return
        }
        do { try tuning.choose(settings) }
        catch { viewerSession.mediaQuality?.rejectPending(now: SessionClock.now); return }
        if let trueColor = viewerSession.mediaQuality?.pendingTrueColor { tuning.chooseChromaSubsampling(trueColor ? .yuv444 : .yuv420) }
        viewerSession.automaticVideoSettings = settings
        viewerSession.automaticVideoAdjustment = viewerSession.mediaQuality?.lastAdjustment
        videoTuning = tuning
        sendNextVideoSettings()
    }

    private func sendCursorRequest() {
        guard mode == .viewer, connected, viewerMayViewVideo, supportsIndependentCursor, let peer,
              viewerSession.mediaCommitted, viewerSession.cursorRequestID == nil,
              viewerSession.cursorConfigured || videoTuning?.pending == nil else { return }
        let viewer = viewerSession, id = UUID()
        viewer.cursorConfigured = true
        viewer.cursorRequestID = id
        viewer.cursorRequestedEnabled = lowLatencyCursorEnabled
        cursorStatus = "正在切换光标…"
        do { peer.send(try CursorControl(.request, requestID: id, enabled: lowLatencyCursorEnabled).message()) }
        catch { peer.close(error.localizedDescription); return }
        armViewerCursorTimeout(id: id, viewer: viewer, peer: peer)
    }

    private func armViewerCursorTimeout(id: UUID, viewer: ViewerSession, peer: Peer) {
        viewer.cursorTimeout?.cancel()
        viewer.cursorTimeout = Task { [weak self, weak viewer, weak peer] in
            do { try await Task.sleep(for: .seconds(25)) } catch { return }
            guard let self, let viewer, let peer, self.viewerSession === viewer,
                  viewer.cursorRequestID == id else { return }
            peer.close("光标模式切换超时，重新建立会话", retryable: true)
        }
    }

    private func applyHostCursorRequest(_ request: CursorControl, peer: Peer) {
        let host = hostSession
        guard let id = request.requestID, host.cursorTask == nil, let streamer = host.streamer else { return }
        let capture = host.captureTask, settings = host.settingsTask, pause = host.pauseTask,
            effects = host.effectsTask, display = host.displayTask, audio = host.audioTask
        let token = generation
        host.cursorTask = Task { [weak self, weak host, weak peer] in
            guard let self, let host, let peer else { return }
            defer { if self.hostSession === host { host.cursorTask = nil } }
            await capture?.value; await settings?.value; await pause?.value; await effects?.value; await display?.value; await audio?.value
            guard self.hostSession === host, self.peer === peer, self.generation == token, !Task.isCancelled else { return }
            guard host.cursorEpoch < UInt32.max else { peer.close("光标模式代次已耗尽，请重新连接", retryable: true); return }
            await self.suspendMediaForConfiguration(host.media)
            guard self.hostSession === host, self.peer === peer, !Task.isCancelled else { return }
            host.cursorSampler?.stop()
            var reason: CursorControl.Reason?
            // Restore the physical cursor before any frame can include it again.
            if !request.enabled, let error = host.effects?.setIndependentCursor(false) {
                peer.close("本机光标恢复失败，正在结束共享：\(error)", retryable: true)
                return
            }
            do {
                try await streamer.setCursorIncluded(!request.enabled)
                host.cursorEnabled = request.enabled
                if host.paused { reason = .waitingForResume }
            } catch {
                guard self.hostSession === host, self.peer === peer, !Task.isCancelled else { return }
                guard let actual = streamer.currentCursorIncluded else {
                    peer.close("无法确认光标采集状态，重新建立会话", retryable: true)
                    return
                }
                host.cursorEnabled = !actual
                reason = .unavailable
            }
            guard self.hostSession === host, self.peer === peer, !Task.isCancelled else { return }
            if let error = host.effects?.setIndependentCursor(host.cursorEnabled), !host.cursorEnabled {
                peer.close("本机光标恢复失败，正在结束共享：\(error)", retryable: true)
                return
            }
            host.cursorEpoch += 1
            host.cursorSubscribed = true
            host.cursorShapeRevision = 0; host.cursorPositionSequence = 0
            do {
                peer.send(try CursorControl(.status, requestID: id, cursorID: host.cursorID,
                    epoch: host.cursorEpoch, enabled: host.cursorEnabled, reason: reason).message())
            } catch { peer.close(error.localizedDescription); return }
            self.startHostCursorSampler(host, peer: peer)
            streamer.resumeAfterReconfiguration()
            if !host.paused { host.media?.resumeAfterConfiguration() }
        }
    }

    func setRelativeMouseEnabled(_ enabled: Bool) {
        let targetValue = enabled && (!connected || (supportsRelativeMouse && !viewerApplications.scoped))
        guard relativeMouseEnabled != targetValue else { return }
        relativeMouseEnabled = targetValue
        canvas.relativeMouseEnabled = targetValue
        if !targetValue { relativeMouseCaptured = false }
    }

    func setInputOnlyEnabled(_ enabled: Bool) {
        guard mode == .viewer, enabled != pauseTransmission.inputOnly else { return }
        if enabled {
            guard inputOnlyAvailable, !pauseTransmission.inputSuspended else { return }
            inputOnlyRestoresRelativeMouse = !relativeMouseEnabled
            setRelativeMouseEnabled(true)
            pauseTransmission.choose(paused: true, keepInput: true)
            sessionPauseStatus = ""
            sendNextSessionPause()
            publishSessionPause()
            mainWindow?.makeFirstResponder(canvas)
            canvas.reconcileRelativeMouseCapture()
        } else {
            resumeIdleTransmission()
        }
    }

    var canSwitchApplicationInputSource: Bool {
        connected && supportsInputActions && viewerApplications.selection != nil
            && viewerApplications.allowsInputSourceSwitch && effectiveViewerCanControl
            && !sessionInputSuspended && !remoteTypingWorking && !desktopActionWorking
    }

    func switchApplicationInputSource() {
        guard canSwitchApplicationInputSource else { return }
        var input = RemoteInput(kind: .switchInputSource)
        input.independentCapsLock = true
        canvas.onInput?(input)
    }

    private func refreshCapsLockActions() {
        let acceptsKeys = effectiveViewerCanControl && !sessionInputSuspended && !desktopActionWorking
        let selection = viewerApplications.selection
        let localInput = acceptsKeys && selection?.windowTitle != nil
            && viewerSession.extensions.capabilities?.negotiated.isSuperset(of: [.applicationText, .remoteApplication, .sessionPermissions]) == true
        canvas.localInputEpoch = localInput ? selection?.epoch : nil
        if !acceptsKeys || localInput { clearApplicationCandidates() }
        canvas.usesCapsLockActions = !localInput && capsLockRunning && capsLockEnabled && supportsInputActions && acceptsKeys
    }

    private func refreshViewerControl() {
        canvas.canControl = effectiveViewerCanControl
        refreshCapsLockActions()
        reconcileInputOnly()
        refreshSystemShortcutCapture()
    }

    /// Leaves input-only control as soon as one of its conditions is gone, so the picture comes back.
    private func reconcileInputOnly() {
        guard mode == .viewer, pauseTransmission.inputOnly else { return }
        let available = inputOnlyAvailable && sessionWindowFocused
        guard pauseTransmission.leaveUnavailableInputOnly(available: available) else { return }
        controlResumption.cancel()
        viewerSession.restoreCanvasFocusAfterIdle = false
        sessionPauseStatus = "正在恢复画面…"
        publishSessionPause()
        sendNextSessionPause()
    }

    /// Two quick presses of the right Command key leave input-only control without leaving full screen.
    private func observeInputOnlyExitKey(_ event: NSEvent) {
        guard pauseTransmission.inputOnly else { inputOnlyExitKeyAt = nil; return }
        guard event.type == .flagsChanged, event.keyCode == 54 else {
            if event.type == .keyDown || event.type == .flagsChanged { inputOnlyExitKeyAt = nil }
            return
        }
        guard event.modifierFlags.contains(.command) else { return }
        if let last = inputOnlyExitKeyAt, event.timestamp - last < 0.45 {
            inputOnlyExitKeyAt = nil
            setInputOnlyEnabled(false)
        } else { inputOnlyExitKeyAt = event.timestamp }
    }

    func setRemoteAudioEnabled(_ enabled: Bool) {
        guard remoteAudioEnabled != enabled else { return }
        remoteAudioEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "remoteAudioEnabled")
        for other in services.otherModels(excluding: self) where !other.connected {
            other.setRemoteAudioEnabled(enabled)
        }
        guard mode == .viewer, connected else { return }
        guard supportsRemoteAudio else {
            remoteAudioStatus = "对端版本不支持远端声音回传"
            return
        }
        if !enabled {
            viewerSession.audioPlayer?.stop()
            remoteAudioStreaming = false
            remoteAudioStatus = "正在关闭远端声音…"
        } else {
            remoteAudioStatus = "正在开启远端声音…"
        }
        sendRemoteAudioRequest()
    }

    private func sendRemoteAudioRequest() {
        guard mode == .viewer, connected, supportsRemoteAudio, let peer,
              viewerSession.audioRequestID == nil else { return }
        let viewer = viewerSession
        let id = UUID()
        let desired = remoteAudioEnabled
        viewer.audioRequestID = id
        viewer.audioRequestedEnabled = desired
        remoteAudioWorking = true
        do {
            peer.send(try RemoteAudioControl.request(
                id: id,
                enabled: desired,
                redundantOpus: desired ? true : nil
            ).message())
        } catch {
            viewer.audioRequestID = nil
            remoteAudioWorking = false
            remoteAudioStatus = error.localizedDescription
            return
        }
        viewer.audioTimeout?.cancel()
        viewer.audioTimeout = Task { [weak self, weak viewer, weak peer] in
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            guard let self, let viewer, let peer, self.viewerSession === viewer,
                  viewer.audioRequestID == id, self.peer === peer else { return }
            viewer.audioRequestID = nil
            viewer.audioTimeout = nil
            self.remoteAudioWorking = false
            self.remoteAudioStatus = "远端声音切换超时，请稍后重试"
        }
    }

    private func applyHostAudioRequest(_ request: RemoteAudioControl, peer: Peer) {
        let host = hostSession
        guard let requestID = request.requestID, let streamer = host.streamer else { return }
        let capture = host.captureTask, settings = host.settingsTask, pause = host.pauseTask,
            cursor = host.cursorTask, effects = host.effectsTask, display = host.displayTask,
            previousAudio = host.audioTask
        let token = generation
        let taskID = UUID()
        host.audioTaskID = taskID
        host.audioTask = Task { [weak self, weak host, weak peer] in
            guard let self, let host, let peer else { return }
            defer {
                if self.generation == token, self.hostSession === host, host.audioTaskID == taskID {
                    host.audioTaskID = nil
                    host.audioTask = nil
                }
            }
            await previousAudio?.value
            await capture?.value
            await settings?.value
            await pause?.value
            await cursor?.value
            await effects?.value
            await display?.value
            guard self.generation == token, self.hostSession === host, self.peer === peer,
                  host.streamer === streamer, !Task.isCancelled else { return }
            if request.enabled && !LoginWindowHost.active {
                guard host.audioEpoch < UInt32.max else {
                    if let reply = try? RemoteAudioControl.status(
                        requestID: requestID,
                        enabled: false,
                        error: "音频会话代次已耗尽，请重新连接"
                    ).message() {
                        peer.send(reply)
                    }
                    return
                }
                let nextEpoch = host.audioEpoch + 1
                let useRedundantOpus = request.redundantOpus == true
                do {
                    let media = host.media
                    let sender = try HostAudioSender(
                        epoch: nextEpoch,
                        piggybackPreviousFrame: useRedundantOpus
                    ) { [weak media, weak peer, inputGate = host.inputGate] packet in
                        guard inputGate.allowsManagedTraffic() else { return }
                        if let media {
                            _ = media.sendAudioPacket(packet)
                        } else if let peer, peer.queuedSendBytes <= MediaSession.maximumTCPAudioFallbackPendingBytes {
                            peer.send(Message(.audioFrame, packet.encode()))
                        }
                    }
                    sender.setPaused(host.paused)
                    streamer.onAudioSample = { [weak sender] sample in
                        sender?.enqueue(sample)
                    }
                    do {
                        try await streamer.setAudioCaptureEnabled(true)
                    } catch {
                        streamer.onAudioSample = nil
                        sender.stop()
                        throw error
                    }
                    guard self.generation == token, self.hostSession === host, self.peer === peer,
                          host.streamer === streamer, !Task.isCancelled else {
                        streamer.onAudioSample = nil
                        sender.stop()
                        return
                    }
                    host.audioSender?.stop()
                    host.audioEpoch = nextEpoch
                    host.audioEnabled = true
                    host.audioSender = sender
                    sender.setPaused(host.paused)
                    peer.send(try RemoteAudioControl.status(
                        requestID: requestID,
                        enabled: true,
                        epoch: nextEpoch,
                        magicCookie: sender.magicCookie,
                        redundantOpus: useRedundantOpus ? true : nil
                    ).message())
                } catch {
                    guard self.generation == token, self.hostSession === host, self.peer === peer, !Task.isCancelled else { return }
                    host.audioSender?.stop()
                    host.audioSender = nil
                    host.audioEnabled = false
                    if let reply = try? RemoteAudioControl.status(
                        requestID: requestID,
                        enabled: false,
                        error: error.localizedDescription
                    ).message() {
                        peer.send(reply)
                    }
                }
            } else {
                streamer.onAudioSample = nil
                host.audioSender?.stop()
                host.audioSender = nil
                host.audioEnabled = false
                try? await streamer.setAudioCaptureEnabled(false)
                guard self.generation == token, self.hostSession === host, self.peer === peer, !Task.isCancelled else { return }
                if let reply = try? RemoteAudioControl.status(requestID: requestID, enabled: false).message() {
                    peer.send(reply)
                }
            }
        }
    }

    private func startHostCursorSampler(_ host: HostSession, peer: Peer) {
        host.cursorSampler?.stop()
        guard host.cursorSubscribed, host.cursorEnabled, !host.paused, !host.managedIdleLocked, let display = host.capturedDisplay else { return }
        let epoch = host.cursorEpoch
        let sampler: HostCursorSampler
        if let active = host.applications.active {
            let layout = active.input.layout
            sampler = HostCursorSampler(display: display, cursorProvider: {
                active.target.owner.isActive ? NSCursor.currentSystem : nil
            }, screenFrameProvider: { _ in
                guard let screen = NSScreen.screens.first(where: {
                    ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == active.displayID
                }) else { return nil }
                let bounds = layout.bounds
                return CGRect(x: screen.frame.minX + bounds.minX - layout.display.minX,
                              y: screen.frame.maxY - (bounds.maxY - layout.display.minY),
                              width: bounds.width, height: bounds.height)
            })
        } else {
            sampler = HostCursorSampler(display: display, interval: 1.0 / 60)
        }
        host.cursorSampler = sampler
        sampler.onSample = { [weak self, weak host, weak peer] sample in
            guard let self, let host, let peer, self.hostSession === host, self.peer === peer,
                  host.cursorEpoch == epoch, host.cursorEnabled, !host.paused, host.inputGate.allowsManagedTraffic() else { return }
            guard host.cursorShapeRevision < UInt64.max, host.cursorPositionSequence < UInt64.max else {
                peer.close("光标消息序号已耗尽，请重新连接", retryable: true); return
            }
            do {
                if sample.shapeChanged {
                    host.cursorShapeRevision += 1
                    let shape = try CursorShape(cursorID: host.cursorID, epoch: epoch,
                                                revision: host.cursorShapeRevision, image: sample.image)
                    peer.send(Message(.cursorShape, shape.encode()))
                }
                host.cursorPositionSequence += 1
                let position = try CursorPosition(cursorID: host.cursorID, epoch: epoch,
                    sequence: host.cursorPositionSequence, insideDisplay: sample.insideDisplay, x: sample.x, y: sample.y)
                if host.media?.sendCursorPosition(position) != true {
                    peer.send(Message(.cursorPosition, position.encode()))
                }
            } catch { peer.close(error.localizedDescription) }
        }
        sampler.start()
    }

    /// The nodes a relayed connection may use: the node picked in the form, or every node with a saved
    /// access code, starting with the record's last node until a measurement orders them.
    private func relayRoutes(deviceID: UUID, strategy: RelayConnectionStrategy, preferred: RelayEndpoint?,
                             requiring accountRelayID: String? = nil) throws -> [RelayRoute] {
        if let preferred, let accountRelayID {
            _ = try relayCredentials(for: preferred, requiring: accountRelayID)
        }
        var endpoints = relayNodes.compactMap { try? RelayEndpoint(address: $0) }
        if let choice = endpoints.first(where: { $0.address == relayNodeChoice }) { endpoints = [choice] }
        else if let preferred { endpoints.removeAll { $0 == preferred }; endpoints.insert(preferred, at: 0) }
        var routes: [RelayRoute] = []
        for endpoint in endpoints {
            let required = endpoint == preferred ? accountRelayID : nil
            guard let credentials = try relayCredentials(for: endpoint, requiring: required) else { continue }
            routes.append(RelayRoute(info: try RelayConnectionInfo(endpoint: endpoint, deviceID: deviceID, strategy: strategy),
                                     credentials: credentials))
        }
        guard !routes.isEmpty else { throw DeskError.invalid("此中继节点尚未保存接入码，请打开中继设置") }
        return routes
    }

    /// Refresh reachability on each reconnect without broadening the connection's candidate set.
    private func orderRelayRoutes(_ target: Target) {
        guard relaySelectionTask == nil else { return }
        connectionDiagnostics?.waiting(.negotiating)
        let token = generation
        let revision = services.relayRouteRevision
        let endpoints = target.relayRoutes.map(\.info.endpoint)
        active = true; working = true
        controlTransportStatus = "正在选择中继节点"
        status = "正在测量 \(endpoints.count) 个中继节点的连接质量…"
        relaySelectionTask = Task { [weak self] in
            let results = await RelayNodeProbe.measure(endpoints, attempts: 2, timeout: 1.2)
            guard let self, !Task.isCancelled, self.generation == token else { return }
            self.relaySelectionTask = nil
            guard self.active, self.peer == nil, !self.systemSleeping else { return }
            guard self.services.relayRouteRevision == revision else {
                self.stopForRelayConfigurationChange()
                return
            }
            self.record(results)
            let online = target.relay.flatMap { relay in
                self.hasFreshRelayPresence(for: relay.deviceID) ? self.targetRelayOnlineByNode[relay.deviceID] : nil
            } ?? [:]
            let presence = Dictionary(uniqueKeysWithValues: endpoints.map { endpoint in
                let value: RelayNodeProbe.Presence
                switch online[endpoint.address].flatMap({ $0 }) {
                case true?: value = .online
                case false?: value = .offline
                case nil:
                    value = target.knownHostRelayDigests.contains(RelayNodeNaming.endpointDigest(endpoint))
                        ? .sharedConfiguration : .unknown
                }
                return (endpoint, value)
            })
            let ranked = RelayNodeProbe.ranked(endpoints, by: results, presence: presence)
            var ordered = target
            ordered.relayRoutes = ranked.compactMap { candidate in
                target.relayRoutes.first { $0.info.endpoint == candidate.endpoint }
            }
            ordered.relayRoutesOrdered = true
            ordered.routeSelectionReason = ranked.first?.reason
            if let best = ordered.relayRoutes.first { ordered = ordered.using(best) }
            self.target = ordered
            self.beginConnection(ordered)
        }
    }

    /// After a node could not reach the target before the desktop stream, tries the next node.
    private func failOverRelay(from target: Target, reason: String, error: Error?) -> Bool {
        guard relaySelectedForTarget, let current = target.relay?.endpoint,
              let index = target.relayRoutes.firstIndex(where: { $0.info.endpoint == current }),
              index + 1 < target.relayRoutes.count else { return false }
        var next = target.using(target.relayRoutes[index + 1])
        next.routeSelectionReason = (error as? RelayServiceError) == .capacity ? .relayCapacityFallback : .routeFallback
        self.target = next
        let name = next.relay.map { relayNodeDisplayName($0.endpoint.address) } ?? "下一个节点"
        status = "\(relayNodeDisplayName(current.address)) 未接通（\(reason)），改用 \(name)…"
        DiagnosticLog.shared.record(.relayRegistration, role: .viewer, state: .rejected)
        beginConnection(next)
        return true
    }

    private func stopForRelayConfigurationChange() {
        let message = "中继配置已更新，请从连接列表重新发起"
        lastSessionLaunch = nil
        stop(reason: message)
        connectionError = message
    }

    private func relayConnectionFailure(_ error: Error, endpoint: RelayEndpoint) -> String {
        guard (error as? RelayServiceError) == .offline else { return error.localizedDescription }
        return "被控端未在此中继节点（\(relayNodeDisplayName(endpoint.address))）登记，请确认被控端也已添加该节点并开启共享"
    }

    private func beginConnection(_ target: Target) {
        guard peer == nil, !systemSleeping, !expireHostUpdateWaitIfNeeded() else { return }
        if reconnecting, !isAwaitingHostUpdateRestart {
            _ = idlePolicy.tick(now: SessionClock.now, attended: sessionWindowAttended)
            if idlePolicy.isPaused { deferReconnectForIdle("离开窗口 10 分钟"); return }
        }
        reconnectWait = nil
        if let attempt = accountAttempt {
            beginAccountConnection(attempt)
            return
        }
        if activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                reason: "远程桌面连接保活")
        }
        if relaySelectedForTarget, let relay = target.relay, let access = target.relayAccessKey {
            if let revision = target.relayRouteRevision, revision != services.relayRouteRevision {
                stopForRelayConfigurationChange()
                return
            }
            if target.relayRoutes.count > 1, !target.relayRoutesOrdered { orderRelayRoutes(target); return }
            let viewer = viewerSession
            guard viewer.relayBridge == nil else { return }
            connectionDiagnostics?.waiting(.negotiating, node: relay.endpoint.address)
            do {
                let scoped = try target.accountRelayID.map { id in
                    try relayCredentials(for: relay.endpoint, requiring: id)
                } ?? nil
                let bridge = try RelayViewerBridge(endpoint: relay.endpoint, credential: .accessKey(scoped?.accessKey ?? access),
                    deviceID: relay.deviceID, udpEnabled: !effectiveMediaTCPOnly,
                    trustedCertificate: scoped == nil ? target.relayCertificate : scoped?.certificate,
                    leafPin: scoped == nil ? target.relayLeafPin : scoped?.leafPin, peerAssist: effectiveRelayPeerAssist)
                viewer.relayBridge = bridge; viewer.usesRelayControl = true
                observePeerPath(bridge, viewer: viewer)
                active = true; working = true
                controlTransportStatus = "正在接通中继"
                status = viewerSession.awaitingHostUpdate?.status ?? "正在通过 \(relayNodeDisplayName(relay.endpoint.address)) 接通目标设备…"
                let token = generation
                bridge.onReady = { [weak self, weak viewer, weak bridge] port in
                    DispatchQueue.main.async {
                        guard let self, let viewer, let bridge, self.generation == token, self.viewerSession === viewer,
                              viewer.relayBridge === bridge, self.active else { return }
                        self.beginPeerConnection(target, host: "127.0.0.1", port: port, viaRelay: true)
                    }
                }
                bridge.onClose = { [weak self, weak viewer, weak bridge] error in
                    DispatchQueue.main.async {
                        guard let self, let viewer, let bridge, self.generation == token, self.viewerSession === viewer,
                              viewer.relayBridge === bridge, self.active else { return }
                        let serviceError = error as? RelayServiceError
                        let retryable = serviceError?.retryable ?? (error as? RelayTransportError)?.retryable ?? (error as? OutboundProxy.Failure)?.retryable ?? false
                        let reason = self.relayConnectionFailure(error, endpoint: relay.endpoint)
                        if let peer = self.peer {
                            if bridge.failedBeforeDesktopStream { peer.close(reason, retryable: retryable) }
                        } else {
                            if self.expireHostUpdateWaitIfNeeded() { return }
                            if let update = self.viewerSession.awaitingHostUpdate, retryable {
                                self.clearSession()
                                self.scheduleReconnect(update.status)
                                return
                            }
                            self.recordDisconnect(reason); self.clearSession()
                            if !self.isAwaitingHostUpdateRestart, retryable || !target.reuseSavedRecord,
                               self.failOverRelay(from: target, reason: reason, error: error) { return }
                            if retryable, self.effectiveAutoReconnect, self.target != nil,
                               serviceError != .offline || !target.reuseSavedRecord || self.reconnecting {
                                if relay.strategy == .automatic, !target.address.isEmpty,
                                   OutboundProxyRouting.allowsFallback(from: .relay, to: target.tailnetHost == nil ? .direct : nil) {
                                    self.relaySelectedForTarget = false; self.relayFallbackFailed()
                                }
                                self.scheduleReconnect(reason)
                            } else { self.stop(reason: reason); self.status = reason; self.connectionError = reason }
                        }
                    }
                }
                bridge.start()
            } catch { stop(reason: error.localizedDescription); status = error.localizedDescription; connectionError = error.localizedDescription }
            return
        }
        connectionDiagnostics?.waiting(.negotiating)
        if target.tailnetHost != nil {
            beginTailnetConnection(target)
        } else {
            beginPeerConnection(target, host: target.address, port: target.port, viaRelay: false)
        }
    }

    private func beginTailnetConnection(_ target: Target, fallback: EmbeddedTailnet.BridgeCandidate? = nil) {
        let viewer = viewerSession
        guard let host = target.tailnetHost, viewer.closeTailnetBridge == nil else { return }
        active = true
        working = true
        status = viewer.awaitingHostUpdate?.status ?? "正在通过 Tailscale 连接 \(host)…"
        controlTransportStatus = "正在连接 Tailscale"
        let ready: (EmbeddedTailnet.Bridge) -> Void = { [weak self, weak viewer] bridge in
            guard let self, let viewer, self.viewerSession === viewer else { return }
            viewer.tailnetBridge = bridge
            self.beginPeerConnection(target, host: "127.0.0.1", port: bridge.localPort, viaRelay: false)
        }
        let failed: (String) -> Void = { [weak self, weak viewer] reason in
            guard let self, let viewer, self.viewerSession === viewer else { return }
            if let peer = self.peer {
                peer.close(reason, retryable: true)
                return
            }
            if self.expireHostUpdateWaitIfNeeded() { return }
            if self.reconnecting, self.effectiveAutoReconnect || self.isAwaitingHostUpdateRestart, self.services.tailnet.hasAnyEnabledNode {
                self.clearSession()
                self.scheduleReconnect(reason)
            } else {
                self.stop(reason: reason)
                self.status = reason
                self.connectionError = reason
            }
        }
        let routeChanged: (String?, String?) -> Void = { [weak self, weak viewer] path, relay in
            guard let self, let viewer, self.viewerSession === viewer else { return }
            self.connectionDiagnostics?.setTailnetPath(peerPath: path, relay: relay)
        }
        if let fallback {
            viewer.closeTailnetBridge = services.tailnet.bridge(host: host, port: target.port, candidate: fallback,
                ready: ready, failed: failed, peerRouteChanged: routeChanged)
        } else {
            viewer.closeTailnetBridge = services.tailnet.bridge(host: host, port: target.port,
                preferredSource: target.preferredTailnetSource, preferredControlURL: target.preferredTailnetControlURL,
                ready: ready, failed: failed, peerRouteChanged: routeChanged)
        }
    }

    private func beginPeerConnection(_ target: Target, host: String, port: UInt16, viaRelay: Bool) {
        guard peer == nil, !systemSleeping, !expireHostUpdateWaitIfNeeded() else { return }
        let diagnostics = PerformanceDiagnostics(enabled: performanceDiagnosticsEnabled)
        let accountLine = accountAttempt?.lease?.route.kind == .line
        // The session's sockets end at the loopback side of a link the host dialled.
        let dialBack = accountAttempt?.lease?.reverse != nil
        let wallTile = screenWallTile
        let applicationOnly = wallTile == nil && lastSessionLaunch?.applicationOnly == true
        let parameters: NWParameters
        if wallTile != nil {
            guard let wallParameters = try? MediaSecureTransport.tlsParameters(key: target.key, roles: [.screenWall]) else {
                stop(reason: "屏幕墙需要账号会话凭据")
                connectionError = "屏幕墙需要账号会话凭据"
                return
            }
            parameters = wallParameters
        } else if applicationOnly {
            do {
                parameters = try MediaSecureTransport.tlsParameters(key: target.key, roles: [.applicationOnly])
            } catch {
                stop(reason: error.localizedDescription)
                connectionError = error.localizedDescription
                return
            }
        } else {
            parameters = SecureTransport.parameters(key: target.key, responsiveAcknowledgements: true)
        }
        let directProxy: OutboundProxy?
        let endpoint: NWEndpoint
        do {
            directProxy = viaRelay || target.tailnetHost != nil || accountLine || dialBack ? nil : try OutboundProxyRouting.proxy(.direct)
            let port = NWEndpoint.Port(rawValue: port)!
            endpoint = try directProxy?.endpoint(for: host, port: port, using: parameters)
                ?? .hostPort(host: NWEndpoint.Host(host), port: port)
        } catch {
            let message = error.localizedDescription
            stop(reason: message); connectionError = message; status = message
            return
        }
        let connection = NWConnection(to: endpoint, using: parameters)
        let ackStretchingDisabled = (connection.parameters.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options)?.disableAckStretching
        let handshakeTimeout: TimeInterval = accountAttempt?.reusedCredential == true ? 4 : (viaRelay ? 25 : 15)
        let candidate = Peer(connection: connection, idleTimeout: wallTile == nil ? 30 : 8, handshakeTimeout: handshakeTimeout,
                             heartbeatInterval: wallTile == nil ? 5 : 2, diagnostics: diagnostics,
                             transportDiagnosticsSupported: !viaRelay && target.tailnetHost == nil && !accountLine && !dialBack && directProxy == nil,
                             usesProxy: directProxy != nil, requireApplicationOnly: applicationOnly)
        attachPerformanceDiagnostics(diagnostics, role: .viewer)
        DiagnosticLog.shared.record(.connectionStarted, role: .viewer, state: .requested)
        trafficSession = makeTrafficSession(for: candidate, endpoint: target.trafficEndpoint)
        let history = trafficHistoryStore
        trafficHistoryStatus = viaRelay ? "按连接目标累计（经中继）：\(target.trafficEndpoint.label)"
            : "按连接地址＋目标端口累计：\(target.trafficEndpoint.label)"
        viewerPeer = candidate
        let channel = makeDataChannel(for: candidate)
        dataChannel = channel
        active = true
        working = true
        let viewer = viewerSession
        viewer.directProxy = directProxy
        viewer.usesRelayControl = viaRelay; viewer.transportHost = host; viewer.transportPort = port
        viewer.helloReceived = false
        if wallTile == nil, activeRouteBenchmarkOverride == nil {
            viewer.terminal.register(in: viewer.extensions, allowed: { [weak self] in
                guard let self else { return false }
                return self.connected && self.canControl && !self.viewerViewOnlyLock
            }, activity: { started in
                DiagnosticLog.shared.recordTerminalActivity(started: started, role: .viewer)
            }) { [weak candidate] message in candidate?.send(message) }
            viewer.pdfPrint.register(in: viewer.extensions, allowed: { [weak self, weak viewer] in
                self?.clipboardEnabled == true && viewer?.tools.allows(.filesToViewer) == true
            }, localConfirmation: { [weak self] in
                self?.hasLocalDisplayConfirmation() == true
            }) { [weak candidate] message in candidate?.send(message) }
            viewer.camera.register(in: viewer.extensions, allowed: { [weak viewer] in
                viewer?.tools.allows(.view) == true
            }) { [weak candidate] message in candidate?.send(message) }
            registerInputBlockNotice(in: viewer.extensions)
            viewer.extensions.registerOutbound(.powerActionOutcome)
            viewer.directPaste.register(in: viewer.extensions) { [weak candidate] in candidate?.send($0) }
            viewer.directPaste.notice = { [weak self, weak viewer] message in
                guard let self, self.viewerSession === viewer else { return }
                self.showRemoteTypingNotice(message)
            }
            if displayWindowTarget == nil, accountAttempt?.destination.teamDevice == nil {
                viewer.extensions.registerOutbound(.applicationText)
                viewer.extensions.register(.applicationCandidates, requiring: .applicationCandidates, consent: {
                    .init(hostAllows: true, viewerAllows: true)
                }) { [weak self, weak viewer] message in
                    guard let self, self.viewerSession === viewer, self.controlling, self.effectiveViewerCanControl,
                          !self.sessionInputSuspended, !self.viewerApplications.blocksInput, self.canvas.localInputEpoch == nil,
                          let epoch = self.viewerApplications.selection?.epoch,
                          MacApplicationCandidates.matches(message.payload, epoch: epoch) else { return }
                    self.updateApplicationCandidates(MacApplicationCandidates.decode(message.payload, for: epoch))
                }
                viewer.applications.register(in: viewer.extensions, send: { [weak candidate] in candidate?.send($0) },
                    canSwitch: { [weak self] in
                        guard let self else { return false }
                        return self.connected && self.viewerMayViewVideo && !self.sessionInputSuspended
                            && !self.displaySwitchWorking && !self.desktopActionWorking && !self.unlockWorking
                            && !self.inputOnlyActive && !self.displayOverviewActive && self.viewerReverseShare.phase != .active
                    }, canLaunch: { [weak self] in
                        guard let self else { return false }
                        return self.canControl && self.viewerPermits(.input) && !self.viewerViewOnlyLock
                            && !self.viewerSession.controlHandoff.locallyWithdrawn
                    }, onTimeout: { [weak candidate] in
                        candidate?.close("远程应用画面未就绪，连接已结束", retryable: false)
                    }, change: { [weak self, weak viewer] change in
                        guard let self, self.viewerSession === viewer else { return }
                        self.viewerApplicationChanged(change)
                    })
            }
            if displayWindowTarget == nil, accountAttempt?.destination.teamDevice == nil,
               accountAttempt?.destination.discoversByID != true {
                viewer.serialBridge.register(in: viewer.extensions, allowed: { [weak self, weak viewer] in
                    guard let self, let viewer else { return false }
                    return self.connected && !self.viewerViewOnlyLock && !self.sessionPaused
                        && ScreenLockState.isUnlockedOnConsole && viewer.tools.allows(.input)
                }) { [weak candidate] in candidate?.send($0) }
                viewer.serialBridge.sessionEnded = { [weak viewer] in
                    viewer?.serialPanel?.dismiss()
                    viewer?.serialPanel = nil
                }
                viewer.reverseShare.register(in: viewer.extensions, localApproval: { [weak self] since in
                    guard let self, self.connected, ScreenLockState.isUnlockedOnConsole else { return false }
                    return self.hasLocalDisplayConfirmation(since: since)
                }, shareableContent: { try await Self.loadShareableContent() }, onChange: { [weak self] in
                    guard let self else { return }
                    if self.viewerReverseShare.phase == .active {
                        self.canvas.releaseControl()
                        self.cancelRemoteTypedText()
                    }
                    self.refreshViewerControl()
                    self.publishSessionPause()
                    self.objectWillChange.send()
                }) { [weak candidate] in candidate?.send($0) }
            }
            viewer.extensions.register(.presentation, requiring: .presentation, consent: { [weak self] in
                .init(hostAllows: self?.viewerInPresentation == true, viewerAllows: true)
            }) { [weak self, weak viewer] message in
                guard let self, self.viewerSession === viewer else { return }
                let state = try PresentationSignal.read(message)
                if let current = self.viewerPresentation,
                   current.room != state.room || current.participant != state.participant { return }
                self.viewerPresentation = state
            }
            viewer.controlHandoff.register(in: viewer.extensions, viewer: true, changed: { [weak self] in
                guard let self else { return }
                self.refreshViewerControl()
                self.objectWillChange.send()
            }, withdrawn: { [weak self] in
                self?.canvas.releaseControl()
                self?.cancelRemoteTypedText()
            }) { [weak candidate] in candidate?.send($0) }
            viewer.collaboration.register(in: viewer.extensions, viewer: true) { [weak candidate] message, completion in
                guard let candidate else { completion?(false); return }
                candidate.send(message, completion: completion)
            }
            canvas.collaboration = viewer.collaboration
            viewer.collaboration.layersChanged = { [weak canvas] in canvas?.updateAnnotationLayers() }
            viewer.tools.register(in: viewer.extensions, send: { [weak candidate] message in candidate?.send(message) },
                                  permissionsChanged: { [weak self, weak viewer] removed in
                guard let self, let viewer, self.viewerSession === viewer else { return }
                self.viewerSession.pdfPrint.accessChanged()
                self.viewerSession.serialBridge.accessChanged()
                if removed.contains(.view) {
                    viewer.camera.stop()
                    viewer.pendingVideoPreferenceCanSave = false
                    viewer.pendingPreset = nil
                    viewer.manualVideoChoice = nil
                    self.observedVideoColor = nil
                    self.observedVideoCodec = nil
                }
                self.viewerSession.collaboration.updateSnapshot(self.viewerSession.tools.snapshot)
                viewer.applications.permissionsChanged(mayView: (self.supportsDisplaySwitching || viewer.applications.applicationOnly)
                    && viewer.tools.allows(.view))
                if removed.contains(.input) || !self.effectiveViewerCanControl { self.canvas.releaseControl() }
                self.refreshViewerControl()
                if self.viewerMayViewVideo { self.sendNextSessionPause() }
                self.videoViewPermissionChanged()
                self.objectWillChange.send()
            })
        }
        viewer.extensions.registerLegacy(.controlStatus) { [weak self] message in
            try self?.receiveControlStatusUpdate(message)
        }
        let accountLineName = accountAttempt.flatMap { $0.lease?.route.kind == .line ? $0.label : nil }
        connectionDiagnostics?.attach(channel, relayed: viaRelay, node: target.relay?.endpoint.address,
                                      tailnet: target.tailnetHost != nil && !viaRelay, tailnetSource: viewer.tailnetBridge?.source,
                                      accountLineName: accountLineName)
        candidate.onRoundTripMilliseconds = { [weak self, weak candidate, weak viewer] milliseconds in
            DispatchQueue.main.async {
                guard let self, let candidate, let viewer, self.peer === candidate, self.viewerSession === viewer else { return }
                if let microseconds = Int(exactly: (milliseconds * 1_000).rounded()), microseconds >= 0 {
                    DiagnosticLog.shared.record(.connectionMetrics, role: .viewer, values: [.roundTripMicroseconds: microseconds])
                }
                let latency = String(format: milliseconds < 10 ? "%.1f ms" : "%.0f ms", milliseconds)
                if self.metrics.latency != latency { self.metrics.latency = latency }
                self.connectionDiagnostics?.recordControlRTT(milliseconds)
                if viewer.helloReceived, let attempt = self.accountAttempt { self.refreshAccountPath(attempt) }
                viewer.lastLatencyAt = SessionClock.now
                viewer.media?.recordControlRoundTrip(milliseconds: milliseconds)
                self.viewerQualityPolicy.observeRoundTrip(milliseconds)
                self.considerRelayAutoSwitch(roundTrip: milliseconds)
                self.applyInitialVideoQualityIfReady()
            }
        }
        status = viewer.awaitingHostUpdate?.status ?? (reconnecting ? "正在重新建立加密连接…" : "正在建立加密连接…")
        candidate.onReady = { [weak self, weak candidate, weak viewer] in
            DispatchQueue.main.async {
                guard let self, let candidate, let viewer, self.peer === candidate, self.viewerSession === viewer else { return }
                if self.screenWallTile != nil {
                    guard MediaSecureTransport.negotiatedRole(on: connection) == .screenWall else {
                        candidate.close("对方版本不支持屏幕墙", retryable: false)
                        return
                    }
                }
                viewer.helloDeadline.arm { [weak self, weak candidate, weak viewer] in
                    guard let self, let candidate, let viewer, self.peer === candidate,
                          self.viewerSession === viewer, !viewer.helloReceived else { return }
                    DiagnosticLog.shared.record(.startupTimedOut, role: .viewer, state: .failed,
                        values: [.statusCode: DiagnosticLog.StartupPhase.hello.rawValue])
                    candidate.close("加密连接建立后超过 30 秒未收到共享信息，重新建立会话", retryable: true)
                }
                DiagnosticLog.shared.record(.connectionReady, role: .viewer, state: .ready,
                    values: viaRelay ? [.relayControl: 1] : ackStretchingDisabled.map { [.tcpAckStretchingDisabled: $0 ? 1 : 0] } ?? [:])
                if let attempt = self.accountAttempt {
                    self.controlTransportStatus = attempt.label + " 控制"
                    self.refreshAccountPath(attempt)
                    if let session = attempt.serviceSession {
                        let route: AccountIDConnection.Route = viaRelay ? .relay : .line
                        Task { [weak self, weak attempt, weak candidate] in
                            guard let self, let attempt, let candidate, self.peer === candidate else { return }
                            do {
                                try await AccountIDConnection.begin(session, role: .viewer, route: route,
                                                                    through: self.services.account.bridge)
                            } catch {
                                guard self.accountAttempt === attempt, attempt.serviceSession == session,
                                      self.peer === candidate else { return }
                                candidate.close(error.localizedDescription, retryable: false)
                            }
                        }
                    }
                } else {
                    self.controlTransportStatus = target.tailnetHost != nil
                    ? (viewer.tailnetBridge?.source.title ?? "Tailscale") + " 控制"
                    : (viaRelay ? "中继控制" : "直连控制")
                }
                let selection = self.accountAttempt != nil ? target.routeSelectionReason
                    : (viaRelay ? target.routeSelectionReason ?? .configuredOrder : nil)
                self.connectionDiagnostics?.confirmSelection(selection)
                let proxy = viaRelay ? (try? OutboundProxyRouting.proxy(.relay)) : directProxy
                if let proxy { self.controlTransportStatus += " · " + proxy.kind.title }
                self.status = self.screenWallTile != nil ? QuietDeskText.text("等待对方同意观看…") : viewer.awaitingHostUpdate?.status
                    ?? (viaRelay ? "中继连接已端到端加密，等待画面…" : "连接已加密，等待画面…")
            }
        }
        candidate.onMessageHandled = { [weak self, weak candidate] message, resume in
            do {
                if try channel.receive(message) { resume(); return }
            } catch { candidate?.close(error.localizedDescription); resume(); return }
            DispatchQueue.main.async {
                defer { resume() }
                guard let self, let candidate, self.peer === candidate else { return }
                do {
                    try self.handleViewer(message, peer: candidate)
                    channel.expectFreshFrame(self.pauseTransmission.freshFrameToken, requireEnqueue: self.managedIdleAwaitingFrame)
                } catch {
                    self.recordDiagnosticFailure(.connectionFailed, error: error)
                    candidate.close(error.localizedDescription, retryable: self.viewerSession.awaitingHostUpdate == nil)
                }
            }
        }
        if let wallTile {
            let expectedRelayID = accountAttempt?.lease?.route.relay?.deviceID
            candidate.onMessageHandled = { [weak self, weak wallTile, weak candidate] message, resume in
                DispatchQueue.main.async {
                    guard let self, let wallTile, let candidate, self.peer === candidate else { resume(); return }
                    wallTile.receive(message, peer: candidate, expectedRelayID: expectedRelayID, resume: resume) { hello in
                        viewer.helloDeadline.cancel()
                        viewer.helloReceived = true
                        self.connected = true
                        self.working = false
                        self.remoteName = hello.name
                    }
                }
            }
        }
        candidate.onTrafficDelta = { sent, received in
            channel.recordChannelTraffic(.controlTCP, sent: sent, received: received)
        }
        let relayBridge = viewer.relayBridge
        candidate.onClose = { [weak self, weak candidate, weak relayBridge, weak viewer] originalReason in
            history.requestFlush()
            let relayError = relayBridge?.failedBeforeDesktopStream == true ? relayBridge?.lastFailure : nil
            let retryable = (relayError as? RelayServiceError)?.retryable ?? (relayError as? RelayTransportError)?.retryable ?? (relayError as? OutboundProxy.Failure)?.retryable ?? (candidate?.closeIsRetryable == true)
            let mayTryAlternate = candidate?.closeAllowsAlternateRoute == true
            DispatchQueue.main.async {
                guard let self, let candidate, self.peer === candidate else { return }
                self.connectionDiagnostics?.anonymousExport?.update {
                    if $0.failure == nil {
                        $0.failure = $0.connectedMilliseconds == nil ? .connectionFailed : .interrupted
                    }
                }
                let reason = if let relayError, let endpoint = target.relay?.endpoint {
                    self.relayConnectionFailure(relayError, endpoint: endpoint)
                } else { originalReason }
                if let tile = self.screenWallTile {
                    tile.invalidateImage()
                    self.stop(reason: reason)
                    self.connectionError = reason
                    return
                }
                if self.viewerApplications.scoped {
                    self.recordDisconnect(reason)
                    self.stop(reason: reason)
                    self.connectionError = reason
                    return
                }
                if self.expireHostUpdateWaitIfNeeded() { return }
                if let viewer, !viewer.helloReceived, let fallback = viewer.tailnetBridge?.fallback {
                    self.recordDisconnect(reason)
                    self.clearSession()
                    self.beginTailnetConnection(target, fallback: fallback)
                    return
                }
                if let update = self.viewerSession.awaitingHostUpdate {
                    let wasConnected = self.connected
                    if let account = self.accountAttempt {
                        let rejectedCache = !wasConnected && account.reusedCredential && viewer?.helloReceived != true
                        let crossAccount = account.serviceSession != nil
                        let failedDialBack = self.dialBackFailed(account, wasConnected: wasConnected) && viewer?.helloReceived != true
                        let failedPublicDirect = !wasConnected && viewer?.helloReceived != true && account.lease?.route.kind == .publicDirect
                        // A restarting host drops its in-memory account credentials; never keep retrying a stale cache.
                        account.cache = nil
                        if failedPublicDirect {
                            self.clearSession()
                            if !failedDialBack { account.allowsPublicDirect = false }
                            self.beginAccountConnection(account, reuseCredential: false)
                            return
                        }
                        if rejectedCache && !crossAccount {
                            self.clearSession()
                            self.scheduleReconnect(update.status)
                            return
                        }
                    }
                    // Port refusal while the host relaunches is a network failure even if ordinary
                    // automatic reconnect would stop. Keep authentication and protocol errors terminal.
                    if wasConnected || retryable || (relayError == nil && mayTryAlternate) {
                        self.clearSession()
                        self.scheduleReconnect(update.status)
                    } else {
                        self.recordDisconnect(reason)
                        self.stop(reason: reason)
                        self.status = reason
                        self.connectionError = reason
                    }
                    return
                }
                self.recordDisconnect(reason)
                let wasConnected = self.connected
                if self.viewerInPresentation {
                    self.stop(reason: reason)
                    self.status = reason
                    self.connectionError = reason
                    return
                }
                if let account = self.accountAttempt {
                    let rejectedCache = !wasConnected && account.reusedCredential && viewer?.helloReceived != true
                    let crossAccount = account.serviceSession != nil
                    let failedDialBack = self.dialBackFailed(account, wasConnected: wasConnected) && viewer?.helloReceived != true
                    let failedPublicDirect = !wasConnected && viewer?.helloReceived != true && account.lease?.route.kind == .publicDirect
                    self.clearSession()
                    if let previous = account.restoreRelay, !wasConnected, retryable, viewer?.helloReceived != true {
                        account.restoreRelay = nil
                        account.selectedRelay = previous
                        account.cache = nil
                        self.beginAccountConnection(account, reuseCredential: false)
                    } else if failedDialBack {
                        // The host accepted the offer under this credential, so the link failed, not the credential.
                        self.beginAccountConnection(account)
                    } else if failedPublicDirect {
                        account.allowsPublicDirect = false
                        account.cache = nil
                        self.beginAccountConnection(account, reuseCredential: false)
                    } else if rejectedCache && crossAccount && relayError == nil {
                        account.cache = nil
                        let message = "原有信任无法建立连接，请重新输入对方的验证码。"
                        let nid = account.destination.nid
                        self.stop(reason: message)
                        self.connectionError = message
                        self.idCodeRequested?(nid)
                    } else if rejectedCache && !crossAccount {
                        account.cache = nil
                        self.beginAccountConnection(account, reuseCredential: false)
                    } else if retryable && self.effectiveAutoReconnect {
                        self.scheduleReconnect(reason)
                    } else {
                        self.stop(reason: reason)
                        self.status = reason
                        self.connectionError = reason
                    }
                    return
                }
                let verifiedTarget = viewer?.relayTargetVerified == true
                let mediaFallback = viewer?.relayFallbackRequested == true
                self.clearSession()
                if viaRelay, relayError != nil, !wasConnected, retryable || !target.reuseSavedRecord,
                   self.failOverRelay(from: target, reason: reason, error: relayError) { return }
                if !viaRelay, directProxy == nil || OutboundProxyRouting.required(.relay),
                   mayTryAlternate || mediaFallback, target.relay?.strategy == .automatic,
                   !wasConnected || self.effectiveAutoReconnect || mediaFallback,
                   !wasConnected || verifiedTarget {
                    self.relaySelectedForTarget = true
                    self.relayFallbackAttempted = true
                    // Leaving an established session is a reconnect, so idle pause still defers it.
                    if wasConnected { self.reconnecting = true }
                    self.beginConnection(target)
                } else if retryable, self.effectiveAutoReconnect, self.target != nil,
                          (relayError as? RelayServiceError) != .offline || !target.reuseSavedRecord || wasConnected || self.reconnecting {
                    if viaRelay, target.relay?.strategy == .automatic, !target.address.isEmpty,
                       OutboundProxyRouting.allowsFallback(from: .relay, to: target.tailnetHost == nil ? .direct : nil) {
                        self.relaySelectedForTarget = false; self.relayFallbackFailed()
                    }
                    self.scheduleReconnect(reason)
                } else {
                    self.stop(reason: reason)
                    self.status = reason
                    self.connectionError = reason
                }
            }
        }
        candidate.start()
    }

    private func scheduleReconnect(_ reason: String) {
        reconnectTask?.cancel()
        reconnectWait = nil
        let now = SessionClock.now
        guard !systemSleeping, !expireHostUpdateWaitIfNeeded(now: now) else { return }
        let update = viewerSession.awaitingHostUpdate
        if update == nil {
            _ = idlePolicy.tick(now: now, attended: sessionWindowAttended)
            if idlePolicy.isPaused {
                deferReconnectForIdle(reason)
                return
            }
            if var target, target.relayRoutes.count > 1 {
                target.relayRoutesOrdered = false
                if let first = target.relayRoutes.first { target = target.using(first) }
                self.target = target
            }
        } else {
            reconnectDeferredForIdle = false
            sessionPaused = false
        }
        let ordinaryDelay = retryBackoff.next()
        let delay = update.flatMap { HostUpdateRestartNotice.reconnectDelay(startedAt: $0.startedAt, now: now) } ?? ordinaryDelay
        let wait = ReconnectWait(attempt: retryBackoff.attempt, delay: delay, reason: update?.status ?? reason, now: now)
        reconnectWait = wait
        connectionDiagnostics?.anonymousExport?.update { $0.state = .reconnecting }
        connectionDiagnostics?.waiting(.reconnecting)
        DiagnosticLog.shared.record(.reconnectScheduled, role: .viewer, state: .requested,
            values: [.retryAttempt: retryBackoff.attempt])
        let token = generation
        active = true
        working = true
        reconnecting = true
        status = update?.status ?? wait.status
        reconnectTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(wait.delay)) } catch { return }
            guard let self, self.generation == token, !Task.isCancelled, self.peer == nil,
                  !self.expireHostUpdateWaitIfNeeded(), let target = self.target,
                  self.effectiveAutoReconnect || self.isAwaitingHostUpdateRestart else { return }
            self.beginConnection(target)
        }
    }

    var isAwaitingHostUpdateRestart: Bool {
        guard let update = viewerSession.awaitingHostUpdate else { return false }
        return SessionClock.now < update.deadline
    }

    var hostUpdateReconnectStatus: String? {
        reconnecting ? viewerSession.awaitingHostUpdate?.status : nil
    }

    private func beginHostUpdateWait(_ notice: HostUpdateRestartNotice) {
        guard viewerSession.awaitingHostUpdate == nil else { return }
        // In-memory account session credentials on the host will not survive its restart.
        accountAttempt?.cache = nil
        let update = ViewerSession.HostUpdateWait(version: notice.targetVersion, startedAt: SessionClock.now)
        viewerSession.awaitingHostUpdate = update
        retryBackoff.reset()
        let token = generation
        hostUpdateDeadlineTask = Task { [weak self] in
            while !Task.isCancelled {
                let remaining = update.deadline - SessionClock.now
                if remaining <= 0 {
                    guard let self, self.generation == token else { return }
                    _ = self.expireHostUpdateWaitIfNeeded()
                    return
                }
                do { try await Task.sleep(for: .seconds(remaining)) } catch { return }
            }
        }
    }

    private func clearHostUpdateWait() {
        hostUpdateDeadlineTask?.cancel()
        hostUpdateDeadlineTask = nil
        viewerSession.awaitingHostUpdate = nil
    }

    @discardableResult
    private func expireHostUpdateWaitIfNeeded(now: TimeInterval = SessionClock.now) -> Bool {
        guard let update = viewerSession.awaitingHostUpdate, now >= update.deadline else { return false }
        clearHostUpdateWait()
        // A host that sent a notice but never disconnected may still be in use.
        guard !connected else { return false }
        let reason = "等待被控端更新至 v\(update.version) 后重连超时，请检查被控端再重新连接。"
        stop(reason: reason)
        status = reason
        connectionError = reason
        return true
    }

    // Only an automatic fallback that never reached the desktop stream starts the cooldown.
    private func relayFallbackFailed() {
        guard relayFallbackAttempted else { return }
        relayFallbackAttempted = false
        relayFallbackCooldown.failed(now: SessionClock.now)
    }

    private func deferReconnectForIdle(_ reason: String) {
        connectionDiagnostics?.anonymousExport?.update { $0.state = .reconnecting }
        connectionDiagnostics?.waiting(.paused)
        reconnectTask?.cancel()
        reconnectWait = nil
        active = true; working = false; reconnecting = true
        reconnectDeferredForIdle = true
        pauseTransmission.choose(paused: true)
        sessionPaused = true
        sessionPauseStatus = "空闲暂停 · 返回此窗口后继续重连"
        status = "连接已断开，空闲暂停期间不在后台重连 · \(reason)"
    }

    func prepareQuickConnectLaunch(_ record: ConnectionRecord) -> SessionLaunch? {
        guard mode == .viewer, !isRunningRouteBenchmark else { return nil }
        address = record.address
        port = String(record.port)
        relayStrategy = record.relay?.strategy ?? .direct
        targetRelayDeviceID = record.relay?.deviceID.uuidString.lowercased() ?? ""
        selectedConnectionID = record.id
        viewerCode = ""
        connectionError = nil
        do {
            if try AccountAddress.parsed(record.address) != nil { return prepareSessionLaunch(savedRelayRoute: nil) }
            guard let key = try KeyStore.load(account: "remote." + record.id.uuidString) else {
                throw DeskError.invalid("此记录还没有保存配对码。请在上方输入原配对码后连接，成功后会记住，不会读取钥匙串")
            }
            viewerCode = key.code
            return prepareSessionLaunch(savedRelayRoute: record.relay)
        } catch {
            self.connectionError = error.localizedDescription
            return nil
        }
    }

    func quickConnect(_ record: ConnectionRecord) {
        guard !active, !working else { return }
        guard let launch = prepareQuickConnectLaunch(record) else { return }
        startLaunchedSession(launch)
    }

    func prepareSavedRouteLaunch(_ record: ConnectionRecord, viaRelayNode nodeAddress: String?) -> SessionLaunch? {
        guard mode == .viewer, !isRunningRouteBenchmark else { return nil }
        connectionError = nil
        do {
            guard let saved = connections.first(where: { $0.id == record.id }) else {
                throw DeskError.invalid("没有找到此设备的连接记录")
            }
            if let qdAddress = try AccountAddress.parsed(saved.address) {
                return accountLaunch(try accountDestination(qdAddress, recordID: saved.id, savesRecord: true, allowsID: true))
            }
            let target: Target
            if let nodeAddress {
                target = try savedRelayTarget(for: saved, nodeAddress: nodeAddress)
            } else {
                let group = portMappingMachineGroups().first { $0.contains(recordID: saved.id) }
                guard !saved.address.isEmpty, let credential = try savedPairingCredential(for: saved, related: group?.routes ?? []) else {
                    throw DeskError.invalid("此设备缺少可用的原地址或已保存的配对码")
                }
                let tailnet = try TailnetAddress.host(in: saved.address)
                let endpoint = try TrafficEndpoint(address: tailnet ?? saved.address, port: saved.port)
                target = Target(address: saved.address, port: saved.port, key: credential.key, recordID: saved.id,
                                trafficEndpoint: endpoint, tailnetHost: tailnet,
                                preferredTailnetSource: saved.tailnetSource, preferredTailnetControlURL: saved.tailnetControlURL,
                                reuseSavedRecord: true,
                                expectedSavedHostID: saved.deviceID)
            }
            return SessionLaunch(
                destination: .legacy(target),
                identity: RemoteSessionTargetIdentity(recordID: saved.id, address: target.address,
                    port: target.port, relayDeviceID: target.relay?.deviceID),
                address: saved.address, port: String(saved.port), relayStrategy: saved.relay?.strategy ?? .direct,
                targetRelayDeviceID: saved.effectiveRelayDeviceID?.uuidString.lowercased() ?? "",
                selectedConnectionID: saved.id, viewerCode: "", mediaTCPOnly: mediaTCPOnly, applicationOnly: viewerApplicationOnly
            )
        } catch {
            connectionError = error.localizedDescription
            return nil
        }
    }

    private func savedRelayTarget(for record: ConnectionRecord, nodeAddress: String) throws -> Target {
        guard relayEnabled else { throw DeskError.invalid("请先在中继设置中启用服务") }
        guard let identity = resolvedRelayIdentity(for: record),
              let key = try KeyStore.load(account: "remote." + identity.credentialRecordID.uuidString) else {
            throw DeskError.invalid("此设备还没有可用的中继标识或已保存的配对码")
        }
        let endpoints: [RelayEndpoint]
        if nodeAddress.isEmpty {
            if let endpoint = record.relay?.endpoint, let id = record.accountRelayID {
                _ = try relayCredentials(for: endpoint, requiring: id)
            }
            endpoints = relayNodes.compactMap { try? RelayEndpoint(address: $0) }
        } else {
            let picked = try RelayEndpoint(address: nodeAddress)
            if picked == record.relay?.endpoint, let id = record.accountRelayID {
                _ = try relayCredentials(for: picked, requiring: id)
            }
            guard relayNodes.contains(picked.address) else { throw DeskError.invalid("此节点已从中继设置中移除") }
            endpoints = [picked]
        }

        var candidates: [RelayRoute] = []
        var firstFailure: Error?
        for endpoint in endpoints {
            do {
                let required = endpoint == record.relay?.endpoint ? record.accountRelayID : nil
                guard let credentials = try relayCredentials(for: endpoint, requiring: required) else {
                    throw DeskError.invalid("此中继节点尚未保存接入码，请打开中继设置")
                }
                let info = try RelayConnectionInfo(endpoint: endpoint, deviceID: identity.deviceID, strategy: .relay)
                candidates.append(RelayRoute(info: info, credentials: credentials))
            } catch {
                if firstFailure == nil { firstFailure = error }
            }
        }
        guard let first = candidates.first else {
            throw firstFailure ?? DeskError.invalid("请先添加可用的中继节点")
        }
        let endpoint = try TrafficEndpoint(address: first.info.endpoint.host, port: first.info.endpoint.port)
        return Target(address: "", port: record.port, key: key, recordID: record.id, trafficEndpoint: endpoint,
                      relay: first.info, relayAccessKey: first.credentials.accessKey, relayCertificate: first.credentials.certificate,
                      relayLeafPin: first.credentials.leafPin, accountRelayID: first.credentials.accountRelayID,
                      relayRoutes: candidates, relayRouteRevision: services.relayRouteRevision, reuseSavedRecord: true, expectedSavedHostID: record.deviceID, knownHostRelayDigests: identity.hostDigests)
    }

    func connectSavedRecord(_ record: ConnectionRecord, viaRelayNode nodeAddress: String?) {
        guard let launch = prepareSavedRouteLaunch(record, viaRelayNode: nodeAddress) else { return }
        if active || working || reconnecting {
            guard sessionTargetIdentity.recordID == record.id else { return }
            stop(reason: "已切换连接线路", exitFullScreen: false)
        }
        startLaunchedSession(launch)
    }

    private func updateConnectionRecord(_ id: UUID, _ mutate: (inout ConnectionRecord) -> Void) throws {
        var records = ConnectionStore.load()
        guard let index = records.firstIndex(where: { $0.id == id }) else {
            throw DeskError.invalid("未找到设备记录")
        }
        mutate(&records[index])
        try ConnectionStore.save(records)
        connections = records
        services.notifyConnectionsChanged(excluding: self)
    }

    func setFavorite(_ id: UUID, enabled: Bool) {
        do { try updateConnectionRecord(id) { $0.favorite = enabled ? true : nil } }
        catch { self.error = error.localizedDescription }
    }

    func renameConnection(id: UUID, to name: String) throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw DeskError.invalid("请输入设备名称") }
        guard let index = connections.firstIndex(where: { $0.id == id }) else {
            throw DeskError.invalid("未找到要重命名的设备记录")
        }
        guard ConnectionEntryPresentation.title(connections[index]) != name else { return }

        var updated = connections
        updated[index].customName = name
        try ConnectionStore.save(updated)
        connections = updated
        services.notifyConnectionsChanged(excluding: self)
    }

    func removeConnection(_ record: ConnectionRecord) {
        let group = portMappingMachineGroups().first { $0.contains(recordID: record.id) }
        let replacement = group?.routes.first { $0.id != record.id }
        do {
            try KeyStore.remove(account: "remote." + record.id.uuidString)
            if (try? AccountAddress.parsed(record.address)) != nil { try TrustedIDHost.remove(record: record.id) }
            connections.removeAll { $0.id == record.id }
            if selectedConnectionID == record.id { selectedConnectionID = nil }
            try ConnectionStore.save(connections)
            services.notifyConnectionsChanged(excluding: self)
        } catch { self.error = error.localizedDescription; return }
        portMappings.migrateOrRemoveRecord(record.id, replacementRecordID: replacement?.id,
                                          hostDeviceID: group?.hostDeviceID ?? record.deviceID)
        Self.setAutoUnlock(false, for: record.id.uuidString)
        UserDefaults.standard.removeObject(forKey: "rememberedSessionEffects.record." + record.id.uuidString)
        do {
            try KeyStore.removeSecret(account: UnlockPasswordBinding.pairedStorageKey(record.id))
            if let address = try? AccountAddress.parsed(record.address), let deviceID = record.deviceID,
               let snapshot = services.account.snapshot, let owner = AccountInstallationBinding(snapshot: snapshot),
               snapshot.devices.contains(where: { $0.uuid == deviceID && $0.nid == address.nid && !$0.isSelf }) {
                let binding = UnlockPasswordBinding.account(owner: owner, peer: deviceID)
                try KeyStore.removeSecret(account: binding.storageKey)
                Self.setAutoUnlock(false, for: binding.preferenceID)
            }
        }
        catch { self.error = "连接记录已移除，但保存的锁屏密码未能删除：\(error.localizedDescription)" }
    }

    private func saveConnection(name: String, remoteDeviceID: UUID?, remoteRelayDeviceID: UUID?, hostRelayNodeDigests: [String]?) {
        guard activeRouteBenchmarkOverride == nil, var target else { return }
        if let attempt = accountAttempt {
            if attempt.destination.peer != nil, let remoteDeviceID, let uuid = attempt.cache?.host.uuid {
                services.rememberAccountPeer(uuid, nativeID: remoteDeviceID)
            }
            if !savedTarget {
                savedTarget = true
                if let cache = attempt.cache, attempt.destination.savesRecord || attempt.destination.recordID != nil {
                    do {
                        let id = try saveAccountRecord(attempt.destination, name: cache.host.name, uuid: cache.host.uuid,
                                                       connectedAt: connectedSince).id
                        viewerSession.mappingRecordID = id
                        if cache.credential.persistent, let owner = AccountInstallationBinding(snapshot: services.account.snapshot),
                           attempt.destination.matches(services.account.snapshot) {
                            try TrustedIDHost(owner: owner, peer: cache.host, credential: cache.credential).save(record: id)
                        }
                    }
                    catch { self.error = "已连接，但账号记录保存失败" }
                }
            }
            return
        }
        let bridge = viewerSession.tailnetBridge
        if let bridge {
            target.preferredTailnetSource = bridge.source
            target.preferredTailnetControlURL = bridge.controlURL
            self.target = target
        }
        if savedTarget {
            if let bridge, let id = viewerSession.mappingRecordID ?? currentRecordID ?? target.recordID,
               let host = target.tailnetHost {
                rememberTailnetRoute(recordID: id, host: host, port: target.port, bridge: bridge)
            }
            return
        }
        do {
            let existing: ConnectionRecord?
            if target.reuseSavedRecord {
                guard let saved = connections.first(where: { $0.id == target.recordID }) else { return }
                existing = saved
            } else {
                existing = ConnectionStore.matching(connections, address: target.address, port: target.port,
                                                    preferredID: target.recordID, relay: target.relay,
                                                    preferredTailnetSource: bridge?.source,
                                                    preferredControlURL: bridge?.controlURL,
                                                    authenticatedDeviceID: bridge == nil ? nil : remoteDeviceID)
            }
            var record = existing
                ?? ConnectionRecord(address: target.address, port: target.port, name: name, videoSettings: viewerQualityPolicy.preferred, chromaSubsampling: savedChromaPreference, relay: target.relay, deviceID: remoteDeviceID)
            if existing == nil { record.videoPresetID = savedVideoPreset?.rawValue }
            // Relay device IDs are scoped to a node, so another node gets its own record. This session
            // authenticated with the source record's pairing code, which proves it is the same Mac, so
            // that record's lock screen password follows.
            if existing == nil, let source = target.recordID, source != record.id,
               connections.first(where: { $0.id == source })?.relay?.deviceID == target.relay?.deviceID,
               let password = try? KeyStore.loadSecret(account: UnlockPasswordBinding.pairedStorageKey(source)) {
                try? KeyStore.saveSecret(password, account: UnlockPasswordBinding.pairedStorageKey(record.id))
                Self.setAutoUnlock(Self.autoUnlocks(source.uuidString), for: record.id.uuidString)
            }
            let oldRelayID = record.effectiveRelayDeviceID
            let relayScope = record.relay?.endpoint == target.relay?.endpoint
                ? record.accountRelayID ?? target.accountRelayID : target.accountRelayID
            if target.reuseSavedRecord {
                if let previous = record.relay, let relay = target.relay {
                    record.relay = try RelayConnectionInfo(endpoint: relay.endpoint, deviceID: relay.deviceID, strategy: previous.strategy)
                    record.accountRelayID = relayScope
                }
            } else {
                record.address = target.address
                record.port = target.port
                record.relay = target.relay
                record.accountRelayID = relayScope
            }
            if let bridge {
                record.tailnetSource = bridge.source
                record.tailnetControlURL = bridge.controlURL
            }
            record.normalizeTailnetAddress()
            if let remoteDeviceID { record.deviceID = remoteDeviceID }
            if let relayID = remoteRelayDeviceID ?? target.relay?.deviceID {
                record.knownRelayDeviceID = relayID
                if let oldRelayID, oldRelayID != relayID { record.hostRelayNodeDigests = nil }
            }
            if let hostRelayNodeDigests { record.hostRelayNodeDigests = hostRelayNodeDigests }
            record.name = name
            record.lastConnected = Date()
            try KeyStore.save(target.key, account: "remote." + record.id.uuidString)
            var updated = connections.filter { $0.id != record.id }
            if let remoteDeviceID, let relayID = record.knownRelayDeviceID {
                // Propagate fresh metadata only between records with the same authenticated Mac ID.
                for index in updated.indices where updated[index].deviceID == remoteDeviceID {
                    guard updated[index].effectiveRelayDeviceID == nil || updated[index].effectiveRelayDeviceID == relayID else { continue }
                    if updated[index].knownRelayDeviceID == nil { updated[index].knownRelayDeviceID = relayID }
                    if updated[index].hostRelayNodeDigests == nil { updated[index].hostRelayNodeDigests = hostRelayNodeDigests }
                }
            }
            updated.insert(record, at: 0)
            try ConnectionStore.save(updated)
            connections = updated
            if bridge != nil {
                target.recordID = record.id
                target.expectedSavedHostID = remoteDeviceID ?? record.deviceID
                self.target = target
            }
            viewerSession.mappingRecordID = record.id
            if let remoteDeviceID {
                portMappings.synchronizeHostDeviceID(forRecordID: record.id, hostDeviceID: remoteDeviceID)
            }
            services.notifyConnectionsChanged(excluding: self)
            savedTarget = true
        } catch { self.error = "已连接，但快捷连接保存失败：\(error.localizedDescription)" }
    }

    func saveAccountRecord(_ destination: AccountLaunchTarget, name: String, uuid: UUID,
                           connectedAt: Date?) throws -> ConnectionRecord {
        guard destination.matches(services.account.snapshot), destination.peer == nil || destination.peer?.uuid == uuid else {
            throw DeskError.invalid("账号或设备已变化，请重新选择设备")
        }
        var updated = ConnectionStore.load()
        let selected = updated.firstIndex { $0.id == destination.recordID && $0.address == destination.address }
        let record: ConnectionRecord
        if let index = selected ?? updated.firstIndex(where: { $0.address == destination.address }) {
            guard updated[index].deviceID == nil || updated[index].deviceID == uuid else {
                throw DeskError.invalid("此设备 ID 对应的设备与已保存记录不一致")
            }
            guard let connectedAt else { return updated[index] }
            updated[index].lastConnected = connectedAt
            record = updated[index]
        } else {
            record = ConnectionRecord(address: destination.address, port: 5908, name: name,
                                      lastConnected: connectedAt ?? .distantPast, deviceID: uuid)
            updated.append(record)
        }
        updated.sort { $0.lastConnected > $1.lastConnected }
        try ConnectionStore.save(updated)
        connections = updated
        services.notifyConnectionsChanged(excluding: self)
        return record
    }

    private func refreshAccountPath(_ attempt: AccountViewerAttempt) {
        guard let lease = attempt.lease, lease.forwardPort != nil else { return }
        let now = ContinuousClock.now
        if let previous = attempt.lastPathProbe, previous.duration(to: now) < .seconds(5) { return }
        attempt.lastPathProbe = now
        let runner = AccountRouteRunner(bridge: services.account.bridge)
        Task { [weak self, weak attempt, weak lease] in
            guard let self, let attempt, let lease else { return }
            let path = await runner.actualPath(for: lease)
            guard accountAttempt === attempt, attempt.lease === lease, attempt.lastPathProbe == now else { return }
            attempt.linePath = path
            connectionDiagnostics?.setTailnetPath(peerPath: path == "p2p" ? "direct" : path, relay: nil)
            let label = AccountRouteRunner.label(lease.route, path: path, lines: services.account.snapshot?.lines ?? [])
            guard attempt.label != label else { return }
            attempt.label = label
            controlTransportStatus = label + " 控制"
        }
    }

    var accountConnectionPathSummary: String? {
        guard let attempt = accountAttempt, let kind = attempt.lease?.route.kind else { return nil }
        let control: AccountConnectionPath
        switch kind {
        case .lan, .publicDirect: control = .direct
        case .relay: control = .relay
        case .line:
            switch attempt.linePath {
            case "p2p": control = .p2p
            case "derp": control = .relay
            default: return nil
            }
        }
        if mediaRouteValue == "中继 UDP 视频" {
            if case .direct = peerPathState {
                return (reliableInputOverDatagrams ? AccountConnectionPath.p2p : control).summary(video: .p2p)
            }
            return control.summary(video: .relay)
        }
        return control.summary(video: nil)
    }

    private func rememberTailnetRoute(recordID: UUID, host: String, port: UInt16, bridge: EmbeddedTailnet.Bridge) {
        var records = ConnectionStore.load()
        guard let index = records.firstIndex(where: {
            $0.id == recordID && $0.matches(address: TailnetAddress.canonicalAddress(for: host), port: port)
        }), records[index].tailnetSource != bridge.source || records[index].tailnetControlURL != bridge.controlURL else { return }
        records[index].tailnetSource = bridge.source
        records[index].tailnetControlURL = bridge.controlURL
        do {
            try ConnectionStore.save(records)
            connections = records
            services.notifyConnectionsChanged(excluding: self)
        } catch { self.error = "已连接，但 Tailscale 线路保存失败：\(error.localizedDescription)" }
    }

    func toggleLANScan() {
        if lanScanning {
            stopLANScan()
        } else {
            startLANScan()
        }
    }

    func startLANScan(durationSeconds: TimeInterval = 15) {
        guard mode == .viewer, !active, !working else { return }
        stopLANScan()
        let scanner = BonjourLANScanner(excludedDeviceID: trafficHistoryStore.localDeviceID)
        lanScanner = scanner
        lanScanning = true
        discoveredLANHosts = []
        lanScanStatus = "正在扫描局域网内开启发现广播的 Mac…"
        scanner.onUpdate = { [weak self, weak scanner] hosts in
            DispatchQueue.main.async {
                guard let self, let scanner, self.lanScanner === scanner else { return }
                self.discoveredLANHosts = hosts
                if self.lanScanning {
                    self.lanScanStatus = hosts.isEmpty
                        ? "正在扫描局域网内开启发现广播的 Mac…"
                        : "已发现 \(hosts.count) 台局域网 Mac"
                }
            }
        }
        scanner.onError = { [weak self, weak scanner] message in
            DispatchQueue.main.async {
                guard let self, let scanner, self.lanScanner === scanner else { return }
                self.stopLANScan()
                self.lanScanStatus = message
            }
        }
        scanner.start()
        let clampedSeconds = max(3, min(60, durationSeconds))
        lanScanStopTask = Task { [weak self, weak scanner] in
            do { try await Task.sleep(for: .seconds(clampedSeconds)) } catch { return }
            guard let self, let scanner, self.lanScanner === scanner, self.lanScanning else { return }
            self.stopLANScan()
            self.lanScanStatus = self.discoveredLANHosts.isEmpty
                ? "扫描结束 · 未发现开启「局域网发现」的 Mac"
                : "扫描完成 · 共发现 \(self.discoveredLANHosts.count) 台局域网 Mac"
        }
    }

    func stopLANScan(clearResults: Bool = false) {
        lanScanStopTask?.cancel()
        lanScanStopTask = nil
        lanScanner?.stop()
        lanScanner = nil
        if lanScanning {
            lanScanning = false
        }
        if clearResults {
            discoveredLANHosts = []
            lanScanStatus = ""
        } else if !discoveredLANHosts.isEmpty {
            lanScanStatus = "已发现 \(discoveredLANHosts.count) 台局域网 Mac"
        } else if lanScanStatus.hasPrefix("正在扫描") {
            lanScanStatus = ""
        }
    }

    func hasSavedCredential(for discovered: DiscoveredLANHost) -> Bool {
        guard let matched = BonjourDiscovery.matchingRecord(for: discovered, in: connections) else { return false }
        return (try? KeyStore.load(account: "remote." + matched.id.uuidString)) != nil
    }

    func prepareDiscoveredHostLaunch(_ discovered: DiscoveredLANHost) -> SessionLaunch? {
        guard mode == .viewer, !isRunningRouteBenchmark else { return nil }
        stopLANScan()
        let matched = BonjourDiscovery.matchingRecord(for: discovered, in: connections)
        relayStrategy = .direct
        address = discovered.host
        port = String(discovered.port)
        selectedConnectionID = matched?.id
        connectionError = nil
        if let matched, let savedKey = try? KeyStore.load(account: "remote." + matched.id.uuidString) {
            viewerCode = savedKey.code
            return prepareSessionLaunch(savedRelayRoute: nil)
        }
        return nil
    }

    func connectOrFillDiscoveredHost(_ discovered: DiscoveredLANHost) {
        guard mode == .viewer, !active, !working else { return }
        if let launch = prepareDiscoveredHostLaunch(discovered) {
            startLaunchedSession(launch)
        }
    }

    func saveWakeOnLAN(_ configuration: WakeOnLANConfiguration?, for recordID: UUID) throws {
        guard let index = connections.firstIndex(where: { $0.id == recordID }) else {
            throw DeskError.invalid("未找到对应的已保存连接记录")
        }
        var updated = connections
        updated[index].wakeOnLAN = configuration
        try ConnectionStore.save(updated)
        connections = updated
        services.notifyConnectionsChanged(excluding: self)
        if let configuration {
            wakeStatusNotice = "已为「\(ConnectionEntryPresentation.title(updated[index]))」保存网络唤醒配置（\(configuration.macAddress.formatted)）"
        } else {
            wakeStatusNotice = "已清除「\(ConnectionEntryPresentation.title(updated[index]))」的网络唤醒配置"
        }
    }

    func sendWakeOnLAN(for record: ConnectionRecord) {
        guard let configuration = record.wakeOnLAN else {
            wakeStatusNotice = "此设备尚未配置物理网卡 MAC 地址，请先在更多操作中配置网络唤醒"
            return
        }
        do {
            let directHint = record.address.trimmingCharacters(in: .whitespacesAndNewlines)
            let endpoints = try WakeOnLANSender.send(
                configuration,
                directHost: directHint.isEmpty ? nil : directHint
            )
            let routeSummary = endpoints.prefix(2).map(\.label).joined(separator: "、")
            wakeStatusNotice = "已向 \(routeSummary) 发送「\(ConnectionEntryPresentation.title(record))」的网络唤醒魔术包（\(configuration.macAddress.formatted)）；实际唤醒取决于目标 Mac 电源与有线网络设置。"
        } catch {
            wakeStatusNotice = "发送网络唤醒包失败：\(error.localizedDescription)"
        }
    }

    private func recordDisconnect(_ reason: String) {
        DiagnosticLog.shared.record(.connectionClosed, role: diagnosticRole)
        guard activeRouteBenchmarkOverride == nil else { return }
        let time = DateFormatter.localizedString(from: Date(), dateStyle: .short, timeStyle: .medium)
        lastDisconnect = "\(time) · \(reason)"
        UserDefaults.standard.set(lastDisconnect, forKey: "lastDisconnect")
    }

    var hostAppliedPresetTitle: String? { hostSession.appliedPreset?.title }
    var viewerReverseShare: MacReverseShare { viewerSession.reverseShare }

    func inboundReverseShare(_ id: UUID) -> MacReverseShare? {
        inboundSessions.first { $0.hostSession.connectionID == id }?.hostSession.reverseShare
    }

    var viewerControlHandoff: MacControlHandoff { viewerSession.controlHandoff }

    func requestViewerControlHandoff() {
        guard connected, !viewerViewOnlyLock, hasLocalDisplayConfirmation() else { return }
        viewerControlHandoff.request()
    }

    var viewerCollaboration: MacCollaboration { viewerSession.collaboration }

    func inboundCollaboration(_ id: UUID) -> MacCollaboration? {
        inboundSessions.first { $0.hostSession.connectionID == id }?.hostSession.collaboration
    }

    func setViewerAnnotationDrawing(_ enabled: Bool) { canvas.setAnnotationDrawing(enabled) }

    private func sendHostCollaborationCanvas(_ host: HostSession, to peer: Peer) {
        guard (host.publishesDisplayBinding || host.collaboration.annotationAvailable), host.displayUpdatesSubscribed,
              let state = host.collaboration.declaration,
              let captured = host.capturedDisplay else { return }
        let displays = hostRemoteDisplays(selectedID: captured.id, fallbackSnapshot: captured)
        if !displays.isEmpty,
           let message = try? DisplayControl.state(displays: displays, selectedDisplayID: captured.id,
                                                   videoState: state).message() {
            peer.send(message)
        }
    }

    var viewerTerminal: MacInteractiveTerminal { viewerSession.terminal }

    func openViewerTerminal() {
        viewerTerminal.accessChanged()
        guard viewerTerminal.available else { return }
        canvas.releaseControl()
        let panel = viewerSession.terminalPanel ?? MacInteractiveTerminalPanel(terminal: viewerTerminal)
        viewerSession.terminalPanel = panel
        panel.present()
    }

    private func updateHostTerminalPanel(_ host: HostSession) {
        if !host.terminal.hasSession {
            host.terminalPanel?.dismiss()
            host.terminalPanel = nil
        }
        hostRoot.refreshHostApprovalInputGate()
        if host.terminal.hasRequest {
            let panel = MacInteractiveTerminalPanel(terminal: host.terminal, hostName: host.inboundLabel) { [weak self, weak host] in
                guard let self, let host else { return false }
                return self.hasLocalDisplayConfirmation(since: host.terminal.requestedAt)
            }
            host.terminalPanel = panel
            panel.present()
        }
    }

    var viewerPDFPrint: MacSessionPDFPrint { viewerSession.pdfPrint }

    var viewerCamera: MacSessionCamera { viewerSession.camera }

    var viewerSessionTools: ViewerSessionTools { viewerSession.tools }
    var viewerApplications: RemoteApplicationViewer { viewerSession.applications }

    private func clearApplicationCandidates() {
        candidateTimeout?.cancel()
        candidateTimeout = nil
        if applicationCandidates != nil { applicationCandidates = nil }
    }

    private func updateApplicationCandidates(_ image: CGImage?) {
        guard let image else { clearApplicationCandidates(); return }
        candidateTimeout?.cancel()
        applicationCandidates = image
        candidateTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(2.5)) } catch { return }
            self?.clearApplicationCandidates()
        }
    }

    private func viewerApplicationChanged(_ change: RemoteApplicationViewer.Change) {
        switch change {
        case .preparing:
            clearApplicationCandidates()
            canvas.releaseControl()
            cancelRemoteTypedText()
            canvas.relativeMouseEnabled = false
            canvas.requiresDisplayWindowBinding = true
        case .accepted:
            previewDisplayBinding = nil
            canvas.declareAnnotationCanvas(nil)
            if !viewerApplications.switching { canvas.confirmDisplayWindowSelection() }
        case .presented, .rejected:
            if !viewerApplications.scoped {
                canvas.requiresDisplayWindowBinding = false
                canvas.relativeMouseEnabled = supportsRelativeMouse && relativeMouseEnabled
            } else if !viewerApplications.needsSelection {
                canvas.confirmDisplayWindowSelection()
                if let name = viewerApplications.selection?.name { status = "远程应用 · \(name)" }
            }
        case .updated:
            if viewerApplications.selection?.focused == false {
                canvas.releaseControl()
                cancelRemoteTypedText()
            }
        }
        refreshViewerControl()
        objectWillChange.send()
    }

    func viewerPermits(_ permission: SessionPermission) -> Bool {
        viewerSession.tools.snapshot?.permissions.contains(permission) != false
    }
    @Published private(set) var previousRecordingTools: ViewerSessionTools?

    private func updateHostRecordingNotice(_ notice: MacHostSessionTools.RecordingNotice?, host: HostSession) {
        host.streamer?.setRecordingRequested(notice != nil)
        hostRoot.refreshHostApprovalInputGate()
        guard let notice else {
            host.recordingNoticePanel?.dismiss()
            host.recordingNoticePanel = nil
            return
        }
        if case .requested = notice, ScreenLockState.isLockedOnConsole || host.peer == nil {
            host.tools?.stopRecording()
            return
        }
        if case .authorized = notice { host.streamer?.requestKeyFrame() }
        let panel = host.recordingNoticePanel ?? RecordingNoticePanel()
        host.recordingNoticePanel = panel
        panel.show(notice, sessionName: host.inboundLabel, decide: { [weak tools = host.tools] ticket, allow in
            try? tools?.decideRecording(ticket, allow: allow)
        }, stop: { [weak tools = host.tools] in tools?.stopRecording() })
    }

    private var hostClipboardPolicy: ClipboardTransferPolicy {
        let rules = mode == .host ? hostSession.organizationPolicy?.dataRules : nil
        return ClipboardTransferPolicy(sendFiles: rules?.denyFilesToViewer != true,
            receiveFiles: rules?.denyFilesToHost != true, sendClipboard: rules?.denyClipboardToViewer != true,
            receiveClipboard: rules?.denyClipboardToHost != true)
    }

    private var clipboardSessionAuthorization: @Sendable () -> Bool {
        guard mode == .host, hostSession.organizationPolicy?.dataRules != nil else { return { true } }
        guard let id = hostSession.accountConnection?.credentialID else { return { false } }
        let credentials = hostRoot.accountHost.credentials
        let managed = hostRoot.services.account.managedHostAccess
        let inputGate = hostSession.inputGate
        return { inputGate.allowsManagedTraffic() && credentials.isCurrent(id) && managed.permitsOrganization(true) }
    }

    private func refreshHostToolPermissions() {
        guard let tools = hostSession.tools, connected else { return }
        if hostSession.managedIdleLocked {
            tools.setPermissions([], screenshotEligible: false)
            return
        }
        if hostSession.applications.applicationOnly {
            var grants: SessionPermission = hostSession.canControl ? [.view, .input] : [.view]
            // Only the negotiated, one-way paste channel is reachable here.
            // Desktop clipboard settings, automatic sync and readback remain disabled.
            if hostSession.canControl, hostSession.directPaste.supported, hostSession.applications.active != nil,
               clipboardEnabled, !hostRoot.inboundControl.requiresExplicitGrant || holdsInboundControl {
                if hostClipboardPolicy.receiveFiles { grants.insert(.filesToHost) }
                if hostClipboardPolicy.receiveClipboard { grants.insert(.clipboardToHost) }
            }
            tools.setPermissions(grants, screenshotEligible: false)
            return
        }
        let presenting = hostSession.presentationID != nil
        var grants: SessionPermission = [.view]
        if !presenting {
            grants.formUnion([.chat, .systemSummary])
            if hostSession.organizationPolicy?.dataRules?.denyRecording != true { grants.insert(.recording) }
            if hostSession.canControl { grants.formUnion([.input, .power]) }
            if clipboardEnabled, usesInboundClipboard {
                let policy = hostClipboardPolicy
                if policy.receiveClipboard { grants.insert(.clipboardToHost) }
                if policy.sendClipboard { grants.insert(.clipboardToViewer) }
                if remoteClipboardEnabled, supportsClipboard {
                    if policy.receiveFiles { grants.insert(.filesToHost) }
                    if remoteFileApproval, policy.sendFiles { grants.insert(.filesToViewer) }
                }
            }
        }
        if hostSession.collaboration.annotationConsent { grants.insert(.annotate) }
        grants.formUnion(hostSession.collaboration.hostVoiceGrants)
        tools.setPermissions(grants, screenshotEligible: !presenting && hostSession.organizationPolicy?.denyControl != true)
        hostSession.camera.accessChanged()
        hostSession.pdfPrint.accessChanged()
        hostSession.terminal.accessChanged()
        hostSession.serialBridge.accessChanged()
    }

    private struct ManagedIdleStatus: Decodable {
        let ok: Bool
        let idleRecovery: ManagedDesktopRecovery?
        let idleVerified: Bool?
    }

    private func watchManagedIdleLock(_ host: HostSession, peer: Peer, credential: UUID) {
        let bridge = services.account.bridge
        host.managedIdleTask = Task { [weak self, weak host, weak peer] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                guard let self, let host, let peer, self.hostSession === host, host.peer === peer else { return }
                guard let challenge = host.inputGate.idleChallenge() else { continue }
                if !host.managedIdleLocked {
                    host.managedIdleLocked = true
                    host.suspendInput()
                    host.media?.setPaused(true)
                    host.audioSender?.setPaused(true)
                    host.cursorSampler?.stop()
                    self.refreshHostControl(accessibilityGranted: AXIsProcessTrusted(), refreshSharingStatus: true)
                    self.updateClipboardSync()
                    self.sendManagedIdleStatus(host, to: peer)
                }
                // The host must still have its onsite approval and permit this desktop.
                guard self.hostRoot.mayRequestAccountApproval, !self.hostApprovalBlocksInput,
                      self.hostRoot.accountHost.credentials.isCurrent(credential),
                      self.services.account.managedHostAccess.permitsOrganization(true) else { continue }
                let result: ManagedIdleStatus
                do {
                    result = try await bridge.call("qdax.host.organizationActive", params: [
                        "credential": credential.uuidString.lowercased(),
                        "idleChallenge": challenge.uuidString.lowercased()
                    ])
                } catch { continue }
                guard !Task.isCancelled, self.hostSession === host, host.peer === peer else { return }
                guard result.ok else { return } // The existing grant watcher closes the connection.
                if result.idleVerified == true {
                    guard self.hostRoot.mayRequestAccountApproval, !self.hostApprovalBlocksInput,
                          self.hostRoot.accountHost.credentials.isCurrent(credential),
                          self.services.account.managedHostAccess.permitsOrganization(true),
                          host.inputGate.resumeIdleLock(challenge) else {
                        peer.close("现场授权已失效，请重新连接", retryable: false)
                        return
                    }
                    host.managedIdleLocked = false
                    host.managedInputEpoch = challenge
                    host.managedIdleNotice = nil
                    self.refreshHostControl(accessibilityGranted: AXIsProcessTrusted(), refreshSharingStatus: true)
                    self.updateClipboardSync()
                    self.sendManagedIdleStatus(host, to: peer)
                    host.media?.setPaused(host.paused)
                    host.audioSender?.setPaused(host.paused)
                    if !host.paused {
                        self.startHostCursorSampler(host, peer: peer)
                        host.streamer?.resumeAfterReconfiguration()
                    }
                } else if host.managedIdleNotice != result.idleRecovery {
                    host.managedIdleNotice = result.idleRecovery
                    self.sendManagedIdleStatus(host, to: peer)
                }
                do { try await Task.sleep(for: .milliseconds(750)) } catch { return }
            }
        }
    }

    private func sendManagedIdleStatus(_ host: HostSession, to peer: Peer) {
        if let message = try? Wire.json(.controlStatus, ControlStatus(canControl: host.canControl,
            managedIdleLocked: host.managedIdleLocked, managedInputEpoch: host.managedInputEpoch, managedRecovery: host.managedIdleNotice)) {
            peer.send(message)
        }
    }

    private func managedIdleURL(_ recovery: ManagedDesktopRecovery) -> URL? {
        guard let account = services.account.snapshot,
              account.device.uuid == recovery.viewerDevice,
              var url = URLComponents(string: account.server.url) else { return nil }
        url.path = "/me/organizations/\(recovery.organizationId.uuidString.lowercased())"
        url.queryItems = [
            URLQueryItem(name: "view", value: "access"),
            URLQueryItem(name: "targetMachine", value: recovery.machineId.uuidString.lowercased()),
            URLQueryItem(name: "viewerDevice", value: recovery.viewerDevice.uuidString.lowercased()),
            URLQueryItem(name: "idleGrant", value: recovery.grantId.uuidString.lowercased()),
            URLQueryItem(name: "idleChallenge", value: recovery.challenge.uuidString.lowercased())
        ]
        return url.url
    }

    private func receiveControlStatusSubscription(_ message: Message, peer: Peer) throws {
        guard message.payload.isEmpty else { throw DeskError.invalid("控制权限订阅消息无效") }
        refreshPermissions()
        hostSession.controlStatusSubscribed = true
        hostRoot.publishInboundSessions()
        status = hostControlSharingStatus(effectiveControl: canControl, accessibilityGranted: localAccessibility)
        peer.send(try Wire.json(.controlStatus, ControlStatus(canControl: canControl,
            managedIdleLocked: hostSession.managedIdleLocked ? true : nil, managedRecovery: hostSession.managedIdleNotice)))
    }

    private func handleHost(_ message: Message, peer: Peer) throws {
        guard hostSession.applications.acceptsControl(message.kind) else {
            throw DeskError.invalid("仅应用模式不允许此操作")
        }
        if try hostSession.extensions.receive(message, reply: { peer.send($0) }) {
            if message.kind == .capabilityOffer {
                if hostSession.applications.applicationOnly,
                   hostSession.extensions.capabilities?.supportsApplicationOnly != true {
                    peer.close("请更新控制端以使用仅应用模式", retryable: false)
                    return
                }
                if let id = hostSession.connectionID,
                   hostSession.extensions.capabilities?.negotiated.contains(.presentation) == true {
                    try sendPresentationState(id, to: peer)
                }
                hostSession.reverseShare.negotiated()
                hostSession.controlHandoff.negotiated()
                hostSession.collaboration.negotiated()
                try hostSession.tools?.negotiated()
                hostSession.pdfPrint.accessChanged()
                hostSession.serialBridge.accessChanged()
                sendHostCollaborationCanvas(hostSession, to: peer)
                hostRoot.publishInboundSessions()
            }
            return
        }
        switch message.kind {
        case .desktopActionRequest:
            applyHostDesktopAction(try Wire.readJSON(DesktopActionRequest.self, message.payload), peer: peer)
        case .displayControl:
            let control = try DisplayControl.read(message.payload)
            switch control.operation {
            case .subscribe:
                if control.presentationBinding == true { hostSession.publishesDisplayBinding = true }
                hostSession.displayUpdatesSubscribed = true
                if let captured = hostSession.capturedDisplay {
                    let displays = hostRemoteDisplays(selectedID: captured.id, fallbackSnapshot: captured)
                    if !displays.isEmpty {
                        hostSession.lastSentDisplays = displays
                        peer.send(try DisplayControl.state(displays: displays, selectedDisplayID: captured.id,
                                                           videoState: (hostSession.publishesDisplayBinding || hostSession.collaboration.annotationAvailable)
                                                               ? hostSession.collaboration.declaration : nil).message())
                    }
                }
            case .select:
                guard !hostSession.applications.applicationOnly else { throw DeskError.invalid("仅应用模式不能切换到桌面") }
                guard hostSession.presentationID == nil else { return }
                hostSession.displayUpdatesSubscribed = true
                guard let requestID = control.id, let targetID = control.displayID else {
                    throw DeskError.invalid("显示器切换请求字段无效")
                }
                if control.keepDisplay != nil { hostSession.publishesDisplayBinding = true }
                scheduleHostDisplayHotUpdate(targetDisplayID: targetID, requestID: requestID, peer: peer,
                                             keepDisplay: control.keepDisplay == true || hostSession.keepsDisplay)
            case .state, .result:
                throw DeskError.invalid("显示器控制消息方向无效")
            }
        case .sessionTermination:
            let notification = try SessionTermination.read(message.payload)
            guard notification.operation == .subscribe else { throw DeskError.invalid("结束连接消息方向无效") }
            hostSession.terminationSubscribed = true
            hostSession.viewerSupportsUpdateRestart = notification.supportsUpdateRestart == true
        case .cursorControl:
            let request = try CursorControl.read(message.payload)
            guard request.operation == .request, hostSession.mediaPrepared else { throw DeskError.invalid("光标功能未协商") }
            applyHostCursorRequest(request, peer: peer)
        case .audioControl:
            guard hostSession.presentationID == nil else { return }
            let request = try RemoteAudioControl.read(message.payload)
            guard request.operation == .request else { throw DeskError.invalid("远端音频控制方向无效") }
            applyHostAudioRequest(request, peer: peer)
        case .sessionPauseRequest:
            applyHostSessionPause(try Wire.readJSON(SessionPauseRequest.self, message.payload), peer: peer)
        case .sessionEffectsRequest:
            applyHostSessionEffects(try Wire.readJSON(SessionEffectsRequest.self, message.payload), peer: peer)
        case .sessionUnlockRequest:
            applyHostUnlock(try Wire.readJSON(SessionUnlockRequest.self, message.payload), peer: peer)
        case .typeTextRequest:
            applyHostTypeText(try Wire.readJSON(TypeTextRequest.self, message.payload), peer: peer)
        case .deviceIdentity:
            guard hostSession.deviceIdentityAdvertised else {
                throw DeskError.invalid("当前连接未启用设备标识交换")
            }
            let identity = try Wire.readJSON(DeviceIdentity.self, message.payload)
            if let previous = hostSession.remoteDeviceID, previous != identity.id {
                throw DeskError.invalid("连接中的设备标识发生变化")
            }
            hostSession.remoteDeviceID = identity.id
            if !hostSession.qualityProbeRequested, hostSession.accountConnection == nil {
                portMappings.recordRemoteDevice(identity)
            }
        case .acknowledgement: break // Routed through SessionDataChannel; a late one has no frame to release.
        case .releaseInput: hostSession.injector?.releaseAll()
        case .clipboard:
            guard clipboardSessionAuthorization(), hostSession.tools?.gate.snapshot.permissions.contains(.clipboardToHost) == true else {
                clipboardStatus = "已忽略远端发送的剪贴板文字（剪贴板同步已关闭）"
                return
            }
            try receiveClipboard(message.payload)
        case .requestClipboard:
            guard clipboardSessionAuthorization(), hostSession.tools?.gate.snapshot.permissions.contains(.clipboardToViewer) == true else {
                clipboardStatus = "已拒绝远端读取剪贴板（剪贴板同步已关闭）"
                return
            }
            sendClipboard(to: peer)
        case .clipboardSettings:
            guard hostSession.presentationID == nil else { return }
            let preference = try Wire.readJSON(ClipboardPreference.self, message.payload)
            guard let session = preference.session, clipboardSession == nil || clipboardSession == session else {
                throw DeskError.invalid("剪贴板会话无效")
            }
            clipboardSession = session
            let first = !supportsClipboard
            supportsClipboard = true
            applyRemoteClipboardPreference(preference)
            if first { try sendClipboardPreference(to: peer) }
            updateClipboardSync()
        case .clipboardManifest, .clipboardPull, .clipboardBegin, .clipboardEntry, .clipboardChunk, .clipboardEnd, .clipboardReceipt, .clipboardCancel:
            clipboardSync?.receive(message)
        case .streamSettingsRequest:
            guard hostSession.tools?.gate.snapshot.permissions.contains(.view) != false else { return }
            let request = try Wire.readJSON(StreamSettingsRequest.self, message.payload)
            applyHostVideoSettings(request, peer: peer)
        case .qualityProbeControl:
            guard hostSession.presentationID == nil, !hostSession.applications.scoped else { return }
            let control = try QualityProbeControl.read(message.payload)
            hostSession.qualityProbeRequested = true
            if control.enabled, !hostSession.qualityProbeActive {
                hostSession.qualityProbeActive = true
                hostRoot.objectWillChange.send()
            }
            hostSession.streamer?.setQualityProbe(enabled: control.enabled, durationSeconds: control.durationSeconds)
        default: throw DeskError.invalid("收到当前角色不支持的消息")
        }
    }

    private func markHostUpdateCheckReady() {
        guard hostSession.connectionID != nil, !hostSession.updateCheckReady else { return }
        hostSession.updateCheckReady = true
        hostRoot.objectWillChange.send()
    }

    private func receiveControlStatusUpdate(_ message: Message) throws {
        guard viewerSession.helloReceived, controlStatusUpdatesEnabled else { throw DeskError.invalid("对端不支持控制权限更新") }
        let permission = try Wire.readJSON(ControlStatus.self, message.payload)
        if let locked = permission.managedIdleLocked {
            let wasLocked = managedIdleLocked
            managedIdleLocked = locked
            if locked {
                managedIdleAwaitingFrame = true
                if pauseTransmission.pending == nil { viewerSession.pauseRequestTimeout?.cancel() }
                canvas.releaseControl()
                managedIdleRecoveryURL = permission.managedRecovery.flatMap(managedIdleURL)
                status = "组织策略已锁定此空闲会话"
            } else {
                managedIdleRecoveryURL = nil
                viewerSession.managedInputEpoch = permission.managedInputEpoch
                status = "桌面已重新验证"
                if wasLocked, !pauseTransmission.appliedPaused, !pauseTransmission.desiredPaused, let peer {
                    pauseTransmission.requireFreshFrame()
                    if let token = pauseTransmission.freshFrameToken { scheduleFreshFrameTimeout(token, peer: peer) }
                    sessionPauseStatus = "验证已完成，正在等待新的远端画面。"
                }
            }
            dataChannel?.expectFreshFrame(pauseTransmission.freshFrameToken, requireEnqueue: managedIdleAwaitingFrame)
            viewerSession.media?.setPaused(locked || pauseTransmission.appliedPaused)
            reconcileInputOnly()
            publishSessionPause()
            updateClipboardSync()
            if !locked { sendNextSessionPause() }
        }
        if canControl != permission.canControl {
            if !permission.canControl { canvas.releaseControl() }
            canControl = permission.canControl
            viewerTerminal.accessChanged()
            refreshViewerControl()
            if managedIdleLocked { return }
            status = !permission.canControl
                ? "已连接 · 仅观看（被控端已关闭控制权限或辅助功能未生效）"
                : (viewerViewOnlyLock ? "已连接 · 被控端允许控制（本机仅观看防误触锁定中）" : "已连接 · 控制权限已生效，点击画面开始操作")
        }
    }

    private func handleViewer(_ message: Message, peer: Peer) throws {
        if try viewerSession.extensions.receive(message, reply: { peer.send($0) }) {
            if message.kind == .capabilityOffer {
                try viewerApplications.validateAgreement()
                viewerSession.reverseShare.negotiated()
                viewerSession.controlHandoff.negotiated()
                viewerSession.collaboration.negotiated()
                viewerTerminal.accessChanged()
                viewerSession.serialBridge.accessChanged()
            }
            return
        }
        switch message.kind {
        case .desktopActionResult:
            guard supportsDesktopActions else { throw DeskError.invalid("桌面操作未协商") }
            let result = try Wire.readJSON(DesktopActionResult.self, message.payload)
            guard let request = viewerSession.desktopActionRequest, request.id == result.id else { return }
            viewerSession.desktopActionTimeout?.cancel()
            viewerSession.desktopActionTimeout = nil
            viewerSession.desktopActionRequest = nil
            desktopActionWorking = false
            if request.action.isPowerAction {
                let outcome = viewerSession.extensions.capabilities.flatMap {
                    result.negotiatedPowerOutcome(for: request, using: $0)
                }
                desktopActionStatus = result.error ?? (outcome == .submitted
                    ? "被控端已提交“\(request.action.title)”"
                    : "已收到“\(request.action.title)”回执，系统状态未确认")
                showDesktopActionNotice(desktopActionStatus)
            } else {
                desktopActionStatus = result.error ?? "已向远端发送“\(request.action.title)”快捷键；请点按远端画面继续。"
                if let error = result.error { showDesktopActionNotice(error) }
            }
            publishSessionPause()
        case .typeTextResult:
            guard supportsRemoteTextTyping else { throw DeskError.invalid("模拟键入功能未协商") }
            receiveTypeTextResult(try Wire.readJSON(TypeTextResult.self, message.payload))
        case .hostUpdateRestart:
            guard viewerSession.helloReceived, viewerSession.hostUpdateRestartNegotiated else {
                throw DeskError.invalid("当前连接未协商更新重启通知")
            }
            let notice = try HostUpdateRestartNotice.read(message.payload)
            if activeRouteBenchmarkOverride == nil { beginHostUpdateWait(notice) }
        case .sessionTermination:
            guard viewerSession.helloReceived, viewerSession.terminationSubscribed else {
                throw DeskError.invalid("当前连接未启用结束通知")
            }
            let notification = try SessionTermination.read(message.payload)
            guard notification.operation == .ended else { throw DeskError.invalid("结束连接消息方向无效") }
            // Invalidate this attempt before the transport's EOF/failure or a relay fallback can retry it.
            let reason = notification.endReason
            recordDisconnect(reason)
            stop(reason: reason)
            status = reason
            connectionError = reason
        case .cursorControl:
            guard supportsIndependentCursor else { throw DeskError.invalid("光标功能未协商") }
            dataChannel?.flushCursorPosition()
            let control = try CursorControl.read(message.payload)
            if control.operation == .status {
                guard control.requestID == viewerSession.cursorRequestID else { return }
                let requested = viewerSession.cursorRequestedEnabled
                viewerSession.cursorRequestID = nil
                viewerSession.cursorTimeout?.cancel()
                let committedImmediately = canvas.receiveCursorStatus(control)
                if !committedImmediately || control.reason != nil {
                    cursorStatus = control.reason == .unavailable ? "切换失败，保持原光标模式"
                        : control.reason == .waitingForResume ? "恢复画面后启用光标模式" : "正在切换光标…"
                }
                if requested != lowLatencyCursorEnabled { sendCursorRequest() }
            } else if control.operation == .binding { canvas.receiveCursorBinding(control) }
            else { throw DeskError.invalid("光标控制方向无效") }
        case .cursorShape:
            guard supportsIndependentCursor else { throw DeskError.invalid("光标功能未协商") }
            canvas.receiveCursorShape(try CursorShape.decode(message.payload))
        case .cursorPosition:
            guard supportsIndependentCursor else { throw DeskError.invalid("光标功能未协商") }
            canvas.receiveCursorPosition(try CursorPosition.decode(message.payload))
        case .hello:
            guard !viewerSession.helloReceived else { throw DeskError.invalid("重复的会话信息") }
            let hello = try Wire.readJSON(Hello.self, message.payload)
            try viewerApplications.configure(hello: hello, requested: lastSessionLaunch?.applicationOnly == true)
            if viewerApplications.applicationOnly {
                // Preserve a host-enforced restriction across retry, even if host settings change.
                lastSessionLaunch?.applicationOnly = true
                viewerApplicationOnly = true
                canvas.requiresDisplayWindowBinding = true
                dataChannel?.requireBoundVideo()
            }
            let expectedRelayID = accountAttempt?.lease?.route.relay?.deviceID ?? target?.relay?.deviceID
            viewerSession.relayTargetVerified = hello.relayTransportV1 == true && expectedRelayID == hello.relayDeviceID && hello.relayDeviceID != nil
            if viewerSession.usesRelayControl, !viewerSession.relayTargetVerified {
                throw DeskError.invalid("中继目标标识不匹配或对端版本不支持，请检查设备标识并升级两端")
            }
            if let error = displayWindowError(for: hello) {
                peer.close(error, retryable: false)
                return
            }
            if let expected = target?.expectedSavedHostID, let received = hello.deviceID, expected != received {
                peer.close("目标设备与已保存的 Mac 身份不匹配", retryable: false)
                return
            }
            guard !expireHostUpdateWaitIfNeeded() else { return }
            let recoveredFromHostUpdate = viewerSession.awaitingHostUpdate != nil
            if recoveredFromHostUpdate {
                clearHostUpdateWait()
                retryBackoff.reset()
                idlePolicy = SessionIdlePolicy(now: SessionClock.now, enabled: !disableIdleAutoPause)
                _ = idlePolicy.attentionChanged(now: SessionClock.now, attended: sessionWindowAttended, suppressWake: true)
                pauseTransmission = SessionPauseTransmission()
            }
            if reconnecting, !recoveredFromHostUpdate,
               idlePolicy.isPaused || idlePolicy.tick(now: SessionClock.now, attended: sessionWindowAttended) {
                clearSession()
                peer.close("空闲暂停，返回窗口后继续连接")
                deferReconnectForIdle("连接恢复前已达到空闲时限")
                return
            }
            connectionDiagnostics?.anonymousExport?.connected(hello: hello)
            viewerSession.helloReceived = true
            viewerInPresentation = hello.presentationV1 == true
            canvas.setAccessibilityElement(true)
            canvas.setAccessibilityLabel(hello.organizationWatermark == true ? "远端画面，带组织会话水印" : "远端画面")
            if let offer = viewerSession.extensions.beginViewer(
                hostAdvertised: hello.capabilityNegotiationV1 == true,
                outbound: hello.liveSettings == true ? [.qualityPreset] : []) { peer.send(offer) }
            remotePhysicalFilePaste = hello.clipboardSync == true && hello.physicalFilePasteV1 == true
            viewerSession.helloDeadline.cancel()
            if var override = activeRouteBenchmarkOverride {
                if override.helloAt == nil { override.helloAt = SessionClock.now }
                override.hostSupportsQualityProbe = hello.qualityProbeV1 == true
                activeRouteBenchmarkOverride = override
                if hello.qualityProbeV1 == true {
                    peer.send(try QualityProbeControl(enabled: true, durationSeconds: override.probeDurationSeconds).message())
                }
            }
            if hello.sessionTerminationV1 == true {
                viewerSession.terminationSubscribed = true
                viewerSession.hostUpdateRestartNegotiated = hello.hostUpdateRestartV1 == true
                peer.send(try SessionTermination(.subscribe,
                    supportsUpdateRestart: viewerSession.hostUpdateRestartNegotiated ? true : nil).message())
            }
            if viewerSession.usesRelayControl { relayFallbackAttempted = false; relayFallbackCooldown.reset() }
            let videoReceiver = canvas.makeVideoReceiver(diagnostics: performanceDiagnostics,
                onAV1Failure: { [weak self, weak viewer = viewerSession] in
                    guard let self, let viewer, self.viewerSession === viewer else { return }
                    self.fallbackFromAV1()
                }, onHDRFailure: { [weak self, weak viewer = viewerSession] in
                    guard let self, let viewer, self.viewerSession === viewer else { return }
                    self.fallbackFromHDR()
                })
            dataChannel?.configureVideo { [weak self, weak viewer = viewerSession] packet, acknowledge in
                let receivedAt = SessionClock.uptime
                videoReceiver(packet) {
                    acknowledge()
                    DispatchQueue.main.async { [weak self, weak viewer] in
                        if let self, let viewer, self.viewerSession === viewer, packet.hasParameterSets {
                            self.recordObservedAV1Codec(packet.codec)
                        }
                        viewer?.tools.record(packet, receivedAt: receivedAt)
                    }
                }
            }
            viewerSession.mappingRecordID = currentRecordID ?? target?.recordID
            viewerSession.mappingHostDeviceID = hello.deviceID
            accountAttempt?.restoreRelay = nil
            connected = true
            connectedSince = Date()
            metrics.sessionTraffic = peer.trafficMeter.snapshot().totals.runningTotalLabel
            working = false
            remoteName = hello.name
            viewerSession.reverseShare.setRemoteLabel(hello.name)
            reconnecting = false
            supportsSessionPause = hello.sessionPause == true
            if !supportsSessionPause {
                idlePolicy.synchronize(paused: false, now: SessionClock.now)
                pauseTransmission = SessionPauseTransmission()
            } else if idlePolicy.tick(now: SessionClock.now, attended: sessionWindowAttended) {
                pauseTransmission.choose(paused: true)
            }
            if freshFrameRequiredOnReconnect { pauseTransmission.requireFreshFrame() }
            defer { reloadDeviceKeyboardPreset() }
            #if !QUIETDESK_LAN_CHECK
            saveConnection(name: hello.name, remoteDeviceID: hello.deviceID,
                           remoteRelayDeviceID: hello.relayDeviceID, hostRelayNodeDigests: hello.relayNodeDigests)
            #endif
            reloadSessionEffectsMemory()
            if activeRouteBenchmarkOverride == nil, hello.deviceIdentityExchange == true, let id = trafficHistoryStore.localDeviceID {
                peer.send(try Wire.json(.deviceIdentity, DeviceIdentity(id: id, name: Host.current().localizedName ?? "这台 Mac")))
            }
            let viewer = viewerSession
            viewer.stableTask?.cancel()
            viewer.stableTask = Task { [weak self, weak peer, weak viewer] in
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                guard let self, let peer, let viewer, self.peer === peer, self.viewerSession === viewer else { return }
                self.retryBackoff.reset()
            }
            supportsClipboard = hello.clipboardSync == true
            canvas.remoteHostUsesControlPaste = hello.hostPlatform == "windows"
                || hello.hostPlatform == "linux"
                || hello.hostPlatform == "android"
                || (hello.hostPlatform == nil && hello.physicalFilePasteV1 == true)
            if supportsClipboard {
                clipboardSession = UUID()
                try sendClipboardPreference(to: peer)
            } else if viewerApplications.applicationOnly {
                clipboardStatus = "仅应用模式不支持剪贴板同步"
            } else {
                clipboardStatus = "对端版本较旧，可使用手动文字同步；图片和文件需两端升级到 0.3.0"
            }
            canControl = hello.canControl
            supportsInputActions = hello.supportsInputActions
            canvas.canControl = effectiveViewerCanControl
            controlStatusUpdatesEnabled = hello.controlStatusUpdates == true
            if controlStatusUpdatesEnabled { peer.send(Message(.controlStatus)) }
            refreshSystemShortcutCapture()
            refreshPermissionsAsync(retryCapsLock: true)
            canvas.remoteSize = CGSize(width: hello.width, height: hello.height)
            resolution = viewerApplications.needsSelection ? "" : "\(hello.width) × \(hello.height)"
            status = !hello.canControl
                ? "已连接 · 仅观看（被控端未允许控制或辅助功能未生效）"
                : (viewerViewOnlyLock ? "已连接 · 已开启本机仅观看防误触锁定" : "已连接 · 点击画面开始操作")
            if viewerApplications.needsSelection { status = "请选择远程应用" }
            let state = VideoStreamState(settings: hello.settings, width: hello.width, height: hello.height)
            activeVideoState = state
            canvas.setPointerFrameRate(state.settings.framesPerSecond)
            if !viewerApplications.needsSelection { recordVideoConfiguration(state) }
            supportsLiveSettings = hello.liveSettings == true
            supportsExtendedVideoSettings = supportsLiveSettings && hello.extendedVideoSettings == true
            supportsHighRefreshVideoSettings = supportsExtendedVideoSettings && hello.highRefreshVideoSettings == true
            supportsHigherFrameRateVideo = supportsHighRefreshVideoSettings && hello.higherFrameRateVideoV1 == true
            let hevcSupported = supportsLiveSettings && hello.hevcVideoV1 == true && VideoDecoder.hardwareHEVCAvailable
            supportsHEVC444Video = hevcSupported && hello.hevc444VideoV1 == true && VideoDecoder.hardwareHEVC444Available
            supportsSessionEffects = hello.sessionEffects == true
            supportsSessionLock = supportsSessionEffects && hello.sessionLockV1 == true
            supportsDisplayDimming = supportsSessionEffects && hello.displayDimmingV1 == true
            hostDisplayDimmable = supportsDisplayDimming && hello.builtInDisplayDimmable == true
            supportsAdaptiveVideo = supportsHighRefreshVideoSettings && hello.adaptiveVideoV1 == true
            viewerSession.supportsSubMegabitVideo = hello.subMegabitVideoV1 == true
            viewerSession.supportsVideoViewport = supportsLiveSettings && hello.videoViewportV1 == true
                && activeRouteBenchmarkOverride == nil
            supportsSessionUnlock = hello.sessionUnlockV1 == true
            supportsDesktopActions = hello.desktopActionsV1 == true
            supportsShowDesktop = supportsDesktopActions && hello.showDesktopV1 == true
            supportsLockScreenAction = supportsDesktopActions && hello.lockScreenActionV1 == true
            supportsRestartSystem = supportsDesktopActions && hello.restartSystemV1 == true
            supportsShutDownSystem = supportsDesktopActions && hello.shutDownSystemV1 == true
            supportsRemoteTextTyping = hello.typeTextV1 == true
            configureRemoteDisplays(from: hello)
            if hello.providesDisplayState {
                viewerSession.displayUpdatesSubscribed = true
                let bind = supportsDisplayWindows || viewerApplications.applicationOnly
                peer.send(try DisplayControl.subscribe(presentationBinding: bind ? true : nil).message())
            }
            refreshUnlockStateAsync(peer: peer, screenLocked: hello.screenLocked == true)
            if supportsLiveSettings {
                let offered = supportsHigherFrameRateVideo ? (hello.preferredHigherFrameRateSettings ?? hello.preferredHighRefreshSettings ?? hello.preferredSettings ?? hello.settings)
                    : supportsHighRefreshVideoSettings ? (hello.preferredHighRefreshSettings ?? hello.preferredSettings ?? hello.settings)
                    : supportsExtendedVideoSettings ? (hello.preferredSettings ?? hello.settings) : hello.settings
                // A host whose owner chose no default leaves it to the viewer, which knows the address it dialled.
                // Route benchmarks keep what the host offers on every route, so their runs stay comparable.
                let defaultIsAutomatic = hello.automaticDefaultQualityV1 == true
                let hostDefault = ViewerQualityPolicy.defaultCeiling(
                    offered: offered, leftToViewer: defaultIsAutomatic,
                    localPath: viewerDialledLocally && activeRouteBenchmarkOverride == nil,
                    supportsExtended: supportsExtendedVideoSettings, supportsHighRefresh: supportsHighRefreshVideoSettings)
                var preferred = viewerQualityPolicy.settingsForConnection(hostDefault: hostDefault, defaultIsAutomatic: defaultIsAutomatic,
                                                                         supportsExtended: supportsExtendedVideoSettings,
                                                                         supportsHighRefresh: supportsHighRefreshVideoSettings,
                                                                         supportsHigherFrameRate: supportsHigherFrameRateVideo)
                let presetCapabilities = SessionPresetCapabilities(longestEdges: viewerLongestEdges,
                    frameRates: viewerFrameRates, bitRates: viewerBitRates, hostLimit: hello.maximumVideoSettings,
                    hevc: hevcSupported, hevc444: supportsHEVC444Video,
                    main10PQ: hevcSupported && hello.main10EncodeColorV1 == .main10PQ && VideoDecoder.hardwareMain10PQAvailable)
                viewerSession.presetCapabilities = presetCapabilities
                if activeRouteBenchmarkOverride == nil, let savedVideoPreset, savedVideoPreset.isScenario {
                    let plan = presetCapabilities.plan(for: savedVideoPreset, ceiling: preferred)
                    viewerSession.selectedPreset = savedVideoPreset
                    viewerSession.selectedPresetPlan = plan
                    preferred = plan.settings
                    viewerQualityPolicy.chooseManually(savePreference: false)
                }
                videoTuning = try VideoTuningSession(applied: state, preferred: preferred, supportsInPlaceBitrate: supportsAdaptiveVideo)
                if viewerSession.supportsVideoViewport { videoTuning?.chooseViewport(canvas.videoViewport) }
                if hello.av1VideoV1 == true && (!supportsHEVC444Video || savedChromaPreference != .yuv444)
                    && VideoDecoder.hardwareAV1Available {
                    videoTuning?.chooseCodec(.av1)
                }
                // HEVC needs the host's hardware encoder and this Mac's hardware decoder; either missing keeps H.264.
                if hevcSupported && videoTuning?.desiredCodec != .av1 {
                    videoTuning?.chooseCodec(.hevc)
                    if supportsHEVC444Video {
                        let defaultTrueColor: Bool
                        if let savedChroma = savedChromaPreference {
                            defaultTrueColor = savedChroma == .yuv444
                        } else if viewerSession.usesRelayControl {
                            defaultTrueColor = false
                        } else {
                            defaultTrueColor = SessionQualityPreset.matching(
                                preferred,
                                longestEdges: viewerLongestEdges,
                                frameRates: viewerFrameRates,
                                bitRates: viewerBitRates
                            )?.prefersTrueColor == true
                        }
                        if defaultTrueColor {
                            videoTuning?.chooseChromaSubsampling(.yuv444)
                        }
                    }
                }
                let plan = viewerSession.selectedPresetPlan
                videoTuning?.applyPresetFormat(plan)
                if let plan {
                    videoTuning?.chooseChromaSubsampling(plan.chroma)
                }
                videoSettingsStatus = "当前生效：\(state.settings.summary)"
                if hello.mediaTransportV1 == true {
                    // Media adaptation replaces the old RTT shortcut; a compatibility fallback still must not be saved.
                    viewerQualityPolicy.chooseManually(savePreference: viewerQualityPolicy.maySaveCurrentChoice)
                    // Start non-LAN and relayed sessions from a conservative bitrate so the initial keyframe
                    // and refinement burst cannot overflow unknown WAN uplinks; healthy paths climb quickly.
                    let defaultMaxMegabits = MediaQualityPolicy.defaultStartingMegabits(
                        address: target?.address, usesRelayControl: viewerSession.usesRelayControl,
                        usesProxy: viewerSession.directProxy != nil,
                        accountRouteKind: accountAttempt?.lease?.route.kind)
                    let cautiousStart = (supportsAdaptiveVideo || hello.initialStreamNegotiationV1 == true) && defaultMaxMegabits != nil
                    // Such a start is also where the size the pair's codecs sustained last time applies; local
                    // links keep the chosen size. Route benchmarks neither read nor update it.
                    let sustained: SustainedVideoSize?
                    if cautiousStart, activeRouteBenchmarkOverride == nil {
                        if let key = accountAttempt?.destination.videoPreferenceKey,
                           let savedAccount = AccountVideoPreferenceStore.load(forKey: key) {
                            sustained = savedAccount.sustainedVideoSize
                        } else {
                            sustained = currentRecordID.flatMap { id in connections.first { $0.id == id }?.sustainedVideoSize }
                        }
                    } else {
                        sustained = nil
                    }
                    // Platform routes hold the verified relay on the account lease, outside Target.relay.
                    let relayRouting = hello.relayTransportV1 == true && (viewerSession.usesRelayControl || target?.relay != nil)
                    try configureViewerMedia(peer: peer, settings: state.settings, hostDefault: hostDefault, preferred: preferred,
                                             relayRouting: relayRouting, sustained: sustained)
                    // A reconnect soon after a session on this route starts from the bitrate that session settled at.
                    // Route benchmarks neither read nor update that memory, so their runs stay comparable.
                    viewerSession.startingBitrateRoute = activeRouteBenchmarkOverride == nil ? startingBitrateRoute : nil
                    let initialMaxMegabits = defaultMaxMegabits.map { fallback in
                        guard let route = viewerSession.startingBitrateRoute else { return fallback }
                        return startingBitrates.maximum(route: route, fallback: fallback, now: SessionClock.now)
                    }
                    if cautiousStart, let maximumMegabits = initialMaxMegabits, var tuning = videoTuning,
                       let quality = viewerSession.mediaQuality,
                       case let start = quality.startingSettings(maximumMegabits: maximumMegabits),
                       start != tuning.desired || quality.leftTrueColor {
                        try tuning.choose(start)
                        if quality.leftTrueColor { tuning.chooseChromaSubsampling(.yuv420) }
                        videoTuning = tuning
                        viewerSession.automaticVideoSettings = start
                        viewerSession.automaticVideoAdjustment = quality.sustainedSize == nil ? nil : .sustainedSize
                    }
                }
                supportsIndependentCursor = viewerSession.media != nil && hello.independentCursorV1 == true
                if supportsIndependentCursor {
                    let canvas = self.canvas
                    dataChannel?.configureCursorPosition { [weak canvas] position in
                        MainActor.assumeIsolated { canvas?.receiveCursorPosition(position) }
                    }
                    if hello.initialStreamNegotiationV1 == true, hello.initialCursorNegotiationV1 == true {
                        let cursorID = UUID()
                        viewerSession.cursorConfigured = true
                        viewerSession.cursorRequestID = cursorID
                        viewerSession.cursorRequestedEnabled = lowLatencyCursorEnabled
                        cursorStatus = "正在切换光标…"
                        armViewerCursorTimeout(id: cursorID, viewer: viewerSession, peer: peer)
                        videoTuning?.chooseInitialCursor(requestID: cursorID, enabled: lowLatencyCursorEnabled)
                    }
                }
                viewerSession.expectsInitialVideoConfirmation = hello.initialStreamNegotiationV1 == true
                let deferForViewport = hello.initialStreamNegotiationV1 == true
                    && viewerSession.supportsVideoViewport
                    && canvas.scalingMode == .fitWindow
                    && canvas.videoViewport == nil
                    && displayWindowTarget == nil
                    && !screenWallViewer
                    && screenWallTile == nil
                    && activeRouteBenchmarkOverride == nil
                if deferForViewport {
                    scheduleInitialViewportSettle()
                } else {
                    completeInitialVideoSettings()
                }
            } else {
                videoSettingsStatus = "主机需更新到 0.4.0 才能动态调整画质"
                supportsIndependentCursor = viewerSession.media != nil && hello.independentCursorV1 == true
                if supportsIndependentCursor {
                    let canvas = self.canvas
                    dataChannel?.configureCursorPosition { [weak canvas] position in
                        MainActor.assumeIsolated { canvas?.receiveCursorPosition(position) }
                    }
                }
            }
            if let displayWindowTarget { requestRemoteDisplay(displayWindowTarget, keepDisplay: true) }
            if viewer.media == nil, let channel = dataChannel {
                connectionDiagnostics?.setVideoPath(.committed(.shared, relayedUDP: false), on: channel)
            }
            if !viewerSession.cursorConfigured {
                sendCursorRequest()
            }
            #if !QUIETDESK_LAN_CHECK
            supportsRemoteAudio = hello.remoteAudioV1 == true
            #endif
            if supportsRemoteAudio, activeRouteBenchmarkOverride == nil {
                let viewer = viewerSession
                let player = ViewerAudioPlayer(onError: { [weak self, weak viewer] message in
                    DispatchQueue.main.async {
                        guard let self, let viewer, self.viewerSession === viewer else { return }
                        self.remoteAudioStatus = "本机音频播放受限：\(message)"
                    }
                })
                viewer.audioPlayer = player
                let channel = dataChannel
                channel?.configureAudioPacket { [weak player] packet in
                    player?.receive(packet)
                }
                viewer.media?.onAudioPacket = { [weak channel] packet in
                    _ = channel?.receiveAudioPacket(packet)
                }
                remoteAudioStatus = remoteAudioEnabled ? "正在开启远端声音…" : "远端声音回传已关闭"
                if remoteAudioEnabled {
                    sendRemoteAudioRequest()
                }
            } else {
                remoteAudioStreaming = false
                remoteAudioWorking = false
                remoteAudioStatus = ""
            }
            supportsRelativeMouse = hello.relativeMouseV1 == true
            supportsInputOnly = hello.inputOnlyV1 == true
            supportsTrackpadGestures = hello.trackpadGesturesV1 == true
            canvas.supportsRelativeMouse = supportsRelativeMouse
            canvas.forwardsTrackpadGestures = supportsTrackpadGestures
            if !supportsRelativeMouse {
                relativeMouseEnabled = false
                relativeMouseCaptured = false
                canvas.relativeMouseEnabled = false
            } else {
                canvas.relativeMouseEnabled = relativeMouseEnabled
            }
            publishSessionPause()
            sendNextSessionPause()
            if let token = pauseTransmission.freshFrameToken { scheduleFreshFrameTimeout(token, peer: peer) }
            if activeRouteBenchmarkOverride == nil {
                // Auto-unlock is triggered by refreshUnlockStateAsync once credential state resolves off the main actor.
                // Sent after the cursor request so the host applies it once cursor capture has settled.
                if effectiveViewerCanControl, supportsSessionEffects,
                   let supported = sessionEffectsMemory.automaticConnectionState(
                       hostPlatform: hello.hostPlatform,
                       supportsSessionLock: supportsSessionLock,
                       hostDisplayDimmable: hostDisplayDimmable
                   ) {
                    requestSessionEffects(supported, automatic: true)
                }
            }
        case .sessionPauseResult:
            guard viewerSession.helloReceived, supportsSessionPause else { throw DeskError.invalid("当前连接未启用空闲暂停") }
            let result = try Wire.readJSON(SessionPauseResult.self, message.payload)
            let oldRequest = pauseTransmission.pending
            guard pauseTransmission.receive(result) else { return }
            dataChannel?.expectFreshFrame(pauseTransmission.freshFrameToken, requireEnqueue: managedIdleAwaitingFrame)
            viewerSession.media?.setPaused(result.paused || managedIdleLocked)
            viewerSession.mediaQuality?.resetObservation(now: SessionClock.now)
            DiagnosticLog.shared.record(result.paused ? .sessionPaused : .sessionResumed, role: .viewer,
                state: result.error == nil ? .succeeded : .failed)
            viewerSession.pauseRequestTimeout?.cancel()
            if let error = result.error {
                sessionPauseStatus = "暂停/恢复失败：\(error)"
                if !result.paused, oldRequest?.paused == true { self.error = "空闲暂停失败，画面仍在传输：\(error)" }
                if oldRequest?.paused == idlePolicy.isPaused {
                    idlePolicy.synchronize(paused: result.paused, now: SessionClock.now)
                }
            } else {
                sessionPauseStatus = pauseTransmission.viewerAcknowledgedPauseStatus
            }
            publishSessionPause()
            sendNextSessionPause()
            if !managedIdleLocked, let token = pauseTransmission.freshFrameToken { scheduleFreshFrameTimeout(token, peer: peer) }
        case .sessionEffectsResult:
            guard viewerSession.helloReceived, supportsSessionEffects else { throw DeskError.invalid("当前连接未启用被控端设置") }
            let result = try Wire.readJSON(SessionEffectsResult.self, message.payload)
            guard result.id == nil || result.id == viewerSession.effectsRequestID else { return }
            sessionEffects = result.state
            DiagnosticLog.shared.record(.sessionEffectsChanged, role: .viewer, state: result.error == nil ? .succeeded : .failed)
            sessionEffectsStatus = result.error ?? "被控端设置已生效"
            if result.id != nil {
                sessionEffectsMemory.confirmed(result)
                viewerSession.effectsRequestTimeout?.cancel()
                viewerSession.effectsRequestID = nil
                sessionEffectsWorking = false
            }
        case .sessionUnlockResult:
            guard viewerSession.helloReceived, supportsSessionUnlock else { throw DeskError.invalid("当前连接未启用自动解锁") }
            receiveUnlockResult(try Wire.readJSON(SessionUnlockResult.self, message.payload))
        case .video:
            throw DeskError.invalid("视频会话尚未就绪")
        case .clipboard:
            guard viewerSession.helloReceived else { throw DeskError.invalid("缺少会话信息") }
            guard viewerSession.clipboardPullPending else { return }
            viewerSession.clipboardPullPending = false
            viewerSession.clipboardPullTimeout?.cancel()
            viewerSession.clipboardPullTimeout = nil
            try receiveClipboard(message.payload)
        case .clipboardSettings:
            guard supportsClipboard else { throw DeskError.invalid("对端不支持自动剪贴板") }
            let preference = try Wire.readJSON(ClipboardPreference.self, message.payload)
            guard preference.session == clipboardSession else { throw DeskError.invalid("剪贴板会话不匹配") }
            applyRemoteClipboardPreference(preference)
            updateClipboardSync()
        case .clipboardManifest, .clipboardPull, .clipboardBegin, .clipboardEntry, .clipboardChunk, .clipboardEnd, .clipboardReceipt, .clipboardCancel:
            clipboardSync?.receive(message)
        case .inputStatus:
            guard viewerSession.helloReceived, supportsInputActions else { throw DeskError.invalid("不支持的键盘状态消息") }
            inputStatus = try Wire.readJSON(InputFeedback.self, message.payload).message
            if viewerApplications.selection != nil { showRemoteTypingNotice(String(inputStatus.prefix(160))) }
        case .streamSettingsResult:
            guard viewerSession.helloReceived, supportsLiveSettings, var tuning = videoTuning else { throw DeskError.invalid("对端不支持动态画质") }
            let result = try Wire.readJSON(StreamSettingsResult.self, message.payload)
            let previous = tuning.applied.settings
            let previousCodec = tuning.appliedCodec
            let previousChroma = tuning.appliedChroma
            let previousViewport = tuning.appliedViewport
            guard let request = try tuning.completeRequest(result,
                maximumFrameRate: supportsHigherFrameRateVideo ? StreamSettings.frameRates.last! : 60,
                enforceRequestedCeiling: viewerSession.pendingVideoUsesPresetCeiling) else { return }
            let viewportOnly = request.viewport != previousViewport && request.settings == previous
                && (request.codec ?? .h264) == previousCodec && (request.chromaSubsampling ?? .yuv420) == previousChroma
            viewerSession.videoRequestTimeout?.cancel()
            videoTuning = tuning
            activeVideoState = result.state
            canvas.setPointerFrameRate(result.state.settings.framesPerSecond)
            activeVideoCodec = tuning.appliedCodec
            let hasSource = !viewerApplications.needsSelection
            connectionDiagnostics?.anonymousExport?.update {
                $0.width = hasSource ? result.state.width : nil
                $0.height = hasSource ? result.state.height : nil
                $0.codec = tuning.appliedCodec
            }
            activeVideoChroma = tuning.appliedChroma
            // An adaptive host that updated the running encoder in place keeps the current media stream.
            let inPlace = supportsAdaptiveVideo && (result.restartsStream.map { !$0 }
                ?? (previous.longestEdge == result.state.settings.longestEdge
                    && previous.framesPerSecond == result.state.settings.framesPerSecond
                    && previousCodec == tuning.appliedCodec
                    && previousChroma == tuning.appliedChroma))
            viewerSession.media?.updateSettings(result.state.settings, restartsStream: !inPlace)
            viewerSession.mediaQuality?.receiveSettingsResult(result, for: request.settings, viewport: tuning.appliedViewport,
                                                               now: SessionClock.now)
            viewerSession.mediaQuality?.synchronizeTrueColor(tuning.appliedChroma == .yuv444)
            let wasAutomatic = viewerSession.automaticVideoSettings == request.settings
            let adjustment = wasAutomatic && result.error == nil ? viewerSession.automaticVideoAdjustment : nil
            if wasAutomatic {
                viewerSession.automaticVideoSettings = nil
                viewerSession.automaticVideoAdjustment = nil
            }
            if result.error == nil, !viewportOnly {
                let withoutTrueColor = tuning.appliedChroma == .yuv420 && (previousChroma == .yuv444
                    || adjustment == .sustainedSize && viewerSession.mediaQuality?.leftTrueColor == true)
                automaticQualityNote = Self.qualityNote(adjustment, applied: result.state.settings, withoutTrueColor: withoutTrueColor)
            }
            // Before an app is selected, the reply only acknowledges staged quality settings.
            if hasSource {
                recordVideoConfiguration(result.state, succeeded: result.error == nil, adjustment: adjustment)
                canvas.remoteSize = CGSize(width: result.state.width, height: result.state.height)
                resolution = "\(result.state.width) × \(result.state.height)"
            }
            if let error = result.error { videoSettingsStatus = "调整失败：\(error)" }
            else {
                videoSettingsStatus = "已生效：\(result.state.settings.summary)" + activeVideoFormatSuffix
                if viewerSession.pendingVideoPreferenceCanSave {
                    let manual = viewerSession.manualVideoChoice
                    let limited = manual != nil && manual != request.settings && request.settings == result.state.settings
                    confirmVideoChoice(limited ? (manual ?? result.state.settings) : result.state.settings, tuning: tuning)
                }
                saveSustainedVideoSize()
            }
            if viewerSession.pendingVideoPreferenceCanSave { viewerSession.manualVideoChoice = nil }
            // A ticket may have arrived while this request was in flight. Avoid
            // retrying the same rejected ceiling without a new user or route change.
            let rejectedLimit = viewerSession.mediaQuality?.rejectedRouteLimit(result, request: request, tuning: tuning) == true
            if !rejectedLimit { sendNextVideoSettings() }
            if !viewerSession.cursorConfigured { sendCursorRequest() }
        case .displayControl:
            guard viewerSession.helloReceived, supportsDisplaySwitching || viewerApplications.applicationOnly,
                  !viewerApplications.needsSelection, viewerSession.displayUpdatesSubscribed else {
                throw DeskError.invalid("当前连接未启用多显示器切换")
            }
            let control = try DisplayControl.read(message.payload)
            switch control.operation {
            case .state:
                if displayWindowConfirmed, control.selectedDisplayID != displayWindowTarget {
                    peer.close("分窗显示器已变化", retryable: false)
                    return
                }
                remoteDisplays = control.displays ?? []
                if let selected = control.selectedDisplayID { remoteSelectedDisplayID = selected }
                updatePreviewDisplayBinding(control.videoState)
                if let videoState = control.videoState {
                    try applyViewerDisplayVideoState(videoState)
                }
                if !displaySwitchWorking { displaySwitchStatus = currentRemoteDisplaySummary }
            case .result:
                guard let id = control.id, id == viewerSession.displaySwitchRequestID else { return }
                viewerSession.displaySwitchTimeout?.cancel()
                viewerSession.displaySwitchTimeout = nil
                viewerSession.displaySwitchRequestID = nil
                displaySwitchWorking = false
                pendingRemoteDisplayID = nil
                if let displayWindowTarget {
                    guard control.error == nil, control.selectedDisplayID == displayWindowTarget else {
                        peer.close(control.error ?? "分窗显示器不匹配", retryable: false)
                        return
                    }
                    displayWindowConfirmed = true
                }
                remoteDisplays = control.displays ?? remoteDisplays
                if let selected = control.selectedDisplayID { remoteSelectedDisplayID = selected }
                if control.error == nil { updatePreviewDisplayBinding(control.videoState) }
                if control.error == nil, let videoState = control.videoState {
                    try applyViewerDisplayVideoState(videoState)
                }
                if let error = control.error {
                    displaySwitchStatus = "切换失败：\(error)"
                } else {
                    displaySwitchStatus = "已切换到\(currentRemoteDisplayLabel)"
                }
                canvas.confirmDisplayWindowSelection()
                canvas.canControl = effectiveViewerCanControl
                publishSessionPause()
            case .subscribe, .select:
                throw DeskError.invalid("显示器控制消息方向无效")
            }
        case .audioControl:
            guard viewerSession.helloReceived, supportsRemoteAudio else {
                throw DeskError.invalid("当前连接未启用远端声音回传")
            }
            let control = try RemoteAudioControl.read(message.payload)
            guard control.operation == .status else {
                throw DeskError.invalid("远端音频状态方向无效")
            }
            guard control.requestID == nil || control.requestID == viewerSession.audioRequestID else { return }
            let wasRequested = viewerSession.audioRequestID != nil ? viewerSession.audioRequestedEnabled : nil
            viewerSession.audioTimeout?.cancel()
            viewerSession.audioTimeout = nil
            viewerSession.audioRequestID = nil
            remoteAudioWorking = false
            if control.enabled, let epoch = control.epoch {
                viewerSession.audioPlayer?.start(epoch: epoch, magicCookie: control.magicCookie, paused: sessionInputSuspended)
                remoteAudioStreaming = true
                remoteAudioStatus = control.redundantOpus == true
                    ? "正在播放远端系统声音（Opus 48 kHz · 抗丢包冗余与补偿）"
                    : "正在播放远端系统声音（Opus 48 kHz 立体声）"
            } else {
                viewerSession.audioPlayer?.stop()
                remoteAudioStreaming = false
                remoteAudioStatus = control.error.map { "远端声音未开启：\($0)" } ?? "远端声音回传已关闭"
            }
            if let wasRequested, wasRequested != remoteAudioEnabled, control.error == nil {
                sendRemoteAudioRequest()
            }
        default: throw DeskError.invalid("收到当前角色不支持的消息")
        }
    }

    private var currentRemoteDisplayLabel: String {
        if let match = remoteDisplays.first(where: { $0.id == remoteSelectedDisplayID }) {
            return "「\(match.name)」"
        }
        return "远端显示器"
    }

    private var currentRemoteDisplaySummary: String {
        if let match = remoteDisplays.first(where: { $0.id == remoteSelectedDisplayID }) {
            return "当前屏幕：\(match.summary)"
        }
        return remoteDisplays.count > 1 ? "可切换 \(remoteDisplays.count) 台远端显示器" : ""
    }

    private func applyViewerDisplayVideoState(_ videoState: VideoStreamState) throws {
        canvas.declareAnnotationCanvas(videoState)
        if videoState.canvasBinding != nil, !resolution.isEmpty,
           activeVideoState?.width == videoState.width, activeVideoState?.height == videoState.height,
           activeVideoState?.settings == videoState.settings { return }
        activeVideoState = videoState
        canvas.setPointerFrameRate(videoState.settings.framesPerSecond)
        if var tuning = videoTuning {
            try tuning.synchronizeHostState(videoState)
            videoTuning = tuning
        }
        viewerSession.media?.updateSettings(videoState.settings, restartsStream: videoState.canvasBinding == nil)
        try viewerSession.mediaQuality?.synchronizeApplied(videoState.settings,
                                                           size: (videoState.width, videoState.height),
                                                           now: SessionClock.now)
        recordVideoConfiguration(videoState)
        connectionDiagnostics?.anonymousExport?.update {
            $0.width = videoState.width
            $0.height = videoState.height
        }
        canvas.remoteSize = CGSize(width: videoState.width, height: videoState.height)
        resolution = "\(videoState.width) × \(videoState.height)"
        videoSettingsStatus = "已生效：\(videoState.settings.summary)" + activeVideoFormatSuffix
        if !viewerSession.cursorConfigured { sendCursorRequest() }
    }

    func displayWindowError(for hello: Hello) -> String? {
        if let displayWindowHostID, hello.deviceID != displayWindowHostID { return "分窗连接的主机身份已变化" }
        guard let displayWindowTarget else { return nil }
        guard hello.displaySwitchingV1 == true, hello.displayWindowsV1 == true,
              hello.displays?.contains(where: { $0.id == displayWindowTarget }) == true else {
            return "对端无法共享所选分窗显示器"
        }
        return nil
    }

    func configureRemoteDisplays(from hello: Hello) {
        supportsDisplaySwitching = hello.displaySwitchingV1 == true
        supportsDisplayWindows = supportsDisplaySwitching && hello.displayWindowsV1 == true
        remoteDisplays = supportsDisplaySwitching ? (hello.displays ?? []) : []
        remoteSelectedDisplayID = supportsDisplaySwitching ? (hello.selectedDisplayID ?? remoteDisplays.first?.id ?? 0) : 0
        displaySwitchStatus = supportsDisplaySwitching ? currentRemoteDisplaySummary : ""
    }

    func canSelectRemoteDisplay(_ id: UInt32) -> Bool {
        connected && supportsDisplaySwitching && !viewerApplications.scoped && !displaySwitchWorking && displayWindowTarget == nil
            && id != remoteSelectedDisplayID && displayAvailableInWindow?(id) != false
            && remoteDisplays.contains(where: { $0.id == id })
    }

    func selectRemoteDisplay(_ id: UInt32) {
        guard canSelectRemoteDisplay(id) else { return }
        requestRemoteDisplay(id, keepDisplay: false)
    }

    private func requestRemoteDisplay(_ id: UInt32, keepDisplay: Bool) {
        guard let peer, !displaySwitchWorking else { return }
        canvas.releaseControl()
        let request = DisplayControl.select(displayID: id, keepDisplay: supportsDisplayWindows ? keepDisplay : nil)
        guard let requestID = request.id, let message = try? request.message() else { return }
        viewerSession.displaySwitchTimeout?.cancel()
        viewerSession.displaySwitchRequestID = requestID
        displaySwitchWorking = true
        pendingRemoteDisplayID = id
        if supportsDisplayWindows { canvas.requiresDisplayWindowBinding = true }
        refreshViewerControl()
        publishSessionPause()
        let targetName = remoteDisplays.first(where: { $0.id == id })?.name ?? "显示器"
        displaySwitchStatus = "正在切换到「\(targetName)」…"
        peer.send(message)
        let viewer = viewerSession
        viewer.displaySwitchTimeout = Task { [weak self, weak peer, weak viewer] in
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            guard let self, let peer, let viewer, self.peer === peer, self.viewerSession === viewer,
                  viewer.displaySwitchRequestID == requestID else { return }
            viewer.displaySwitchRequestID = nil
            viewer.displaySwitchTimeout = nil
            self.displaySwitchWorking = false
            self.pendingRemoteDisplayID = nil
            self.canvas.canControl = self.effectiveViewerCanControl
            self.publishSessionPause()
            self.displaySwitchStatus = "切换显示器超时，请稍后重试"
            if self.supportsDisplayWindows { peer.close(self.displaySwitchStatus, retryable: !keepDisplay) }
        }
    }

    func chooseViewerSettings(_ settings: StreamSettings) {
        applyManualViewerVideoChoice(settings: settings, chroma: nil)
    }

    func setViewerTrueColor(_ enabled: Bool) {
        guard connected, supportsLiveSettings else { return }
        guard !enabled || supportsHEVC444Video else {
            videoSettingsStatus = "4:4:4 真彩需两端均为 Apple 芯片硬件编解码并更新版本"
            return
        }
        applyManualViewerVideoChoice(settings: viewerSettings, chroma: enabled ? .yuv444 : .yuv420)
    }

    func chooseViewerPreset(_ preset: SessionQualityPreset) {
        let plan = preset.isScenario ? viewerSession.presetCapabilities?.plan(for: preset) : nil
        let chroma = plan?.chroma ?? (supportsHEVC444Video ? (preset.prefersTrueColor ? .yuv444 : .yuv420) : nil)
        applyManualViewerVideoChoice(settings: plan?.settings ?? viewerSettings(for: preset),
                                     chroma: chroma, preset: preset, plan: plan)
    }

    private func applyManualViewerVideoChoice(settings selected: StreamSettings, chroma: VideoChromaSubsampling?,
                                              preset: SessionQualityPreset? = nil, plan: SessionPresetPlan? = nil) {
        guard viewerMayTuneVideo, var tuning = videoTuning else { return }
        // A picker edits a copy of the current ceiling. Keep any fractional relay
        // rate out of that choice and reapply the current route before sending.
        var settings = selected
        settings.relayVideoKbpsV1 = nil
        guard supportsExtendedVideoSettings || settings == settings.legacyCompatible else {
            videoSettingsStatus = "共享端需更新后才能使用原分辨率和 30 Mbps"
            return
        }
        guard supportsHighRefreshVideoSettings || settings == settings.extendedCompatible else {
            videoSettingsStatus = "60 fps 与 60/100 Mbps 需两端更新后使用"
            return
        }
        guard supportsHigherFrameRateVideo || settings.framesPerSecond <= 60 else {
            videoSettingsStatus = "超过 60 fps 的档位需两端更新后使用"
            return
        }
        let target = viewerSession.mediaQuality?.settingsForRoute(settings) ?? settings
        do { try settings.validateControlValues(); try tuning.choose(target) }
        catch { videoSettingsStatus = error.localizedDescription; return }
        tuning.applyPresetFormat(plan)
        // Choosing again also brings back the 4:4:4 that compute pressure gave up.
        let chroma = chroma ?? (viewerSession.mediaQuality?.leftTrueColor == true ? .yuv444 : nil)
        if let chroma, supportsHEVC444Video {
            tuning.chooseChromaSubsampling(chroma)
            if plan == nil { savedChromaPreference = chroma }
        }
        viewerSession.didChooseVideoManually = true
        viewerSession.selectedPreset = preset.flatMap { $0.isScenario ? $0 : nil }
        viewerSession.selectedPresetPlan = plan
        viewerSession.manualVideoChoice = settings
        viewerSession.pendingPreset = preset.map { ($0, target) }
        viewerQualityPolicy.chooseManually()
        viewerSession.automaticVideoSettings = nil
        viewerSession.automaticVideoAdjustment = nil
        _ = try? viewerSession.mediaQuality?.chooseManually(settings, now: SessionClock.now)
        if let pending = tuning.pending {
            viewerSession.pendingVideoPreferenceCanSave = pending.settings == target
                && (pending.codec ?? .h264) == tuning.desiredCodec
                && (pending.chromaSubsampling ?? .yuv420) == tuning.desiredChroma
                && (pending.main10DecodeColorV1 == .main10PQ) == tuning.acceptsMain10PQ
        }
        videoTuning = tuning
        viewerSession.videoDebounceTask?.cancel()
        if tuning.pending == nil,
           tuning.applied.settings == target,
           tuning.desiredCodec == tuning.appliedCodec,
           tuning.desiredChroma == tuning.appliedChroma, !tuning.colorPreferenceChanged {
            viewerSession.pendingPreset = nil
            viewerSession.manualVideoChoice = nil
            confirmVideoChoice(settings, tuning: tuning)
            return
        }
        let viewer = viewerSession
        viewer.videoDebounceTask = Task { [weak self, weak viewer] in
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            guard let self, let viewer, self.viewerSession === viewer else { return }
            self.sendNextVideoSettings()
        }
    }

    private func confirmVideoChoice(_ settings: StreamSettings, tuning: VideoTuningSession) {
        let plan = viewerSession.selectedPresetPlan
        var confirmed = plan?.settings ?? settings
        confirmed.relayVideoKbpsV1 = nil
        if savedChromaPreference != nil || plan != nil { savedChromaPreference = plan?.chroma ?? tuning.appliedChroma }
        savedVideoPreset = viewerSession.selectedPreset
        _ = viewerQualityPolicy.confirm(confirmed, maySave: true)
        saveVideoPreference(confirmed)
    }

    private func applyInitialVideoQualityIfReady() {
        guard viewerMayTuneVideo, !viewerSession.awaitingInitialViewport, var tuning = videoTuning,
              let settings = viewerQualityPolicy.takeInitialAutomaticSettings(supportsExtended: supportsExtendedVideoSettings,
                                                                              supportsHighRefresh: supportsHighRefreshVideoSettings) else { return }
        do { try tuning.choose(settings) }
        catch { videoSettingsStatus = error.localizedDescription; return }
        videoTuning = tuning
        sendNextVideoSettings()
    }

    func setRemoteMuted(_ enabled: Bool) {
        requestSessionEffects(SessionEffectsState(muted: enabled, privacy: sessionEffects.privacy,
                                                  lockOnDisconnect: sessionEffects.lockOnDisconnect,
                                                  dimBuiltInDisplay: sessionEffects.dimBuiltInDisplay))
    }

    func setRemotePrivacy(_ enabled: Bool) {
        requestSessionEffects(SessionEffectsState(muted: sessionEffects.muted, privacy: enabled,
                                                  lockOnDisconnect: sessionEffects.lockOnDisconnect,
                                                  dimBuiltInDisplay: sessionEffects.dimBuiltInDisplay))
    }

    func setRemoteLockOnDisconnect(_ enabled: Bool) {
        guard supportsSessionLock || !enabled else { return }
        requestSessionEffects(SessionEffectsState(muted: sessionEffects.muted, privacy: sessionEffects.privacy,
                                                  lockOnDisconnect: enabled, dimBuiltInDisplay: sessionEffects.dimBuiltInDisplay))
    }

    func setRemoteDisplayDim(_ enabled: Bool) {
        guard hostDisplayDimmable || !enabled else { return }
        requestSessionEffects(SessionEffectsState(muted: sessionEffects.muted, privacy: sessionEffects.privacy,
                                                  lockOnDisconnect: sessionEffects.lockOnDisconnect, dimBuiltInDisplay: enabled))
    }

    // MARK: Lock screen password

    private static let autoUnlockKey = "autoUnlockRecords"
    private static func autoUnlocks(_ id: String) -> Bool {
        UserDefaults.standard.stringArray(forKey: autoUnlockKey)?.contains(id) == true
    }
    private static func setAutoUnlock(_ enabled: Bool, for id: String) {
        var records = Set(UserDefaults.standard.stringArray(forKey: autoUnlockKey) ?? [])
        if enabled { records.insert(id) } else { records.remove(id) }
        UserDefaults.standard.set(records.sorted(), forKey: autoUnlockKey)
    }

    /// The saved record of the current viewer connection.
    var currentRecordID: UUID? {
        guard mode == .viewer, let target else { return nil }
        if target.reuseSavedRecord || target.tailnetHost != nil { return target.recordID }
        return ConnectionStore.matching(connections, address: target.address, port: target.port,
                                        preferredID: target.recordID, relay: target.relay)?.id
    }

    private var unlockBinding: UnlockPasswordBinding? {
        if let attempt = accountAttempt {
            guard connected, viewerSession.helloReceived, let cache = attempt.cache,
                  let snapshot = services.account.snapshot, attempt.destination.matches(snapshot) else { return nil }
            // Only a verified personal account exchange issues a full credential.
            if cache.credential.scope == .full {
                guard let owner = AccountInstallationBinding(snapshot: snapshot),
                      snapshot.devices.contains(where: { !$0.isSelf && $0.uuid == cache.host.uuid }) else { return nil }
                return .account(owner: owner, peer: cache.host.uuid)
            }
        }
        guard let id = currentRecordID, let key = target?.key else { return nil }
        return .paired(record: id, key: key)
    }

    var unlockConfigurationID: String? { unlockBinding?.configurationID }
    var usesAccountUnlockIdentity: Bool { unlockBinding?.usesAccountIdentity == true }

    func refreshUnlockState() {
        viewerSession.unlockStateTask?.cancel()
        viewerSession.unlockStateTask = nil
        guard let binding = unlockBinding else { unlockPasswordSaved = false; autoUnlockEnabled = false; return }
        do { unlockPasswordSaved = try binding.password(in: KeyStore.secrets) != nil }
        catch { unlockPasswordSaved = false; unlockStatus = error.localizedDescription }
        autoUnlockEnabled = unlockPasswordSaved && Self.autoUnlocks(binding.preferenceID)
    }

    private func refreshUnlockStateAsync(peer: Peer, screenLocked: Bool) {
        let viewer = viewerSession
        viewer.unlockStateTask?.cancel()
        guard let binding = unlockBinding else {
            unlockPasswordSaved = false
            autoUnlockEnabled = false
            return
        }
        let connection = generation
        let autoUnlocks = Self.autoUnlocks(binding.preferenceID)
        viewer.unlockStateTask = Task { [weak self, weak peer, weak viewer] in
            let result: Result<Bool, Error> = await Task.detached(priority: .utility) {
                Result { try binding.password(in: KeyStore.secrets) != nil }
            }.value
            guard let self, let peer, let viewer, !Task.isCancelled,
                  self.generation == connection, self.peer === peer, self.viewerSession === viewer,
                  self.connected, self.unlockBinding == binding else { return }
            viewer.unlockStateTask = nil
            switch result {
            case .success(let saved):
                self.unlockPasswordSaved = saved
                self.autoUnlockEnabled = saved && autoUnlocks
            case .failure(let error):
                self.unlockPasswordSaved = false
                self.autoUnlockEnabled = false
                self.unlockStatus = error.localizedDescription
            }
            if self.activeRouteBenchmarkOverride == nil, self.supportsSessionUnlock,
               screenLocked, self.autoUnlockEnabled {
                self.scheduleAutoUnlock(peer: peer)
            } else if self.activeRouteBenchmarkOverride == nil, self.supportsSessionUnlock, screenLocked,
                      self.unlockPasswordSaved, !self.viewerApplications.scoped {
                self.unlockOffered = true
            }
        }
    }

    func saveUnlockPassword(_ password: String, autoUnlock: Bool = true) -> Bool {
        viewerSession.unlockStateTask?.cancel()
        viewerSession.unlockStateTask = nil
        guard let binding = unlockBinding else { unlockStatus = "请先连接并验证要配置的设备"; return false }
        do {
            try binding.save(password, in: KeyStore.secrets)
            Self.setAutoUnlock(autoUnlock, for: binding.preferenceID)
            unlockPasswordSaved = true
            autoUnlockEnabled = autoUnlock
            unlockStatus = autoUnlock ? "锁屏密码已保存，之后连接到锁屏的被控 Mac 时自动解锁" : "锁屏密码已保存，自动解锁已关闭"
            return true
        } catch {
            unlockStatus = error.localizedDescription
            return false
        }
    }

    func removeUnlockPassword() {
        guard let binding = unlockBinding else { return }
        do {
            try KeyStore.removeSecret(account: binding.storageKey)
            Self.setAutoUnlock(false, for: binding.preferenceID)
            unlockStatus = "已删除此设备保存的锁屏密码"
        } catch { unlockStatus = error.localizedDescription }
        refreshUnlockState()
    }

    func setAutoUnlock(_ enabled: Bool) {
        guard let binding = unlockBinding, unlockPasswordSaved || !enabled else { return }
        Self.setAutoUnlock(enabled, for: binding.preferenceID)
        refreshUnlockState()
    }

    func unlockNow() { sendUnlockRequest(automatic: false) }

    /// Waits for the first picture plus a moment, so the lock screen is visible before the field fills in.
    private func scheduleAutoUnlock(peer: Peer) {
        let viewer = viewerSession
        viewer.unlockTask?.cancel()
        viewer.unlockTask = Task { [weak self, weak peer, weak viewer] in
            for _ in 0..<100 {
                guard let self, let viewer, self.viewerSession === viewer else { return }
                if viewer.mediaCommitted || !self.supportsMediaTransport { break }
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
            do { try await Task.sleep(for: .milliseconds(1500)) } catch { return }
            // Remembered switches are requested at hello; the curtain and the dark display have to be in place before the desktop is.
            for _ in 0..<200 {
                guard let self, let viewer, self.viewerSession === viewer else { return }
                if !self.sessionEffectsWorking { break }
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
            guard let self, let peer, let viewer, self.peer === peer, self.viewerSession === viewer, self.connected else { return }
            if self.sessionEffectsMemory.remembered.privacy, !self.sessionEffects.privacy {
                self.showUnlockNotice("防窥没有开启，为免被控 Mac 在本地露出桌面，未自动解锁；可在“被控端隐私与安全”中手动解锁")
                return
            }
            // Only a dimming that was tried counts; a host without a dimmable built-in display was never asked.
            if self.sessionEffectsMemory.remembered.dimBuiltInDisplay, self.hostDisplayDimmable, !self.sessionEffects.dimBuiltInDisplay {
                self.showUnlockNotice("内建屏幕亮度没有归零，为免被控 Mac 在本地露出桌面，未自动解锁；可在“被控端隐私与安全”中手动解锁")
                return
            }
            self.sendUnlockRequest(automatic: true)
        }
    }

    private func sendUnlockRequest(automatic: Bool) {
        guard mode == .viewer, connected, !viewerApplications.scoped, supportsSessionUnlock, let peer, viewerSession.unlockRequestID == nil,
              let binding = unlockBinding, !automatic || Self.autoUnlocks(binding.preferenceID) else { return }
        let request: SessionUnlockRequest
        do {
            guard let password = try binding.password(in: KeyStore.secrets) else {
                unlockStatus = "请为当前设备保存锁屏密码后重试"
                return
            }
            request = try SessionUnlockRequest(password: password)
            peer.send(try Wire.json(.sessionUnlockRequest, request))
        } catch { unlockStatus = error.localizedDescription; return }
        let viewer = viewerSession
        viewer.unlockRequestID = request.id
        viewer.unlockAutomatic = automatic
        unlockWorking = true
        DiagnosticLog.shared.record(.sessionUnlock, role: .viewer, state: .requested)
        showUnlockNotice(automatic ? "被控 Mac 处于锁屏状态，正在自动输入密码解锁…" : "正在向被控 Mac 的锁屏界面输入密码…", persistent: true)
        viewer.unlockTimeout?.cancel()
        viewer.unlockTimeout = Task { [weak self, weak viewer] in
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            guard let self, let viewer, self.viewerSession === viewer, viewer.unlockRequestID == request.id else { return }
            viewer.unlockRequestID = nil
            self.unlockWorking = false
            self.showUnlockNotice("被控端 30 秒内没有回复解锁结果")
        }
    }

    private func receiveUnlockResult(_ result: SessionUnlockResult) {
        let viewer = viewerSession
        guard result.id == viewer.unlockRequestID else { return }
        viewer.unlockRequestID = nil
        viewer.unlockTimeout?.cancel()
        unlockWorking = false
        DiagnosticLog.shared.record(.sessionUnlock, role: .viewer,
            state: result.outcome == .unlocked ? .succeeded : result.outcome == .notLocked ? .disabled : .failed)
        switch result.outcome {
        case .unlocked:
            showUnlockNotice(viewer.unlockAutomatic ? "已自动解锁 · 连接时被控 Mac 处于锁屏状态" : "已输入锁屏密码，被控 Mac 已解锁")
        case .notLocked: showUnlockNotice(result.error ?? "被控 Mac 当前没有锁屏，未输入密码")
        case .failed: showUnlockNotice("自动解锁未完成：" + (result.error ?? "原因未知"))
        }
    }

    private func showUnlockNotice(_ text: String, persistent: Bool = false) {
        unlockNoticeTask?.cancel()
        unlockNotice = text
        unlockStatus = text
        guard !persistent else { return }
        unlockNoticeTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            self?.unlockNotice = nil
        }
    }

    func supportsDesktopAction(_ action: RemoteDesktopAction) -> Bool {
        guard supportsDesktopActions else { return false }
        switch action {
        case .previousSpace, .nextSpace, .missionControl: return true
        case .showDesktop: return supportsShowDesktop
        case .lockScreen: return supportsLockScreenAction
        case .restartSystem: return supportsRestartSystem
        case .shutDownSystem: return supportsShutDownSystem
        }
    }

    func sendDesktopAction(_ action: RemoteDesktopAction) {
        guard mode == .viewer, desktopActionUnavailableReason == nil, let peer,
              supportsDesktopAction(action),
              viewerPermits(action.requiredSessionPermissions) else { return }
        canvas.releaseControl()
        let viewer = viewerSession
        let request = DesktopActionRequest(action: action)
        viewer.desktopActionRequest = request
        desktopActionWorking = true
        desktopActionStatus = "正在发送桌面操作…"
        showDesktopActionNotice(nil)
        publishSessionPause()
        do { peer.send(try Wire.json(.desktopActionRequest, request)) }
        catch {
            viewer.desktopActionRequest = nil
            desktopActionWorking = false
            desktopActionStatus = error.localizedDescription
            showDesktopActionNotice(error.localizedDescription)
            publishSessionPause()
            return
        }
        viewer.desktopActionTimeout = Task { [weak self, weak peer, weak viewer] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            guard let self, let peer, let viewer, self.peer === peer, self.viewerSession === viewer,
                  viewer.desktopActionRequest?.id == request.id else { return }
            viewer.desktopActionRequest = nil
            viewer.desktopActionTimeout = nil
            self.desktopActionWorking = false
            self.desktopActionStatus = "未收到桌面操作回执，请查看远端画面；未自动重试。"
            self.showDesktopActionNotice(self.desktopActionStatus)
            self.publishSessionPause()
        }
    }

    func registerInputBlockNotice(in extensions: AppleSessionExtensions) {
        extensions.register(.inputBlockNotice, requiring: .inputBlockNotice, consent: {
            .init(hostAllows: true, viewerAllows: true)
        }) { [weak self] message in
            guard message.payload == Data([1]) else { return }
            let notice = QuietDeskText.text("远端的管理员权限窗口拦截了键盘和鼠标输入。请在被控电脑上以管理员身份运行 QuietDesk，或改用开机无人值守连接。")
            self?.showDesktopActionNotice(notice, duration: .seconds(8))
        }
    }

    // Success shows only on the remote picture; the full-screen panel shows desktopActionStatus instead.
    private func showDesktopActionNotice(_ text: String?, duration: Duration = .seconds(5)) {
        desktopActionNoticeTask?.cancel()
        desktopActionNotice = text
        guard text != nil else { return }
        desktopActionNoticeTask = Task { [weak self] in
            do { try await Task.sleep(for: duration) } catch { return }
            self?.desktopActionNotice = nil
        }
    }

    private func applyHostDesktopAction(_ request: DesktopActionRequest, peer: Peer) {
        let host = hostSession
        if let result = host.lastDesktopActionResult, result.id == request.id {
            if let reply = try? Wire.json(.desktopActionResult, result) { peer.send(reply) }
            return
        }
        let power = request.action.isPowerAction
        let required = request.action.requiredSessionPermissions
        let gate = host.tools?.gate
        let powerTicket = power ? gate.flatMap { $0.authorize(required, for: $0.binding) } : nil
        func powerResult(_ submission: PowerSubmission) -> DesktopActionResult {
            DesktopActionResult(for: request, powerOutcome: submission.outcome, error: submission.error,
                                using: host.extensions.capabilities ?? .host(advertised: false))
        }
        let rejection: String?
        if host.applications.scoped { rejection = "请先返回完整桌面再执行桌面操作" }
        else if !canControl || host.injector == nil { rejection = "被控端尚不能接收控制输入" }
        else if power && powerTicket == nil { rejection = "本机未授予电源操作权限" }
        else if hostApprovalSuspendsInput { rejection = hostApprovalBlockReason }
        else if host.paused || host.pauseTask != nil { rejection = "远端画面暂停或恢复中，请稍候" }
        else if host.unlockTask != nil { rejection = "远端正在解锁，请稍候" }
        else if host.desktopActionTask != nil { rejection = "正在发送上一次桌面操作，请稍候" }
        else { rejection = nil }
        if let rejection {
            let result = power ? powerResult((.denied, rejection)) : DesktopActionResult(id: request.id, error: rejection)
            if let reply = try? Wire.json(.desktopActionResult, result) { peer.send(reply) }
            return
        }
        host.injector?.releaseAll()
        let executor = host.desktopActions ?? RemoteDesktopActionExecutor()
        host.desktopActions = executor
        host.desktopActionTask = Task { [weak self, weak peer, weak host] in
            guard let self, let peer, let host, self.peer === peer, self.hostSession === host else { return }
            let result: DesktopActionResult
            @MainActor func sessionReady() -> Bool {
                self.peer === peer && self.hostSession === host && !self.hostApprovalSuspendsInput
                    && !host.paused && host.pauseTask == nil && host.unlockTask == nil && !Task.isCancelled
            }
            if let gate, let powerTicket {
                let submission = await executor.performPower(request.action) {
                    sessionReady() && gate.perform(powerTicket, requiring: required) {}
                }
                result = powerResult(submission)
            } else {
                let error = sessionReady() && self.canControl
                    ? await executor.perform(request.action) : "会话状态已变化，桌面操作已取消"
                result = DesktopActionResult(id: request.id, error: error)
            }
            guard self.peer === peer, self.hostSession === host else { return }
            host.desktopActionTask = nil
            self.syncHostInputGate(host)
            host.lastDesktopActionResult = result
            if let reply = try? Wire.json(.desktopActionResult, result) { peer.send(reply) }
        }
        syncHostInputGate(host)
    }

    private func applyHostUnlock(_ request: SessionUnlockRequest, peer: Peer) {
        let host = hostSession
        if hostRoot.managedMac.recoveryEnabled || host.applications.scoped {
            if let reply = try? Wire.json(.sessionUnlockResult, SessionUnlockResult(id: request.id, outcome: .failed,
                error: "等待现场解锁")) { peer.send(reply) }
            return
        }
        if !host.permitsRemoteControl(locallyAllowed: mayInjectInboundInput) {
            if let reply = try? Wire.json(.sessionUnlockResult, SessionUnlockResult(id: request.id, outcome: .failed,
                error: "被控端已设为仅允许观看，禁止远端自动输入锁屏密码")) { peer.send(reply) }
            return
        }
        // A second request must not replace the running task, which clearSession has to be able to cancel.
        if hostApprovalSuspendsInput {
            if let reply = try? Wire.json(.sessionUnlockResult, SessionUnlockResult(id: request.id, outcome: .failed,
                error: hostApprovalBlockReason)) { peer.send(reply) }
            return
        }
        guard host.unlockTask == nil else {
            if let reply = try? Wire.json(.sessionUnlockResult, SessionUnlockResult(id: request.id, outcome: .failed,
                error: "正在输入上一次的解锁密码")) { peer.send(reply) }
            return
        }
        let unlocker = host.unlocker ?? HostScreenUnlocker()
        host.unlocker = unlocker
        host.desktopActionTask?.cancel()
        host.desktopActions?.cancel()
        host.typeTextTask?.cancel()
        syncHostInputGate(host)
        host.injector?.releaseAll()
        DiagnosticLog.shared.record(.sessionUnlock, role: .host, state: .requested)
        host.unlockTask = Task { [weak self, weak peer, weak host] in
            let result = await unlocker.unlock(request)
            host?.unlockTask = nil
            guard let self, let peer, let host, self.peer === peer, self.hostSession === host, !Task.isCancelled else { return }
            DiagnosticLog.shared.record(.sessionUnlock, role: .host,
                state: result.outcome == .unlocked ? .succeeded : result.outcome == .notLocked ? .disabled : .failed)
            if let reply = try? Wire.json(.sessionUnlockResult, result) { peer.send(reply) }
        }
    }

    func typeLocalClipboardText() {
        guard mode == .viewer else { return }
        if let reason = remoteTypingUnavailableReason {
            showRemoteTypingNotice(reason)
            return
        }
        guard !ClipboardPrivacy.isSensitive() else {
            showRemoteTypingNotice("本机剪贴板内容已标记为敏感，请使用「输入文字/密码模拟键入…」手动确认发送")
            return
        }
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else {
            showRemoteTypingNotice("本机剪贴板中没有可模拟键入的纯文本")
            return
        }
        _ = sendRemoteTypedText(text, submitReturn: false)
    }

    @discardableResult
    func sendRemoteTypedText(_ rawText: String, submitReturn: Bool = false) -> Bool {
        guard mode == .viewer else { return false }
        if let reason = remoteTypingUnavailableReason {
            showRemoteTypingNotice(reason)
            return false
        }
        guard let peer else { return false }
        var request: TypeTextRequest
        do {
            request = try TypeTextRequest(text: rawText, submitReturn: submitReturn)
            request.applicationEpoch = viewerApplications.selection?.epoch
        } catch {
            showRemoteTypingNotice(error.localizedDescription)
            return false
        }
        canvas.releaseControl()
        let viewer = viewerSession
        viewer.typeTextTimeout?.cancel()
        viewer.typeTextRequestID = request.id
        viewer.typeTextCharacterCount = request.text.count
        remoteTypingWorking = true
        let statusMessage = "正在模拟键入 \(request.text.count) 个字符（不写入远端剪贴板）…"
        remoteTypingStatus = statusMessage
        showRemoteTypingNotice(statusMessage, persistent: true)
        do {
            peer.send(try Wire.json(.typeTextRequest, request))
        } catch {
            viewer.typeTextRequestID = nil
            viewer.typeTextCharacterCount = 0
            remoteTypingWorking = false
            showRemoteTypingNotice(error.localizedDescription)
            return false
        }
        let timeoutSeconds = max(10.0, Double(request.text.count) * 0.05 + 8.0)
        viewer.typeTextTimeout = Task { [weak self, weak peer, weak viewer] in
            do { try await Task.sleep(for: .seconds(timeoutSeconds)) } catch { return }
            guard let self, let peer, let viewer, self.peer === peer, self.viewerSession === viewer,
                  viewer.typeTextRequestID == request.id else { return }
            viewer.typeTextRequestID = nil
            viewer.typeTextCharacterCount = 0
            viewer.typeTextTimeout = nil
            self.remoteTypingWorking = false
            self.showRemoteTypingNotice("未收到模拟键入完成回执，请检查远端输入框；未自动重试")
        }
        return true
    }

    func cancelRemoteTypedText() {
        guard mode == .viewer, let requestID = viewerSession.typeTextRequestID else { return }
        viewerSession.typeTextRequestID = nil
        viewerSession.typeTextCharacterCount = 0
        viewerSession.typeTextTimeout?.cancel()
        viewerSession.typeTextTimeout = nil
        remoteTypingWorking = false
        if connected, let peer, let payload = try? Wire.json(.typeTextRequest, TypeTextRequest.cancel(id: requestID)) {
            peer.send(payload)
        }
        showRemoteTypingNotice("已停止远端模拟键入")
    }

    private func receiveTypeTextResult(_ result: TypeTextResult) {
        let viewer = viewerSession
        guard result.id == viewer.typeTextRequestID else { return }
        viewer.typeTextRequestID = nil
        viewer.typeTextCharacterCount = 0
        viewer.typeTextTimeout?.cancel()
        viewer.typeTextTimeout = nil
        remoteTypingWorking = false
        if let error = result.error {
            showRemoteTypingNotice(error)
        } else if result.cancelled {
            showRemoteTypingNotice("模拟键入已停止（已输入 \(result.typedCount) 个字符）")
        } else {
            showRemoteTypingNotice("已完成模拟键入（共 \(result.typedCount) 个字符，未写入远端剪贴板）")
        }
    }

    private func showRemoteTypingNotice(_ text: String, persistent: Bool = false) {
        remoteTypingNoticeTask?.cancel()
        remoteTypingNotice = text
        remoteTypingStatus = text
        guard !persistent else { return }
        remoteTypingNoticeTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            self?.remoteTypingNotice = nil
        }
    }

    private func applyHostTypeText(_ request: TypeTextRequest, peer: Peer) {
        let host = hostSession
        if request.cancel {
            if host.typeTextRequestID == request.id {
                host.typeTextTask?.cancel()
            }
            return
        }
        let rejection: String?
        let application = host.applications.active?.input
        if LoginWindowHost.active {
            rejection = "登录窗口阶段不支持模拟键入，请直接用键盘输入"
        } else if host.applications.needsSelection || host.displayTask != nil || host.applications.awaitingBinding || application?.epoch != request.applicationEpoch || application?.acceptsKeyboard() == false {
            rejection = "应用窗口或焦点已变化，请重新选择"
        } else if !canControl || host.injector == nil {
            rejection = "被控端当前不允许接收键盘输入"
        } else if hostApprovalSuspendsInput {
            rejection = hostApprovalBlockReason
        } else if host.pauseBlocksInput || host.pauseTask != nil {
            rejection = "远端画面暂停或恢复中，请稍候"
        } else if host.unlockTask != nil {
            rejection = "远端正在解锁，请稍候"
        } else if host.desktopActionTask != nil {
            rejection = "正在发送桌面操作，请稍候"
        } else if host.typeTextTask != nil {
            rejection = "正在执行上一次模拟键入，请稍候"
        } else {
            rejection = nil
        }
        if let rejection {
            if let result = try? TypeTextResult(id: request.id, typedCount: 0, error: rejection),
               let reply = try? Wire.json(.typeTextResult, result) {
                peer.send(reply)
            }
            return
        }
        let typer = HostTextTyper(canInject: { [weak self, weak peer, weak host] in
            guard let self, let peer, let host else { return false }
            return self.peer === peer
                && self.hostSession === host
                && self.canControl
                && !host.paused
                && host.pauseTask == nil
                && !self.hostApprovalSuspendsInput
                && host.displayTask == nil && application?.epoch == host.applications.active?.input.epoch
                && host.tools?.gate.snapshot.permissions.contains(.input) == true
                && application?.acceptsKeyboard() != false
        }, targetPID: application?.layout.pid)
        host.textTyper = typer
        host.typeTextRequestID = request.id
        host.injector?.releaseAll()
        syncHostInputGate(host)
        host.typeTextTask = Task { [weak self, weak peer, weak host] in
            let result = await typer.type(request)
            guard let self, let peer, let host, self.peer === peer, self.hostSession === host else { return }
            if host.typeTextRequestID == request.id {
                host.typeTextRequestID = nil
                host.typeTextTask = nil
            }
            self.syncHostInputGate(host)
            if let reply = try? Wire.json(.typeTextResult, result) {
                peer.send(reply)
            }
        }
    }

    private func requestSessionEffects(_ desired: SessionEffectsState, automatic: Bool = false) {
        guard connected, supportsSessionEffects, !sessionEffectsWorking, let peer else { return }
        let viewer = viewerSession
        let request = SessionEffectsRequest(state: desired)
        viewerSession.effectsRequestID = request.id
        if !automatic { sessionEffectsMemory.requested(request, from: sessionEffects) }
        sessionEffectsWorking = true
        sessionEffectsStatus = automatic ? "正在开启已记住的被控端设置…" : "正在应用被控端设置…"
        do { peer.send(try Wire.json(.sessionEffectsRequest, request)) }
        catch {
            sessionEffectsWorking = false; viewerSession.effectsRequestID = nil; sessionEffectsMemory.cancel()
            sessionEffectsStatus = error.localizedDescription; return
        }
        viewerSession.effectsRequestTimeout?.cancel()
        viewer.effectsRequestTimeout = Task { [weak self, weak peer, weak viewer] in
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            guard let self, let peer, let viewer, self.peer === peer, self.viewerSession === viewer,
                  viewer.effectsRequestID == request.id else { return }
            peer.close("被控端设置超过 15 秒未确认，已断开以恢复本机状态", retryable: true)
        }
    }

    private func installHostSessionEffects(for peer: Peer) {
        let host = hostSession
        let effects = HostSessionEffects()
        host.effects = effects
        effects.onStateChange = { [weak self, weak peer, weak effects, weak host] state, message in
            guard let self, let peer, let effects, let host, self.peer === peer, self.hostSession === host, host.effects === effects else { return }
            if self.sessionEffects.privacy != state.privacy {
                DiagnosticLog.shared.record(.privacyCurtain, role: .host, state: state.privacy ? .enabled : .disabled)
            }
            if self.sessionEffects.dimBuiltInDisplay != state.dimBuiltInDisplay {
                DiagnosticLog.shared.record(.displayDim, role: .host, state: state.dimBuiltInDisplay ? .enabled : .disabled)
            }
            self.sessionEffects = state
            host.camera.accessChanged()
            self.sessionEffectsStatus = message ?? "被控端设置已生效"
            if let result = try? Wire.json(.sessionEffectsResult, SessionEffectsResult(state: state, error: message)) { peer.send(result) }
            if !state.privacy, host.effectsTask == nil, let streamer = host.streamer {
                let token = self.generation
                let cursor = host.cursorTask, display = host.displayTask
                host.effectsTask = Task { [weak self, weak peer, weak host] in
                    guard let self, let peer, let host, self.hostSession === host else { return }
                    defer { if self.generation == token, self.peer === peer, self.hostSession === host { host.effectsTask = nil } }
                    do {
                        await cursor?.value
                        await display?.value
                        guard self.generation == token, self.peer === peer, self.hostSession === host, !Task.isCancelled else { return }
                        try await streamer.setExcludedWindows([])
                    }
                    catch {
                        guard self.generation == token, self.peer === peer, self.hostSession === host else { return }
                        self.sessionEffectsStatus = error.localizedDescription
                        peer.close("防窥已退出，但采集恢复失败，正在重建共享：\(error.localizedDescription)", retryable: true)
                    }
                }
            }
        }
        effects.onCoverWindowsChanged = { [weak self, weak peer, weak effects, weak host] windows in
            guard let self, let peer, let effects, let host, self.peer === peer, self.hostSession === host,
                  host.effects === effects, let streamer = host.streamer else { return }
            let token = self.generation
            let running = host.effectsTask
            Task { [weak self, weak peer, weak host] in
                await running?.value
                guard let self, let peer, let host, self.generation == token, self.peer === peer,
                      self.hostSession === host, effects.state.privacy, !Task.isCancelled else { return }
                do { try await streamer.setExcludedWindows(windows) }
                catch {
                    guard self.generation == token, self.peer === peer, self.hostSession === host else { return }
                    self.sessionEffectsStatus = "显示器变化后未能更新防窥采集：\(error.localizedDescription)"
                }
            }
        }
    }

    private func applyHostSessionEffects(_ request: SessionEffectsRequest, peer: Peer) {
        let host = hostSession
        guard let effects = host.effects, let streamer = host.streamer else { return }
        let locallyAllowed = mayInjectInboundInput && hostRoot.inboundSessions.count == 1
        if !host.permitsRemoteControl(locallyAllowed: locallyAllowed), request.state != effects.state {
            if let reply = try? Wire.json(.sessionEffectsResult, SessionEffectsResult(id: request.id, state: effects.state,
                error: "被控端已设为仅允许观看，当前会话不能修改本机防窥或静音状态")) { peer.send(reply) }
            return
        }
        guard host.effectsTask == nil else {
            if let reply = try? Wire.json(.sessionEffectsResult, SessionEffectsResult(id: request.id, state: effects.state,
                error: "正在处理上一项被控端设置")) { peer.send(reply) }
            return
        }
        let token = generation
        // Capture changes run in the order they were requested; the curtain never interrupts one.
        let capture = host.captureTask, cursor = host.cursorTask, pause = host.pauseTask,
            video = host.settingsTask, display = host.displayTask, audio = host.audioTask
        host.effectsTask = Task { [weak self, weak peer, weak host] in
            guard let self, let peer, let host, self.hostSession === host else { return }
            defer { if self.generation == token, self.peer === peer, self.hostSession === host { host.effectsTask = nil } }
            var failure: String?
            var filterRestoreFailed = false
            do {
                await capture?.value
                await cursor?.value
                await pause?.value
                await video?.value
                await display?.value
                await audio?.value
                try Task.checkCancellation()
                if request.state.privacy || request.state.dimBuiltInDisplay { host.camera.stop() }
                _ = try await effects.apply(request.state) { try await streamer.setExcludedWindows($0) }
            } catch { failure = error.localizedDescription }
            guard self.generation == token, self.peer === peer, self.hostSession === host, host.effects === effects, !Task.isCancelled else { return }
            if !effects.state.privacy {
                do { try await streamer.setExcludedWindows([]) }
                catch { failure = failure ?? error.localizedDescription; filterRestoreFailed = true }
            }
            guard self.generation == token, self.peer === peer, self.hostSession === host, !Task.isCancelled else { return }
            if self.sessionEffects.privacy != effects.state.privacy {
                DiagnosticLog.shared.record(.privacyCurtain, role: .host, state: effects.state.privacy ? .enabled : .disabled)
            }
            if self.sessionEffects.dimBuiltInDisplay != effects.state.dimBuiltInDisplay {
                DiagnosticLog.shared.record(.displayDim, role: .host, state: effects.state.dimBuiltInDisplay ? .enabled : .disabled)
            }
            self.sessionEffects = effects.state
            host.camera.accessChanged()
            failure = failure ?? effects.cursorNotice
            self.sessionEffectsStatus = failure ?? "被控端设置已生效"
            if let reply = try? Wire.json(.sessionEffectsResult, SessionEffectsResult(id: request.id, state: effects.state, error: failure)) { peer.send(reply) }
            if filterRestoreFailed { peer.close("采集过滤器恢复失败，正在重建共享：\(failure ?? "未知错误")", retryable: true) }
        }
    }

    private func recordObservedAV1Codec(_ codec: VideoCodec) {
        if activeVideoCodec != codec && (activeVideoCodec == .av1 || codec == .av1) {
            activeVideoCodec = codec
        }
    }

    private func fallbackFromHDR() {
        guard var tuning = videoTuning, tuning.acceptsMain10PQ else { return }
        tuning.acceptMain10PQ(false)
        videoTuning = tuning
        sendNextVideoSettings()
    }

    private func fallbackFromAV1() {
        guard var tuning = videoTuning, tuning.desiredCodec == .av1 else { return }
        tuning.chooseCodec(.h264)
        videoTuning = tuning
        sendNextVideoSettings()
    }

    private func videoViewPermissionChanged() {
        let viewer = viewerSession
        let allowed = viewerMayViewVideo
        guard videoTuning?.setViewAllowed(allowed) == true else { return }
        if !allowed {
            viewer.videoRequestTimeout?.cancel()
            viewer.videoDebounceTask?.cancel()
            viewer.pendingVideoPreferenceCanSave = false
            viewer.pendingPreset = nil
            viewer.manualVideoChoice = nil
            if viewer.mediaQuality?.pending != nil { viewer.mediaQuality?.rejectPending(now: SessionClock.now) }
            viewer.automaticVideoSettings = nil
            viewer.automaticVideoAdjustment = nil
            if viewer.cursorRequestID != nil {
                viewer.cursorTimeout?.cancel()
                viewer.cursorRequestID = nil
                viewer.cursorConfigured = false
            }
            return
        }
        // Recheck any ticket or route changes before sending a fresh request.
        sendNextVideoSettings(allowSavingChoice: false)
        // The viewport timer may have expired before the first request was sent.
        if viewer.expectsInitialVideoConfirmation { sendInitialVideoConfirmationIfNeeded() }
        if !viewer.cursorConfigured { sendCursorRequest() }
    }

    private func sendNextVideoSettings(allowSavingChoice: Bool = true) {
        guard viewerMayTuneVideo, let peer, var tuning = videoTuning else { return }
        let original = tuning.desired
        do {
            if try viewerSession.mediaQuality?.constrainNextRequest(&tuning) == true {
                if viewerSession.manualVideoChoice == nil {
                    viewerSession.automaticVideoSettings = tuning.desired
                    viewerSession.automaticVideoAdjustment = .network
                }
                if viewerSession.pendingPreset?.settings == original {
                    viewerSession.pendingPreset?.settings = tuning.desired
                }
                videoTuning = tuning
            }
        } catch { videoSettingsStatus = error.localizedDescription; return }
        if viewerSession.awaitingInitialViewport {
            viewerSession.awaitingInitialViewport = false
            viewerSession.initialViewportSettleTask?.cancel()
            viewerSession.initialViewportSettleTask = nil
            if viewerSession.supportsVideoViewport, let viewport = canvas.videoViewport {
                tuning.chooseViewport(viewport)
            }
        } else if viewerSession.supportsVideoViewport,
                  tuning.desiredViewport != canvas.videoViewport,
                  tuning.desired != tuning.applied.settings || tuning.desiredCodec != tuning.appliedCodec
                    || tuning.desiredChroma != tuning.appliedChroma || tuning.colorPreferenceChanged {
            tuning.chooseViewport(canvas.videoViewport)
        }
        guard var request = tuning.nextRequest() else {
            // A tighter ticket can turn a debounced manual change into a no-op.
            if allowSavingChoice, tuning.pending == nil, let manual = viewerSession.manualVideoChoice,
               tuning.desired == tuning.applied.settings, viewerQualityPolicy.maySaveCurrentChoice {
                confirmVideoChoice(manual, tuning: tuning)
                viewerSession.manualVideoChoice = nil
                viewerSession.pendingPreset = nil
            }
            return
        }
        if let pending = viewerSession.pendingPreset, request.settings == pending.settings {
            viewerSession.pendingPreset = nil
            if let capabilities = viewerSession.extensions.capabilities {
                request.setPresetID(pending.preset.rawValue, using: capabilities)
            }
        }
        videoTuning = tuning
        let viewportOnly = request.viewport != tuning.appliedViewport && tuning.applied.settings == request.settings
            && tuning.appliedCodec == tuning.desiredCodec && tuning.appliedChroma == tuning.desiredChroma
        viewerSession.pendingVideoPreferenceCanSave = allowSavingChoice && viewerQualityPolicy.maySaveCurrentChoice
            && viewerSession.automaticVideoSettings != request.settings
            && (!viewportOnly || viewerSession.selectedPreset != savedVideoPreset)
        videoSettingsStatus = "正在应用：\(request.settings.summary)"
        dispatchVideoSettingsRequest(request, peer: peer)
    }

    private func scheduleInitialViewportSettle() {
        let viewer = viewerSession
        viewer.awaitingInitialViewport = true
        viewer.initialViewportSettleTask?.cancel()
        viewer.initialViewportSettleTask = Task { [weak self, weak viewer] in
            do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            guard let self, let viewer, self.viewerSession === viewer, viewer.awaitingInitialViewport else { return }
            self.completeInitialVideoSettings()
        }
    }

    private func completeInitialVideoSettings() {
        let viewer = viewerSession
        viewer.awaitingInitialViewport = false
        viewer.initialViewportSettleTask?.cancel()
        viewer.initialViewportSettleTask = nil
        if viewer.supportsVideoViewport, let viewport = canvas.videoViewport {
            videoTuning?.chooseViewport(viewport)
        }
        applyInitialVideoQualityIfReady()
        sendNextVideoSettings()
        if viewer.expectsInitialVideoConfirmation { sendInitialVideoConfirmationIfNeeded() }
    }

    private func scheduleViewerVideoViewport() {
        let viewer = viewerSession
        guard connected, viewer.supportsVideoViewport else { return }
        if viewer.awaitingInitialViewport {
            guard canvas.videoViewport != nil else { return }
            // Let SessionWindowFit's already-queued main-async fit complete before sending the initial viewport.
            DispatchQueue.main.async { [weak self, weak viewer] in
                guard let self, let viewer, self.viewerSession === viewer, viewer.awaitingInitialViewport else { return }
                self.completeInitialVideoSettings()
            }
            return
        }
        viewer.videoViewportTask?.cancel()
        viewer.videoViewportTask = Task { [weak self, weak viewer] in
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            guard let self, let viewer, self.viewerSession === viewer, var tuning = self.videoTuning else { return }
            let nextViewport = self.canvas.videoViewport
            guard tuning.desiredViewport != nextViewport, !tuning.isNoOpViewportUpdate(nextViewport) else { return }
            tuning.chooseViewport(nextViewport)
            self.videoTuning = tuning
            self.sendNextVideoSettings()
        }
    }

    private func sendInitialVideoConfirmationIfNeeded() {
        guard viewerMayTuneVideo, let peer, var tuning = videoTuning,
              tuning.pending == nil, let request = tuning.initialConfirmationRequest() else { return }
        videoTuning = tuning
        viewerSession.pendingVideoPreferenceCanSave = false
        dispatchVideoSettingsRequest(request, peer: peer)
    }

    private func dispatchVideoSettingsRequest(_ request: StreamSettingsRequest, peer: Peer) {
        viewerSession.pendingVideoUsesPresetCeiling = viewerSession.selectedPreset != nil
        do { peer.send(try Wire.json(.streamSettingsRequest, request)) }
        catch { videoSettingsStatus = error.localizedDescription; peer.close(error.localizedDescription); return }
        viewerSession.expectsInitialVideoConfirmation = false
        viewerSession.videoRequestTimeout?.cancel()
        let viewer = viewerSession
        viewer.videoRequestTimeout = Task { [weak self, weak peer, weak viewer] in
            do { try await Task.sleep(for: .seconds(25)) } catch { return }
            guard let self, let peer, let viewer, self.peer === peer, self.viewerSession === viewer,
                  self.videoTuning?.pending?.id == request.id else { return }
            peer.close("画质调整超过 25 秒未确认，重新建立共享", retryable: true)
        }
    }

    /// Whether this session dialled the host directly over a local path. Account sessions use their resolved
    /// route kind (only unproxied `.lan` is local); relayed, proxied, public and overlay paths are not.
    private var viewerDialledLocally: Bool {
        MediaQualityPolicy.isLikelyLocalRoute(
            address: target?.address, usesRelayControl: viewerSession.usesRelayControl,
            usesProxy: viewerSession.directProxy != nil,
            accountRouteKind: accountAttempt?.lease?.route.kind)
    }

    /// Identifies the video route of the current target for `startingBitrates`: a relayed session and a
    /// direct one to the same Mac are different paths.
    private var startingBitrateRoute: String? {
        guard let target else { return nil }
        if viewerSession.usesRelayControl {
            guard let relay = target.relay else { return nil }
            return "relay|\(relay.endpoint.host.lowercased())|\(relay.endpoint.port)|\(relay.deviceID.uuidString)"
        }
        return "direct|\(target.address.lowercased())|\(target.port)"
    }

    private func saveVideoPreference(_ settings: StreamSettings) {
        guard activeRouteBenchmarkOverride == nil, !screenWallViewer, screenWallTile == nil, let target else { return }
        if let key = accountAttempt?.destination.videoPreferenceKey, viewerSession.didChooseVideoManually {
            let existing = AccountVideoPreferenceStore.load(forKey: key)
            let next = AccountVideoPreference(
                videoSettings: settings,
                videoPresetID: savedVideoPreset?.rawValue,
                chromaSubsampling: savedChromaPreference,
                sustainedVideoSize: nil
            )
            if existing?.videoSettings != next.videoSettings
                || existing?.videoPresetID != next.videoPresetID
                || existing?.chromaSubsampling != next.chromaSubsampling
                || existing?.sustainedVideoSize != nil {
                do {
                    try AccountVideoPreferenceStore.save(next, forKey: key)
                } catch {
                    videoSettingsStatus = "画质已生效，但保存记录失败：\(error.localizedDescription)"
                }
            }
        }
        guard let record = ConnectionStore.matching(connections, address: target.address, port: target.port, preferredID: target.recordID, relay: target.relay),
              let index = connections.firstIndex(where: { $0.id == record.id }),
              viewerSession.didChooseVideoManually || record.videoPresetID == nil,
              connections[index].videoSettings != settings
              || connections[index].chromaSubsampling != savedChromaPreference
              || connections[index].videoPresetID != savedVideoPreset?.rawValue else { return }
        connections[index].videoSettings = settings
        connections[index].videoPresetID = savedVideoPreset?.rawValue
        connections[index].chromaSubsampling = savedChromaPreference
        // Measured under the previous choice.
        connections[index].sustainedVideoSize = nil
        do {
            try ConnectionStore.save(connections)
            services.notifyConnectionsChanged(excluding: self)
        }
        catch { videoSettingsStatus = "画质已生效，但保存记录失败：\(error.localizedDescription)" }
    }

    /// Keeps the size the codecs sustained with the connection record, where the next session starts. Only a
    /// session whose video ran off the local network adapts to its codecs, so only it has something to say.
    private func saveSustainedVideoSize() {
        guard activeRouteBenchmarkOverride == nil, !screenWallViewer, screenWallTile == nil, viewerSession.mediaCommitted,
              let quality = viewerSession.mediaQuality, !quality.isLocalNetwork else { return }
        if let key = accountAttempt?.destination.videoPreferenceKey {
            AccountVideoPreferenceStore.updateSustainedVideoSize(quality.sustainedSize, forKey: key)
        }
        guard let id = currentRecordID,
              let index = connections.firstIndex(where: { $0.id == id }),
              connections[index].sustainedVideoSize != quality.sustainedSize else { return }
        connections[index].sustainedVideoSize = quality.sustainedSize
        // Losing this only makes the next session find the size again.
        if (try? ConnectionStore.save(connections)) != nil { services.notifyConnectionsChanged(excluding: self) }
    }

    func resumeSession() { recordSessionActivity() }

    private var sessionWindowFocused: Bool {
        guard NSApp.isActive, let key = NSApp.keyWindow else { return false }
        return belongsToSessionWindow(key)
    }

    /// The session window can be seen on this Mac: not minimized, hidden, fully covered or on another Space,
    /// with this login session on the console and its screens awake and unlocked.
    private var sessionWindowVisible: Bool {
        guard let window = mainWindow, window.isVisible, !window.isMiniaturized, !NSApp.isHidden,
              window.occlusionState.contains(.visible), !localScreensAsleep else { return false }
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return session?["CGSSessionScreenIsLocked"] as? Bool != true && session?["kCGSSessionOnConsoleKey"] as? Bool != false
    }

    /// Idle time counts only while nobody attends the session: its window is unfocused or cannot be seen.
    private var sessionWindowAttended: Bool { activeRouteBenchmarkOverride != nil || (sessionWindowFocused && sessionWindowVisible) }

    private func belongsToSessionWindow(_ window: NSWindow) -> Bool {
        var current: NSWindow? = window
        while let candidate = current {
            if candidate === mainWindow { return true }
            current = candidate.sheetParent ?? candidate.parent
        }
        return false
    }

    private func observeSessionEvent(_ event: NSEvent) -> NSEvent? {
        if mode == .viewer, event.type == .scrollWheel, let window = event.window,
           canvas.window === window, canvas.bounds.contains(canvas.convert(event.locationInWindow, from: nil)) {
            DiagnosticLog.shared.count(.scrollObserved)
        }
        guard mode == .viewer, supportsSessionPause || idlePolicy.isPaused || reconnecting,
              let window = event.window, belongsToSessionWindow(window) else { return event }
        let wasSuspended = sessionInputSuspended || desktopActionWorking
        let windowWasFocused = sessionWindowFocused
        observeInputOnlyExitKey(event)
        recordSessionActivity()
        let kind: RemoteInput.Kind
        switch event.type {
        case .keyDown: kind = .keyDown
        case .keyUp: kind = .keyUp
        case .flagsChanged: kind = .flags
        case .leftMouseDown, .rightMouseDown, .otherMouseDown: kind = .down
        case .leftMouseUp, .rightMouseUp, .otherMouseUp: kind = .up
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged: kind = .drag
        case .scrollWheel: kind = .scroll
        case .magnify: kind = .magnify
        case .rotate: kind = .rotate
        case .smartMagnify: kind = .smartMagnify
        default: kind = .move
        }
        var input = RemoteInput(kind: kind)
        let keyboard = kind == .keyDown || kind == .keyUp || kind == .flags
        if keyboard { input.keyCode = event.keyCode }
        else if kind == .down || kind == .up || kind == .drag {
            input.button = min(RemoteInput.maximumButtonNumber, max(0, event.buttonNumber))
        }
        input.flags = UInt64(event.modifierFlags.rawValue)
        let allowed = wakeInputGate.allows(input, suspended: wasSuspended || sessionInputSuspended || desktopActionWorking || !connected)
        let remoteTarget = canvas.isInputTarget(of: event)
        // AppKit must still receive the click that activates an inactive window.
        if !allowed && remoteTarget && windowWasFocused && kind == .scroll { DiagnosticLog.shared.count(.scrollSuppressed) }
        return !allowed && remoteTarget && windowWasFocused ? nil : event
    }

    private func dismissClipboardPrompt() {
        guard let clipboardFilePrompt else { return }
        suppressIdleFocusWake = true
        clipboardFilePrompt.dismiss()
        sessionAttentionChanged()
    }

    /// Re-reads whether the session window is focused and visible; called on focus, visibility, lock and display changes.
    func sessionAttentionChanged() {
        resumeControlIfReady()
        focusRefreshTask?.cancel()
        focusRefreshTask = Task { [weak self] in
            await Task.yield()
            guard let self, !Task.isCancelled else { return }
            if NSApp.isActive, NSApp.keyWindow == nil, let window = self.mainWindow,
               window.isVisible, !window.isMiniaturized { return }
            let resumed = self.idlePolicy.attentionChanged(now: SessionClock.now,
                attended: self.sessionWindowAttended, suppressWake: self.suppressIdleFocusWake)
            self.suppressIdleFocusWake = false
            if resumed { self.resumeIdleTransmission() }
            self.reconcileInputOnly()
        }
    }

    // Runs for every local input event, so it only checks focus: input that reaches the focused window
    // already shows someone is there, and a locked screen or sleeping display delivers none.
    private func recordSessionActivity() {
        guard mode == .viewer, supportsSessionPause || idlePolicy.isPaused || reconnecting,
              sessionWindowFocused else { return }
        if idlePolicy.activity(now: SessionClock.now, attended: true) { resumeIdleTransmission() }
    }

    private func resumeIdleTransmission() {
        guard mode == .viewer else { return }
        pauseTransmission.choose(paused: false)
        sessionPauseStatus = "正在恢复画面…"
        publishSessionPause()
        if reconnectDeferredForIdle, effectiveAutoReconnect, let target {
            reconnectDeferredForIdle = false
            freshFrameRequiredOnReconnect = true
            pauseTransmission.requireFreshFrame()
            beginConnection(target)
        } else { sendNextSessionPause() }
    }

    private func publishSessionPause() {
        if mode == .viewer {
            connectionDiagnostics?.setPaused(pauseTransmission.appliedPaused)
            let inputOnly = connected && pauseTransmission.inputOnly
            sessionPaused = idlePolicy.isPaused
                || (!inputOnly && (pauseTransmission.desiredPaused || pauseTransmission.appliedPaused))
            if inputOnlyActive != inputOnly {
                inputOnlyActive = inputOnly
                canvas.relativeMouseIgnoresPictureScale = inputOnly
                if !inputOnly, inputOnlyRestoresRelativeMouse { setRelativeMouseEnabled(false) }
                if !inputOnly { inputOnlyRestoresRelativeMouse = false }
            }
            sessionPauseWorking = pauseTransmission.pending != nil || pauseTransmission.freshFrameToken != nil
            viewerSerialBridge.accessChanged()
        } else {
            sessionPaused = hostSession.paused
            sessionPauseWorking = hostSession.pauseTask != nil
            hostSession.serialBridge.accessChanged()
        }
        refreshSystemShortcutCapture()
        refreshCapsLockActions()
        canvas.pointerInputSuspended = sessionInputSuspended || desktopActionWorking
        if mode == .viewer { viewerSession.audioPlayer?.setPaused(sessionInputSuspended || inputOnlyActive) }
        refreshClipboardFocus()
    }

    private func sendNextSessionPause() {
        guard mode == .viewer, connected, supportsSessionPause, !managedIdleLocked, let peer,
              let request = pauseTransmission.nextViewerRequest(mayView: viewerMayViewVideo) else { return }
        publishSessionPause()
        if request.keepInput != true { canvas.releaseControl() }
        do { peer.send(try Wire.json(.sessionPauseRequest, request)) }
        catch { peer.close(error.localizedDescription); return }
        viewerSession.pauseRequestTimeout?.cancel()
        let viewer = viewerSession
        viewer.pauseRequestTimeout = Task { [weak self, weak peer, weak viewer] in
            do { try await Task.sleep(for: .seconds(25)) } catch { return }
            guard let self, let peer, let viewer, self.peer === peer, self.viewerSession === viewer,
                  self.pauseTransmission.pending?.id == request.id else { return }
            peer.close("暂停/恢复超过 25 秒未确认，重新建立会话", retryable: true)
        }
    }

    private func scheduleFreshFrameTimeout(_ token: UUID, peer: Peer) {
        viewerSession.pauseRequestTimeout?.cancel()
        let viewer = viewerSession
        viewer.pauseRequestTimeout = Task { [weak self, weak peer, weak viewer] in
            do { try await Task.sleep(for: .seconds(25)) } catch { return }
            guard let self, let peer, let viewer, self.peer === peer, self.viewerSession === viewer,
                  self.pauseTransmission.freshFrameToken == token else { return }
            peer.close("恢复后超过 25 秒未收到新关键帧，重新建立会话", retryable: true)
        }
    }

    private func applyHostSessionPause(_ request: SessionPauseRequest, peer: Peer) {
        let host = hostSession
        guard !host.applications.needsSelection else {
            if let reply = try? Wire.json(.sessionPauseResult, SessionPauseResult(id: request.id, paused: false,
                error: "请先选择远程应用")) { peer.send(reply) }
            return
        }
        guard let streamer = host.streamer else { return }
        guard host.pauseTask == nil else {
            if let reply = try? Wire.json(.sessionPauseResult, SessionPauseResult(id: request.id, paused: host.paused,
                error: "正在处理上一项暂停/恢复")) { peer.send(reply) }
            return
        }
        host.desktopActionTask?.cancel()
        host.desktopActions?.cancel()
        host.typeTextTask?.cancel()
        host.injector?.releaseAll()
        let token = generation
        let capture = host.captureTask, video = host.settingsTask, cursor = host.cursorTask,
            effects = host.effectsTask, display = host.displayTask, audio = host.audioTask
        host.pauseTask = Task { [weak self, weak peer, weak host] in
            guard let self, let peer, let host, self.hostSession === host else { return }
            defer {
                if self.generation == token, self.peer === peer, self.hostSession === host {
                    host.pauseTask = nil
                    self.syncHostInputGate(host)
                    self.publishSessionPause()
                }
            }
            await capture?.value
            await video?.value
            await cursor?.value
            await effects?.value
            await display?.value
            await audio?.value
            guard self.generation == token, self.peer === peer, self.hostSession === host, host.streamer === streamer, !Task.isCancelled else { return }
            await self.suspendMediaForConfiguration(host.media)
            guard self.generation == token, self.peer === peer, self.hostSession === host, !Task.isCancelled else { return }
            var failure: String?
            do { host.paused = try await streamer.setSessionPaused(request.paused) }
            catch { failure = error.localizedDescription }
            if failure == nil || !host.paused {
                host.pausedKeepsInput = host.paused && request.keepInput == true && host.presentationID == nil && !host.applications.scoped
            }
            host.injector?.setRelativePointerSpansDisplays(host.pausedKeepsInput)
            self.syncHostInputGate(host)
            guard self.generation == token, self.peer === peer, self.hostSession === host, host.streamer === streamer, !Task.isCancelled else { return }
            if host.cursorSubscribed {
                guard let actual = streamer.currentCursorIncluded else {
                    peer.close("无法确认恢复后的光标采集状态，重新建立会话", retryable: true)
                    return
                }
                // A verified rollback can restore the previous cursor mode. Sampling
                // must follow the actual capture mode rather than the paused request.
                if failure != nil || !host.paused { host.cursorEnabled = !actual }
                if let error = host.effects?.setIndependentCursor(host.cursorEnabled), !host.cursorEnabled {
                    peer.close("本机光标恢复失败，正在结束共享：\(error)", retryable: true)
                    return
                }
                if let message = failure { failure = "\(message)；保持已确认的光标模式" }
            }
            self.sessionPauseStatus = failure ?? (host.pausedKeepsInput ? "控制端已关闭画面，仅用键盘和鼠标控制"
                : host.paused ? "控制端空闲暂停，保留加密会话" : "画面传输已恢复")
            DiagnosticLog.shared.record(host.paused ? .sessionPaused : .sessionResumed, role: .host,
                state: failure == nil ? .succeeded : .failed)
            let result = SessionPauseResult(id: request.id, paused: host.paused, error: failure)
            let reply: Message
            do { reply = try Wire.json(.sessionPauseResult, result) }
            catch { peer.close(error.localizedDescription); return }
            let resumeCapture = !host.paused && failure == nil
            host.media?.setPaused(host.paused || self.hostRoot.reversePlaybackOwner != nil)
            if !host.paused, let media = host.media {
                await media.resumeAfterConfiguration(sending: reply) {
                    if resumeCapture { streamer.resumeAfterReconfiguration() }
                }
                guard self.generation == token, self.hostSession === host, self.peer === peer, !Task.isCancelled else { return }
            } else {
                peer.send(reply)
                if resumeCapture { streamer.resumeAfterReconfiguration() }
            }
            host.camera.accessChanged()
            host.pdfPrint.accessChanged()
            host.audioSender?.setPaused(host.paused)
            if host.paused { host.cursorSampler?.stop() }
            else { self.startHostCursorSampler(host, peer: peer) }
        }
        syncHostInputGate(host)
        publishSessionPause()
    }

    private func syncHostInputGate(_ targetHost: HostSession? = nil) {
        let host = targetHost ?? hostSession
        guard mode == .host, host === hostSession else { return }
        host.syncInput(ready: connected && active, approvalBlocksInput: hostApprovalSuspendsInput)
    }

    private func hostVideoBudget(_ settings: StreamSettings, keepingDisplay: Bool = false) -> StreamSettings {
        guard hostParent != nil || hostSession.presentationID != nil || hostSession.keepsDisplay || keepingDisplay else { return settings }
        var limited = settings
        limited.longestEdge = min(settings.longestEdge, 1920)
        limited.framesPerSecond = min(settings.framesPerSecond, 30)
        limited.megabits = min(settings.megabits, 6)
        return limited
    }

    private func applyHostVideoSettings(_ incoming: StreamSettingsRequest, peer: Peer) {
        let host = hostSession
        guard let state = activeVideoState, let streamer = host.streamer else { return }
        do { try incoming.validate() }
        catch {
            let result = StreamSettingsResult(id: incoming.id, state: state, error: error.localizedDescription)
            if let message = try? Wire.json(.streamSettingsResult, result) { peer.send(message) }
            return
        }
        let request: StreamSettingsRequest
        let bounded = hostVideoBudget(incoming.settings)
        if bounded == incoming.settings {
            request = incoming
        } else {
            var limited = StreamSettingsRequest(id: incoming.id, settings: bounded, codec: incoming.codec,
                chromaSubsampling: incoming.chromaSubsampling, cursorRequestID: incoming.cursorRequestID,
                independentCursor: incoming.independentCursor, inPlaceBitrateV1: incoming.inPlaceBitrateV1,
                viewport: incoming.viewport, main10DecodeColorV1: incoming.main10DecodeColorV1)
            if let capabilities = hostSession.extensions.capabilities {
                limited.setPresetID(incoming.negotiatedPresetID(using: capabilities), using: capabilities)
            }
            request = limited
        }
        if host.settingsRequestID == request.id { return }
        // Only a viewer that named a codec can decode HEVC, and only it hears which codec is running.
        let codec: VideoCodec = request.codec == .hevc && VideoEncoder.hardwareHEVCAvailable ? .hevc : .h264
        let chroma: VideoChromaSubsampling = codec == .hevc
            && request.chromaSubsampling == .yuv444
            && VideoEncoder.hardwareHEVC444Available ? .yuv444 : .yuv420
        let requestedMain10PQ = codec == .hevc && chroma == .yuv420 && streamer.allowsMain10PQ
            && request.main10DecodeColorV1 == .main10PQ
        let reply = { [weak self] (state: VideoStreamState, error: String?, restartsStream: Bool?) -> StreamSettingsResult in
            StreamSettingsResult(id: request.id, state: state, error: error,
                                 codec: request.codec == nil ? nil : self?.activeVideoCodec ?? .h264,
                                 chromaSubsampling: request.chromaSubsampling == nil ? nil : self?.activeVideoChroma ?? .yuv420,
                                 restartsStream: restartsStream)
        }
        if host.applications.applicationOnly, request.cursorRequestID != nil || request.independentCursor != nil {
            if let result = try? Wire.json(.streamSettingsResult, reply(state, "仅应用模式不支持独立光标", false)) { peer.send(result) }
            return
        }
        if host.applications.needsSelection, !host.applications.switching {
            // Apply preferences to the first app plan. There is no running desktop encoder to reconfigure.
            let staged = VideoStreamState(settings: bounded, width: state.width, height: state.height)
            activeVideoState = staged
            activeVideoCodec = codec
            activeVideoChroma = chroma
            host.videoViewport = request.viewport
            if let result = try? Wire.json(.streamSettingsResult, reply(staged, nil, false)) { peer.send(result) }
            return
        }
        if host.settingsRequestID != nil {
            if let result = try? Wire.json(.streamSettingsResult, reply(state, "正在处理上一项画质调整", false)) { peer.send(result) }
            return
        }
        let preset = host.extensions.capabilities.flatMap { request.negotiatedPresetID(using: $0) }
            .flatMap(SessionQualityPreset.init(rawValue:))
        let changeLabel = preset.map { "控制端选择“\($0.title)”" } ?? "控制端已调整"
        if host.isAwaitingInitialSettings {
            host.settingsRequestID = request.id
            host.resolveInitialSettings(request)
            return
        }
        if let cursorReqID = request.cursorRequestID, let wantIndependent = request.independentCursor, !host.cursorSubscribed {
            applyHostCursorRequest(CursorControl(.request, requestID: cursorReqID, enabled: wantIndependent), peer: peer)
        }
        let viewportMatchesRunningOutput = request.viewport == host.videoViewport
            || (host.captureTask == nil && host.pauseTask == nil && host.displayTask == nil
                && streamer.matchesOutputDimensions(request.settings, viewport: request.viewport))
        if !host.applications.switching, request.settings == state.settings, codec == activeVideoCodec, chroma == activeVideoChroma,
           viewportMatchesRunningOutput, host.applications.effectiveMain10PQ(requested: requestedMain10PQ) == streamer.sendsMain10PQ {
            host.applications.appliedSettings(requestedMain10PQ: requestedMain10PQ)
            host.videoViewport = request.viewport
            if let preset {
                host.appliedPreset = preset
                objectWillChange.send()
            }
            if let result = try? Wire.json(.streamSettingsResult, reply(state, nil, false)) { peer.send(result) }
            return
        }
        host.settingsRequestID = request.id
        let token = generation
        let capture = host.captureTask
        let pause = host.pauseTask
        let cursor = host.cursorTask
        let effects = host.effectsTask
        let display = host.displayTask
        let audio = host.audioTask
        host.settingsTask = Task { [weak self, weak peer, weak host] in
            guard let self, let peer, let host, self.hostSession === host else { return }
            defer {
                if self.generation == token, self.peer === peer, self.hostSession === host, host.settingsRequestID == request.id {
                    host.settingsRequestID = nil; host.settingsTask = nil
                }
            }
            do {
                await capture?.value
                await pause?.value
                await cursor?.value
                await effects?.value
                await display?.value
                await audio?.value
                guard self.generation == token, self.peer === peer, self.hostSession === host, host.streamer === streamer,
                      host.settingsRequestID == request.id, !Task.isCancelled,
                      host.tools?.gate.snapshot.permissions.contains(.view) != false else { return }
                // Same-size, same-codec, same-chroma changes (bitrate and/or frame rate) update the running encoder in place.
                let main10PQ = host.applications.effectiveMain10PQ(requested: requestedMain10PQ)
                let inPlace: VideoStreamState?
                if self.activeVideoState != nil, codec == self.activeVideoCodec, chroma == self.activeVideoChroma, main10PQ == streamer.sendsMain10PQ {
                    inPlace = try? await streamer.updateEncodingParameters(request.settings, viewport: request.viewport,
                                                                          codec: codec, chromaSubsampling: chroma)
                    guard self.generation == token, self.peer === peer, self.hostSession === host, host.streamer === streamer,
                          host.settingsRequestID == request.id, !Task.isCancelled else { return }
                } else { inPlace = nil }
                if let updated = inPlace {
                    host.applications.appliedSettings(requestedMain10PQ: requestedMain10PQ)
                    host.videoViewport = request.viewport
                    if updated.settings != state.settings || preset != nil { host.appliedPreset = preset }
                    self.activeVideoState = updated
                    self.recordVideoConfiguration(updated)
                    self.videoSettingsStatus = "\(changeLabel)：\(updated.settings.summary)" + self.activeVideoFormatSuffix
                    peer.setVideoPacing(VideoSendPacing(settings: updated.settings))
                    host.media?.updateSettings(updated.settings, restartsStream: false)
                    peer.send(try Wire.json(.streamSettingsResult, reply(updated, nil, false)))
                    return
                }
                await self.suspendMediaForConfiguration(host.media)
                guard self.generation == token, self.peer === peer, self.hostSession === host, !Task.isCancelled else { return }
                let updated = try await streamer.reconfigure(request.settings, viewport: request.viewport,
                                                             codec: codec, chromaSubsampling: chroma, main10PQ: main10PQ)
                guard self.generation == token, self.peer === peer, self.hostSession === host, host.streamer === streamer,
                      host.settingsRequestID == request.id, !Task.isCancelled else { return }
                host.applications.appliedSettings(requestedMain10PQ: requestedMain10PQ)
                host.videoViewport = request.viewport
                if updated.settings != state.settings || preset != nil { host.appliedPreset = preset }
                self.activeVideoState = updated
                self.activeVideoCodec = streamer.videoCodec
                self.activeVideoChroma = streamer.videoChromaSubsampling
                self.recordVideoConfiguration(updated)
                self.resolution = "\(updated.width) × \(updated.height)"
                self.videoSettingsStatus = "\(changeLabel)：\(updated.settings.summary)" + self.activeVideoFormatSuffix
                peer.setVideoPacing(VideoSendPacing(settings: updated.settings))
                host.media?.updateSettings(updated.settings)
                peer.send(try Wire.json(.streamSettingsResult, reply(updated, nil, true)))
                streamer.resumeAfterReconfiguration()
                if !host.paused { host.media?.resumeAfterConfiguration() }
            } catch {
                guard self.generation == token, self.peer === peer, self.hostSession === host, host.settingsRequestID == request.id,
                      !Task.isCancelled, let actual = self.activeVideoState else { return }
                self.recordDiagnosticFailure(.streamConfigured, error: error)
                if !host.paused { host.media?.resumeAfterConfiguration() }
                if let result = try? Wire.json(.streamSettingsResult, reply(actual, error.localizedDescription, nil)) { peer.send(result) }
            }
        }
    }

    private func unattendedWindowAccess(_ host: HostSession) -> Bool {
        guard host.unattendedOperator, !hostRoot.managedMac.recoveryEnabled,
              let id = host.authenticatedCredentialID, host.accountConnection?.credentialID == id else { return false }
        return hostRoot.accountHost.credentials.permitsUnattendedWindows(id)
    }

    private func applicationCatalogAllowed(_ host: HostSession) -> Bool {
        if host.unattendedOperator { return unattendedWindowAccess(host) }
        return hostRoot.applicationSharing.scope(unattended: false).available
    }

    // A source selection never elevates a viewer's existing session permissions.
    private func applicationAccess(_ host: HostSession, control: Bool = false) -> Bool {
        guard connected, host === hostSession, host.peer != nil, host.presentationID == nil,
              !host.screenWall, !host.keepsDisplay, !host.qualityProbeRequested,
              host.extensions.capabilities?.negotiated.contains(.sessionPermissions) == true,
              !host.applications.applicationOnly || host.extensions.capabilities?.supportsApplicationOnly == true,
              applicationCatalogAllowed(host), hostRoot.reversePlaybackOwner == nil,
              host.inputGate.allowsManagedTraffic(), ScreenLockState.isUnlockedOnConsole,
              host.tools?.gate.snapshot.permissions.contains(control ? [.view, .input] : .view) == true
        else { return false }
        return !control || (host.canControl && !hostApprovalSuspendsInput && !host.paused && AXIsProcessTrusted())
    }

    private func handleApplicationRequest(_ request: RemoteApplicationRequest, peer: Peer) {
        let host = hostSession
        let sources = host.applications
        let send: (RemoteApplicationResponse) -> Void = { [weak self, weak host, weak peer] reply in
            guard let self, let peer, let host, self.hostSession === host, host.peer === peer else { return }
            do { peer.send(try reply.message()) }
            catch { peer.close("无法发送应用信息", retryable: false) }
        }
        if request.operation == .dismiss { sources.clearCatalog(id: request.id); return }
        guard sources.accepts(request.operation) else {
            send(.failure("仅应用模式不能切换到桌面", id: request.id))
            return
        }
        guard applicationCatalogAllowed(host) else {
            send(.failure("请先在远端 Mac 的「本机共享」中开启远程应用", id: request.id))
            return
        }
        guard applicationAccess(host), host.displayUpdatesSubscribed, host.mediaPrepared || sources.needsSelection else {
            send(.failure("当前会话无法使用远程应用，请确认 Mac 已解锁并等候画面就绪", id: request.id))
            return
        }
        guard !sources.switching else { send(.failure("正在切换画面，请稍后重试", id: request.id)); return }
        switch request.operation {
        case .list:
            sources.list(id: request.id, policy: hostRoot.applicationSharing, unattended: unattendedWindowAccess(host), allowed: { [weak self, weak host] in
                guard let self, let host else { return false }
                return self.applicationAccess(host)
            }, mayLaunch: { [weak self, weak host] in
                guard let self, let host else { return false }
                return self.applicationAccess(host, control: true)
            }, send: send)
        case .dismiss: break
        case .select, .desktop:
            guard host.displayTask == nil, !sources.awaitingBinding, !host.paused, host.unlockTask == nil, host.desktopActionTask == nil else {
                send(.failure("请等画面恢复或桌面操作完成后再试", id: request.id))
                return
            }
            if request.operation == .desktop, sources.active == nil {
                send(.state(nil, id: request.id))
                return
            }
            switchHostApplication(request, peer: peer)
        }
    }

    /// Serialize against display, quality, cursor, curtain and pause changes. A new SCStream prevents
    /// retained desktop samples or a shared capture pool from crossing the source boundary.
    private func switchHostApplication(_ request: RemoteApplicationRequest?, peer: Peer) {
        let host = hostSession
        let sources = host.applications
        guard #available(macOS 14.2, *), host.displayTask == nil,
              let streamer = host.streamer, let desktop = host.capturedDisplay else { return }
        let waiting = [host.captureTask, host.settingsTask, host.pauseTask, host.cursorTask, host.effectsTask, host.audioTask]
        let policy = hostRoot.applicationSharing
        let revision = policy.revision
        let before = sources.active
        // An automatic geometry change does not invalidate the open picker on the viewer.
        if request != nil { sources.stopPreviews() }
        sources.switching = true
        host.displayTask = Task { [weak self, weak host, weak peer] in
            guard let self, let host, let peer else { return }
            @MainActor func current() -> Bool {
                !Task.isCancelled && self.hostSession === host && host.peer === peer && host.streamer === streamer
            }
            defer {
                if current() {
                    sources.switching = false
                    host.displayTask = nil
                    self.syncHostInputGate(host)
                    if host.pendingAutomaticDisplayRefresh {
                        host.pendingAutomaticDisplayRefresh = false
                        self.refreshDisplays()
                    }
                }
            }
            var replaced = false
            do {
                for task in waiting { await task?.value }
                guard current() else { return }
                guard self.applicationAccess(host), revision == policy.revision, !host.paused,
                      let settings = self.activeVideoState?.settings else { throw DeskError.invalid("请等候画面恢复后再试") }
                let exclusions = streamer.currentExcludedWindowIDs
                let plan: ScreenStreamer.CapturePlan
                var next: MacApplicationSources.Active?
                if request?.operation == .desktop {
                    guard !sources.applicationOnly else { throw DeskError.invalid("仅应用模式不能切换到桌面") }
                    let content = try await Self.loadShareableContent(onScreenWindowsOnly: false)
                    let excluded = content.windows.filter { exclusions.contains($0.windowID) }
                    guard excluded.count == exclusions.count,
                          let display = content.displays.first(where: { $0.displayID == desktop.id }) else {
                        throw DeskError.invalid("原显示器或防窥遮罩不可用")
                    }
                    plan = ScreenStreamer.prepareCapture(display: display, settings: settings, viewport: host.videoViewport,
                                                         excludingWindows: excluded)
                } else {
                    let target: MacApplicationSources.Target
                    let launch = request.map { sources.requiresLaunch($0) } ?? false
                    if let request {
                        target = try await sources.resolve(request, policy: policy, unattended: self.unattendedWindowAccess(host)) {
                            current() && self.applicationAccess(host, control: true)
                        }
                    } else if let before {
                        target = before.target
                    } else { return }
                    let prepared = try await MacApplicationSources.prepare(target,
                        preferredDisplay: before?.displayID ?? desktop.id, settings: settings,
                        viewport: host.videoViewport, waitForLaunch: launch) {
                            request?.activate == true && current() && policy.revision == revision
                                && self.applicationAccess(host, control: true)
                        }
                    next = prepared.0
                    plan = prepared.1
                }
                guard current() else { return }
                guard self.applicationAccess(host), revision == policy.revision else { throw DeskError.invalid("应用授权已变化") }
                let firstSelection = sources.needsSelection
                let codec = firstSelection ? self.activeVideoCodec : streamer.videoCodec
                let chroma = firstSelection ? self.activeVideoChroma : streamer.videoChromaSubsampling
                let cursor = !sources.applicationOnly && (streamer.currentCursorIncluded ?? !host.cursorEnabled)
                let desktopHDR = streamer.sendsMain10PQ
                await self.suspendMediaForConfiguration(host.media)
                guard current() else { return }
                replaced = true
                guard !sources.applicationOnly || next != nil else { throw DeskError.invalid("请先选择远程应用") }
                let hdr = sources.beginCapture(desktop: next == nil, currentMain10PQ: desktopHDR)
                host.cursorSampler?.stop()
                host.audioSender?.setPaused(true)
                await streamer.stop()
                guard current() else { return }
                guard self.applicationAccess(host), revision == policy.revision else { throw DeskError.invalid("应用授权已变化") }
                try await streamer.start(plan, codec: codec, chromaSubsampling: chroma, capturesAudio: host.audioEnabled,
                                         includesCursor: cursor, main10PQ: hdr)
                guard current() else { return }
                if next != nil { try await streamer.setExcludedWindows(Array(exclusions)) }
                guard current(), self.applicationAccess(host), next?.target.owner.isTerminated != true else {
                    throw DeskError.invalid("应用或授权已失效")
                }
                let state = VideoStreamState(settings: settings, width: plan.width, height: plan.height)
                if let input = next?.input { next?.focused = input.acceptsKeyboard() }
                sources.active = next
                sources.awaitingBinding = true
                self.refreshHostToolPermissions()
                if request != nil { sources.clearCatalog() }
                if let next { host.injector = next.input.injector() }
                else if !sources.applicationOnly { host.injector = InputInjector(displayID: desktop.id) }
                if sources.applicationOnly {
                    self.status = self.hostControlSharingStatus(effectiveControl: host.canControl,
                                                               accessibilityGranted: self.localAccessibility)
                    peer.setVideoPacing(VideoSendPacing(settings: settings))
                }
                host.publishesDisplayBinding = true
                self.activeVideoState = state
                self.activeVideoCodec = streamer.videoCodec
                self.activeVideoChroma = streamer.videoChromaSubsampling
                self.resolution = "\(state.width) × \(state.height)"
                self.recordVideoConfiguration(state)
                host.media?.updateSettings(settings)
                let displays = self.hostRemoteDisplays(selectedID: desktop.id, fallbackSnapshot: desktop)
                peer.send(try RemoteApplicationResponse.state(next?.selection, id: request?.id).message())
                peer.send(try DisplayControl.state(displays: displays, selectedDisplayID: desktop.id, videoState: state).message())
                self.startHostCursorSampler(host, peer: peer)
                host.audioSender?.setPaused(false)
                if firstSelection { host.media?.applicationSelected() }
                else { host.media?.resumeAfterConfiguration() }
                self.monitorApplication(host, peer: peer)
            } catch {
                guard current() else { return }
                if !replaced, let request {
                    let reason = MacApplicationSources.label(error.localizedDescription, fallback: "无法切换应用，请刷新")
                    if let message = try? RemoteApplicationResponse.failure(reason, id: request.id).message() { peer.send(message) }
                } else {
                    self.closeHostSession(host, reason: "应用窗口不可用，已结束远程应用", notify: true)
                }
            }
        }
        syncHostInputGate(host)
        host.suspendInput()
    }

    private func monitorApplication(_ host: HostSession, peer: Peer) {
        host.applications.monitor?.cancel()
        guard let active = host.applications.active else { return }
        host.applications.monitor = Task { [weak self, weak host, weak peer] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
                let windows = await Task.detached(priority: .utility) { MacApplicationWindow.visible() }.value
                guard let self, let host, let peer, !Task.isCancelled, self.hostSession === host, host.peer === peer,
                      host.applications.active?.input === active.input else { return }
                let layout = active.input.layout
                guard self.applicationAccess(host), !active.target.owner.isTerminated else {
                    self.closeHostSession(host, reason: "应用已退出或远程应用授权已结束", notify: true)
                    return
                }
                guard !host.applications.switching else { continue }
                let updated = MacApplicationLayout.resolve(pid: layout.pid, windowID: layout.windowID,
                                                            display: layout.display, windows: windows)
                // A new capture binding suspends input itself. A move or resize is not evidence
                // of a focus change, and the new binding will report its own verified focus.
                if updated != layout, !host.applications.awaitingBinding, host.displayTask == nil, host.pauseTask == nil, !host.paused {
                    self.switchHostApplication(nil, peer: peer)
                    continue
                }
                let focused = active.target.owner.isActive && updated == layout && active.input.isFocused(in: windows)
                // A Chinese input source can need a brief trip through our focus panel.
                // Window replacement and access revocation must still take effect immediately.
                if updated == layout && host.inputGate.snapshot().switchingApplicationInputSource { continue }
                if focused != host.applications.active?.focused {
                    host.applications.active?.focused = focused
                    self.syncHostInputGate(host)
                    if !focused { host.suspendInput() }
                    if let selection = host.applications.active?.selection,
                       let message = try? RemoteApplicationResponse.state(selection, id: nil).message() {
                        peer.send(message)
                    }
                }
            }
        }
    }

    private func scheduleHostDisplayHotUpdate(targetDisplayID: UInt32?, requestID: UUID?, peer: Peer, keepDisplay: Bool = false) {
        let host = hostSession
        guard host.presentationID == nil || targetDisplayID == nil || targetDisplayID == hostRoot.presentationRoom?.displayID,
              let streamer = host.streamer, let currentState = activeVideoState else { return }
        if let requestID, host.displaySwitchRequestID == requestID { return }
        if host.applications.scoped {
            if let requestID, let current = host.capturedDisplay {
                let displays = hostRemoteDisplays(selectedID: current.id, fallbackSnapshot: current)
                if let message = try? DisplayControl.result(id: requestID, selectedDisplayID: current.id, displays: displays,
                        videoState: currentState, error: "请先返回完整桌面再切换显示器").message() { peer.send(message) }
            }
            return
        }
        if host.displayTask != nil {
            if let requestID {
                let currentID = host.capturedDisplay?.id ?? displayID
                let displays = hostRemoteDisplays(selectedID: currentID, fallbackSnapshot: host.capturedDisplay)
                if !displays.isEmpty,
                   let message = try? DisplayControl.result(id: requestID, selectedDisplayID: currentID,
                                                            displays: displays, videoState: host.collaboration.declaration ?? currentState,
                                                            error: "正在切换显示器，请稍后重试").message() {
                    peer.send(message)
                    sendHostCollaborationCanvas(host, to: peer)
                }
            } else {
                host.pendingAutomaticDisplayRefresh = true
            }
            return
        }
        if let requestID, let targetDisplayID,
           hostVideoBudget(currentState.settings, keepingDisplay: keepDisplay) == currentState.settings,
           let captured = host.capturedDisplay, captured.id == targetDisplayID,
           !DisplaySelection.requiresRestart(captured: captured, available: screens.map { displaySnapshot($0.id) }) {
            host.preferredDisplayIDOverride = targetDisplayID
            host.keepsDisplay = keepDisplay
            updateDisplayFallbackNotice()
            let displays = hostRemoteDisplays(selectedID: targetDisplayID, fallbackSnapshot: captured)
            if !displays.isEmpty {
                host.lastSentDisplays = displays
                if let message = try? DisplayControl.result(id: requestID, selectedDisplayID: targetDisplayID,
                                                            displays: displays, videoState: host.collaboration.declaration ?? currentState, error: nil).message() {
                    peer.send(message)
                }
            }
            return
        }
        host.displaySwitchRequestID = requestID
        displaySwitchWorking = true
        let token = generation
        let capture = host.captureTask
        let settings = host.settingsTask
        let pause = host.pauseTask
        let cursor = host.cursorTask
        let effects = host.effectsTask
        let audio = host.audioTask
        host.displayTask = Task { [weak self, weak peer, weak host] in
            guard let self, let peer, let host, self.hostSession === host else { return }
            defer {
                if self.generation == token, self.peer === peer, self.hostSession === host {
                    host.displaySwitchRequestID = nil
                    host.displayTask = nil
                    self.syncHostInputGate(host)
                    self.displaySwitchWorking = false
                    if host.pendingAutomaticDisplayRefresh {
                        host.pendingAutomaticDisplayRefresh = false
                        self.refreshDisplays()
                    }
                }
            }
            await capture?.value
            await settings?.value
            await pause?.value
            await cursor?.value
            await effects?.value
            await audio?.value
            guard self.generation == token, self.peer === peer, self.hostSession === host,
                  host.streamer === streamer, !Task.isCancelled else { return }
            var mediaSuspended = false
            do {
                let excludedIDs = streamer.currentExcludedWindowIDs
                var content: SCShareableContent?
                var excludedWindows: [SCWindow] = []
                if excludedIDs.isEmpty {
                    content = try await Self.loadShareableContent()
                } else {
                    for attempt in 0..<20 {
                        let loaded = try await Self.loadShareableContent(onScreenWindowsOnly: false)
                        let matched = loaded.windows.filter { excludedIDs.contains($0.windowID) }
                        if matched.count == excludedIDs.count {
                            content = loaded
                            excludedWindows = matched
                            break
                        }
                        guard attempt < 19 else {
                            throw DeskError.invalid("无法在新显示器上保持防窥遮罩排除")
                        }
                        try await Task.sleep(for: .milliseconds(50))
                    }
                }
                guard self.generation == token, self.peer === peer, self.hostSession === host,
                      host.streamer === streamer, !Task.isCancelled else { return }
                guard let content else { throw DeskError.invalid("系统未返回可共享的屏幕信息") }
                let resolved: (display: SCDisplay, snapshot: DisplaySnapshot)
                if requestID != nil || host.keepsDisplay, let targetDisplayID {
                    guard CGDisplayIsActive(targetDisplayID) != 0,
                          let targetDisplay = content.displays.first(where: { $0.displayID == targetDisplayID }) else {
                        throw DeskError.invalid("所选显示器当前不可用")
                    }
                    let snapshot = self.displaySnapshot(targetDisplayID)
                    guard DisplaySelection.select(preferred: targetDisplayID, main: targetDisplayID, available: [snapshot]) != nil else {
                        throw DeskError.invalid("所选显示器分辨率无效")
                    }
                    resolved = (targetDisplay, snapshot)
                } else {
                    resolved = try self.selectShareableDisplay(content.displays, preferredOverride: targetDisplayID)
                }
                let streamSettings = self.hostVideoBudget(self.activeVideoState?.settings ?? self.settings.legacyCompatible,
                                                          keepingDisplay: keepDisplay)
                let plan = ScreenStreamer.prepareCapture(display: resolved.display, settings: streamSettings,
                                                         viewport: host.videoViewport,
                                                         excludingWindows: excludedWindows)
                await self.suspendMediaForConfiguration(host.media)
                mediaSuspended = true
                guard self.generation == token, self.peer === peer, self.hostSession === host, !Task.isCancelled else { return }
                let updated = try await streamer.switchCapture(plan, excludedWindows: excludedIDs)
                guard self.generation == token, self.peer === peer, self.hostSession === host,
                      host.streamer === streamer, !Task.isCancelled else { return }
                if requestID != nil {
                    host.preferredDisplayIDOverride = resolved.snapshot.id
                    host.keepsDisplay = keepDisplay
                }
                if let owner = host.connectionID, host.capturedDisplay?.id != resolved.snapshot.id {
                    self.hostRoot.restoreSessionDisplay(owner)
                }
                host.capturedDisplay = resolved.snapshot
                self.displayID = resolved.snapshot.id
                self.updateDisplayFallbackNotice()
                host.injector?.updateBounds(resolved.snapshot.bounds)
                host.cursorSampler?.updateDisplay(resolved.snapshot)
                self.activeVideoState = updated
                self.activeVideoCodec = streamer.videoCodec
                self.activeVideoChroma = streamer.videoChromaSubsampling
                self.resolution = "\(updated.width) × \(updated.height)"
                self.recordVideoConfiguration(updated)
                DiagnosticLog.shared.record(.displayChanged, role: .host, state: .succeeded)
                peer.setVideoPacing(VideoSendPacing(settings: updated.settings))
                host.media?.updateSettings(updated.settings)
                let currentScreens = NSScreen.screens.compactMap { screen -> (id: CGDirectDisplayID, name: String)? in
                    guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
                    return (number.uint32Value, screen.localizedName)
                }
                if !currentScreens.isEmpty { self.screens = currentScreens }
                let displays = self.hostRemoteDisplays(selectedID: resolved.snapshot.id, fallbackSnapshot: resolved.snapshot)
                if !displays.isEmpty { host.lastSentDisplays = displays }
                if let requestID, !displays.isEmpty {
                    peer.send(try DisplayControl.result(id: requestID, selectedDisplayID: resolved.snapshot.id,
                                                        displays: displays, videoState: updated, error: nil).message())
                } else if host.displayUpdatesSubscribed, !displays.isEmpty {
                    peer.send(try DisplayControl.state(displays: displays, selectedDisplayID: resolved.snapshot.id,
                                                       videoState: updated).message())
                }
                streamer.resumeAfterReconfiguration()
                if !host.paused { host.media?.resumeAfterConfiguration() }
            } catch {
                guard self.generation == token, self.peer === peer, self.hostSession === host, !Task.isCancelled else { return }
                if let owner = host.connectionID { self.hostRoot.restoreSessionDisplay(owner) }
                self.recordDiagnosticFailure(.streamConfigured, error: error)
                if mediaSuspended, !host.paused { host.media?.resumeAfterConfiguration() }
                if let requestID, let actual = self.activeVideoState {
                    let currentID = host.capturedDisplay?.id ?? self.displayID
                    let displays = self.hostRemoteDisplays(selectedID: currentID, fallbackSnapshot: host.capturedDisplay)
                    if !displays.isEmpty,
                       let message = try? DisplayControl.result(id: requestID, selectedDisplayID: currentID,
                                                                displays: displays, videoState: actual,
                                                                error: error.localizedDescription).message() {
                        peer.send(message)
                        self.sendHostCollaborationCanvas(host, to: peer)
                    }
                } else if requestID == nil {
                    DiagnosticLog.shared.record(.displayChanged, role: .host, state: .failed)
                    if host.keepsDisplay { peer.close("分窗显示器已断开或无法继续共享", retryable: false) }
                    else { self.recoverHostDisplayFailure("共享显示器已变化，正在重新准备共享") }
                }
            }
        }
        syncHostInputGate(host)
        host.suspendInput()
    }

    private func suspendMediaForConfiguration(_ media: MediaSession?) async {
        guard let media else { return }
        if hostSession.media === media { hostSession.collaboration.invalidateHostBinding() }
        await withCheckedContinuation { continuation in
            media.suspendForConfiguration { continuation.resume() }
        }
    }

    private func receiveClipboard(_ data: Data) throws {
        guard data.count <= Wire.maximumClipboardBytes, let text = String(data: data, encoding: .utf8) else {
            throw DeskError.invalid("剪贴板文字过大或编码无效")
        }
        _ = NSPasteboard.general.prepareForNewContents(with: .currentHostOnly)
        NSPasteboard.general.setString(text, forType: .string)
        clipboardStatus = "已接收远端剪贴板文字"
    }

    private func sendClipboard(to peer: Peer) {
        guard !ClipboardPrivacy.isSensitive() else {
            clipboardStatus = "剪贴板内容已标记为敏感，未同步到对端"
            return
        }
        guard let text = NSPasteboard.general.string(forType: .string) else {
            clipboardStatus = "剪贴板中没有文字"
            return
        }
        let data = Data(text.utf8)
        guard data.count <= Wire.maximumClipboardBytes else {
            error = "文字剪贴板最大支持 1 MB"
            return
        }
        peer.send(Message(.clipboard, data))
        clipboardStatus = "剪贴板文字已发送"
    }

    func pushClipboard() {
        if let peer, connected, !viewerApplications.applicationOnly, viewerPermits(.clipboardToHost) { sendClipboard(to: peer) }
    }
    func pullClipboard() {
        guard connected, !viewerApplications.applicationOnly, viewerPermits(.clipboardToViewer), let peer else { return }
        let viewer = viewerSession
        viewer.clipboardPullTimeout?.cancel()
        viewer.clipboardPullPending = true
        peer.send(Message(.requestClipboard))
        clipboardStatus = "正在获取远端剪贴板…"
        viewer.clipboardPullTimeout = Task { [weak self, weak viewer] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            guard let self, let viewer, self.viewerSession === viewer, viewer.clipboardPullPending, !Task.isCancelled else { return }
            viewer.clipboardPullPending = false
            viewer.clipboardPullTimeout = nil
            self.clipboardStatus = "未收到远端剪贴板文字（对方可能没有文字或已关闭剪贴板同步）"
        }
    }

    func saveRemoteScreenshot() {
        guard !screenshotSavePending, let window = mainWindow, window.attachedSheet == nil else { return }
        guard #available(macOS 14.4, *) else {
            reportScreenshotFailure("需要 macOS 14.4 或更新版本来确认播放器实际显示的画面。", in: window)
            return
        }
        let session = viewerSession
        guard let permission = session.tools.snapshot, permission.permissions.contains([.view, .screenshot]) else {
            reportScreenshotFailure("请让对方允许本次会话保存截图。", in: window)
            return
        }
        guard screenshotSessionVisible, let frame = canvas.confirmedScreenshotFrame() else {
            reportScreenshotFailure("当前没有可确认的新鲜远端画面。请返回会话并等待画面更新。", in: window)
            return
        }
        let snapshot = RemoteFrameSnapshot(frame: frame)
        let connection = generation
        let display = remoteSelectedDisplayID
        releaseControlForLocalUI()
        let panel = NSSavePanel()
        panel.title = "保存远端截图"
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = "QuietDesk 截图.png"
        screenshotSavePending = true
        panel.beginSheetModal(for: window) { [weak self, weak session, weak window] result in
            guard let self else { return }
            if self.viewerSession === session, self.generation == connection { self.resumeControlAfterLocalUI() }
            guard result == .OK, let url = panel.url, let session, let window else {
                self.screenshotSavePending = false
                return
            }
            self.snapshotQueue.async {
                let failure: String?
                do {
                    if let png = snapshot.pngData() {
                        try RemoteFrameSnapshot.writePNG(png, to: url) {
                            self.mainWindow === window && self.screenshotSessionVisible && self.viewerSession === session
                                && self.generation == connection && self.remoteSelectedDisplayID == display
                                && session.tools.snapshot == permission
                        }
                        failure = nil
                    } else {
                        failure = "远端画面无法转换为 PNG。"
                    }
                } catch let error as CocoaError where error.code == .userCancelled {
                    failure = "会话或截图授权已变化，请重新截取。"
                } catch {
                    failure = error.localizedDescription
                }
                DispatchQueue.main.async {
                    self.screenshotSavePending = false
                    if self.mainWindow === window, let failure { self.reportScreenshotFailure(failure, in: window) }
                }
            }
        }
    }

    private var screenshotSessionVisible: Bool {
        mode == .viewer && connected && !sessionInputSuspended && !displaySwitchWorking
            && !displayOverviewActive && canvas.displayWindowReady
    }

    var devicePreviewAccountID: UUID? {
        guard connected, let attempt = accountAttempt, attempt.destination.matches(services.account.snapshot),
              let cache = attempt.cache, cache.credential.scope == .full else { return nil }
        return cache.host.uuid
    }

    func isDevicePreviewSession(for record: ConnectionRecord) -> Bool {
        guard connected, accountAttempt == nil, currentRecordID == record.id else { return false }
        return record.deviceID == nil || record.deviceID == viewerSession.mappingHostDeviceID
    }

    func deviceCardPreview(while isSelectedDevice: @escaping @MainActor () -> Bool,
                           fallback: (@MainActor () async -> CGImage?)? = nil) async -> DeviceCardPreview? {
        let session = viewerSession
        let permission = session.tools.snapshot
        let display = remoteSelectedDisplayID
        let application = session.applications.selection?.epoch
        let authorized = { @MainActor [weak self, weak session] in
            guard let self, let session, self.viewerSession === session, self.screenshotSessionVisible,
                  !session.applications.busy, !session.applications.needsSelection,
                  session.applications.selection?.epoch == application,
                  !self.viewerInPresentation, !self.screenWallViewer, self.activeRouteBenchmarkOverride == nil,
                  self.remoteSelectedDisplayID == display, self.viewerPermits(.view),
                  session.tools.snapshot == permission else { return false }
            return isSelectedDevice()
        }
        guard !Task.isCancelled, authorized() else { return nil }
        let image: CGImage?
        if let frame = canvas.confirmedPreviewFrame() {
            let snapshot = RemoteFrameSnapshot(frame: frame)
            image = await Task.detached(priority: .userInitiated) { snapshot.previewImage() }.value
        } else {
            // The account preview endpoint captures a display. Never substitute it for an app frame.
            guard !usesApplicationOnly, !session.applications.scoped else { return nil }
            image = await fallback?()
        }
        guard !Task.isCancelled, authorized(), let image else { return nil }
        return DeviceCardPreview(image: image, isAuthorized: authorized)
    }

    private func reportScreenshotFailure(_ message: String, in window: NSWindow) {
        releaseControlForLocalUI()
        let connection = generation
        let alert = NSAlert()
        alert.messageText = "无法保存远端截图"
        alert.informativeText = message
        alert.beginSheetModal(for: window) { [weak self] _ in
            guard let self, self.generation == connection else { return }
            self.resumeControlAfterLocalUI()
        }
    }

    func setClipboardEnabled(_ enabled: Bool) {
        guard clipboardEnabled != enabled else { return }
        clipboardEnabled = enabled
        if !enabled {
            hostSession.directPaste.cancel()
            viewerSession.directPaste.cancel()
        }
        viewerSession.pdfPrint.accessChanged()
        UserDefaults.standard.set(enabled, forKey: "clipboardEnabled")
        for other in services.otherModels(excluding: self) + Array(inboundModels.values) {
            other.setClipboardEnabled(enabled)
        }
        if supportsClipboard, let peer {
            do { try sendClipboardPreference(to: peer) }
            catch { clipboardStatus = error.localizedDescription }
        }
        updateClipboardSync()
    }

    private var automaticClipboardSendingAllowed: Bool {
        guard !sessionInputSuspended, !hostSession.pauseBlocksInput, hostSession.pauseTask == nil else { return false }
        return mode == .viewer ? NSApp.isActive : remoteReceivesAutomaticClipboard
    }

    /// 远程画面获得焦点时，控制端剪贴板的新变化不算在控制端复制。
    private var clipboardControlsRemote: Bool { mode == .viewer && controlling }

    /// 主控端只在 QuietDesk 位于前台且焦点不在远程画面时接收对端的自动更新；
    /// 刚离开远程画面时保留一小段交接时间，让远端最后一次复制仍能带回本机，之后后台不再被对端改写剪贴板。
    private var clipboardReceivesAutomaticUpdates: Bool {
        guard !sessionInputSuspended, !hostSession.pauseBlocksInput else { return false }
        return mode == .viewer ? !controlling && (NSApp.isActive || clipboardHandoffTask != nil) : true
    }

    private func beginClipboardHandoff() {
        clipboardHandoffTask?.cancel()
        clipboardHandoffTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1500))
            guard let self, !Task.isCancelled else { return }
            self.clipboardHandoffTask = nil
            self.refreshClipboardFocus()
        }
    }

    private func endClipboardHandoff() {
        clipboardHandoffTask?.cancel()
        clipboardHandoffTask = nil
    }

    private func sendClipboardPreference(to peer: Peer) throws {
        let enabled = activeRouteBenchmarkOverride == nil && clipboardEnabled && usesInboundClipboard && hostClipboardPolicy.hasAllowedContent
        let receives = enabled && clipboardReceivesAutomaticUpdates
        peer.send(try Wire.json(.clipboardSettings, ClipboardPreference(enabled: enabled,
            session: clipboardSession, receivesAutomaticUpdates: receives, physicalFilePasteV1: remotePhysicalFilePaste ? true : nil,
            fileRootNamesV1: remotePhysicalFilePaste ? true : nil,
            copyNoticeV1: mode == .viewer ? true : nil,
            localCopySerial: mode != .viewer && heldLocalCopySerial > 0 ? heldLocalCopySerial : nil)))
        lastClipboardReceivePreference = receives
    }

    func refreshClipboardFocus() {
        clipboardSync?.setAutomaticSendingAllowed(automaticClipboardSendingAllowed)
        clipboardSync?.setControllingRemote(clipboardControlsRemote)
        let receives = clipboardReceivesAutomaticUpdates
        clipboardSync?.setAutomaticReceivingAllowed(receives || mode != .viewer || controlling)
        guard mode == .viewer, connected, supportsClipboard, let peer,
              lastClipboardReceivePreference != receives else { return }
        do { try sendClipboardPreference(to: peer) }
        catch { clipboardStatus = error.localizedDescription }
    }

    private func applyRemoteClipboardPreference(_ preference: ClipboardPreference) {
        remoteClipboardEnabled = preference.enabled
        remoteFileApproval = preference.fileApproval == true
        remoteClipboardChunkWindow = preference.chunkWindow == true
        remoteDecoupledFileTransfer = preference.decoupledFileTransfer == true
        remoteOnDemandClipboard = preference.onDemandClipboard == true
        remotePhysicalFilePaste = remoteOnDemandClipboard && remoteFileApproval && preference.physicalFilePasteV1 == true
        // Once this connection has advertised named roots, a later focus/settings update
        // must not downgrade a pending Finder copy to an eager file URL provider.
        if remotePhysicalFilePaste && preference.providesFileRootNamesV1 == true {
            remoteProvidesFileRootNames = true
        }
        remoteReceivesAutomaticClipboard = preference.receivesAutomaticUpdates ?? true
        remoteClipboardFocusAware = preference.receivesAutomaticUpdates != nil
        remoteWantsCopyNotice = preference.copyNoticeV1 == true
        if mode == .viewer, let serial = preference.localCopySerial, serial != remoteLocalCopySerial {
            // 被控端在本机操作远端期间有了更新的复制，之前在本机复制的旧内容不再覆盖它。
            remoteLocalCopySerial = serial
            viewerSession.directPaste.copiedRemotely()
            clipboardSync?.discardLocalCopyOlderThanRemoteCopy()
        }
    }

    private func pasteIntoCurrentWindow() -> Bool {
        let viewer = viewerSession
        guard mode == .viewer, connected, effectiveViewerCanControl, clipboardEnabled,
              !viewerApplications.blocksInput, !sessionInputSuspended, !desktopActionWorking,
              viewer.directPaste.supported else { return false }
        let epoch = viewerApplications.selection?.epoch
        let interaction = canvas.interactionRevision
        let managed = viewer.managedInputEpoch
        return viewer.directPaste.paste(epoch: epoch) { [weak self, weak viewer] files in
            guard let self, let viewer, self.viewerSession === viewer else { return false }
            return self.connected && self.clipboardEnabled && self.effectiveViewerCanControl
                && !self.sessionInputSuspended && !self.desktopActionWorking && !self.remoteTypingWorking
                && self.viewerApplications.selection?.epoch == epoch && viewer.managedInputEpoch == managed
                && (self.viewerApplications.applicationOnly || self.remoteClipboardEnabled)
                && viewer.tools.allows(files ? .filesToHost : .clipboardToHost)
                && self.canvas.interactionRevision == interaction
                && self.canvas.window?.firstResponder === self.canvas && self.canvas.window?.isKeyWindow == true
        }
    }

    private func pasteDestination(_ host: HostSession, token: MacDirectPaste.Token) -> MacDirectPaste.Destination? {
        let application = host.applications.active?.input
        guard host === hostSession, application?.epoch == token.epoch, host.applications.scoped == (application != nil),
              let owner = NSWorkspace.shared.frontmostApplication, owner.processIdentifier != getpid(),
              let window = MacDirectPaste.focusedWindow(owner: owner, application: application),
              let gate = host.tools?.gate,
              let permission = gate.authorize(token.files ? [.view, .input, .filesToHost] : [.view, .input, .clipboardToHost],
                                              for: gate.binding) else { return nil }
        let current = { @MainActor [weak self, weak host] in
            guard let self, let host, self.connected, self.hostSession === host, host.peer != nil,
                  self.clipboardEnabled, host.directPaste.supported, host.canControl, !host.paused,
                  host.inputGate.snapshot().canInject, host.inputGate.allowsManagedTraffic(),
                  !self.hostApprovalSuspendsInput, host.desktopActionTask == nil, host.typeTextTask == nil,
                  host.displayTask == nil, !host.applications.awaitingBinding, !host.applications.switching,
                  host.applications.active?.input === application, host.tools?.gate === gate,
                  gate.perform(permission, requiring: token.files ? [.view, .input, .filesToHost] : [.view, .input, .clipboardToHost], {}),
                  ScreenLockState.isUnlockedOnConsole, AXIsProcessTrusted() else { return false }
            if application != nil && !self.applicationAccess(host, control: true) { return false }
            return MacDirectPaste.focusedWindow(owner: owner, application: application) == window
        }
        let write: (@MainActor (ClipboardPayload) -> Bool)? = clipboardSync.map { sync in
            { [weak sync] payload in sync?.applyDirectPaste(payload) == true }
        }
        return .init(isCurrent: current, write: write, paste: {
            guard current() else { return false }
            return MacDirectPaste.postPaste(to: owner.processIdentifier)
        })
    }

    func canSendDroppedFiles(_ urls: [URL]) -> Bool {
        guard mode == .viewer, connected, !sessionInputSuspended,
              supportsClipboard, clipboardEnabled, remoteClipboardEnabled, remoteFileApproval,
              clipboardSync != nil else { return false }
        return !ClipboardSync.normalizeDroppedFileURLs(urls).isEmpty
    }

    @discardableResult
    func sendDroppedFiles(_ urls: [URL]) -> Bool {
        guard canSendDroppedFiles(urls), let clipboardSync else {
            if connected, supportsClipboard {
                if !clipboardEnabled {
                    clipboardStatus = "请先开启双向剪贴板，再拖拽发送文件"
                } else if !remoteClipboardEnabled {
                    clipboardStatus = "对端已关闭双向剪贴板，无法拖拽发送文件"
                } else if !remoteFileApproval {
                    clipboardStatus = "对端需更新到 0.5.0 才能确认接收文件，未发送文件内容"
                }
            }
            return false
        }
        recordSessionActivity()
        return clipboardSync.sendDroppedFiles(urls)
    }

    private func updateClipboardSync() {
        refreshHostToolPermissions()
        let policy = hostClipboardPolicy
        let enabled = activeRouteBenchmarkOverride == nil && connected && supportsClipboard
            && !managedIdleLocked && !hostSession.managedIdleLocked
            && clipboardEnabled && remoteClipboardEnabled && usesInboundClipboard && policy.hasAllowedContent
        canvas.synchronizesClipboard = enabled
        if enabled, remotePhysicalFilePaste, remoteProvidesFileRootNames, let sync = clipboardSync, !sync.usesFinderFilePaste {
            clipboardHandledChange = sync.handledChange
            dataChannel?.configureClipboard(nil)
            sync.stop()
            clipboardSync = nil
            dismissClipboardPrompt()
            clipboardFilePrompt = nil
            pendingFileOffer = nil
            if inboundFileApproval {
                inboundFileApproval = false
                hostRoot.refreshHostApprovalInputGate()
            }
        }
        if enabled, clipboardSync == nil, let peer, let clipboardSession {
            let channel = dataChannel
            let sync = ClipboardSync(session: clipboardSession, allowsFileSending: remoteFileApproval,
                allowsAutomaticSending: automaticClipboardSendingAllowed, allowsChunkWindow: remoteClipboardChunkWindow,
                allowsDecoupledFileTransfer: remoteDecoupledFileTransfer,
                allowsOnDemandClipboard: remoteOnDemandClipboard,
                deferFileOfferUntilPaste: remoteOnDemandClipboard && mode == .viewer, allowsPhysicalFilePaste: remotePhysicalFilePaste,
                usesFinderFilePaste: remoteProvidesFileRootNames,
                controllingRemote: clipboardControlsRemote, handledChange: clipboardHandledChange,
                syncInitialLocalClipboard: mode == .viewer && clipboardHandledChange == nil,
                syncOnlyOnPaste: mode == .viewer,
                policy: policy, sessionAuthorized: clipboardSessionAuthorization) { [weak peer, weak channel] message in
                    if let channel { channel.sendReliableData(message) }
                    else { peer?.send(message) }
                }
            clipboardHandledChange = nil
            clipboardSync = sync
            sync.onFileTransferStarted = { [weak self, weak sync] in
                guard let self, let sync, self.clipboardSync === sync else { return }
                self.fileTransferNotice = nil
            }
            sync.onFileResult = { [weak self, weak sync] result, keptLocalCopy in
                guard let self, let sync, self.clipboardSync === sync else { return }
                self.fileTransferNotice = FileTransferNotice(result: result, keptLocalCopy: keptLocalCopy)
            }
            sync.onFileReceptionChanged = { [weak self, weak sync] id in
                guard let self, let sync, self.clipboardSync === sync else { return }
                self.receivingFileID = id
                if id != nil { self.receivedFilesKeptInFolder = false }
            }
            sync.onReceivedFilesKept = { [weak self, weak sync] in
                guard let self, let sync, self.clipboardSync === sync else { return }
                self.receivedFilesKeptInFolder = true
            }
            dataChannel?.configureClipboard(sync.receiveMessage)
            sync.onDiagnostic = { [weak self, weak sync] event in
                guard let self, let sync, self.clipboardSync === sync else { return }
                self.recordClipboardDiagnostic(event)
            }
            sync.onHeldLocalCopy = { [weak self, weak sync, weak peer] in
                guard let self, let sync, let peer, self.clipboardSync === sync, self.mode != .viewer,
                      self.remoteWantsCopyNotice, self.connected else { return }
                self.heldLocalCopySerial &+= 1
                try? self.sendClipboardPreference(to: peer)
            }
            sync.onStatus = { [weak self, weak sync] message in
                guard let self, let sync, self.clipboardSync === sync else { return }
                self.clipboardStatus = message
            }
            sync.onFileOffer = { [weak self, weak sync] offer in
                guard let self, let sync, self.clipboardSync === sync else { return }
                self.dismissClipboardPrompt()
                self.clipboardFilePrompt = nil
                self.pendingFileOffer = offer
                if self.mode == .host {
                    self.inboundFileApproval = offer != nil
                    self.hostRoot.refreshHostApprovalInputGate()
                }
                guard let offer else { return }
                self.receivedFilesKeptInFolder = false
                if self.mode == .viewer { self.canvas.releaseControl() }
                let prompt = ClipboardFilePrompt(offer: offer, peerName: self.mode == .viewer ? self.remoteName : self.hostSession.inboundLabel) { [weak self, weak sync] accepted in
                    self?.recordSessionActivity()
                    sync?.respondToFileOffer(id: offer.id, accept: accepted)
                }
                self.clipboardFilePrompt = prompt
                prompt.present()
            }
            if remoteOnDemandClipboard {
                clipboardStatus = mode == .viewer
                    ? "按需剪贴板已开启：连接与复制不自动写入远端，仅在粘贴时同步；文件确认后接收"
                    : "按需剪贴板已开启：文字和图片仅在粘贴时按需同步，复制不占流量；文件确认后接收"
            } else if mode == .viewer {
                clipboardStatus = "双向剪贴板已开启：连接与复制不自动写入远端，仅在粘贴时同步；文件确认后接收"
            } else {
                clipboardStatus = remoteClipboardFocusAware
                    ? "双向剪贴板已开启：控制端复制后切回 QuietDesk 时发送，操作远端期间的复制粘贴留在远端；远端在释放控制后发送；文件确认后接收"
                    : "双向剪贴板已开启：控制端复制后切回 QuietDesk 时发送，操作远端期间的复制粘贴留在远端；两端升级后可按控制焦点限制远端发送，文件确认后接收"
            }
        } else if enabled {
            clipboardSync?.allowsFileSending = remoteFileApproval
            clipboardSync?.setAutomaticSendingAllowed(automaticClipboardSendingAllowed)
            clipboardSync?.setControllingRemote(clipboardControlsRemote)
        } else {
            dataChannel?.configureClipboard(nil)
            clipboardSync?.stop(); clipboardSync = nil
            clipboardHandledChange = nil
            dismissClipboardPrompt(); clipboardFilePrompt = nil
            pendingFileOffer = nil
            if inboundFileApproval {
                inboundFileApproval = false
                hostRoot.refreshHostApprovalInputGate()
            }
            receivedFilesKeptInFolder = false
            fileTransferNotice = nil
            if connected { clipboardStatus = supportsClipboard ? "自动剪贴板已关闭" : "对端版本较旧，可使用手动文字同步" }
        }
    }

    func openReceivedFiles() {
        receivedFilesKeptInFolder = false
        let folder = ClipboardSync.storageURL.appendingPathComponent("received", isDirectory: true)
        do { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        catch { self.error = error.localizedDescription; return }
        NSWorkspace.shared.open(folder)
    }

    func dismissReceivedFilesNotice() { receivedFilesKeptInFolder = false; fileTransferNotice = nil }

    func cancelFileReception(id: UUID) {
        guard receivingFileID == id else { return }
        clipboardSync?.cancelFileReception(id: id)
    }

    func setAutoReconnect(_ enabled: Bool) {
        services.setAutoReconnect(enabled)
    }

    func setDisableIdleAutoPause(_ disabled: Bool) {
        guard disableIdleAutoPause != disabled else { return }
        disableIdleAutoPause = disabled
        UserDefaults.standard.set(disabled, forKey: "disableIdleAutoPause")
        for other in services.otherModels(excluding: self) {
            other.setDisableIdleAutoPause(disabled)
        }
        let resumed = idlePolicy.setEnabled(activeRouteBenchmarkOverride == nil && !disabled, now: SessionClock.now)
        if mode == .viewer, disabled,
           resumed || pauseTransmission.desiredPaused || reconnectDeferredForIdle {
            resumeIdleTransmission()
        }
    }

    func setLoginEnabled(_ enabled: Bool) {
        do { try LaunchSettings.setEnabled(enabled) }
        catch { self.error = error.localizedDescription }
        refreshLoginStatus()
    }

    func refreshLoginStatus() {
        let state = LaunchSettings.status
        if loginEnabled != state.enabled { loginEnabled = state.enabled }
        if loginNeedsApproval != state.needsApproval { loginNeedsApproval = state.needsApproval }
    }

    /// A window of this session alone takes the shape of its picture; the main window, which shows other
    /// pages as well, keeps its own.
    func fitSessionWindowToPicture(_ window: NSWindow) {
        sessionWindowFit.enabled = { [weak self] in
            guard let self else { return false }
            return self.windowFollowsPicture && self.connected && !self.isFullScreen
        }
        canvas.onRemoteSizeChange = { [weak self] in self?.sessionWindowFit.pictureChanged() }
        canvas.onLayout = { [weak self] in self?.sessionWindowFit.canvasLaidOut() }
        sessionWindowFit.attach(window: window, canvas: canvas, fitNow: connected)
    }

    func refitAfterWindowModeChange() {
        // Let the canvas take the space previously reserved for the bars before fitting its aspect.
        DispatchQueue.main.async { [weak self] in
            self?.canvas.window?.layoutIfNeeded()
            self?.sessionWindowFit.pictureChanged()
        }
    }

    func attachWindow(_ window: NSWindow) {
        if mainWindow !== window, mode == .viewer {
            for observer in sessionFocusObservers { NotificationCenter.default.removeObserver(observer) }
            for observer in sessionWorkspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
            for observer in sessionLockObservers { DistributedNotificationCenter.default().removeObserver(observer) }
            // Idle time counts only while the session window is unfocused or cannot be seen, so every change
            // to focus, visibility, screen lock or display sleep re-reads it.
            let changed: @Sendable (Notification) -> Void = { [weak self] _ in
                MainActor.assumeIsolated { self?.sessionAttentionChanged(); self?.refreshClipboardFocus() }
            }
            sessionFocusObservers = [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                                     NSApplication.didHideNotification, NSApplication.didUnhideNotification,
                                     NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification].map { name in
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main, using: changed)
            } + [NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification,
                 NSWindow.didDeminiaturizeNotification].map { name in
                NotificationCenter.default.addObserver(forName: name, object: window, queue: .main, using: changed)
            }
            sessionWorkspaceObservers = [NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification,
                                         NSWorkspace.sessionDidResignActiveNotification,
                                         NSWorkspace.sessionDidBecomeActiveNotification].map { name in
                NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        if name == NSWorkspace.screensDidSleepNotification { self?.localScreensAsleep = true }
                        if name == NSWorkspace.screensDidWakeNotification { self?.localScreensAsleep = false }
                        self?.sessionAttentionChanged()
                    }
                }
            }
            sessionLockObservers = ["com.apple.screenIsLocked", "com.apple.screenIsUnlocked"].map { name in
                DistributedNotificationCenter.default().addObserver(forName: Notification.Name(name), object: nil,
                                                                    queue: .main, using: changed)
            }
            if windowActivityMonitor == nil {
                windowActivityMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged,
                    .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp,
                    .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel,
                    .magnify, .rotate, .smartMagnify]) { [weak self] event in
                        var result: NSEvent? = event
                        MainActor.assumeIsolated {
                            if let self { result = self.observeSessionEvent(event) }
                        }
                        return result
                    }
            }
        }
        mainWindow = window
        if shouldMinimizeOnLaunch {
            shouldMinimizeOnLaunch = false
            DispatchQueue.main.async { [weak window] in window?.miniaturize(nil) }
        }
    }

    func initialLaunch(atLogin: Bool) {
        if atLogin && !loginWindowHandled {
            loginWindowHandled = true
            if minimizeAtLogin {
                if let mainWindow { mainWindow.miniaturize(nil) }
                else { shouldMinimizeOnLaunch = true }
            }
        }
        guard !initialLaunchHandled else { return }
        initialLaunchHandled = true
        guard mode == .host else { return }
        sessionDisplayModeNotice = sessionDisplayMode.recoverInterruptedChange()
        managedMac.observe { [weak self] in self?.managedMacDesktopChanged() }
        if autoStartSharing { restoreAutomaticSharing() }
    }

    private func managedMacDesktopChanged() {
        guard let desktop = managedMac.desktop else {
            managedMacRecovery.cancel()
            return
        }
        refreshPermissions(checkScreenCapture: true, managedDesktop: desktop)
        if !desktop.permitsSharing {
            let resume = hostingRequested || active || working || deferredAccountAutoStart
            if resume {
                stop(reason: "等待现场解锁或批准屏幕录制")
                managedMacRecovery.suspend(resume: true)
            }
        } else if managedMacRecovery.consume(ifReady: !systemSleeping) {
            restoreAutomaticSharing()
        }
    }

    func prepareShowWindow() {
        shouldMinimizeOnLaunch = false
        loginWindowHandled = true
    }

    func minimizeForBackgroundLaunch() {
        if let mainWindow { mainWindow.miniaturize(nil) }
        else { shouldMinimizeOnLaunch = true }
    }

    private func recoverHostDisplayFailure(_ reason: String) {
        if hostParent != nil || inboundControl.count > 1 {
            peer?.close(reason, retryable: true)
            return
        }
        restartHostAfterFailure(reason)
    }

    private func restartHostAfterFailure(_ reason: String) {
        if presentationRoom != nil {
            stop(reason: reason)
            status = reason
            return
        }
        let retry = hostingRequested
        recordDisconnect(reason)
        stop()
        hostingRequested = retry
        status = reason
        if retry { scheduleHostRetry() }
    }

    private func scheduleHostRetry() {
        guard hostingRequested, !systemSleeping else { return }
        hostRetryTask?.cancel()
        let delay = hostBackoff.next()
        let token = generation
        working = true
        status = "\(Int(delay)) 秒后重试开启共享 · \(status)"
        hostRetryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, self.generation == token, self.hostingRequested, self.mode == .host else { return }
            self.working = false
            self.startHosting(interactive: false)
        }
    }

    private func refreshHostActivity() {
        guard mode == .host else { return }
        hostActivity?.update(
            hostingActive: active,
            systemSleeping: systemSleeping,
            preventSleepEnabled: preventHostSleepOnExternalPower
        )
    }

    private func systemWillSleep() {
        systemSleeping = true
        refreshHostActivity()
        reconnectTask?.cancel()
        reconnectWait = nil
        hostRetryTask?.cancel()
        hostPreparationTask?.cancel()
        hostStartupDeadline.cancel()
        if mode == .viewer { portMappings.stopAllMappings() }
        if mode == .host {
            setMappingHosting(false)
            let resume = hostingRequested && presentationRoom == nil
            if active || working { stop() }
            hostingRequested = resume
            if resume { status = "系统即将睡眠，唤醒后恢复共享" }
        } else if viewerInPresentation {
            stop(reason: "本机进入睡眠，已退出演示", exitFullScreen: false)
        } else if target != nil, active || working || reconnecting {
            let candidate = peer
            clearSession()
            connectionDiagnostics?.waiting(.paused)
            candidate?.close("本机进入睡眠，等待唤醒后重新连接")
            active = true
            reconnecting = effectiveAutoReconnect || isAwaitingHostUpdateRestart
            freshFrameRequiredOnReconnect = true
            status = viewerSession.awaitingHostUpdate?.status ?? "系统即将睡眠，连接已暂停"
        }
    }

    private func systemDidWake() {
        systemSleeping = false
        if mode == .host, managedMac.recoveryEnabled {
            managedMac.refresh()
        }
        refreshPermissions(checkScreenCapture: mode == .host, retryCapsLock: true)
        // A host left idle across sleep keeps its listener. Rebuild it: ScreenCaptureKit and a socket
        // that slept for a long time do not reliably resume, which is what forces a manual relaunch.
        if mode == .host, hostingRequested {
            hostRetryTask?.cancel()
            hostBackoff.reset()
            if active || working {
                stop()
                hostingRequested = true
            }
            startHosting(interactive: false)
        } else if mode == .host, managedMac.recoveryEnabled,
                  managedMacRecovery.consume(ifReady: managedMac.desktop?.permitsSharing == true) {
            restoreAutomaticSharing()
        } else if let target, active || working || reconnecting {
            if expireHostUpdateWaitIfNeeded() { return }
            reconnectTask?.cancel()
            let candidate = peer
            clearSession()
            candidate?.close("系统唤醒，重新建立连接")
            guard effectiveAutoReconnect || isAwaitingHostUpdateRestart else {
                stop(reason: "系统已唤醒，自动重连已关闭")
                status = "系统已唤醒，请重新连接"
                return
            }
            retryBackoff.reset()
            freshFrameRequiredOnReconnect = true
            pauseTransmission.requireFreshFrame()
            active = true
            reconnecting = true
            if let update = viewerSession.awaitingHostUpdate { scheduleReconnect(update.status) }
            else { beginConnection(target) }
        }
    }

    private func beginMetrics() {
        lastMetrics = SessionClock.now
        metricsTimer?.invalidate()
        metricsTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.expireHostUpdateWaitIfNeeded() { return }
                if self.mode == .viewer, !self.isAwaitingHostUpdateRestart,
                   (self.connected && self.supportsSessionPause || self.reconnecting && self.target != nil),
                   self.idlePolicy.tick(now: SessionClock.now, attended: self.sessionWindowAttended) {
                    self.viewerSession.restoreCanvasFocusAfterIdle = self.controlling
                    self.pauseTransmission.choose(paused: true)
                    self.sessionPauseStatus = "离开窗口 10 分钟，正在暂停画面与自动剪贴板…"
                    if self.connected {
                        self.publishSessionPause()
                        self.sendNextSessionPause()
                    } else {
                        let candidate = self.peer
                        self.clearSession()
                        candidate?.close("空闲暂停，返回窗口后继续连接")
                        self.deferReconnectForIdle("离开窗口 10 分钟")
                    }
                }
                if self.mode == .host, self.hostSession.effects?.state.privacy != true { self.removeStrayPrivacyCovers() }
                let seconds = max(0.01, SessionClock.now - self.lastMetrics)
                self.connectionDiagnostics?.sample()
                let sample = self.dataChannel?.takeMetrics() ?? (bytes: 0, frames: 0)
                // A static picture can keep the same display values across samples.
                let traffic = String(format: "%.2f Mbps", Double(sample.bytes) * 8 / seconds / 1_000_000)
                let frameRate = String(format: "%.0f fps", Double(sample.frames) / seconds)
                if self.metrics.traffic != traffic { self.metrics.traffic = traffic }
                if self.metrics.frameRate != frameRate { self.metrics.frameRate = frameRate }
                if self.mode == .viewer, self.connected, let peer = self.peer {
                    let sessionTraffic = peer.trafficMeter.snapshot().totals.runningTotalLabel
                    if self.metrics.sessionTraffic != sessionTraffic { self.metrics.sessionTraffic = sessionTraffic }
                }
                if let measured = self.viewerSession.lastLatencyAt, SessionClock.now - measured > 15, self.metrics.latency != "— ms" {
                    self.metrics.latency = "— ms"
                }
                self.lastMetrics = SessionClock.now
            }
        }
        if let metricsTimer { RunLoop.main.add(metricsTimer, forMode: .common) }
    }

    private func clearSession() {
        relaySelectionTask?.cancel()
        relaySelectionTask = nil
        screenWallTile?.invalidateImage()
        let oldHost = hostSession
        let root = hostRoot
        let inboundID = oldHost.connectionID
        let oldEffectsState = oldHost.effects?.state
        var lockAfterID = false
        if let hosted = hostSession.accountConnection {
            hostSession.accountConnection = nil
            let traffic = hostSession.peer.map { SessionTrafficReport($0.trafficMeter.snapshot().totals) }
            hosted.report(using: services.account.bridge, success: connected, traffic: traffic)
            if let session = hosted.session {
                root.accountHost.credentials.removeSessions([session], reason: "账号会话已结束")
                lockAfterID = connected && hosted.lockAfterSession
            }
        }
        root.deferredInboundLock = root.deferredInboundLock || lockAfterID
        if holdsInboundControl { root.trackInboundInputCleanup(for: oldHost) }
        if let inboundID {
            if oldHost.presentationID != nil { root.presentationRoom?.remove(inboundID) }
            else { root.inboundControl.leave(inboundID) }
        }
        let lockNow = inboundID != nil && root.inboundControl.count == 0 && root.deferredInboundLock
        if lockNow { root.deferredInboundLock = false }
        oldHost.end(lockAfterSession: lockNow)
        if let inboundID { root.inboundModels.removeValue(forKey: inboundID) }
        inboundFileApproval = false
        if inboundID != nil {
            root.refreshHostApprovalInputGate()
            root.refreshInboundClipboard()
            root.publishInboundSessions()
        }
        let captureCleanup = oldHost.captureCleanup
        if captureCleanup != nil || inboundID.map(root.ownsSessionDisplayMode) == true {
            let previous = root.hostCaptureCleanup
            root.hostCaptureCleanup = Task { [weak root] in
                await previous?.value
                await captureCleanup?.value
                if let inboundID { root?.restoreSessionDisplay(inboundID) }
            }
        }
        if let attempt = accountAttempt {
            cancelRelaySwitch()
            attempt.work?.cancel()
            attempt.work = nil
            if let lease = attempt.lease, let started = attempt.startedAt {
                if let id = attempt.serviceSession {
                    attempt.serviceSession = nil
                    let bridge = services.account.bridge
                    let seconds = max(0, Int64(Date().timeIntervalSince(started)))
                    let result: AccountIDConnection.Result = connected ? .ok : .failed
                    Task.detached { try? await AccountIDConnection.end(id, result: result, seconds: seconds, through: bridge) }
                } else {
                    let traffic = SessionTrafficReport.viewer(baseline: attempt.trafficBaseline,
                        current: connectionDiagnostics?.cumulativeTraffic(), finished: attempt.finishedTraffic)
                    AccountRouteRunner(bridge: services.account.bridge).report(target: attempt.destination, route: lease.route,
                                                                              startedAt: started, success: connected,
                                                                              traffic: traffic)
                }
                lease.close()
            }
            attempt.lease = nil
            attempt.startedAt = nil
            attempt.trafficBaseline = nil
            attempt.finishedTraffic = nil
            attempt.label = ""
        }
        if mode == .viewer, connected, activeRouteBenchmarkOverride == nil {
            let record = currentMappingRecordID
            let host = viewerSession.mappingHostDeviceID
            let groups = portMappingMachineGroups()
            let group = host.flatMap { host in groups.first { $0.hostDeviceID == host } }
                ?? groups.first { group in
                    (host == nil || group.hostDeviceID == nil) && (record.map(group.contains(recordID:)) ?? false)
                }
            if let group {
                if !desktopSessions(forMachine: group).contains(where: { $0 !== self }) {
                    portMappings.stopSessionMappings(forRecordIDs: group.recordIDs, hostDeviceID: group.hostDeviceID)
                }
            } else if let record, !services.otherModels(excluding: self).contains(where: { $0.currentMappingRecordID == record }) {
                portMappings.stopSessionMappings(forDeviceID: record)
            }
        }
        // Only a session whose video ran on a path that is not the local network says what the route carries.
        if let route = viewerSession.startingBitrateRoute, viewerSession.mediaCommitted,
           viewerSession.videoRoute == (viewerSession.usesRelayControl ? .relay : .direct),
           let quality = viewerSession.mediaQuality, !quality.isLocalNetwork, let settled = quality.settledMegabits {
            startingBitrates.remember(settled, reducing: quality.effective.megabits < settled, route: route, now: SessionClock.now)
        }
        saveSustainedVideoSize()
        if activeRouteBenchmarkOverride != nil {
            let route = (mediaTransportStatus.isEmpty || (mediaTransportStatus == "TCP 兼容模式" && !connected))
                ? controlTransportStatus
                : mediaTransportStatus
            if !route.isEmpty, route != "尚未连接" {
                activeRouteBenchmarkOverride?.lastRouteLabel = route
            }
            if let state = activeVideoState {
                activeRouteBenchmarkOverride?.lastAppliedQualitySummary =
                    "\(state.width)×\(state.height) · \(state.settings.framesPerSecond) fps · \(state.settings.bitrateLabel)" + activeVideoFormatSuffix
            }
        }
        reconnectWait = nil
        controlResumption.cancel()
        connectionDiagnostics?.detach()
        if mode == .viewer, let activity { ProcessInfo.processInfo.endActivity(activity); self.activity = nil }
        performanceTimer?.cancel()
        performanceTimer = nil
        flushPerformanceDiagnostics()
        performanceDiagnostics?.setEnabled(false)
        performanceDiagnostics = nil
        performanceRole = nil
        performanceExport = nil
        if let firstFrameAt = dataChannel?.invalidate(), activeRouteBenchmarkOverride?.firstFrameAt == nil {
            activeRouteBenchmarkOverride?.firstFrameAt = firstFrameAt
        }
        dataChannel = nil
        if mode == .viewer, target != nil, sessionInputSuspended { freshFrameRequiredOnReconnect = true }
        keyboardShortcutOverride = nil
        applyKeyboardShortcutOverride()
        managedIdleLocked = false
        managedIdleAwaitingFrame = false
        managedIdleRecoveryURL = nil
        let oldViewer = viewerSession
        oldViewer.extensions.end()
        oldViewer.terminalPanel?.dismiss()
        if oldViewer.tools.recordingState.label != nil { previousRecordingTools = oldViewer.tools }
        oldViewer.helloDeadline.cancel()
        oldViewer.media?.stop()
        oldViewer.mediaReceiver?.stop()
        oldViewer.relayBridge?.stop()
        oldViewer.mediaRelayBridge?.stop()
        oldViewer.closeTailnetBridge?()
        controlTransportStatus = "尚未连接"
        mediaTransportStatus = "TCP 兼容模式"
        mediaRouteValue = ""; peerPathState = .relay; reliableInputOverDatagrams = false; peerPathDiagnostic = nil; relayPeerStatus = ""
        mediaLoss = ""; mediaLossFraction = nil
        automaticQualityNote = ""
        localNetworkQuality = false
        supportsMediaTransport = false
        supportsIndependentCursor = false
        cursorStatus = "视频光标"
        canvas.onCursorPresentation = nil
        oldViewer.cursorTimeout?.cancel()
        oldViewer.pauseRequestTimeout?.cancel()
        oldViewer.effectsRequestTimeout?.cancel()
        oldViewer.videoDebounceTask?.cancel()
        oldViewer.videoViewportTask?.cancel()
        oldViewer.initialViewportSettleTask?.cancel()
        oldViewer.videoRequestTimeout?.cancel()
        oldViewer.stableTask?.cancel()
        oldViewer.clipboardPullTimeout?.cancel()
        oldViewer.unlockStateTask?.cancel()
        oldViewer.unlockTask?.cancel()
        oldViewer.unlockTimeout?.cancel()
        oldViewer.desktopActionTimeout?.cancel()
        oldViewer.typeTextTimeout?.cancel()
        oldViewer.displaySwitchTimeout?.cancel()
        oldViewer.audioTimeout?.cancel()
        oldViewer.audioPlayer?.stop()
        supportsDesktopActions = false
        supportsShowDesktop = false
        supportsLockScreenAction = false
        supportsRestartSystem = false
        supportsShutDownSystem = false
        desktopActionWorking = false
        desktopActionStatus = ""
        desktopActionNoticeTask?.cancel()
        desktopActionNotice = nil
        supportsRemoteTextTyping = false
        remoteTypingWorking = false
        remoteTypingStatus = ""
        clearApplicationCandidates()
        remoteTypingNoticeTask?.cancel()
        remoteTypingNotice = nil
        supportsDisplaySwitching = false
        previewDisplayBinding = nil
        remoteDisplays = []
        remoteSelectedDisplayID = 0
        supportsDisplayWindows = false
        canvas.requiresDisplayWindowBinding = displayWindowTarget != nil || usesApplicationOnly
        displayWindowConfirmed = false
        pendingRemoteDisplayID = nil
        displaySwitchWorking = false
        displaySwitchStatus = ""
        supportsRemoteAudio = false
        remoteAudioStreaming = false
        remoteAudioWorking = false
        remoteAudioStatus = ""
        supportsRelativeMouse = false
        supportsInputOnly = false
        inputOnlyActive = false
        canvas.relativeMouseIgnoresPictureScale = false
        inputOnlyRestoresRelativeMouse = false
        supportsTrackpadGestures = false
        relativeMouseEnabled = false
        relativeMouseCaptured = false
        canvas.supportsRelativeMouse = false
        canvas.relativeMouseEnabled = false
        canvas.forwardsTrackpadGestures = false
        supportsSessionUnlock = false
        unlockWorking = false
        unlockNoticeTask?.cancel()
        unlockNotice = nil
        unlockOffered = false
        unlockStatus = ""
        if let effects = oldHost.effects {
            let token = generation
            let hadCurtain = oldEffectsState?.privacy == true
            let hadDimmedDisplay = oldEffectsState?.dimBuiltInDisplay == true
            root.effectsCleanupsRunning += 1
            root.effectsCleanupTask = Task { [weak self, weak root] in
                let message = await effects.reset()
                guard let root else { return }
                root.effectsCleanupsRunning -= 1
                if hadCurtain { DiagnosticLog.shared.record(.privacyCurtain, role: .host, state: .disabled) }
                if hadDimmedDisplay {
                    DiagnosticLog.shared.record(.displayDim, role: .host, state: effects.state.dimBuiltInDisplay ? .failed : .disabled)
                }
                if root.inboundControl.count == 0 { root.removeStrayPrivacyCovers() }
                if let message, let self, self.generation == token, self.hostSession.effects == nil { self.sessionEffectsStatus = message }
            }
        }
        hostSession = HostSession()
        viewerSession = ViewerSession()
        viewerInPresentation = false
        viewerPresentation = nil
        viewerSession.awaitingHostUpdate = oldViewer.awaitingHostUpdate
        supportsSessionPause = false
        pauseTransmission = SessionPauseTransmission(paused: idlePolicy.isPaused)
        if freshFrameRequiredOnReconnect { pauseTransmission.requireFreshFrame() }
        sessionPaused = idlePolicy.isPaused
        sessionPauseWorking = false
        sessionEffectsWorking = false
        supportsSessionEffects = false
        supportsSessionLock = false
        supportsDisplayDimming = false
        hostDisplayDimmable = false
        supportsAdaptiveVideo = false
        sessionEffects = SessionEffectsState()
        sessionEffectsStatus = ""
        sessionEffectsMemory.cancel()
        flushTrafficHistory()
        trafficSession = nil
        trafficHistoryStatus = "按网址/IP＋端口累计；旧版按设备统计单独保留。"
        controlStatusUpdatesEnabled = false
        capsLockRunning = false
        capsLockStartAttempted = false
        resolution = ""
        metrics.latency = "— ms"
        viewerQualityPolicy.discardUnfinishedSample()
        supportsLiveSettings = false
        supportsExtendedVideoSettings = false
        supportsHighRefreshVideoSettings = false
        supportsHigherFrameRateVideo = false
        supportsHEVC444Video = false
        observedVideoColor = nil
        observedVideoCodec = nil
        videoTuning = nil
        activeVideoState = nil
        activeVideoCodec = .h264
        activeVideoChroma = .yuv420
        videoSettingsStatus = ""
        if mode == .viewer, let clipboardSync { clipboardHandledChange = clipboardSync.handledChange }
        clipboardSync?.stop()
        clipboardSync = nil
        dismissClipboardPrompt(); clipboardFilePrompt = nil
        pendingFileOffer = nil
        receivedFilesKeptInFolder = false
        fileTransferNotice = nil
        canvas.synchronizesClipboard = false
        canvas.remoteHostUsesControlPaste = false
        supportsClipboard = false
        remoteClipboardEnabled = false
        remoteFileApproval = false
        remoteClipboardChunkWindow = false
        remoteDecoupledFileTransfer = false
        remoteOnDemandClipboard = false
        remotePhysicalFilePaste = false
        remoteProvidesFileRootNames = false
        remoteReceivesAutomaticClipboard = true
        remoteClipboardFocusAware = false
        remoteWantsCopyNotice = false
        remoteLocalCopySerial = nil
        heldLocalCopySerial = 0
        endClipboardHandoff()
        lastClipboardReceivePreference = nil
        clipboardSession = nil
        if mode == .host { services.refreshDesktopActiveOnPortMappings() }
        else { viewerPeer = nil }
        connected = false
        connectedSince = nil
        metrics.sessionTraffic = ""
        working = false
        controlling = false
        canControl = false
        supportsInputActions = false
        canvas.usesCapsLockActions = false
        canvas.capsLockMonitor.stop()
        canvas.reset()
        canvas.setAccessibilityLabel("远端画面")
    }

    /// The curtain exists only for a live control session. Covers that no live session owns, for
    /// example after an interrupted cleanup, would otherwise leave the host's display black.
    private func removeStrayPrivacyCovers() {
        guard mode == .host, effectsCleanupsRunning == 0 else { return }
        let removed = HostSessionEffects.removeStrayCovers(keeping: hostSession.effects)
        if removed > 0 { DiagnosticLog.shared.record(.privacyCurtain, role: .host, state: .failed, values: [.eventCount: removed]) }
    }

    /// Ends only the authenticated control session. The listener and relay registrations stay available.
    func disconnectController() {
        guard !hostRestartingForUpdate else { return }
        let owner = inboundSessions.first(where: \.holdsInboundControl) ?? inboundSessions.first
        if let owner { owner.closeHostSession(owner.hostSession, reason: "已断开控制端", notify: true) }
    }

    private func closeHostSession(_ session: HostSession, reason: String, notify: Bool = false) {
        guard session === hostSession, let oldPeer = session.peer else { return }
        recordDisconnect(reason)
        clearSession()
        status = active ? "\(reason) · 等待连接" : "共享已停止"
        if session.presentationID != nil { oldPeer.close(SessionTermination.hostEndedReason, retryable: false) }
        else if notify { oldPeer.closeAfterSessionTermination(notify: session.terminationSubscribed) }
        else { oldPeer.close(reason, retryable: false) }
    }

    func prepareHostForUpdateRestart(targetVersion: String) async {
        guard mode == .host, !hostRestartingForUpdate else { return }
        hostRestartingForUpdate = true
        let connections = inboundSessions.compactMap { owner -> (Peer, Bool)? in
            guard let oldPeer = owner.peer else { return nil }
            let notify = owner.hostSession.viewerSupportsUpdateRestart
            owner.recordDisconnect("被控端正在安装更新并重新启动")
            owner.clearSession()
            return (oldPeer, notify)
        }
        status = "正在安装更新并重新启动…"
        await withTaskGroup(of: Void.self) { group in
            for (oldPeer, notify) in connections {
                group.addTask {
                    await withCheckedContinuation { continuation in
                        oldPeer.closeAfterHostUpdateRestart(version: targetVersion, notify: notify) { continuation.resume() }
                    }
                }
            }
        }
    }

    private func endOtherInboundSessions(reason: String) {
        handoffTask?.cancel()
        handoffTask = nil
        for owner in Array(inboundModels.values) {
            owner.closeHostSession(owner.hostSession, reason: reason, notify: true)
        }
    }

    func stop(reason: String? = nil, exitFullScreen: Bool = true) {
        if let hostParent { hostParent.stop(reason: reason, exitFullScreen: exitFullScreen); return }
        if let pending = pendingPresentationApproval { finishPresentationApproval(pending.id, allow: false) }
        endOtherInboundSessions(reason: reason ?? (presentationRoom == nil ? "共享已停止" : "演示已结束"))
        if presentationRoom != nil {
            closeHostSession(hostSession, reason: reason ?? "演示已结束", notify: true)
            presentationRoom = nil
        }
        managedMacRecovery.cancel()
        clearHostUpdateWait()
        let report: ConnectionDiagnosticReport?
        if let diagnostics = connectionDiagnostics {
            diagnostics.anonymousExport?.update {
                $0.state = .ended
                if reason != nil && $0.connectedMilliseconds == nil && $0.failure == nil { $0.failure = .connectionFailed }
            }
            let name: String
            if !remoteName.isEmpty { name = remoteName }
            else if let target, !target.address.isEmpty { name = target.trafficEndpoint.label }
            else if let relay = target?.relay { name = "设备 " + relay.deviceID.uuidString }
            else { name = "远端 Mac" }
            let end = reason ?? (reconnecting ? "已停止重连" : connected ? "已主动断开连接" : "已取消连接")
            report = diagnostics.finish(remoteName: name, endpointLabel: target?.trafficEndpoint.label ?? "", reason: end)
            accountAttempt?.finishedTraffic = report?.traffic
            connectionDiagnostics = nil
        } else { report = nil }
        if peer != nil { DiagnosticLog.shared.record(.connectionClosed, role: diagnosticRole, state: .cancelled) }
        if mode == .host, active || working { DiagnosticLog.shared.record(.hostStopped, role: .host, state: .cancelled) }
        idlePolicy = SessionIdlePolicy(now: SessionClock.now, enabled: !disableIdleAutoPause)
        pauseTransmission = SessionPauseTransmission()
        wakeInputGate = SessionWakeInputGate()
        reconnectDeferredForIdle = false
        freshFrameRequiredOnReconnect = false
        sessionPauseStatus = ""
        deferredAccountAutoStart = false
        hostingRequested = false
        if mode == .viewer { stopLANScan() }
        if mode == .host {
            cancelConnectionApproval()
            cancelAccountApproval()
            accountHost.stopSharing()
            services.reverseDirectViewer.stopAll()
            if !mappingHosting && !fileTransferHosting { closeHostListener() }
            else if !fileTransferHosting { services.tailnet.setSharing(port: 0) }
            else if !mappingHosting { mappingServer = nil; portMappings.shutdownHost() }
        }
        relaySelectedForTarget = false
        relayFallbackAttempted = false
        relayFallbackCooldown.reset()
        connectionError = nil
        hostRetryTask?.cancel()
        hostPreparationTask?.cancel()
        hostPreparationTask = nil
        hostStartupDeadline.cancel()
        reconnectTask?.cancel()
        reconnectWait = nil
        target = nil
        reconnecting = false
        if exitFullScreen, mode == .viewer, isFullScreen { canvas.window?.toggleFullScreen(nil) }
        generation = UUID()
        active = false
        if mode == .host { updateHostBonjourService() }
        peer?.close()
        clearSession()
        accountAttempt = nil
        clipboardHandledChange = nil
        hostActivity?.stop()
        if let activity { ProcessInfo.processInfo.endActivity(activity); self.activity = nil }
        metricsTimer?.invalidate()
        metricsTimer = nil
        metrics.traffic = "0.00 Mbps"
        metrics.frameRate = "0 fps"
        resolution = ""
        remoteName = ""
        clipboardStatus = ""
        inputStatus = ""
        status = mode == .host ? "共享已停止" : "已断开连接"
        if activeRouteBenchmarkOverride != nil {
            lastRouteBenchmarkReport = report
        } else if let report {
            connectionReportHistoryStore.append(report)
            if connectionDiagnosticsEnabled { onConnectionDiagnosticReport?(report) }
        }
    }

    func beginRouteBenchmarkRun(_ id: UUID) -> Bool {
        guard mode == .viewer, routeBenchmarkRunID == nil, !active, !working, !connected, !reconnecting else { return false }
        routeBenchmarkRunID = id
        return true
    }

    func endRouteBenchmarkRun(_ id: UUID) {
        guard routeBenchmarkRunID == id else { return }
        _ = finishCurrentRouteBenchmarkAttempt(reason: "已结束线路测速")
        routeBenchmarkRunID = nil
    }

    var liveRouteBenchmarkTelemetry: String {
        var parts: [String] = []
        let route = mediaRouteSummary
        if !route.isEmpty, route != "TCP 兼容模式" || connected {
            parts.append(route)
        }
        if !metrics.traffic.isEmpty { parts.append(metrics.traffic) }
        if !metrics.frameRate.isEmpty { parts.append(metrics.frameRate) }
        if !metrics.latency.isEmpty, metrics.latency != "— ms" { parts.append("往返 \(metrics.latency)") }
        if !videoQualitySummary.isEmpty { parts.append("画质 \(videoQualitySummary)") }
        return parts.joined(separator: " · ")
    }

    func buildRouteBenchmarkPlan(for record: ConnectionRecord? = nil) -> RouteBenchmarkPlan {
        var configured = relayNodes.compactMap { try? RelayEndpoint(address: $0) }
        if let record, let relay = record.relay, !configured.contains(relay.endpoint) {
            configured.insert(relay.endpoint, at: 0)
        }
        var credentialed = Set<String>()
        for endpoint in configured {
            let requiredID = record?.relay?.endpoint == endpoint ? record?.accountRelayID : nil
            if (try? relayCredentials(for: endpoint, requiring: requiredID)) != nil {
                credentialed.insert(endpoint.address)
            }
        }
        if let record {
            let deviceIDString: String
            if let relay = record.relay {
                deviceIDString = relay.deviceID.uuidString.lowercased()
            } else if selectedConnectionID == record.id {
                deviceIDString = targetRelayDeviceID
            } else {
                deviceIDString = ""
            }
            return RouteBenchmarkPlanner.plan(
                address: record.address,
                portString: String(record.port),
                relayEnabled: relayEnabled,
                relayDeviceIDString: deviceIDString,
                preferredNodeAddress: record.relay?.endpoint.address ?? relayNodeChoice,
                configuredNodes: configured,
                nodesWithCredentials: credentialed
            )
        }
        return RouteBenchmarkPlanner.plan(
            address: address,
            portString: port,
            relayEnabled: relayEnabled,
            relayDeviceIDString: targetRelayDeviceID,
            preferredNodeAddress: relayNodeChoice,
            configuredNodes: configured,
            nodesWithCredentials: credentialed
        )
    }

    func buildRouteBenchmarkTargetDescriptor(for record: ConnectionRecord? = nil) -> RouteBenchmarkTargetDescriptor {
        if let record {
            let direct = RouteBenchmarkTargetDescriptor.normalizedDirectEndpoint(address: record.address, port: record.port)
            let fallbackRelay = (selectedConnectionID == record.id)
                ? UUID(uuidString: targetRelayDeviceID.trimmingCharacters(in: .whitespacesAndNewlines))
                : nil
            let relayID = record.relay?.deviceID ?? fallbackRelay
            let endpoint = ConnectionEntryPresentation.endpoint(record)
            let trimmedName = record.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = trimmedName.isEmpty ? endpoint : "\(trimmedName)（\(endpoint)）"
            return RouteBenchmarkTargetDescriptor(
                displayName: label,
                recordID: record.id,
                directEndpoint: direct,
                relayDeviceID: relayID
            )
        }

        let cleanAddress = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedPort = UInt16(port.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 5908
        let formDirect = RouteBenchmarkTargetDescriptor.normalizedDirectEndpoint(address: cleanAddress, port: parsedPort)
        let cleanDevice = targetRelayDeviceID.trimmingCharacters(in: .whitespacesAndNewlines)
        let formRelay = UUID(uuidString: cleanDevice)

        let matchedRecord: ConnectionRecord? = {
            if !cleanAddress.isEmpty,
               let directMatch = ConnectionStore.matching(connections, address: cleanAddress, port: parsedPort, preferredID: selectedConnectionID) {
                return directMatch
            }
            if let formRelay,
               let relayMatch = connections.first(where: { $0.relay?.deviceID == formRelay }) {
                return relayMatch
            }
            return nil
        }()

        let direct = formDirect ?? matchedRecord.flatMap {
            RouteBenchmarkTargetDescriptor.normalizedDirectEndpoint(address: $0.address, port: $0.port)
        }
        let relayID = formRelay ?? matchedRecord?.relay?.deviceID

        let label: String
        if let matchedRecord {
            let endpoint = ConnectionEntryPresentation.endpoint(matchedRecord)
            let trimmedName = matchedRecord.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            label = trimmedName.isEmpty ? endpoint : "\(trimmedName)（\(endpoint)）"
        } else if !cleanAddress.isEmpty && relayEnabled && !cleanDevice.isEmpty {
            label = "\(cleanAddress):\(port) ＋ 中继设备 \(cleanDevice.prefix(8))…"
        } else if !cleanAddress.isEmpty {
            label = "\(cleanAddress):\(port)"
        } else if !cleanDevice.isEmpty {
            label = "中继设备 \(cleanDevice)"
        } else {
            label = "当前未填写连接目标"
        }

        return RouteBenchmarkTargetDescriptor(
            displayName: label,
            recordID: matchedRecord?.id,
            directEndpoint: direct,
            relayDeviceID: relayID
        )
    }

    func resolveConnectionRecordForBenchmarkCandidate(
        _ candidate: RouteBenchmarkCandidate,
        preferredRecord: ConnectionRecord? = nil,
        preferredRecordID: UUID? = nil
    ) -> ConnectionRecord? {
        if let preferredRecord {
            return preferredRecord
        }
        if let preferredRecordID,
           let matched = connections.first(where: { $0.id == preferredRecordID }) {
            return matched
        }
        if let deviceID = candidate.relayDeviceID,
           let matched = connections.first(where: { $0.relay?.deviceID == deviceID }) {
            return matched
        }
        if !candidate.address.isEmpty,
           let matched = ConnectionStore.matching(connections, address: candidate.address, port: candidate.port, preferredID: selectedConnectionID) {
            return matched
        }
        return nil
    }

    func resolveRouteBenchmarkPairingKey(for record: ConnectionRecord? = nil) throws -> PairingKey {
        if let record {
            if let key = try KeyStore.load(account: "remote." + record.id.uuidString) {
                return key
            }
            let trimmed = viewerCode.trimmingCharacters(in: .whitespacesAndNewlines)
            if selectedConnectionID == record.id, !trimmed.isEmpty {
                return try PairingKey(code: trimmed)
            }
            throw DeskError.invalid("此记录还没有保存配对码，请先在连接界面输入原配对码")
        }
        let trimmed = viewerCode.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return try PairingKey(code: trimmed)
        }
        if let selectedID = selectedConnectionID,
           let key = try KeyStore.load(account: "remote." + selectedID.uuidString) {
            return key
        }
        let cleanAddress = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedPort = UInt16(port.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 5908
        if !cleanAddress.isEmpty,
           let matched = ConnectionStore.matching(connections, address: cleanAddress, port: parsedPort),
           let key = try KeyStore.load(account: "remote." + matched.id.uuidString) {
            return key
        }
        if let deviceUUID = UUID(uuidString: targetRelayDeviceID.trimmingCharacters(in: .whitespacesAndNewlines)),
           let matched = connections.first(where: { $0.relay?.deviceID == deviceUUID }),
           let key = try KeyStore.load(account: "remote." + matched.id.uuidString) {
            return key
        }
        return try PairingKey(code: viewerCode)
    }

    func beginRouteBenchmarkAttempt(
        runID: UUID,
        candidate: RouteBenchmarkCandidate,
        key: PairingKey,
        recordPreference: ConnectionRecord?,
        probeDurationSeconds: Int
    ) throws {
        guard routeBenchmarkRunID == runID else { throw CancellationError() }
        guard !active, !working, !connected, !reconnecting else {
            throw DeskError.invalid("当前已有活动连接，请先断开后再执行线路测速")
        }

        let attemptTarget: Target
        if candidate.kind.usesRelay {
            guard let relayEndpoint = candidate.relayEndpoint, let deviceID = candidate.relayDeviceID else {
                throw DeskError.invalid("中继候选线路缺少节点或设备标识")
            }
            let requiredID = recordPreference?.relay?.endpoint == relayEndpoint ? recordPreference?.accountRelayID : nil
            guard let credentials = try relayCredentials(for: relayEndpoint, requiring: requiredID) else {
                throw DeskError.invalid("中继节点 \(relayEndpoint.host) 尚未保存节点接入码")
            }
            let info = try RelayConnectionInfo(endpoint: relayEndpoint, deviceID: deviceID, strategy: .relay)
            let route = RelayRoute(info: info, credentials: credentials)
            let traffic = try TrafficEndpoint(address: relayEndpoint.host, port: relayEndpoint.port)
            attemptTarget = Target(
                address: "",
                port: 5908,
                key: key,
                recordID: recordPreference?.id,
                trafficEndpoint: traffic,
                relay: info,
                relayAccessKey: credentials.accessKey,
                relayCertificate: credentials.certificate,
                relayLeafPin: credentials.leafPin,
                accountRelayID: credentials.accountRelayID,
                relayRoutes: [route],
                relayRoutesOrdered: true
            )
            relaySelectedForTarget = true
        } else {
            let tailnetHost = try TailnetAddress.host(in: candidate.address)
            let traffic = try TrafficEndpoint(address: tailnetHost ?? candidate.address, port: candidate.port)
            attemptTarget = Target(
                address: candidate.address,
                port: candidate.port,
                key: key,
                recordID: recordPreference?.id,
                trafficEndpoint: traffic, tailnetHost: tailnetHost,
                preferredTailnetSource: recordPreference?.tailnetSource,
                preferredTailnetControlURL: recordPreference?.tailnetControlURL
            )
            relaySelectedForTarget = false
        }

        lastRouteBenchmarkReport = nil
        remoteName = ""
        connectionError = nil
        let clampedProbe = min(QualityProbeControl.maximumDurationSeconds,
                               max(QualityProbeControl.minimumDurationSeconds, probeDurationSeconds))
        activeRouteBenchmarkOverride = RouteBenchmarkOverride(
            mediaTCPOnly: candidate.kind.mediaTCPOnly,
            relayPeerAssist: candidate.kind.relayPeerAssist,
            probeDurationSeconds: clampedProbe,
            startedAt: SessionClock.now
        )
        target = attemptTarget
        relayFallbackAttempted = false
        relayFallbackCooldown.reset()
        idlePolicy = SessionIdlePolicy(now: SessionClock.now, enabled: false)
        _ = idlePolicy.attentionChanged(now: SessionClock.now, attended: true, suppressWake: true)
        pauseTransmission = SessionPauseTransmission()
        wakeInputGate = SessionWakeInputGate()
        reconnectDeferredForIdle = false
        freshFrameRequiredOnReconnect = false
        let saved = recordPreference?.videoSettings
        viewerQualityPolicy = ViewerQualityPolicy(preferred: saved.flatMap { (try? $0.validateControlValues()) != nil ? $0 : nil })
        savedVideoPreset = recordPreference?.videoPresetID.flatMap(SessionQualityPreset.init(rawValue:))
        savedChromaPreference = recordPreference?.chromaSubsampling
        savedTarget = true
        retryBackoff.reset()
        generation = UUID()
        connectionDiagnostics = ViewerConnectionDiagnostics()
        beginMetrics()
        beginConnection(attemptTarget)
    }

    func finishRouteBenchmarkAttempt(runID: UUID, reason: String) -> RouteBenchmarkAttemptSnapshot? {
        guard routeBenchmarkRunID == runID else { return nil }
        return finishCurrentRouteBenchmarkAttempt(reason: reason)
    }

    private func finishCurrentRouteBenchmarkAttempt(reason: String) -> RouteBenchmarkAttemptSnapshot? {
        guard var override = activeRouteBenchmarkOverride else { return nil }
        if override.hostSupportsQualityProbe, connected, let peer,
           let stopProbe = try? QualityProbeControl(enabled: false, durationSeconds: 0).message() {
            peer.send(stopProbe)
        }
        let preStopFailure = connectionError
        if active || working || connected || reconnecting || connectionDiagnostics != nil || peer != nil {
            stop(reason: reason)
        }
        override = activeRouteBenchmarkOverride ?? override
        let report = lastRouteBenchmarkReport
        let failure = connectionError ?? preStopFailure
        activeRouteBenchmarkOverride = nil
        lastRouteBenchmarkReport = nil
        connectionError = nil
        if mode == .viewer { status = "准备就绪" }

        let connectMs = override.helloAt.map { max(0, ($0 - override.startedAt) * 1000) }
        let firstFrameMs = override.firstFrameAt.map { max(0, ($0 - override.startedAt) * 1000) }
        let routeLabel = override.lastRouteLabel.isEmpty ? "未建立媒体路径" : override.lastRouteLabel

        return RouteBenchmarkAttemptSnapshot(
            report: report,
            connectMilliseconds: connectMs,
            firstFrameMilliseconds: firstFrameMs,
            finalRouteLabel: routeLabel,
            appliedQualitySummary: override.lastAppliedQualitySummary,
            hostSupportsQualityProbe: override.hostSupportsQualityProbe,
            failureReason: failure
        )
    }

    func prepareBenchmarkCandidateLaunch(_ candidate: RouteBenchmarkCandidate, record: ConnectionRecord?) -> SessionLaunch? {
        guard mode == .viewer, !isRunningRouteBenchmark else { return nil }
        stopLANScan()
        connectionError = nil
        let resolvedRecord = resolveConnectionRecordForBenchmarkCandidate(candidate, preferredRecord: record)
        do {
            let key = try resolveRouteBenchmarkPairingKey(for: resolvedRecord)
            let relay: RelayConnectionInfo?
            if candidate.kind.usesRelay {
                guard let endpoint = candidate.relayEndpoint, let deviceID = candidate.relayDeviceID else {
                    throw DeskError.invalid("中继候选线路缺少节点或设备标识")
                }
                relay = try RelayConnectionInfo(endpoint: endpoint, deviceID: deviceID, strategy: .relay)
            } else {
                relay = nil
            }
            let draft = ConnectionEntryDraft(address: candidate.address, port: String(candidate.port), code: key.code,
                strategy: relay?.strategy ?? .direct, deviceID: relay?.deviceID.uuidString.lowercased() ?? "",
                recordID: resolvedRecord?.id)
            let target = try formLegacyTarget(draft, savedRelayRoute: relay, useExactNode: true)
            return SessionLaunch(destination: .legacy(target),
                identity: RemoteSessionTargetIdentity(recordID: target.recordID, address: target.address,
                    port: target.port, relayDeviceID: relay?.deviceID),
                address: draft.address, port: draft.port, relayStrategy: draft.strategy, targetRelayDeviceID: draft.deviceID,
                selectedConnectionID: draft.recordID, viewerCode: draft.code, mediaTCPOnly: candidate.kind.mediaTCPOnly,
                benchmarkKind: candidate.kind, applicationOnly: viewerApplicationOnly)
        } catch {
            connectionError = error.localizedDescription
            return nil
        }
    }

    func connectUsingBenchmarkCandidate(_ candidate: RouteBenchmarkCandidate, record: ConnectionRecord?) {
        guard !isRunningRouteBenchmark, !active, !working else { return }
        guard let launch = prepareBenchmarkCandidateLaunch(candidate, record: record) else { return }
        startLaunchedSession(launch)
    }

    deinit {
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        performanceTimer?.cancel()
        performanceDiagnostics?.setEnabled(false)
        permissionTimer?.invalidate()
        permissionRefreshTask?.cancel()
        displayRefreshTask?.cancel()
        hostPreparationTask?.cancel()
        hostNetworkMonitor?.cancel()
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        for observer in powerObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        focusRefreshTask?.cancel()
        for observer in sessionFocusObservers { NotificationCenter.default.removeObserver(observer) }
        for observer in sessionWorkspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        for observer in sessionLockObservers { DistributedNotificationCenter.default().removeObserver(observer) }
        if let windowActivityMonitor { NSEvent.removeMonitor(windowActivityMonitor) }
    }
}
