import AppKit
import QuietDeskCore

extension RPC.Chord {
    init(_ combo: KeyboardShortcutCombo) {
        typealias Key = KeyboardShortcutCombo
        self.init(key: combo.keyCode, ctrl: combo.modifiers & Key.controlMask != 0,
                  alt: combo.modifiers & Key.optionMask != 0, shift: combo.modifiers & Key.shiftMask != 0,
                  meta: combo.modifiers & Key.commandMask != 0)
    }

    var native: KeyboardShortcutCombo? {
        typealias Key = KeyboardShortcutCombo
        var flags: UInt64 = 0
        if ctrl { flags |= Key.controlMask }
        if alt { flags |= Key.optionMask }
        if shift { flags |= Key.shiftMask }
        if meta { flags |= Key.commandMask }
        return Key(keyCode: key, flags: flags)
    }
}

extension WorkspacePanels {
    func preferences(_ models: DeskModels) -> RPC.SettingsState {
        let viewer = models.viewer
        let value = RPC.MacPreferences(scaling: viewer.canvasScalingMode.rawValue, resize: viewer.windowFollowsPicture,
                                       cursor: viewer.lowLatencyCursorEnabled, audio: viewer.remoteAudioEnabled,
                                       idle: !viewer.disableIdleAutoPause, strategy: viewer.canDialRelay ? viewer.relayStrategy.rawValue : nil)
        let prefs = viewer.shortcutPreferences
        let bindings = LocalControlShortcut.allCases.map { action in
            let combo = prefs.combo(for: action)
            return RPC.Binding(id: action.rawValue, name: QuietDeskText.text(action.title),
                               chord: combo.map(RPC.Chord.init), display: combo?.displayString)
        }
        let exceptions = prefs.localExceptions.map { combo in
            RPC.Binding(id: rowID("exception:\(combo.keyCode):\(combo.modifiers)"), name: combo.displayString,
                        chord: .init(combo), display: combo.displayString)
        }
        let sessions = models.activeSessionSummaries.filter(\.connected).map { RPC.OptionName(id: $0.id.uuidString, name: $0.title) }
        return .init(mac: value, qualities: [], bindings: bindings, exceptions: exceptions,
                     exceptionLimit: SystemShortcutPreferences.maximumExceptions, canClear: true, sessions: sessions,
                     privacy: sessionPrivacy(models))
    }

    func changePreferences(_ operation: RPC.Operation, _ models: DeskModels) throws {
        let viewer = models.viewer
        let invalid = RPC.Failure.invalid("chord", t("请按下带修饰键的组合键，或使用 F1–F20。", "Press a modifier with a key, or use F1–F20."))
        switch operation {
        case .openReceivedFiles: viewer.openReceivedFiles()
        case .saveMacPreferences(let input):
            guard let scaling = RemoteCanvasScalingMode(rawValue: input.scaling) else {
                throw RPC.Failure.invalid("scaling", t("请选择缩放方式。", "Choose a scaling mode."))
            }
            guard viewer.canDialRelay == (input.strategy != nil) else { throw RPC.Failure.stale }
            if let raw = input.strategy {
                guard let strategy = RelayConnectionStrategy(rawValue: raw) else {
                    throw RPC.Failure.invalid("strategy", t("请选择连接策略。", "Choose a connection strategy."))
                }
                viewer.relayStrategy = strategy
                UserDefaults.standard.set(raw, forKey: "relayStrategy")
            }
            viewer.canvasScalingMode = scaling
            viewer.windowFollowsPicture = input.resize
            viewer.lowLatencyCursorEnabled = input.cursor
            if viewer.remoteAudioEnabled != input.audio { viewer.setRemoteAudioEnabled(input.audio) }
            if viewer.disableIdleAutoPause == input.idle { viewer.setDisableIdleAutoPause(!input.idle) }
            message = t("设置已保存。", "Settings saved.")
        case .resetShortcuts: viewer.resetShortcutPreferences()
        case .assignShortcut(let input):
            guard let action = LocalControlShortcut(rawValue: input.id) else { throw RPC.Failure.stale }
            if let value = input.chord, value.native == nil { throw invalid }
            viewer.setLocalFunctionShortcut(input.chord?.native, for: action)
        case .addException(let chord):
            guard let combo = chord.native else { throw invalid }
            guard viewer.addLocalShortcutException(combo) else {
                throw RPC.Failure.invalid("chord", t("例外已存在或数量已达上限。", "Duplicate shortcut or exception limit reached."))
            }
        case .removeException(let chord):
            guard let combo = chord.native, viewer.shortcutPreferences.localExceptions.contains(combo) else { throw RPC.Failure.stale }
            viewer.removeLocalShortcutException(combo)
        default: try changePrivacy(operation, models)
        }
    }

    func updateState(_ updates: UpdateController) -> RPC.UpdateState {
        var steps = [RPC.UpdateStep]()
        var details = [updates.completionNotice, updates.message, updates.manifest?.notes].compactMap { $0 }.filter { !$0.isEmpty }
        if let manifest = updates.manifest, updates.state == .available {
            let bytes = updates.downloadSize(for: manifest)
            details.append(t("下载大小", "Download size") + " · " + ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
        }
        if updates.state == .downloading {
            let size = { (n: Int64) in ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
            details.append(size(updates.receivedBytes) + (updates.totalBytes.map { " / " + size($0) } ?? ""))
        }
        if updates.usesAdHocSignature {
            details.append(t("当前版本使用临时签名。更新后请核对屏幕录制与辅助功能权限。",
                             "This build is ad hoc signed. Check screen recording and accessibility permissions after updating."))
        }
        if [.checking, .downloading, .verifying, .ready].contains(updates.state) { steps.append(.cancel) }
        if !updates.busy, updates.manifest != nil || updates.manualReleaseURL != nil { steps.append(.openRelease) }
        let version = updates.manifest?.version
        if !updates.busy, version != nil {
            steps.append(.later)
            if updates.state != .ready { steps.append(.skip) }
            if updates.needsManualInstall && updates.state == .ready { steps.append(.reveal) }
            else if !updates.needsManualInstall && updates.requiredSystemVersion == nil {
                if updates.state != .ready { steps.append(.download) }
                steps.append(.install)
            }
        } else if !updates.busy && updates.enabled { steps.append(.check) }
        if updates.canChangeChannel { steps.append(updates.channel == .stable ? .useBeta : .useStable) }
        let connected = updates.session.hasHostConnection
        let target = rowID("update:\(updates.channel.rawValue):\(version ?? ""):\(updates.state):\(String(describing: updates.session.hostConnectionID)):\(connected)")
        return .init(target: target, version: version, details: details.joined(separator: "\n"), connected: connected,
                     steps: steps, restarts: steps.contains(.install),
                     automatic: .init(check: updates.autoCheckPreference == true, install: updates.autoInstallPreference),
                     channel: updates.channel.rawValue)
    }

    func changeUpdates(_ operation: RPC.Operation, _ updates: UpdateController) throws {
        switch operation {
        case .setAutoUpdate(let input):
            let turnOff = updates.autoCheckPreference == true && !input.check
            if input.check != updates.autoCheckPreference { updates.setAutomaticChecks(input.check) }
            if !turnOff && input.install != updates.autoInstallPreference { updates.setAutomaticInstall(input.install) }
        case .updateApp(let action):
            let live = updateState(updates)
            guard live.target == action.target, live.steps.contains(action.step) else { throw RPC.Failure.stale }
            switch action.step {
            case .useBeta: updates.setChannel(.beta)
            case .useStable: updates.setChannel(.stable)
            case .cancel: updates.cancel()
            case .openRelease: updates.openRelease()
            case .later: updates.later(); dismiss()
            case .skip: updates.skip()
            case .reveal: updates.revealPreparedApplication()
            case .download: updates.download()
            case .install:
                if live.connected { updates.downloadAndInstallDisconnectingHost() }
                else { updates.downloadAndInstall() }
            case .check: updates.check(presentWindow: false)
            case .apply: throw RPC.Failure.stale
            }
        default: throw RPC.Failure.stale
        }
    }
}
