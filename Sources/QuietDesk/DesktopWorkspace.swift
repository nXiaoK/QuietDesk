import AppKit
import QuietDeskCore

/// The app keeps ownership of its original bundle ID, NSApplication, approval
/// dialogs, media windows, account and credentials. Only the workspace is a WebView.
@MainActor
final class DesktopWorkspace {
    /// A pending update or permission sheet can outlive the WebView handshake.
    /// Wait for the sheet to close without overriding a background launch.
    struct InitialWindow {
        private(set) var pending = true

        mutating func cancel() { pending = false }

        mutating func present(ready: Bool, visible: Bool, minimized: Bool, blocked: Bool) -> Bool {
            guard pending, ready else { return false }
            if minimized { cancel(); return false }
            guard visible, !blocked else { return false }
            cancel()
            return true
        }
    }

    private struct Navigation {
        let id = UUID().uuidString
        let scope: String
        let perform: () -> Void
        let cancel: () -> Void
    }
    private var pendingNavigation: Navigation?
    private var handlingCommand = false
    private var navigationTimeout: Task<Void,Never>?
    private weak var models: DeskModels?
    let panels = WorkspacePanels()
    let signingGuide = SigningCertificateGuide()
    var skipAutomaticCertificateGuide = false
    private weak var updates: UpdateController?
    private let events = WorkspaceEvents()
    private var feed = WorkspaceFeed()
    private var connection: DesktopWorkspacePipe?
    private var requested = false
    private var notice: WorkspaceSnapshot.Notice?
    private var presentingFailure = false
    private var initialWindow = InitialWindow()
    private var ready = false
    private var launchTimeout: Task<Void, Never>?
    private var activation: Task<Void, Never>?
    private(set) var visible = false
    private(set) var focused = false

    func attach(_ models: DeskModels, updates: UpdateController) {
        self.models = models
        self.updates = updates
        events.bind(models, updates, panels) { [weak self] in self?.publish() }
        models.services.permissionGuide.showPermissions = { [weak self] in
            guard let self, panels.page != "permissions" || !visible else { return }
            showPage("permissions")
        }
        start()
    }

    private func start() {
        guard !LoginWindowHost.active, connection == nil, !presentingFailure else { return }
        let binary = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/QuietDeskWorkspace")
        do {
            connection = try DesktopWorkspacePipe(executable: binary, receive: { [weak self] in self?.receive($0) },
                                                 disconnected: { [weak self] in self?.unavailable() })
            launchTimeout = Task { [weak self] in
                try? await Task.sleep(for: .seconds(12))
                guard !Task.isCancelled, let self, !self.ready else { return }
                unavailable()
            }
        } catch { unavailable() }
    }

    @discardableResult
    func show() -> Bool {
        guard !LoginWindowHost.active, let models else { return false }
        models.prepareShowWindow()
        initialWindow.cancel()
        guard ready, let connection else {
            requested = true
            start()
            return true
        }
        requested = false
        if let sheet = models.mainWindow?.attachedSheet {
            NSApp.activate(ignoringOtherApps: true)
            sheet.makeKeyAndOrderFront(nil)
            return true
        }
        visible = true
        events.schedule()
        models.mainWindow?.orderOut(nil)
        connection.send(["window": "show"])
        return true
    }

    func minimize() {
        initialWindow.cancel()
        requested = false
        visible = false
        connection?.send(["window": "hide"])
    }

    func showSigningCertificate(automatic: Bool = false) {
        guard !LoginWindowHost.active, let models, let window = models.mainWindow, NSApp.modalWindow == nil else { return }
        if window.attachedSheet != nil {
            if !automatic { show() }
            return
        }
        signingGuide.present(on: window, automatic: automatic, background: skipAutomaticCertificateGuide,
                             english: panels.english, foreground: { [weak self, weak models] in
            guard let self, let models else { return false }
            return visible && focused && !NSApp.isHidden && !skipAutomaticCertificateGuide
                && !models.updatePromptBlocked && updates?.interfacePromptVisible != true && updates?.busy != true
        }, sessionActive: { [weak models] in
            guard let models else { return true }
            return models.host.hasIncomingControlConnection || models.hasActiveViewerSession
                || models.hasConnectedViewerSession || models.anyViewerFullScreen
        })
    }

    /// An external menu may arrive while the workspace owns unsaved fields
    /// or an assistance lease. Keep the actual operation entirely native.
    private func navigate(_ page: String, cancel: @escaping () -> Void = {}, perform: @escaping () -> Void) {
        guard !LoginWindowHost.active else { cancel(); return }
        guard ready, let connection, !handlingCommand else { perform(); show(); return }
        guard pendingNavigation == nil, show() else { cancel(); return }
        let request = Navigation(scope: panels.token, perform: perform, cancel: cancel)
        pendingNavigation = request
        connection.send(["window": ["navigate": ["page": page, "id": request.id]]])
        navigationTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(90))
            guard !Task.isCancelled, self?.pendingNavigation?.id == request.id else { return }
            self?.cancelNavigation()
        }
    }

    private func cancelNavigation() {
        navigationTimeout?.cancel()
        navigationTimeout = nil
        let previous = pendingNavigation
        pendingNavigation = nil
        previous?.cancel()
    }

    func showPage(_ page: String, session: DeskModel? = nil, configure: @escaping (WorkspacePanels) -> Void = { _ in }) {
        guard let models else { session?.resumeControlAfterLocalUI(); return }
        navigate(page, cancel: { [weak session] in session?.resumeControlAfterLocalUI() }) { [weak self, weak models, weak session] in
            guard let self, let models else { return }
            if page == "files" { panels.openFiles(models, session: nil) }
            else {
                panels.open(page)
                panels.releasedSession = session
                panels.sessionID = session?.sessionID
                if page == "settings" { session?.refreshUnlockState() }
            }
            if page == "sharing" || page == "permissions" {
                models.host.refreshPermissions(checkScreenCapture: true, retryCapsLock: true)
                if page == "sharing" {
                    models.host.prepareHostCode()
                    models.host.refreshApprovedConnectionDevices()
                }
            }
            configure(panels)
        }
    }

    func showFiles(_ id: UUID) {
        navigate("files") { [weak self] in
            guard let self, let models else { return }
            panels.openFiles(models, session: id)
        }
    }

    private func unavailable() {
        let shouldNotify = visible || requested || (initialWindow.pending && models?.mainWindow?.isMiniaturized != true)
        shutdown()
        models?.mainWindow?.orderOut(nil)
        guard shouldNotify, !presentingFailure, !LoginWindowHost.active else { return }
        presentingFailure = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let alert = NSAlert()
            alert.messageText = panels.t("无法打开 QuietDesk 工作台", "QuietDesk workspace unavailable")
            alert.informativeText = panels.t("请重试或检查应用包内的 QuietDeskWorkspace 组件。正在运行的共享和会话不受影响。",
                                             "Retry or check the bundled QuietDeskWorkspace helper. Existing sessions and sharing are unaffected.")
            alert.addButton(withTitle: panels.t("重试", "Retry"))
            alert.addButton(withTitle: panels.t("稍后", "Later"))
            NSApp.activate(ignoringOtherApps: true)
            let retry = alert.runModal() == .alertFirstButtonReturn
            presentingFailure = false
            if retry { show() }
        }
    }

    func presentAfterLaunch() {
        guard initialWindow.pending, ready, let models, let window = models.mainWindow else { return }
        if initialWindow.present(ready: ready, visible: window.isVisible, minimized: window.isMiniaturized || NSApp.isHidden,
                                 blocked: window.attachedSheet != nil || NSApp.modalWindow != nil), show() {
            window.orderOut(nil)
        }
    }

    func shutdown() {
        cancelNavigation()
        requested = false
        panels.dismiss()
        feed = WorkspaceFeed()
        launchTimeout?.cancel()
        activation?.cancel()
        connection?.shutdown()
        connection = nil
        visible = false
        ready = false
        focus(false)
    }

    private func focus(_ active: Bool) {
        guard let models else { return }
        focused = active
        events.schedule()
        models.services.account.setForeground(active || NSApp.isActive)
        activation?.cancel()
        if !active {
            panels.inbound?.pause()
            panels.releasedSession?.resumeControlAfterLocalUI()
            panels.releasedSession = nil
            panels.devicePreview.update(nil)
            panels.directory?.pause()
        }
        if active {
            activation = Task { await DeskModel.refreshPermissionsAfterActivation(for: models) }
            showSigningCertificate(automatic: true)
        }
        updates?.tick()
    }

    private func handle(_ event: WorkspaceRequest.Event) {
        switch event {
        case .ready:
            guard !ready else { return }
            ready = true
            launchTimeout?.cancel()
            if requested { show(); return }
            // Let login and update restoration finish before deciding whether to surface a window.
            DispatchQueue.main.async { [weak self] in self?.presentAfterLaunch() }
        case .gesture, .finder: break
        case .focus: focus(true)
        case .blur: panels.hideCodes(); focus(false); publish()
        case .close:
            cancelNavigation()
            panels.dismiss()
            publish()
            visible = false
            focus(false)
            if !NSApp.windows.contains(where: { $0.isVisible && $0.canBecomeMain }),
               NSApp.delegate?.applicationShouldTerminateAfterLastWindowClosed?(NSApp) == true {
                NSApp.terminate(nil)
            }
        case .quit: NSApp.terminate(nil)
        }
    }

    private func receive(_ request: WorkspaceRequest) {
        if let drop = request.finder {
            if ready, visible { panels.acceptFinderDrop(drop) }
            return
        }
        if let gesture = request.gesture {
            guard ready, let models, panels.page == "sharing", gesture.token == panels.token else { return }
            if gesture.kind == .release { panels.inbound?.release() }
            else if visible, focused, panels.approval == nil, models.mainWindow?.attachedSheet == nil {
                panels.inbound?.perform(gesture, host: models.host)
            }
            return
        }
        if let event = request.event { handle(event); return }
        guard let id = request.id, let action = request.action, let models, let updates else { return }
        if action.kind == .command, case .readDirectory(let query) = action.operation {
            var reply = WorkspaceReply(id: id, state: nil, update: nil, error: nil)
            if ready && visible && action.valid && action.scope == panels.token,
               let block = try? panels.fileBlock(query, models) {
                reply.rows = block
            } else { reply = .init(id: id, state: nil, update: nil, error: .stale) }
            connection?.send(reply)
            return
        }
        handlingCommand = true
        defer { handlingCommand = false }
        let error: RPC.Failure?
        if !action.valid { error = .init(code: "invalid") }
        else if action.kind == .command {
            if ready && models.mainWindow?.attachedSheet == nil { error = panels.execute(action, models, updates) }
            else { error = .init(code: "busy") }
        } else { error = dispatch(action, models, updates).map { .init(code: $0) } }
        var state: WorkspaceSnapshot?
        var update: WorkspaceUpdate?
        if error == nil {
            let view = snapshot(models, updates)
            events.track(models, panels)
            if action.kind == .refresh { state = feed.baseline(view) }
            else { update = feed.advance(view) }
        } else { events.schedule() }
        connection?.send(WorkspaceReply(id: id, state: state, update: update, error: error))
    }

    private func publish() {
        guard ready, visible, let models, let updates, let connection else { return }
        let view = snapshot(models, updates)
        events.track(models, panels)
        if let update = feed.advance(view) { connection.send(update) }
    }

    func currentNotice(_ models: DeskModels, _ updates: UpdateController) -> WorkspaceSnapshot.Notice? {
        let source: String
        let text: String
        if let error = models.host.error { source = "sharing"; text = error }
        else if let error = models.viewer.error { source = "devices"; text = error }
        else if updates.showBanner && panels.page != "updates" { source = "updates"; text = updates.bannerTitle }
        else { notice = nil; return nil }
        if notice?.source != source || notice?.text != text {
            notice = .init(id: UUID().uuidString, source: source, text: text)
        }
        return notice
    }

    private func dispatch(_ action: WorkspaceRequest.Action, _ models: DeskModels, _ updates: UpdateController) -> String? {
        let viewer = models.viewer
        let host = models.host
        if action.kind == .refresh { return nil }
        guard ready else { return "busy" }
        if action.kind == .answerNavigation {
            guard let request = pendingNavigation, request.id == action.id else { return "stale" }
            guard action.accept == true else { cancelNavigation(); return nil }
            guard visible, request.scope == panels.token, models.mainWindow?.attachedSheet == nil else {
                cancelNavigation()
                return "stale"
            }
            pendingNavigation = nil
            navigationTimeout?.cancel()
            navigationTimeout = nil
            request.perform()
            return nil
        }
        if action.kind == .dismissNotice {
            guard let item = currentNotice(models, updates), action.id == item.id else { return "stale" }
            switch item.source {
            case "sharing": host.error = nil
            case "devices": viewer.error = nil
            default: updates.dismissBanner()
            }
            notice = nil
            return nil
        }
        if action.kind == .dismiss { panels.dismiss(); return nil }
        if action.kind == .endSession || action.kind == .focusSession {
            guard let id = action.id.flatMap(UUID.init(uuidString:)), models.session(for: id) != nil else { return "stale" }
            if action.kind == .focusSession {
                NSApp.activate(ignoringOtherApps: true)
                models.focusViewerSession(id: id)
            } else { models.disconnectViewerSession(id: id) }
            return nil
        }
        // An active benchmark has its own cancellation controls in the benchmark view.
        guard !viewer.isRunningRouteBenchmark, !viewer.working, !viewer.active,
              models.mainWindow?.attachedSheet == nil else { return "busy" }
        switch action.kind {
        case .open:
            switch action.page {
            case "newConnection": panels.open("newConnection")
            case "byId": panels.open("byId")
            case "sharing", "permissions", "access", "quality", "identity":
                guard let page = action.page else { return "invalid" }
                panels.open(page)
                host.refreshPermissions(checkScreenCapture: true, retryCapsLock: true)
                if page == "sharing" {
                    host.prepareHostCode()
                    host.refreshApprovedConnectionDevices()
                }
                if page == "quality" { host.refreshLoginStatus() }
            case "relay", "lines", "proxy", "mappings", "benchmark", "history":
                guard let page = action.page else { return "invalid" }
                panels.open(page)
            case "wall":
                guard models.services.account.snapshot?.phase == .loggedIn else { return "stale" }
                panels.open("wall")
                panels.directory = WorkspaceDirectory(models)
            case "assistance":
                let account = models.services.account
                guard account.snapshot?.phase == .loggedIn, account.snapshot?.server.features.temporaryAssist == true else { return "stale" }
                panels.open("assistance")
                panels.assistance = TemporaryAssistanceViewer(account: account)
            case "account":
                models.services.account.activate()
                panels.open("account")
            case "settings": panels.open("settings")
            case "files": panels.openFiles(models, session: nil)
            case "updates" where updates.enabled:
                panels.open("updates")
                if updates.manifest == nil { updates.check(presentWindow: false) }
            default: return "invalid"
            }
        case .setPreference:
            guard let value = action.value else { return "invalid" }
            switch action.key {
            case "autoReconnect": viewer.setAutoReconnect(value)
            case "defaultViewOnly": viewer.setViewerViewOnlyLock(value)
            case "networkHud": UserDefaults.standard.set(value, forKey: "sessionFloatingStatusHUD")
            case "clipboard": viewer.setClipboardEnabled(value)
            case "systemShortcuts": viewer.sendSystemShortcutsToRemote = value
            case "capsLock": viewer.setCapsLockEnabled(value)
            case "mediaTcpOnly": viewer.mediaTCPOnly = value
            case "diagnostics": viewer.connectionDiagnosticsEnabled = value
            default: return "invalid"
            }
        case .connect, .transfer, .inspect:
            return deviceAction(action, models)
        case .moveSaved:
            let account = models.services.account
            let visible = devices(models, account: account.isLoggedIn ? account.snapshot : nil)
            let saved = models.arrangedConnections
            guard panels.page == nil, let id = action.id, let target = action.target, let after = action.after,
                  visible.contains(where: { $0.id == id && $0.source == "saved" }),
                  visible.contains(where: { $0.id == target && $0.source == "saved" }),
                  let from = saved.firstIndex(where: { savedID($0) == id }),
                  let to = saved.firstIndex(where: { savedID($0) == target }) else { return "stale" }
            models.moveDevices(from: IndexSet(integer: from), to: to + (after ? 1 : 0))
        default: return "invalid"
        }
        return nil
    }

    private func deviceAction(_ action: WorkspaceRequest.Action, _ models: DeskModels) -> String? {
        let viewer = models.viewer
        let old = viewer.hubConnectionDraft
        let watch = action.viewOnly == true
        var session: DeskModel?
        if let record = models.viewer.connections.first(where: { savedID($0) == action.id }) {
            if action.kind == .inspect { panels.inspect(savedID(record)); return nil }
            if action.kind == .transfer {
                if !models.canOpenFileTransferWithoutPrompt(record) {
                    panels.inspect(savedID(record))
                    panels.message = panels.t("请填写此设备的配对码后选择传输文件。", "Enter the pairing code, then select Transfer files.")
                    return nil
                }
                models.openFileTransfer(record)
                panels.consumeFileError(models)
                return nil
            }
            viewer.clearConnectionError()
            session = models.quickConnect(record, startViewOnly: watch)
            if session == nil {
                panels.inspect(savedID(record))
                panels.viewOnly = watch
                panels.problem = viewer.connectionFailure
                viewer.hubConnectionDraft = old
                viewer.clearConnectionError()
                return nil
            }
        } else if let state = models.services.account.snapshot, models.services.account.isLoggedIn,
                  let peer = state.devices.first(where: { !$0.isSelf && $0.representedBy == nil && peerID($0, state) == action.id }) {
            if action.kind == .inspect { panels.inspect(peerID(peer, state)); return nil }
            guard state.phase == .loggedIn, peer.status == .connectable else { return "stale" }
            if action.kind == .transfer {
                models.openFileTransfer(peer)
                panels.consumeFileError(models)
                return nil
            }
            viewer.clearConnectionError()
            session = models.connectAccountDevice(peer, startViewOnly: watch)
        } else { return "stale" }

        guard session != nil else {
            viewer.hubConnectionDraft = old
            viewer.clearConnectionError()
            return "failed"
        }
        NSApp.activate(ignoringOtherApps: true)
        return nil
    }
}
