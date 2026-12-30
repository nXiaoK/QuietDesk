import Foundation
import Network

public enum RelayRegistrationStatus {
    case connecting, online, failed(Error)
}

// A binding is captured when a DTLS peer is admitted. Only the registration queue
// mutates leases, so its queued authentication cannot race a removal or port reuse.
final class RelayHostDatagramBindings {
    typealias Probe = (RelayPeerProbeSummary) -> Void
    private struct Lease {
        let port: UInt16
        let activate: (Data) -> Void
        let observe: ((Probe?) -> Void)?
        let attach: ((RelayMediaLink) -> Void)?
        let configureControl: ((Bool, ((Data, [RelayCandidate]) -> Void)?) -> Void)?
    }

    private let queue: DispatchQueue
    private let lock = NSLock()
    private var leases: [UUID: Lease] = [:]

    init(queue: DispatchQueue) { self.queue = queue }

    func record(_ lease: UUID, port: UInt16, attach: ((RelayMediaLink) -> Void)? = nil,
                configureControl: ((Bool, ((Data, [RelayCandidate]) -> Void)?) -> Void)? = nil,
                observe: ((Probe?) -> Void)? = nil, activate: @escaping (Data) -> Void) {
        lock.withLock { leases[lease] = Lease(port: port, activate: activate, observe: observe, attach: attach, configureControl: configureControl) }
    }

    func remove(_ lease: UUID) { _ = lock.withLock { leases.removeValue(forKey: lease) } }
    func removeAll() { lock.withLock { leases.removeAll() } }

    func attach(_ link: RelayMediaLink) {
        guard let lease = leaseID(for: link.bridgePort) else { return }
        withLease(lease, port: link.bridgePort) { $0.attach?(link) }
    }

    func binding(for port: UInt16, onProbe: Probe? = nil) -> ((Data) -> Void)? {
        guard let lease = leaseID(for: port) else { return nil }
        return { [weak self] secret in
            self?.withLease(lease, port: port) {
                $0.observe?(onProbe)
                $0.activate(secret)
            }
        }
    }

    func setPeerControlSupported(_ supported: Bool, for port: UInt16, onDirectCandidates: ((Data, [RelayCandidate]) -> Void)?) {
        guard let lease = leaseID(for: port) else { return }
        withLease(lease, port: port) { $0.configureControl?(supported, onDirectCandidates) }
    }

    private func leaseID(for port: UInt16) -> UUID? {
        lock.withLock { leases.first { $0.value.port == port }?.key }
    }

    private func withLease(_ lease: UUID, port: UInt16, perform: @escaping (Lease) -> Void) {
        queue.async { [weak self] in
            guard let self, let current = self.lock.withLock({ self.leases[lease] }), current.port == port else { return }
            perform(current)
        }
    }
}

public final class RelayHostRegistration: @unchecked Sendable {
    public var onStatus: ((RelayRegistrationStatus) -> Void)?
    public var onServerInfo: ((String?, [String]) -> Void)?
    /// Outer path of the most recently authenticated assisted video route; reported on the registration queue.
    public var onPeerProbe: ((RelayPeerProbeSummary) -> Void)?
    public var onPeerPath: ((RelayPeerPathState) -> Void)?
    public var onPeerPathDiagnostic: ((RelayPeerPathDiagnostic?) -> Void)?
    public var onDirectCandidates: ((Data, [RelayCandidate]) -> Void)?
    public let peerTraffic = RelayPeerTrafficCounter()
    public let endpoint: RelayEndpoint
    public let deviceID: UUID
    private let credential: RelayAccessCredential
    private let ownerKey: Data
    private let localPort: UInt16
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
    private let queue: DispatchQueue
    private var channel: RelayTLSChannel?
    private var heartbeat: DispatchSourceTimer?
    private var registration: String?
    private var registeredWithAssist = false
    private var relayAdvertisesAssist = false
    private var relayShortDatagrams = false
    // A node advertising "retain" keeps established circuits and leases while this host registers again.
    private var relayRetains = false
    private var retained: DispatchWorkItem?
    private var retryPending = false
    private var lastReceived = DispatchTime.now()
    private var pathMonitor: NWPathMonitor?
    private var pathSeen = false
    private var started = false
    private var stopped = false
    private var generation = UUID()
    private var retry = RetryBackoff()
    private var forwarders: [UUID: RelayTCPForwarder] = [:]
    private var lastTransferEnd = DispatchTime.now()
    private var routes: [Data: HostDatagramRoute] = [:]
    private let endpointLock = NSLock()
    private var localSources: [UUID: UInt16] = [:]
    private let datagramBindings: RelayHostDatagramBindings
    private var peerAssist: RelayPeerAssistMode
    private let peerInterfaceCandidates: Bool
    private var peerPath = RelayPeerPathState.relay
    private var peerPathDiagnostic: RelayPeerPathDiagnostic?
    private weak var peerPathRoute: HostDatagramRoute?

    public convenience init(endpoint: RelayEndpoint, accessKey: Data, deviceID: UUID, ownerKey: Data, localPort: UInt16,
                            certificateAuthorities: [Data] = [], trustedCertificate: RelayNodeCertificate? = nil,
                            peerAssist: RelayPeerAssistMode = .off, peerInterfaceCandidates: Bool = true) throws {
        try self.init(endpoint: endpoint, credential: .accessKey(accessKey), deviceID: deviceID, ownerKey: ownerKey,
                      localPort: localPort, certificateAuthorities: certificateAuthorities, trustedCertificate: trustedCertificate,
                      peerAssist: peerAssist, peerInterfaceCandidates: peerInterfaceCandidates)
    }

    public init(endpoint: RelayEndpoint, credential: RelayAccessCredential, deviceID: UUID, ownerKey: Data, localPort: UInt16,
                certificateAuthorities: [Data] = [], trustedCertificate: RelayNodeCertificate? = nil, leafPin: RelayLeafPin? = nil,
                peerAssist: RelayPeerAssistMode = .off, peerInterfaceCandidates: Bool = true) throws {
        try credential.validateConfiguration()
        guard ownerKey.count == 32, localPort > 0 else { throw RelayServiceError.invalid }
        queue = DispatchQueue(label: "quietdesk.relay-host", qos: .userInteractive)
        datagramBindings = RelayHostDatagramBindings(queue: queue)
        self.endpoint = endpoint; self.credential = credential; self.deviceID = deviceID
        self.ownerKey = ownerKey; self.localPort = localPort; authorities = certificateAuthorities
        self.trustedCertificate = trustedCertificate; self.leafPin = leafPin; self.peerAssist = OutboundProxyRouting.required(.relay) ? .off : peerAssist
        self.peerInterfaceCandidates = peerInterfaceCandidates
    }

    public static func loopbackPort(of endpoint: NWEndpoint) -> UInt16? {
        guard case .hostPort(let host, let port) = endpoint, port.rawValue > 0 else { return nil }
        switch host {
        case .ipv4(let address):
            guard address.rawValue.first == 127 else { return nil }
            return port.rawValue
        case .ipv6(let address):
            let raw = [UInt8](address.rawValue)
            let isV6Loopback = raw.count == 16 && raw.dropLast().allSatisfy { $0 == 0 } && raw.last == 1
            let isMappedV4Loopback = raw.count == 16 && raw.prefix(10).allSatisfy { $0 == 0 }
                && raw[10] == 0xff && raw[11] == 0xff && raw[12] == 127
            guard isV6Loopback || isMappedV4Loopback else { return nil }
            return port.rawValue
        case .name(let name, _):
            let base = name.split(separator: "%", maxSplits: 1).first.map(String.init)?.lowercased() ?? ""
            guard base == "127.0.0.1" || base == "::1" || base == "::ffff:127.0.0.1" || base == "localhost" else { return nil }
            return port.rawValue
        @unknown default:
            return nil
        }
    }

    private static func localEndpointPort(of connection: NWConnection) -> UInt16? {
        guard case .hostPort(_, let port) = connection.currentPath?.localEndpoint, port.rawValue > 0 else { return nil }
        return port.rawValue
    }

    public func attachMediaLink(_ link: RelayMediaLink) {
        guard link.mediaPort == localPort else { return }
        datagramBindings.attach(link)
    }

    public func datagramBinding(for endpoint: NWEndpoint, onProbe: ((RelayPeerProbeSummary) -> Void)? = nil) -> ((Data) -> Void)? {
        Self.loopbackPort(of: endpoint).flatMap { datagramBindings.binding(for: $0, onProbe: onProbe) }
    }

    public func setPeerControlSupported(_ supported: Bool, for endpoint: NWEndpoint,
                                        onDirectCandidates: ((Data, [RelayCandidate]) -> Void)? = nil) {
        guard let port = Self.loopbackPort(of: endpoint) else { return }
        datagramBindings.setPeerControlSupported(supported, for: port, onDirectCandidates: onDirectCandidates)
    }

    public func receiveDirectPeerCandidates(datagramID: Data, candidates: [RelayCandidate]) {
        queue.async { [self] in routes[datagramID]?.pipe.receiveDirectPeerCandidates(candidates) }
    }

    public func setPeerAssistMode(_ mode: RelayPeerAssistMode) {
        queue.async { [self] in
            guard !OutboundProxyRouting.required(.relay) else { return }
            peerAssist = mode
            routes.values.forEach { $0.pipe.setMode(mode) }
            reregisterIfIdle()
        }
    }

    @discardableResult
    private func reregisterIfIdle() -> Bool {
        // The current mode and the last registration record a pending change until both routes drain.
        guard peerAssist != .off, registration != nil, !registeredWithAssist,
              forwarders.isEmpty, routes.isEmpty else { return false }
        closeRegistrationChannel()
        connect()
        return true
    }

    private func selectPeerPathRoute(_ route: HostDatagramRoute?) {
        guard peerPathRoute !== route else { return }
        peerPathRoute = route
        reportPeerPathDiagnostic(nil)
        reportPeerPath(.relay)
    }

    private func reportPeerPath(_ state: RelayPeerPathState) {
        guard state != peerPath else { return }
        peerPath = state; onPeerPath?(state)
    }

    private func reportPeerPathDiagnostic(_ diagnostic: RelayPeerPathDiagnostic?) {
        guard diagnostic != peerPathDiagnostic else { return }
        peerPathDiagnostic = diagnostic; onPeerPathDiagnostic?(diagnostic)
    }

    public func ownsLocalEndpoint(_ endpoint: NWEndpoint) -> Bool {
        guard let port = Self.loopbackPort(of: endpoint) else { return false }
        return endpointLock.withLock { localSources.values.contains(port) }
    }

    public func start() {
        queue.async { [self] in guard !started, !stopped else { return }; started = true; connect(); monitorPath() }
    }

    private static let retainGrace: TimeInterval = 30

    private func monitorPath() {
        let monitor = NWPathMonitor()
        pathMonitor = monitor
        monitor.pathUpdateHandler = { [weak self, weak monitor] path in
            guard let self, let monitor, self.pathMonitor === monitor, !self.stopped else { return }
            guard self.pathSeen else { self.pathSeen = true; return }
            guard path.status == .satisfied else { return }
            self.link.networkChanged()
            if let connection = self.channel {
                // A registration bound to the previous network is found within seconds instead of at the idle timeout.
                guard self.registration != nil, !connection.multiplexed else { return }
                let sent = DispatchTime.now()
                connection.send(RelayMessage(.ping))
                self.queue.asyncAfter(deadline: .now() + 3) { [weak self, weak connection] in
                    guard let self, let connection, self.channel === connection, self.lastReceived < sent else { return }
                    self.disconnected(RelayTransportError.timeout, channel: connection)
                }
            } else if self.retryPending {
                self.retryPending = false; self.retry.reset(); self.generation = UUID()
                self.connect()
            }
        }
        monitor.start(queue: queue)
    }

    private func connect() {
        guard !stopped, channel == nil else { return }
        retryPending = false
        let token = UUID(); generation = token
        onStatus?(.connecting)
        do {
            let connection = try link.channel() ?? RelayTLSChannel(endpoint: endpoint, queue: queue, certificateAuthorities: authorities,
                                                                   trustedCertificate: trustedCertificate, leafPin: leafPin)
            channel = connection
            connection.onReady = { [weak self, weak connection] in
                guard let self, let connection, self.channel === connection, !self.stopped else { return }
                let requestedAssist = self.peerAssist != .off
                let request = RelayMessage(.register, deviceID: self.deviceID, ownerKey: self.ownerKey,
                                           assist: requestedAssist ? true : nil)
                connection.request(request, credential: self.credential, timeout: 10) { [weak self, weak connection] result in
                    guard let self, let connection, self.channel === connection else { return }
                    switch result {
                    case .success(let message):
                        guard message.op == .registered, let registration = message.registration else {
                            self.disconnected(message.error ?? .invalid, channel: connection); return
                        }
                        do { try self.credential.validateCapabilities(message) }
                        catch { self.disconnected(error, channel: connection); return }
                        self.registration = registration
                        self.registeredWithAssist = requestedAssist
                        self.relayAdvertisesAssist = message.capabilities?.contains("assist") == true
                        self.relayShortDatagrams = message.capabilities?.contains("udp2") == true
                        self.relayRetains = message.capabilities?.contains("retain") == true
                        if let pending = self.retained {
                            pending.cancel(); self.retained = nil
                            if !self.relayRetains { self.closeRoutes() }
                        }
                        self.lastReceived = .now()
                        if self.reregisterIfIdle() { return }
                        self.onServerInfo?(message.serverVersion, message.capabilities ?? [])
                        self.onStatus?(.online)
                        let timer = DispatchSource.makeTimerSource(queue: self.queue)
                        timer.schedule(deadline: .now() + 5, repeating: 5)
                        timer.setEventHandler { [weak self, weak connection] in
                            guard let self, let connection, self.channel === connection else { return }
                            // A session watches its own transport and resumes it; its stream ends only when that fails.
                            if !connection.multiplexed, self.lastReceived + 12 < .now() { self.disconnected(RelayTransportError.timeout, channel: connection); return }
                            connection.send(RelayMessage(.ping))
                        }
                        self.heartbeat = timer; timer.resume()
                        self.readNext(connection)
                        self.queue.asyncAfter(deadline: .now() + 30) { [weak self, weak connection] in
                            guard let self, let connection, self.channel === connection else { return }
                            self.retry.reset()
                        }
                    case .failure(let error): self.disconnected(error, channel: connection)
                    }
                }
            }
            connection.onClose = { [weak self, weak connection] error in
                guard let connection else { return }; self?.disconnected(error, channel: connection)
            }
            connection.start()
        } catch {
            onStatus?(.failed(error))
            if generation == token { generation = UUID() }
        }
    }

    private func readNext(_ connection: RelayTLSChannel) {
        connection.readMessage { [weak self, weak connection] result in
            guard let self, let connection, self.channel === connection, !self.stopped else { return }
            do {
                let message = try result.get()
                self.lastReceived = .now()
                switch message.op {
                case .pong: break
                case .incoming:
                    guard let circuit = message.circuitID, let registration = self.registration else { throw RelayServiceError.invalid }
                    if self.forwarders.count < 16 {
                        let id = UUID()
                        let channel = try self.link.channel(bulk: message.bulk == true) ?? RelayTLSChannel(
                            endpoint: self.endpoint, queue: self.queue, certificateAuthorities: self.authorities,
                            trustedCertificate: self.trustedCertificate, leafPin: self.leafPin)
                        let local = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: self.localPort)!, using: .tcp)
                        let forwarder = RelayTCPForwarder(local: local, channel: channel,
                            request: RelayMessage(.accept, deviceID: self.deviceID, registration: registration, circuitID: circuit),
                            credential: self.credential)
                        self.forwarders[id] = forwarder
                        forwarder.onLocalReady = { [weak self] connection in
                            guard let self, let port = Self.localEndpointPort(of: connection) else { return }
                            self.endpointLock.withLock { self.localSources[id] = port }
                        }
                        forwarder.onClose = { [weak self] _ in
                            guard let self else { return }
                            self.endpointLock.withLock { _ = self.localSources.removeValue(forKey: id) }
                            self.forwarders.removeValue(forKey: id)
                            self.lastTransferEnd = .now()
                            self.reregisterIfIdle()
                        }
                        forwarder.start()
                    }
                case .incomingDatagram:
                    guard !OutboundProxyRouting.required(.relay) else { break }
                    guard let id = message.datagramID else { throw RelayServiceError.invalid }
                    if self.routes.count < 4, self.routes[id] == nil {
                        let route = try HostDatagramRoute(message: message, endpoint: self.endpoint, localPort: self.localPort, queue: self.queue,
                                                          mode: self.peerAssist, counter: self.peerTraffic,
                                                          interfaceCandidates: self.peerInterfaceCandidates,
                                                          shortDatagrams: self.relayShortDatagrams)
                        self.routes[id] = route
                        if message.assist == true {
                            route.pipe.onConsent = { [weak self, weak connection] candidates in
                                guard let self, self.registration != nil else { return }
                                self.channel?.send(RelayMessage(.assist, datagramID: id, candidates: candidates))
                            }
                        }
                        route.pipe.onDirectCandidates = { [weak self, weak route] id, candidates in
                            guard let self, let route else { return }
                            (route.onDirectCandidates ?? self.onDirectCandidates)?(id, candidates)
                        }
                        route.pipe.onProbeSummary = { [weak self, weak route] summary in
                            // A registration can carry several desktops. Only the
                            // authenticated DTLS lease identifies this session.
                            route?.onProbe?(summary)
                            guard let self, let route, self.peerPathRoute === route else { return }
                            self.onPeerProbe?(summary)
                        }
                        route.pipe.onPathState = { [weak self, weak route] state in
                            guard let self, let route, self.peerPathRoute === route else { return }
                            self.reportPeerPath(state)
                        }
                        route.pipe.onPathDiagnostic = { [weak self, weak route] diagnostic in
                            guard let self, let route, self.peerPathRoute === route else { return }
                            let reported = self.relayAdvertisesAssist && diagnostic == .peerAndRelayUnsupported ? nil : diagnostic
                            self.reportPeerPathDiagnostic(reported)
                        }
                        let lease = UUID()
                        route.onLocalReady = { [weak self, weak route] port in
                            guard let self else { return }
                            self.datagramBindings.record(lease, port: port, attach: { [weak route] link in
                                route?.pipe.attachMediaLink(link)
                            }, configureControl: { [weak self, weak route] supported, callback in
                                guard let self, let route else { return }
                                self.selectPeerPathRoute(route)
                                route.onDirectCandidates = callback
                                route.pipe.setPeerControlSupported(supported)
                            }, observe: { [weak route] in route?.onProbe = $0 }) { [weak self, weak route] secret in
                                guard let self, let route else { return }
                                self.selectPeerPathRoute(route)
                                route.pipe.enableAssist(secret: secret)
                            }
                        }
                        route.onClose = { [weak self, weak route] in
                            guard let self, let route, self.routes[id] === route else { return }
                            self.datagramBindings.remove(lease)
                            self.routes.removeValue(forKey: id)
                            self.lastTransferEnd = .now()
                            if self.peerPathRoute === route { self.selectPeerPathRoute(nil) }
                            self.reregisterIfIdle()
                        }
                        route.start()
                    }
                case .datagramClosed:
                    if let id = message.datagramID { self.routes[id]?.close() }
                case .peerCandidates:
                    if let id = message.datagramID, let candidates = message.candidates { self.routes[id]?.pipe.receivePeerCandidates(candidates) }
                case .error: throw message.error ?? RelayServiceError.invalid
                default: throw RelayServiceError.invalid
                }
                if self.channel === connection { self.readNext(connection) }
            } catch { self.disconnected(error, channel: connection) }
        }
    }

    private func disconnected(_ error: Error, channel connection: RelayTLSChannel) {
        guard channel === connection else { return }
        generation = UUID()
        let mayRetry = (error as? RelayServiceError)?.retryable ?? (error as? RelayTransportError)?.retryable ?? (error as? OutboundProxy.Failure)?.retryable ?? false
        let retains = relayRetains && mayRetry && !stopped && !(forwarders.isEmpty && routes.isEmpty)
        closeRegistrationChannel()
        if !retains {
            retained?.cancel(); retained = nil
            closeRoutes()
        } else if retained == nil {
            let expiry = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.retained = nil
                if self.registration == nil { self.closeRoutes() }
            }
            retained = expiry
            queue.asyncAfter(deadline: .now() + Self.retainGrace, execute: expiry)
        }
        guard !stopped else { return }
        onStatus?(.failed(error))
        guard mayRetry else { return }
        retryPending = true
        let delay = retry.next(), token = generation
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.generation == token, !self.stopped else { return }; self.connect()
        }
    }

    private func closeRegistrationChannel() {
        heartbeat?.cancel(); heartbeat = nil
        let connection = channel; channel = nil; registration = nil; registeredWithAssist = false
        relayAdvertisesAssist = false
        connection?.close()
    }

    private func closeRoutes() {
        retained?.cancel(); retained = nil
        selectPeerPathRoute(nil)
        let forwards = Array(forwarders.values); forwarders.removeAll()
        let datagrams = Array(routes.values); routes.removeAll()
        endpointLock.withLock { localSources.removeAll() }
        datagramBindings.removeAll()
        for forward in forwards { forward.close() }
        for route in datagrams { route.close() }
    }

    public func stop() {
        queue.async { [self] in stopOnQueue() }
    }

    /// Retire a temporary registration only when it has no live TCP or UDP work.
    public func stopIfIdle(grace: TimeInterval = 0) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                let idle = forwarders.isEmpty && routes.isEmpty && DispatchTime.now() >= lastTransferEnd + grace
                if idle { stopOnQueue() }
                continuation.resume(returning: idle)
            }
        }
    }

    private func stopOnQueue() {
        guard !stopped else { return }
        stopped = true; generation = UUID()
        pathMonitor?.cancel(); pathMonitor = nil
        closeRegistrationChannel()
        closeRoutes()
        link.close()
    }

    deinit { heartbeat?.cancel(); pathMonitor?.cancel(); channel?.close() }
}

private final class HostDatagramRoute {
    var onClose: (() -> Void)?
    var onLocalReady: ((UInt16) -> Void)?
    var onProbe: ((RelayPeerProbeSummary) -> Void)?
    var onDirectCandidates: ((Data, [RelayCandidate]) -> Void)?
    let pipe: RelayAssistedPipe
    private let local: NWConnection
    private let queue: DispatchQueue
    private var closed = false
    private var pipeReady = false
    private var localConnectionReady = false
    private var registeredLocalPort: UInt16?

    init(message: RelayMessage, endpoint: RelayEndpoint, localPort: UInt16, queue: DispatchQueue,
         mode: RelayPeerAssistMode, counter: RelayPeerTrafficCounter, interfaceCandidates: Bool,
         shortDatagrams: Bool) throws {
        guard let id = message.datagramID, let key = message.datagramKey, message.udpPort != nil else { throw RelayServiceError.invalid }
        self.queue = queue
        let serverAssistSupported = message.assist == true
        // Keep the same relay socket and lease if assistance is enabled during this session.
        pipe = try RelayAssistedPipe(endpoint: endpoint, id: id, key: key, side: 1, mode: mode, queue: queue,
                                     counter: counter,
                                     probePort: serverAssistSupported ? message.probePort(relativeTo: endpoint) : nil,
                                     interfaceCandidates: interfaceCandidates, serverAssistSupported: serverAssistSupported,
                                     shortDatagrams: shortDatagrams)
        let parameters = NWParameters.udp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        local = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: localPort)!, using: parameters)
    }

    func start() {
        pipe.onReady = { [weak self] in self?.pipeReady = true; self?.receiveIfReady() }
        pipe.onPayload = { [weak self] data, complete in
            guard let self, !self.closed else { complete(false); return }
            self.registerLocalIfReady(endpoint: self.local.currentPath?.localEndpoint)
            guard self.registeredLocalPort != nil else { complete(false); return }
            self.local.send(content: data, completion: .contentProcessed { error in complete(error == nil) })
        }
        pipe.onClose = { [weak self] _ in self?.close() }
        local.pathUpdateHandler = { [weak self] path in
            self?.registerLocalIfReady(endpoint: path.localEndpoint)
        }
        local.stateUpdateHandler = { [weak self] state in
            guard let self, !self.closed else { return }
            switch state {
            case .ready:
                self.localConnectionReady = true
                self.registerLocalIfReady(endpoint: self.local.currentPath?.localEndpoint)
            case .failed, .cancelled: self.close()
            default: break
            }
        }
        local.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, self.registeredLocalPort == nil else { return }
            self.close()
        }
    }

    private func registerLocalIfReady(endpoint: NWEndpoint?) {
        guard localConnectionReady, !closed, let endpoint,
              let port = RelayHostRegistration.loopbackPort(of: endpoint), port != registeredLocalPort else { return }
        let needsStart = registeredLocalPort == nil
        // Register the source port synchronously before the node can forward the first DTLS record.
        onLocalReady?(port)
        registeredLocalPort = port
        if needsStart { pipe.start() }
    }

    private var reading = false
    private var sending = 0
    private func receiveIfReady() {
        guard pipeReady, registeredLocalPort != nil, !closed, !reading, sending < 64 else { return }
        reading = true
        local.receiveMessage { [weak self] data, _, complete, error in
            guard let self, !self.closed else { return }; self.reading = false
            guard error == nil, complete, let data, !data.isEmpty, data.count <= RelayDatagram.maximumPayloadBytes else { self.close(); return }
            self.sending += 1
            self.pipe.send(data) { [weak self] succeeded in
                guard let self, !self.closed else { return }
                self.sending = max(0, self.sending - 1)
                if succeeded { self.receiveIfReady() } else { self.close() }
            }
            self.receiveIfReady()
        }
    }
    func close() {
        guard !closed else { return }; closed = true; reading = false; sending = 0
        pipe.onClose = nil; pipe.close(); local.pathUpdateHandler = nil; local.stateUpdateHandler = nil; local.cancel()
        let callback = onClose; onClose = nil; callback?()
    }
    deinit { local.cancel() }
}
