import Foundation
import Network
import QuietDeskCore

extension MobileViewerSession {
    func beginPeerConnection(
        host: String,
        port: UInt16,
        direct: Bool = false,
        handshakeTimeout: TimeInterval,
        target: Target,
        generation: UInt64
    ) {
        do {
            guard !host.isEmpty, let nwPort = NWEndpoint.Port(rawValue: port) else {
                throw DeskError.invalid("目标端口无效")
            }
            directProxy = direct ? try OutboundProxyRouting.proxy(.direct) : nil
            activeDialHost = host
            activeDialPort = port
            guard let key = sessionPairingKey else {
                beginConnectionApproval(endpoint: .hostPort(host: NWEndpoint.Host(host), port: nwPort), target: target, generation: generation)
                return
            }
            let tlsParams = try MediaSecureTransport.tlsParameters(key: key, roles: [requiresApplicationOnly ? .applicationOnly : .control])
            let endpoint = try directProxy?.endpoint(for: host, port: nwPort, using: tlsParams)
                ?? .hostPort(host: NWEndpoint.Host(host), port: nwPort)
            let connection = NWConnection(to: endpoint, using: tlsParams)
            let peer = Peer(connection: connection, handshakeTimeout: handshakeTimeout, usesProxy: directProxy != nil,
                            requireApplicationOnly: requiresApplicationOnly)
            self.controlPeer = peer
            let extensions = AppleSessionExtensions()
            extensions.registerLegacy(.controlStatus) { [weak self] message in
                let status = try Wire.readJSON(ControlStatus.self, message.payload)
                guard let self else { return }
                if self.canControl && !status.canControl { self.releaseAllInputs() }
                self.canControl = status.canControl
                self.refreshCollaboration()
            }
            if assistanceInput == nil {
                remoteApplications.register(in: extensions, send: { [weak peer] in peer?.send($0) },
                    canSwitch: { [weak self] in
                        guard let self else { return false }
                        return self.phase == .connected && !self.isPaused && !self.isResuming && !self.isBackgrounded
                            && !self.compactViewing && self.pendingDisplayRequestID == nil && self.sessionTools.allows(.view)
                    }, canLaunch: { [weak self] in
                        guard let self else { return false }
                        return self.canControl && !self.viewOnly && self.sessionTools.allows(.input)
                    }, onTimeout: { [weak peer] in
                        peer?.close("远程应用画面未就绪，连接已结束", retryable: false)
                    }, change: { [weak self] change in
                        guard let self else { return }
                        if change == .preparing || self.remoteApplications.selection?.focused == false {
                            self.releaseAllInputs()
                        }
                        if change == .accepted {
                            if self.isBackgrounded { self.synchronizeScenePause() }
                            self.screenshotEpoch &+= 1
                            self.updateCollaborationGeometry(nil)
                            self.localCursorX = 0.5
                            self.localCursorY = 0.5
                        }
                        self.objectWillChange.send()
                        self.refreshCollaboration()
                    })
            }
            sessionTools.register(in: extensions, send: { [weak peer] in peer?.send($0) }) { [weak self] removed in
                guard let self else { return }
                self.remoteApplications.permissionsChanged(mayView: (self.supportsDisplaySwitching || self.remoteApplications.applicationOnly)
                    && self.sessionTools.allows(.view))
                self.refreshCollaboration()
                if removed.contains(.input) { self.releaseAllInputs() }
                if !removed.isDisjoint(with: [.filesToHost, .filesToViewer]) { self.invalidateFileAccess() }
                self.videoViewPermissionChanged()
            }
            #if os(iOS)
            terminal.register(extensions, allowed: { [weak self] in self?.canUseTerminal == true }) { [weak peer] payload in
                peer?.send(Message(.terminalSession, payload))
            }
            if #available(iOS 17.4, *) {
                extensions.register(.annotationUpdate, requiring: .annotation, consent: {
                    .init(hostAllows: true, viewerAllows: true)
                }) { [weak self] message in try self?.collaboration.receive(message) }
            }
            for kind in [MessageKind.talkControl, .talkFrame] {
                extensions.register(kind, requiring: .talkToViewer, consent: {
                    .init(hostAllows: true, viewerAllows: true)
                }) { [weak self] message in try self?.collaboration.receive(message) }
            }
            #endif
            self.extensions = extensions

            peer.onRoundTripMilliseconds = { [weak self] ms in
                Task { @MainActor [weak self] in
                    guard let self, self.attemptGeneration == generation else { return }
                    if self.connectedAtUptime != nil { self.activeAccountRoute?.desktop?.record(.roundTrip(ms)) }
                    self.roundTripMilliseconds = ms
                    self.refreshAccountLinePath()
                    self.diagnosticExport?.update { $0.roundTripMilliseconds = ms }
                }
            }

            var authenticatedControl = false
            peer.onReady = { authenticatedControl = true }
            peer.onClose = { [weak self, weak peer] reason in
                let authenticated = authenticatedControl
                let retryable = peer?.closeIsRetryable ?? false
                let allowsAlternate = peer?.closeAllowsAlternateRoute ?? false
                let handshakeTimedOut = peer?.closeHandshakeTimedOut ?? false
                let securityFailure = peer?.closeIsSecurityFailure ?? false
                let proxyFailure = peer?.closeOutboundProxyFailure
                DispatchQueue.main.async { [weak self, weak peer] in
                    guard let self, let peer, self.attemptGeneration == generation, self.controlPeer === peer else { return }
                    if self.remoteApplications.scoped {
                        self.handlePeerClosed(reason: reason, peerRetryable: false)
                        return
                    }
                    if self.handleAccountControlFailure(reason: reason, retryable: retryable, authenticated: authenticated,
                                                        allowsAlternate: allowsAlternate, securityFailure: securityFailure,
                                                        proxyFailure: proxyFailure, handshakeTimedOut: handshakeTimedOut) { return }
                    if self.handleIDControlFailure(reason: reason, retryable: retryable,
                                                   authenticated: authenticated, allowsAlternate: allowsAlternate) { return }
                    if self.usingRelayTransport,
                       let bridge = self.relayBridge,
                       bridge.failedBeforeDesktopStream,
                       let upstream = bridge.lastFailure {
                        let upRetry: Bool = {
                            if let svc = upstream as? RelayServiceError { return svc.retryable }
                            if let tr = upstream as? RelayTransportError { return tr.retryable }
                            return retryable
                        }()
                        self.handlePeerClosed(reason: upstream.localizedDescription, peerRetryable: upRetry)
                        return
                    }
                    self.handlePeerClosed(reason: reason, peerRetryable: retryable)
                }
            }

            peer.onMessage = { [weak self, weak peer] message in
                DispatchQueue.main.async { [weak self, weak peer] in
                    guard let self, let peer, self.attemptGeneration == generation, self.controlPeer === peer else { return }
                    self.handleControlMessage(message, peer: peer, target: target, generation: generation)
                }
            }

            peer.start()
        } catch {
            teardownActiveTransport(result: "failed", reason: error.localizedDescription)
            reportReason = .classify(error)
            transition(to: .ended(reason: error.localizedDescription))
            updateIdleTimer()
        }
    }

    func teardownActiveTransport(result: String = "ok", reason: String = "") {
        textTransmission.cancel()
        if phase == .connected { needsReconnectFrame = true }
        pauseDeadline?.cancel()
        pauseDeadline = nil
        pauseTransmission = SessionPauseTransmission()
        freshFrameAfter = nil
        hostSupportsPause = false
        isPaused = false
        isResuming = false
        #if os(iOS)
        pushToTalk.disconnect()
        #endif
        collaboration.disconnect()
        updateCollaborationGeometry(nil)
        presentedFrame = nil
        newestCanvas = 0
        newestCanvasBinding = nil
        if hasPresentedDesktop { hasPresentedDesktop = false }
        if compactViewing { compactViewing = false }
        mailbox.retireConnection()
        let oldExtensions = extensions
        extensions = nil
        awaitingCapabilityOffer = false
        oldExtensions?.end()
        accountTask?.cancel()
        accountTask = nil
        let accountRoute = activeAccountRoute
        activeAccountRoute = nil
        accountLineLabel = nil
        usageProbe?.cancel()
        usageProbe = nil
        exchangeUsage = nil
        nextAccountLinePathProbe = 0
        relayBudgetWarning = nil
        accountRouteSelectionReason = nil
        if let accountRoute, accountRoute.offer == nil, let started = accountSessionStartedAt, let account {
            let report = MobileAccountSessionReport(peer: accountRoute.target.uuid.uuidString.lowercased(),
                                                    route: accountRoute.auditRoute, startedAt: started,
                                                    endedAt: max(started, Int64(Date().timeIntervalSince1970)),
                                                    result: result, reason: String(reason.prefix(42)))
            Task { let _: MobileAccountReportReply? = try? await account.call("account.session.report", params: report) }
        }
        accountSessionStartedAt = nil
        idSessionStarting = false
        awaitingIDConfirmation = false
        approvalTask?.cancel()
        approvalTask = nil
        pendingApprovedConnection = nil
        nearbySession?.confirmed = nil
        requestingConnectionApproval = false
        comparisonCode = nil
        comparisonConfirmed = false
        let media = mediaSession
        let peer = controlPeer
        if let peer, diagnosticExport != nil {
            var total = reportTraffic ?? TrafficTotals()
            try? total.add(peer.trafficMeter.snapshot().totals)
            reportTraffic = total
        }
        invalidateFileAccess()
        fileReviewFailure = nil
        let clip = clipboardCoordinator
        let bridge = relayBridge
        textTransmission.mediaSession = nil
        mediaSession = nil
        controlPeer = nil
        clipboardCoordinator = nil
        relayBridge = nil
        tuning = nil
        videoOptions = nil
        codecPreference = MobileCodecPreference()
        supportsHEVC = false
        supportsHEVC444 = false
        appliedCodec = .h264
        appliedChroma = .yuv420
        relayQuality = nil
        committedVideoPath = .preparing
        committedVideoStream = nil
        queuedQualityPresetID = nil
        pendingAudioRequestID = nil
        pendingDisplayRequestID = nil
        effectsMemory.cancel()
        if !diagnosticEndingLocally, supportsSessionLock, sessionEffects.lockOnDisconnect {
            lockReport = "连接已中断，无法确认锁屏结果；重新连接后会显示被控端是否处于锁屏。"
        }
        sessionEffects = SessionEffectsState()
        sessionEffectsError = nil
        audioPlayer.stop()
        remoteAudioEnabled = false
        remoteAudioPending = false
        pendingFileOffer = nil
        portMappingTraffic?.setDesktopActive(false)
        clip?.stop()
        media?.stop()
        peer?.close("会话结束")
        if accountRoute?.relayBridge == nil { bridge?.stop() }
        accountRoute?.close(result: result == "ok" && connectedAtUptime != nil ? .ok : .failed)
        decoder.stop()
    }

    func stopInternal(reason: String?, resetTarget: Bool) {
        attemptGeneration &+= 1
        reconnectTask?.cancel()
        reconnectTask = nil
        deferredReconnectReason = nil
        if resetTarget {
            idAddress = nil
            sessionMembership = nil
            idSecret = nil
            needsIDCode = false
            savedIDRecordID = nil
            nearbySession = nil
            target = nil
            sessionPairingKey = nil
            accountTargetID = nil
            selectedRelayNode = nil
            restoreRelayNode = nil
            relaySwitchAllowed = false
            knownAccountRevocations.removeAll()
            accountSessionPreviouslyEstablished = false
            accountRequiresProxy = false
            accountObservation?.cancel()
            accountObservation = nil
            stopNetworkMonitor()
        }
        stickyModifiers.clearAll()
        inputState.release()
        teardownActiveTransport()
        mailbox.clear()
        needsReconnectFrame = false
        usingRelayTransport = false
        relayPeerPathState = .relay
        transition(to: reason.map { .ended(reason: $0) } ?? .idle)
        updateIdleTimer()
    }
}

private struct MobileAccountSessionReport: Encodable {
    let peer: String
    let role = "viewer"
    let mode = "account"
    let route: String
    let startedAt: Int64
    let endedAt: Int64
    let result: String
    let reason: String
}

private struct MobileAccountReportReply: Decodable {
    let ok: Bool
}
