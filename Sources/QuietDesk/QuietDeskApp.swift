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
        if LoginWindowHost.prepare() { return }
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
                mainWindowVisible: models.desktop.visible || (window?.isVisible == true && window?.isMiniaturized == false),
                applicationActive: NSApp.isActive || models.desktop.focused,
                isControlling: models.hasActiveViewerSession || viewer.isRunningRouteBenchmark,
                isFullScreen: models.anyViewerFullScreen,
                hasHostConnection: host.hasIncomingControlConnection,
                isSharing: host.active || host.working || host.mappingHosting || host.fileTransferHosting,
                isHostDesktopSharing: host.active || host.working,
                isMappingHosting: host.mappingHosting,
                isFileTransferHosting: host.fileTransferHosting,
                hasActiveConnection: models.hasConnectedViewerSession || host.connected || viewer.portMappings.hasRunningMappings || host.portMappings.hasIncomingMappings || host.activeIncomingFileTransfers > 0 || models.fileTransfers.hasWindowsOrTasks,
                autoStartSharing: host.autoStartSharing,
                hasOtherPrompt: models.updatePromptBlocked || models.desktop.signingGuide.busy,
                hostConnectionID: host.currentHostConnectionID,
                isHostQualityProbeSession: host.isHostQualityProbeActive,
                isHostConnectionPreparing: host.hasIncomingControlConnection && !host.isHostUpdateCheckReady
            )
        }, mainWindow: { [weak models] in models?.preferredAlertWindow }, releaseControl: { [weak models] in models?.releaseAllViewerControls() },
            contextChanges: models.changes)
        updater.onShowWorkspace = { [weak models] in models?.desktop.showPage("updates") }
        updater.workspaceUpdateVisible = { [weak models] in
            models?.desktop.visible == true && models?.desktop.panels.page == "updates"
        }
        updater.preferredHostScreen = { [weak models] in models?.host.currentHostSharedScreen }
        updater.onPrepareHostUpdateRestart = { [weak models] version in
            await models?.host.prepareHostForUpdateRestart(targetVersion: version)
        }
        updater.onRestoreLaunchOptions = { [weak models] options in
            guard let models else { return }
            models.desktop.skipAutomaticCertificateGuide = true
            if options.minimizeWindowOnLaunch {
                models.desktop.minimize()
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
        models.onConnectionDiagnosticReport = { [weak models] report in
            models?.desktop.showPage("history") { $0.reportID = report.id }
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
        .windowResizability(.contentSize)
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(replacing: .appInfo) {
                Button("关于 QuietDesk") { models.desktop.showPage("settings") }
            }
            CommandGroup(after: .appInfo) {
                Button("设置…") { models.desktop.showPage("settings") }.keyboardShortcut(",", modifiers: .command)
                Button(models.desktop.panels.t("签名证书…", "Signing Certificate…")) { models.desktop.showSigningCertificate() }
                Button("文件中心…") { models.desktop.showPage("files") }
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
        MenuBarExtra {
            TrayView(models: models, viewer: models.viewer, host: models.host, updates: updates)
        } label: {
            SharingMenuLabel(host: models.host)
        }
    }
}

private struct FocusedViewerSessionKey: FocusedValueKey {
    typealias Value = DeskModel
}

private struct FocusedAppPickerKey: FocusedValueKey {
    typealias Value = () -> Void
}

private struct FocusedNextDisplayKey: FocusedValueKey {
    typealias Value = () -> Void
}

private extension FocusedValues {
    var nextDisplay: (() -> Void)? {
        get { self[FocusedNextDisplayKey.self] }
        set { self[FocusedNextDisplayKey.self] = newValue }
    }

    var appPicker: (() -> Void)? {
        get { self[FocusedAppPickerKey.self] }
        set { self[FocusedAppPickerKey.self] = newValue }
    }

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
            DeskView(models: models, model: session, updates: updates)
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
    @FocusedValue(\.nextDisplay) private var nextDisplay
    @FocusedValue(\.appPicker) private var appPicker

    private var activeViewer: DeskModel {
        focusedSession ?? models.preferredCommandViewer
    }

    var body: some Commands {
        CommandMenu("远程控制") {
            if let nextDisplay {
                Button(QuietDeskText.text("切换下一个屏幕"), action: nextDisplay)
                    .keyboardShortcut("n", modifiers: [.option, .command])
            }
            if let appPicker {
                Button(QuietDeskText.text("切换远程应用或窗口…"), action: appPicker)
            }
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
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var models: DeskModels?
    private var activationPermissions: Task<Void, Never>?
    weak var updates: UpdateController?
    private(set) var launchedAtLogin = false
    private let quitHandler = SystemQuitHandler()

    func applicationWillFinishLaunching(_ notification: Notification) {
        launchedAtLogin = NSAppleEventManager.shared().currentAppleEvent?
            .paramDescriptor(forKeyword: AEKeyword(keyAELaunchedAsLogInItem))?.booleanValue == true
        if LoginWindowHost.active { NSApp.setActivationPolicy(.prohibited) }
        quitHandler.install()
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // The login window process hides every window and must keep running without one.
        if LoginWindowHost.active { return false }
        guard let models else { return true }
        let host = models.host
        return !(models.desktop.visible || models.hasActiveViewerSession || host.active || host.working || host.autoStartSharing || host.mappingHosting
                  || host.fileTransferHosting || models.fileTransfers.hasWindowsOrTasks || host.portMappings.hasRunningMappings)
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        launchedAtLogin = launchedAtLogin || NSAppleEventManager.shared().currentAppleEvent?
            .paramDescriptor(forKeyword: AEKeyword(keyAELaunchedAsLogInItem))?.booleanValue == true
        if launchedAtLogin { models?.desktop.skipAutomaticCertificateGuide = true }
        models?.initialLaunch(atLogin: launchedAtLogin)
        if LoginWindowHost.active {
            if let models { LoginWindowHost.start(models) }
            return
        }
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
        models?.services.account.setForeground(models?.desktop.focused == true)
        for model in models?.all ?? [] {
            model.refreshClipboardFocus()
            model.sessionAttentionChanged()
        }
        updates?.tick()
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        models?.desktop.show()
        return false
    }
    func applicationWillTerminate(_ notification: Notification) {
        models?.desktop.shutdown()
        updates?.shutdown()
        models?.onConnectionDiagnosticReport = nil
        models?.stopAll()
        DiagnosticLog.shared.record(.applicationStopped)
        DiagnosticLog.shared.flush()
    }
}

/// SwiftUI owns the session scene and the system sheet parent. The anchor
/// never draws a second workspace, including during the child handshake.
private struct DeskRootView: View {
    @ObservedObject var models: DeskModels
    @ObservedObject var updates: UpdateController
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        WorkspaceAnchor(models: models)
            .frame(width: 464, height: 1)
            .onAppear {
                let open = openWindow
                models.openSessionWindow = { id in open(id: "remote-session", value: id) }
                models.openFileTransferWindow = { [weak models] id in models?.desktop.showFiles(id) }
                models.requestFileTransferCredentials = { [weak models] id in
                    models?.desktop.showPage("devices") { $0.selectedDevice = "s:" + id.uuidString }
                }
                models.desktop.attach(models, updates: updates)
            }
            .onChange(of: models.fileTransferError) { _, error in
                guard let error else { return }
                models.fileTransferError = nil
                models.desktop.showPage("files") { $0.problem = error }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.willBeginSheetNotification)) { notification in
                guard let window = notification.object as? NSWindow, window === models.mainWindow, !LoginWindowHost.active else { return }
                NSApp.activate(ignoringOtherApps: true)
                window.ignoresMouseEvents = false
                window.makeKeyAndOrderFront(nil)
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndSheetNotification)) { notification in
                guard let window = notification.object as? NSWindow, window === models.mainWindow else { return }
                DispatchQueue.main.async {
                    guard window.attachedSheet == nil else { return }
                    window.ignoresMouseEvents = true
                    if models.desktop.visible { window.orderOut(nil); models.desktop.show() }
                    else { models.desktop.presentAfterLaunch() }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
                DispatchQueue.main.async { models.desktop.presentAfterLaunch() }
            }
    }
}

private struct WorkspaceAnchor: NSViewRepresentable {
    let models: DeskModels
    func makeNSView(context: Context) -> Anchor {
        let view = Anchor()
        view.models = models
        return view
    }
    func updateNSView(_ view: Anchor, context: Context) {}
    final class Anchor: NSView {
        weak var models: DeskModels?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, let models else { return }
            window.isRestorable = false
            window.isExcludedFromWindowsMenu = true
            window.ignoresMouseEvents = true
            window.isOpaque = false
            window.backgroundColor = .clear
            window.hasShadow = false
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                window.standardWindowButton(kind)?.isHidden = true
            }
            models.attachWindow(window)
            DispatchQueue.main.async { [weak models] in models?.desktop.presentAfterLaunch() }
        }
    }
}

struct DeskView: View {
    @ObservedObject var models: DeskModels
    @ObservedObject var model: DeskModel
    @ObservedObject var updates: UpdateController
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var showSecurityPopover = false
    @State private var routeExpanded = false
    @State private var displayMenu = SessionMenuAnchor()
    @State private var controlsPresented = false
    @State private var drawerOpen = false
    @State private var drawerTab = SessionDrawerTab.collaboration
    @State private var contentWidth: CGFloat = 900
    @State private var trackingMenu: SessionMenuAnchor?
    @State private var showEndSessionConfirmation = false
    @StateObject private var fullScreenToolbar = FullScreenToolbarController()
    @AppStorage("fullScreenToolbarAlwaysVisible") private var fullScreenToolbarAlwaysVisible = true
    @AppStorage("fullScreenToolbarEdge") private var fullScreenToolbarEdgeRaw = FullScreenToolbarEdge.top.rawValue
    @AppStorage("fullScreenToolbarPosition") private var fullScreenToolbarPosition = 0.5
    @AppStorage("sessionFloatingStatusHUD") private var showRouteDetails = true
    @State private var showDisplayOverview = false
    @State private var showRemoteApplications = false
    @State private var stitchDisplays = false
    @State private var composingText = false
    @State private var localCompositionEpoch: UUID?
    @State private var dismissedClipboardStatus = ""
    @State private var dismissedReceptionID: UUID?
    @State private var dismissedShortcutPermission: PermissionGuide.Kind?
    @State private var clipboardNoticeRevision: UInt64 = 0
    @State private var titlebarLeadingInset: CGFloat = 78

    private var immersive: Bool { model.isFullScreen }
    private var independentWindow: Bool { model.connected && model.viewerApplications.selection?.windowTitle != nil }
    private var showsSessionBars: Bool { !immersive && !independentWindow }
    private var remoteTitle: String {
        if let app = model.viewerApplications.selection { return "\(app.name) · \(model.sessionWindowTitle)" }
        guard let id = model.displayWindowTarget,
              let display = model.remoteDisplays.first(where: { $0.id == id }) else { return model.sessionWindowTitle }
        return "\(model.sessionWindowTitle) · \(display.name)"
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

    private var sessionSurface: some View {
        VStack(spacing: 0) {
            if showsSessionBars || independentWindow {
                toolbar(edge: .bottom, vertical: false, inWindow: true)
                    .padding(.leading, independentWindow ? 6 : titlebarLeadingInset)
                    .padding(.trailing, 6)
                    .frame(height: 36)
                    .background(DeskPalette.toolbarBackground)
            }
            if updates.showBanner && showsSessionBars { UpdateBanner(controller: updates) }
            sessionBody
        }
        .background(immersive ? Color.black : DeskPalette.canvasBackground)
        .tint(DeskPalette.accent)
        .background(
            WindowReader(
                sessionChrome: !immersive,
                independentWindow: independentWindow,
                immersiveFullScreen: true,
                restorable: false,
                windowTitle: remoteTitle,
                leadingInset: { inset in
                    if abs(titlebarLeadingInset - inset) > 0.5 {
                        titlebarLeadingInset = inset
                    }
                },
                resolved: { window in
                    window.tabbingIdentifier = "QuietDesk.ViewerSession"
                    model.attachWindow(window)
                    model.fitSessionWindowToPicture(window)
                },
                fullScreen: { model.isFullScreen = $0 },
                willClose: { models.windowDidCloseForSession(id: model.sessionID) }
            )
            .frame(width: 0, height: 0)
        )
        .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { contentWidth = $0 }
        .focusedSceneValue(\.viewerSession, model)
        .focusedSceneValue(\.appPicker, pickerAction)
        .focusedSceneValue(\.nextDisplay, !independentWindow && model.supportsDisplaySwitching
                           && model.remoteDisplays.count > 1 ? switchToNextRemoteDisplay : nil)
        .frame(minWidth: independentWindow ? 320 : 700, minHeight: independentWindow ? 200 : 560)
        .onChange(of: independentWindow) { _, _ in model.refitAfterWindowModeChange() }
        .ignoresSafeArea(.all, edges: immersive ? .all : .top)
    }

    private var pickerAction: (() -> Void)? {
        guard model.viewerApplications.available else { return nil }
        return { openRemoteApplications() }
    }

    private var localUIPresented: Bool {
        drawerOpen || controlsPresented || routeExpanded || showSecurityPopover || showDisplayOverview || showEndSessionConfirmation
    }

    var body: some View {
        sessionSurface
        .onChange(of: model.connected && model.viewerApplications.needsSelection && model.viewerApplications.available,
                  initial: true) { _, required in
            if required { openRemoteApplications() }
        }
        .alert("QuietDesk", isPresented: Binding(get: { model.error != nil },
            set: { if !$0 { model.error = nil } })) {
            Button("知道了", role: .cancel) { model.error = nil }
        } message: { Text(model.error ?? "") }
        .onChange(of: model.connectedSince) { _, _ in
            trackingMenu?.cancel()
            closePopovers()
            if !model.connected { resetDrawer() }
            closeOverview()
        }
        .onChange(of: model.viewerInPresentation) { _, _ in
            trackingMenu?.cancel()
            closePopovers()
            resetDrawer()
        }
        .onChange(of: immersive) { _, _ in
            trackingMenu?.cancel()
            closePopovers()
        }
        .onReceive(NotificationCenter.default.publisher(for: SystemQuitHandler.dismissSheets)) { _ in
            trackingMenu?.cancel()
            closePopovers()
            resetDrawer()
            closeOverview()
        }
        .onChange(of: model.pendingFileOffer?.id) { _, request in
            guard request != nil, !localUIPresented, !model.viewerApplications.applicationOnly,
                  !model.viewerInPresentation else { return }
            openDrawer(.files)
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
        .onChange(of: model.controlling) { _, controlling in
            if controlling { closePopovers() }
        }
        .onChange(of: fullScreenToolbarCanvas, initial: true) { _, canvas in
            if canvas != nil { fullScreenToolbar.start(canvas: model.canvas) } else { fullScreenToolbar.stop() }
        }
        .onChange(of: localUIPresented) { _, presented in
            updates.interfacePromptVisible = presented
            if !presented { model.resumeControlAfterLocalUI() }
        }
        .onDisappear {
            trackingMenu?.cancel()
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

    private var sessionBody: some View {
        let width = min(contentWidth, showRemoteApplications || composingText ? 420 : 362)
        let covered = drawerOpen && contentWidth - width < 275
        return ZStack(alignment: .trailing) {
            remoteContent
                .padding(.trailing, drawerOpen && !covered ? width : 0)
                .allowsHitTesting(!covered && !showRemoteApplications && !composingText && !showDisplayOverview)
                .accessibilityHidden(covered || showDisplayOverview)
            if showDisplayOverview {
                ScrollView {
                    DisplayOverview(models: models, source: model, stitched: $stitchDisplays, close: closeOverview)
                        .frame(maxWidth: .infinity)
                }
                .background(DeskPalette.canvasBackground)
            }
            if drawerOpen {
                drawerContent
                    .frame(width: width)
                    .frame(maxHeight: .infinity, alignment: .top)
                    .background(DeskPalette.sidebarBackground)
                    .overlay(alignment: .leading) { Divider() }
                    .contentShape(Rectangle())
                    .onTapGesture { }
                    .id(model.connectedSince)
            }
        }
    }

    @ViewBuilder private var drawerContent: some View {
        if showRemoteApplications {
            RemoteApplicationPicker(viewer: model.viewerApplications, close: closeDrawer)
        } else if composingText {
            ScrollView {
                SessionTextComposer(model: model, applicationEpoch: localCompositionEpoch, done: closeDrawer)
            }
        } else {
            SessionToolDrawer(model: model, tab: $drawerTab, close: closeDrawer,
                              openApps: openRemoteApplications, typeText: composeLocally, openMapping: openPortMapping,
                              openFiles: { models.openFileTransfer(for: model) }) {
                if showClipboardActivity { clipboardActivity }
            }
        }
    }

    private func closePopovers() {
        controlsPresented = false
        showSecurityPopover = false
        routeExpanded = false
        showEndSessionConfirmation = false
    }

    private func resetDrawer() {
        composingText = false
        localCompositionEpoch = nil
        showRemoteApplications = false
        drawerOpen = false
    }

    private func closeDrawer() {
        guard !showRemoteApplications || !model.viewerApplications.switching else { return }
        let end = showRemoteApplications && model.connected && model.viewerApplications.needsSelection
        if !showRemoteApplications && !composingText, drawerTab == .files, let offer = model.pendingFileOffer {
            model.respondToViewerFileOffer(offer, accept: false)
        }
        resetDrawer()
        if end { endCurrentSessionAction() }
    }

    private func openDrawer(_ tab: SessionDrawerTab) {
        if model.viewerApplications.needsSelection { openRemoteApplications(); return }
        guard !model.viewerApplications.switching else { return }
        model.releaseControlForLocalUI()
        closeOverview()
        closePopovers()
        resetDrawer()
        drawerTab = tab
        drawerOpen = true
    }

    private func toolbar(edge: Edge, vertical: Bool, inWindow: Bool) -> some View {
        let compact = contentWidth < 860 || (!inWindow && drawerOpen && contentWidth < 1220)
        let tiny = independentWindow && contentWidth < 520
        let narrowDock = !inWindow && !vertical && contentWidth - (drawerOpen ? 362 : 0) < 680
        let axis = vertical ? AnyLayout(VStackLayout(spacing: 2)) : AnyLayout(HStackLayout(spacing: 2))
        return SessionToolbar(vertical: vertical, draggable: inWindow) {
            axis {
                SessionDeviceButton(
                    name: model.remoteName.isEmpty ? QuietDeskText.text("远程桌面") : model.remoteName,
                    protection: model.sessionProtection, status: sessionStatusHeadline,
                    vertical: vertical, compact: independentWindow || contentWidth < 680 || narrowDock,
                    edge: edge, presented: $showSecurityPopover, release: model.releaseControlForLocalUI
                ) {
                    SessionSecurityPopover(model: model) {
                        showSecurityPopover = false
                        openSessionEffects()
                    }
                }
                if independentWindow, let app = model.viewerApplications.selection {
                    ApplicationWindowControls(selection: app, busy: model.viewerApplications.busy,
                                              mayControl: model.viewerApplications.mayLaunch,
                                              canSwitch: model.viewerApplications.available && !model.inputOnlyActive,
                                              switchApplication: openRemoteApplications)
                }
            }
        } screens: {
            if !model.viewerApplications.scoped, model.supportsDisplaySwitching, model.remoteDisplays.count > 1 {
                axis {
                    SessionDisplayTabs(
                        displays: model.remoteDisplays, selected: model.remoteSelectedDisplayID, pending: model.pendingRemoteDisplayID,
                        opened: Set(model.remoteDisplays.compactMap { models.sessionShowingDisplay($0.id, beside: model) != nil ? $0.id : nil }),
                        busy: model.displaySwitchWorking, vertical: vertical, compact: compact,
                        select: selectOrFocusWindowedDisplay)
                    FullScreenToolbarButton(title: QuietDeskText.text("多屏观看"), symbol: "chevron.down", iconOnly: true) {
                        openSessionMenu(at: displayMenu, toward: edge, build: displayOptions)
                    }
                    .background { SessionMenuAnchor.Background(anchor: displayMenu).allowsHitTesting(false) }
                }.fixedSize()
            }
        } route: {
            routeButton(edge: edge, vertical: vertical, collapsed: tiny || narrowDock)
                .frame(maxWidth: vertical ? 66 : tiny || narrowDock ? 85 : compact ? 242 : 330)
        } controls: {
            axis {
                if model.viewerInPresentation { presentationHandButton(iconOnly: true) }
                if model.supportsRemoteAudio && !tiny && !narrowDock {
                    FullScreenToolbarButton(
                        title: QuietDeskText.text(model.remoteAudioEnabled ? "关闭远端声音" : "开启远端声音"),
                        symbol: SessionProtection.playbackSymbol(enabled: model.remoteAudioEnabled, streaming: model.remoteAudioStreaming),
                        selected: model.remoteAudioStreaming, iconOnly: true,
                        help: QuietDeskText.text(model.remoteAudioStatus.isEmpty ? "播放远端系统声音" : model.remoteAudioStatus)
                    ) { sessionAction { model.setRemoteAudioEnabled(!model.remoteAudioEnabled) } }
                    .disabled(!model.connected)
                }
                FullScreenToolbarButton(title: QuietDeskText.text("声音与控制"),
                                        symbol: model.viewOnlyReason == nil ? "slider.horizontal.3" : "eye",
                                        selected: controlsPresented || model.viewOnlyReason != nil, iconOnly: true,
                                        help: model.viewOnlyReason?.title ?? QuietDeskText.text("声音与控制")) {
                    model.releaseControlForLocalUI()
                    controlsPresented.toggle()
                }
                .accessibilityIdentifier("session.controls")
                .popover(isPresented: $controlsPresented, arrowEdge: edge) {
                    SessionControlCard(model: model, openShortcuts: { openWorkspace("settings") },
                                       close: { controlsPresented = false })
                }
                if immersive && !independentWindow {
                    FullScreenToolbarPinButton(pinned: $fullScreenToolbarAlwaysVisible)
                }
            }
        } tools: {
            SessionEndControls(vertical: vertical, open: drawerOpen, presentation: model.viewerInPresentation,
                               attention: model.pendingFileOffer != nil, toggle: {
                if drawerOpen { closeDrawer() } else { openDrawer(drawerTab) }
            }, disconnect: {
                if model.viewerInPresentation { endCurrentSessionAction() }
                else { requestDisconnect() }
            })
            .confirmationDialog(QuietDeskText.text("断开远程会话？"), isPresented: $showEndSessionConfirmation, titleVisibility: .visible) {
                disconnectActions
            }
        }
    }

    private func displayOptions() -> SessionMenu {
        let menu = SessionMenu()
        if model.supportsDisplayWindows, model.displayWindowLaunch != nil {
            let other = menu.group(QuietDeskText.text("在新窗口打开"), "plus.rectangle")
            for display in model.remoteDisplays where display.id != model.remoteSelectedDisplayID {
                other.add(display.summary, enabled: model.connected && !model.displaySwitchWorking && models.displayAvailable(display.id, beside: model)) {
                    guard model.connected, models.displayAvailable(display.id, beside: model) else { return }
                    models.openDisplayWindow(display.id, beside: model)
                }
            }
            menu.divider()
        }
        menu.add(QuietDeskText.text("多屏缩略图…"), "square.grid.2x2") { openDisplayOverview(stitched: false) }
        menu.add(QuietDeskText.text("多屏拼接观看…"), "rectangle.split.2x1") { openDisplayOverview(stitched: true) }
        return menu
    }

    private func openSessionMenu(at anchor: SessionMenuAnchor, toward edge: Edge, build: () -> SessionMenu) {
        guard trackingMenu == nil else { return }
        trackingMenu = anchor
        model.releaseControlForLocalUI()
        defer {
            trackingMenu = nil
            if !localUIPresented { model.resumeControlAfterLocalUI() }
        }
        anchor.popUp(build().menu, toward: edge)
    }

    private func switchToNextRemoteDisplay() {
        let displays = model.remoteDisplays
        guard displays.count > 1 else { return }
        if let currentIndex = displays.firstIndex(where: { $0.id == model.remoteSelectedDisplayID }) {
            let next = displays[(currentIndex + 1) % displays.count]
            selectOrFocusWindowedDisplay(next)
        } else if let first = displays.first {
            selectOrFocusWindowedDisplay(first)
        }
    }

    private func composeLocally() {
        guard model.connected && model.effectiveViewerCanControl && model.remoteTypingUnavailableReason == nil else { return }
        model.releaseControlForLocalUI()
        localCompositionEpoch = model.viewerApplications.selection?.epoch
        composingText = true
        drawerOpen = true
    }

    private func openRemoteApplications() {
        guard model.viewerApplications.available, !model.viewerApplications.busy else { return }
        model.releaseControlForLocalUI()
        closeOverview()
        closePopovers()
        resetDrawer()
        drawerTab = .devices
        drawerOpen = true
        showRemoteApplications = true
    }

    private func requestDisconnect() {
        model.releaseControlForLocalUI()
        showEndSessionConfirmation = true
    }

    @ViewBuilder private var disconnectActions: some View {
        Button(QuietDeskText.text("断开连接"), role: .destructive, action: endCurrentSessionAction)
        Button(QuietDeskText.text("取消"), role: .cancel) {}
    }

    private func openDisplayOverview(stitched: Bool) {
        guard model.connected, !model.viewerApplications.scoped, model.remoteDisplays.count > 1 else { return }
        resetDrawer()
        model.releaseControlForLocalUI()
        model.setDisplayOverviewActive(true)
        stitchDisplays = stitched
        showDisplayOverview = true
    }

    private func closeOverview() {
        guard showDisplayOverview else { return }
        showDisplayOverview = false
        model.setDisplayOverviewActive(false)
    }

    /// A session toolbar action that finishes at once: remote keys are released for it as before, and the
    /// keyboard returns to the picture afterwards if it had it.
    private func sessionAction(_ action: () -> Void) {
        model.releaseControlForLocalUI()
        action()
        if !localUIPresented { model.resumeControlAfterLocalUI() }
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
        trackingMenu != nil || localUIPresented
            || fullScreenToolbar.isVisible(pinned: fullScreenToolbarAlwaysVisible)
    }
    /// The picture whose docked edge reveals the full-screen toolbar while auto-hide is enabled.
    private var fullScreenToolbarCanvas: ObjectIdentifier? {
        immersive && !independentWindow && !fullScreenToolbarAlwaysVisible ? ObjectIdentifier(model.canvas) : nil
    }

    private var endCurrentSessionAction: () -> Void {
        { models.disconnectViewerSession(id: model.sessionID) }
    }

    private var sessionPicture: some View {
        ZStack {
            if model.connected || immersive { Color.black } else { DeskPalette.insetBackground }
            CanvasView(canvas: model.canvas)
                .opacity(model.connected ? 1 : 0)
            if model.inputOnlyActive {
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
            } else if model.connected && model.firstFrameWaitVisible {
                VStack(spacing: 12) {
                    ProgressView().controlSize(.small)
                    Text(QuietDeskText.text("正在等待远端首帧…")).font(.headline)
                    Text(QuietDeskText.text("连接已加密，画面就绪前不会发送键鼠操作。"))
                        .font(.callout).multilineTextAlignment(.center)
                    Button(QuietDeskText.text("取消"), action: endCurrentSessionAction)
                        .buttonStyle(DeskButtonStyle(.secondary))
                }
                .padding(24)
                .frame(maxWidth: 400)
                .foregroundStyle(DeskPalette.ink)
                .background(DeskPalette.cardBackground, in: RoundedRectangle(cornerRadius: 12))
            } else if model.connected && model.sessionInputSuspended {
                let pause = model.sessionPausePresentation
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 10) {
                        Image(systemName: model.sessionResumingFromIdle ? "arrow.triangle.2.circlepath" : "pause.circle")
                            .font(.system(size: 18, weight: .medium))
                            .foregroundStyle(DeskPalette.secondary)
                        Text(QuietDeskText.text(pause.title))
                            .font(.system(size: 18, weight: .semibold))
                    }
                    Text(pause.detail)
                        .font(.system(size: 13))
                        .foregroundStyle(DeskPalette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if model.viewerMayViewVideo {
                        Text("加密连接保持，暂不发送键鼠；返回窗口后继续连接，首次操作不会发往旧画面。")
                            .font(.caption)
                            .foregroundStyle(DeskPalette.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if pause.canResume {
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
                    stop: endCurrentSessionAction,
                    returnToConnection: endCurrentSessionAction,
                    connecting: model.working && !model.reconnecting,
                    failure: model.connectionFailure,
                    disconnectedActionTitle: QuietDeskText.text("关闭窗口"),
                    isDedicatedSessionWindow: true,
                    retry: model.canRetryLastSessionLaunch
                        ? { model.retryLastSessionLaunch() }
                        : nil,
                    reverifyID: model.canReverifyID ? { model.reverifyID() } : nil,
                    hostUpdateStatus: model.hostUpdateReconnectStatus
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // The canvas stays mounted while local controls change. Notifications
    // share one lane; a short-lived message never resizes the remote image.
    private var remoteContent: some View {
        ZStack {
            sessionPicture
            if model.controlling && showsSessionBars {
                Rectangle().strokeBorder(DeskPalette.accent, lineWidth: 1).allowsHitTesting(false)
            }
            if !independentWindow && FullScreenToolbarMetricsConfig.showsPinnedCard(
                immersive: immersive, connected: model.connected, pin: model.showFullScreenStatistics, expanded: routeExpanded) {
                FullScreenStatusOverlay(
                    position: $model.fullScreenStatusPosition,
                    backgroundOpacity: model.fullScreenStatusBackgroundOpacity,
                    reduceTransparency: reduceTransparency,
                    beginDrag: { model.releaseControlForLocalUI() },
                    endDrag: { if !localUIPresented { model.resumeControlAfterLocalUI() } },
                    capsule: model.fullScreenStatusCompact, card: true
                ) { metrics(pinned: true) }
            }
            VStack(spacing: 6) {
                currentNotice
                    .lineLimit(3)
                    .allowsHitTesting(false)
                Spacer(minLength: 0)
                inputCandidates
                SessionActivityStrip(model: model, readingChat: drawerOpen && drawerTab == .collaboration && !showRemoteApplications,
                                     fileActivity: fileActivityLabel, open: openDrawer)
            }
            .padding(shelfInsets)
            .onChange(of: model.connectedSince) { dismissedShortcutPermission = nil }
            .onChange(of: model.missingShortcutPermission) { dismissedShortcutPermission = nil }
            if immersive && !independentWindow && fullScreenToolbarVisible {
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
                        closePopovers()
                        model.releaseControlForLocalUI()
                    }
                ) { activeEdge in
                    toolbar(edge: activeEdge.popoverEdge, vertical: activeEdge.isVertical, inWindow: false)
                }
                .transition(.opacity)
            }
        }
        .alert(QuietDeskText.text("远端电脑已锁屏"), isPresented: $model.unlockOffered) {
            Button(QuietDeskText.text("取消"), role: .cancel) {}
            Button(QuietDeskText.text("解锁")) { model.unlockNow() }
        } message: {
            Text(QuietDeskText.text("是否使用保存的锁屏密码解锁？"))
        }
        .animation(.easeOut(duration: 0.14), value: fullScreenToolbarVisible)
        .onChange(of: fullScreenToolbarEdgeRaw, initial: true) { _, _ in
            fullScreenToolbar.edge = currentFullScreenToolbarEdge
        }
        .onChange(of: fullScreenToolbarPosition, initial: true) { _, pos in
            fullScreenToolbar.position = pos
        }
    }

    private var shelfInsets: EdgeInsets {
        let visible = immersive && !independentWindow && fullScreenToolbarVisible
        let edge = currentFullScreenToolbarEdge
        return EdgeInsets(
            top: visible && edge == .top ? fullScreenToolbarBottom + 10 : 10,
            leading: visible && edge == .leading ? 90 : 10,
            bottom: visible && edge == .bottom ? fullScreenToolbarBottom + 10 : 10,
            trailing: visible && edge == .trailing ? 90 : 10
        )
    }

    @ViewBuilder private var currentNotice: some View {
        if let notice = model.unlockNotice {
            sessionNotice(notice, symbol: model.unlockWorking ? "lock" : "lock.open")
        } else if let notice = model.desktopActionNotice {
            sessionNotice(notice, symbol: "exclamationmark.triangle")
        } else if !composingText, let notice = model.remoteTypingNotice {
            sessionNotice(notice, symbol: model.remoteTypingWorking ? "keyboard.badge.ellipsis" : "keyboard")
        } else if model.controlling, model.effectiveViewerCanControl, !model.sessionInputSuspended,
                  let missing = model.missingShortcutPermission, missing != dismissedShortcutPermission {
            sessionNotice(QuietDeskText.format("%@。请在“声音与控制”中打开“输入与键鼠”。", missing.shortcutStatus), symbol: "keyboard")
                .task(id: missing) {
                    do { try await Task.sleep(for: .seconds(5)) } catch { return }
                    dismissedShortcutPermission = missing
                }
        }
    }

    @ViewBuilder private var inputCandidates: some View {
        if let image = model.applicationCandidates, model.controlling, model.effectiveViewerCanControl {
            VStack(spacing: 5) {
                Image(decorative: image, scale: 2)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(maxWidth: CGFloat(image.width) * 0.75, maxHeight: 230)
                Text(QuietDeskText.text("数字键选词 · 空格确认"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(8)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .contentShape(Rectangle())
            .onTapGesture { } // Do not click through to the remote app under the panel.
            .padding(12)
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

    private func openWorkspace(_ page: String) {
        model.releaseControlForLocalUI()
        closePopovers()
        models.desktop.showPage(page, session: model)
    }

    private func openPortMapping() { openWorkspace("mappings") }
    private func openTrafficStatistics() { openWorkspace("history") }
    private func openSessionEffects() { openWorkspace("settings") }

    private var sessionStatusHeadline: String {
        if model.firstFrameWaitVisible { return QuietDeskText.text("正在等待远端首帧…") }
        if model.connected && model.viewerApplications.needsSelection { return QuietDeskText.text("请选择远程应用") }
        if model.relativeMouseCaptured { return QuietDeskText.text("相对鼠标锁定") }
        if model.connected {
            if model.sessionInputSuspended {
                return QuietDeskText.text(model.sessionPausePresentation.title)
            }
            if !model.effectiveViewerCanControl { return QuietDeskText.text("仅观看") }
            return QuietDeskText.text(model.controlling ? "控制中" : "已释放控制")
        }
        if model.reconnecting {
            return controlStatus
        }
        if model.working {
            return QuietDeskText.text("正在建立加密连接…")
        }
        return model.connectionFailure ?? QuietDeskText.text("未连接")
    }

    private var controlStatus: String {
        SessionControlPresentation(reconnecting: model.reconnecting, sessionPaused: model.sessionPaused,
            inputSuspended: model.sessionInputSuspended, canControl: model.canControl, controlling: model.controlling,
            localViewOnly: model.viewerViewOnlyLock).title
    }

    private var videoStatus: SessionVideoStatus {
        let suspension: String?
        if model.inputOnlyActive { suspension = "仅键鼠控制" }
        else if model.pauseSuspendsInput { suspension = model.sessionPausePresentation.title }
        else { suspension = nil }
        return SessionVideoStatus(waitingForFirstFrame: model.waitingForFirstFrame, suspension: suspension,
                                  recovering: model.metrics.videoSwitchPending, highLoss: model.mediaLossHigh)
    }

    private func routeButton(edge: Edge, vertical: Bool, collapsed: Bool) -> some View {
        SessionLinkCapsule(link: model.sessionLink, disconnected: sessionStatusHeadline,
                           vertical: vertical, expanded: showRouteDetails && !collapsed, selected: routeExpanded) {
            model.releaseControlForLocalUI()
            routeExpanded.toggle()
        }
        .popover(isPresented: $routeExpanded, arrowEdge: edge) {
            metrics(pinned: false)
                .background(DeskPalette.cardBackground)
        }
    }

    @ViewBuilder private func metrics(pinned: Bool) -> some View {
        if model.connected {
            SessionMetricsPanel(
                connectedSince: model.connectedSince, latency: model.metrics.latency,
                frameRate: model.waitingForFirstFrame ? "" : model.metrics.frameRate,
                traffic: model.metrics.traffic, sessionTraffic: model.metrics.sessionTraffic,
                route: model.accountConnectionPathSummary ?? QuietDeskText.text(model.controlTransportStatus),
                transport: model.mediaTransportStatus, loss: model.mediaLoss, highLoss: model.mediaLossHigh,
                videoStatus: videoStatus, resolution: model.resolution, quality: model.videoQualitySummary,
                qualityHelp: model.videoQualityHelp, link: model.sessionLink, pinned: pinned,
                selection: pinned && model.fullScreenStatusCompact ? model.fullScreenToolbarMetrics.enabled : FullScreenToolbarMetric.allCases,
                openDetails: { routeExpanded = false; openTrafficStatistics() }
            ) {
                if let endpoint = model.windowsSessionEndpoint {
                    Label(endpoint, systemImage: "desktopcomputer")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(DeskPalette.ink)
                }
                if let current = model.switchablePlatformNode {
                    SessionRelayControls(
                        current: current, pending: model.switchingRelayNode,
                        automatic: $model.relayAutoSwitchEnabled,
                        load: model.relayNodeOptions,
                        select: { node in
                            guard model.switchablePlatformNode == current else { return }
                            model.switchPlatformRelay(to: node)
                        },
                        cancel: model.cancelRelaySwitch
                    )
                    .id(current)
                    Divider()
                }
                Toggle(QuietDeskText.text("顶栏显示线路与费用"), isOn: $showRouteDetails)
                    .toggleStyle(.switch).controlSize(.small)
                if immersive {
                    Toggle(QuietDeskText.text("全屏固定线路浮卡"), isOn: $model.showFullScreenStatistics)
                        .toggleStyle(.switch).controlSize(.small)
                }
            }
            .id(model.connectedSince)
        } else {
            Text(verbatim: sessionStatusHeadline).padding(8)
        }
    }

    private var fileActivityLabel: String? {
        if drawerOpen && drawerTab == .files { return nil }
        if model.pendingFileOffer != nil { return QuietDeskText.text("有文件待确认") }
        if let notice = model.fileTransferNotice { return QuietDeskText.text(notice.title) }
        if model.receivingFileID != nil && showClipboardStatus { return QuietDeskText.text("正在接收文件") }
        if showClipboardStatus { return QuietDeskText.text("剪贴板与文件") }
        return nil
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
            .frame(maxWidth: .infinity, alignment: .leading)
            .foregroundStyle(DeskPalette.ink)
            .background(DeskPalette.cardBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(DeskPalette.hairline) }
            .shadow(color: reduceTransparency ? .clear : .black.opacity(0.15), radius: 14, y: 4)
    }
}

struct WindowTitlebarDragArea: NSViewRepresentable {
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

private struct SharingMenuLabel: View {
    @ObservedObject var host: DeskModel

    var body: some View {
        let rows = host.inboundSessionRows
        let request = rows.contains { $0.controlRequested || $0.handRaised }
        Image(systemName: request ? "hand.raised.fill" : rows.isEmpty ? "display.2" : "person.2.fill")
            .accessibilityLabel(request ? QuietDeskText.text("QuietDesk · 等待本机确认") : "QuietDesk")
        if !rows.isEmpty { Text("\(rows.count)") }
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
        if host.hasInboundController { return QuietDeskText.format("本机共享 · %@", host.accountControllerName ?? QuietDeskText.text("正在被控制")) }
        if host.hasIncomingControlConnection { return QuietDeskText.text("本机共享 · 正在共享画面") }
        if host.working { return QuietDeskText.text("本机共享 · 正在启动") }
        if host.active { return QuietDeskText.text("本机共享 · 运行中") }
        return QuietDeskText.text("本机共享 · 已停止")
    }

    var body: some View {
        Button(QuietDeskText.text("打开主窗口")) {
            models.desktop.show()
        }
        .onAppear {
            let open = openWindow
            models.openSessionWindow = { id in
                open(id: "remote-session", value: id)
            }
        }

        let pendingFiles = host.distributionApprovals.filter { $0.respond != nil }.count
        Button(pendingFiles == 0 ? QuietDeskText.text("打开文件中心…") : QuietDeskText.count(pendingFiles, key: "文件中心 · %lld 个分发待批准")) {
            models.desktop.showPage("files")
        }

        Divider()

        Text(hostHeadline)
        if host.hasIncomingControlConnection {
            Button(QuietDeskText.text("查看共享与控制请求…")) { models.desktop.showPage("sharing") }
            ForEach(host.inboundSessionRows) { row in
                Menu(row.name + " · " + row.status(english: models.desktop.panels.english)) {
                    Button(QuietDeskText.text("会话工具…")) {
                        models.desktop.showPage("sharing") { $0.inbound = WorkspaceInbound(row.id) }
                    }
                    Button(QuietDeskText.text("断开此设备"), role: .destructive) {
                        if confirmDisconnect(QuietDeskText.format("断开来访设备“%@”？", row.name)) {
                            host.disconnectInboundSession(row.id)
                        }
                    }
                }
            }
            Button(QuietDeskText.text("断开控制端")) {
                guard let id = host.inboundControllerID,
                      confirmDisconnect(QuietDeskText.text("断开当前控制端？")) else { return }
                host.disconnectInboundSession(id)
            }
        }
        let sharing = host.active || host.working
        Button(QuietDeskText.text(sharing ? "停止本机共享" : "开启本机共享")) {
            guard sharing == (host.active || host.working) else { return }
            if sharing {
                guard !host.hasIncomingControlConnection || confirmDisconnect(
                    QuietDeskText.text("停止共享并断开所有来访设备？"), action: QuietDeskText.text("停止共享")
                ) else { return }
                host.stop()
            } else if host.needsUnattendedPassword {
                models.desktop.showPage("access")
            } else { host.startHosting() }
        }

        if !models.viewerSessions.isEmpty {
            Divider()
            ForEach(models.activeSessionSummaries) { summary in
                let state = summary.connected ? summary.statusLabel
                    : QuietDeskText.text(summary.reconnecting ? "重连中" : summary.working ? "连接中" : "未连接")
                Text("\(summary.title) · \(state)")
                Button(QuietDeskText.text("切到远控窗口")) { models.focusViewerSession(id: summary.id) }
                Button(QuietDeskText.format("断开 %@", summary.title), role: .destructive) {
                    if confirmDisconnect(QuietDeskText.format("断开与“%@”的远程会话？", summary.title)) {
                        models.disconnectViewerSession(id: summary.id)
                    }
                }
            }
            if models.viewerSessions.count > 1 {
                let ids = models.viewerSessions.map(\.sessionID)
                Button(QuietDeskText.count(ids.count, key: "断开全部远程连接（%lld）"), role: .destructive) {
                    guard confirmDisconnect(QuietDeskText.text("断开全部远程会话？")),
                          ids == models.viewerSessions.map(\.sessionID) else { return }
                    models.disconnectAllViewerSessions()
                }
            }
        } else if viewer.isControllingAnotherMac {
            Divider()
            Text(QuietDeskText.format("远程连接：%@", QuietDeskText.text(viewer.status)))
            Button(QuietDeskText.text("断开远程连接"), role: .destructive) {
                if confirmDisconnect(QuietDeskText.text("断开这个远程会话？")) { viewer.stop() }
            }
        }

        Divider()

        if updates.enabled {
            Button(updates.menuTitle) { updates.check() }
            if updates.autoInstallDeferredBySession {
                Text(QuietDeskText.text("自动更新已待命（远控结束后安装）"))
            }
        }

        Button(models.desktop.panels.t("签名证书…", "Signing Certificate…")) { models.desktop.showSigningCertificate() }
        Button(QuietDeskText.text(exportingLogs ? "正在导出日志…" : "导出日志…")) { exportLogs() }
            .disabled(exportingLogs)

        Menu(QuietDeskText.text("后台与诊断偏好")) {
            Button(QuietDeskText.text("匿名诊断报告…")) {
                viewer.canvas.releaseControl()
                models.desktop.showPage("history") { $0.showAnonymousReport() }
            }
            Toggle(QuietDeskText.text("共享时接通电源阻止空闲睡眠"), isOn: $host.preventHostSleepOnExternalPower)
            if updates.enabled {
                Toggle(QuietDeskText.text("自动检查更新"), isOn: Binding(get: { updates.autoCheckPreference == true },
                    set: { updates.setAutomaticChecks($0) }))
                Toggle(QuietDeskText.text("非远程控制时自动更新"), isOn: Binding(get: { updates.autoInstallPreference },
                    set: { updates.setAutomaticInstall($0) }))
            }
            Divider()
            Toggle(QuietDeskText.text("性能诊断"), isOn: Binding(get: { viewer.performanceDiagnosticsEnabled },
                set: { models.setPerformanceDiagnosticsEnabled($0) }))
        }

        Divider()
        Button(QuietDeskText.text("退出 QuietDesk")) { NSApp.terminate(nil) }
    }

    private func confirmDisconnect(_ prompt: String, action: String = QuietDeskText.text("断开")) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = prompt
        alert.alertStyle = .warning
        alert.addButton(withTitle: QuietDeskText.text("取消"))
        alert.addButton(withTitle: action).hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }

    private func exportLogs() {
        viewer.canvas.releaseControl()
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSSavePanel()
        panel.title = QuietDeskText.text("导出 QuietDesk 日志")
        panel.message = QuietDeskText.text("导出最近的运行日志，方便排查连接、画质和剪贴板问题。日志不包含配对码或剪贴板内容。")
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
                    alert.messageText = QuietDeskText.text("诊断日志未导出")
                    alert.informativeText = QuietDeskText.text((error as? DiagnosticLog.Failure)?.localizedDescription
                        ?? "日志导出失败，请更换保存位置并检查可用空间和文件访问权限。")
                    alert.addButton(withTitle: QuietDeskText.text("知道了"))
                    alert.runModal()
                }
            }
        }
    }
}

struct WindowReader: NSViewRepresentable {
    let sessionChrome: Bool
    var independentWindow = false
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
        view.independentWindow = independentWindow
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
            || view.independentWindow != independentWindow
            || view.immersiveFullScreen != immersiveFullScreen
            || view.restorable != restorable
            || view.windowTitle != windowTitle
        view.sessionChrome = sessionChrome
        view.independentWindow = independentWindow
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
        var independentWindow = false
        var immersiveFullScreen = false
        var restorable = true
        var windowTitle = ""
        var leadingInset: ((CGFloat) -> Void)?
        var resolved: ((NSWindow) -> Void)?
        var fullScreen: ((Bool) -> Void)?
        var willClose: (() -> Void)?
        private var enteringFullScreen = false
        private var observers: [NSObjectProtocol] = []

        private var minimumSize: NSSize {
            independentWindow ? NSSize(width: 320, height: 200) : NSSize(width: 720, height: 580)
        }

        var needsChromeSync: Bool {
            guard let window else { return false }
            if window.minSize != minimumSize { return true }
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
                return window.standardWindowButton(.closeButton)?.isHidden != independentWindow
                    || !window.styleMask.contains(.fullSizeContentView)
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
            if window.minSize != minimumSize { window.minSize = minimumSize }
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
                    if button.isHidden != independentWindow { button.isHidden = independentWindow }
                    if !independentWindow && button.superview?.isHidden == true { button.superview?.isHidden = false }
                }
            }
            reportLeadingInset(for: window)
        }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
            observers.removeAll()
            guard let window else { return }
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
