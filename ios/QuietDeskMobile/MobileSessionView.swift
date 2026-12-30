#if os(iOS)
import QuietDeskCore
import SwiftUI
import UIKit

struct MobileSessionContainerView: View {
    private enum KeyboardMode: String, CaseIterable {
        case inputMethod = "输入法"
        case computer = "电脑键盘"
    }

    @ObservedObject var session: MobileViewerSession
    let onClose: () -> Void
    let onEnterIDCode: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var mapping = MobileStageMapping()
    @State private var immersive = false
    @State private var placement = SessionWindowPlacement()
    @State private var resizingWindow = false
    @State private var resizeID = 0
    @State private var shortcutsVisible = false
    @State private var keyboardPresented = false
    @State private var keyboardMode: KeyboardMode?
    @Namespace private var keyboardTabs
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var landscape = false
    @State private var zoomScale: CGFloat = 1
    @State private var stageStatusSize: CGSize = .zero
    @State private var showVirtualMouse: Bool
    @State private var virtualMouseExpanded = false
    @State private var showPointerButtons: Bool
    @State private var operationsVisible = false
    @State private var startWithFiles = false
    @State private var operationsClosing = false
    @State private var operationsRevision = 0
    @State private var screenshot: MobileSessionScreenshot?
    @State private var savingScreenshotID: UUID?
    @State private var gameKeysEnabled = false
    @State private var gameProfileSheet = false
    @State private var gameProfile = MobileGameKeyProfile.defaults
    @State private var bindingDevice: String?
    @State private var bindingAttempt: UInt64 = 0
    @State private var heldGameKeys: Set<UInt16> = []
    @State private var passwordSheet = false
    @State private var applicationSheet = false
    @State private var unattendedPIN = ""
    @State private var orientationMessage: String?
    @State private var rotationRequestedFrom: UIInterfaceOrientation?
    @State private var returnOrientation: UIInterfaceOrientation?
    @State private var restoreOrientation: (() -> Void)?
    @State private var disconnectConfirmation = false
    @State private var exitLayout: (compact: Bool, toolbar: Bool)?
    @State private var restartConfirmation = false
    @State private var shutdownConfirmation = false
    @State private var notices = SessionNotices()
    @AppStorage("session.hidePrivacyNotice") private var hidePrivacyNotice = false
    @ScaledMetric(relativeTo: .body) private var tabSize: CGFloat = 17
    @ScaledMetric(relativeTo: .footnote) private var toolbarLabelSize: CGFloat = 11
    @ScaledMetric(relativeTo: .body) private var statusTitleSize: CGFloat = 18
    @ScaledMetric(relativeTo: .footnote) private var statusMessageSize: CGFloat = 14

    @AccessibilityFocusState private var connectionStatusFocused: Bool
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var connected: Bool { session.phase == .connected && session.hasPresentedDesktop }
    private var leavingSession: Bool { exitLayout != nil }
    private var compact: Bool { exitLayout?.compact ?? (connected && session.compactViewing) }
    private var controlsHidden: Bool { connected && (immersive || compact) }
    init(session: MobileViewerSession, onClose: @escaping () -> Void, onEnterIDCode: @escaping () -> Void) {
        self.session = session
        self.onClose = onClose
        self.onEnterIDCode = onEnterIDCode
        let options = MobileInputPreferences.read()
        _showVirtualMouse = State(initialValue: options.virtualMouse)
        _showPointerButtons = State(initialValue: options.pointerButtons)
    }

    private var showsToolbar: Bool { exitLayout?.toolbar ?? (connected && !controlsHidden && keyboardMode == nil) }
    private var title: String { session.remoteApplications.selection?.name ?? (session.hostName.isEmpty ? QuietDeskText.text("远程桌面") : session.hostName) }

    private var surfaceBlocked: Bool {
        leavingSession || !connected || compact || resizingWindow || scenePhase != .active || operationsVisible || applicationSheet || session.remoteApplications.busy || passwordSheet || gameProfileSheet ||
            screenshot != nil || session.fileReview != nil || disconnectConfirmation || restartConfirmation || shutdownConfirmation ||
            orientationMessage != nil || session.pendingFileOffer != nil || session.autoUnlockOffered
    }

    private var gameKeysActive: Bool {
        gameKeysEnabled && session.effectiveCanControl && !surfaceBlocked &&
            keyboardMode == nil && session.collaboration.mode == .mouse
    }

    private var sessionLayout: some View {
        GeometryReader { geometry in
            let extend = UIDevice.current.userInterfaceIdiom == .phone && landscape &&
                !compact && keyboardMode == nil && !shortcutsVisible
            let bottom = extend ? min(geometry.safeAreaInsets.bottom, MobileStageInputGate.bottomGestureMargin) : 0
            let size = CGSize(width: geometry.size.width, height: geometry.size.height + bottom)
            let aspect = CGFloat(max(1, session.videoWidth)) / CGFloat(max(1, session.videoHeight))
            let rect = compact ? placement.rect(in: size, aspect: aspect) : CGRect(origin: .zero, size: size)
            ZStack(alignment: .topLeading) {
                if compact {
                    SessionDevicePage(session: session, title: title, restore: { resizeWindow(false) },
                                      disconnect: { disconnectConfirmation = true })
                        .transition(.opacity)
                }
                desktop(bottomInset: bottom)
                    .allowsHitTesting(!compact && !resizingWindow)
                    .accessibilityHidden(compact)
                    .overlay {
                        if compact {
                            SessionWindowGestures(placement: $placement, size: size, aspect: aspect,
                                                  restore: { resizeWindow(false) }, disconnect: { disconnectConfirmation = true })
                        }
                    }
                    .frame(width: rect.width, height: rect.height)
                    .background(Color.black)
                    .clipShape(RoundedRectangle(cornerRadius: compact ? 14 : 0, style: .continuous))
                    .overlay {
                        if compact {
                            RoundedRectangle(cornerRadius: 14).stroke(.white.opacity(0.3))
                                .allowsHitTesting(false)
                        }
                    }
                    .shadow(color: .black.opacity(compact ? 0.48 : 0), radius: compact ? 16 : 0)
                    .position(x: rect.midX, y: rect.midY)
            }
        }
        .background(MobilePalette.Session.bg.ignoresSafeArea())
        .foregroundStyle(MobilePalette.Session.label)
        .preferredColorScheme(.dark)
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .tint(MobilePalette.Session.accent)
    }

    private func desktop(bottomInset: CGFloat) -> some View {
        let showToolbar = showsToolbar
        let side = landscape && showToolbar
        let layout = side ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
        return layout {
            stageWithKeyboard(bottomInset: bottomInset)
            if showToolbar {
                if side { landscapeToolbar }
                else { portraitToolbar }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func resizeWindow(_ small: Bool) {
        guard connected, compact != small, !resizingWindow else { return }
        resizeID &+= 1
        let id = resizeID
        resizingWindow = true
        operationsRevision &+= 1
        operationsClosing = false
        operationsVisible = false
        releaseGameKeys()
        gameKeysEnabled = false
        virtualMouseExpanded = false
        shortcutsVisible = false
        setKeyboardMode(nil)
        immersive = false
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.24), completionCriteria: .removed) {
            session.setCompactViewing(small)
        } completion: {
            if id == resizeID { resizingWindow = false }
        }
    }

    private func closeSession() {
        leaveSession(onClose)
    }

    private func leaveSession(_ action: () -> Void) {
        guard !leavingSession else { return }
        // Keep the same viewport as the cover slides away. Disconnect immediately,
        // without presenting the transport's final .ended state as a failure.
        exitLayout = (compact, showsToolbar)
        mapping.controller?.prepareForDismissal()
        if let scene = mapping.controller?.viewIfLoaded?.window?.windowScene, let returnOrientation {
            // Let UIKit finish dismissing the cover before rotating its presenter.
            restoreOrientation = { [weak scene] in
                guard let scene, scene.activationState == .foregroundActive,
                      scene.effectiveGeometry.interfaceOrientation.isLandscape != returnOrientation.isLandscape
                else { return }
                let mask: UIInterfaceOrientationMask = returnOrientation == .landscapeLeft ? .landscapeLeft
                    : returnOrientation == .landscapeRight ? .landscapeRight : .portrait
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in }
            }
        }
        action()
    }

    private var sessionDialogs: some View {
        sessionLayout
        .allowsHitTesting(!leavingSession)
        .sheet(item: $screenshot) { request in
            MobileSessionFolderPicker { folder in
                guard screenshot?.id == request.id else { return }
                screenshot = nil
                if let folder { saveScreenshot(request, in: folder) }
            }
        }
        .sheet(isPresented: $applicationSheet, onDismiss: {
            if session.phase == .connected && session.remoteApplications.needsSelection { closeSession() }
        }) {
            RemoteApplicationPicker(viewer: session.remoteApplications) { applicationSheet = false }
                .presentationDetents([.large])
        }
        .onChange(of: session.phase == .connected && session.remoteApplications.needsSelection && session.remoteApplications.available,
                  initial: true) { _, required in
            if required { applicationSheet = true }
        }
        .sheet(isPresented: $passwordSheet) { MobileSecurePasswordSheet(session: session) }
        .sheet(isPresented: $gameProfileSheet) { gameProfileEditor }
        .sheet(isPresented: Binding(get: { session.fileReview != nil }, set: { _ in })) {
            MobileFileReviewSheet(session: session)
        }
        .alert(QuietDeskText.text("结束远控会话？"), isPresented: $disconnectConfirmation) {
            Button(QuietDeskText.text("取消"), role: .cancel) {}
            Button(QuietDeskText.text("断开连接"), role: .destructive, action: closeSession)
        } message: {
            Text(QuietDeskText.format("将结束与「%@」的连接。", title))
        }
        .alert("重启远端电脑？", isPresented: $restartConfirmation) {
            Button(QuietDeskText.text("取消"), role: .cancel) {}
            Button(QuietDeskText.text("重启"), role: .destructive) { sendSystemAction(.restartSystem) }
        } message: {
            Text("远端电脑会请求所有应用退出后重新启动，未保存的内容可能丢失。重启期间连接会中断，远端重新登录并运行 QuietDesk 后才能再次连接。")
        }
        .alert("关闭远端电脑？", isPresented: $shutdownConfirmation) {
            Button(QuietDeskText.text("取消"), role: .cancel) {}
            Button(QuietDeskText.text("关机"), role: .destructive) { sendSystemAction(.shutDownSystem) }
        } message: {
            Text("远端电脑会请求所有应用退出后关机，未保存的内容可能丢失。关机后需要在现场开机或使用网络唤醒，才能再次连接。")
        }
        .alert(QuietDeskText.text("旋转屏幕"), isPresented: Binding(
            get: { orientationMessage != nil },
            set: { if !$0 { orientationMessage = nil } }
        )) {
            Button(QuietDeskText.text("好"), role: .cancel) { orientationMessage = nil }
        } message: {
            Text(orientationMessage ?? "")
        }
        .alert(
            "接收远端文件请求",
            isPresented: Binding(
                get: { session.pendingFileOffer != nil },
                set: { if !$0 { session.respondToFileOffer(accept: false) } }
            ),
            presenting: session.pendingFileOffer
        ) { _ in
            Button(QuietDeskText.text("接收并保存")) { session.respondToFileOffer(accept: true) }
            Button(QuietDeskText.text("拒绝"), role: .cancel) { session.respondToFileOffer(accept: false) }
        } message: { offer in
            let names = ListFormatter.localizedString(byJoining: Array(offer.names.prefix(3)))
            let size = Int64(clamping: offer.bytes).formatted(.byteCount(style: .file))
            Text(QuietDeskText.format("远端请求发送 %@（共 %@）：%@",
                                     QuietDeskText.count(offer.count, key: "%lld 项"), size, names))
        }
    }

    private var sessionInput: some View {
        sessionDialogs
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                setKeyboardMode(nil)
                session.cancelFileReview()
            }
            if phase == .background { session.sessionTools.stopRecording(reason: "应用已进入后台，录制已停止") }
            session.setSceneBackgrounded(phase != .active && !session.pictureFloating)
        }
        .onChange(of: session.effectiveCanControl) { _, canControl in
            if !canControl {
                setKeyboardMode(nil)
                releaseGameKeys()
                gameProfileSheet = false
                gameKeysEnabled = false
            }
        }
        .onChange(of: surfaceBlocked) { _, blocked in
            if blocked && connected { session.releaseAllInputs() }
        }
        .onChange(of: operationsVisible) { _, visible in
            if !visible { operationsClosing = false; startWithFiles = false }
        }
        .onChange(of: connected, initial: true) { _, isConnected in
            if isConnected && session.openFilesWhenReady {
                session.openFilesWhenReady = false
                if session.supportsClipboardSync && !session.requiresApplicationOnly {
                    startWithFiles = true
                    operationsVisible = true
                } else {
                    showMessage(QuietDeskText.text("对端未启用会话文件传输"), seconds: 5)
                }
            }
            if !isConnected {
                applicationSheet = false
                disconnectConfirmation = false
                operationsVisible = false
                gameProfileSheet = false
                gameKeysEnabled = false
                resizingWindow = false
                resizeID &+= 1
            }
        }
        .onChange(of: gameKeysActive) { _, active in
            if !active { releaseGameKeys() }
        }
        .onChange(of: landscape) { _, isLandscape in
            releaseGameKeys()
            guard !leavingSession else { return }
            // Only undo a successful in-session rotation on iPhone. Physical rotation,
            // iPad window changes and a second tap back to the original axis win.
            if let from = rotationRequestedFrom, from.isLandscape != isLandscape {
                rotationRequestedFrom = nil
                if UIDevice.current.userInterfaceIdiom == .phone {
                    returnOrientation = returnOrientation == nil ? from : nil
                }
                operationsVisible = false
            } else {
                returnOrientation = nil
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIWindow.didResignKeyNotification)) { note in
            if let window = note.object as? UIWindow, window === mapping.controller?.viewIfLoaded?.window {
                releaseGameKeys()
            }
        }
        .onChange(of: keyboardPresented) { _, presented in
            if !presented && keyboardMode == .inputMethod { setKeyboardMode(nil) }
        }
        .onChange(of: session.remoteApplications.confirmedSwitch) { _, id in
            if id != nil { zoomScale = 1 }
        }
        .onChange(of: session.touchMode) { _, _ in virtualMouseExpanded = false }
        .onChange(of: showVirtualMouse) { _, enabled in
            if !enabled { virtualMouseExpanded = false }
        }
    }

    var body: some View {
        sessionInput
        .onChange(of: session.lastDesktopActionError) { _, error in
            if let error { showMessage("操作失败：\(error)", seconds: 5) }
        }
        .onReceive(session.$fileReviewFailure) { failure in
            if let failure { showMessage(failure, seconds: 6) }
        }
        .onReceive(session.$relayBudgetWarning) { warning in
            if let warning { showMessage(warning, seconds: 8) }
        }
        .onReceive(session.$typingNotice) { notice in
            if let notice { showMessage(notice, seconds: 6) }
        }
        .onChange(of: session.lastUnlockResult) { _, result in
            if let result {
                let fallback = result.outcome == .unlocked ? "远端已成功解锁" :
                    (result.outcome == .notLocked ? "远端当前未处于锁屏状态" : "远端解锁失败")
                showMessage(session.savedUnlockPasswordRejected ? "保存的锁屏密码未能解锁，请在“安全”中重新设置自动解锁"
                            : result.error ?? fallback, seconds: 5)
            }
        }
        .onChange(of: session.lockReport) { _, report in
            if let report { showMessage(report, seconds: 6) }
        }
        .alert(QuietDeskText.text("远端电脑已锁屏"), isPresented: $session.autoUnlockOffered) {
            Button(QuietDeskText.text("取消"), role: .cancel) {}
            Button(QuietDeskText.text("解锁")) { session.unlockWithSavedPassword() }
        } message: {
            Text(QuietDeskText.text("是否使用保存的锁屏密码解锁？"))
        }
        .onChange(of: session.pushToTalk.error) { _, error in
            if let error { showMessage(error, seconds: 5) }
        }
        .onChange(of: session.remoteAudioError) { _, error in
            if let error { showMessage(error, seconds: 5) }
        }
        .onChange(of: session.sessionEffectsError) { _, error in
            if let error, !error.isEmpty { showMessage(error, seconds: 5) }
        }
        .onDisappear {
            restoreOrientation?()
            restoreOrientation = nil
            releaseGameKeys()
            notices = SessionNotices()
            screenshot = nil
            savingScreenshotID = nil
        }
    }

    private var activeScreenshotContext: MobileScreenshotContext? {
        guard scenePhase == .active, operationsVisible,
              mapping.controller?.viewIfLoaded?.window?.windowScene?.activationState == .foregroundActive
        else { return nil }
        return session.screenshotContext
    }

    private func prepareScreenshot() {
        guard screenshot == nil, savingScreenshotID == nil else { return }
        guard let context = activeScreenshotContext,
              let frame = mapping.controller?.screenshotFrame(for: context) else {
            showMessage("当前没有可确认的新鲜画面，请等待远端画面更新。", seconds: 5)
            return
        }
        screenshot = MobileSessionScreenshot(context: context, frame: frame)
    }

    private func saveScreenshot(_ request: MobileSessionScreenshot, in folder: URL) {
        savingScreenshotID = request.id
        Task { @MainActor in
            defer { if savingScreenshotID == request.id { savingScreenshotID = nil } }
            let png = await Task.detached(priority: .userInitiated) { request.pngData() }.value
            guard savingScreenshotID == request.id else { return }
            guard let png else {
                showMessage("无法将远端画面转换为 PNG。", seconds: 5)
                return
            }
            do {
                let filename = try await request.save(png, in: folder) {
                    savingScreenshotID == request.id ? activeScreenshotContext : nil
                }
                if savingScreenshotID == request.id { showMessage("已保存截图：\(filename)", seconds: 5) }
            } catch {
                if savingScreenshotID == request.id { showMessage("无法保存截图：\(error.localizedDescription)", seconds: 5) }
            }
        }
    }

    private func openGameProfile() {
        guard connected, session.effectiveCanControl, let id = session.gameKeyProfileID else { return }
        releaseGameKeys()
        bindingDevice = id
        bindingAttempt = session.attemptGeneration
        gameProfile = UserDefaults.standard.string(forKey: "session.gameKeys." + id)
            .flatMap(MobileGameKeyProfile.init) ?? .defaults
        gameProfileSheet = true
    }

    private var canEditGameKeys: Bool {
        connected && session.effectiveCanControl && bindingDevice != nil &&
            bindingDevice == session.gameKeyProfileID && bindingAttempt == session.attemptGeneration
    }

    private var gameProfileEditor: some View {
        MobileGameKeyPicker(profile: gameProfile, enabled: gameKeysEnabled, canControl: canEditGameKeys,
                            save: saveGameProfile) {
            guard canEditGameKeys else { return }
            releaseGameKeys()
            session.releaseAllInputs()
            session.selectCollaborationMode(.mouse)
            gameKeysEnabled.toggle()
            operationsVisible = false
            gameProfileSheet = false
        }
    }

    private func saveGameProfile(_ profile: MobileGameKeyProfile) -> Bool {
        guard canEditGameKeys, let id = bindingDevice else { return false }
        let key = "session.gameKeys." + id
        let text = profile.labels.joined(separator: " ")
        UserDefaults.standard.set(text, forKey: key)
        guard UserDefaults.standard.string(forKey: key) == text else { return false }
        releaseGameKeys()
        gameProfile = profile
        return true
    }

    private var gameKeyControls: some View {
        let names = MobileGameKeyDraft.actions.map(QuietDeskText.text)
        return HStack(spacing: 6) {
            ForEach(gameProfile.codes.indices, id: \.self) { index in
                if index == 4 { Spacer(minLength: 0) }
                MobileGameKeyButton(label: MobileGameKeyDraft.display(gameProfile.labels[index]), actionName: names[index]) { down in
                    let code = gameProfile.codes[index]
                    if down {
                        guard gameKeysActive, mapping.controller?.viewIfLoaded?.window?.isKeyWindow == true,
                              heldGameKeys.insert(code).inserted else { return }
                    } else {
                        guard heldGameKeys.remove(code) != nil else { return }
                    }
                    session.sendGameKey(code, down: down)
                }
                .frame(width: 44, height: 44)
            }
        }
        .padding(8)
    }

    private func releaseGameKeys() {
        guard !heldGameKeys.isEmpty else { return }
        heldGameKeys.removeAll()
        session.releaseAllInputs()
    }

    private func stageWithKeyboard(bottomInset: CGFloat) -> some View {
        let mouseActive = virtualMouseExpanded && showVirtualMouse && !controlsHidden && keyboardMode == nil &&
            !gameKeysActive && session.touchMode == .directTouch && session.collaboration.mode == .mouse &&
            session.effectiveCanControl
        return VStack(spacing: 0) {
            ZStack {
                MobileInteractiveStageRepresentable(
                    session: session,
                    mapping: mapping,
                    virtualMouseExpanded: mouseActive,
                    gameKeysActive: gameKeysActive,
                    surfaceBlocked: surfaceBlocked,
                    keyboardPresented: $keyboardPresented,
                    zoomScale: $zoomScale,
                    landscape: $landscape
                )
                .allowsHitTesting(!surfaceBlocked)
                if !gameKeysActive && session.collaboration.mode == .mouse && session.effectiveCanControl &&
                    (!surfaceBlocked || (mouseActive && operationsVisible)) && !controlsHidden && keyboardMode == nil &&
                    (session.touchMode == .directTouch || showPointerButtons) {
                    MobilePointerAids(session: session, mapping: mapping, landscape: landscape,
                                      expanded: $virtualMouseExpanded, virtualMouse: showVirtualMouse, blocked: surfaceBlocked)
                        .allowsHitTesting(!surfaceBlocked)
                        .accessibilityHidden(surfaceBlocked)
                }
                if session.remoteApplications.needsSelection { Color.black }
                if !leavingSession { connectionStatus }
                if session.remoteApplications.busy {
                    Color.black
                    ProgressView(QuietDeskText.text("正在切换画面…")).tint(.white).foregroundStyle(.white)
                }
                if operationsVisible {
                    MobileOperationsPanel(
                        session: session,
                        showVirtualMouse: $showVirtualMouse,
                        showPointerButtons: $showPointerButtons,
                        shortcutsVisible: $shortcutsVisible,
                        zoomScale: $zoomScale,
                        onDisconnect: { disconnectConfirmation = true },
                        onRotate: rotateSession,
                        onGameKeys: openGameProfile,
                        gameKeysActive: gameKeysEnabled,
                        onKeyboard: { setKeyboardMode(.inputMethod) },
                        onDismiss: dismissOperations,
                        onFullscreen: { operationsVisible = false; immersive = true },
                        onCompact: { resizeWindow(true) },
                        onPassword: { operationsVisible = false; passwordSheet = true },
                        onApplications: {
                            operationsVisible = false
                            setKeyboardMode(nil)
                            applicationSheet = true
                        },
                        onSystemAction: systemAction,
                        onMessage: { showMessage($0, seconds: 5) },
                        onScreenshot: session.screenshotContext != nil && savingScreenshotID == nil ? prepareScreenshot : nil,
                        startWithFiles: startWithFiles
                    )
                    .modifier(SessionPanelPresentation(landscape: landscape, closing: operationsClosing,
                                                       blocked: disconnectConfirmation || leavingSession,
                                                       dismiss: dismissOperations))
                    .opacity(disconnectConfirmation || leavingSession ? 0 : 1)
                    .transition(.identity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .top) { stageNotices.opacity(compact ? 0 : 1) }
            .overlay(alignment: .bottomLeading) {
                if gameKeysActive {
                    gameKeyControls.padding(.bottom, bottomInset)
                } else if connected && !operationsVisible && !controlsHidden && keyboardMode == nil {
                    collaborationControls.padding(.bottom, bottomInset)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if controlsHidden && !compact { showControlsButton.padding(.bottom, bottomInset) }
            }
            if let keyboardMode {
                keyboardPanel(keyboardMode)
            } else if shortcutsVisible && connected && !controlsHidden {
                MobileKeyboardAccessoryBar(session: session) { passwordSheet = true }
            }
        }
    }

    @ViewBuilder
    private var collaborationControls: some View {
        let available = MobileCollaboration.Mode.allCases.filter { session.collaboration.allows($0) }
        let canListen = session.collaboration.supportsReceivingTalk() &&
            session.sessionTools.allows([.view, .talkToViewer])
        let canTalk = session.collaboration.outboundTalkRevision() != nil
        if available.count > 1 || canListen || canTalk {
            HStack(spacing: 4) {
                if available.count > 1 {
                    Menu {
                        Picker(QuietDeskText.text("输入模式"), selection: Binding(get: { session.collaboration.mode },
                                                            set: session.selectCollaborationMode)) {
                            ForEach(available, id: \.self) { mode in Text(mode.rawValue).tag(mode) }
                        }
                        if session.collaboration.mode == .annotation {
                            Button(session.collaboration.marksEnabled ? "暂停画笔" : "继续画笔") {
                                session.collaboration.toggleMarker()
                            }
                            Button("清除我的标注", systemImage: "trash") { session.collaboration.clearInk() }
                        }
                    } label: {
                        Label(session.collaboration.mode == .annotation && !session.collaboration.marksEnabled
                              ? "标注已暂停" : session.collaboration.mode.rawValue, systemImage: "hand.point.up.left")
                            .padding(.horizontal, 12)
                            .frame(minHeight: 44)
                    }
                    .accessibilityLabel(QuietDeskText.text("输入模式"))
                    .accessibilityValue(session.collaboration.mode.rawValue)
                }
                if canListen {
                    Button(action: session.toggleCollaborationListening) {
                        Image(systemName: session.pushToTalk.listening ? "speaker.wave.2" : "speaker.slash")
                            .frame(width: 44, height: 44)
                    }
                    .accessibilityLabel(QuietDeskText.text(session.pushToTalk.listening ? "关闭远端对讲声音" : "播放远端对讲声音"))
                }
                if canTalk {
                    MobileTalkButton(talk: session.pushToTalk)
                }
            }
            .background(.regularMaterial, in: Capsule())
            .padding(8)
        }
    }

    private var visibleNotice: SessionNotices.Notice? {
        guard connected, !compact, scenePhase == .active, let notice = notices.current,
              !operationsVisible || notice.kind == .message else { return nil }
        return notice
    }

    private var stageNotices: some View {
        VStack(spacing: 0) {
            if session.remoteApplications.selection?.focused == false && session.canControl && !session.viewOnly
                && !operationsVisible && !session.remoteApplications.busy {
                Button { applicationSheet = true } label: {
                    Label(QuietDeskText.text("应用已失去焦点，请重新选择"), systemImage: "pause.circle")
                        .font(.caption.weight(.medium)).padding(10).background(.regularMaterial, in: Capsule())
                }
                .padding(.top, 6)
            }
            HStack(alignment: .top, spacing: 0) {
                let state = session.sessionTools.recordingState
                if state.canStop || state == .finalizing, let status = state.label {
                    Label(status, systemImage: "record.circle")
                        .font(.caption.weight(.semibold))
                        .padding(8).background(.regularMaterial, in: Capsule()).padding(8)
                        .allowsHitTesting(false)
                }
                let leading = statusOverlapsMouse
                if !leading { Spacer(minLength: 0) }
                if !operationsVisible { stageStatus }
                if leading { Spacer(minLength: 0) }
            }
            if let notice = visibleNotice {
                Group {
                    if notice.kind == .privacy {
                        HStack(spacing: 6) {
                            Label(notice.text, systemImage: "eye.slash.fill").font(.subheadline)
                            Button("不再提示") {
                                hidePrivacyNotice = true
                                notices.finish(notice.id)
                            }.font(.footnote.weight(.semibold)).frame(minHeight: 44)
                            Button { notices.finish(notice.id) } label: {
                                Image(systemName: "xmark").frame(width: 44, height: 44)
                            }.accessibilityLabel("关闭提醒")
                        }
                        .buttonStyle(.plain)
                        .padding(.leading, 12)
                        .background(MobilePalette.Session.message, in: RoundedRectangle(cornerRadius: 12))
                        .padding(.horizontal, 8)
                    } else {
                        SessionMessage(text: notice.text, color: notice.color)
                    }
                }
                .padding(.top, 6)
                .contentShape(Rectangle())
                .onTapGesture { notices.finish(notice.id) }
                .id(notice.id)
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: visibleNotice?.id)
        .onChange(of: connected && session.sessionEffects.privacy, initial: true) { _, enabled in
            if enabled && !hidePrivacyNotice {
                notices.add(.privacy, text: "隐私黑屏已开启", seconds: 7)
            } else { notices.remove(.privacy) }
        }
        .onChange(of: connected && session.cellularPath, initial: true) { _, enabled in
            if enabled { notices.add(.cellular, text: "当前使用移动网络，请留意流量消耗", seconds: 3.5) }
            else { notices.remove(.cellular) }
        }
        .task(id: visibleNotice?.id) {
            guard let notice = visibleNotice else { return }
            do { try await Task.sleep(for: .seconds(notice.seconds)) } catch { return }
            notices.finish(notice.id)
        }
    }

    // The zoom reset and the mouse close button must never share a hit target.
    private var statusOverlapsMouse: Bool {
        guard let tip = mapping.mouseTip, let size = mapping.controller?.viewIfLoaded?.bounds.size else { return false }
        let origin = MobileMouseGeometry.corner(for: tip, in: size)
        let close = MobileMouseGeometry.closeCenter(for: origin, in: size)
        return tip.y < stageStatusSize.height && close.x + 22 > size.width - stageStatusSize.width
    }

    @ViewBuilder
    private var stageStatus: some View {
        if connected && !controlsHidden && (session.viewOnly || !session.canControl || session.isPaused || session.isResuming || zoomScale > 1.02) {
            HStack(spacing: 8) {
                if session.isResuming {
                    Label("正在恢复画面…", systemImage: "arrow.clockwise")
                        .font(.caption).padding(.horizontal, 6).padding(.vertical, 5)
                } else if session.viewOnly || !session.canControl || session.isPaused {
                    Label(session.isPaused ? "画面已暂停" : QuietDeskText.text("仅观看"),
                          systemImage: session.isPaused ? "pause.circle" : "eye")
                        .font(.caption).padding(.horizontal, 6).padding(.vertical, 5)
                }
                if zoomScale > 1.02 {
                    Button { zoomScale = 1 } label: {
                        Label(String(format: "%.1f×", zoomScale), systemImage: "arrow.counterclockwise")
                            .font(.caption.weight(.semibold)).monospacedDigit()
                            .frame(minWidth: 44, minHeight: 44).padding(.horizontal, 10)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(QuietDeskText.text("重置画面缩放"))
                    .accessibilityValue(String(format: "%.1f×", zoomScale))
                    .accessibilityIdentifier("resetStageZoom")
                }
            }
            .foregroundStyle(.white)
            .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 10))
            .padding(8)
            .onGeometryChange(for: CGSize.self) { $0.size } action: { stageStatusSize = $0 }
        }
    }

    private func keyboardPanel(_ mode: KeyboardMode) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                ForEach(KeyboardMode.allCases, id: \.self) { item in
                    Button { setKeyboardMode(item) } label: {
                        VStack(spacing: 0) {
                            Spacer()
                            Text(item.rawValue).font(.system(size: tabSize))
                                .foregroundStyle(item == mode ? MobilePalette.Session.keyboardAccent : .white)
                            Spacer()
                            if item == mode {
                                Capsule().fill(MobilePalette.Session.keyboardAccent)
                                    .frame(height: 2)
                                    .matchedGeometryEffect(id: "keyboardSelection", in: keyboardTabs)
                            } else { Color.clear.frame(height: 2) }
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        .frame(maxWidth: .infinity, minHeight: 46)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier(item.rawValue)
                    .accessibilityAddTraits(item == mode ? .isSelected : [])
                }
                Button { setKeyboardMode(nil) } label: {
                    Image(systemName: "xmark").font(.system(size: 14, weight: .bold))
                        .foregroundStyle(MobilePalette.Session.keyboardTabs)
                        .frame(width: 26, height: 26)
                        .background(MobilePalette.Session.closeDisc, in: Circle())
                        .frame(width: 58, height: 46)
                }
                .buttonStyle(.plain).accessibilityLabel(QuietDeskText.text("收起键盘"))
            }
            .frame(height: 46).background(MobilePalette.Session.keyboardTabs)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: mode)
            if mode == .computer {
                MobileComputerKeyboard(session: session, compact: landscape) {
                    let names = session.usesWindowsKeyboard ? "Ctrl/Shift/Alt/Win" : "Control/Shift/Option/⌘"
                    showMessage("组合键模式：选择\(names)来使用组合键",
                                color: MobilePalette.Session.keyboardAccent, seconds: 2.5)
                }
            } else if shortcutsVisible {
                MobileKeyboardAccessoryBar(session: session) { passwordSheet = true }
            }
        }
    }

    private func setKeyboardMode(_ mode: KeyboardMode?) {
        if mode != nil { operationsVisible = false }
        keyboardMode = mode
        keyboardPresented = mode == .inputMethod
    }

    private func showMessage(_ text: String, color: Color = MobilePalette.Session.label, seconds: Double) {
        notices.add(.message, text: text, color: color, seconds: seconds)
    }

    private func systemAction(_ action: RemoteDesktopAction) {
        switch action {
        case .restartSystem: restartConfirmation = true
        case .shutDownSystem: shutdownConfirmation = true
        default: sendSystemAction(action)
        }
    }

    private func sendSystemAction(_ action: RemoteDesktopAction) {
        guard session.sendDesktopAction(action) else { return }
        operationsVisible = false
        if action == .restartSystem { showMessage("已发送重启请求", seconds: 2.5) }
        if action == .shutDownSystem { showMessage("已发送关机请求", seconds: 2.5) }
    }

    private func rotateSession() {
        guard rotationRequestedFrom == nil else { return }
        guard let scene = mapping.controller?.viewIfLoaded?.window?.windowScene,
              scene.activationState == .foregroundActive,
              scene.effectiveGeometry.interfaceOrientation != .unknown else {
            orientationMessage = "当前窗口无法切换方向。"
            return
        }
        let from = scene.effectiveGeometry.interfaceOrientation
        rotationRequestedFrom = from
        let target: UIInterfaceOrientationMask = from.isLandscape ? .portrait : .landscape
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: target)) { _ in
            Task { @MainActor in
                guard rotationRequestedFrom == from, !leavingSession else { return }
                rotationRequestedFrom = nil
                orientationMessage = "当前窗口无法切换方向。"
            }
        }
    }

    private var portraitToolbar: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                ScrollView(.horizontal) { portraitToolbarItems }
            } else {
                portraitToolbarItems.frame(height: 54)
            }
        }
        .background(MobilePalette.Session.bg.ignoresSafeArea(edges: .bottom))
    }

    private var portraitToolbarItems: some View {
        HStack(spacing: 0) {
            windowOverviewButton
            desktopButton
            keyboardButton
            operationButton
        }
        .frame(maxWidth: 560).frame(maxWidth: .infinity)
    }

    private var landscapeToolbar: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                ScrollView { landscapeToolbarItems }
            } else {
                landscapeToolbarItems
            }
        }
        .frame(width: dynamicTypeSize.isAccessibilitySize ? 126 : 68).frame(maxHeight: .infinity)
        .background(MobilePalette.Session.bg.ignoresSafeArea(edges: .trailing))
    }

    private var landscapeToolbarItems: some View {
        VStack(spacing: 0) {
            operationButton
            keyboardButton
            desktopButton
            windowOverviewButton
        }

    }

    @ViewBuilder private var windowOverviewButton: some View {
        if session.effectiveCanControl && session.supportsDesktopActions {
            toolbarButton("展示所有窗口", symbol: "rectangle.3.group") { session.sendDesktopAction(.missionControl) }
        }
    }
    @ViewBuilder private var desktopButton: some View {
        if session.effectiveCanControl && session.supportsShowDesktop {
            toolbarButton("显示桌面", symbol: "macwindow") { session.sendDesktopAction(.showDesktop) }
        }
    }
    private var keyboardButton: some View {
        toolbarButton("键盘", symbol: "keyboard") { setKeyboardMode(.inputMethod) }
            .disabled(!session.effectiveCanControl)
            .opacity(session.effectiveCanControl ? 1 : 0.46)
    }
    private var operationButton: some View {
        toolbarButton("操作", symbol: "switch.2", selected: operationsVisible) {
            setKeyboardMode(nil)
            if operationsVisible && !operationsClosing {
                dismissOperations()
            } else {
                operationsRevision &+= 1
                if operationsClosing {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.10)) { operationsClosing = false }
                } else {
                    operationsVisible = true
                }
            }
        }
    }

    private func dismissOperations() {
        guard operationsVisible, !operationsClosing else { return }
        operationsRevision &+= 1
        let revision = operationsRevision
        // Keep the input shield in place until the final frame, including interrupted transitions.
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18), completionCriteria: .removed) {
            operationsClosing = true
        } completion: {
            guard revision == operationsRevision, operationsClosing else { return }
            operationsVisible = false
            operationsClosing = false
        }
    }

    private func toolbarButton(_ title: String, symbol: String, selected: Bool = false,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: symbol).font(.system(size: 20)).accessibilityHidden(true)
                Text(QuietDeskText.text(title)).font(.system(size: toolbarLabelSize)).multilineTextAlignment(.center)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
            }
            .padding(dynamicTypeSize.isAccessibilitySize ? 8 : 0)
            .frame(minWidth: dynamicTypeSize.isAccessibilitySize ? 116 : 44, maxWidth: .infinity,
                   minHeight: 44, maxHeight: dynamicTypeSize.isAccessibilitySize ? nil : .infinity)
            .contentShape(Rectangle())
            .background(selected ? MobilePalette.Session.toolbarActive : .clear,
                        in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain).foregroundStyle(MobilePalette.Session.toolbarItem)
        .accessibilityLabel(QuietDeskText.text(title))
        .accessibilityIdentifier(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var showControlsButton: some View {
        Button { immersive = false } label: {
            Image(systemName: "switch.2").font(.system(size: 24)).frame(width: 40, height: 40)
                .background(MobilePalette.Session.launcher, in: Circle())
                .frame(width: 48, height: 48)
        }
        .buttonStyle(.plain).accessibilityLabel(QuietDeskText.text("显示工具栏"))
        .padding(.trailing, 8).padding(.bottom, 8)
    }

    @ViewBuilder
    private var connectionStatus: some View {
        switch session.phase {
        case .idle:
            connectingCard(QuietDeskText.text("正在建立加密连接"))
        case .connected:
            if session.remoteApplications.needsSelection {
                if !applicationSheet { connectingCard(QuietDeskText.text("请选择远程应用")) }
            } else if !session.hasPresentedDesktop {
                connectingCard(QuietDeskText.text(session.remoteApplications.applicationOnly ? "正在切换画面…" : "正在等待桌面画面"))
            }
        case .connecting(let attempt) where !session.awaitingIDConfirmation &&
            !session.requestingConnectionApproval && session.comparisonCode == nil:
            connectingCard(attempt <= 1 ? QuietDeskText.text("正在建立加密连接")
                   : QuietDeskText.count(attempt, key: "正在尝试第 %lld 次连接"))
        case .awaitingUnattendedPIN(let incorrect):
            statusCard(title, message: QuietDeskText.text(incorrect ? "无人值守安全密码不正确" : "输入无人值守安全密码"), progress: false) {
                SecureField(QuietDeskText.text("六位安全密码"), text: $unattendedPIN)
                    .keyboardType(.numberPad)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("mobile.unattendedPIN")
                Button(QuietDeskText.text("连接")) {
                    session.submitUnattendedPIN(unattendedPIN)
                    unattendedPIN = ""
                }
                .buttonStyle(SessionStatusButtonStyle(primary: true))
                .disabled(unattendedPIN.utf8.count != 6 || !unattendedPIN.utf8.allSatisfy { (48...57).contains($0) })
                Button(QuietDeskText.text("取消连接"), role: .cancel, action: closeSession)
                    .buttonStyle(SessionStatusButtonStyle(primary: false))
            }
        case .connecting(let attempt):
            statusCard(
                session.awaitingIDConfirmation ? QuietDeskText.text("等待对方确认") : session.requestingConnectionApproval
                    ? (session.comparisonCode != nil && !session.comparisonConfirmed ? QuietDeskText.text("确认本次连接") : QuietDeskText.text("等待对方同意连接"))
                    : (attempt <= 1 ? QuietDeskText.text("正在建立加密连接") : QuietDeskText.count(attempt, key: "正在尝试第 %lld 次连接")),
                message: session.comparisonCode.map { QuietDeskText.format("校验号 %@\n请与被控端核对。号码一致时，双方分别确认。", $0) }
                    ?? (session.awaitingIDConfirmation ? QuietDeskText.text("请对方在被控设备上确认连接。")
                        : session.requestingConnectionApproval ? QuietDeskText.text("正在向被控设备发起授权请求。")
                        : QuietDeskText.text("正在等待远端设备响应。")),
                progress: true
            ) {
                if session.comparisonCode != nil && !session.comparisonConfirmed {
                    Button(QuietDeskText.text("校验号一致"), action: session.confirmConnectionComparisonCode)
                        .buttonStyle(SessionStatusButtonStyle(primary: true))
                }
                Button(QuietDeskText.text("取消连接"), role: .cancel, action: closeSession)
                    .buttonStyle(SessionStatusButtonStyle(primary: false))
            }
        case .reconnecting(let attempt, let secondsRemaining, let reason):
            statusCard(QuietDeskText.text("连接中断，正在重连"), message: QuietDeskText.secondsUntilRetry(secondsRemaining, attempt: attempt) + "\n" + QuietDeskText.text(reason), progress: true) {
                statusActions(retry: QuietDeskText.text("立即重连"), exit: QuietDeskText.text("退出会话"))
            }
        case .ended(let reason):
            statusCard(QuietDeskText.text("连接已结束"), message: QuietDeskText.text(reason), progress: false) {
                if session.needsIDCode && session.idAddress != nil {
                    HStack(spacing: 8) {
                        Button(QuietDeskText.text("返回列表"), role: .cancel, action: closeSession)
                            .buttonStyle(SessionStatusButtonStyle(primary: false))
                        Button(QuietDeskText.text("输入验证码")) { leaveSession(onEnterIDCode) }
                            .buttonStyle(SessionStatusButtonStyle(primary: true))
                    }
                } else {
                    statusActions(retry: QuietDeskText.text("重新连接"), exit: QuietDeskText.text("返回列表"))
                }
            }
        }
    }

    private func connectingCard(_ label: String) -> some View {
        VStack(spacing: 8) {
            Spacer(minLength: 0)
            HStack(spacing: 12) {
                ProgressView().tint(.white).accessibilityHidden(true)
                Text(label)
                    .font(.system(size: statusMessageSize, weight: .medium))
                    .multilineTextAlignment(.center)
                    .accessibilityFocused($connectionStatusFocused)
                    .accessibilityIdentifier("mobile.connectionProgress")
            }
            .padding(.horizontal, 22).padding(.vertical, 18)
            .background(MobilePalette.Session.panel, in: RoundedRectangle(cornerRadius: 16))
            .padding(.top, 36)
            Spacer(minLength: 0)
            Button(QuietDeskText.text("取消连接"), role: .cancel, action: closeSession)
                .buttonStyle(SessionStatusButtonStyle(primary: false))
                .frame(maxWidth: 196).padding(.bottom, 20)
                .accessibilityIdentifier("mobile.cancelConnection")
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
        .onChange(of: label, initial: true) { _, _ in connectionStatusFocused = true }
    }

    private func statusCard<Actions: View>(_ title: String, message: String, progress: Bool,
                                            @ViewBuilder actions: () -> Actions) -> some View {
        ViewThatFits(in: .vertical) {
            statusCardBody(title, message: message, progress: progress, actions: actions)
            ScrollView { statusCardBody(title, message: message, progress: progress, actions: actions) }
        }
        .frame(maxWidth: 338).padding(.horizontal, 18)
        .onChange(of: title, initial: true) { _, _ in connectionStatusFocused = true }
    }

    private func statusCardBody<Actions: View>(_ title: String, message: String, progress: Bool,
                                                @ViewBuilder actions: () -> Actions) -> some View {
        VStack(spacing: 10) {
            if progress { ProgressView().tint(.white).accessibilityHidden(true) }
            else { Image(systemName: "exclamationmark.circle").font(.title2).accessibilityHidden(true) }
            Text(title).font(.system(size: statusTitleSize, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
                .accessibilityFocused($connectionStatusFocused)
            Text(message).font(.system(size: statusMessageSize)).foregroundStyle(MobilePalette.Session.secondary)
            actions()
        }
        .multilineTextAlignment(.center).padding(16).frame(maxWidth: .infinity)
        .background(MobilePalette.Session.panel, in: RoundedRectangle(cornerRadius: 14))
    }

    private func statusActions(retry: String, exit: String) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
        return layout {
            Button(exit, role: .cancel, action: closeSession).buttonStyle(SessionStatusButtonStyle(primary: false))
            Button(retry) { session.retryNow() }.buttonStyle(SessionStatusButtonStyle(primary: true))
        }
    }
}

private struct MobileTalkButton: View {
    @ObservedObject var talk: MobilePushToTalk
    @GestureState private var held = false
    @State private var attempted = false

    var body: some View {
        Label(talk.transmitting ? "松开静音" : "按住说话", systemImage: talk.transmitting ? "mic.fill" : "mic.slash")
            .font(.footnote.weight(.semibold))
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .updating($held) { _, pressed, _ in pressed = true }
                .onChanged { _ in
                    guard !attempted else { return }
                    attempted = true
                    talk.hold()
                }
                .onEnded { _ in stop() })
            .onChange(of: held) { _, value in if !value { stop() } }
            .onDisappear(perform: stop)
            .accessibilityAddTraits(.isButton)
            .accessibilityHint("持续按住时发送麦克风声音")
    }

    private func stop() {
        attempted = false
        talk.release()
    }
}

private struct SessionStatusButtonStyle: ButtonStyle {
    let primary: Bool
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.subheadline.weight(.semibold))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(primary ? MobilePalette.Session.accent : MobilePalette.Session.card,
                        in: RoundedRectangle(cornerRadius: 10))
            .opacity(configuration.isPressed ? 0.75 : 1)
    }
}
private struct MobileGameKeyButton: UIViewRepresentable {
    let label: String
    let actionName: String
    let edge: (Bool) -> Void

    func makeUIView(context: Context) -> KeyButton {
        let button = KeyButton(type: .system)
        var config = UIButton.Configuration.filled()
        config.contentInsets = .zero
        config.baseBackgroundColor = .darkGray
        config.baseForegroundColor = .white
        button.configuration = config
        button.titleLabel?.adjustsFontSizeToFitWidth = true
        button.titleLabel?.minimumScaleFactor = 0.65
        return button
    }

    func updateUIView(_ button: KeyButton, context: Context) {
        button.configuration?.title = label
        button.accessibilityLabel = actionName + " " + label
        button.edge = edge
    }

    final class KeyButton: UIButton {
        var edge: ((Bool) -> Void)?

        override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
            guard touch.type == .direct else { return false }
            edge?(true)
            return super.beginTracking(touch, with: event)
        }

        override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
            edge?(false)
            super.endTracking(touch, with: event)
        }

        override func cancelTracking(with event: UIEvent?) {
            edge?(false)
            super.cancelTracking(with: event)
        }

        override func accessibilityActivate() -> Bool {
            edge?(true)
            edge?(false)
            return true
        }
    }
}

#endif
