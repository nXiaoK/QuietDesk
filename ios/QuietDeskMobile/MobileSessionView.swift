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
    @State private var shortcutsVisible = false
    @State private var keyboardPresented = false
    @State private var keyboardMode: KeyboardMode?
    @State private var landscape = false
    @State private var zoomScale: CGFloat = 1
    @State private var showVirtualMouse = true
    @State private var virtualMouseExpanded = false
    @State private var showPointerButtons = true
    @State private var operationsVisible = false
    @State private var screenshot: MobileSessionScreenshot?
    @State private var savingScreenshotID: UUID?
    @State private var gameKeysEnabled = false
    @State private var gameProfileSheet = false
    @State private var gameProfile = MobileGameKeyProfile.defaults
    @State private var gameProfileText = MobileGameKeyProfile.defaultText
    @State private var heldGameKeys: Set<UInt16> = []
    @State private var passwordSheet = false
    @State private var unattendedPIN = ""
    @State private var orientationMessage: String?
    @State private var disconnectConfirmation = false
    @State private var restartConfirmation = false
    @State private var shutdownConfirmation = false
    @State private var message: String?
    @State private var messageColor = MobilePalette.Session.label
    @State private var messageTask: Task<Void, Never>?
    @ScaledMetric(relativeTo: .body) private var tabSize: CGFloat = 17
    @ScaledMetric(relativeTo: .footnote) private var toolbarLabelSize: CGFloat = 11
    @ScaledMetric(relativeTo: .body) private var statusTitleSize: CGFloat = 18
    @ScaledMetric(relativeTo: .footnote) private var statusMessageSize: CGFloat = 14

    @AccessibilityFocusState private var connectionStatusFocused: Bool
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var connected: Bool { session.phase == .connected }
    private var controlsHidden: Bool { connected && immersive }
    private var title: String { session.hostName.isEmpty ? QuietDeskText.text("远程桌面") : session.hostName }

    private var surfaceBlocked: Bool {
        !connected || scenePhase != .active || operationsVisible || passwordSheet || gameProfileSheet ||
            screenshot != nil || disconnectConfirmation || restartConfirmation || shutdownConfirmation ||
            orientationMessage != nil || session.pendingFileOffer != nil || session.autoUnlockOffered
    }

    private var gameKeysActive: Bool {
        gameKeysEnabled && session.effectiveCanControl && !surfaceBlocked &&
            keyboardMode == nil && session.collaboration.mode == .mouse
    }

    var body: some View {
        GeometryReader { geometry in
            let showToolbar = connected && !controlsHidden && keyboardMode == nil
            let side = landscape && showToolbar
            let layout = side ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            layout {
                stageWithKeyboard(window: geometry.size)
                if showToolbar {
                    if side { landscapeToolbar }
                    else { portraitToolbar }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(MobilePalette.Session.bg.ignoresSafeArea())
        .foregroundStyle(MobilePalette.Session.label)
        .preferredColorScheme(.dark)
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .tint(MobilePalette.Session.accent)
        .sheet(item: $screenshot) { request in
            MobileSessionFolderPicker { folder in
                guard screenshot?.id == request.id else { return }
                screenshot = nil
                if let folder { saveScreenshot(request, in: folder) }
            }
        }
        .sheet(isPresented: $passwordSheet) { MobileSecurePasswordSheet(session: session) }
        .sheet(isPresented: $gameProfileSheet) { gameProfileEditor }
        .confirmationDialog(QuietDeskText.text("结束远控会话？"), isPresented: $disconnectConfirmation, titleVisibility: .visible) {
            Button(QuietDeskText.text("断开连接"), role: .destructive, action: onClose)
            Button(QuietDeskText.text("取消"), role: .cancel) {}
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
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { setKeyboardMode(nil) }
            if phase == .background { session.sessionTools.stopRecording(reason: "应用已进入后台，录制已停止") }
            session.setSceneBackgrounded(phase != .active)
        }
        .onChange(of: session.effectiveCanControl) { _, canControl in
            if !canControl { setKeyboardMode(nil) }
        }
        .onChange(of: surfaceBlocked) { _, blocked in
            if blocked && connected { session.releaseAllInputs() }
        }
        .onChange(of: connected) { _, isConnected in
            if !isConnected { operationsVisible = false; gameKeysEnabled = false }
        }
        .onChange(of: gameKeysActive) { _, active in
            if !active { releaseGameKeys() }
        }
        .onChange(of: landscape) { _, _ in releaseGameKeys() }
        .onReceive(NotificationCenter.default.publisher(for: UIWindow.didResignKeyNotification)) { note in
            if let window = note.object as? UIWindow, window === mapping.controller?.viewIfLoaded?.window {
                releaseGameKeys()
            }
        }
        .onChange(of: keyboardPresented) { _, presented in
            if !presented && keyboardMode == .inputMethod { setKeyboardMode(nil) }
        }
        .onChange(of: session.touchMode) { _, _ in virtualMouseExpanded = false }
        .onChange(of: session.lastDesktopActionError) { _, error in
            if let error { showMessage("操作失败：\(error)", seconds: 5) }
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
            releaseGameKeys()
            messageTask?.cancel()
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
        guard let id = session.gameKeyProfileID else { return }
        gameProfile = UserDefaults.standard.string(forKey: "session.gameKeys." + id)
            .flatMap(MobileGameKeyProfile.init) ?? .defaults
        gameProfileText = gameProfile.labels.joined(separator: " ")
        gameProfileSheet = true
    }

    private var gameProfileEditor: some View {
        NavigationStack {
            Form {
                Section("预览 · 物理键位置") {
                    let actions = ["前进", "左移", "后退", "右移", "左转", "右转"]
                    ForEach(actions.indices, id: \.self) { index in
                        LabeledContent(actions[index], value: gameProfile.labels[index])
                    }
                }
                Section("导入键位") {
                    TextField("六个键，以空格分隔", text: $gameProfileText)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                    Text("可用 A–Z、0–9、UP、LEFT、DOWN、RIGHT、SPACE")
                    Button("导入") {
                        if let profile = MobileGameKeyProfile(gameProfileText) { saveGameProfile(profile) }
                    }
                    .disabled(MobileGameKeyProfile(gameProfileText) == nil)
                    Button("恢复默认") { saveGameProfile(.defaults) }
                }
                Button(gameKeysEnabled ? "暂停游戏键位" : "启用游戏键位") {
                    session.releaseAllInputs()
                    session.selectCollaborationMode(.mouse)
                    gameKeysEnabled.toggle()
                    operationsVisible = false
                    gameProfileSheet = false
                }
                .disabled(!session.effectiveCanControl)
            }
            .navigationTitle("游戏触屏键位")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("完成") { gameProfileSheet = false } }
        }
    }

    private func saveGameProfile(_ profile: MobileGameKeyProfile) {
        guard let id = session.gameKeyProfileID else { return }
        releaseGameKeys()
        gameProfile = profile
        gameProfileText = profile.labels.joined(separator: " ")
        UserDefaults.standard.set(gameProfileText, forKey: "session.gameKeys." + id)
    }

    private var gameKeyControls: some View {
        let names = ["前进", "左移", "后退", "右移", "左转", "右转"]
        return HStack(spacing: 6) {
            ForEach(gameProfile.codes.indices, id: \.self) { index in
                if index == 4 { Spacer(minLength: 0) }
                MobileGameKeyButton(label: gameProfile.labels[index], actionName: names[index]) { down in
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

    private func stageWithKeyboard(window: CGSize) -> some View {
        VStack(spacing: 0) {
            ZStack {
                MobileInteractiveStageRepresentable(
                    session: session,
                    mapping: mapping,
                    virtualMouseExpanded: virtualMouseExpanded && showVirtualMouse && !controlsHidden && keyboardMode == nil && !gameKeysActive,
                    gameKeysActive: gameKeysActive,
                    surfaceBlocked: surfaceBlocked,
                    keyboardPresented: $keyboardPresented,
                    zoomScale: $zoomScale,
                    landscape: $landscape
                )
                .allowsHitTesting(!surfaceBlocked)
                if !gameKeysActive && session.collaboration.mode == .mouse && session.effectiveCanControl && !surfaceBlocked && !controlsHidden && keyboardMode == nil &&
                    ((session.touchMode == .directTouch && showVirtualMouse) ||
                     (session.touchMode == .trackpad && showPointerButtons)) {
                    MobilePointerAids(session: session, mapping: mapping, landscape: landscape,
                                      expanded: $virtualMouseExpanded, virtualMouse: showVirtualMouse)
                }
                connectionStatus
                if operationsVisible {
                    Color.clear.contentShape(Rectangle())
                        .onTapGesture { operationsVisible = false }
                    MobileOperationsPanel(
                        session: session,
                        showVirtualMouse: $showVirtualMouse,
                        showPointerButtons: $showPointerButtons,
                        shortcutsVisible: $shortcutsVisible,
                        zoomScale: $zoomScale,
                        onDisconnect: { disconnectConfirmation = true },
                        onRotate: rotateSession,
                        onGameKeys: openGameProfile,
                        onFullscreen: { operationsVisible = false; immersive = true },
                        onPassword: { operationsVisible = false; passwordSheet = true },
                        onSystemAction: systemAction,
                        onMessage: { showMessage($0, seconds: 5) },
                        onScreenshot: session.screenshotContext != nil && savingScreenshotID == nil ? prepareScreenshot : nil
                    )
                    .frame(width: landscape ? min(390, max(290, window.width * 0.34)) : nil,
                           height: landscape ? nil : max(300, window.height * 0.36))
                    .frame(maxWidth: .infinity, maxHeight: .infinity,
                           alignment: landscape ? .trailing : .bottom)
                    .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .topTrailing) { stageStatus }
            .overlay(alignment: .bottomLeading) {
                if gameKeysActive {
                    gameKeyControls
                } else if connected && !operationsVisible && !controlsHidden && keyboardMode == nil {
                    collaborationControls
                }
            }
            .overlay(alignment: .topLeading) {
                let state = session.sessionTools.recordingState
                if state.canStop || state == .finalizing, let status = state.label {
                    Label(status, systemImage: "record.circle")
                        .font(.caption.weight(.semibold))
                        .padding(8)
                        .background(.regularMaterial, in: Capsule())
                        .padding(8)
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if controlsHidden { showControlsButton }
            }
            .overlay(alignment: .bottom) {
                if let message {
                    SessionMessage(text: message, color: messageColor).padding(.bottom, 12)
                }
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
                    Button(String(format: "%.1f× 重置", zoomScale)) { zoomScale = 1 }
                        .font(.caption.weight(.semibold)).frame(minHeight: 44).padding(.horizontal, 6)
                }
            }
            .foregroundStyle(MobilePalette.Session.toolbarItem)
            .background(MobilePalette.Session.pointerDisc, in: RoundedRectangle(cornerRadius: 9))
            .padding(8)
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
                                Rectangle().fill(MobilePalette.Session.keyboardAccent).frame(height: 2)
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
        messageTask?.cancel()
        message = text
        messageColor = color
        messageTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { message = nil }
        }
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
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) else { return }
        let target: UIInterfaceOrientationMask = scene.effectiveGeometry.interfaceOrientation.isLandscape ? .portrait : .landscape
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: target)) { _ in
            Task { @MainActor in orientationMessage = "当前窗口无法切换方向。" }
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
            withAnimation(.easeInOut(duration: 0.15)) { operationsVisible.toggle() }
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
        case .idle, .connected: EmptyView()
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
                Button(QuietDeskText.text("取消连接"), role: .cancel, action: onClose)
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
                        : session.accountLinesReconnecting ? QuietDeskText.text("正在重连账号线路…")
                        : QuietDeskText.text("正在等待远端设备响应。")),
                progress: true
            ) {
                if session.comparisonCode != nil && !session.comparisonConfirmed {
                    Button(QuietDeskText.text("校验号一致"), action: session.confirmConnectionComparisonCode)
                        .buttonStyle(SessionStatusButtonStyle(primary: true))
                }
                Button(QuietDeskText.text("取消连接"), role: .cancel, action: onClose)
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
                        Button(QuietDeskText.text("返回列表"), role: .cancel, action: onClose)
                            .buttonStyle(SessionStatusButtonStyle(primary: false))
                        Button(QuietDeskText.text("输入验证码"), action: onEnterIDCode)
                            .buttonStyle(SessionStatusButtonStyle(primary: true))
                    }
                } else {
                    statusActions(retry: QuietDeskText.text("重新连接"), exit: QuietDeskText.text("返回列表"))
                }
            }
        }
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
            Button(exit, role: .cancel, action: onClose).buttonStyle(SessionStatusButtonStyle(primary: false))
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
