import Foundation
import Network
import QuietDeskCore
#if os(iOS)
import UIKit
#endif

extension MobileViewerSession {
    public func start(_ target: Target) { start(target, idAddress: nil, secret: nil) }

    public func startID(_ target: Target, address: AccountAddress, secret: String? = nil) {
        start(target, idAddress: address, secret: secret)
    }

    func start(_ target: Target, idAddress: AccountAddress?, secret: String?, nearby: MobileNearbySession? = nil) {
        stopInternal(reason: nil, resetTarget: true)
        self.nearbySession = nearby
        self.idAddress = idAddress
        sessionMembership = idAddress == nil ? nil : MobileAccountMembership(account?.snapshot)
        idSecret = secret
        self.target = target
        requiresApplicationOnly = target.applicationOnly
        self.sessionPairingKey = target.key
        let savedEffects = effectsMemoryKey.flatMap { UserDefaults.standard.data(forKey: $0) }
            .flatMap { try? JSONDecoder().decode(SessionEffectsState.self, from: $0) }
        effectsMemory = SessionEffectsMemory(remembered: savedEffects ?? SessionEffectsState())
        autoUnlock = autoUnlockKey.flatMap { UserDefaults.standard.string(forKey: $0) }.flatMap(AutoUnlock.init) ?? .off
        if autoUnlock != .off, gameKeyProfileID.flatMap(MobileUnlockPasswordStore.load) == nil { autoUnlock = .off }
        autoUnlockOffered = false
        self.hostName = target.displayTitle
        self.backoff.reset()
        lastTypeTextResult = nil
        typingNotice = nil
        self.decodedFrameCount = 0
        mailbox.beginUsage()
        if hasDecodedVideo { hasDecodedVideo = false }
        diagnosticVideo = nil
        self.hostEndReason = nil
        self.hostUpdateRestartStartedAt = nil
        self.deferredReconnectReason = nil
        self.forceRelayNextAttempt = false
        startNetworkMonitor()
        dialAttempt(attemptNumber: 1)
    }

    public func retryNow() {
        guard target != nil else { return }
        reconnectTask?.cancel()
        reconnectTask = nil
        deferredReconnectReason = nil
        dialAttempt(attemptNumber: max(1, backoff.attempt))
    }

    func submitUnattendedPIN(_ pin: String) {
        guard case .awaitingUnattendedPIN = phase else { return }
        dialAttempt(attemptNumber: max(1, backoff.attempt), unattendedPIN: pin)
    }

    /// Disconnects and tells `report` whether the host locked, when "lock on disconnect" is on; nil when it is off.
    /// The host locks by itself after the connection is gone, so the lock is asked for and acknowledged first.
    public func disconnectReportingLock(_ report: @escaping (String?) -> Void) {
        guard exitLock == nil else { return }
        guard phase == .connected, supportsSessionLock, sessionEffects.lockOnDisconnect else {
            disconnect()
            report(nil)
            return
        }
        let request = DesktopActionRequest(action: .lockScreen)
        guard effectiveCanControl, supportsDesktopAction(.lockScreen), let peer = controlPeer,
              let message = try? Wire.json(.desktopActionRequest, request) else {
            disconnect()
            report("已断开。被控端会在断开后自行锁屏，但此连接无法确认结果；下次连接时会显示它是否处于锁屏。")
            return
        }
        let timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.finishExitLock(id: request.id, "已断开。未收到被控端的锁屏回执，无法确认是否已锁屏；下次连接时会显示它是否处于锁屏。")
        }
        exitLock = (request.id, report, timeout)
        peer.send(message)
    }

    func finishExitLock(id: UUID, _ message: String, confirmed: Bool = false) {
        guard let pending = exitLock, pending.id == id else { return }
        exitLock = nil
        pending.timeout.cancel()
        if confirmed, let key = lockUnconfirmedKey { UserDefaults.standard.removeObject(forKey: key) }
        disconnect()
        pending.report(message)
    }

    public func disconnect() {
        diagnosticEndingLocally = true
        stopInternal(reason: "已断开连接", resetTarget: true)
    }

    public func confirmConnectionComparisonCode() {
        guard requestingConnectionApproval, comparisonCode != nil else { return }
        comparisonConfirmed = true
        finishApprovedConnectionIfReady()
    }

    func dialAttempt(attemptNumber: Int, unattendedPIN: String = "", reopenAccountRoute: (@MainActor () async throws -> MobileAccountRoute)? = nil) {
        guard let target else { return }
        teardownActiveTransport()
        reportReason = .unknown
        let trimmedHost = target.host.trimmingCharacters(in: .whitespacesAndNewlines)
        let usesAccount = idAddress != nil || target.accountDeviceID != nil || AccountAddress.hasPrefix(trimmedHost)
        if diagnosticExport == nil {
            // Retries during an active connection share its history. A manual
            // retry after a terminal failure checks consent again.
            diagnosticEndingLocally = false
            diagnosticVideo = nil
            // Directory devices also use qd: addresses. Only startID enters the explicit ID flow.
            let entry: ConnectionReportRecorder.Entry = idAddress != nil ? .id
                : (usesAccount ? .account : (target.relay == nil ? .manual : .relay))
            let upload = account.flatMap { ConnectionReportRecorder($0.snapshot, through: $0, role: .viewer, entry: entry) }
            diagnosticExport = .begin(platform: .iOS, environment: Self.diagnosticEnvironment, upload: upload)
        }
        attemptGeneration &+= 1
        let generation = attemptGeneration
        transition(to: .connecting(attempt: attemptNumber))
        needsIDCode = false
        roundTripMilliseconds = nil
        connectedAtUptime = nil
        hostEndReason = nil
        cursorState = CursorPresentationState()
        pendingCursorRequestID = nil
        cursorRequested = false
        cursorEnabled = false
        cursorImage = nil
        inputState = MobileViewerInputState()
        decoder = VideoDecoder()
        relayPeerPathState = .relay

        if let reopenAccountRoute {
            mediaPathLabel = "正在建立账号连接…"
            updateIdleTimer()
            openAccountRoute(target: target, generation: generation, open: reopenAccountRoute)
            return
        }
        if usesAccount {
            dialAccount(target: target, generation: generation, unattendedPIN: unattendedPIN)
            return
        }
        let hasDirectEndpoint = !trimmedHost.isEmpty && target.port > 0
        let shouldDialViaRelay: Bool = {
            guard let relay = target.relay, target.accountRelayID != nil || target.relayAccessKey != nil else { return false }
            switch relay.strategy {
            case .direct:
                return false
            case .relay:
                return true
            case .automatic:
                return !hasDirectEndpoint || forceRelayNextAttempt
            }
        }()

        if shouldDialViaRelay, let relay = target.relay {
            usingRelayTransport = true
            mediaPathLabel = OutboundProxyRouting.required(.relay) ? "正在通过中继代理接通…" : "正在通过中继接通…"
            do {
                let current: RelayConfiguredCredentials
                if let relayStore {
                    guard let found = try relayStore.credentials(for: relay.endpoint, requiring: target.accountRelayID) else {
                        throw DeskError.invalid(QuietDeskText.text("节点已变化，请重新选择。"))
                    }
                    current = found
                } else if target.accountRelayID != nil {
                    throw DeskError.invalid("来自账号的中继节点已不可用")
                } else {
                    guard let accessKey = target.relayAccessKey else { throw RelayServiceError.unauthorized }
                    current = RelayConfiguredCredentials(accessKey: accessKey, certificate: target.relayCertificate,
                                                        leafPin: target.relayLeafPin)
                }
                let bridge = try RelayViewerBridge(
                    endpoint: relay.endpoint,
                    credential: .accessKey(current.accessKey),
                    deviceID: relay.deviceID,
                    udpEnabled: target.udpEnabled,
                    trustedCertificate: current.certificate,
                    leafPin: current.leafPin,
                    peerAssist: target.relayPeerAssist
                )
                self.relayBridge = bridge
                self.bindRelayPath(bridge, generation: generation)
                bridge.onReady = { [weak self, weak bridge] localPort in
                    Task { @MainActor [weak self, weak bridge] in
                        guard let self, let bridge, self.relayBridge === bridge, self.attemptGeneration == generation else { return }
                        self.beginPeerConnection(
                            host: "127.0.0.1",
                            port: localPort,
                            handshakeTimeout: target.handshakeTimeout,
                            target: target,
                            generation: generation
                        )
                    }
                }
                bridge.onClose = { [weak self, weak bridge] error in
                    let setupFailed = bridge?.failedBeforeDesktopStream == true
                    Task { @MainActor [weak self, weak bridge] in
                        guard let self, let bridge, self.relayBridge === bridge, self.attemptGeneration == generation, setupFailed else { return }
                        let retryable: Bool = {
                            if let svc = error as? RelayServiceError { return svc.retryable }
                            if let tr = error as? RelayTransportError { return tr.retryable }
                            return true
                        }()
                        self.handlePeerClosed(reason: error.localizedDescription, peerRetryable: retryable)
                    }
                }
                bridge.start()
            } catch {
                reportReason = .classify(error)
                transition(to: .ended(reason: error.localizedDescription))
                updateIdleTimer()
            }
            return
        }

        usingRelayTransport = false
        let directTimeout = (target.relay?.strategy == .automatic && (target.accountRelayID != nil || target.relayAccessKey != nil))
            ? min(3.5, target.handshakeTimeout)
            : target.handshakeTimeout

        mediaPathLabel = target.udpEnabled ? "TLS 控制 + DTLS 协商中" : "TLS 仅 TCP 模式"
        beginPeerConnection(
            host: trimmedHost,
            port: target.port,
            direct: true,
            handshakeTimeout: directTimeout,
            target: target,
            generation: generation
        )
    }

    func beginConnectionApproval(endpoint: NWEndpoint, target: Target, generation: UInt64) {
        guard let store,
              target.recordID.map(store.usesConnectionApproval) ?? (nearbySession != nil) else {
            transition(to: .ended(reason: "该连接记录缺少配对凭据。请返回设备列表检查连接设置。"))
            teardownActiveTransport()
            return
        }
        requestingConnectionApproval = true
        approvalTask = Task { @MainActor [weak self] in
            do {
                let credential = try await ConnectionApproval.request(
                    endpoint: endpoint,
                    name: store.localIdentity.name,
                    outboundProxy: self?.directProxy
                ) { [weak self] code in
                    Task { @MainActor [weak self] in
                        guard let self, self.attemptGeneration == generation, self.requestingConnectionApproval else { return }
                        self.comparisonCode = code
                    }
                }
                guard let self, self.attemptGeneration == generation, !Task.isCancelled else { return }
                self.approvalTask = nil
                let completedRelay = self.relayBridge
                self.relayBridge = nil
                completedRelay?.stop()
                self.pendingApprovedConnection = credential
                self.finishApprovedConnectionIfReady()
            } catch {
                guard let self, self.attemptGeneration == generation, !Task.isCancelled else { return }
                self.approvalTask = nil
                self.teardownActiveTransport()
                self.reportReason = .classify(error)
                self.transition(to: .ended(reason: error.localizedDescription))
            }
        }
    }

    private func finishApprovedConnectionIfReady() {
        guard comparisonConfirmed, let credential = pendingApprovedConnection,
              let store, let target else { return }
        do {
            if nearbySession != nil {
                nearbySession?.approval = credential
            } else if let recordID = target.recordID {
                try store.saveApprovedConnection(credential, for: recordID)
            } else { return }
            sessionPairingKey = credential.pairingKey
            // Approval used its own stream. Reopen the route for the authenticated desktop.
            dialAttempt(attemptNumber: 1)
        } catch {
            teardownActiveTransport()
            reportReason = .classify(error)
            transition(to: .ended(reason: error.localizedDescription))
        }
    }

    private func startNetworkMonitor() {
        stopNetworkMonitor()
        let monitor = NWPathMonitor()
        networkMonitor = monitor
        monitor.pathUpdateHandler = { [weak self, weak monitor] path in
            let sig = "\(path.status):" + path.availableInterfaces.map { "\($0.type)-\($0.name)" }.joined(separator: ",")
            let cellular = path.status == .satisfied && path.usesInterfaceType(.cellular) &&
                !path.usesInterfaceType(.wifi) && !path.usesInterfaceType(.wiredEthernet)
            Task { @MainActor [weak self, weak monitor] in
                guard let self, let monitor, self.networkMonitor === monitor else { return }
                if self.cellularPath != cellular { self.cellularPath = cellular }
                let previous = self.lastNetworkSignature
                self.lastNetworkSignature = sig
                guard previous != nil, previous != sig, path.status == .satisfied else { return }
                if self.phase == .connected {
                    self.mediaSession?.networkPathChanged()
                } else if case .reconnecting = self.phase, !self.isBackgrounded {
                    self.retryNow()
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "quietdesk.mobile.pathmonitor"))
    }

    func stopNetworkMonitor() {
        networkMonitor?.cancel()
        networkMonitor = nil
        if cellularPath { cellularPath = false }
        lastNetworkSignature = nil
    }
}
