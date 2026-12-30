import Foundation
import Network
import Security

public enum RelayTransportError: Error, LocalizedError, Sendable {
    case network, certificate, timeout, cancelled, queueFull
    case ticketUnsupported, ticketRejected, ticketUnavailable
    public var errorDescription: String? {
        switch self {
        case .network: return "中继网络连接失败或已关闭"
        case .certificate: return "中继服务证书校验或 TLS 握手失败；请检查 IP/域名、有效期及已保存的节点证书，证书更换后需重新核对"
        case .timeout: return "中继连接或响应超时"
        case .cancelled: return "中继连接已取消"
        case .queueFull: return "中继发送队列已满"
        case .ticketUnsupported: return "此中继节点不支持票据接入"
        case .ticketRejected: return "中继节点可能不支持票据接入，或当前票据已被拒绝"
        case .ticketUnavailable: return "无法取得中继票据"
        }
    }
    public var retryable: Bool {
        switch self {
        case .certificate, .cancelled, .ticketUnsupported, .ticketRejected: return false
        default: return true
        }
    }
}

// Callbacks and transport state use the supplied serial queue. Configure callbacks before start.
// This channel terminates only service TLS; raw bytes remain encrypted by desktop TLS/DTLS.
public final class RelayTLSChannel: @unchecked Sendable {
    public var onReady: (() -> Void)?
    public var onClose: ((Error) -> Void)?
    public let queue: DispatchQueue
    private let connection: NWConnection?
    /// Set instead of `connection` when the channel is one stream of a multiplexed session.
    private let stream: RelayMuxStream?
    private let muxScope: RelayMuxScope?
    private let usesProxy: Bool
    private var started = false
    private var ready = false
    private var closed = false
    private var handshakeID: UUID?
    private var handshakeDeadline = 0.0
    private var handshakeGrace = LocalSchedulingGrace()
    private var readID: UUID?
    private var readDeadline = 0.0
    private var readGrace = LocalSchedulingGrace()
    private var readCompletion: ((Result<RelayMessage, Error>) -> Void)?
    private var ticketRequestStarted = false
    private var ticketRequest: Task<Void, Never>?
    private var local: NWConnection?
    private var raw = false
    private let credit = NSLock()
    private var reservedBytes = 0
    private var creditClosed = false
    private var sends: [UUID: (bytes: Int, complete: (Bool) -> Void)] = [:]
    private static let maximumPendingBytes = 1_024 * 1_024

    static func failure(for error: NWError) -> RelayTransportError {
        guard case .tls(let status) = error else { return .network }
        // TLS also reports socket shutdowns and timeouts. Treating them as certificate
        // failures permanently stops registration retries after a transient outage.
        switch status {
        case errSSLClosedGraceful, errSSLClosedAbort, errSSLClosedNoNotify,
             errSSLConnectionRefused, errSSLTransportReset: return .network
        case errSSLNetworkTimeout: return .timeout
        default: return .certificate
        }
    }

    public init(endpoint: RelayEndpoint, queue: DispatchQueue, certificateAuthorities: [Data] = [],
                trustedCertificate: RelayNodeCertificate? = nil, leafPin: RelayLeafPin? = nil) throws {
        self.queue = queue; stream = nil
        muxScope = RelayMuxScope(endpoint: endpoint, authorities: certificateAuthorities, certificate: trustedCertificate, leafPin: leafPin)
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_set_peer_authentication_required(options, true)
        sec_protocol_options_set_tls_server_name(options, endpoint.host)
        if let leafPin {
            guard trustedCertificate == nil, certificateAuthorities.isEmpty else { throw RelayServiceError.invalid }
            sec_protocol_options_set_verify_block(options, { _, supplied, complete in
                let trust = sec_trust_copy_ref(supplied).takeRetainedValue()
                complete(leafPin.evaluate(trust, endpoint: endpoint))
            }, queue)
        } else if let trustedCertificate {
            guard certificateAuthorities.isEmpty else { throw RelayServiceError.invalid }
            sec_protocol_options_set_verify_block(options, { _, supplied, complete in
                let trust = sec_trust_copy_ref(supplied).takeRetainedValue()
                complete(trustedCertificate.evaluate(trust, endpoint: endpoint))
            }, queue)
        } else if !certificateAuthorities.isEmpty {
            guard certificateAuthorities.count <= 8, certificateAuthorities.allSatisfy({ !$0.isEmpty && $0.count <= 65_536 }) else {
                throw RelayServiceError.invalid
            }
            let authorities = try certificateAuthorities.map { data -> SecCertificate in
                guard let certificate = SecCertificateCreateWithData(nil, data as CFData) else { throw RelayServiceError.invalid }
                return certificate
            }
            // Explicit isolated anchors still require chain and hostname validation. The app
            // uses system trust by default; this does not change the machine's trust store.
            sec_protocol_options_set_verify_block(options, { _, supplied, complete in
                let trust = sec_trust_copy_ref(supplied).takeRetainedValue()
                guard SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, endpoint.host as CFString)) == errSecSuccess,
                      SecTrustSetAnchorCertificates(trust, authorities as CFArray) == errSecSuccess,
                      SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
                      SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess else { complete(false); return }
                complete(SecTrustEvaluateWithError(trust, nil))
            }, queue)
        }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true; tcp.disableAckStretching = true; tcp.connectionTimeout = 10
        tcp.enableKeepalive = true; tcp.keepaliveIdle = 15
        let parameters = NWParameters(tls: tls, tcp: tcp)
        let proxy = try OutboundProxyRouting.proxy(.relay)
        let port = NWEndpoint.Port(rawValue: endpoint.port)!
        let upstream = try proxy?.endpoint(for: endpoint.host, port: port, using: parameters)
            ?? .hostPort(host: NWEndpoint.Host(endpoint.host), port: port)
        usesProxy = proxy != nil
        connection = NWConnection(to: upstream, using: parameters)
    }

    init(stream: RelayMuxStream, queue: DispatchQueue) {
        self.queue = queue; self.stream = stream; connection = nil; muxScope = nil; usesProxy = false
    }

    var multiplexed: Bool { stream != nil }
    private var transportFailure: Error { stream?.failure ?? RelayTransportError.network }

    private func transportSend(_ data: Data, completion: @escaping (Bool) -> Void) {
        if let stream { stream.send(data, completion: completion) }
        else { connection?.send(content: data, completion: .contentProcessed { completion($0 == nil) }) }
    }

    /// Completes with received bytes and whether they are the last, or nil when the transport failed or ended.
    private func transportReceive(maximumLength: Int, completion: @escaping (Data?, Bool) -> Void) {
        if let stream { stream.receive(maximumLength: maximumLength) { completion($0, false) } }
        else {
            connection?.receive(minimumIncompleteLength: 1, maximumLength: maximumLength) { data, _, ended, error in
                completion(error == nil ? data : nil, ended)
            }
        }
    }

    private func connectionFailure(_ error: NWError) -> Error {
        let failure = Self.failure(for: error)
        if usesProxy, failure == .network, !ready { return OutboundProxy.Failure(transportError: error) }
        return failure
    }

    public func start() {
        queue.async { [self] in
            guard !started, !closed else { return }
            started = true
            guard let connection else {
                // The session carries the stream; requests wait in it until the session is up.
                ready = true; onReady?(); return
            }
            let id = UUID(); handshakeID = id
            handshakeDeadline = SessionClock.uptime + 10
            handshakeGrace = LocalSchedulingGrace()
            connection.stateUpdateHandler = { [weak self] state in
                guard let self, !self.closed else { return }
                switch state {
                case .ready:
                    self.ready = true; self.handshakeID = nil; self.handshakeDeadline = 0; self.onReady?()
                case .failed(let error):
                    self.finish(self.connectionFailure(error))
                case .waiting(let error):
                    if case .tls = error { self.finish(Self.failure(for: error)) }
                    else if self.usesProxy {
                        let failure = OutboundProxy.Failure(transportError: error)
                        if !failure.retryable { self.finish(failure) }
                    }
                case .cancelled: self.finish(RelayTransportError.network)
                default: break
                }
            }
            connection.start(queue: queue)
            arm(handshake: id)
        }
    }

    private func arm(handshake id: UUID) {
        let remaining = handshakeDeadline - SessionClock.uptime
        guard handshakeID == id, remaining.isFinite else { return }
        let delay = min(5, max(0.05, remaining))
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.handshakeID == id else { return }
            let now = SessionClock.uptime
            self.handshakeGrace.observe(now: now, interval: delay, allowance: 5)
            self.handshakeDeadline = max(self.handshakeDeadline, self.handshakeGrace.until)
            if now >= self.handshakeDeadline { if self.usesProxy { self.finish(OutboundProxy.Failure.connection) }
                else { self.finish(RelayTransportError.timeout) }
            } else { self.arm(handshake: id) }
        }
    }

    /// Starts the first request from onReady, after the service TLS identity has been checked.
    func request(_ message: RelayMessage, credential: RelayAccessCredential, timeout: TimeInterval,
                 completion: @escaping (Result<RelayMessage, Error>) -> Void) {
        switch credential {
        case .viewerTicket(let provide):
            request(message, credential: .ticket { try await provide(message.op) }, timeout: timeout, completion: completion)
        case .accessKey(let key):
            var authorized = message
            authorized.accessKey = key
            send(authorized)
            readMessage(timeout: timeout, completion: completion)
        case .ticket(let provide):
            guard !ticketRequestStarted else { return }; ticketRequestStarted = true
            readMessage(timeout: timeout) { result in
                if case .success(let reply) = result, reply.op == .error, reply.error == .unauthorized {
                    completion(.failure(RelayTransportError.ticketRejected))
                } else {
                    completion(result)
                }
            }
            ticketRequest = Task { [weak self] in
                let outcome: Result<String, RelayTransportError>
                do {
                    outcome = .success(try await provide())
                } catch is CancellationError {
                    outcome = .failure(.cancelled)
                } catch {
                    outcome = .failure(.ticketUnavailable)
                }
                guard !Task.isCancelled, let self else { return }
                self.queue.async { [weak self] in
                    guard let self, self.ticketRequest != nil, !self.closed else { return }
                    self.ticketRequest = nil
                    switch outcome {
                    case .success(let ticket):
                        var authorized = message
                        authorized.ticket = ticket
                        self.send(authorized)
                    case .failure(let error):
                        self.finish(error)
                    }
                }
            }
        }
    }

    public func send(_ message: RelayMessage, completion: @escaping (Bool) -> Void = { _ in }) {
        do { sendBytes(try message.framed(), completion: completion) }
        catch { queue.async { [weak self] in completion(false); self?.finish(error) } }
    }

    /// Raw bytes after the message exchange, for a session's frames.
    func sendRaw(_ data: Data, completion: @escaping (Bool) -> Void) { sendBytes(data, completion: completion) }

    func receiveRaw(_ handler: @escaping (Data) -> Void) {
        queue.async { [self] in
            guard ready, !closed, !raw, readID == nil else { finish(RelayServiceError.invalid); return }
            raw = true
            receiveRawBytes(handler)
        }
    }

    private func receiveRawBytes(_ handler: @escaping (Data) -> Void) {
        transportReceive(maximumLength: 65_536) { [weak self] data, ended in
            guard let self, !self.closed else { return }
            guard let data, !data.isEmpty else { self.finish(RelayTransportError.network); return }
            handler(data)
            if ended { self.finish(RelayTransportError.network) } else { self.receiveRawBytes(handler) }
        }
    }

    private func sendBytes(_ data: Data, completion: @escaping (Bool) -> Void) {
        let accepted = credit.withLock { () -> Bool in
            guard !creditClosed, !data.isEmpty, data.count <= 65_536,
                  data.count <= Self.maximumPendingBytes - reservedBytes else { return false }
            reservedBytes += data.count; return true
        }
        guard accepted else {
            queue.async { [weak self] in completion(false); self?.finish(RelayTransportError.queueFull) }
            return
        }
        queue.async { [self] in
            guard ready, !closed else { credit.withLock { reservedBytes -= data.count }; completion(false); return }
            let id = UUID()
            sends[id] = (data.count, completion)
            transportSend(data) { [weak self] sent in
                guard let self, let pending = self.sends.removeValue(forKey: id) else { return }
                self.credit.withLock { self.reservedBytes -= pending.bytes }
                pending.complete(sent && !self.closed)
                if !sent { self.finish(self.transportFailure) }
            }
        }
    }

    public func readMessage(timeout: TimeInterval = 45, completion: @escaping (Result<RelayMessage, Error>) -> Void) {
        queue.async { [self] in
            guard ready, !closed, !raw, readID == nil, timeout.isFinite, timeout > 0 else {
                completion(.failure(RelayTransportError.network)); return
            }
            let id = UUID(); readID = id; readCompletion = completion
            readDeadline = SessionClock.uptime + timeout
            readGrace = LocalSchedulingGrace()
            readExactly(4, id: id) { [weak self] prefix in
                guard let self else { return }
                do {
                    var reader = ByteReader(prefix)
                    let size: UInt32 = try reader.take()
                    guard size > 0, size <= RelayMessage.maximumBytes else { throw RelayServiceError.invalid }
                    self.readExactly(Int(size), id: id) { [weak self] body in
                        guard let self, self.readID == id else { return }
                        do {
                            let message = try RelayMessage.decode(body)
                            if let scope = self.muxScope, message.capabilities?.contains("mux1") == true {
                                RelayMuxSupport.remember(scope)
                            }
                            let callback = self.readCompletion; self.readCompletion = nil; self.readID = nil; self.readDeadline = 0
                            callback?(.success(message))
                        } catch { self.finish(RelayServiceError.invalid) }
                    }
                } catch { self.finish(RelayServiceError.invalid) }
            }
            arm(read: id, timeout: timeout)
        }
    }

    private func arm(read id: UUID, timeout: TimeInterval) {
        let remaining = readDeadline - SessionClock.uptime
        guard readID == id, remaining.isFinite else { return }
        let delay = min(5, max(0.05, remaining))
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.readID == id else { return }
            let now = SessionClock.uptime
            self.readGrace.observe(now: now, interval: delay, allowance: min(5, timeout))
            self.readDeadline = max(self.readDeadline, self.readGrace.until)
            if now >= self.readDeadline { self.finish(RelayTransportError.timeout) }
            else { self.arm(read: id, timeout: timeout) }
        }
    }

    private func readExactly(_ count: Int, id: UUID, data: Data = Data(), completion: @escaping (Data) -> Void) {
        guard readID == id, !closed else { return }
        transportReceive(maximumLength: count - data.count) { [weak self] part, ended in
            guard let self, self.readID == id, !self.closed else { return }
            guard let part, !part.isEmpty else { self.finish(self.transportFailure); return }
            var received = data; received.append(part)
            if received.count == count { completion(received) }
            else if ended { self.finish(RelayTransportError.network) }
            else { self.readExactly(count, id: id, data: received, completion: completion) }
        }
    }

    public func forward(to local: NWConnection) {
        queue.async { [self] in
            guard ready, !closed, !raw, readID == nil else { finish(RelayServiceError.invalid); return }
            raw = true; self.local = local
            receiveRemoteBytes(); receiveLocalBytes()
        }
    }

    private func receiveRemoteBytes() {
        guard !closed, let local else { return }
        transportReceive(maximumLength: 32_768) { [weak self] data, ended in
            guard let self, !self.closed else { return }
            guard let data, !data.isEmpty else { self.finish(RelayTransportError.network); return }
            local.send(content: data, completion: .contentProcessed { [weak self] error in
                guard let self, !self.closed else { return }
                if error != nil || ended { self.finish(RelayTransportError.network) }
                else { self.receiveRemoteBytes() }
            })
        }
    }

    private func receiveLocalBytes() {
        guard !closed, let local else { return }
        local.receive(minimumIncompleteLength: 1, maximumLength: 32_768) { [weak self] data, _, ended, error in
            guard let self, !self.closed else { return }
            guard error == nil, let data, !data.isEmpty else { self.finish(RelayTransportError.network); return }
            self.sendBytes(data) { [weak self] succeeded in
                guard let self, !self.closed else { return }
                if !succeeded || ended { self.finish(RelayTransportError.network) }
                else { self.receiveLocalBytes() }
            }
        }
    }

    public func close() { queue.async { [self] in finish(RelayTransportError.cancelled) } }

    private func finish(_ error: Error) {
        guard !closed else { return }
        closed = true; ready = false; handshakeID = nil; handshakeDeadline = 0; readID = nil; readDeadline = 0
        ticketRequest?.cancel(); ticketRequest = nil
        credit.withLock { creditClosed = true }
        connection?.stateUpdateHandler = nil; connection?.cancel(); stream?.cancel()
        local?.stateUpdateHandler = nil; local?.cancel(); local = nil
        let callback = readCompletion; readCompletion = nil
        let pending = Array(sends.values); sends.removeAll()
        for send in pending { credit.withLock { reservedBytes -= send.bytes }; send.complete(false) }
        let closedCallback = onClose; onReady = nil; onClose = nil
        callback?(.failure(error)); closedCallback?(error)
    }

    deinit {
        ticketRequest?.cancel(); connection?.cancel(); local?.cancel()
        // A channel dropped without close() must not keep its stream's place in the session.
        if let stream { queue.async { stream.cancel() } }
    }
}
