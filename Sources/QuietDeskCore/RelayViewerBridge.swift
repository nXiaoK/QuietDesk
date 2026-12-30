import Foundation
import Network

// The private loopback endpoints carry inner desktop TLS/DTLS records unchanged.
public final class RelayViewerBridge: @unchecked Sendable {
    public var onReady: ((UInt16) -> Void)?
    /// Reports a route failure. Ticket circuit setup errors are available through `setupFailure`.
    public var onClose: ((Error) -> Void)?
    public var onDatagramFailure: ((Error) -> Void)?
    /// Outer path of the current assisted video lease; reported on the bridge queue.
    public var onPeerProbe: ((RelayPeerProbeSummary) -> Void)?
    public var onPeerPath: ((RelayPeerPathState) -> Void)?
    public var onPeerPathDiagnostic: ((RelayPeerPathDiagnostic?) -> Void)?
    private final class TicketRateBox: @unchecked Sendable {
        weak var owner: RelayViewerBridge?
    }
    public var onDirectCandidates: ((Data, [RelayCandidate]) -> Void)?
    public var onServerInfo: ((String?, [String]) -> Void)?
    public var onTicketRateLimit: ((Int?) -> Void)?
    public let peerTraffic = RelayPeerTrafficCounter()
    public let endpoint: RelayEndpoint
    public let deviceID: UUID
    private let credential: RelayAccessCredential
    private let authorities: [Data]
    private let trustedCertificate: RelayNodeCertificate?
    private let leafPin: RelayLeafPin?
    /// Requests share one resumable session when the node offers `mux1`; otherwise each opens its own connection.
    private lazy var link = RelayMuxLink(
        scope: RelayMuxScope(endpoint: endpoint, authorities: authorities, certificate: trustedCertificate, leafPin: leafPin),
        queue: queue, credential: credential) {
        [endpoint, queue, authorities, trustedCertificate, leafPin] in
        try RelayTLSChannel(endpoint: endpoint, queue: queue, certificateAuthorities: authorities,
                            trustedCertificate: trustedCertificate, leafPin: leafPin)
    }
    private let muxHint: Bool
    private var udpEnabled: Bool
    private let preferredLoopbackPort: UInt16?
    private var bindAttempts = 0
    private var lightCircuits: Set<UUID> = []
    private var peerAssist: RelayPeerAssistMode
    private let peerInterfaceCandidates: Bool
    private var peerPath = RelayPeerPathState.relay
    private var peerPathDiagnostic: RelayPeerPathDiagnostic?
    private let queue = DispatchQueue(label: "quietdesk.relay-viewer", qos: .userInteractive)
    private var ticketPreflight: Task<Void, Never>?
    private var listener: NWListener?
    private var udpListener: NWListener?
    private var started = false
    private var stopped = false
    private var published = false
    private var forwarders: [UUID: RelayTCPForwarder] = [:]
    private var primary: UUID?
    private var datagramChannel: RelayTLSChannel?
    private var datagramLocal: NWConnection?
    private var datagramPipe: RelayAssistedPipe?
    private var datagramID: Data?
    private var datagramOnDirectCandidates: ((Data, [RelayCandidate]) -> Void)?
    private var datagramHeartbeat: DispatchSourceTimer?
    private var datagramGeneration = UUID()
    private var datagramReading = false
    private var datagramSending = 0
    private var datagramReady = false
    private var pendingDatagrams: [Data] = []
    private let failureLock = NSLock()
    private var datagramsReady = false
    private var directPrivateLAN = false
    private var latestTicketKbps: Int?
    /// The published loopback port may be TCP-only after a bind failure or a proxy requirement.
    public var datagramsAvailable: Bool { failureLock.withLock { datagramsReady } }
    public var isDirectPrivateLAN: Bool { failureLock.withLock { directPrivateLAN } }
    public var ticketRateLimitKbps: Int? { failureLock.withLock { latestTicketKbps } }
    private var failure: Error?
    private var serviceSetupFailure = false

    public var lastFailure: Error? { failureLock.withLock { failure } }
    public var failedBeforeDesktopStream: Bool { failureLock.withLock { serviceSetupFailure } }

    /// The latest failure before forwarding a TCP circuit, cleared when a subsequent ticket circuit begins forwarding.
    public var setupFailure: Error? { failureLock.withLock { serviceSetupFailure ? failure : nil } }

    /// `preferredLoopbackPort` only chooses the first loopback port tried; a taken TCP or UDP number still moves to a free pair.
    public convenience init(endpoint: RelayEndpoint, accessKey: Data, deviceID: UUID, udpEnabled: Bool = true,
                            certificateAuthorities: [Data] = [], trustedCertificate: RelayNodeCertificate? = nil,
                            preferredLoopbackPort: UInt16? = nil, peerAssist: RelayPeerAssistMode = .off,
                            peerInterfaceCandidates: Bool = true) throws {
        try self.init(endpoint: endpoint, credential: .accessKey(accessKey), deviceID: deviceID, udpEnabled: udpEnabled,
                      certificateAuthorities: certificateAuthorities, trustedCertificate: trustedCertificate,
                      preferredLoopbackPort: preferredLoopbackPort, peerAssist: peerAssist,
                      peerInterfaceCandidates: peerInterfaceCandidates)
    }

    /// Ticket routes keep their listeners across the exchange, control and auxiliary TCP circuits.
    public init(endpoint: RelayEndpoint, credential: RelayAccessCredential, deviceID: UUID, udpEnabled: Bool = true,
                certificateAuthorities: [Data] = [], trustedCertificate: RelayNodeCertificate? = nil, leafPin: RelayLeafPin? = nil,
                preferredLoopbackPort: UInt16? = nil, peerAssist: RelayPeerAssistMode = .off,
                peerInterfaceCandidates: Bool = true, muxHint: Bool = false) throws {
        self.muxHint = muxHint
        try credential.validateConfiguration()
        let box = TicketRateBox()
        self.credential = Self.observeTicketCredential(credential, box: box)
        self.endpoint = endpoint; self.deviceID = deviceID
        let proxyRequired = OutboundProxyRouting.required(.relay)
        self.udpEnabled = udpEnabled && !proxyRequired; authorities = certificateAuthorities
        self.trustedCertificate = trustedCertificate; self.leafPin = leafPin
        self.preferredLoopbackPort = preferredLoopbackPort
        self.peerAssist = proxyRequired ? .off : peerAssist; self.peerInterfaceCandidates = peerInterfaceCandidates
        box.owner = self
    }

    private static func observeTicketCredential(_ base: RelayAccessCredential, box: TicketRateBox) -> RelayAccessCredential {
        switch base {
        case .accessKey: return base
        case .ticket(let fetch):
            return .ticket {
                let ticket = try await fetch()
                box.owner?.recordTicketRateLimit(from: ticket)
                return ticket
            }
        case .viewerTicket(let fetch):
            return .viewerTicket { operation in
                let ticket = try await fetch(operation)
                box.owner?.recordTicketRateLimit(from: ticket)
                return ticket
            }
        }
    }

    private func recordTicketRateLimit(from ticket: String) {
        let parsed = RelayTicketRateLimit.parseKbps(ticket)
        let changed = failureLock.withLock { () -> Bool in
            guard latestTicketKbps != parsed else { return false }
            latestTicketKbps = parsed
            return true
        }
        guard changed else { return }
        queue.async { [weak self] in
            guard let self, !self.stopped else { return }
            self.onTicketRateLimit?(parsed)
        }
    }

    /// The desktop session authenticated the relayed DTLS flow; `secret` is derived from its media key.
    public func enablePeerAssist(secret: Data) { queue.async { [self] in datagramPipe?.enableAssist(secret: secret) } }

    public func attachMediaLink(_ link: RelayMediaLink) {
        queue.async { [weak self] in
            guard let self, !self.stopped, self.datagramReady, self.udpListener?.port?.rawValue == link.bridgePort,
                  let source = self.datagramLocal?.endpoint,
                  RelayHostRegistration.loopbackPort(of: source) == link.mediaPort else { return }
            self.datagramPipe?.attachMediaLink(link)
        }
    }

    public func enablePeerAssist(secret: Data, for endpoint: NWEndpoint) {
        queue.async { [self] in
            guard matchesDatagramEndpoint(endpoint) else { return }
            datagramPipe?.enableAssist(secret: secret)
        }
    }

    public func setPeerControlSupported(_ supported: Bool, for endpoint: NWEndpoint,
                                        onDirectCandidates: ((Data, [RelayCandidate]) -> Void)? = nil) {
        queue.async { [self] in
            guard matchesDatagramEndpoint(endpoint), let datagramPipe else { return }
            datagramOnDirectCandidates = onDirectCandidates
            datagramPipe.setPeerControlSupported(supported)
        }
    }

    public func receiveDirectPeerCandidates(datagramID: Data, candidates: [RelayCandidate]) {
        queue.async { [self] in
            guard self.datagramID == datagramID else { return }
            datagramPipe?.receiveDirectPeerCandidates(candidates)
        }
    }

    public func setPeerAssistMode(_ mode: RelayPeerAssistMode) {
        queue.async { [self] in
            guard !OutboundProxyRouting.required(.relay) else { return }
            peerAssist = mode
            datagramPipe?.setMode(mode)
        }
    }

    public func observeMediaLoss(_ loss: Double?) {
        queue.async { [self] in
            guard !stopped else { return }
            datagramPipe?.observeMediaLoss(loss)
        }
    }

    func releaseDirectMedia(for endpoint: NWEndpoint, before deadline: TimeInterval, reportMissing: Bool = true,
                            completion: @escaping @Sendable (Bool) -> Void) {
        queue.async { [self] in
            guard !stopped, datagramReady, matchesDatagramEndpoint(endpoint),
                  SessionClock.uptime < deadline else { completion(false); return }
            completion(datagramPipe?.releaseDirectMedia(reportMissing: reportMissing) == true)
        }
    }

    private func matchesDatagramEndpoint(_ endpoint: NWEndpoint) -> Bool {
        guard let port = RelayHostRegistration.loopbackPort(of: endpoint) else { return false }
        return udpListener?.port?.rawValue == port
    }

    private func reportPeerPath(_ state: RelayPeerPathState) {
        let lan = datagramPipe?.isSelectedPrivateLAN == true
        failureLock.withLock { directPrivateLAN = lan }
        guard state != peerPath else { return }
        peerPath = state; onPeerPath?(state)
    }

    private func reportPeerPathDiagnostic(_ diagnostic: RelayPeerPathDiagnostic?) {
        guard diagnostic != peerPathDiagnostic else { return }
        peerPathDiagnostic = diagnostic; onPeerPathDiagnostic?(diagnostic)
    }

    public func start() {
        queue.async { [self] in
            guard !started, !stopped else { return }; started = true
            if credential.usesTicket { confirmTicketSupport() }
            else { startTCPListener() }
        }
    }

    // A node confirmed for tickets recently is not asked again: each preflight costs one TLS handshake.
    private struct TicketSupport {
        let endpoint: RelayEndpoint, authorities: [Data], certificate: RelayNodeCertificate?, leafPin: RelayLeafPin?
        let serverVersion: String?, capabilities: [String], expires: DispatchTime
    }
    private static let ticketSupportLock = NSLock()
    nonisolated(unsafe) private static var ticketSupport: [TicketSupport] = []

    private func knownTicketSupport(forget: Bool = false) -> TicketSupport? {
        Self.ticketSupportLock.withLock {
            let now = DispatchTime.now()
            Self.ticketSupport.removeAll { $0.expires <= now }
            let index = Self.ticketSupport.firstIndex {
                $0.endpoint == endpoint && $0.authorities == authorities && $0.certificate == trustedCertificate && $0.leafPin == leafPin
            }
            guard let index else { return nil }
            // A previous TCP-only inspection must not mask a node upgraded to UDP.
            if forget || (udpEnabled && !Self.ticketSupport[index].capabilities.contains("udp")) {
                Self.ticketSupport.remove(at: index)
                return nil
            }
            return Self.ticketSupport[index]
        }
    }

    private func confirmTicketSupport() {
        if let known = knownTicketSupport() {
            startTicketListeners(version: known.serverVersion, capabilities: known.capabilities)
            return
        }
        if muxHint {
            link.prepare { [weak self] result in
                guard let self, !self.stopped else { return }
                switch result {
                case .success(let reply): self.confirmedTicketSupport(reply)
                case .failure(let error) where (error as? RelayServiceError) == .unsupported:
                    self.inspectTicketSupport()
                case .failure(let error): self.fail(error)
                }
            }
        } else { inspectTicketSupport() }
    }

    private func inspectTicketSupport() {
        ticketPreflight = Task { [weak self, endpoint, credential, authorities, trustedCertificate, leafPin] in
            let result: Result<RelayMessage, Error>
            do {
                result = .success(try await RelayNodeInspector.query(endpoint: endpoint, credential: credential,
                    certificateAuthorities: authorities, trustedCertificate: trustedCertificate, leafPin: leafPin,
                    targetDeviceID: nil, timeout: 12))
            } catch { result = .failure(error) }
            guard !Task.isCancelled, let self else { return }
            self.queue.async { [weak self] in
                guard let self, !self.stopped else { return }
                self.ticketPreflight = nil
                switch result {
                case .success(let reply): self.confirmedTicketSupport(reply)
                case .failure(let error): self.fail(error)
                }
            }
        }
    }

    private func confirmedTicketSupport(_ reply: RelayMessage) {
        if reply.op == .nodeInfo || reply.op == .muxReady {
            let entry = TicketSupport(endpoint: endpoint, authorities: authorities, certificate: trustedCertificate,
                                      leafPin: leafPin, serverVersion: reply.serverVersion,
                                      capabilities: reply.capabilities ?? [], expires: .now() + 600)
            Self.ticketSupportLock.withLock {
                if Self.ticketSupport.count >= 32 { Self.ticketSupport.removeFirst() }
                Self.ticketSupport.append(entry)
            }
        }
        startTicketListeners(version: reply.serverVersion, capabilities: reply.capabilities ?? [])
    }

    private func startTicketListeners(version: String?, capabilities: [String]) {
        // Neither the ticket nor the node can override TCP-only policy. DTLS
        // still has to prove reachability before the viewer selects UDP.
        udpEnabled = udpEnabled && capabilities.contains("udp")
        onServerInfo?(version, capabilities)
        startTCPListener()
    }

    private func startTCPListener() {
        bindAttempts += 1
        do {
            let tcp = NWProtocolTCP.Options(); tcp.noDelay = true; tcp.disableAckStretching = true
            let parameters = NWParameters(tls: nil, tcp: tcp)
            let preferred = bindAttempts == 1 ? preferredLoopbackPort.flatMap { NWEndpoint.Port(rawValue: $0) } : nil
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: preferred ?? .any)
            let listener = try NWListener(using: parameters)
            self.listener = listener
            listener.newConnectionHandler = { [weak self] connection in self?.acceptTCP(connection) }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self, let listener, self.listener === listener, !self.stopped else { return }
                switch state {
                case .ready:
                    guard let port = listener.port else { self.fail(RelayTransportError.network); return }
                    if self.udpEnabled { self.startUDPListener(port: port) } else { self.publish(port.rawValue) }
                case .failed:
                    if self.published { self.fail(RelayTransportError.network) } else { self.tcpBindFailed() }
                case .cancelled:
                    self.fail(RelayTransportError.network)
                default: break
                }
            }
            listener.start(queue: queue)
        } catch { tcpBindFailed() }
    }

    private func startUDPListener(port: NWEndpoint.Port) {
        do {
            let parameters = NWParameters.udp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
            let listener = try NWListener(using: parameters)
            udpListener = listener
            listener.newConnectionHandler = { [weak self] connection in
                guard let self, !self.stopped else { connection.cancel(); return }
                self.acceptUDP(connection)
            }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self, let listener, self.udpListener === listener, !self.stopped else { return }
                switch state {
                case .ready: self.publish(port.rawValue)
                case .failed: self.udpBindFailed(port)
                default: break
                }
            }
            listener.start(queue: queue)
        } catch { udpBindFailed(port) }
    }

    private func tcpBindFailed() {
        listener?.stateUpdateHandler = nil; listener?.newConnectionHandler = nil; listener?.cancel(); listener = nil
        guard !published, !stopped else { return }
        guard bindAttempts < 4 else { fail(RelayTransportError.network); return }
        startTCPListener()
    }

    // The desktop session dials one port number for TCP and UDP. When another socket holds the UDP
    // number, move both listeners to a fresh pair instead of silently leaving relay video on TCP.
    private func udpBindFailed(_ port: NWEndpoint.Port) {
        udpListener?.stateUpdateHandler = nil; udpListener?.cancel(); udpListener = nil
        guard !published else { return }
        guard bindAttempts < 4 else { publish(port.rawValue); return }
        listener?.stateUpdateHandler = nil; listener?.newConnectionHandler = nil; listener?.cancel(); listener = nil
        startTCPListener()
    }

    private func publish(_ port: UInt16) {
        guard !published, !stopped else { return }
        published = true
        failureLock.withLock { datagramsReady = udpListener != nil }
        onReady?(port)
    }

    private func acceptTCP(_ connection: NWConnection) {
        guard !stopped, forwarders.count < 16 else { connection.cancel(); return }
        do {
            let id = UUID()
            let routeOwned = credential.usesTicket
            if !routeOwned, primary == nil { primary = id }
            // The session dials control first; a circuit opened while one is live is video, bulk or a mapping.
            let bulk = !lightCircuits.isEmpty
            if !bulk { lightCircuits.insert(id) }
            let channel = try link.channel(bulk: bulk) ?? RelayTLSChannel(endpoint: endpoint, queue: queue, certificateAuthorities: authorities,
                                                                          trustedCertificate: trustedCertificate, leafPin: leafPin)
            var request = RelayMessage(.connect, deviceID: deviceID)
            if bulk { request.bulk = true }
            let forwarder = RelayTCPForwarder(local: connection, channel: channel, request: request, credential: credential)
            forwarders[id] = forwarder
            if routeOwned {
                forwarder.onForwarding = { [weak self] in
                    guard let self else { return }
                    self.failureLock.withLock { self.failure = nil; self.serviceSetupFailure = false }
                }
            }
            forwarder.onClose = { [weak self, weak forwarder] error in
                guard let self else { return }
                self.forwarders.removeValue(forKey: id)
                self.lightCircuits.remove(id)
                guard !self.stopped else { return }
                let failedInSetup = forwarder?.hasForwarded != true
                if self.primary == id {
                    self.fail(error, serviceSetup: failedInSetup)
                } else if routeOwned, failedInSetup {
                    self.failureLock.withLock { self.failure = error; self.serviceSetupFailure = true }
                }
            }
            forwarder.start()
        } catch { connection.cancel(); fail(error) }
    }

    private func acceptUDP(_ connection: NWConnection) {
        guard !OutboundProxyRouting.required(.relay) else { connection.cancel(); return }
        closeDatagram()
        let token = datagramGeneration
        datagramLocal = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection, self.datagramLocal === connection, self.datagramGeneration == token, !self.stopped else { return }
            switch state {
            case .ready: self.receiveLocalDatagram(token: token)
            case .failed, .cancelled: self.datagramFailed(RelayTransportError.network, token: token)
            default: break
            }
        }
        connection.start(queue: queue)
        do {
            let channel = try link.channel() ?? RelayTLSChannel(endpoint: endpoint, queue: queue, certificateAuthorities: authorities,
                                                                trustedCertificate: trustedCertificate, leafPin: leafPin)
            datagramChannel = channel
            channel.onReady = { [weak self, weak channel] in
                guard let self, let channel, self.datagramGeneration == token, !self.stopped else { return }
                let request = RelayMessage(.datagram, deviceID: self.deviceID, assist: self.peerAssist != .off ? true : nil)
                channel.request(request, credential: self.credential, timeout: 10) { [weak self, weak channel] result in
                    guard let self, let channel, self.datagramGeneration == token, self.datagramChannel === channel, !self.stopped else { return }
                    do {
                        let message = try result.get()
                        if message.op == .error { throw message.error ?? .invalid }
                        guard message.op == .datagramReady, let id = message.datagramID, let key = message.datagramKey, message.udpPort != nil else {
                            throw RelayServiceError.invalid
                        }
                        try self.credential.validateCapabilities(message)
                        self.onServerInfo?(message.serverVersion, message.capabilities ?? [])
                        // A node's listener port may be private behind NAT. Only the user-configured
                        // public service endpoint determines where routing datagrams are sent.
                        let serverAssistSupported = message.assist == true
                        let relayAdvertisesAssist = message.capabilities?.contains("assist") == true
                        // Keep the relay socket and lease if assistance is enabled during this session.
                        let pipe = try RelayAssistedPipe(endpoint: self.endpoint, id: id, key: key, side: 0, mode: self.peerAssist,
                                                         queue: self.queue, counter: self.peerTraffic,
                                                         probePort: serverAssistSupported ? message.probePort(relativeTo: self.endpoint) : nil,
                                                         interfaceCandidates: self.peerInterfaceCandidates,
                                                         serverAssistSupported: serverAssistSupported,
                                                         shortDatagrams: message.capabilities?.contains("udp2") == true)
                        if serverAssistSupported {
                            pipe.onConsent = { [weak self, weak channel] candidates in
                                guard let self, let channel, self.datagramGeneration == token else { return }
                                channel.send(RelayMessage(.assist, datagramID: id, candidates: candidates))
                            }
                        }
                        pipe.onDirectCandidates = { [weak self] id, candidates in
                            guard let self, self.datagramGeneration == token else { return }
                            (self.datagramOnDirectCandidates ?? self.onDirectCandidates)?(id, candidates)
                        }
                        pipe.onProbeSummary = { [weak self] summary in
                            guard let self, self.datagramGeneration == token else { return }
                            self.onPeerProbe?(summary)
                        }
                        pipe.onPathState = { [weak self] state in
                            guard let self, self.datagramGeneration == token else { return }
                            self.reportPeerPath(state)
                        }
                        pipe.onPathDiagnostic = { [weak self] diagnostic in
                            guard let self, self.datagramGeneration == token else { return }
                            let reported = relayAdvertisesAssist && diagnostic == .peerAndRelayUnsupported ? nil : diagnostic
                            self.reportPeerPathDiagnostic(reported)
                        }
                        self.datagramPipe = pipe; self.datagramID = id
                        pipe.onReady = { [weak self, weak pipe] in
                            guard let self, let pipe, self.datagramGeneration == token, !self.stopped else { return }
                            self.datagramReady = true
                            let pending = self.pendingDatagrams; self.pendingDatagrams.removeAll()
                            for packet in pending {
                                self.datagramSending += 1
                                pipe.send(packet) { [weak self] success in
                                    guard let self, self.datagramGeneration == token, !self.stopped else { return }
                                    self.datagramSending = max(0, self.datagramSending - 1)
                                    if success { self.receiveLocalDatagram(token: token) }
                                    else { self.datagramFailed(RelayTransportError.network, token: token) }
                                }
                            }
                            self.receiveLocalDatagram(token: token)
                        }
                        pipe.onPayload = { [weak self] data, complete in
                            guard let self, self.datagramGeneration == token, let local = self.datagramLocal, !self.stopped else { complete(false); return }
                            local.send(content: data, completion: .contentProcessed { error in complete(error == nil) })
                        }
                        pipe.onClose = { [weak self] error in self?.datagramFailed(error, token: token) }
                        pipe.start()
                        let timer = DispatchSource.makeTimerSource(queue: self.queue)
                        timer.schedule(deadline: .now() + 15, repeating: 15)
                        timer.setEventHandler { [weak channel] in channel?.send(RelayMessage(.ping)) }
                        self.datagramHeartbeat = timer; timer.resume()
                        self.readDatagramHeartbeat(channel, token: token)
                    } catch { self.datagramFailed(error, token: token) }
                }
            }
            channel.onClose = { [weak self] error in self?.datagramFailed(error, token: token) }
            channel.start()
        } catch { datagramFailed(error, token: token) }
    }

    private func receiveLocalDatagram(token: UUID) {
        guard !stopped, datagramGeneration == token, !datagramReading, datagramSending < 64, let local = datagramLocal else { return }
        datagramReading = true
        local.receiveMessage { [weak self] data, _, complete, error in
            guard let self, self.datagramGeneration == token, !self.stopped else { return }
            self.datagramReading = false
            guard error == nil, complete, let data, !data.isEmpty, data.count <= RelayDatagram.maximumPayloadBytes else {
                self.datagramFailed(RelayTransportError.network, token: token); return
            }
            if self.datagramReady, let pipe = self.datagramPipe {
                self.datagramSending += 1
                pipe.send(data) { [weak self] success in
                    guard let self, self.datagramGeneration == token, !self.stopped else { return }
                    self.datagramSending = max(0, self.datagramSending - 1)
                    if success { self.receiveLocalDatagram(token: token) }
                    else { self.datagramFailed(RelayTransportError.network, token: token) }
                }
                self.receiveLocalDatagram(token: token)
            } else {
                guard self.pendingDatagrams.count < 8 else { self.datagramFailed(RelayTransportError.queueFull, token: token); return }
                self.pendingDatagrams.append(data); self.receiveLocalDatagram(token: token)
            }
        }
    }

    private func readDatagramHeartbeat(_ channel: RelayTLSChannel, token: UUID) {
        channel.readMessage { [weak self, weak channel] result in
            guard let self, let channel, self.datagramGeneration == token, !self.stopped else { return }
            do {
                let message = try result.get()
                if message.op == .peerCandidates, let candidates = message.candidates, message.datagramID == self.datagramID {
                    self.datagramPipe?.receivePeerCandidates(candidates)
                } else if message.op != .pong { throw message.error ?? .invalid }
                self.readDatagramHeartbeat(channel, token: token)
            } catch { self.datagramFailed(error, token: token) }
        }
    }

    private func datagramFailed(_ error: Error, token: UUID) {
        guard datagramGeneration == token, !stopped else { return }
        closeDatagram(); onDatagramFailure?(error)
    }

    public func retireDatagramPath() { queue.async { [self] in closeDatagram() } }

    private func closeDatagram() {
        datagramGeneration = UUID(); datagramReady = false; datagramReading = false; datagramSending = 0; pendingDatagrams.removeAll()
        datagramHeartbeat?.cancel(); datagramHeartbeat = nil
        let channel = datagramChannel; datagramChannel = nil; channel?.close()
        let pipe = datagramPipe; datagramPipe = nil; datagramID = nil; datagramOnDirectCandidates = nil; pipe?.close()
        datagramLocal?.stateUpdateHandler = nil; datagramLocal?.cancel(); datagramLocal = nil
        reportPeerPathDiagnostic(nil)
        reportPeerPath(.relay)
    }

    private func fail(_ error: Error, serviceSetup: Bool = true) {
        guard !stopped else { return }
        if credential.usesTicket { _ = knownTicketSupport(forget: true) }
        failureLock.withLock { failure = error; serviceSetupFailure = serviceSetup }
        closeAll(); onClose?(error)
    }

    private func closeAll() {
        stopped = true
        failureLock.withLock { datagramsReady = false }
        ticketPreflight?.cancel(); ticketPreflight = nil
        listener?.stateUpdateHandler = nil; listener?.cancel(); listener = nil
        udpListener?.stateUpdateHandler = nil; udpListener?.cancel(); udpListener = nil
        closeDatagram()
        let active = Array(forwarders.values); forwarders.removeAll()
        for forwarder in active { forwarder.close() }
        link.close()
    }

    public func stop() { queue.async { [self] in closeAll() } }
    deinit { ticketPreflight?.cancel(); listener?.cancel(); udpListener?.cancel(); datagramHeartbeat?.cancel(); datagramChannel?.close(); datagramLocal?.cancel() }
}
