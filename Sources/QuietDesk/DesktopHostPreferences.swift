import AppKit
import QuietDeskCore

extension WorkspacePanels {
    func permissionState(_ models: DeskModels) -> RPC.PermissionState {
        permissionGuide = models.services.permissionGuide
        let host = models.host, viewer = models.viewer
        let bundle = Bundle.main.bundleURL
        return .init(capture: host.localScreenRecording, accessibility: host.localAccessibility, monitoring: viewer.localInputMonitoring,
                     allowsControl: host.hostAllowsRemoteControl, capsEnabled: viewer.capsLockEnabled, capsRunning: viewer.capsLockRunning,
                     active: host.active, location: bundle.pathExtension.lowercased() == "app" ? bundle.path : nil)
    }

    func handlePermission(_ action: RPC.PermissionAction, _ models: DeskModels) throws {
        switch action {
        case .recheck:
            for model in models.all {
                model.refreshPermissions(checkScreenCapture: model.mode == .host, retryCapsLock: model.mode == .viewer)
            }
        case .reveal:
            let bundle = Bundle.main.bundleURL
            guard bundle.pathExtension.lowercased() == "app" else { throw RPC.Failure.stale }
            NSWorkspace.shared.activateFileViewerSelecting([bundle])
        case .screenRecording:
            models.releaseAllViewerControls()
            models.host.openScreenPermission()
        case .accessibility:
            models.releaseAllViewerControls()
            models.host.requestAccessibility()
        case .inputMonitoring:
            models.releaseAllViewerControls()
            models.viewer.requestInputMonitoring()
        }
    }

    func qualityState(_ host: DeskModel) -> RPC.QualityState {
        let settings = host.settings
        let edges = StreamSettings.longestEdges, rates = StreamSettings.frameRates, bits = StreamSettings.bitRates
        let current = SessionQualityPreset.matching(settings, longestEdges: edges, frameRates: rates, bitRates: bits)
        var presets = [RPC.OptionName(id: "automatic", name: t("自动（按线路）", "Automatic by route"))]
        presets += SessionQualityPreset.sharingPresets.map {
            let titles: [SessionQualityPreset: String] = [.dataSaver: "Economy", .clearOffice: "Clear office", .highRefresh: "High refresh", .original: "Original"]
            return RPC.OptionName(id: $0.rawValue, name: t($0.title, titles[$0] ?? $0.title))
        }
        presets.append(.init(id: "custom", name: t("自定义", "Custom")))
        let selected = host.chosenSettings == nil ? "automatic" : current?.rawValue ?? "custom"
        let quality = RPC.QualityPrefs(preset: selected, edge: settings.longestEdge, fps: settings.framesPerSecond, bitrate: settings.megabits)
        let background = RPC.BackgroundPrefs(login: host.loginEnabled, autoShare: host.autoStartSharing,
                                             preventSleep: host.preventHostSleepOnExternalPower, minimize: host.minimizeAtLogin,
                                             bonjour: host.lanDiscoveryAdvertiseEnabled)
        return .init(quality: quality, presets: presets, edges: edges, frameRates: rates, bitrates: bits, nativeEdge: StreamSettings.nativeLongestEdge,
                     background: background, editable: !host.loginNeedsApproval, needsApproval: host.loginNeedsApproval)
    }

    func changeQuality(_ operation: RPC.Operation, _ host: DeskModel) throws {
        switch operation {
        case .setQuality(let input):
            if let settings = try checkedQuality(input) { host.settings = settings }
            else { host.useAutomaticDefaultQuality() }
            message = t("画质设置已保存。", "Quality settings saved.")
        case .manageLoginItems where host.loginNeedsApproval: LaunchSettings.openSettings()
        case .setBackground(let input):
            guard let minimize = input.minimize, let bonjour = input.bonjour, input.lock == nil else { throw RPC.Failure.stale }
            if input.login != host.loginEnabled {
                guard !host.loginNeedsApproval else { throw RPC.Failure.stale }
                host.setLoginEnabled(input.login)
            }
            host.autoStartSharing = input.autoShare
            host.minimizeAtLogin = minimize
            host.preventHostSleepOnExternalPower = input.preventSleep
            host.lanDiscoveryAdvertiseEnabled = bonjour
            message = t("后台设置已更新。", "Background settings updated.")
        default: throw RPC.Failure.stale
        }
    }

    func checkedQuality(_ input: RPC.QualityPrefs) throws -> StreamSettings? {
        let edges = StreamSettings.longestEdges, rates = StreamSettings.frameRates, bits = StreamSettings.bitRates
        if input.preset == "automatic" { return nil }
        if let preset = SessionQualityPreset.sharingPresets.first(where: { $0.rawValue == input.preset }) {
            return preset.resolvedSettings(longestEdges: edges, frameRates: rates, bitRates: bits)
        }
        guard input.preset == "custom" else { throw RPC.Failure.invalid("preset", t("画质预设不可用。", "This preset is unavailable.")) }
        guard let edge = input.edge, edges.contains(edge) else { throw RPC.Failure.invalid("edge", t("请选择最长边。", "Choose a valid resolution.")) }
        guard let fps = input.fps, rates.contains(fps) else { throw RPC.Failure.invalid("fps", t("请选择帧率。", "Choose a valid frame rate.")) }
        guard let bitrate = input.bitrate, bits.contains(bitrate) else { throw RPC.Failure.invalid("bitrate", t("请选择码率。", "Choose a valid bitrate.")) }
        return StreamSettings(longestEdge: edge, framesPerSecond: fps, megabits: bitrate)
    }
}
