import CoreVideo
import Foundation
import QuietDeskCore

extension MobileViewerSession {
    private func didDecodeVideo(width: Int, height: Int, codec: VideoCodec, receivedAt: TimeInterval) {
        let sizeChanged = videoWidth != width || videoHeight != height
        if videoWidth != width { videoWidth = width }
        if videoHeight != height { videoHeight = height }
        if sizeChanged && (collaboration.canvas != 0 || presentedFrame != nil) { refreshCollaboration() }
        if appliedCodec != codec && (appliedCodec == .av1 || codec == .av1) { appliedCodec = codec }
        decodedFrameCount += 1
        if let threshold = freshFrameAfter, receivedAt >= threshold, let token = pauseTransmission.freshFrameToken,
           pauseTransmission.decodedFreshFrame(token: token) {
            needsReconnectFrame = false
            updatePauseState()
        }
        if decodedFrameCount == 1 { hasDecodedVideo = true }
        if diagnosticVideo == nil { diagnosticExport?.firstFrame() }
        if let prior = diagnosticVideo, prior.width == width, prior.height == height, prior.codec == codec { return }
        diagnosticVideo = (width, height, codec)
        diagnosticExport?.update(settings: appliedSettings) {
            $0.width = width
            $0.height = height
            $0.codec = codec
        }
    }

    func startMedia(_ hello: Hello, via peer: Peer, target: Target, settings initialDesired: StreamSettings, generation: UInt64) throws {
        if hello.mediaTransportV1 == true, let key = sessionPairingKey {
            let viaRelay = self.usingRelayTransport
            let media = try MediaSession.viewer(
                control: peer,
                key: key,
                host: self.activeDialHost,
                port: self.activeDialPort,
                settings: initialDesired,
                udpEnabled: target.udpEnabled && activeAccountRoute?.udpEnabled != false &&
                    (!viaRelay || self.relayBridge?.datagramsAvailable == true || activeAccountRoute?.exchange?.udp == true),
                relayRouting: viaRelay,
                relayedDatagram: viaRelay && (target.udpEnabled && activeAccountRoute?.udpEnabled != false),
                outboundProxy: self.directProxy
            )
            let activeDecoder = self.decoder
            let frameMailbox = self.mailbox
            let frameToken = frameMailbox.activeConnectionToken
            let activeRelayBridge = self.relayBridge
            if viaRelay {
                bindRelayQuality(media, generation: generation)
                media.onDatagramPathRetired = { [weak activeRelayBridge] in
                    activeRelayBridge?.retireDatagramPath()
                }
                media.onRelayMediaLink = { [weak activeRelayBridge] link in
                    activeRelayBridge?.attachMediaLink(link)
                }
                let exchange = activeAccountRoute?.exchange
                let assistMode = target.relayPeerAssist
                media.onRelayedDatagramAuthenticated = { [weak activeRelayBridge, weak exchange] endpoint, secret in
                    exchange?.authorizePeer(secret, for: endpoint, mode: assistMode)
                    activeRelayBridge?.enablePeerAssist(secret: secret, for: endpoint)
                }
                media.onPeerAssistCapability = { [weak activeRelayBridge, weak media] endpoint, supported in
                    let sendCands: (Data, [RelayCandidate]) -> Void = { [weak media] id, cands in
                        media?.sendPeerAssistCandidates(datagramID: id, candidates: cands)
                    }
                    activeRelayBridge?.setPeerControlSupported(supported, for: endpoint, onDirectCandidates: sendCands)
                }
                media.onPeerAssistCandidates = { [weak activeRelayBridge] id, cands in
                    activeRelayBridge?.receiveDirectPeerCandidates(datagramID: id, candidates: cands)
                }
            }
            media.onPathDiagnostic = { [report = diagnosticExport] in report?.recordMediaPath($0) }
            media.onDiagnosticVideoPath = { [weak self, weak media] path in
                guard case .committed = path else { return }
                DispatchQueue.main.async {
                    guard let self, let media, self.mediaSession === media, self.attemptGeneration == generation else { return }
                    self.commitVideoPath(path)
                    // MediaSession publishes this path after sending .committed, later than onCommitStream.
                    self.requestIndependentCursorIfNeeded()
                }
            }
            media.onState = { [weak self, weak media] state in
                DispatchQueue.main.async {
                    guard let self, let media, self.mediaSession === media, self.attemptGeneration == generation else { return }
                    if self.usingRelayTransport {
                        if self.committedVideoPath == .preparing { self.mediaPathLabel = "中继 · " + state }
                    } else {
                        self.mediaPathLabel = self.directProxy == nil ? state : "出站代理 · 代理端 DNS · " + state
                    }
                }
            }
            media.onCommitStream = { [weak self, weak media] streamID, _ in
                DispatchQueue.main.async {
                    guard let self, let media, self.mediaSession === media, self.attemptGeneration == generation else { return }
                    self.committedVideoStream = streamID
                    if self.cursorState.commit(streamID) {
                        self.syncPublishedCursorState(fromRemoteMove: false)
                    }
                }
            }
            media.onCursorPosition = { [weak self] pos in
                Task { @MainActor [weak self] in
                    guard let self, self.attemptGeneration == generation else { return }
                    if self.cursorState.update(pos) {
                        self.syncPublishedCursorState(fromRemoteMove: true)
                    }
                }
            }
            media.onReliableData = { [weak self] bulkMsg in
                Task { @MainActor [weak self] in
                    guard let self, self.attemptGeneration == generation else { return }
                    _ = self.clipboardCoordinator?.receive(bulkMsg)
                }
            }
            media.onAudioPacket = { [audioPlayer = self.audioPlayer] packet in
                audioPlayer.push(packet)
            }
            media.onVideoConfirmed = { [weak self] frame, receivedAt in
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.attemptGeneration == generation, !frame.packet.isScrollPatch else { return }
                    self.sessionTools.record(frame.packet, stream: frame.header.stream,
                                             frameID: frame.header.frameID, receivedAt: receivedAt)
                }
            }
            media.onVideo = { [weak self, weak media] frame, ack in
                let receivedAt = SessionClock.uptime
                frameMailbox.received(frame.packet, connection: frameToken)
                if frame.packet.codec == .av1,
                   ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue {
                    ack(false)
                    Task { @MainActor [weak self] in self?.fallbackFromAV1(generation: generation) }
                    return
                }
                activeDecoder.decode(frame.packet) { result in
                    switch result {
                    case .success(let pixelBuffer):
                        if viaRelay { media?.recordComputeTiming(decodeMilliseconds: (SessionClock.uptime - receivedAt) * 1_000) }
                        let w = CVPixelBufferGetWidth(pixelBuffer)
                        let h = CVPixelBufferGetHeight(pixelBuffer)
                        let offered = frameMailbox.offerDecoded(pixelBuffer, stream: frame.header.stream,
                                                                connectionToken: frameToken, frameID: frame.header.frameID)
                        ack(offered.decodedSuccessfully)
                        guard offered == .enqueued else { return }
                        Task { @MainActor [weak self] in
                            guard let self, self.attemptGeneration == generation else { return }
                            self.didDecodeVideo(width: w, height: h, codec: frame.packet.codec, receivedAt: receivedAt)
                        }
                    case .failure(let error):
                        ack(false)
                        if error is VideoHDRDecodeError {
                            Task { @MainActor [weak self] in self?.fallbackFromHDR(generation: generation) }
                        } else if frame.packet.codec == .av1 {
                            Task { @MainActor [weak self] in self?.fallbackFromAV1(generation: generation) }
                        }
                    }
                }
            }
            self.mediaSession = media
            self.textTransmission.mediaSession = media
            self.clipboardCoordinator?.bindMediaSession(media)
            media.start()
        } else {
            commitVideoPath(.committed(.shared, relayedUDP: false))
            if !usingRelayTransport {
                mediaPathLabel = directProxy == nil ? "TLS 控制通道兼容流" : "出站代理 · 代理端 DNS · TLS 控制通道"
            }
        }
    }

    func receiveLegacyVideo(_ message: Message, peer: Peer, generation: UInt64) throws {
        guard !requiresApplicationOnly else { throw DeskError.invalid("仅应用模式不能接收未绑定的视频") }
        let receivedAt = SessionClock.uptime
        let packet = try VideoPacket.decode(message.payload)
        let activeDecoder = self.decoder
        let frameMailbox = self.mailbox
        let frameToken = frameMailbox.activeConnectionToken
        frameMailbox.received(packet, connection: frameToken)
        if packet.codec == .av1,
           ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue {
            fallbackFromAV1(generation: generation)
            return
        }
        activeDecoder.decode(packet) { [weak self, weak peer] result in
            if case .success(let pixelBuffer) = result {
                let w = CVPixelBufferGetWidth(pixelBuffer)
                let h = CVPixelBufferGetHeight(pixelBuffer)
                guard frameMailbox.offer(pixelBuffer, connectionToken: frameToken) else { return }
                if let peer {
                    var ack = Data()
                    ack.put(packet.sequence)
                    peer.send(Message(.acknowledgement, ack))
                }
                Task { @MainActor [weak self] in
                    guard let self, self.attemptGeneration == generation else { return }
                    self.didDecodeVideo(width: w, height: h, codec: packet.codec, receivedAt: receivedAt)
                    self.sessionTools.record(packet, receivedAt: receivedAt)
                }
            } else if case .failure(let error) = result {
                if error is VideoHDRDecodeError {
                    Task { @MainActor [weak self] in self?.fallbackFromHDR(generation: generation) }
                } else if packet.codec == .av1 {
                    Task { @MainActor [weak self] in self?.fallbackFromAV1(generation: generation) }
                }
            }
        }
    }

    func videoViewPermissionChanged() {
        let allowed = sessionTools.allows(.view)
        guard tuning?.setViewAllowed(allowed) == true else { return }
        if !allowed {
            relayQuality?.policy.rejectPending(now: SessionClock.now)
            queuedQualityPresetID = nil
            if pendingCursorRequestID != nil {
                pendingCursorRequestID = nil
                cursorRequested = false
            }
            return
        }
        if hostSupportsLiveSettings, let peer = controlPeer, var videoTuning = tuning {
            do { try sendNextQualityRequest(&videoTuning, via: peer) }
            catch { peer.close(error.localizedDescription) }
            tuning = videoTuning
        }
        if tuning?.pending == nil { requestIndependentCursorIfNeeded() }
    }
}
