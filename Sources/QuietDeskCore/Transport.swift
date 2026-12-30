import Foundation
import Network
import Security

public enum SecureTransport {
    static let pairingFailureCodes: [OSStatus] = [errSSLBadRecordMac, errSSLPeerDecryptError, errSSLPeerHandshakeFail]

    static func isTLSClosure(_ code: OSStatus) -> Bool {
        code == errSSLClosedGraceful || code == errSSLClosedNoNotify || code == errSSLClosedAbort
    }

    public static func tlsFailure(code: OSStatus, description: String, afterReady: Bool) -> (reason: String, retryable: Bool) {
        if afterReady, isTLSClosure(code) { return ("加密连接已关闭：\(description)", true) }
        if afterReady { return ("连接加密校验失败：\(description)", true) }
        return ("TLS 握手失败：\(description)", !pairingFailureCodes.contains(code))
    }

    public static func connectionFailureReason(_ error: NWError) -> String? {
        guard case .posix(let code) = error else { return nil }
        switch code {
        case .ECONNREFUSED: return "对方拒绝连接，可能已关闭共享或应用。已停止自动重连，请确认共享状态、地址和端口"
        case .EHOSTUNREACH: return "无法到达对方主机，请检查地址、网络与防火墙"
        case .ENETUNREACH: return "网络不可达，请检查本机网络连接与路由"
        default: return nil
        }
    }

    public static func parameters(key: PairingKey, responsiveAcknowledgements: Bool = false, screenWall: Bool = false) -> NWParameters {
        let prefix = screenWall ? ApprovalTransportFramer.wallTLSIdentityPrefix : ConnectionApproval.tlsIdentityPrefix
        let identity = key.approvedConnectionID.map { prefix + $0.uuidString.lowercased() } ?? "quietdesk-v1"
        return parameters(psk: key.data, identity: Data(identity.utf8), responsiveAcknowledgements: responsiveAcknowledgements,
                          approvedConnectionID: key.approvedConnectionID, screenWall: screenWall)
    }

    static func parameters(psk: Data, identity: Data, responsiveAcknowledgements: Bool,
                           approvedConnectionID: UUID? = nil, screenWall: Bool = false) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        psk.withUnsafeBytes { keyBytes in
            identity.withUnsafeBytes { identityBytes in
                sec_protocol_options_add_pre_shared_key(tls.securityProtocolOptions,
                    DispatchData(bytes: keyBytes) as __DispatchData, DispatchData(bytes: identityBytes) as __DispatchData)
            }
        }
        // Network.framework's external PSK path uses this TLS 1.2 AEAD suite.
        // There is no certificate validation bypass and no plaintext fallback.
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        sec_protocol_options_append_tls_ciphersuite(tls.securityProtocolOptions,
            tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))!)
        sec_protocol_options_set_peer_authentication_required(tls.securityProtocolOptions, false)
        sec_protocol_options_set_tls_tickets_enabled(tls.securityProtocolOptions, false)
        sec_protocol_options_set_tls_resumption_enabled(tls.securityProtocolOptions, false)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.disableAckStretching = responsiveAcknowledgements
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 15
        tcp.connectionTimeout = 10
        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.allowLocalEndpointReuse = true
        if let approvedConnectionID {
            parameters.defaultProtocolStack.applicationProtocols.append(ApprovalTransportFramer.clientOptions(id: approvedConnectionID, screenWall: screenWall))
        }
        return parameters
    }
}

// All callbacks and mutable connection state belong to this peer's queue.
public final class Peer {
    public let queue: DispatchQueue
    public var onReady: (() -> Void)?
    /// Takes over the raw byte stream on listeners that route approval or account exchanges.
    public var onUnsecuredReady: ((NWConnection) -> Void)?
    public var onMessage: ((Message) -> Void)?
    public var onMessageHandled: ((Message, @escaping @Sendable () -> Void) -> Void)?
    public var onClose: ((String) -> Void)?
    /// Lifecycle cleanup for the owner of the accepted connection, independent of its channel handlers.
    public var onTransportClosed: (() -> Void)?
    public var onTraffic: ((Int) -> Void)?
    /// This peer's own framed TCP bytes, in (sent, received) order.
    public var onTrafficDelta: ((UInt64, UInt64) -> Void)?
    public let trafficMeter = TrafficMeter()
    public var onRoundTripMilliseconds: ((Double) -> Void)?
    /// Evidence observed locally. A transport shutdown carries no remote rejection reason.
    public enum CloseEvidence: Sendable {
        case other, pairingRejected, closedBeforeReady, closedAfterReady

        init(_ error: NWError, ready: Bool) {
            switch error {
            case .tls(let code) where !ready && SecureTransport.pairingFailureCodes.contains(code):
                self = .pairingRejected
            case .tls(let code) where SecureTransport.isTLSClosure(code):
                self = ready ? .closedAfterReady : .closedBeforeReady
            case .posix(.ECONNRESET), .posix(.ECONNABORTED), .posix(.EPIPE):
                self = ready ? .closedAfterReady : .closedBeforeReady
            default:
                self = .other
            }
        }
    }
    public private(set) var closeEvidence: CloseEvidence = .other
    public private(set) var closeIsRetryable = false
    public private(set) var closeAllowsAlternateRoute = false
    public private(set) var closeHandshakeTimedOut = false
    public var closeIsSecurityFailure: Bool {
        guard let tlsErrorCode else { return false }
        return !ready || !SecureTransport.isTLSClosure(tlsErrorCode)
    }
    public private(set) var closeOutboundProxyFailure: OutboundProxy.Failure?
    private var tlsErrorCode: OSStatus?
    var allowsUnauthenticatedRouteRetry: Bool { !ready && tlsErrorCode == nil && closeAllowsAlternateRoute }
    public var isLocalNetwork: Bool { localNetworkClassification == true }
    public var queuedSendBytes: Int { pendingBytesLock.withLock { max(0, trackedPendingBytes) } }
    private let pendingBytesLock = NSLock()
    private var trackedPendingBytes = 0
    private let localNetworkStatus = LocalNetworkStatus()
    var localNetworkClassification: Bool? { usesProxy ? false : localNetworkStatus.read(connection.currentPath) }
    private let connection: NWConnection
    private let usesProxy: Bool
    private let requireApplicationOnly: Bool
    private var closed = false
    private var started = false
    private var isMapping = false
    private var isScreenWall = false
    private var isFileTransfer = false
    private var maximumReceiveBytes: Int {
        if isFileTransfer { return 512 * 1024 }
        if isScreenWall { return ScreenWallStream.maximumPacketBytes + 1 }
        return isMapping ? PortMappingTraffic.chunkBytes + 1 : Wire.maximumMessageBytes
    }
    private var sendContext = NWConnection.ContentContext.defaultMessage
    private var ready = false
    private var lastReceived = SessionClock.uptime
    private var livenessGrace = LocalSchedulingGrace()
    private var timer: DispatchSourceTimer?
    private var pendingBytes = 0 {
        didSet { pendingBytesLock.withLock { trackedPendingBytes = pendingBytes } }
    }
    private var deliverySequence: UInt64 = 0
    private var waitingForMessage = false
    private let idleTimeout: TimeInterval
    private let handshakeTimeout: TimeInterval
    private let heartbeatInterval: TimeInterval
    private let diagnostics: PerformanceDiagnostics?
    private var transportDiagnosticsSupported: Bool
    private var roundTrip = RoundTripProbe()
    private var roundTripDiagnostic: (identifier: UInt64, token: PerformanceDiagnostics.Token)?
    private var diagnosticsObserver: UUID?
    private var transportReport: (pending: NWConnection.PendingDataTransferReport, token: PerformanceDiagnostics.Token)?
    private var collectingTransportReport: (id: UUID, token: PerformanceDiagnostics.Token)?
    private var outgoing: [OutgoingMessage] = []
    private var videoPacer: VideoSendPacer?
    private var pacingTimer: DispatchSourceTimer?
    private var pacingScheduled = false
    private final class ReadBuffer {
        var data = Data()
        init(capacity: Int) { data.reserveCapacity(capacity) }
    }
    private final class OutgoingMessage {
        let data: Data
        let kind: MessageKind
        let identifier: UInt64?
        let queuedAt: PerformanceDiagnostics.Token?
        let completion: ((Bool) -> Void)?
        var offset = 0
        var submittedAt: PerformanceDiagnostics.Token?
        init(data: Data, kind: MessageKind, identifier: UInt64?, queuedAt: PerformanceDiagnostics.Token?, completion: ((Bool) -> Void)?) {
            self.data = data; self.kind = kind; self.identifier = identifier
            self.queuedAt = queuedAt; self.completion = completion
        }
    }

    public init(connection: NWConnection, idleTimeout: TimeInterval = 30, handshakeTimeout: TimeInterval = 15, heartbeatInterval: TimeInterval = 5, diagnostics: PerformanceDiagnostics? = nil, transportDiagnosticsSupported: Bool = true, qos: DispatchQoS = .userInteractive, usesProxy: Bool = false, requireApplicationOnly: Bool = false) {
        queue = DispatchQueue(label: "quietdesk.peer", qos: qos)
        self.connection = connection
        self.usesProxy = usesProxy
        self.requireApplicationOnly = requireApplicationOnly
        self.idleTimeout = idleTimeout
        self.handshakeTimeout = handshakeTimeout
        self.heartbeatInterval = heartbeatInterval
        self.diagnostics = diagnostics
        self.transportDiagnosticsSupported = transportDiagnosticsSupported
    }

    /// Install handlers on the peer queue before acknowledging the message being dispatched.
    public func configureDuringDelivery(_ update: @escaping () -> Void) {
        queue.async { [weak self] in
            guard let self, self.waitingForMessage, !self.closed else { return }
            update()
        }
    }

    public func start() {
        queue.async { [self] in
            guard !started, !closed else { return }
            started = true
            livenessGrace = LocalSchedulingGrace()
            diagnosticsObserver = diagnostics?.observeEnableChanges { [weak self] in
                self?.queue.async { [weak self] in self?.updateTransportDiagnostics() }
            }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + heartbeatInterval, repeating: heartbeatInterval)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                self.collectTransportDiagnostics()
                let now = SessionClock.uptime
                let timeout = self.ready ? self.idleTimeout : self.handshakeTimeout
                self.livenessGrace.observe(now: now, interval: self.heartbeatInterval, allowance: min(5, timeout))
                // A file write or full mapping window can delay the next read and pong.
                // Keep sending heartbeats while the consumer handles its frame.
                let waitingForConsumer = (self.isMapping || self.isFileTransfer) && self.waitingForMessage
                if !waitingForConsumer, !self.livenessGrace.isActive(at: now), now - self.lastReceived > timeout {
                    self.closeHandshakeTimedOut = !self.ready
                    self.closeAllowsAlternateRoute = !self.ready && !self.usesProxy
                    if self.usesProxy, !self.ready {
                        self.closeOutboundProxyFailure = .connection
                        self.finish(OutboundProxy.Failure.connection.localizedDescription, retryable: true)
                        return
                    }
                    self.finish(self.ready ? "连接超过 \(Int(self.idleTimeout)) 秒无数据" : "建立连接超时，请检查地址或远端状态")
                } else if self.ready {
                    self.sendHeartbeat()
                }
            }
            self.timer = timer
            timer.resume()
            connection.stateUpdateHandler = { [weak self] state in
                guard let self, !self.closed else { return }
                switch state {
                case .ready:
                    if let handler = self.onUnsecuredReady, connection.metadata(definition: NWProtocolTLS.definition) == nil {
                        self.onUnsecuredReady = nil
                        self.timer?.cancel()
                        self.timer = nil
                        handler(self.connection)
                        return
                    }
                    let role = MediaSecureTransport.negotiatedRole(on: connection)
                    // A legacy listener may complete TLS with no ALPN. Stop before reading its first message.
                    if self.requireApplicationOnly && role != .applicationOnly {
                        self.finish("对端不支持仅应用模式，已停止连接", retryable: false)
                        return
                    }
                    self.isScreenWall = role == .screenWall
                    self.ready = true
                    self.tlsErrorCode = nil
                    self.lastReceived = SessionClock.uptime
                    self.updateTransportDiagnostics()
                    self.onReady?()
                    if self.onRoundTripMilliseconds != nil { self.sendHeartbeat() }
                    self.receiveHeader()
                case .failed(let error):
                    if case .tls(let code) = error {
                        self.tlsErrorCode = code
                        let failure = SecureTransport.tlsFailure(code: code, description: error.localizedDescription, afterReady: self.ready)
                        self.finish(failure.reason, retryable: failure.retryable, evidence: .init(error, ready: self.ready))
                    }
                    else if self.usesProxy, !self.ready {
                        let failure = OutboundProxy.Failure(transportError: error)
                        self.closeOutboundProxyFailure = failure
                        self.finish(failure.localizedDescription, retryable: failure.retryable)
                    } else {
                        self.closeAllowsAlternateRoute = true
                        self.finish(SecureTransport.connectionFailureReason(error) ?? "连接失败：\(error.localizedDescription)",
                                    retryable: error != .posix(.ECONNREFUSED), evidence: .init(error, ready: self.ready))
                    }
                case .waiting(let error):
                    if case .tls(let code) = error { self.tlsErrorCode = code }
                    if case .tls(let code) = error, SecureTransport.pairingFailureCodes.contains(code) {
                        self.finish("TLS 配对验证失败：\(error.localizedDescription)", retryable: false, evidence: .init(error, ready: self.ready))
                    } else if self.usesProxy, !self.ready,
                              !OutboundProxy.Failure(transportError: error).retryable {
                        let failure = OutboundProxy.Failure(transportError: error)
                        self.closeOutboundProxyFailure = failure
                        self.finish(failure.localizedDescription, retryable: false)
                    } else if !self.usesProxy, let reason = SecureTransport.connectionFailureReason(error) {
                        self.closeAllowsAlternateRoute = true
                        self.finish(reason, retryable: error != .posix(.ECONNREFUSED), evidence: .init(error, ready: self.ready))
                    }
                case .cancelled: self.finish("连接已关闭")
                default: break
                }
            }
            connection.start(queue: queue)
        }
    }

    private func sendHeartbeat() {
        let payload = onRoundTripMilliseconds == nil ? nil : roundTrip.begin(at: SessionClock.now)
        if let payload {
            roundTripDiagnostic = nil
            if let token = diagnostics?.start() {
                var reader = ByteReader(payload)
                if let identifier: UInt64 = try? reader.take() { roundTripDiagnostic = (identifier, token) }
            }
        }
        send(Message(.ping, payload ?? Data()))
    }

    private func updateTransportDiagnostics() {
        guard !closed, ready, transportDiagnosticsSupported, let diagnostics, let token = diagnostics.start() else {
            transportReport = nil
            collectingTransportReport = nil
            return
        }
        if let report = transportReport, !diagnostics.accepts(report.token) { transportReport = nil }
        if let collection = collectingTransportReport, !diagnostics.accepts(collection.token) { collectingTransportReport = nil }
        if transportReport == nil, collectingTransportReport == nil {
            transportReport = (connection.startDataTransferReport(), token)
        }
    }

    public func setTransportDiagnosticsSupported(_ supported: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            self.transportDiagnosticsSupported = supported
            self.updateTransportDiagnostics()
        }
    }

    private func collectTransportDiagnostics() {
        guard let report = transportReport, let diagnostics, diagnostics.accepts(report.token) else {
            updateTransportDiagnostics()
            return
        }
        transportReport = nil
        let collection = UUID()
        let token = report.token
        collectingTransportReport = (collection, token)
        report.pending.collect(queue: queue) { [weak self] result in
            guard let self, !self.closed, self.collectingTransportReport?.id == collection else { return }
            self.collectingTransportReport = nil
            if diagnostics.accepts(token), result.duration.isFinite, result.duration > 0, !result.pathReports.isEmpty {
                let path = result.aggregatePathReport
                for (metric, seconds) in [(PerformanceMetric.tcpSmoothedRTT, path.transportSmoothedRTT),
                                          (.tcpMinimumRTT, path.transportMinimumRTT), (.tcpRTTVariance, path.transportRTTVariance),
                                          (.tcpReportDuration, result.duration)] {
                    if seconds.isFinite, seconds >= 0, let microseconds = Int(exactly: (seconds * 1_000_000).rounded()) {
                        diagnostics.recordValue(metric, microseconds, token: token)
                    }
                }
                for (metric, bytes) in [(PerformanceMetric.tcpRetransmittedBytes, path.retransmittedTransportByteCount),
                                        (.tcpOutOfOrderBytes, path.receivedTransportOutOfOrderByteCount),
                                        (.tcpSentBytes, path.sentTransportByteCount), (.tcpReceivedBytes, path.receivedTransportByteCount)] {
                    if let value = Int(exactly: bytes) { diagnostics.recordValue(metric, value, token: token) }
                }
            }
            self.updateTransportDiagnostics()
        }
    }

    public func send(_ message: Message, completion: ((Bool) -> Void)? = nil) {
        sendGuarded(message, committing: { $0() }, completion: completion)
    }

    /// A real-time sample may expire while the transport queue is busy.
    public func sendRealtime(_ message: Message, fresh: @escaping () -> Bool, completion: ((Bool) -> Void)? = nil) {
        sendGuarded(message, committing: { commit in
            if fresh() { commit() }
            else { completion?(false) }
        }, completion: completion)
    }

    func sendGuarded(_ message: Message, committing: @escaping (@escaping () -> Void) -> Void,
              completion: ((Bool) -> Void)? = nil) {
        let queuedAt = diagnostics?.start()
        let kind = message.kind
        queue.async { [self] in
            committing { [self] in
                guard ready, !closed else { completion?(false); return }
                let identifier = diagnosticIdentifier(for: message)
                do {
                    let data = try message.framed()
                    guard pendingBytes + data.count <= Wire.maximumMessageBytes * 2 else {
                        finish("网络发送队列已满")
                        completion?(false)
                        return
                    }
                    pendingBytes += data.count
                    diagnostics?.recordValue(.pendingSendBytes, pendingBytes, kind: kind, identifier: identifier)
                    outgoing.append(OutgoingMessage(data: data, kind: kind, identifier: identifier, queuedAt: queuedAt, completion: completion))
                    submitOutgoing()
                } catch {
                    finish(error.localizedDescription)
                    completion?(false)
                }
            }
        }
    }

    // Applies to video messages not yet fully submitted; nil submits them at once as before.
    public func setVideoPacing(_ pacing: VideoSendPacing?) {
        queue.async { [self] in
            guard !closed, videoPacer?.pacing != pacing else { return }
            videoPacer = pacing.map { VideoSendPacer($0, now: SessionClock.now) }
            submitOutgoing()
        }
    }

    // Messages keep their order; only video bytes wait for pacing credit.
    private func submitOutgoing() {
        while !closed, let message = outgoing.first {
            var count = message.data.count - message.offset
            if message.kind == .video || message.kind == .mediaFrame, var pacer = videoPacer {
                let step = pacer.next(remaining: count, now: SessionClock.now)
                videoPacer = pacer
                guard step.bytes > 0 else { schedulePacing(after: step.delay); return }
                count = step.bytes
            }
            if message.offset == 0 {
                diagnostics?.record(.sendQueue, since: message.queuedAt, kind: message.kind, identifier: message.identifier)
                message.submittedAt = diagnostics?.start()
            }
            let range = message.offset..<(message.offset + count)
            message.offset = range.upperBound
            let last = message.offset == message.data.count
            if last { outgoing.removeFirst() }
            submit(message, range: range, last: last)
        }
    }

    private func submit(_ message: OutgoingMessage, range: Range<Int>, last: Bool) {
        let content = range.count == message.data.count ? message.data : message.data.subdata(in: range)
        let meter = trafficMeter
        connection.send(content: content, contentContext: sendContext, completion: .contentProcessed { [weak self, onTrafficDelta] error in
            if last {
                if let self, !self.closed {
                    self.diagnostics?.record(.sendCompletion, since: message.submittedAt, kind: message.kind, identifier: message.identifier)
                }
                if error == nil {
                    let sentBytes = UInt64(message.data.count)
                    meter.record(sentBytes: sentBytes)
                    onTrafficDelta?(sentBytes, 0)
                }
            }
            guard let self else { if last { message.completion?(false) }; return }
            self.pendingBytes -= range.count
            if let error {
                if case .tls(let code) = error { self.tlsErrorCode = code }
                self.finish("发送失败：\(error.localizedDescription)", evidence: .init(error, ready: self.ready))
            }
            if last {
                self.onTraffic?(message.data.count)
                message.completion?(error == nil && !self.closed)
            }
        })
    }

    private func schedulePacing(after delay: TimeInterval) {
        guard !pacingScheduled else { return }
        pacingScheduled = true
        if let pacingTimer {
            pacingTimer.schedule(deadline: .now() + delay, leeway: .microseconds(200))
            return
        }
        // Strict timing keeps background timer coalescing from throttling a paced frame.
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.pacingScheduled = false
            self.submitOutgoing()
        }
        timer.schedule(deadline: .now() + delay, leeway: .microseconds(200))
        pacingTimer = timer
        timer.resume()
    }

    public func close(_ reason: String = "已断开连接", retryable: Bool = false) {
        queue.async { [weak self] in self?.finish(reason, retryable: retryable) }
    }

    func close(_ reason: String, retryable: Bool, completion: (() -> Void)?) {
        queue.async { [self] in
            finish(reason, retryable: retryable)
            completion?()
        }
    }

    private func finish(_ reason: String, retryable: Bool = true, evidence: CloseEvidence = .other) {
        guard !closed else { return }
        closed = true
        closeEvidence = evidence
        closeIsRetryable = retryable
        timer?.cancel()
        timer = nil
        pacingTimer?.cancel()
        pacingTimer = nil
        pacingScheduled = false
        videoPacer = nil
        let unsent = outgoing
        outgoing.removeAll()
        pendingBytes = 0
        roundTripDiagnostic = nil
        transportReport = nil
        collectingTransportReport = nil
        if let diagnosticsObserver { diagnostics?.removeEnableObserver(diagnosticsObserver); self.diagnosticsObserver = nil }
        connection.stateUpdateHandler = nil
        connection.cancel()
        onTransportClosed?()
        onTransportClosed = nil
        onClose?(reason)
        onReady = nil
        onMessage = nil
        onMessageHandled = nil
        onClose = nil
        onTraffic = nil
        onTrafficDelta = nil
        onRoundTripMilliseconds = nil
        // Messages still waiting for pacing never reached Network.framework.
        for message in unsent { message.completion?(false) }
    }

    // Set from onReady, on the peer queue, before the first header can allocate a body.
    func prepareForMapping() -> Bool {
        guard MediaSecureTransport.negotiatedRole(on: connection) == .portMapping else { return false }
        configureBackgroundTransport(identifier: "quietdesk-mapping")
        isMapping = true
        return true
    }

    /// Call synchronously from onReady before Peer receives its first framed message.
    public func prepareForFileTransfer() -> Bool {
        guard MediaSecureTransport.negotiatedRole(on: connection) == .fileTransfer else { return false }
        configureBackgroundTransport(identifier: "quietdesk-files")
        trafficMeter.onUpdate = nil
        isFileTransfer = true
        return true
    }

    private func configureBackgroundTransport(identifier: String) {
        let metadata = NWProtocolIP.Metadata()
        metadata.serviceClass = .background
        sendContext = NWConnection.ContentContext(identifier: identifier, metadata: [metadata])
        onTraffic = nil
        onTrafficDelta = nil
        onRoundTripMilliseconds = nil
        onReady = nil
        transportDiagnosticsSupported = false
        updateTransportDiagnostics()
    }

    private func receiveHeader() {
        let headerStartedAt = diagnostics?.start()
        readExactly(4) { [weak self] data in
            guard let self, !self.closed else { return }
            self.diagnostics?.record(.receiveHeaderWait, since: headerStartedAt)
            do {
                var reader = ByteReader(data)
                let size: UInt32 = try reader.take()
                guard size >= 1, size <= self.maximumReceiveBytes else {
                    throw DeskError.invalid("无效的消息长度")
                }
                let bodyStartedAt = self.diagnostics?.start()
                self.readExactly(Int(size)) { [weak self] body in
                    guard let self else { return }
                    do {
                        let message = try Wire.decodeBody(body)
                        let identifier = self.diagnosticIdentifier(for: message)
                        self.diagnostics?.record(.receiveBody, since: bodyStartedAt, kind: message.kind, identifier: identifier)
                        switch message.kind {
                        case .ping: self.send(Message(.pong, message.payload.count == 8 ? message.payload : Data()))
                        case .pong:
                            if let milliseconds = self.roundTrip.complete(message.payload, at: SessionClock.now) {
                                if let diagnostic = self.roundTripDiagnostic {
                                    self.diagnostics?.record(.roundTrip, since: diagnostic.token, kind: .pong, identifier: diagnostic.identifier)
                                    self.roundTripDiagnostic = nil
                                }
                                self.onRoundTripMilliseconds?(milliseconds)
                            }
                        default:
                            if let handle = self.onMessageHandled {
                                self.deliverySequence &+= 1
                                let sequence = self.deliverySequence
                                self.waitingForMessage = true
                                let handlingStartedAt = self.diagnostics?.start()
                                let kind = message.kind
                                let resume: @Sendable () -> Void = { [weak self] in
                                    guard let self, !self.closed, self.waitingForMessage,
                                          self.deliverySequence == sequence else { return }
                                    self.diagnostics?.record(.messageHandler, since: handlingStartedAt, kind: kind, identifier: identifier)
                                    self.waitingForMessage = false
                                    if self.isMapping || self.isFileTransfer { self.lastReceived = SessionClock.uptime }
                                    self.receiveHeader()
                                }
                                handle(message) { [queue = self.queue] in queue.async(execute: resume) }
                                return
                            }
                            self.onMessage?(message)
                        }
                        self.receiveHeader()
                    } catch { self.finish(error.localizedDescription, retryable: false) }
                }
            } catch { self.finish(error.localizedDescription, retryable: false) }
        }
    }

    private func diagnosticIdentifier(for message: Message) -> UInt64? {
        guard diagnostics?.isEnabled == true else { return nil }
        var reader = ByteReader(message.payload)
        switch message.kind {
        case .video:
            guard message.payload.count >= 13, let sequence: UInt32 = try? reader.take() else { return nil }
            return UInt64(sequence)
        case .mediaFrame:
            return try? MediaFrame.decode(message.payload).header.frameID
        case .acknowledgement:
            guard message.payload.count == 4, let sequence: UInt32 = try? reader.take() else { return nil }
            return UInt64(sequence)
        case .ping, .pong:
            guard message.payload.count == 8 else { return nil }
            return try? reader.take() as UInt64
        default: return nil
        }
    }

    private func readExactly(_ count: Int, accumulated: ReadBuffer? = nil, completion: @escaping (Data) -> Void) {
        guard !closed else { return }
        let buffer = accumulated ?? ReadBuffer(capacity: count)
        let remaining = count - buffer.data.count
        connection.receive(minimumIncompleteLength: 1, maximumLength: min(65_536, remaining)) { [weak self] data, _, ended, error in
            guard let self, !self.closed else { return }
            if let data, !data.isEmpty {
                buffer.data.append(data)
                self.lastReceived = SessionClock.uptime
                let receivedBytes = UInt64(data.count)
                self.trafficMeter.record(receivedBytes: receivedBytes)
                self.onTrafficDelta?(0, receivedBytes)
                self.onTraffic?(data.count)
            }
            if buffer.data.count == count {
                completion(buffer.data)
            } else if let error {
                if case .tls(let code) = error { self.tlsErrorCode = code }
                self.finish("接收失败：\(error.localizedDescription)", evidence: .init(error, ready: self.ready))
            } else if ended {
                self.finish("对方已断开连接", evidence: .closedAfterReady)
            } else {
                self.readExactly(count, accumulated: buffer, completion: completion)
            }
        }
    }

    deinit {
        if let diagnosticsObserver { diagnostics?.removeEnableObserver(diagnosticsObserver) }
        timer?.cancel()
        pacingTimer?.cancel()
        connection.cancel()
        for message in outgoing { message.completion?(false) }
    }
}
