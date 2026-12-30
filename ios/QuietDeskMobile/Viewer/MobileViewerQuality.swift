import Foundation
import QuietDeskCore
#if os(iOS)
import UIKit
#endif

extension MobileViewerSession {
    public func setRemoteAudioEnabled(_ enabled: Bool) {
        guard phase == .connected, supportsRemoteAudio, let peer = controlPeer else { return }
        let reqID = UUID()
        pendingAudioRequestID = reqID
        remoteAudioPending = true
        remoteAudioError = nil
        if !enabled {
            audioPlayer.stop()
            remoteAudioEnabled = false
        }
        if let msg = try? RemoteAudioControl.request(id: reqID, enabled: enabled, redundantOpus: enabled ? true : nil).message() {
            peer.send(msg)
        }
    }

    public func selectDisplay(_ displayID: UInt32) {
        guard phase == .connected, !remoteApplications.scoped, supportsDisplaySwitching, selectedDisplayID != displayID, let peer = controlPeer else { return }
        releaseAllInputs()
        let reqID = UUID()
        screenshotEpoch &+= 1
        pendingDisplayRequestID = reqID
        refreshCollaboration()
        if let msg = try? DisplayControl.select(id: reqID, displayID: displayID).message() {
            peer.send(msg)
        }
    }

    private var constrainedTemperature: Bool {
        ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
    }

    var selectableCodecs: [VideoCodec] {
        guard let videoOptions else { return [] }
        return codecPreference.choices(videoOptions, warm: constrainedTemperature)
    }

    var mayChangeCodec: Bool {
        phase == .connected && hostSupportsLiveSettings && !isBackgrounded && tuning?.viewAllowed == true &&
            tuning?.pending == nil && pendingDisplayRequestID == nil && !remoteApplications.busy && videoOptions != nil
    }

    func chooseCodec(_ mode: MobileCodecPreference.Mode) throws {
        guard mayChangeCodec, let peer = controlPeer, let options = videoOptions, var videoTuning = tuning else {
            throw DeskError.invalid(QuietDeskText.text("正在等待远端确认画质。"))
        }
        let codec: VideoCodec
        switch mode {
        case .automatic:
            codec = codecPreference.automatic(options, warm: constrainedTemperature, chroma: target?.preferredChroma)
        case .explicit(let requested):
            guard selectableCodecs.contains(requested) else {
                throw DeskError.invalid(QuietDeskText.text("此连接暂不支持该编码。"))
            }
            codec = requested
        }
        videoTuning.chooseCodec(codec)
        if mode == .automatic && options.trueColor && target?.preferredChroma == .yuv444 {
            videoTuning.chooseChromaSubsampling(.yuv444)
        }
        try sendNextQualityRequest(&videoTuning, via: peer)
        codecPreference.begin(mode)
        if videoTuning.pending == nil { codecPreference.finish(videoTuning.appliedCodec, success: true) }
        tuning = videoTuning
    }

    public func chooseQuality(
        settings: StreamSettings,
        codec: VideoCodec? = nil,
        chroma: VideoChromaSubsampling? = nil,
        presetID: String? = nil
    ) throws {
        guard phase == .connected, hostSupportsLiveSettings, let peer = controlPeer, var videoTuning = tuning,
              videoTuning.viewAllowed, let options = videoOptions else { return }
        guard codec.map({ selectableCodecs.contains($0) && mayChangeCodec }) ?? true,
              chroma != .yuv444 || (options.trueColor && (codec ?? videoTuning.desiredCodec) == .hevc) else {
            throw DeskError.invalid(QuietDeskText.text("此连接暂不支持该编码。"))
        }
        try settings.validateControlValues()
        let selected = options.bounded(settings)
        _ = try relayQuality?.policy.chooseManually(selected, now: SessionClock.now)
        try videoTuning.choose(relayQuality?.policy.settingsForRoute(selected) ?? selected)
        if let codec { videoTuning.chooseCodec(codec) }
        if let chroma { videoTuning.chooseChromaSubsampling(chroma) }
        queuedQualityPresetID = presetID
        try sendNextQualityRequest(&videoTuning, via: peer)
        if let codec {
            codecPreference.begin(.explicit(codec))
            if videoTuning.pending == nil { codecPreference.finish(videoTuning.appliedCodec, success: true) }
        }
        tuning = videoTuning
    }

    func sendNextQualityRequest(_ videoTuning: inout VideoTuningSession, via peer: Peer) throws {
        if let options = videoOptions, videoTuning.pending == nil {
            try videoTuning.choose(options.bounded(videoTuning.desired))
        }
        try relayQuality?.policy.constrainNextRequest(&videoTuning)
        if let request = videoTuning.nextRequest() {
            try sendQualityRequest(request, via: peer)
        } else if videoTuning.pending == nil {
            queuedQualityPresetID = nil
        }
    }

    private func sendQualityRequest(_ request: StreamSettingsRequest, via peer: Peer) throws {
        var request = request
        if let capabilities = extensions?.capabilities {
            request.setPresetID(queuedQualityPresetID, using: capabilities)
        }
        queuedQualityPresetID = nil
        screenshotEpoch &+= 1
        peer.send(try Wire.json(.streamSettingsRequest, request))
    }

    func synchronizeDisplayState(_ state: VideoStreamState) throws {
        try tuning?.synchronizeHostState(state)
        try relayQuality?.policy.synchronizeApplied(state.settings, size: (state.width, state.height), now: SessionClock.now)
        if relayQuality != nil, appliedSettings != state.settings { mediaSession?.updateSettings(state.settings) }
        updateCollaborationGeometry(state)
        videoWidth = state.width
        videoHeight = state.height
        appliedSettings = state.settings
        diagnosticExport?.update(settings: appliedSettings) { $0.codec = appliedCodec }
    }

    func fallbackFromHDR(generation: UInt64) {
        guard attemptGeneration == generation, let peer = controlPeer,
              var videoTuning = tuning, videoTuning.acceptsMain10PQ else { return }
        videoTuning.acceptMain10PQ(false)
        try? sendNextQualityRequest(&videoTuning, via: peer)
        tuning = videoTuning
    }

    func fallbackFromAV1(generation: UInt64) {
        guard attemptGeneration == generation, let peer = controlPeer,
              var videoTuning = tuning, videoTuning.desiredCodec == .av1 else { return }
        codecPreference.rejectAV1()
        videoTuning.chooseCodec(.h264)
        try? sendNextQualityRequest(&videoTuning, via: peer)
        tuning = videoTuning
    }

    func bindRelayPath(_ bridge: RelayViewerBridge, generation: UInt64) {
        bridge.onPeerProbe = { [report = diagnosticExport] in report?.recordPeerProbe($0) }
        bridge.onPeerPath = { [weak self, weak bridge] state in
            DispatchQueue.main.async {
                guard let self, let bridge, self.relayBridge === bridge, self.attemptGeneration == generation else { return }
                self.relayPeerPathState = state
                self.mediaSession?.outerPeerPathChanged(direct: state.isDirect, localLAN: bridge.isDirectPrivateLAN, bridge: bridge)
                self.syncRelayBudget()
                self.refreshRelayPathLabel()
            }
        }
        bridge.onTicketRateLimit = { [weak self, weak bridge] _ in
            DispatchQueue.main.async {
                guard let self, let bridge, self.relayBridge === bridge, self.attemptGeneration == generation else { return }
                self.syncRelayBudget()
            }
        }
        bridge.onDatagramFailure = { [weak self, weak bridge] _ in
            DispatchQueue.main.async {
                guard let self, let bridge, self.relayBridge === bridge, self.attemptGeneration == generation else { return }
                self.mediaSession?.networkPathChanged()
            }
        }
    }

    func bindRelayQuality(_ media: MediaSession, generation: UInt64) {
        media.onPathSwitch = { [weak self] _, _ in
            DispatchQueue.main.async {
                guard let self, self.attemptGeneration == generation else { return }
                self.relayQuality?.policy.resetObservation(now: SessionClock.now)
            }
        }
        media.onLocalNetwork = { [weak self] local in
            DispatchQueue.main.async {
                guard let self, self.attemptGeneration == generation else { return }
                self.relayQuality?.policy.setLocalNetwork(local, now: SessionClock.now)
            }
        }
        media.onReduceLoad = { [weak self] cause in
            DispatchQueue.main.async {
                guard let self, self.attemptGeneration == generation,
                      let next = self.relayQuality?.policy.reduceLoad(for: cause, severe: cause == .network,
                                                                    now: SessionClock.now) else { return }
                self.applyRelayQuality(next)
            }
        }
        media.onSample = { [weak self] sample in
            DispatchQueue.main.async {
                guard let self, self.attemptGeneration == generation else { return }
                let peer = self.relayVideo.punched
                self.relayBridge?.observeMediaLoss(peer ? sample.measuredLoss : nil)
                if let next = self.relayQuality?.policy.observe(sample, now: SessionClock.now) {
                    self.applyRelayQuality(next)
                }
            }
        }
    }

    private func syncRelayBudget() {
        if let next = relayQuality?.updateRoute(committedUDP: committedVideoPath.usesRelayDatagrams,
            direct: relayPeerPathState.isDirect, ticketKbps: relayBridge?.ticketRateLimitKbps, now: SessionClock.now) {
            applyRelayQuality(next)
        }
    }

    private func applyRelayQuality(_ settings: StreamSettings) {
        guard let peer = controlPeer, var videoTuning = tuning,
              relayQuality?.apply(settings, to: &videoTuning, now: SessionClock.now) == true else { return }
        do { try sendNextQualityRequest(&videoTuning, via: peer) }
        catch { peer.close(error.localizedDescription) }
        tuning = videoTuning
    }

    func commitVideoPath(_ path: MediaSession.DiagnosticVideoPath) {
        committedVideoPath = path
        if usingRelayTransport {
            syncRelayBudget()
            refreshRelayPathLabel()
        } else {
            diagnosticExport?.update { $0.mediaRoute = path.diagnosticMedia(relayControl: false, directPeer: false) }
        }
    }

    private func refreshRelayPathLabel() {
        guard usingRelayTransport, case .committed = committedVideoPath else { return }
        let video = relayVideo
        mediaPathLabel = video.label
        diagnosticExport?.update { $0.mediaRoute = video.media }
    }

    func initialQuality(_ hello: Hello, via peer: Peer, target: Target) throws -> StreamSettings {
        let options = videoOptions ?? MobileVideoOptions.probe(hello)
        let preferred = options.bounded(MobileRelayQuality.preference(
            hello: hello, saved: target.preferredSettings, localPeer: peer.isLocalNetwork,
            relay: usingRelayTransport, proxy: directProxy != nil))
        relayQuality = try MobileRelayQuality(hello: hello, preferred: preferred, relay: usingRelayTransport,
                                              ticketKbps: relayBridge?.ticketRateLimitKbps, now: SessionClock.now)
        let initialDesired = options.bounded(relayQuality?.policy.startingSettings(maximumMegabits:
            target.preferredSettings?.megabits ?? MediaQualityPolicy.relayStartingMegabits) ?? preferred)

        let appliedState = VideoStreamState(settings: hello.settings, width: hello.width, height: hello.height)
        var videoTuning = try VideoTuningSession(
            applied: appliedState,
            preferred: initialDesired,
            supportsInPlaceBitrate: hello.adaptiveVideoV1 == true
        )
        let format = codecPreference.automatic(options, warm: constrainedTemperature, chroma: target.preferredChroma)
        videoTuning.chooseCodec(format)
        if format == .hevc && options.trueColor && target.preferredChroma == .yuv444 {
            videoTuning.chooseChromaSubsampling(.yuv444)
        }
        if hello.main10EncodeColorV1 == .main10PQ && VideoDecoder.hardwareMain10PQAvailable {
            videoTuning.acceptMain10PQ(true)
        }
        if hostSupportsIndependentCursor && hello.initialCursorNegotiationV1 == true && hello.liveSettings == true {
            let cursorReqID = UUID()
            videoTuning.chooseInitialCursor(requestID: cursorReqID, enabled: true)
            pendingCursorRequestID = cursorReqID
            cursorRequested = true
        }
        if hello.liveSettings == true {
            let req = hello.initialStreamNegotiationV1 == true
                ? videoTuning.initialConfirmationRequest()
                : videoTuning.nextRequest()
            if let req {
                peer.send(try Wire.json(.streamSettingsRequest, req))
            }
        }
        self.tuning = videoTuning
        return initialDesired
    }
}
