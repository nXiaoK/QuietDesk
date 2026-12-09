import SwiftUI
import AppKit
import Carbon
import UniformTypeIdentifiers
import QuietDeskCore

@main
enum QuietDeskEntry {
    @MainActor static func main() {
        if UpdateInstaller.runInstallerIfRequested() { return }
        if HostSessionEffects.runWatchdogIfRequested() { return }
        if SystemQuitHandler.runReopenHelperIfRequested() { return }
        DiagnosticLog.shared.record(.applicationStarted)
        QuietDeskApp.main()
    }
}

struct QuietDeskApp: App {
    @StateObject private var models: DeskModels
    @StateObject private var updates: UpdateController
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        OutboundProxySettings.install()
        let models = DeskModels()
        _models = StateObject(wrappedValue: models)
        let updater = UpdateController(sessionContext: { [weak models] in
            guard let models else { return .init() }
            let viewer = models.viewer, host = models.host, window = models.mainWindow
            return UpdateSessionContext(
                mainWindowVisible: window?.isVisible == true && window?.isMiniaturized == false,
                applicationActive: NSApp.isActive,
                isControlling: models.hasActiveViewerSession || viewer.isRunningRouteBenchmark,
                isFullScreen: models.anyViewerFullScreen,
                hasHostConnection: host.hasIncomingControlConnection,
                isSharing: host.active || host.working || host.mappingHosting || host.fileTransferHosting,
                isHostDesktopSharing: host.active || host.working,
                isMappingHosting: host.mappingHosting,
                isFileTransferHosting: host.fileTransferHosting,
                hasActiveConnection: models.hasConnectedViewerSession || host.connected || viewer.portMappings.hasRunningMappings || host.portMappings.hasIncomingMappings || host.activeIncomingFileTransfers > 0 || models.fileTransfers.hasWindowsOrTasks,
                autoStartSharing: host.autoStartSharing,
                hasOtherPrompt: models.updatePromptBlocked,
                hostConnectionID: host.currentHostConnectionID,
                isHostQualityProbeSession: host.isHostQualityProbeActive,
                isHostConnectionPreparing: host.hasIncomingControlConnection && !host.isHostUpdateCheckReady
            )
        }, mainWindow: { [weak models] in models?.preferredAlertWindow }, releaseControl: { [weak models] in models?.releaseAllViewerControls() },
            contextChanges: models.changes)
        updater.preferredHostScreen = { [weak models] in models?.host.currentHostSharedScreen }
        updater.onPrepareHostUpdateRestart = { [weak models] version in
            await models?.host.prepareHostForUpdateRestart(targetVersion: version)
        }
        updater.onRestoreLaunchOptions = { [weak models] options in
            guard let models else { return }
            if options.minimizeWindowOnLaunch {
                models.minimizeForBackgroundLaunch()
            }
            if options.resumeHostSharing && !models.host.active && !models.host.working {
                models.host.restoreAutomaticSharing()
            }
            if options.resumeMappingHosting && !models.host.mappingHosting {
                models.host.setMappingHosting(true)
            }
            if options.resumeFileTransferHosting == true && !models.host.fileTransferHosting {
                models.host.setFileTransferHosting(true)
            }
        }
        _updates = StateObject(wrappedValue: updater)
        appDelegate.models = models
        appDelegate.updates = updater
        models.onConnectionDiagnosticReport = { [weak appDelegate] report in
            appDelegate?.showConnectionReport(report)
        }
    }

    var body: some Scene {
        Window("QuietDesk", id: "main") {
            DeskRootView(models: models, updates: updates)
                .onAppear {
                    models.initialLaunch(atLogin: appDelegate.launchedAtLogin)
                    updates.start()
                }
        }
        .defaultSize(width: 1100, height: 760)
        .commands {
            CommandGroup(replacing: .newItem) {}
            QuietDeskAboutCommands()
            CommandGroup(after: .appInfo) {
                FileCenterCommand()
                if updates.enabled {
                    Button("检查更新…") { updates.check() }
                    Toggle("非远程控制时自动更新", isOn: Binding(
                        get: { updates.autoInstallPreference },
                        set: { updates.setAutomaticInstall($0) }
                    ))
                }
            }
            RemoteControlCommands(models: models, host: models.host)
        }
        WindowGroup("远程桌面", id: "remote-session", for: UUID.self) { $sessionID in
            RemoteSessionSceneView(models: models, updates: updates, sessionID: sessionID)
        }
        .defaultSize(width: 1220, height: 800)
        .windowStyle(.hiddenTitleBar)
        Window("文件中心", id: "file-center") {
            FileCenterView(models: models, account: models.services.account, manager: models.fileTransfers, viewer: models.viewer, host: models.host)
        }
        .defaultSize(width: 1020, height: 580)
        WindowGroup("文件传输", id: "file-transfer", for: UUID.self) { $sessionID in
            FileTransferScene(manager: models.fileTransfers, account: models.services.account, sessionID: sessionID)
        }
        .defaultSize(width: 1080, height: 720)
        Window("关于 QuietDesk", id: "about") {
            QuietDeskAboutView(version: updates.currentVersion, build: updates.currentBuild)
        }
        .windowResizability(.contentSize)
        MenuBarExtra("QuietDesk", systemImage: "display.2") {
            TrayView(models: models, viewer: models.viewer, host: models.host, updates: updates)
        }
    }
}

private struct FileCenterCommand: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("文件中心…") { openWindow(id: "file-center") }
    }
}

private struct FileTransferScene: View {
    @ObservedObject var manager: FileTransferManager
    @ObservedObject var account: AccountModel
    let sessionID: UUID?
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        Group {
            if let session = manager.session(sessionID),
               session.target.recoveryOwner == nil || session.target.recoveryOwner == account.fileTransferHistoryOwner {
                FileTransferView(session: session)
            } else {
                Text("文件传输会话已结束")
                    .onAppear { if let sessionID { dismissWindow(id: "file-transfer", value: sessionID) } }
            }
        }
        .onDisappear { if let sessionID { manager.dismiss(sessionID) } }
    }
}

private struct QuietDeskAboutCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button("关于 QuietDesk") { openWindow(id: "about") }
        }
    }
}

private struct QuietDeskAboutView: View {
    let version: String
    let build: Int

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "rectangle.on.rectangle")
                .font(.system(size: 37, weight: .medium))
                .foregroundStyle(DeskPalette.accent)
                .frame(width: 82, height: 82)
                .background(DeskPalette.selection, in: RoundedRectangle(cornerRadius: 20))
                .accessibilityHidden(true)
            Text("QuietDesk")
                .font(.system(size: 29, weight: .bold))
                .accessibilityAddTraits(.isHeader)
            Text("版本 \(version)（\(build)）")
                .font(.system(size: 13, design: .monospaced))
                .foregroundStyle(DeskPalette.secondary)
                .textSelection(.enabled)
        }
        .frame(width: 408, height: 242)
        .deskSurface()
    }
}

private struct FocusedViewerSessionKey: FocusedValueKey {
    typealias Value = DeskModel
}

private extension FocusedValues {
    var viewerSession: DeskModel? {
        get { self[FocusedViewerSessionKey.self] }
        set { self[FocusedViewerSessionKey.self] = newValue }
    }
}

private struct RemoteSessionSceneView: View {
    @ObservedObject var models: DeskModels
    @ObservedObject var updates: UpdateController
    let sessionID: UUID?

    var body: some View {
        if let sessionID, let session = models.session(for: sessionID) {
            DeskView(models: models, model: session, updates: updates, isDedicatedSessionWindow: true)
        } else {
            StaleSessionWindowCloser()
        }
    }
}

private struct StaleSessionWindowCloser: NSViewRepresentable {
    func makeNSView(context: Context) -> CloserView { CloserView() }
    func updateNSView(_ nsView: CloserView, context: Context) {}
    final class CloserView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            window.isRestorable = false
            DispatchQueue.main.async { [weak self, weak window] in
                guard let window, self?.window === window else { return }
                window.close()
            }
        }
    }
}

private struct RemoteControlCommands: Commands {
    @ObservedObject var models: DeskModels
    @ObservedObject var host: DeskModel
    @FocusedValue(\.viewerSession) private var focusedSession

    private var activeViewer: DeskModel {
        focusedSession ?? models.preferredCommandViewer
    }

    var body: some Commands {
        CommandMenu("远程控制") {
            Button("释放控制") {
                activeViewer.cancelRemoteTypedText()
                activeViewer.releaseControlByChoice()
            }
            .keyboardShortcut(.escape, modifiers: [.control, .option])

            Button(activeViewer.isFullScreen ? QuietDeskText.text("退出全屏") : QuietDeskText.text("进入全屏")) { activeViewer.toggleFullScreen() }
                .keyboardShortcut("f", modifiers: [.control, .command])

            Toggle("仅观看防误触（锁定键鼠发送）", isOn: Binding(
                get: { activeViewer.viewerViewOnlyLock },
                set: { activeViewer.setViewerViewOnlyLock($0) }
            ))

            Divider()

            Button(QuietDeskText.text("发送本机剪贴板文字")) {
                activeViewer.releaseControlForLocalUI()
                activeViewer.pushClipboard()
                activeViewer.resumeControlAfterLocalUI()
            }
            .disabled(!activeViewer.connected)

            Button(QuietDeskText.text("获取远端剪贴板文字")) {
                activeViewer.releaseControlForLocalUI()
                activeViewer.pullClipboard()
                activeViewer.resumeControlAfterLocalUI()
            }
            .disabled(!activeViewer.connected)

            Button("模拟键入剪贴板文字") { activeViewer.typeLocalClipboardText() }
                .disabled(activeViewer.remoteTypingUnavailableReason != nil)

            if activeViewer.remoteTypingWorking {
                Button(QuietDeskText.text("停止模拟键入")) { activeViewer.cancelRemoteTypedText() }
            }

            Button(QuietDeskText.text("打开文件传输…")) { models.openFileTransfer(for: activeViewer) }
                .disabled(activeViewer.activeAccountFileTransferTarget == nil && activeViewer.selectedFileTransferRecord == nil && activeViewer.activeFileTransferDraft == nil)

            Button("保存远端截图…") { activeViewer.saveRemoteScreenshot() }
                .keyboardShortcut("s", modifiers: [.control, .command])
                .disabled(!activeViewer.connected)

            Divider()

            Button(QuietDeskText.text("断开远程连接")) {
                if activeViewer !== models.viewer {
                    models.disconnectViewerSession(id: activeViewer.sessionID)
                } else {
                    activeViewer.stop()
                }
            }
            .disabled(!activeViewer.active && !activeViewer.working && !activeViewer.reconnecting)

            if models.viewerSessions.count > 1 {
                Button("将会话窗口合并为标签") { models.groupViewerWindows() }
                    .disabled(!models.canGroupViewerWindows)

                Button("断开全部远程连接（\(models.viewerSessions.count)）") {
                    models.disconnectAllViewerSessions()
                }
            }

            Divider()
            Button(QuietDeskText.text("断开控制端")) { host.disconnectController() }.disabled(!host.hasIncomingControlConnection)
            Button(QuietDeskText.text("停止共享")) { host.stop() }.disabled(!host.active && !host.working)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    weak var models: DeskModels?
    private var activationPermissions: Task<Void, Never>?
    weak var updates: UpdateController?
    private(set) var launchedAtLogin = false
    private let quitHandler = SystemQuitHandler()
    private var reportWindows = Set<NSWindow>()

    func showConnectionReport(_ report: ConnectionDiagnosticReport) {
        let view = ConnectionDiagnosticReportView(report: report, relayNodeNames: models?.viewer.relayNodeNames ?? [:])
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.title = "连接诊断报告"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        window.setContentSize(NSSize(width: 820, height: 680))
        window.contentMinSize = NSSize(width: 620, height: 440)
        if let previous = reportWindows.first(where: { $0.isVisible }) {
            window.cascadeTopLeft(from: NSPoint(x: previous.frame.minX, y: previous.frame.maxY))
        } else { window.center() }
        window.delegate = self
        reportWindows.insert(window)
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        if let window = notification.object as? NSWindow { reportWindows.remove(window) }
    }
    func applicationWillFinishLaunching(_ notification: Notification) {
        launchedAtLogin = NSAppleEventManager.shared().currentAppleEvent?
            .paramDescriptor(forKeyword: AEKeyword(keyAELaunchedAsLogInItem))?.booleanValue == true
        quitHandler.install()
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        guard let models else { return true }
        let host = models.host
        return !(models.hasActiveViewerSession || host.active || host.working || host.autoStartSharing || host.mappingHosting
                  || host.fileTransferHosting || models.fileTransfers.hasWindowsOrTasks || host.portMappings.hasRunningMappings)
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        launchedAtLogin = launchedAtLogin || NSAppleEventManager.shared().currentAppleEvent?
            .paramDescriptor(forKeyword: AEKeyword(keyAELaunchedAsLogInItem))?.booleanValue == true
        models?.initialLaunch(atLogin: launchedAtLogin)
        updates?.start()
    }
    func applicationDidBecomeActive(_ notification: Notification) {
        models?.services.account.setForeground(true)
        for model in models?.all ?? [] {
            model.refreshClipboardFocus()
            model.sessionAttentionChanged()
        }
        activationPermissions?.cancel()
        if let models {
            activationPermissions = Task { await DeskModel.refreshPermissionsAfterActivation(for: models) }
        }
        updates?.tick()
    }
    func applicationDidResignActive(_ notification: Notification) {
        activationPermissions?.cancel()
        models?.services.account.setForeground(false)
        for model in models?.all ?? [] {
            model.refreshClipboardFocus()
            model.sessionAttentionChanged()
        }
        updates?.tick()
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        models?.prepareShowWindow()
        models?.mainWindow?.deminiaturize(nil)
        return true
    }
    func applicationWillTerminate(_ notification: Notification) {
        updates?.shutdown()
        models?.onConnectionDiagnosticReport = nil
        models?.stopAll()
        DiagnosticLog.shared.record(.applicationStopped)
        DiagnosticLog.shared.flush()
    }
}

/// Shows the selected role in the main workspace hub; remote sessions run in independent windows.
struct DeskRootView: View {
    @ObservedObject var models: DeskModels
    @ObservedObject var updates: UpdateController
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        DeskView(models: models, model: models.current, updates: updates)
            .onAppear {
                let open = openWindow
                models.openSessionWindow = { id in
                    open(id: "remote-session", value: id)
                }
                models.openFileTransferWindow = { id in open(id: "file-transfer", value: id) }
            }
            .alert("文件传输", isPresented: Binding(
                get: { models.fileTransferError != nil },
                set: { if !$0 { models.fileTransferError = nil } }
            )) {
                Button("好") { models.fileTransferError = nil }
            } message: {
                Text(models.fileTransferError ?? "")
            }
    }
}

struct DeskView: View {
    @ObservedObject var models: DeskModels
    @ObservedObject var model: DeskModel
    @ObservedObject var updates: UpdateController
    var isDedicatedSessionWindow: Bool = false
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var showCapsSettings = false
    @State private var showOptions = false
    @State private var showFullScreenMenu = false
    @State private var showEndSessionConfirmation = false
    @StateObject private var fullScreenToolbar = FullScreenToolbarController()
    @AppStorage("fullScreenToolbarAlwaysVisible") private var fullScreenToolbarAlwaysVisible = true
    @AppStorage("fullScreenToolbarEdge") private var fullScreenToolbarEdgeRaw = FullScreenToolbarEdge.top.rawValue
    @AppStorage("fullScreenToolbarPosition") private var fullScreenToolbarPosition = 0.5
    @State private var showTrafficStatistics = false
    @State private var showDisplayOverview = false
    @State private var stitchDisplays = false
    @State private var showSessionEffects = false
    @State private var showPortMapping = false
    @State private var showTypeTextSheet = false
    @State private var routeBenchmarkRunner: RouteQualityBenchmarkRunner?
    @State private var networkSubTab: NetworkWorkspaceSubTab = .overview
    @State private var diagnosticsSubTab: DiagnosticsWorkspaceSubTab = .benchmark
    @State private var preferencesSubTab: PreferencesWorkspaceSubTab = .keyboard
    @State private var preferredMappingDeviceID: UUID?
    @State private var inlineBenchmarkRecord: ConnectionRecord?
    @State private var workspaceDeviceID: UUID?
    @State private var workspaceAccountDeviceID: UUID?
    @State private var workspaceDeviceListInitialized = false
    @State private var showNewConnection = false
    @State private var openDeviceRequest: UUID?
    @State private var openFileTransferRequest: UUID?
    @State private var recordToRename: ConnectionRecord?
    @State private var sidebarCollapsed = false
    @State private var dismissedClipboardStatus = ""
    @State private var dismissedReceptionID: UUID?
    @State private var clipboardNoticeRevision: UInt64 = 0
    @State private var titlebarLeadingInset: CGFloat = 78

    // Sharing and remote session windows run independently; only an active inline benchmark locks the hub.
    private var roleLocked: Bool { !isDedicatedSessionWindow && (routeBenchmarkRunner != nil || models.viewer.isRunningRouteBenchmark) }
    private var viewerHasSession: Bool {
        !models.viewer.isRunningRouteBenchmark && (models.viewer.connected || models.viewer.reconnecting)
    }
    private var sessionLayout: Bool { isDedicatedSessionWindow || (model.mode == .viewer && viewerHasSession) }
    private var immersive: Bool { sessionLayout && model.isFullScreen }
    private var remoteTitle: String {
        guard let id = model.displayWindowTarget,
              let display = model.remoteDisplays.first(where: { $0.id == id }) else { return model.sessionWindowTitle }
        return "\(model.sessionWindowTitle) · \(display.name)"
    }
    private var remoteSubtitle: String {
        let phase: String
        if model.connected {
            phase = !model.effectiveViewerCanControl ? "仅观看" : (model.controlling ? "控制中" : "已连接")
        } else if model.reconnecting {
            phase = "正在重连"
        } else if model.working {
            phase = "正在连接"
        } else {
            phase = "未连接"
        }
        return "\(phase) · \(model.sessionEndpointSubtitle)"
    }
    private var showClipboardActivity: Bool { model.fileTransferNotice != nil || showClipboardStatus }
    private var showKeptFilesFallback: Bool { model.receivedFilesKeptInFolder && model.fileTransferNotice == nil }
    private var showClipboardStatus: Bool {
        Self.showsClipboardActivity(status: model.clipboardStatus, dismissedStatus: dismissedClipboardStatus,
                                    receivingFileID: model.receivingFileID, dismissedReceptionID: dismissedReceptionID,
                                    keptInFolder: showKeptFilesFallback)
    }

    /// 接收进度约每 0.5 秒更新状态；按 × 收起的是这次接收，结束后的结果仍会显示。
    static func showsClipboardActivity(status: String, dismissedStatus: String, receivingFileID: UUID?,
                                       dismissedReceptionID: UUID?, keptInFolder: Bool) -> Bool {
        ClipboardActivityView.showsStatus(status: status, dismissedStatus: dismissedStatus,
                                          receivingFileID: receivingFileID,
                                          dismissedReceptionID: dismissedReceptionID,
                                          keptInFolder: keptInFolder)
    }

    var body: some View {
        Group {
            if sessionLayout {
                VStack(spacing: 0) {
                    if !immersive { windowedSessionToolbar }
                    if updates.showBanner && !immersive { UpdateBanner(controller: updates) }
                    remoteContent
                    if !immersive {
                        Divider()
                        statusBar
                    }
                }
            } else {
                VStack(spacing: 0) {
                    if let tools = model.previousRecordingTools {
                        MacRecordingStatus(tools: tools, previousSession: true)
                    }
                    workspaceShell
                }
            }
        }
        .background(immersive ? Color.black : DeskPalette.canvasBackground)
        .tint(DeskPalette.accent)
        .background(
            WindowReader(
                sessionChrome: sessionLayout && !immersive,
                immersiveFullScreen: sessionLayout,
                restorable: !isDedicatedSessionWindow,
                windowTitle: sessionLayout ? remoteTitle : "",
                leadingInset: { inset in
                    if abs(titlebarLeadingInset - inset) > 0.5 {
                        titlebarLeadingInset = inset
                    }
                },
                resolved: { window in
                    if isDedicatedSessionWindow {
                        window.tabbingIdentifier = "QuietDesk.ViewerSession"
                        model.attachWindow(window)
                        model.fitSessionWindowToPicture(window)
                    } else {
                        models.attachWindow(window)
                    }
                },
                fullScreen: { value in
                    if isDedicatedSessionWindow {
                        model.isFullScreen = value
                    } else {
                        models.viewer.isFullScreen = value
                        models.host.isFullScreen = value
                    }
                },
                willClose: isDedicatedSessionWindow ? {
                    models.windowDidCloseForSession(id: model.sessionID)
                } : nil
            )
            .frame(width: 0, height: 0)
        )
        .focusedSceneValue(\.viewerSession, isDedicatedSessionWindow ? model : nil)
        .frame(minWidth: 700, minHeight: 560)
        .ignoresSafeArea(.all, edges: immersive ? .all : (sessionLayout ? .top : []))
        .onChange(of: viewerHasSession) { _, activeSession in
            if activeSession, models.workspaceSection != .connect {
                models.workspaceSection = .connect
            }
        }
        .sheet(isPresented: $showPortMapping) {
            if model.mode == .host {
                PortMappingHostView(model: model, manager: model.portMappings, done: { showPortMapping = false })
            } else {
                PortMappingView(model: model, manager: model.portMappings, done: { showPortMapping = false })
            }
        }
        .sheet(isPresented: $showCapsSettings) {
            CapsLockSettingsView(model: model, done: { showCapsSettings = false })
        }
        .sheet(isPresented: $showDisplayOverview, onDismiss: { model.setDisplayOverviewActive(false) }) {
            DisplayOverview(models: models, source: model, stitched: $stitchDisplays) { showDisplayOverview = false }
        }
        .sheet(isPresented: $showTrafficStatistics) {
            TrafficStatisticsView(model: model, history: model.trafficHistory, reportHistory: model.connectionReportHistory,
                                  reportHistoryStore: model.connectionReportHistoryStore, done: { showTrafficStatistics = false })
        }
        .sheet(isPresented: $showSessionEffects) {
            SessionEffectsView(model: model, done: { showSessionEffects = false })
        }
        .sheet(isPresented: $showTypeTextSheet) {
            RemoteTypeTextSheet(model: model, done: { showTypeTextSheet = false })
        }
        .sheet(item: $recordToRename) { record in
            DeviceRenameSheet(name: ConnectionEntryPresentation.title(record)) { name in
                try models.viewer.renameConnection(id: record.id, to: name)
            }
        }
        .sheet(item: $routeBenchmarkRunner) { runner in
            RouteQualityBenchmarkView(
                runner: runner,
                onConnectCandidate: { candidate, record in
                    routeBenchmarkRunner = nil
                    DispatchQueue.main.async {
                        _ = models.connectUsingBenchmarkCandidate(candidate, record: record)
                    }
                },
                onClose: {
                    routeBenchmarkRunner = nil
                },
                relayNodeNames: model.relayNodeNames
            )
        }
        .alert("QuietDesk", isPresented: Binding(get: { model.error != nil },
            set: { if !$0 { model.error = nil } })) {
            Button("知道了", role: .cancel) { model.error = nil }
        } message: { Text(model.error ?? "") }
        .onChange(of: immersive) { _, _ in
            showFullScreenMenu = false
            showOptions = false
            showEndSessionConfirmation = false
            showCapsSettings = false
            showTrafficStatistics = false
            showSessionEffects = false
            showPortMapping = false
            showTypeTextSheet = false
            showNewConnection = false
            recordToRename = nil
            routeBenchmarkRunner?.shutdown()
            routeBenchmarkRunner = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: SystemQuitHandler.dismissSheets)) { _ in
            showCapsSettings = false
            showTrafficStatistics = false
            showSessionEffects = false
            showPortMapping = false
            showTypeTextSheet = false
            showEndSessionConfirmation = false
            showNewConnection = false
            recordToRename = nil
            routeBenchmarkRunner?.shutdown()
            routeBenchmarkRunner = nil
        }
        .onReceive(model.$clipboardStatus) { _ in
            dismissedClipboardStatus = ""
            clipboardNoticeRevision &+= 1
        }
        .onChange(of: model.receivingFileID) { _, id in
            if id != nil { dismissedClipboardStatus = "" }
            clipboardNoticeRevision &+= 1
        }
        .onChange(of: model.receivedFilesKeptInFolder) { _, kept in
            if kept { dismissedClipboardStatus = "" }
            clipboardNoticeRevision &+= 1
        }
        .task(id: clipboardNoticeRevision) {
            let message = model.clipboardStatus
            guard !message.isEmpty, model.receivingFileID == nil, !showKeptFilesFallback else { return }
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            guard model.receivingFileID == nil, !showKeptFilesFallback else { return }
            dismissedClipboardStatus = message
        }
        .onChange(of: model.controlling) { _, controlling in if controlling { showFullScreenMenu = false; showOptions = false } }
        .onChange(of: fullScreenToolbarCanvas, initial: true) { _, canvas in
            if canvas != nil { fullScreenToolbar.start(canvas: model.canvas) } else { fullScreenToolbar.stop() }
        }
        .onAppear {
            if !isDedicatedSessionWindow {
                models.requestFileTransferCredentials = { id in
                    workspaceAccountDeviceID = nil
                    workspaceDeviceID = id
                    models.workspaceSection = .connect
                    openFileTransferRequest = id
                    models.mainWindow?.makeKeyAndOrderFront(nil)
                }
            }
        }
        .onChange(of: showOptions || showCapsSettings || showTrafficStatistics || showSessionEffects || showPortMapping || showTypeTextSheet || showFullScreenMenu || showEndSessionConfirmation || showNewConnection || recordToRename != nil || routeBenchmarkRunner != nil) { _, presented in
            updates.interfacePromptVisible = presented
            if !presented { model.resumeControlAfterLocalUI() }
        }
        .onDisappear {
            updates.interfacePromptVisible = false
            fullScreenToolbar.stop()
        }
    }

    @ViewBuilder private func presentationHandButton(iconOnly: Bool = false) -> some View {
        if let participant = model.viewerPresentation {
            FullScreenToolbarButton(title: participant.raised ? "放下手" : "举手",
                                    symbol: participant.raised ? "hand.raised.fill" : "hand.raised",
                                    iconOnly: iconOnly) {
                model.setPresentationHand(raised: !participant.raised)
            }
        }
    }

    private func windowedDisplayTabTitle(for display: RemoteDisplayInfo, index: Int) -> String {
        let name = display.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "显示屏 \(index + 1)" : "显示屏 \(index + 1) (\(name))"
    }

    private func selectOrFocusWindowedDisplay(_ display: RemoteDisplayInfo) {
        guard model.connected else { return }
        if display.id == model.remoteSelectedDisplayID { return }
        if let otherSession = models.sessionShowingDisplay(display.id, beside: model) {
            models.focusViewerSession(otherSession)
            return
        }
        if model.displayWindowTarget == nil {
            guard !model.displaySwitchWorking else { return }
            sessionAction { model.selectRemoteDisplay(display.id) }
            return
        }
        if let main = models.primarySession(inGroupOf: model),
           main !== model, main.connected, !main.displaySwitchWorking,
           models.displayAvailable(display.id, beside: main) {
            models.focusViewerSession(main)
            main.selectRemoteDisplay(display.id)
        } else {
            models.openDisplayWindow(display.id, beside: model)
        }
    }

    private var windowedSessionToolbar: some View {
        ZStack(alignment: .bottom) {
            Rectangle()
                .fill(DeskPalette.hairline)
                .frame(height: 1)
                .allowsHitTesting(false)

            HStack(spacing: 6) {
                HStack(spacing: 5) {
                    Image(systemName: "laptopcomputer")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(DeskPalette.secondary)
                    Text(model.remoteName.isEmpty ? "远程桌面" : model.remoteName)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(DeskPalette.ink)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 124, alignment: .leading)
                    Image(systemName: "lock.shield")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(DeskPalette.secondary)
                }
                .padding(.trailing, 4)
                .frame(maxHeight: .infinity)
                .background { WindowTitlebarDragArea() }
                .help("端到端加密连接（拖动此处可移动窗口）")

                windowedDisplayTabs

                if model.connected {
                    Menu {
                        if model.supportsDisplayWindows, model.displayWindowLaunch != nil, model.remoteDisplays.count > 1 {
                            Section("在新窗口打开") {
                                ForEach(model.remoteDisplays.filter { $0.id != model.remoteSelectedDisplayID }) { display in
                                    Button(display.summary) { models.openDisplayWindow(display.id, beside: model) }
                                        .disabled(!model.connected || model.displaySwitchWorking
                                                  || !models.displayAvailable(display.id, beside: model))
                                }
                            }
                        }
                        if model.supportsDisplaySwitching, !model.remoteDisplays.isEmpty {
                            Section("多屏观看") {
                                Button(QuietDeskText.text("缩略图…")) { openDisplayOverview(stitched: false) }
                                Button(QuietDeskText.text("拼接观看…")) { openDisplayOverview(stitched: true) }
                            }
                        }
                        Section("远端桌面空间") {
                            Button {
                                sessionAction { model.sendDesktopAction(.previousSpace) }
                            } label: {
                                Label(RemoteDesktopAction.previousSpace.title, systemImage: RemoteDesktopAction.previousSpace.toolbarSymbol)
                            }
                            .disabled(model.desktopActionUnavailableReason != nil)

                            Button {
                                sessionAction { model.sendDesktopAction(.missionControl) }
                            } label: {
                                Label(QuietDeskText.text("调度中心…"), systemImage: RemoteDesktopAction.missionControl.toolbarSymbol)
                            }
                            .disabled(model.desktopActionUnavailableReason != nil)

                            Button {
                                sessionAction { model.sendDesktopAction(.nextSpace) }
                            } label: {
                                Label(RemoteDesktopAction.nextSpace.title, systemImage: RemoteDesktopAction.nextSpace.toolbarSymbol)
                            }
                            .disabled(model.desktopActionUnavailableReason != nil)
                        }
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(DeskPalette.secondary)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("在新窗口打开显示器、多屏观看或切换远端桌面空间")
                }

                SessionMetricsTriggerPopover(
                    onOpen: { model.releaseControlForLocalUI() },
                    onClose: { model.resumeControlAfterLocalUI() },
                    label: {
                        HStack(spacing: 5) {
                            if model.connected {
                                Image(systemName: "cellularbars")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(model.mediaLossHigh ? DeskPalette.coral : DeskPalette.emerald)
                                if let since = model.connectedSince {
                                    Text(since, style: .timer)
                                        .font(.system(size: 11.5, weight: .medium))
                                        .monospacedDigit()
                                        .foregroundStyle(DeskPalette.secondary)
                                }
                                if model.pendingFileOffer != nil {
                                    Image(systemName: "doc.on.doc")
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundStyle(DeskPalette.amber)
                                        .help("1 个文件待确认")
                                }
                            } else {
                                Circle()
                                    .fill(model.reconnecting ? DeskPalette.amber : DeskPalette.muted)
                                    .frame(width: 6, height: 6)
                                Text(sessionStatusHeadline)
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(DeskPalette.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .padding(.horizontal, 6)
                        .frame(height: 24)
                        .contentShape(Rectangle())
                    },
                    content: {
                        SessionMetricsContent { metrics }
                    }
                )

                Color.clear
                    .frame(minWidth: 20, maxWidth: .infinity, maxHeight: .infinity)
                    .background { WindowTitlebarDragArea() }

                HStack(spacing: 2) {
                    if model.viewerInPresentation {
                        presentationHandButton()
                    }
                    if model.supportsRemoteAudio {
                        FullScreenToolbarButton(
                            title: model.remoteAudioEnabled ? "关闭远端声音" : "开启远端声音",
                            symbol: model.remoteAudioStreaming ? "speaker.wave.2.fill"
                                : (model.remoteAudioEnabled ? "speaker.wave.1" : "speaker.slash"),
                            iconOnly: true
                        ) {
                            sessionAction { model.setRemoteAudioEnabled(!model.remoteAudioEnabled) }
                        }
                        .help(model.remoteAudioStatus.isEmpty ? "切换远端系统声音回传" : model.remoteAudioStatus)
                        .disabled(!model.connected)
                    }
                    FullScreenToolbarButton(
                        title: SessionToolAction.fullScreen.title(),
                        symbol: SessionToolAction.fullScreen.symbol(),
                        iconOnly: true
                    ) {
                        sessionAction { model.toggleFullScreen() }
                    }
                    FullScreenToolbarButton(
                        title: "控制中心",
                        symbol: "slider.horizontal.3",
                        selected: showOptions,
                        help: QuietDeskText.text("展开控制中心与全部功能菜单（画质、多屏、键鼠、快捷键、剪贴板、音频、文件传输与会话工具）")
                    ) {
                        model.releaseControlForLocalUI()
                        showOptions.toggle()
                    }
                    .popover(isPresented: $showOptions, arrowEdge: .bottom) {
                        SessionControlsView(
                            model: model,
                            close: { showOptions = false },
                            openTraffic: openTrafficStatistics,
                            openEffects: openSessionEffects,
                            openPortMapping: openPortMapping,
                            openFileTransfer: { models.openFileTransfer(for: model) },
                            openDisplayOverview: { openDisplayOverview(stitched: $0) },
                            endSession: endCurrentSessionAction
                        )
                    }
                    FullScreenToolbarButton(
                        title: model.viewerInPresentation ? "退出演示" : QuietDeskText.text("断开"),
                        symbol: SessionToolAction.endSession.symbol(),
                        destructive: true,
                        iconOnly: true
                    ) {
                        if model.viewerInPresentation { endCurrentSessionAction() }
                        else {
                            model.releaseControlForLocalUI()
                            showEndSessionConfirmation = true
                        }
                    }
                    .confirmationDialog(QuietDeskText.text("断开远程会话？"), isPresented: $showEndSessionConfirmation, titleVisibility: .visible) {
                        Button(QuietDeskText.text("断开连接"), role: .destructive, action: endCurrentSessionAction)
                        Button(QuietDeskText.text("取消"), role: .cancel) {}
                    }
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.leading, titlebarLeadingInset)
            .padding(.trailing, 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 36)
        .background(DeskPalette.sidebarBackground)
        .tint(DeskPalette.accent)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(QuietDeskText.text("远程会话工具栏"))
    }

    @ViewBuilder
    private var windowedDisplayTabs: some View {
        if model.supportsDisplaySwitching, !model.remoteDisplays.isEmpty {
            let displays = model.remoteDisplays
            let maxTabWidth: CGFloat = displays.count <= 1 ? 210 : (displays.count == 2 ? 168 : 138)
            ViewThatFits(in: .horizontal) {
                windowedDisplayTabsRow(displays: displays, maxTabWidth: maxTabWidth)
                ScrollView(.horizontal, showsIndicators: false) {
                    windowedDisplayTabsRow(displays: displays, maxTabWidth: maxTabWidth)
                }
                .frame(maxWidth: 460)
            }
        } else {
            WindowedDisplayTabButton(
                title: "显示屏 1",
                active: true,
                switching: false,
                openedElsewhere: false,
                maxWidth: 160,
                help: model.desktopActionUnavailableReason ?? "当前远程显示屏",
                action: {}
            )
            .contextMenu { sessionScreenAndSpacesMenuItems }
        }
    }

    private func windowedDisplayTabsRow(displays: [RemoteDisplayInfo], maxTabWidth: CGFloat) -> some View {
        HStack(alignment: .bottom, spacing: 3) {
            ForEach(Array(displays.enumerated()), id: \.element.id) { index, display in
                let active = display.id == model.remoteSelectedDisplayID
                let switching = model.displaySwitchWorking && model.pendingRemoteDisplayID == display.id
                let otherSession = models.sessionShowingDisplay(display.id, beside: model)
                let title = windowedDisplayTabTitle(for: display, index: index)
                let helpText: String = {
                    if active { return "\(display.summary)（当前显示，右键可展开多屏与空间操作）" }
                    if otherSession != nil { return "\(display.summary)（已在独立窗口显示，点按切换过去）" }
                    return "切换到 \(display.summary)"
                }()
                WindowedDisplayTabButton(
                    title: title,
                    active: active,
                    switching: switching,
                    openedElsewhere: otherSession != nil,
                    maxWidth: maxTabWidth,
                    help: helpText,
                    action: { selectOrFocusWindowedDisplay(display) }
                )
                .disabled(!model.connected || (model.displaySwitchWorking && !active && otherSession == nil))
                .contextMenu {
                    if !active {
                        Button(otherSession != nil ? "切换到该显示器的窗口" : "切换到此显示器") {
                            selectOrFocusWindowedDisplay(display)
                        }
                        .disabled(!model.connected || (model.displaySwitchWorking && otherSession == nil))
                    }
                    if model.supportsDisplayWindows, model.displayWindowLaunch != nil, displays.count > 1,
                       !active, otherSession == nil {
                        Button("在新窗口打开此显示器") {
                            models.openDisplayWindow(display.id, beside: model)
                        }
                        .disabled(!model.connected || model.displaySwitchWorking)
                    }
                    Divider()
                    Button(QuietDeskText.text("缩略图…")) { openDisplayOverview(stitched: false) }
                    Button(QuietDeskText.text("拼接观看…")) { openDisplayOverview(stitched: true) }
                    Divider()
                    Button(RemoteDesktopAction.previousSpace.title) {
                        sessionAction { model.sendDesktopAction(.previousSpace) }
                    }
                    .disabled(model.desktopActionUnavailableReason != nil)
                    Button(QuietDeskText.text("调度中心…")) {
                        sessionAction { model.sendDesktopAction(.missionControl) }
                    }
                    .disabled(model.desktopActionUnavailableReason != nil)
                    Button(RemoteDesktopAction.nextSpace.title) {
                        sessionAction { model.sendDesktopAction(.nextSpace) }
                    }
                    .disabled(model.desktopActionUnavailableReason != nil)
                }
            }
        }
        .frame(height: 36, alignment: .bottom)
    }

    private func openDisplayOverview(stitched: Bool) {
        model.setDisplayOverviewActive(true)
        stitchDisplays = stitched
        showDisplayOverview = true
    }

    private func sessionScreenAndSpacesMenu(compact: Bool = false) -> some View {
        let selectedDisplayTitle: String = {
            if model.supportsDisplaySwitching, !model.remoteDisplays.isEmpty {
                if let index = model.remoteDisplays.firstIndex(where: { $0.id == model.remoteSelectedDisplayID }) {
                    return model.remoteDisplays.count > 1 ? "屏幕 \(index + 1)" : model.remoteDisplays[index].name
                }
            }
            return "屏幕与空间"
        }()

        return Menu {
            sessionScreenAndSpacesMenuItems
        } label: {
            if compact {
                Image(systemName: "display")
                    .font(.system(size: 13, weight: .medium))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            } else {
                Label(selectedDisplayTitle, systemImage: "display")
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 135)
            }
        }
        .help(model.desktopActionUnavailableReason ?? QuietDeskText.text("切换远端显示器、桌面空间与调度中心（当前：\(selectedDisplayTitle)）"))
    }

    @ViewBuilder
    private var sessionScreenAndSpacesMenuItems: some View {
        if model.supportsDisplaySwitching, !model.remoteDisplays.isEmpty {
            Section("多屏观看") {
                Button(QuietDeskText.text("缩略图…")) { openDisplayOverview(stitched: false) }
                Button(QuietDeskText.text("拼接观看…")) { openDisplayOverview(stitched: true) }
            }
            Section("屏幕与远端空间") {
                ForEach(model.remoteDisplays) { display in
                    Button {
                        sessionAction { model.selectRemoteDisplay(display.id) }
                    } label: {
                        if display.id == model.remoteSelectedDisplayID {
                            Label(display.summary, systemImage: "checkmark")
                        } else {
                            Text(display.summary)
                        }
                    }
                    .disabled(display.id == model.remoteSelectedDisplayID || model.displaySwitchWorking
                              || !model.connected || model.displayWindowTarget != nil
                              || !models.displayAvailable(display.id, beside: model))
                }
            }
            if model.supportsDisplayWindows, model.displayWindowLaunch != nil, model.remoteDisplays.count > 1 {
                Section("在新窗口打开") {
                    ForEach(model.remoteDisplays.filter { $0.id != model.remoteSelectedDisplayID }) { display in
                        Button(display.summary) { models.openDisplayWindow(display.id, beside: model) }
                            .disabled(!model.connected || model.displaySwitchWorking
                                      || !models.displayAvailable(display.id, beside: model))
                    }
                }
            }
            Divider()
        }

        Button {
            sessionAction { model.sendDesktopAction(.previousSpace) }
        } label: {
            Label(RemoteDesktopAction.previousSpace.title, systemImage: RemoteDesktopAction.previousSpace.toolbarSymbol)
        }
        .disabled(model.desktopActionUnavailableReason != nil)

        Button {
            sessionAction { model.sendDesktopAction(.missionControl) }
        } label: {
            Label(QuietDeskText.text("调度中心…"), systemImage: RemoteDesktopAction.missionControl.toolbarSymbol)
        }
        .disabled(model.desktopActionUnavailableReason != nil)

        Button {
            sessionAction { model.sendDesktopAction(.nextSpace) }
        } label: {
            Label(RemoteDesktopAction.nextSpace.title, systemImage: RemoteDesktopAction.nextSpace.toolbarSymbol)
        }
        .disabled(model.desktopActionUnavailableReason != nil)
    }

    private var sessionClipboardMenu: some View {
        Menu {
            Section("剪贴板与截图") {
                Button {
                    sessionAction { model.pushClipboard() }
                } label: {
                    Label(QuietDeskText.text("发送本机文字"), systemImage: SessionToolAction.sendText.symbol())
                }
                .disabled(!model.connected)

                Button {
                    sessionAction { model.pullClipboard() }
                } label: {
                    Label(QuietDeskText.text("获取远端文字"), systemImage: SessionToolAction.receiveText.symbol())
                }
                .disabled(!model.connected)

                Button {
                    model.typeLocalClipboardText()
                } label: {
                    Label(QuietDeskText.text("模拟键入剪贴板"), systemImage: "keyboard.badge.ellipsis")
                }
                .disabled(model.remoteTypingUnavailableReason != nil)

                Button {
                    model.releaseControlForLocalUI()
                    showTypeTextSheet = true
                } label: {
                    Label(QuietDeskText.text("输入文字 / 密码…"), systemImage: "ellipsis.rectangle")
                }
                .disabled(model.remoteTypingUnavailableReason != nil)

                if model.remoteTypingWorking {
                    Button(role: .destructive) {
                        model.cancelRemoteTypedText()
                    } label: {
                        Label(QuietDeskText.text("停止模拟键入"), systemImage: "xmark.circle")
                    }
                }

                Divider()

                Button {
                    model.saveRemoteScreenshot()
                } label: {
                    Label(QuietDeskText.text("保存远端截图…（⌃⌘S）"), systemImage: SessionToolAction.captureFrame.symbol())
                }
                .disabled(!model.connected)

                Button {
                    model.canvas.releaseControl()
                    model.openReceivedFiles()
                } label: {
                    Label(QuietDeskText.text("打开接收文件目录"), systemImage: "folder")
                }
            }
        } label: {
            Label(QuietDeskText.text("剪贴板"), systemImage: "doc.on.clipboard")
        }
        .help(QuietDeskText.text("发送/获取剪贴板文字、模拟键入、截取远端画面（⌃⌘S）与接收文件目录"))
    }

    private var sessionInputMenu: some View {
        Menu {
            Button {
                model.cancelRemoteTypedText()
                model.releaseControlByChoice()
            } label: {
                Label(QuietDeskText.text("释放控制（⌃⌥Esc）"), systemImage: "cursorarrow")
            }

            Button {
                model.setViewerViewOnlyLock(!model.viewerViewOnlyLock)
            } label: {
                Label(
                    model.viewerViewOnlyLock ? "关闭仅观看防误触" : "仅观看防误触（锁定键鼠发送）",
                    systemImage: model.viewerViewOnlyLock ? "eye.fill" : "eye"
                )
            }

            if model.supportsRelativeMouse {
                Button {
                    // The pointer is captured by the click on the picture that follows, not by this menu item.
                    model.releaseControlByChoice()
                    model.setRelativeMouseEnabled(!model.relativeMouseEnabled)
                } label: {
                    Label(
                        model.relativeMouseEnabled ? "关闭相对鼠标视角锁定" : "开启相对鼠标 · 3D 视角",
                        systemImage: model.relativeMouseCaptured ? "scope" : "cursorarrow.motionlines"
                    )
                }
                .disabled(!model.connected || !model.effectiveViewerCanControl)
            }

            Divider()

            Button {
                model.releaseControlForLocalUI()
                showCapsSettings = true
            } label: {
                Label(QuietDeskText.text("键盘与快捷键…"), systemImage: "keyboard")
            }
        } label: {
            Label(model.relativeMouseCaptured ? QuietDeskText.text("视角已锁") : QuietDeskText.text("键鼠"), systemImage: model.relativeMouseCaptured ? "scope" : "keyboard")
        }
        .help(QuietDeskText.text("释放控制、防误触、相对鼠标与键盘设置"))
    }

    private var sessionMoreMenu: some View {
        Menu {
            Button {
                models.openFileTransfer(for: model)
            } label: {
                Label(QuietDeskText.text("打开文件传输…"), systemImage: "arrow.left.arrow.right.square")
            }
            .disabled(model.activeAccountFileTransferTarget == nil && model.selectedFileTransferRecord == nil && model.activeFileTransferDraft == nil)

            Button {
                openPortMapping()
            } label: {
                Label(QuietDeskText.text("TCP 端口映射…"), systemImage: "point.3.connected.trianglepath.dotted")
            }

            Divider()

            Button {
                openSessionEffects()
            } label: {
                Label(QuietDeskText.text("被控端隐私与安全…"), systemImage: "lock.shield")
            }

            Button {
                openTrafficStatistics()
            } label: {
                Label(QuietDeskText.text("地址历史流量…"), systemImage: "chart.bar.xaxis")
            }

        } label: {
            Label(QuietDeskText.text("更多"), systemImage: "ellipsis.circle")
        }
        .help(QuietDeskText.text("隐私安全、文件传输、端口映射与流量"))
    }

    private func sessionQualityMenu(compact: Bool = false) -> some View {
        let activePreset = model.activeVideoState.flatMap { state in
            SessionQualityPreset.allCases.first { preset in
                (preset != .designGradient || model.sessionQualityReceipt?.preset == preset)
                    && model.viewerSettings(for: preset) == state.settings
                    && (preset == .designGradient || !model.supportsHEVC444Video
                        || preset.prefersTrueColor == (model.activeVideoChroma == .yuv444))
            }
        }
        return Menu {
            ForEach(SessionQualityPreset.allCases, id: \.self) { preset in
                Button {
                    sessionAction { model.chooseViewerPreset(preset) }
                } label: {
                    if activePreset == preset {
                        Label(preset.title, systemImage: "checkmark")
                    } else {
                        Text(preset.title)
                    }
                }
            }
            Divider()
            Button("高级设置…") {
                model.releaseControlForLocalUI()
                if immersive { showFullScreenMenu = true } else { showOptions = true }
            }
        } label: {
            if compact {
                Image(systemName: "dial.medium")
                    .font(.system(size: 13, weight: .medium))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            } else {
                Label(activePreset?.title ?? "画质", systemImage: "dial.medium")
            }
        }
        .disabled(!model.viewerMayTuneVideo)
        .help("当前生效的画质预设（\(activePreset?.title ?? "画质")），或切换到另一项预设")
    }

    /// A session toolbar action that finishes at once: remote keys are released for it as before, and the
    /// keyboard returns to the picture afterwards if it had it.
    private func sessionAction(_ action: () -> Void) {
        model.releaseControlForLocalUI()
        action()
        model.resumeControlAfterLocalUI()
    }

    private var currentFullScreenToolbarEdge: FullScreenToolbarEdge {
        FullScreenToolbarEdge(rawValue: fullScreenToolbarEdgeRaw) ?? .top
    }
    private var fullScreenToolbarEdgeBinding: Binding<FullScreenToolbarEdge> {
        Binding(
            get: { currentFullScreenToolbarEdge },
            set: { fullScreenToolbarEdgeRaw = $0.rawValue }
        )
    }
    private var fullScreenToolbarBottom: CGFloat {
        (fullScreenToolbarAlwaysVisible ? 0 : FullScreenToolbarReveal.toolbarTop) + FullScreenToolbarReveal.toolbarHeight
    }
    private var fullScreenToolbarVisible: Bool {
        showFullScreenMenu || fullScreenToolbar.isVisible(pinned: fullScreenToolbarAlwaysVisible)
    }
    private var integratesCompactFullScreenMetricsInToolbar: Bool {
        FullScreenToolbarMetricsConfig.shouldIntegrateInToolbar(
            immersive: immersive,
            toolbarPinned: fullScreenToolbarAlwaysVisible,
            toolbarVisible: fullScreenToolbarVisible,
            showStatistics: model.showFullScreenStatistics,
            compactStyle: model.fullScreenStatusCompact
        )
    }
    /// The picture whose docked edge reveals the full-screen toolbar while auto-hide is enabled.
    private var fullScreenToolbarCanvas: ObjectIdentifier? {
        immersive && !fullScreenToolbarAlwaysVisible ? ObjectIdentifier(model.canvas) : nil
    }

    private var endCurrentSessionAction: () -> Void {
        {
            if isDedicatedSessionWindow {
                models.disconnectViewerSession(id: model.sessionID)
            } else if model.active || model.working || model.reconnecting {
                model.stop()
            } else if model.isFullScreen {
                model.toggleFullScreen()
            }
        }
    }

    private var remoteContent: some View {
        ZStack {
            if model.connected || immersive { Color.black } else { DeskPalette.insetBackground }
            CanvasView(canvas: model.canvas)
                .opacity(model.connected && !model.managedIdleCanvasCovered ? 1 : 0)
                .accessibilityHidden(model.managedIdleCanvasCovered)
            if model.connected && model.managedIdleLocked {
                VStack(alignment: .leading, spacing: 12) {
                    Label("组织会话已锁定", systemImage: "lock.fill")
                        .font(.headline)
                    Text("此会话超过组织设定的空闲时间。请在组织控制台重新验证以继续。")
                        .foregroundStyle(DeskPalette.secondary)
                    if let url = model.managedIdleRecoveryURL {
                        Link("打开组织控制台重新验证", destination: url)
                    } else {
                        Text("正在等待主机提供验证入口…")
                            .foregroundStyle(DeskPalette.secondary)
                    }
                }
                .padding(24)
                .frame(maxWidth: 420)
                .foregroundStyle(DeskPalette.ink)
                .background(DeskPalette.cardBackground, in: RoundedRectangle(cornerRadius: 12))
            } else if model.inputOnlyActive {
                ZStack {
                    Color.black
                    VStack(spacing: 10) {
                        Image(systemName: "keyboard")
                            .font(.system(size: 28, weight: .medium))
                        Text(QuietDeskText.text("仅键鼠控制"))
                            .font(.system(size: 18, weight: .semibold))
                        Text(QuietDeskText.text("远程画面与声音已关闭，这台 Mac 的键盘和鼠标正在直接控制对方电脑，请看对方的显示屏操作。"))
                            .font(.system(size: 13))
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(QuietDeskText.text("连按两次右 ⌘ 恢复画面，⌃⌘F 退出全屏。"))
                            .font(.caption)
                    }
                    .foregroundStyle(.white.opacity(0.55))
                    .frame(maxWidth: 420)
                }
                .ignoresSafeArea()
                .allowsHitTesting(false)
            } else if model.connected && model.sessionInputSuspended {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 10) {
                        Image(systemName: model.sessionResumingFromIdle ? "arrow.triangle.2.circlepath" : "pause.circle")
                            .font(.system(size: 18, weight: .medium))
                            .foregroundStyle(DeskPalette.secondary)
                        Text(QuietDeskText.text(model.sessionResumingFromIdle ? "正在恢复连接画面…" : "空闲暂停"))
                            .font(.system(size: 18, weight: .semibold))
                    }
                    Text(model.sessionPauseStatus.isEmpty ? "窗口离开前台已满 10 分钟，已暂停画面与自动剪贴板。" : model.sessionPauseStatus)
                        .font(.system(size: 13))
                        .foregroundStyle(DeskPalette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("加密连接保持，暂不发送键鼠；返回窗口后继续连接，首次操作不会发往旧画面。")
                        .font(.caption)
                        .foregroundStyle(DeskPalette.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    if !model.sessionPauseWorking {
                        HStack {
                            Spacer()
                            Button("恢复画面") { model.resumeSession() }
                                .buttonStyle(DeskButtonStyle(.primary))
                        }
                        .padding(.top, 4)
                    }
                }
                .padding(24)
                .frame(maxWidth: 420)
                .foregroundStyle(DeskPalette.ink)
                .background {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(DeskPalette.cardBackground)
                        .shadow(color: reduceTransparency ? .clear : .black.opacity(0.16), radius: 14, y: 6)
                }
                .overlay { RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(DeskPalette.hairline) }
            }
            if !model.connected {
                ConnectionRecoveryView(
                    reconnecting: model.reconnecting,
                    paused: model.sessionPaused,
                    wait: model.reconnectWait,
                    status: model.status,
                    now: { SessionClock.now },
                    stop: {
                        if isDedicatedSessionWindow {
                            models.disconnectViewerSession(id: model.sessionID)
                        } else {
                            model.stop()
                        }
                    },
                    returnToConnection: {
                        if isDedicatedSessionWindow {
                            models.disconnectViewerSession(id: model.sessionID)
                        } else {
                            model.toggleFullScreen()
                        }
                    },
                    connecting: model.working && !model.reconnecting,
                    failure: model.connectionFailure,
                    disconnectedActionTitle: isDedicatedSessionWindow ? QuietDeskText.text("关闭窗口") : QuietDeskText.text("返回连接"),
                    isDedicatedSessionWindow: isDedicatedSessionWindow,
                    retry: (isDedicatedSessionWindow && model.canRetryLastSessionLaunch)
                        ? { model.retryLastSessionLaunch() }
                        : nil,
                    hostUpdateStatus: model.hostUpdateReconnectStatus
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay {
            if model.controlling && !immersive { Rectangle().strokeBorder(DeskPalette.accent, lineWidth: 1).allowsHitTesting(false) }
        }
        .overlay {
            if immersive && model.showFullScreenStatistics && !integratesCompactFullScreenMetricsInToolbar {
                FullScreenStatusOverlay(
                    position: $model.fullScreenStatusPosition,
                    backgroundOpacity: model.fullScreenStatusBackgroundOpacity,
                    reduceTransparency: reduceTransparency,
                    beginDrag: { model.releaseControlForLocalUI() },
                    endDrag: { model.resumeControlAfterLocalUI() },
                    capsule: model.fullScreenStatusCompact
                ) {
                    SessionMetricsContent {
                        if model.fullScreenStatusCompact {
                            compactFullScreenMetrics
                        } else {
                            fullScreenMetrics
                        }
                    }
                }
            }
        }
        .overlay(alignment: .top) {
            VStack(spacing: 8) {
                if let notice = model.unlockNotice {
                    sessionNotice(notice, symbol: model.unlockWorking ? "lock" : "lock.open")
                }
                if !(immersive ? showFullScreenMenu : showOptions), let notice = model.desktopActionNotice {
                    sessionNotice(notice, symbol: "exclamationmark.triangle")
                }
                if !(immersive ? showFullScreenMenu : showOptions), let notice = model.remoteTypingNotice {
                    sessionNotice(notice, symbol: model.remoteTypingWorking ? "keyboard.badge.ellipsis" : "keyboard")
                }
            }
            .padding(.top, immersive ? ((fullScreenToolbarVisible && currentFullScreenToolbarEdge == .top) ? fullScreenToolbarBottom + 12 : 24) : 16)
            .allowsHitTesting(false)
        }
        .overlay(alignment: .bottomLeading) {
            VStack(alignment: .leading, spacing: 8) {
                MacSerialBridgeRequestNotice(bridge: model.viewerSerialBridge, open: model.openViewerSerialBridge)
                MacViewerPrintNotice(printer: model.viewerPDFPrint)
                MacViewerCameraStatus(camera: model.viewerCamera)
                MacRecordingStatus(tools: model.viewerSessionTools)
            }
            .padding(12)
        }
        .overlay {
            if immersive && fullScreenToolbarVisible {
                FullScreenToolbarDock(
                    pinned: fullScreenToolbarAlwaysVisible,
                    reduceTransparency: reduceTransparency,
                    edge: fullScreenToolbarEdgeBinding,
                    position: $fullScreenToolbarPosition,
                    measured: { frame in
                        fullScreenToolbar.edge = currentFullScreenToolbarEdge
                        fullScreenToolbar.position = fullScreenToolbarPosition
                        fullScreenToolbar.toolbarLength = currentFullScreenToolbarEdge.isVertical ? frame.height : frame.width
                    },
                    onDragStart: {
                        showFullScreenMenu = false
                        model.releaseControlForLocalUI()
                    }
                ) { activeEdge in
                    let isVertical = activeEdge.isVertical
                    Group {
                        if isVertical {
                            sessionScreenAndSpacesMenu(compact: true)
                                .menuIndicator(.hidden)
                                .fullScreenToolbarMenu(compact: true)
                        } else {
                            sessionScreenAndSpacesMenu(compact: false)
                                .fullScreenToolbarMenu()
                        }
                    }
                    if model.supportsLiveSettings {
                        if isVertical {
                            sessionQualityMenu(compact: true)
                                .menuIndicator(.hidden)
                                .fullScreenToolbarMenu(compact: true)
                        } else {
                            sessionQualityMenu(compact: false)
                                .fullScreenToolbarMenu()
                        }
                    }
                    if model.viewerInPresentation {
                        presentationHandButton(iconOnly: isVertical)
                    } else if model.supportsInputOnly {
                        FullScreenToolbarButton(
                            title: QuietDeskText.text("仅键鼠控制"), symbol: "keyboard",
                            selected: model.inputOnlyActive, iconOnly: isVertical,
                            help: QuietDeskText.text(model.inputOnlyActive ? "恢复远程画面"
                                : model.inputOnlyUnavailableReason ?? "关闭远程画面 · 仅键鼠控制（内网）")
                        ) {
                            model.setInputOnlyEnabled(!model.inputOnlyActive)
                        }
                        .disabled(!model.inputOnlyActive && !model.inputOnlyAvailable)
                    }
                    if model.connected, model.supportsDesktopActions, model.effectiveViewerCanControl {
                        FullScreenToolbarDivider(vertical: isVertical)
                        ForEach(RemoteDesktopAction.inlineOrder, id: \.self) { action in
                            if model.viewerPermits(action.requiredSessionPermissions) {
                                FullScreenToolbarButton(title: QuietDeskText.text(action.compactTitle),
                                                        symbol: action.toolbarSymbol, iconOnly: true) {
                                    model.sendDesktopAction(action)
                                }
                                .disabled(model.desktopActionUnavailableReason != nil)
                            }
                        }
                    }
                    if integratesCompactFullScreenMetricsInToolbar,
                       !model.connected || !model.fullScreenToolbarMetrics.columns.isEmpty {
                        FullScreenToolbarDivider(vertical: isVertical)
                        FullScreenToolbarMetricsPopoverButton(
                            config: model.fullScreenToolbarMetrics,
                            pinned: fullScreenToolbarAlwaysVisible,
                            connected: model.connected,
                            disconnectedLabel: model.sessionPaused ? "空闲暂停" : model.reconnecting ? "正在重连…" : "未连接",
                            vertical: isVertical,
                            popoverEdge: activeEdge.popoverEdge,
                            onOpen: { model.releaseControlForLocalUI() },
                            onClose: { model.resumeControlAfterLocalUI() },
                            onToggle: { model.setFullScreenToolbarMetric($0, enabled: $1) },
                            onReset: { model.resetFullScreenToolbarMetrics() }
                        ) { metric in
                            SessionMetricsContent {
                                toolbarFullScreenMetricValue(metric, vertical: isVertical)
                            }
                        }
                    }
                    FullScreenToolbarDivider(vertical: isVertical)
                    FullScreenToolbarButton(
                        title: QuietDeskText.text("控制中心"),
                        symbol: "slider.horizontal.3",
                        selected: showFullScreenMenu,
                        iconOnly: isVertical,
                        help: QuietDeskText.text("展开控制中心与全部会话设置")
                    ) {
                        model.releaseControlForLocalUI()
                        showFullScreenMenu.toggle()
                    }
                    .popover(isPresented: $showFullScreenMenu, arrowEdge: activeEdge.popoverEdge) {
                        SessionControlsView(
                            model: model,
                            close: { showFullScreenMenu = false },
                            openTraffic: openTrafficStatistics,
                            openEffects: openSessionEffects,
                            openPortMapping: openPortMapping,
                            openFileTransfer: { models.openFileTransfer(for: model) },
                            openDisplayOverview: { openDisplayOverview(stitched: $0) },
                            endSession: endCurrentSessionAction
                        )
                    }
                    FullScreenToolbarPinButton(pinned: $fullScreenToolbarAlwaysVisible)
                    FullScreenToolbarDivider(vertical: isVertical)
                    FullScreenToolbarButton(
                        title: SessionToolAction.fullScreen.title(fullScreen: true),
                        symbol: SessionToolAction.fullScreen.symbol(fullScreen: true),
                        iconOnly: isVertical
                    ) {
                        sessionAction { model.toggleFullScreen() }
                    }
                    FullScreenToolbarButton(
                        title: model.viewerInPresentation ? "退出演示" : SessionToolAction.endSession.title(),
                        symbol: SessionToolAction.endSession.symbol(),
                        destructive: true,
                        iconOnly: isVertical,
                        action: endCurrentSessionAction
                    )
                }
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.14), value: fullScreenToolbarVisible)
        .onChange(of: fullScreenToolbarEdgeRaw, initial: true) { _, _ in
            fullScreenToolbar.edge = currentFullScreenToolbarEdge
        }
        .onChange(of: fullScreenToolbarPosition, initial: true) { _, pos in
            fullScreenToolbar.position = pos
        }
        .overlay(alignment: .topTrailing) {
            if showClipboardActivity {
                clipboardActivity
                    .padding(.top, 16)
                    .padding(.trailing, (immersive && currentFullScreenToolbarEdge == .trailing && fullScreenToolbarVisible) ? 80 : 16)
            }
        }
    }

    private func sessionNotice(_ notice: String, symbol: String) -> some View {
        Label(notice, systemImage: symbol)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(DeskPalette.ink)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(DeskPalette.cardBackground)
                    .shadow(color: reduceTransparency ? .clear : .black.opacity(0.12), radius: 8, y: 3)
            }
            .overlay { RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DeskPalette.hairline) }
    }

    private var workspaceShell: some View {
        GeometryReader { geometry in
            let autoCompact = geometry.size.width < 780
            let isSidebarVisible = !sidebarCollapsed && !autoCompact
            HStack(spacing: 0) {
                if isSidebarVisible {
                    DeskWorkspaceSidebar(
                        models: models,
                        viewer: models.viewer,
                        host: models.host,
                        portMappings: models.viewer.portMappings,
                        updates: updates,
                        account: models.services.account,
                        accountBook: models.services.account.addressBook,
                        workspaceDeviceID: $workspaceDeviceID,
                        workspaceAccountDeviceID: $workspaceAccountDeviceID,
                        roleLocked: roleLocked,
                        toggleSidebar: {
                            withAnimation(.snappy(duration: 0.18)) {
                                sidebarCollapsed.toggle()
                            }
                        },
                        newConnection: {
                            models.workspaceSection = .connect
                            showNewConnection = true
                        },
                        openDevice: { id in
                            workspaceAccountDeviceID = nil
                            workspaceDeviceID = id
                            models.workspaceSection = .connect
                            openDeviceRequest = id
                        },
                        renameDevice: { recordToRename = $0 },
                        showNetwork: {
                            guard !roleLocked else { return }
                            if models.viewer.portMappings.hostApprovalPending || models.host.portMappings.hostApprovalPending {
                                networkSubTab = .hostApprovals
                                models.workspaceSection = .network
                            } else if models.workspaceSection != .benchmark {
                                models.workspaceSection = .network
                            }
                        }
                    )
                    .frame(width: min(208, max(176, geometry.size.width * 0.18)))

                    Rectangle()
                        .fill(DeskPalette.hairline)
                        .frame(width: 1)
                        .accessibilityHidden(true)
                }

                VStack(spacing: 0) {
                    workspaceTopBar(sidebarVisible: isSidebarVisible, canExpandSidebar: !autoCompact)
                    if updates.showBanner {
                        UpdateBanner(controller: updates)
                    }
                    workspacePage
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    if workspaceShowsStatus {
                        Divider()
                        statusBar
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(DeskPalette.canvasBackground)
            }
            .background(DeskPalette.canvasBackground)
        }
        .onChange(of: models.viewer.connections.map(\.id), initial: true) { _, ids in
            if !workspaceDeviceListInitialized {
                workspaceDeviceID = ids.first
                workspaceDeviceListInitialized = true
            } else if let workspaceDeviceID, !ids.contains(workspaceDeviceID) {
                self.workspaceDeviceID = nil
            }
        }
    }

    private func workspaceTopBar(sidebarVisible: Bool, canExpandSidebar: Bool) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                HStack(spacing: 8) {
                    if !sidebarVisible && canExpandSidebar {
                        Button {
                            withAnimation(.snappy(duration: 0.18)) {
                                sidebarCollapsed = false
                            }
                        } label: {
                            Image(systemName: "sidebar.left")
                                .font(.system(size: 13, weight: .medium))
                        }
                        .buttonStyle(DeskButtonStyle(.quiet))
                        .help("展开侧边栏")
                        .accessibilityLabel("展开侧边栏")
                    }
                    Text(sidebarVisible ? workspaceTitle : "QuietDesk")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(DeskPalette.ink)
                        .lineLimit(1)
                }
                .padding(.leading, 16)

                Spacer(minLength: 0)

                Menu {
                    ForEach(models.viewer.connections) { record in
                        Button(ConnectionEntryPresentation.title(record)) {
                            workspaceAccountDeviceID = nil
                            workspaceDeviceID = record.id
                            models.workspaceSection = .connect
                        }
                    }
                    if !models.viewer.connections.isEmpty { Divider() }
                    Button("全部设备") {
                        workspaceAccountDeviceID = nil
                        workspaceDeviceID = nil
                        models.workspaceSection = .connect
                    }
                    Button(QuietDeskText.text("本机共享")) { models.workspaceSection = .sharing }
                    Button("网络与线路") { models.workspaceSection = .network }
                    Button("账号") { models.workspaceSection = .account }
                    Button("设置") { models.workspaceSection = .preferences }
                } label: {
                    Label(models.workspaceSection.title, systemImage: models.workspaceSection.symbol)
                        .font(.system(size: 12, weight: .medium))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(sidebarVisible && roleLocked)
                .padding(.trailing, 16)
            }
            .frame(height: 44)
            .background(DeskPalette.cardBackground)
            Divider()
        }
    }

    private var workspaceTitle: String {
        if models.workspaceSection == .connect,
           let record = models.viewer.connections.first(where: { $0.id == workspaceDeviceID }) {
            return ConnectionEntryPresentation.title(record)
        }
        return QuietDeskText.text(models.workspaceSection.title)
    }

    private var workspaceShowsStatus: Bool {
        (models.workspaceSection == .sharing && (model.active || model.working))
            || models.viewer.working || !models.viewerSessions.isEmpty
    }

    @ViewBuilder
    private var workspacePage: some View {
        switch models.workspaceSection {
        case .connect:
            ConnectionView(
                models: models,
                model: models.viewer,
                showOptions: $showOptions,
                openCaps: {
                    models.viewer.canvas.releaseControl()
                    preferencesSubTab = .keyboard
                    models.workspaceSection = .preferences
                },
                openTraffic: openTrafficStatistics,
                openEffects: openSessionEffects,
                openBenchmark: openRouteBenchmark,
                openRelayWorkspace: {
                    networkSubTab = .relayNodes
                    models.workspaceSection = .network
                },
                openPortMappingWorkspace: { record in
                    preferredMappingDeviceID = record?.id
                    networkSubTab = .viewerMappings
                    models.workspaceSection = .network
                },
                selectedRecord: models.viewer.connections.first { $0.id == workspaceDeviceID },
                selectedAccountDeviceID: workspaceAccountDeviceID,
                selectRecord: {
                    workspaceAccountDeviceID = nil
                    workspaceDeviceID = $0.id
                },
                showNewConnection: $showNewConnection,
                openRecordRequest: $openDeviceRequest,
                fileTransferRecordRequest: $openFileTransferRequest
            )
        case .sharing:
            SharingView(
                model: models.host,
                openTraffic: openTrafficStatistics,
                openRelayWorkspace: {
                    networkSubTab = .relayNodes
                    models.workspaceSection = .network
                },
                updates: updates
            )
        case .network:
            NetworkWorkspaceView(
                viewer: models.viewer,
                host: models.host,
                portMappings: models.viewer.portMappings,
                subTab: $networkSubTab,
                preferredDeviceID: $preferredMappingDeviceID,
                openBenchmarkForRecord: { record in
                    inlineBenchmarkRecord = record
                    diagnosticsSubTab = .benchmark
                    models.workspaceSection = .benchmark
                },
                openDiagnostics: {
                    diagnosticsSubTab = $0
                    models.workspaceSection = .benchmark
                }
            )
        case .benchmark:
            DiagnosticsWorkspaceView(
                models: models,
                viewer: models.viewer,
                history: models.viewer.trafficHistory,
                subTab: $diagnosticsSubTab,
                benchmarkTargetRecord: $inlineBenchmarkRecord,
                openNetwork: {
                    networkSubTab = $0
                    models.workspaceSection = .network
                }
            )
        case .account:
            AccountView(model: models.services.account, openFileTransfer: models.openFileTransfer)
        case .preferences:
            PreferencesWorkspaceView(
                viewer: models.viewer,
                updates: updates,
                subTab: $preferencesSubTab,
                connectedSessions: ([models.viewer] + models.viewerSessions).filter { $0.connected && !$0.isRunningRouteBenchmark },
                openSession: models.focusViewerSession,
                openBenchmark: {
                    diagnosticsSubTab = .benchmark
                    models.workspaceSection = .benchmark
                },
                openTraffic: {
                    diagnosticsSubTab = .traffic
                    models.workspaceSection = .benchmark
                }
            )
        }
    }

    private func openPortMapping() {
        model.releaseControlForLocalUI()
        showOptions = false
        showFullScreenMenu = false
        if sessionLayout {
            showPortMapping = true
        } else {
            networkSubTab = model.mode == .host ? .hostApprovals : .viewerMappings
            models.workspaceSection = .network
        }
    }

    private func openTrafficStatistics() {
        model.releaseControlForLocalUI()
        showOptions = false
        showFullScreenMenu = false
        if sessionLayout {
            showTrafficStatistics = true
        } else {
            diagnosticsSubTab = .traffic
            models.workspaceSection = .benchmark
        }
    }

    private func openSessionEffects() {
        model.releaseControlForLocalUI()
        showOptions = false
        showFullScreenMenu = false
        if sessionLayout {
            showSessionEffects = true
        } else {
            preferencesSubTab = .privacy
            models.workspaceSection = .preferences
        }
    }

    private func openRouteBenchmark(_ record: ConnectionRecord? = nil) {
        guard !models.viewer.active, !models.viewer.working, routeBenchmarkRunner == nil else { return }
        model.releaseControlForLocalUI()
        showOptions = false
        showFullScreenMenu = false
        if sessionLayout {
            routeBenchmarkRunner = RouteQualityBenchmarkRunner(model: models.viewer, record: record)
        } else {
            inlineBenchmarkRecord = record
            diagnosticsSubTab = .benchmark
            models.workspaceSection = .benchmark
        }
    }

    private var statusBar: some View {
        HStack(spacing: 12) {
            if models.workspaceSection == .sharing && !sessionLayout && (model.active || model.working) {
                Circle()
                    .fill(model.active ? DeskPalette.emerald : model.working ? DeskPalette.amber : .secondary)
                    .frame(width: 6.5, height: 6.5)
                Text(model.status).lineLimit(1).textSelection(.enabled)
                Spacer(minLength: 8)
                if !model.resolution.isEmpty { statusPill(model.resolution) }
                SessionMetricsContent {
                    statusPill(model.metrics.frameRate)
                    statusPill(model.metrics.traffic)
                }
            } else if sessionLayout {
                HStack(spacing: 7) {
                    Circle()
                        .fill(model.controlling ? DeskPalette.emerald : model.reconnecting ? DeskPalette.amber : DeskPalette.muted)
                        .frame(width: 6, height: 6)
                        .accessibilityHidden(true)
                    Text(sessionStatusHeadline)
                        .fontWeight(.semibold)
                        .foregroundStyle(model.controlling ? DeskPalette.emerald : DeskPalette.ink)
                        .help(model.status)
                        .lineLimit(1)
                    if model.connected {
                        if !shortTransportLabel.isEmpty {
                            Text("·").foregroundStyle(DeskPalette.hairline)
                            Text(shortTransportLabel)
                                .foregroundStyle(DeskPalette.secondary)
                                .help(model.mediaTransportStatus)
                        }
                        SessionMetricsContent {
                            if !model.metrics.latency.isEmpty {
                                Text("·").foregroundStyle(DeskPalette.hairline)
                                Text(model.metrics.latency)
                                    .foregroundStyle(DeskPalette.secondary)
                                    .help("控制通道往返延迟（RTT）")
                            }
                            Text("·").foregroundStyle(DeskPalette.hairline)
                            Text(model.metrics.frameRate)
                                .foregroundStyle(DeskPalette.secondary)
                                .help("已解码的帧率")
                            Text("·").foregroundStyle(DeskPalette.hairline)
                            Text(model.metrics.traffic)
                                .foregroundStyle(DeskPalette.secondary)
                                .help("实时收发速率")
                            if !model.mediaLoss.isEmpty {
                                Text("·").foregroundStyle(DeskPalette.hairline)
                                Text(model.mediaLoss)
                                    .foregroundStyle(model.mediaLossHigh ? DeskPalette.coral : DeskPalette.secondary)
                                    .help("近 5 秒 UDP 视频分片丢包率")
                            }
                        }
                        if !model.resolution.isEmpty {
                            Text("·").foregroundStyle(DeskPalette.hairline)
                            Text(model.resolution.replacingOccurrences(of: " × ", with: "×"))
                                .foregroundStyle(DeskPalette.secondary)
                        }
                    }
                }
                .lineLimit(1)

                Spacer(minLength: 6)

                if model.pendingFileOffer != nil {
                    Label("1 个文件待确认", systemImage: "doc.on.doc")
                        .foregroundStyle(DeskPalette.amber)
                        .lineLimit(1)
                }
                if model.connected && model.effectiveViewerCanControl,
                   let releaseCombo = model.shortcutPreferences.combo(for: .releaseControl) {
                    Text("\(releaseCombo.displayString) 释放键鼠").fixedSize()
                }
                SessionMetricsPopover(arrowEdge: .top) { SessionMetricsContent { metrics } }
            } else {
                if models.viewer.working {
                    ProgressView().controlSize(.mini)
                    Text(models.viewer.status).lineLimit(1)
                }
                Spacer(minLength: 8)
                if !models.viewerSessions.isEmpty {
                    Button {
                        workspaceAccountDeviceID = nil
                        workspaceDeviceID = nil
                        models.workspaceSection = .connect
                    } label: {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(DeskPalette.emerald)
                                .frame(width: 6, height: 6)
                            Text("\(models.viewerSessions.count) 个活动会话")
                        }
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(DeskPalette.secondary)
                }
            }
        }
        .font(.system(size: 11))
        .monospacedDigit()
        .foregroundStyle(DeskPalette.muted)
        .padding(.horizontal, sessionLayout ? 12 : 24)
        .frame(height: sessionLayout ? 28 : 30)
        .background(sessionLayout ? DeskPalette.sidebarBackground : DeskPalette.canvasBackground)
        .help(sessionLayout ? "⌃⌥Esc 释放键鼠 · ⌃⌘F 全屏 · ⌃⌘S 远端截图 · Esc 发送到远端" : "")
    }

    private var sessionStatusHeadline: String {
        if model.relativeMouseCaptured { return "相对鼠标锁定" }
        if model.connected {
            if model.sessionInputSuspended {
                return QuietDeskText.text(model.sessionResumingFromIdle ? "正在恢复连接画面…" : "空闲暂停")
            }
            if model.controlling { return "控制中" }
            return model.effectiveViewerCanControl ? "已释放控制" : "仅观看"
        }
        if model.reconnecting {
            return controlStatus
        }
        if model.working {
            return "正在建立加密连接…"
        }
        return model.connectionFailure ?? "未连接"
    }

    private func statusPill(_ value: String) -> some View {
        Text(value)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
    }

    private var shortTransportLabel: String {
        switch model.mediaTransportStatus {
        case "UDP 视频": return "UDP"
        case "TCP 视频": return "TCP"
        case "TCP 兼容模式": return "TCP 兼容"
        case "中继 UDP 视频": return "中继 UDP"
        case "中继 TCP 视频": return "中继 TCP"
        case "中继 TCP 兼容模式": return "中继 TCP 兼容"
        case "直连 UDP 视频（中继打洞）": return "直连 UDP"
        default: return model.mediaTransportStatus
        }
    }

    @ViewBuilder
    private func toolbarFullScreenMetricValue(_ metric: FullScreenToolbarMetric, vertical: Bool = false) -> some View {
        switch metric {
        case .latency:
            Text(model.metrics.latency.isEmpty ? "— ms" : model.metrics.latency)
        case .frameRate:
            Text(model.metrics.frameRate)
        case .traffic:
            Text(model.metrics.traffic)
        case .loss:
            let label = model.mediaLoss.isEmpty ? "丢包 —" : model.mediaLoss
            if model.mediaLossHigh {
                Text(label).foregroundStyle(DeskPalette.coral)
            } else {
                Text(label)
            }
        case .duration:
            if let since = model.connectedSince {
                Text(since, style: .timer)
            } else {
                Text("—")
            }
        case .transport:
            Text(shortTransportLabel.isEmpty ? "—" : shortTransportLabel)
        case .sessionTraffic:
            if vertical {
                Text(model.metrics.sessionTraffic.isEmpty ? "—" : model.metrics.sessionTraffic)
            } else {
                Text(model.metrics.sessionTraffic.isEmpty ? "累计 —" : "累计 \(model.metrics.sessionTraffic)")
            }
        case .resolution:
            Text(model.resolution.isEmpty ? "—" : model.resolution.replacingOccurrences(of: " × ", with: "×"))
        }
    }

    @ViewBuilder
    private var compactFullScreenMetrics: some View {
        if model.connected {
            HStack(spacing: 5) {
                Circle()
                    .fill(model.controlling ? DeskPalette.emerald : DeskPalette.muted)
                    .frame(width: 6.5, height: 6.5)
                Text(model.remoteName.isEmpty ? (!model.effectiveViewerCanControl ? "仅观看" : (model.controlling ? "控制中" : "已释放")) : model.remoteName)
            }
            Text("·").foregroundStyle(DeskPalette.muted)
            Text(model.metrics.latency.isEmpty ? shortTransportLabel : model.metrics.latency)
            if !model.mediaLoss.isEmpty {
                if model.mediaLossHigh {
                    Text(model.mediaLoss).foregroundStyle(DeskPalette.coral)
                } else {
                    Text(model.mediaLoss)
                }
            }
            Text("·").foregroundStyle(DeskPalette.muted)
            Text(model.metrics.frameRate)
            if let since = model.connectedSince {
                Text("·").foregroundStyle(DeskPalette.muted)
                Text(since, style: .timer)
            }
        } else {
            Text(model.sessionPaused ? "空闲暂停" : model.reconnecting ? "正在重连…" : "未连接")
                .foregroundStyle(DeskPalette.amber)
        }
    }

    private var controlStatus: String {
        SessionControlPresentation(reconnecting: model.reconnecting, sessionPaused: model.sessionPaused,
            inputSuspended: model.sessionInputSuspended, canControl: model.canControl, controlling: model.controlling,
            localViewOnly: model.viewerViewOnlyLock).title
    }

    @ViewBuilder private var metrics: some View {
        if model.connected {
            if let since = model.connectedSince {
                Text("已连接 \(Text(since, style: .timer))").help("本次连接已持续的时间；断线自动重连后重新计时")
            }
            if !model.videoQualitySummary.isEmpty { Text(model.videoQualitySummary).help(model.videoQualityHelp) }
            LabeledContent(QuietDeskText.text("连接线路")) {
                Text(model.accountConnectionPathSummary ?? QuietDeskText.text(model.controlTransportStatus))
            }
            LabeledContent(QuietDeskText.text("视频传输")) {
                Text(model.mediaTransportStatus)
            }
            if !model.mediaLoss.isEmpty {
                Text(model.mediaLoss).help("约 5 秒内 UDP 视频分片未按时到达（需补传或最终缺失）的比例；TCP 视频由系统重传，不显示")
            }
            Text(model.metrics.latency).help("控制通道往返延迟（RTT），约每 5 秒更新；不代表画面上屏延迟")
            Text(model.metrics.frameRate).help("解码完成 FPS；静止画面细化完成后，0 fps 正常")
            Text(model.metrics.traffic).help("视频、控制和剪贴板的收发流量")
        } else { Text(model.sessionPaused ? "空闲暂停" : model.reconnecting ? "正在重连" : "未连接") }
    }

    /// The full-screen status: one value per line, without labels where the unit already says what it is.
    /// The lines take no pointer events (the whole status is a drag handle), so they carry no tooltips.
    @ViewBuilder private var fullScreenMetrics: some View {
        if model.connected {
            if let since = model.connectedSince { Text(since, style: .timer) }
            switch model.mediaTransportStatus {
            case "UDP 视频": Text("UDP")
            case "TCP 视频": Text("TCP")
            case "TCP 兼容模式": Text("TCP 兼容")
            case "中继 UDP 视频": Text("中继 UDP")
            case "中继 TCP 视频": Text("中继 TCP")
            case "中继 TCP 兼容模式": Text("中继 TCP 兼容")
            case "直连 UDP 视频（中继打洞）": Text("直连 UDP")
            default: Text(model.mediaTransportStatus)
            }
            Text(model.metrics.frameRate)
            Text(model.metrics.traffic)
            if !model.metrics.sessionTraffic.isEmpty { Text("累计 " + model.metrics.sessionTraffic) }
            Text(model.metrics.latency)
            if !model.mediaLoss.isEmpty {
                if model.mediaLossHigh { Text(model.mediaLoss).foregroundStyle(Color.red) } else { Text(model.mediaLoss) }
            }
            if !model.resolution.isEmpty { Text(model.resolution.replacingOccurrences(of: " × ", with: "×")) }
        } else {
            Text(model.sessionPaused ? "空闲暂停" : model.reconnecting ? "正在重连" : "未连接").foregroundStyle(Color.orange)
        }
    }

    private func dismissClipboardStatus() {
        dismissedClipboardStatus = model.clipboardStatus
        dismissedReceptionID = model.receivingFileID
    }

    private func dismissClipboardActivity() {
        dismissClipboardStatus()
        model.dismissReceivedFilesNotice()
    }

    private var clipboardActivity: some View {
        ClipboardActivityView(notice: model.fileTransferNotice,
                              status: showClipboardStatus ? model.clipboardStatus : nil,
                              pendingOffer: model.pendingFileOffer != nil,
                              keptFilesMessage: showKeptFilesFallback ? ClipboardSync.keptFilesNotice : nil,
                              cancelReception: model.receivingFileID.map { id in { model.cancelFileReception(id: id) } },
                              openFolder: { model.canvas.releaseControl(); model.openReceivedFiles() },
                              dismissResult: { model.dismissReceivedFilesNotice() },
                              dismissStatus: {
                                  if model.fileTransferNotice == nil { dismissClipboardActivity() }
                                  else { dismissClipboardStatus() }
                              })
            .padding(16)
            .frame(width: 336)
            .foregroundStyle(DeskPalette.ink)
            .background(DeskPalette.cardBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(DeskPalette.hairline) }
            .shadow(color: reduceTransparency ? .clear : .black.opacity(0.15), radius: 14, y: 4)
    }
}

/// Evaluate metric reads in the metric view's body, keeping its parent out of Observation tracking.
private struct SessionMetricsContent<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View { content() }
}

private struct SessionMetricsTriggerPopover<LabelView: View, Content: View>: View {
    var onOpen: (() -> Void)? = nil
    var onClose: (() -> Void)? = nil
    @ViewBuilder let label: () -> LabelView
    @ViewBuilder let content: () -> Content
    @State private var isPresented = false
    @State private var hovering = false

    var body: some View {
        Button {
            if !isPresented { onOpen?() }
            isPresented.toggle()
        } label: {
            label()
                .background(isPresented ? DeskPalette.selection : hovering ? DeskPalette.insetBackground : Color.clear,
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel(QuietDeskText.text("连接信息"))
        .help(QuietDeskText.text("查看实时连接信息与线路质量"))
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 10) {
                Label(QuietDeskText.text("连接信息"), systemImage: "info.circle")
                    .font(.system(size: 14, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Divider()
                content()
            }
            .font(.system(size: 12))
            .monospacedDigit()
            .textSelection(.enabled)
            .padding(15)
            .frame(width: 310, alignment: .leading)
            .foregroundStyle(DeskPalette.ink)
            .background(DeskPalette.cardBackground)
        }
        .onChange(of: isPresented) { _, presented in
            if !presented { onClose?() }
        }
    }
}

private struct WindowTitlebarDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> DragView { DragView() }
    func updateNSView(_ nsView: DragView, context: Context) {}

    final class DragView: NSView {
        override var mouseDownCanMoveWindow: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) {
            guard let window else { return }
            if event.clickCount == 2 {
                switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
                case "Minimize": window.miniaturize(nil)
                case "None": break
                default: window.performZoom(nil)
                }
            } else {
                window.performDrag(with: event)
            }
        }
    }
}

private struct WindowedDisplayTabButton: View {
    let title: String
    let active: Bool
    let switching: Bool
    let openedElsewhere: Bool
    let maxWidth: CGFloat
    let help: String
    let action: () -> Void
    @State private var hovering = false

    private let activeShape = UnevenRoundedRectangle(
        topLeadingRadius: 8, bottomLeadingRadius: 0,
        bottomTrailingRadius: 0, topTrailingRadius: 8,
        style: .continuous
    )
    private let inactiveShape = RoundedRectangle(cornerRadius: 7, style: .continuous)

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if switching {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.72)
                        .frame(width: 12, height: 12)
                } else {
                    Image(systemName: openedElsewhere ? "macwindow" : "display")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(active ? DeskPalette.ink : DeskPalette.secondary)
                }
                Text(title)
                    .font(.system(size: 11.5, weight: active ? .medium : .regular))
                    .foregroundStyle(active ? DeskPalette.ink : DeskPalette.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: maxWidth, alignment: .leading)
            }
            .padding(.horizontal, active ? 10 : 8)
            .frame(height: active ? 30 : 25)
            .background {
                if active {
                    activeShape.fill(DeskPalette.cardBackground)
                } else if hovering {
                    inactiveShape.fill(DeskPalette.insetBackground)
                } else {
                    inactiveShape.fill(Color.clear)
                }
            }
            .overlay {
                if active {
                    activeShape
                        .strokeBorder(DeskPalette.hairline, lineWidth: 1)
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .bottom) {
                if active {
                    Rectangle()
                        .fill(DeskPalette.cardBackground)
                        .frame(height: 1)
                        .padding(.horizontal, 1)
                        .allowsHitTesting(false)
                }
            }
            .padding(.top, active ? 6 : 5)
            .padding(.bottom, active ? 0 : 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityAddTraits(active ? [.isButton, .isSelected] : [.isButton])
    }
}

private struct SessionMetricsPopover<Content: View>: View {
    var arrowEdge: Edge = .bottom
    @ViewBuilder let content: () -> Content
    @State private var isPresented = false

    var body: some View {
        Button {
            isPresented.toggle()
        } label: {
            Image(systemName: "info.circle")
        }
        .buttonStyle(DeskButtonStyle(.quiet))
        .accessibilityLabel(QuietDeskText.text("连接信息"))
        .help(QuietDeskText.text("连接信息"))
        .popover(isPresented: $isPresented, arrowEdge: arrowEdge) {
            VStack(alignment: .leading, spacing: 10) {
                Label(QuietDeskText.text("连接信息"), systemImage: "info.circle")
                    .font(.system(size: 14, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Divider()
                content()
            }
            .font(.system(size: 12))
            .monospacedDigit()
            .textSelection(.enabled)
            .padding(15)
            .frame(width: 310, alignment: .leading)
            .foregroundStyle(DeskPalette.ink)
            .background(DeskPalette.cardBackground)
        }
    }
}

private struct DeviceSidebarStatus: ViewModifier {
    let title: String
    let session: DeskModel?

    func body(content: Content) -> some View {
        if let session {
            content.modifier(ConnectedDeviceSidebarStatus(title: title, session: session))
        } else {
            content
                .accessibilityElement(children: .combine)
                .accessibilityLabel(title)
                .accessibilityValue("未连接")
                .help("\(title)\n点按查看设备；连按两次或按 Return 连接，右键可重命名，按住拖动可调整顺序")
        }
    }
}

private struct ConnectedDeviceSidebarStatus: ViewModifier {
    let title: String
    @ObservedObject var session: DeskModel

    func body(content: Content) -> some View {
        let status = session.activeSessionSummary.statusLabel
        content
            .accessibilityElement(children: .combine)
            .accessibilityLabel(title)
            .accessibilityValue(status)
            .help("\(title)\n\(status)")
    }
}

private struct DeskWorkspaceSidebar: View {
    @ObservedObject var models: DeskModels
    @ObservedObject var viewer: DeskModel
    @ObservedObject var host: DeskModel
    @ObservedObject var portMappings: PortMappingManager
    @ObservedObject var updates: UpdateController
    @ObservedObject var account: AccountModel
    @ObservedObject var accountBook: AccountAddressBook
    @Binding var workspaceDeviceID: UUID?
    @Binding var workspaceAccountDeviceID: UUID?
    let roleLocked: Bool
    let toggleSidebar: () -> Void
    let newConnection: () -> Void
    /// Shows a device's page and connects to it, or brings its session window forward.
    let openDevice: (UUID) -> Void
    let renameDevice: (ConnectionRecord) -> Void
    let showNetwork: () -> Void
    @State private var copiedHostCode = false
    @State private var recordToRemove: ConnectionRecord?
    @State private var deviceSearch = ""
    @State private var favoritesOnly = false
    @State private var accountDevicesExpanded = true

    private var isFiltering: Bool { favoritesOnly || !deviceSearch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// The device whose page shows; none while another section does. Clicking empty space keeps it.
    private var deviceSelection: Binding<UUID?> {
        Binding(
            get: { models.workspaceSection == .connect ? workspaceDeviceID : nil },
            set: { id in
                guard let id else { return }
                workspaceAccountDeviceID = nil
                workspaceDeviceID = id
                models.workspaceSection = .connect
            }
        )
    }

    private var sharingStatus: String {
        if host.hasInboundController { return "正在被控制" }
        if host.hasIncomingControlConnection { return "正在共享画面" }
        if host.working { return "正在准备共享" }
        if host.active { return "本机共享已开启" }
        if host.fileTransferHosting { return "独立文件传输已开" }
        if host.mappingHosting { return "独立映射服务已开" }
        return "共享未开启"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                Image(systemName: "rectangle.on.rectangle")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(DeskPalette.accent)
                    .accessibilityHidden(true)
                Text("QuietDesk")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(DeskPalette.ink)
                Spacer(minLength: 0)
                Button(action: toggleSidebar) {
                    Image(systemName: "sidebar.left")
                        .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(DeskButtonStyle(.quiet, compact: true))
                .help("收起设备栏")
                .accessibilityLabel("收起设备栏")
            }
            .frame(height: 42)
            .padding(.horizontal, 12)

            VStack(spacing: 0) {
                accountDeviceTree
                if !models.arrangedConnections.isEmpty {
                    sidebarDeviceRecords
                }
            }
            .frame(maxHeight: .infinity, alignment: .top)

            VStack(spacing: 2) {
                navigationRow(.connect, selected: models.workspaceSection == .connect && workspaceDeviceID == nil && workspaceAccountDeviceID == nil) {
                    workspaceAccountDeviceID = nil
                    workspaceDeviceID = nil
                    models.workspaceSection = .connect
                }
                navigationRow(
                    .sharing,
                    accessory: host.connected ? "被控中" : (host.active ? "已开启" : nil),
                    tint: host.connected ? DeskPalette.amber : DeskPalette.emerald
                ) {
                    models.workspaceSection = .sharing
                }
                navigationRow(
                    .network,
                    selected: models.workspaceSection == .network || models.workspaceSection == .benchmark,
                    accessory: (portMappings.hostApprovalPending || host.portMappings.hostApprovalPending) ? "待确认" : nil,
                    tint: DeskPalette.amber,
                    action: showNetwork
                )
                navigationRow(.account) { models.workspaceSection = .account }
                navigationRow(
                    .preferences,
                    accessory: updates.manifest != nil || updates.manualReleaseURL != nil ? "有更新" : nil,
                    tint: DeskPalette.accent
                ) {
                    models.workspaceSection = .preferences
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 8)

            VStack(spacing: 6) {
                Rectangle().fill(DeskPalette.hairline).frame(height: 1)
                sharingMenu
            }
            .padding(.horizontal, 18)
            .padding(.top, 10)
            .padding(.bottom, 10)
        }
        .background(DeskPalette.sidebarBackground)
        .modifier(RecordRemovalAlert(record: $recordToRemove, active: true, remove: viewer.removeConnection))
    }

    @ViewBuilder
    private var accountDeviceTree: some View {
        if let snapshot = account.snapshot, [.loggedIn, .suspended].contains(snapshot.phase) {
            let peers = accountBook.sidebarPeers(snapshot.devices)
            DisclosureGroup(isExpanded: $accountDevicesExpanded) {
                if peers.isEmpty {
                    Text(QuietDeskText.text("没有在线设备"))
                        .font(.system(size: 12))
                        .foregroundStyle(DeskPalette.muted)
                        .padding(.vertical, 8)
                } else {
                    ScrollView {
                        VStack(spacing: 2) {
                            ForEach(peers) { peer in
                                let selected = models.workspaceSection == .connect && workspaceAccountDeviceID == peer.id
                                Button {
                                    workspaceDeviceID = nil
                                    workspaceAccountDeviceID = peer.id
                                    models.workspaceSection = .connect
                                } label: {
                                    HStack(spacing: 5) {
                                        Circle()
                                            .fill(peer.online ? DeskPalette.emerald : DeskPalette.muted)
                                            .frame(width: 6, height: 6)
                                            .accessibilityHidden(true)
                                        rowLabel(accountBook.title(peer), symbol: AccountDeviceSection.deviceSymbol(peer.platform), selected: selected, truncation: .middle)
                                    }
                                }
                                .buttonStyle(DeskSidebarRowStyle(selected: selected))
                                .disabled(roleLocked)
                                .help("\(accountBook.title(peer)) · \(peer.nid)")
                                .accessibilityValue(QuietDeskText.text(peer.status.title))
                                .accessibilityAddTraits(selected ? .isSelected : [])
                            }
                        }
                    }
                    .frame(maxHeight: .infinity)
                }
            } label: {
                Text(QuietDeskText.text("我的设备 · 个人空间"))
                    .font(.system(size: 11.5, weight: .semibold))
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 10)
            .onChange(of: snapshot.devices.filter { !$0.isSelf }.map(\.id), initial: true) { _, ids in
                if let workspaceAccountDeviceID, !ids.contains(workspaceAccountDeviceID) {
                    self.workspaceAccountDeviceID = nil
                }
            }
        }
    }

    @ViewBuilder
    private var sidebarDeviceRecords: some View {
        let records = ConnectionEntryPresentation.matching(
            models.arrangedConnections.filter { !favoritesOnly || $0.favorite == true },
            query: deviceSearch, relayNodeNames: viewer.relayNodeNames
        )
        HStack {
            Text("设备记录").accessibilityAddTraits(.isHeader)
            Spacer(minLength: 4)
            Button {
                favoritesOnly.toggle()
            } label: {
                Image(systemName: favoritesOnly ? "star.fill" : "star")
            }
            .buttonStyle(.borderless)
            .disabled(roleLocked)
            .accessibilityLabel(favoritesOnly ? "显示全部设备" : "只看收藏设备")
            .help(favoritesOnly ? "显示全部设备" : "只看收藏设备")
            Text(records.count.formatted())
                .monospacedDigit()
                .accessibilityLabel(Text("\(records.count) 条设备记录"))
        }
        .font(.system(size: 11.5, weight: .semibold))
        .foregroundStyle(DeskPalette.secondary)
        .padding(.horizontal, 14)
        .padding(.bottom, 6)
        DeskSearchField(placeholder: "搜索记录", text: $deviceSearch, accessibilityTitle: "搜索设备记录")
            .padding(.horizontal, 12)
            .padding(.bottom, 5)
            .disabled(roleLocked)
        if records.isEmpty {
            Text("没有匹配的设备")
                .font(.system(size: 12))
                .foregroundStyle(DeskPalette.muted)
                .padding(.horizontal, 14)
                .padding(.top, 8)
            Spacer(minLength: 0)
        } else {
            sidebarDeviceList(records)
        }
    }

    private func sidebarDeviceList(_ records: [ConnectionRecord]) -> some View {
        // A native list: arrow keys move the selection, Return or a double-click connects, a right-click
        // opens the device's menu and a drag reorders.
        List(selection: deviceSelection) {
            ForEach(records) { record in
                deviceRow(record)
                    .listRowSeparator(.hidden)
                    .moveDisabled(isFiltering)
            }
            .onMove { models.moveDevices(from: $0, to: $1) }
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
        .contentMargins(.vertical, 0, for: .scrollContent)
        .environment(\.defaultMinListRowHeight, 35)
        .contextMenu(forSelectionType: UUID.self) { ids in
            deviceMenu(ids)
        } primaryAction: { ids in
            if let id = ids.first { openDevice(id) }
        }
        .disabled(roleLocked)
    }

    /// Brings the symbols of the list's rows in line with those of the rows below it.
    private static let listRowLeading: CGFloat = 4

    // Colours follow the list: the title and symbol turn light on the highlight of a focused list.
    private func deviceRow(_ record: ConnectionRecord) -> some View {
        let session = models.existingSession(for: record)
        let title = ConnectionEntryPresentation.title(record)
        return HStack(spacing: 9) {
            Image(systemName: ConnectionEntryPresentation.deviceSymbol(record))
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .frame(width: 19)
                .accessibilityHidden(true)
            Text(title)
                .font(.system(size: 13))
                .lineLimit(1)
            if record.favorite == true {
                Image(systemName: "star.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("已收藏")
            }
            Spacer(minLength: 0)
            if let session, session.connected || session.working || session.reconnecting {
                Circle()
                    .fill(session.connected ? DeskPalette.emerald : DeskPalette.amber)
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)
            }
        }
        .padding(.leading, Self.listRowLeading)
        .frame(minHeight: 31)
        .modifier(DeviceSidebarStatus(title: title, session: session))
        .padding(.trailing, deviceSelection.wrappedValue == record.id ? 25 : 0)
        .overlay(alignment: .trailing) {
            if deviceSelection.wrappedValue == record.id {
                Menu {
                    deviceMenu([record.id])
                } label: {
                    Image(systemName: "ellipsis").frame(width: 21, height: 23)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("设备记录操作")
                .accessibilityLabel("设备记录操作")
            }
        }
    }

    @ViewBuilder
    private func deviceMenu(_ ids: Set<UUID>) -> some View {
        if let record = viewer.connections.first(where: { ids.contains($0.id) }) {
            let session = models.existingSession(for: record).flatMap { $0.active || $0.working || $0.reconnecting ? $0 : nil }
            Button(session == nil ? "连接" : "切到窗口") { openDevice(record.id) }
            Button("文件传输…") { models.openFileTransfer(record) }
            if let session {
                Button(QuietDeskText.text("断开连接"), role: .destructive) { models.disconnectViewerSession(id: session.sessionID) }
            }
            Divider()
            Button(record.favorite == true ? "取消收藏" : "收藏设备") {
                viewer.setFavorite(record.id, enabled: record.favorite != true)
            }
            Button("重命名…") { renameDevice(record) }
            Button("移除此记录…", role: .destructive) { recordToRemove = record }
                .disabled(viewer.active || viewer.working || viewer.isRunningRouteBenchmark)
        } else {
            Button("新建连接…", action: newConnection)
        }
    }

    private func navigationRow(
        _ section: DeskWorkspaceSection, selected: Bool? = nil, accessory: String? = nil,
        tint: Color = .secondary, action: @escaping () -> Void
    ) -> some View {
        let isSelected = selected ?? (models.workspaceSection == section)
        return Button(action: action) {
            HStack(alignment: .center, spacing: 5) {
                rowLabel(section.title, symbol: section.symbol, selected: isSelected)
                if let accessory {
                    Text(accessory)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(tint)
                        .fixedSize()
                }
            }
            .foregroundStyle(isSelected ? DeskPalette.accent : DeskPalette.secondary)
        }
        .buttonStyle(DeskSidebarRowStyle(selected: isSelected))
        .disabled(roleLocked && (!isSelected || (section == .connect && workspaceDeviceID != nil)))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func rowLabel(_ title: String, symbol: String, selected: Bool, truncation: Text.TruncationMode = .tail) -> some View {
        HStack(spacing: 9) {
            Image(systemName: symbol)
                .font(.system(size: 13))
                .frame(width: 19)
                .accessibilityHidden(true)
            Text(title)
                .font(.system(size: 13, weight: selected ? .semibold : .regular))
                .lineLimit(1)
                .truncationMode(truncation)
            Spacer(minLength: 0)
        }
    }

    private var sharingMenu: some View {
        Menu {
            Text(sharingStatus + " · " + String(host.hostPort))
            Button(copiedHostCode ? "已复制" : "复制配对码") {
                host.prepareHostCode()
                if host.hostCode.isEmpty {
                    models.workspaceSection = .sharing
                } else {
                    host.copyHostCode()
                    copiedHostCode = true
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(1.2))
                        copiedHostCode = false
                    }
                }
            }
            if host.hasIncomingControlConnection {
                Button(QuietDeskText.text("断开控制端"), role: .destructive) { host.disconnectController() }
            } else {
                Button(host.active || host.working ? QuietDeskText.text("停止共享") : QuietDeskText.text("开启共享")) {
                    if host.active || host.working { host.stop() }
                    else if host.needsUnattendedPassword { models.workspaceSection = .sharing }
                    else { host.startHosting() }
                }
            }
        } label: {
            HStack(spacing: 7) {
                Circle()
                    .fill(host.connected || host.working ? DeskPalette.amber
                          : host.active || host.mappingHosting || host.fileTransferHosting ? DeskPalette.emerald : DeskPalette.muted)
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)
                Text(sharingStatus)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .accessibilityHidden(true)
            }
            .font(.system(size: 11.5))
            .foregroundStyle(DeskPalette.muted)
            .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .tint(DeskPalette.muted)
        .help("共享快捷操作")
    }
}

private struct DeviceRenameSheet: View {
    let save: (String) throws -> Void
    private let initialName: String
    @Environment(\.dismiss) private var dismiss
    @FocusState private var nameFocused: Bool
    @State private var name: String
    @State private var failure: String?

    init(name: String, save: @escaping (String) throws -> Void) {
        initialName = name
        _name = State(initialValue: name)
        self.save = save
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            DeskSectionHeading(title: "重命名设备", detail: "此名称仅在本机显示。")

            VStack(alignment: .leading, spacing: 6) {
                Text("设备名称")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(DeskPalette.secondary)
                    .accessibilityHidden(true)
                TextField("设备名称", text: $name)
                    .font(.system(size: 13))
                    .focused($nameFocused)
                    .deskInputBox(focused: nameFocused)
            }

            if let failure {
                DeskCalloutBox(message: failure, symbol: "exclamationmark.circle", tone: .danger)
            }

            HStack(spacing: 10) {
                Spacer()
                Button("取消") { dismiss() }
                    .buttonStyle(DeskButtonStyle(.secondary))
                    .keyboardShortcut(.cancelAction)
                Button("保存") {
                    do {
                        try save(name)
                        dismiss()
                    } catch {
                        failure = error.localizedDescription
                    }
                }
                .buttonStyle(DeskButtonStyle(.primary))
                .keyboardShortcut(.defaultAction)
                .disabled(name == initialName)
            }
        }
        .padding(26)
        .frame(width: 420)
        .deskSurface()
        .onAppear { nameFocused = true }
    }
}

private struct DeskSidebarRowStyle: ButtonStyle {
    let selected: Bool

    func makeBody(configuration: Configuration) -> some View {
        Row(configuration: configuration, selected: selected)
    }

    private struct Row: View {
        let configuration: Configuration
        let selected: Bool
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.isFocused) private var isFocused
        @State private var hovered = false

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
            configuration.label
                .padding(.horizontal, 10)
                .frame(minHeight: 35)
                .background(fill, in: shape)
                .overlay { shape.strokeBorder(isFocused ? DeskPalette.accent : .clear, lineWidth: 2) }
                .contentShape(shape)
                .opacity(isEnabled ? 1 : 0.48)
                .onHover { hovered = $0 }
        }

        private var fill: Color {
            if selected || configuration.isPressed { return DeskPalette.selection }
            return hovered && isEnabled ? DeskPalette.subtleFill : .clear
        }
    }
}

private struct TrayView: View {
    @ObservedObject var models: DeskModels
    @ObservedObject var viewer: DeskModel
    @ObservedObject var host: DeskModel
    @ObservedObject var updates: UpdateController
    @Environment(\.openWindow) private var openWindow
    @State private var exportingLogs = false

    private var hostHeadline: String {
        if host.hasInboundController { return "本机共享 · 正在被控制" }
        if host.hasIncomingControlConnection { return "本机共享 · 正在共享画面" }
        if host.working { return "本机共享 · 正在启动" }
        if host.active { return "本机共享 · 运行中" }
        return "本机共享 · 已停止"
    }

    var body: some View {
        Button("打开主窗口") {
            models.prepareShowWindow()
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
            models.mainWindow?.deminiaturize(nil)
            models.mainWindow?.makeKeyAndOrderFront(nil)
        }
        .onAppear {
            let open = openWindow
            models.openSessionWindow = { id in
                open(id: "remote-session", value: id)
            }
        }

        let pendingFiles = host.distributionApprovals.filter { $0.respond != nil }.count
        Button(pendingFiles == 0 ? "打开文件中心…" : "文件中心 · \(pendingFiles) 个分发待批准") {
            openWindow(id: "file-center")
            NSApp.activate(ignoringOtherApps: true)
        }

        Divider()

        Text(hostHeadline)
        if host.hasIncomingControlConnection {
            Button(QuietDeskText.text("断开控制端")) { host.disconnectController() }
        }
        Button(host.active || host.working ? "停止本机共享" : "开启本机共享") {
            if host.active || host.working { host.stop() }
            else if host.needsUnattendedPassword {
                // The password is set on the sharing page, which then starts sharing.
                models.workspaceSection = .sharing
                openWindow(id: "main")
                NSApp.activate(ignoringOtherApps: true)
            } else { host.startHosting() }
        }

        if !models.viewerSessions.isEmpty {
            Divider()
            ForEach(models.activeSessionSummaries) { summary in
                let state = summary.connected ? summary.statusLabel
                    : summary.reconnecting ? "重连中"
                    : summary.working ? "连接中" : "未连接"
                Text("\(summary.title) · \(state)")
                Button("切到远控窗口") { models.focusViewerSession(id: summary.id) }
                Button("断开 \(summary.title)", role: .destructive) { models.disconnectViewerSession(id: summary.id) }
            }
            if models.viewerSessions.count > 1 {
                Button("断开全部远程连接（\(models.viewerSessions.count)）", role: .destructive) {
                    models.disconnectAllViewerSessions()
                }
            }
        } else if viewer.isControllingAnotherMac {
            Divider()
            Text("远程连接：" + viewer.status)
            Button(QuietDeskText.text("断开远程连接"), role: .destructive) { viewer.stop() }
        }

        Divider()

        if updates.enabled {
            Button(updates.menuTitle) { updates.check() }
            if updates.autoInstallDeferredBySession {
                Text("自动更新已待命（远控结束后安装）")
            }
        }

        Button(exportingLogs ? "正在导出日志…" : "导出日志…") { exportLogs() }
            .disabled(exportingLogs)

        Menu("后台与诊断偏好") {
            Button("匿名诊断报告…") { previewAnonymousDiagnostics() }
            Toggle("共享时接通电源阻止空闲睡眠", isOn: $host.preventHostSleepOnExternalPower)
            if updates.enabled {
                Toggle("自动检查更新", isOn: Binding(get: { updates.autoCheckPreference == true },
                    set: { updates.setAutomaticChecks($0) }))
                Toggle("非远程控制时自动更新", isOn: Binding(get: { updates.autoInstallPreference },
                    set: { updates.setAutomaticInstall($0) }))
            }
            Divider()
            Toggle("性能诊断", isOn: Binding(get: { viewer.performanceDiagnosticsEnabled },
                set: { models.setPerformanceDiagnosticsEnabled($0) }))
        }

        Divider()
        Button("退出 QuietDesk") { NSApp.terminate(nil) }
    }

    private func previewAnonymousDiagnostics() {
        NSApp.activate(ignoringOtherApps: true)
        let prompt = NSAlert()
        prompt.messageText = "匿名诊断报告"
        prompt.informativeText = "最近一次主控连接。未采集的字段留空，GPU 使用率为未知。已保存文件可在访达中移到废纸篓。"
        do {
            let data = try DiagnosticExportRecorder.snapshot(platform: .macOS).json()
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 440, height: 260))
            let preview = NSTextView(frame: scroll.bounds)
            preview.isEditable = false
            preview.isSelectable = false
            preview.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            preview.string = String(decoding: data, as: UTF8.self)
            scroll.documentView = preview
            scroll.hasVerticalScroller = true
            prompt.accessoryView = scroll
            prompt.addButton(withTitle: "选择保存位置…")
            prompt.addButton(withTitle: "取消")
            guard prompt.runModal() == .alertFirstButtonReturn else { return }
            let panel = NSSavePanel()
            panel.allowedContentTypes = [.json]
            panel.nameFieldStringValue = "QuietDesk-Diagnostics.json"
            guard panel.runModal() == .OK, let destination = panel.url else { return }
            try data.write(to: destination, options: .atomic)
            NSWorkspace.shared.activateFileViewerSelecting([destination])
        } catch {
            let alert = NSAlert()
            alert.messageText = "匿名诊断报告未保存"
            alert.informativeText = "请选择有写入权限且空间充足的位置后重试。"
            alert.addButton(withTitle: "关闭")
            alert.runModal()
        }
    }

    private func exportLogs() {
        viewer.canvas.releaseControl()
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSSavePanel()
        panel.title = "导出 QuietDesk 日志"
        panel.message = "导出最近的运行日志，方便排查连接、画质和剪贴板问题。日志不包含配对码或剪贴板内容。"
        panel.allowedContentTypes = [.plainText]
        panel.canCreateDirectories = true
        let date = DateFormatter()
        date.locale = Locale(identifier: "en_US_POSIX")
        date.dateFormat = "yyyyMMdd-HHmmss"
        panel.nameFieldStringValue = "QuietDesk-logs-\(date.string(from: Date())).txt"
        exportingLogs = true
        panel.begin { response in
            guard response == .OK, let destination = panel.url else { exportingLogs = false; return }
            Task { @MainActor in
                defer { exportingLogs = false }
                do {
                    models.flushPerformanceDiagnostics()
                    try await DiagnosticLog.shared.export(to: destination)
                    DiagnosticLog.shared.record(.exportCompleted)
                    NSWorkspace.shared.activateFileViewerSelecting([destination])
                } catch {
                    DiagnosticLog.shared.record(.exportFailed, state: .failed, error: error)
                    let alert = NSAlert()
                    alert.messageText = "诊断日志未导出"
                    alert.informativeText = (error as? DiagnosticLog.Failure)?.localizedDescription
                        ?? "日志导出失败，请更换保存位置并检查可用空间和文件访问权限。"
                    alert.addButton(withTitle: "知道了")
                    alert.runModal()
                }
            }
        }
    }
}

private struct WindowReader: NSViewRepresentable {
    let sessionChrome: Bool
    var immersiveFullScreen: Bool = false
    var restorable: Bool = true
    var windowTitle: String = ""
    var leadingInset: ((CGFloat) -> Void)? = nil
    let resolved: (NSWindow) -> Void
    let fullScreen: (Bool) -> Void
    var willClose: (() -> Void)? = nil
    func makeNSView(context: Context) -> Probe {
        let view = Probe()
        view.sessionChrome = sessionChrome
        view.immersiveFullScreen = immersiveFullScreen
        view.restorable = restorable
        view.windowTitle = windowTitle
        view.leadingInset = leadingInset
        view.resolved = resolved
        view.fullScreen = fullScreen
        view.willClose = willClose
        return view
    }
    func updateNSView(_ view: Probe, context: Context) {
        let propsChanged = view.sessionChrome != sessionChrome
            || view.immersiveFullScreen != immersiveFullScreen
            || view.restorable != restorable
            || view.windowTitle != windowTitle
        view.sessionChrome = sessionChrome
        view.immersiveFullScreen = immersiveFullScreen
        view.restorable = restorable
        view.windowTitle = windowTitle
        view.leadingInset = leadingInset
        view.resolved = resolved
        view.fullScreen = fullScreen
        view.willClose = willClose
        if propsChanged || view.needsChromeSync {
            view.applyWindowChrome()
            DispatchQueue.main.async { [weak view] in
                view?.applyWindowChrome()
            }
        }
    }
    final class Probe: NSView {
        var sessionChrome = false
        var immersiveFullScreen = false
        var restorable = true
        var windowTitle = ""
        var leadingInset: ((CGFloat) -> Void)?
        var resolved: ((NSWindow) -> Void)?
        var fullScreen: ((Bool) -> Void)?
        var willClose: (() -> Void)?
        private var enteringFullScreen = false
        private var observers: [NSObjectProtocol] = []

        var needsChromeSync: Bool {
            guard let window else { return false }
            if window.isRestorable != restorable { return true }
            if !windowTitle.isEmpty, window.title != windowTitle { return true }
            let inFullScreen = enteringFullScreen || window.styleMask.contains(.fullScreen)
            if inFullScreen {
                return immersiveFullScreen && (!window.styleMask.contains(.fullSizeContentView)
                    || window.titleVisibility != .hidden
                    || !window.titlebarAppearsTransparent
                    || window.titlebarSeparatorStyle != .none
                    || window.toolbar?.isVisible == true)
            }
            if sessionChrome {
                return !window.styleMask.contains(.fullSizeContentView)
                    || !window.titlebarAppearsTransparent
                    || window.titleVisibility != .hidden
                    || window.titlebarSeparatorStyle != .none
                    || !window.subtitle.isEmpty
                    || window.toolbar != nil
            }
            return window.styleMask.contains(.fullSizeContentView)
                || window.titlebarAppearsTransparent
                || window.titleVisibility != .hidden
                || window.titlebarSeparatorStyle != .none
                || window.toolbar?.isVisible == true
        }

        private func reportLeadingInset(for window: NSWindow) {
            guard sessionChrome, let zoom = window.standardWindowButton(.zoomButton) else { return }
            let frameInWindow = zoom.convert(zoom.bounds, to: nil)
            if frameInWindow.maxX.isFinite, frameInWindow.maxX > 40, frameInWindow.maxX < 140 {
                leadingInset?(max(78, ceil(frameInWindow.maxX) + 12))
            }
        }

        func applyWindowChrome() {
            guard let window else { return }
            if window.isRestorable != restorable { window.isRestorable = restorable }
            if !windowTitle.isEmpty, window.title != windowTitle { window.title = windowTitle }
            let inFullScreen = enteringFullScreen || window.styleMask.contains(.fullScreen)
            if inFullScreen {
                if immersiveFullScreen {
                    if !window.styleMask.contains(.fullSizeContentView) {
                        window.styleMask.insert(.fullSizeContentView)
                    }
                    if window.titleVisibility != .hidden { window.titleVisibility = .hidden }
                    if !window.titlebarAppearsTransparent { window.titlebarAppearsTransparent = true }
                    if window.titlebarSeparatorStyle != .none { window.titlebarSeparatorStyle = .none }
                    if window.toolbar?.isVisible == true { window.toolbar?.isVisible = false }
                    if window.backgroundColor != .black { window.backgroundColor = .black }
                }
                return
            }
            if window.backgroundColor == .black {
                window.backgroundColor = .windowBackgroundColor
            }
            if sessionChrome {
                if !window.styleMask.contains(.fullSizeContentView) {
                    window.styleMask.insert(.fullSizeContentView)
                }
                if !window.titlebarAppearsTransparent { window.titlebarAppearsTransparent = true }
                if window.titleVisibility != .hidden { window.titleVisibility = .hidden }
                if window.titlebarSeparatorStyle != .none { window.titlebarSeparatorStyle = .none }
                if !window.subtitle.isEmpty { window.subtitle = "" }
                if window.toolbar != nil {
                    window.toolbar?.isVisible = false
                    window.toolbar = nil
                }
            } else {
                // AppKit reserves the title bar above the workspace, including after a resize.
                if window.styleMask.contains(.fullSizeContentView) {
                    window.styleMask.remove(.fullSizeContentView)
                }
                if window.titlebarAppearsTransparent { window.titlebarAppearsTransparent = false }
                if window.titleVisibility != .hidden { window.titleVisibility = .hidden }
                if window.titlebarSeparatorStyle != .none { window.titlebarSeparatorStyle = .none }
                if window.toolbar?.isVisible == true { window.toolbar?.isVisible = false }
            }
            for buttonType: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
                if let button = window.standardWindowButton(buttonType) {
                    if button.isHidden { button.isHidden = false }
                    if button.superview?.isHidden == true { button.superview?.isHidden = false }
                }
            }
            reportLeadingInset(for: window)
        }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
            observers.removeAll()
            guard let window else { return }
            window.minSize = NSSize(width: 720, height: 580)
            enteringFullScreen = window.styleMask.contains(.fullScreen)
            applyWindowChrome()
            DispatchQueue.main.async { [weak self] in
                self?.applyWindowChrome()
            }
            resolved?(window)
            fullScreen?(window.styleMask.contains(.fullScreen))
            observers.append(NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if self.needsChromeSync { self.applyWindowChrome() }
                    else if let window = self.window { self.reportLeadingInset(for: window) }
                }
            })
            observers.append(NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let window = self.window else { return }
                    self.reportLeadingInset(for: window)
                }
            })
            observers.append(NotificationCenter.default.addObserver(forName: NSWindow.willEnterFullScreenNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.enteringFullScreen = true
                    self?.fullScreen?(true)
                    self?.applyWindowChrome()
                }
            })
            observers.append(NotificationCenter.default.addObserver(forName: NSWindow.didEnterFullScreenNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.enteringFullScreen = false
                    self?.fullScreen?(self?.window?.styleMask.contains(.fullScreen) == true)
                    self?.applyWindowChrome()
                }
            })
            observers.append(NotificationCenter.default.addObserver(forName: NSWindow.willExitFullScreenNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.enteringFullScreen = false
                }
            })
            observers.append(NotificationCenter.default.addObserver(forName: NSWindow.didExitFullScreenNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.enteringFullScreen = false
                    self?.fullScreen?(self?.window?.styleMask.contains(.fullScreen) == true)
                    self?.applyWindowChrome()
                }
            })
            observers.append(NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.willClose?()
                }
            })
        }
        deinit { for observer in observers { NotificationCenter.default.removeObserver(observer) } }
    }
}
