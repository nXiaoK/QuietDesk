import Foundation
import QuietDeskCore

extension MobileViewerSession {
    func handleControlMessage(_ message: Message, peer: Peer, target: Target, generation: UInt64,
                                      validatedIDHello: Hello? = nil) {
        if mediaSession?.receive(message) == true { return }
        if clipboardCoordinator?.receive(message) == true { return }
        do {
            if try extensions?.receive(message, reply: { peer.send($0) }) == true {
                if message.kind == .capabilityOffer, let capabilities = extensions?.capabilities {
                    try remoteApplications.validateAgreement()
                    awaitingCapabilityOffer = false
                    collaboration.connect(capabilities) { [weak peer] in peer?.send($0) }
                    #if os(iOS)
                    if !capabilities.negotiated.isDisjoint(with: [.talkToHost, .talkToViewer]) {
                        pushToTalk.connect(revision: { [weak self] in self?.collaboration.outboundTalkRevision() },
                                           send: { [weak peer] message, completion in
                                               guard let peer else { completion?(false); return }
                                               peer.send(message, completion: completion)
                                           }, onAudioLoss: { [weak self] in
                                               self?.refreshCollaboration(allowListening: false)
                                               self?.refreshCollaboration()
                                           })
                    }
                    #endif
                    refreshCollaboration()
                }
                return
            }
            switch message.kind {
            case .hello:
                try receiveHello(message, peer: peer, target: target, generation: generation, validatedIDHello: validatedIDHello)

            case .streamSettingsResult:
                let res = try Wire.readJSON(StreamSettingsResult.self, message.payload)
                if var videoTuning = tuning, let pending = videoTuning.pending, pending.id == res.id {
                    guard let options = videoOptions, options.accepts(res, for: pending, previous: videoTuning),
                          let request = try videoTuning.completeRequest(res) else {
                        throw DeskError.invalid("画质回复超出已协商的范围")
                    }
                    if request.codec == .av1 && videoTuning.appliedCodec != .av1 {
                        codecPreference.rejectAV1()
                    } else {
                        codecPreference.finish(videoTuning.appliedCodec, success: res.error == nil)
                    }
                    if relayQuality != nil {
                        let inPlace = res.restartsStream.map { !$0 } ?? (
                            appliedSettings.longestEdge == res.state.settings.longestEdge &&
                            appliedSettings.framesPerSecond == res.state.settings.framesPerSecond &&
                            appliedCodec == videoTuning.appliedCodec && appliedChroma == videoTuning.appliedChroma)
                        mediaSession?.updateSettings(res.state.settings, restartsStream: !inPlace)
                        relayQuality?.policy.receiveSettingsResult(res, for: request.settings,
                                                                 viewport: videoTuning.appliedViewport, now: SessionClock.now)
                        relayQuality?.policy.synchronizeTrueColor(videoTuning.appliedChroma == .yuv444)
                    }
                    appliedSettings = videoTuning.applied.settings
                    appliedCodec = videoTuning.appliedCodec
                    appliedChroma = videoTuning.appliedChroma
                    videoWidth = videoTuning.applied.width
                    videoHeight = videoTuning.applied.height
                    diagnosticExport?.update(settings: appliedSettings) { $0.codec = appliedCodec }
                    refreshCollaboration()
                    if relayQuality?.policy.rejectedRouteLimit(res, request: request, tuning: videoTuning) != true {
                        try sendNextQualityRequest(&videoTuning, via: peer)
                    } else {
                        queuedQualityPresetID = nil
                    }
                    tuning = videoTuning
                    requestIndependentCursorIfNeeded()
                }

            case .displayControl:
                guard supportsDisplaySwitching || remoteApplications.applicationOnly, !remoteApplications.needsSelection else { return }
                let ctrl = try DisplayControl.read(message.payload)
                if let next = ctrl.videoState?.canvasGeneration {
                    guard next >= newestCanvas else { return }
                    if next > newestCanvas, let binding = ctrl.videoState?.canvasBinding,
                       binding == newestCanvasBinding { return }
                }
                defer { refreshCollaboration() }
                switch ctrl.operation {
                case .state:
                    if let selected = ctrl.selectedDisplayID, selected != selectedDisplayID {
                        updateCollaborationGeometry(nil)
                    }
                    if let list = ctrl.displays { displays = list }
                    if let sel = ctrl.selectedDisplayID { selectedDisplayID = sel }
                    if let vs = ctrl.videoState {
                        try? synchronizeDisplayState(vs)
                    }
                case .result:
                    guard ctrl.id == pendingDisplayRequestID else { return }
                    pendingDisplayRequestID = nil
                    if let list = ctrl.displays { displays = list }
                    if let sel = ctrl.selectedDisplayID, sel != selectedDisplayID {
                        updateCollaborationGeometry(nil)
                        selectedDisplayID = sel
                    }
                    if ctrl.error == nil, let vs = ctrl.videoState {
                        try? synchronizeDisplayState(vs)
                    }
                default:
                    break
                }

            case .audioControl:
                guard supportsRemoteAudio else { return }
                let ctrl = try RemoteAudioControl.read(message.payload)
                guard ctrl.operation == .status else { return }
                if let reqID = ctrl.requestID, reqID != pendingAudioRequestID { return }
                pendingAudioRequestID = nil
                remoteAudioPending = false
                if ctrl.enabled, let epoch = ctrl.epoch {
                    do {
                        try audioPlayer.start(epoch: epoch, magicCookie: ctrl.magicCookie)
                        remoteAudioEnabled = true
                        remoteAudioError = nil
                    } catch {
                        remoteAudioEnabled = false
                        remoteAudioError = error.localizedDescription
                    }
                } else {
                    audioPlayer.stop()
                    remoteAudioEnabled = false
                    remoteAudioError = ctrl.error
                }

            case .audioFrame:
                guard supportsRemoteAudio, remoteAudioEnabled, !isPaused, !isBackgrounded else { return }
                let pkt = try RemoteAudioPacket.decode(message.payload)
                audioPlayer.push(pkt)

            case .sessionEffectsResult:
                guard supportsSessionEffects else { return }
                let res = try Wire.readJSON(SessionEffectsResult.self, message.payload)
                effectsMemory.confirmed(res)
                sessionEffects = res.state
                sessionEffectsError = res.error
                if let key = lockUnconfirmedKey {
                    if res.state.lockOnDisconnect { UserDefaults.standard.set(true, forKey: key) }
                    else { UserDefaults.standard.removeObject(forKey: key) }
                }

            case .sessionUnlockResult:
                guard supportsSessionUnlock else { return }
                let res = try Wire.readJSON(SessionUnlockResult.self, message.payload)
                savedUnlockPasswordRejected = res.outcome == .failed && res.id == autoUnlockRequestID
                autoUnlockRequestID = nil
                lastUnlockResult = res
                if res.outcome == .unlocked || res.outcome == .notLocked {
                    remoteScreenLocked = false
                }

            case .desktopActionResult:
                guard supportsDesktopActions else { return }
                let res = try Wire.readJSON(DesktopActionResult.self, message.payload)
                if let pending = exitLock, pending.id == res.id {
                    if let error = res.error {
                        finishExitLock(id: res.id, "已断开，但锁屏指令未成功：\(error)。被控端仍会在断开后自行锁屏，下次连接时会显示它是否处于锁屏。")
                    } else {
                        finishExitLock(id: res.id, "已断开，被控端已锁屏。", confirmed: true)
                    }
                    return
                }
                lastDesktopActionError = res.error

            case .cursorControl:
                guard hostSupportsIndependentCursor else { return }
                let ctrl = try CursorControl.read(message.payload)
                switch ctrl.operation {
                case .status:
                    guard ctrl.requestID == pendingCursorRequestID else { return }
                    pendingCursorRequestID = nil
                    guard cursorState.status(ctrl) else { return }
                case .binding:
                    guard cursorState.bind(ctrl) else { return }
                case .request:
                    throw DeskError.invalid("光标控制消息方向无效")
                }
                // Either control message can follow the frame commit. Only a binding
                // for the current stream and confirmed cursor epoch can take effect.
                if let committedVideoStream { cursorState.commit(committedVideoStream) }
                syncPublishedCursorState(fromRemoteMove: false)

            case .cursorShape:
                guard hostSupportsIndependentCursor else { return }
                let shape = try CursorShape.decode(message.payload)
                if cursorState.update(shape) {
                    syncPublishedCursorState(fromRemoteMove: false)
                }

            case .cursorPosition:
                guard hostSupportsIndependentCursor else { return }
                let pos = try CursorPosition.decode(message.payload)
                if cursorState.update(pos) {
                    syncPublishedCursorState(fromRemoteMove: true)
                }

            case .inputStatus:
                let feedback = try Wire.readJSON(InputFeedback.self, message.payload)
                lastInputFeedback = feedback.message
                if remoteApplications.selection != nil && effectiveCanControl { typingNotice = String(feedback.message.prefix(160)) }

            case .typeTextResult:
                guard supportsTypeText else { return }
                guard effectiveCanControl else { textTransmission.cancel(); return }
                let result = try Wire.readJSON(TypeTextResult.self, message.payload)
                if textTransmission.receive(result, peer: peer, hostPlatform: hostPlatform) { lastTypeTextResult = result }

            case .sessionPauseResult:
                receiveScenePause(try Wire.readJSON(SessionPauseResult.self, message.payload), peer: peer)

            case .sessionTermination:
                let term = try SessionTermination.read(message.payload)
                if term.operation == .ended {
                    hostEndReason = term.endReason
                }

            case .hostUpdateRestart:
                _ = try HostUpdateRestartNotice.read(message.payload)
                hostUpdateRestartStartedAt = SessionClock.uptime
                if let id = accountTargetID {
                    account?.invalidateCredential(for: id)
                }

            case .video:
                try receiveLegacyVideo(message, peer: peer, generation: generation)
            default:
                break
            }
        } catch {
            peer.close(error.localizedDescription)
        }
    }
}
