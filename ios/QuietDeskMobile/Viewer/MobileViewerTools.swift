import Foundation
import QuietDeskCore

extension MobileViewerSession {
    func permitsSessionOperation(_ permission: SessionPermission) -> Bool {
        guard !awaitingCapabilityOffer else { return false }
        if extensions?.capabilities?.negotiated.contains(.sessionPermissions) == true {
            return sessionTools.allows(permission)
        }
        return true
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

    func offerAutoUnlockIfLocked() {
        guard !viewOnly, remoteScreenLocked, supportsSessionUnlock, canControl, autoUnlock != .off else { return }
        if autoUnlock == .direct { unlockWithSavedPassword() } else { autoUnlockOffered = true }
    }

    public func supportsDesktopAction(_ action: RemoteDesktopAction) -> Bool {
        guard !remoteApplications.scoped, supportsDesktopActions else { return false }
        switch action {
        case .previousSpace, .nextSpace, .missionControl: return true
        case .showDesktop: return supportsShowDesktop
        case .lockScreen: return supportsLockScreenAction && permitsSessionOperation(.power)
        case .restartSystem: return supportsRestartSystem && permitsSessionOperation(.power)
        case .shutDownSystem: return supportsShutDownSystem && permitsSessionOperation(.power)
        }
    }

    public var supportsAnySystemQuickAction: Bool {
        supportsDesktopAction(.lockScreen) || supportsDesktopAction(.restartSystem) || supportsDesktopAction(.shutDownSystem)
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

    func refreshCollaboration(allowListening: Bool = true) {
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

    func updateCollaborationGeometry(_ state: VideoStreamState?) {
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

    func bindClipboard(to peer: Peer, generation: UInt64) {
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
                self.receivedFileOffer(offer)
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
}
