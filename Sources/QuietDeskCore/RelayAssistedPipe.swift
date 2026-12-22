import Foundation
import CryptoKit
import Network

/// Request one fresh observation when a failed round is retried. The host
/// finishes a failed round in .relay and the viewer in .unreachable.
struct RelayMappingRefresh {
    private var checking = false
    private var retry = false
    private var lastRefresh: TimeInterval = -.infinity

    mutating func observe(_ state: RelayPeerPathState, now: TimeInterval) -> Bool {
        switch state {
        case .checking:
            checking = true
            guard retry, now - lastRefresh >= 30 else { return false }
            retry = false
            lastRefresh = now
            return true
        case .relay, .unreachable:
            retry = checking
            checking = false
        case .direct, .relayFaster:
            checking = false
            retry = false
        }
        return false
    }
}

/// A relay datagram route that can move its outer path onto a hole-punched direct path. End-to-end
/// records are forwarded unchanged on either path; the relay lease stays warm as the fallback.
final class RelayAssistedPipe {
    var onReady: (() -> Void)?
    var onPayload: ((Data, @escaping (Bool) -> Void) -> Void)?
    var onClose: ((Error) -> Void)?
    /// Called after the desktop session authenticated this route, with the addresses to share through the node.
    var onConsent: (([RelayCandidate]) -> Void)?
    var onDirectCandidates: ((Data, [RelayCandidate]) -> Void)?
    var onPathState: ((RelayPeerPathState) -> Void)?
    var onProbeSummary: ((RelayPeerProbeSummary) -> Void)?
    private var lastPeerStatus: RelayPeerProbeReason?
    private var lastPeerState = RelayPeerPathState.relay
    private var attempted = false
    private let peerTrace: Int
    private var sentChecks = 0
    private var requestedRefresh = false
    var onPathDiagnostic: ((RelayPeerPathDiagnostic?) -> Void)?
    private static let relayMagic = Data("QDR1".utf8)
    private struct LANRoute {
        let name: String
        let index: UInt32
        let socket: RelayPeerSocket
        let ipv4Subnets: [RelayPeerLocalCandidates.IPv4Subnet]
        let globalIPv6: [String]
    }
    private struct DirectRoute {
        let socket: RelayPeerSocket
        let lastReceived: TimeInterval
    }
    private let endpoint: RelayEndpoint
    private let id: Data
    private let key: Data
    private let side: UInt8
    private let queue: DispatchQueue
    private let counter: RelayPeerTrafficCounter
    private let timing: RelayPeerAgent.Timing
    private let interfaceCandidates: Bool
    private let serverAssistSupported: Bool
    /// The node declared `udp2`: send the short form. Either form is read.
    private let shortDatagrams: Bool
    private let probePort: UInt16?
    private var mode: RelayPeerAssistMode
    private var socket: RelayPeerSocket?
    private weak var observedIPv6Socket: RelayPeerSocket?
    private var lanRoutes: [LANRoute] = []
    private var localCandidateAddresses: Set<String> = []
    private var directRoutes: [RelayPeerAddress: DirectRoute] = [:]
    private var attempts: [(address: RelayPeerAddress, socket: RelayPeerSocket)] = []
    private var resolvedRelays: [RelayPeerAddress] = []
    private var relayChoices: [RelayPeerAddress] = []
    private var relayIndex = 0
    private var firstPayload: Data?
    private var agent: RelayPeerAgent?
    private var secret: Data?
    private var relayCandidates: [RelayCandidate] = []
    private var directCandidates: [RelayCandidate] = []
    private var peerControlSupported: Bool?
    private var pendingRelayPackets: [Data] = []
    private var lastConsent: [RelayCandidate]?
    private var lastDirectCandidates: [RelayCandidate]?
    private var lastPathDiagnostic: RelayPeerPathDiagnostic?
    private var localNetworkBlocked = false
    private var sequence: UInt64 = 0
    private var replay = RelayReplayWindow()
    private var started = false
    private var ready = false
    private var closed = false
    private var relayRegistered = false
    private var mappingRefresh = RelayMappingRefresh()
    private var delivering = 0
    private weak var mediaLink: RelayMediaLink?

    func attachMediaLink(_ link: RelayMediaLink) {
        guard ready, !closed, mediaLink == nil else { return }
        let bound = link.attach(on: queue, counter: counter) { [weak self, weak link] packet, complete in
            guard let self, let link, self.mediaLink === link, !self.closed else { complete(false); return }
            self.send(packet, completion: complete)
        }
        if bound { mediaLink = link }
    }
    private var keepalive: DispatchSourceTimer?
    private var ticker: DispatchSourceTimer?
    private var monitor: NWPathMonitor?
    struct MonitoredRoute: Equatable {
        let transport: LocalNetworkPath.Transport
        let preferredInterface: Int?
        let gateways: Set<NWEndpoint>
    }
    private var monitoredRoute: MonitoredRoute?

    /// Without `interfaceCandidates` only the node-observed mapping is tried; no interface address is shared.
    init(endpoint: RelayEndpoint, id: Data, key: Data, side: UInt8, mode: RelayPeerAssistMode, queue: DispatchQueue,
         counter: RelayPeerTrafficCounter, probePort: UInt16? = nil, interfaceCandidates: Bool = true,
         serverAssistSupported: Bool = true, shortDatagrams: Bool = false, timing: RelayPeerAgent.Timing = .init()) throws {
        guard id.count == 16, key.count == 32, side <= 1 else { throw RelayServiceError.invalid }
        self.shortDatagrams = shortDatagrams
        self.endpoint = endpoint; self.id = id; self.key = key; self.side = side; self.mode = mode
        self.queue = queue; self.counter = counter; self.interfaceCandidates = interfaceCandidates; self.timing = timing
        // Both ends share a random per-lease ID. Only its short domain-separated
        // trace enters diagnostics, never a credential or a stable identifier.
        let prefix = SHA256.hash(data: Data("QuietDesk peer trace v1/".utf8) + id).prefix(4)
        peerTrace = max(1, prefix.reduce(0) { ($0 << 8) | Int($1) } & 0x7fff_ffff)
        self.serverAssistSupported = serverAssistSupported
        self.probePort = serverAssistSupported ? probePort : nil
    }

    func start() {
        guard !started else { return }
        started = true
        // Neither CONNECT nor our SOCKS5 stream transport carries relay datagrams.
        guard !OutboundProxyRouting.required(.relay) else { finish(OutboundProxy.Failure.configuration); return }
        let host = endpoint.host, port = endpoint.port
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            let addresses = RelayPeerAddress.resolve(host: host, port: port)
            self?.queue.async { self?.open(relays: addresses) }
        }
    }

    private func open(relays: [RelayPeerAddress]) {
        guard !closed else { return }
        guard !relays.isEmpty else { finish(RelayTransportError.network); return }
        resolvedRelays = relays; relayChoices = relays; ready = true
        guard sendRelay(Data(), observeMappings: true) else { return }
        if relays.count == 1 {
            for delay in [0.15, 0.4, 0.8] {
                queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self, self.ready, !self.closed, !self.relayRegistered else { return }
                    self.sendRelay(Data(), observeMappings: true)
                }
            }
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let probingUntil = SessionClock.uptime + 5
        let interval = relays.count > 1 ? 0.2 : 15
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            if self.relayChoices.count > 1 {
                self.advanceRelay()
                // Legacy nodes register empty packets silently. Retry the first DTLS record so
                // a viewer can solicit a reply even while the host is also trying another address.
                if SessionClock.uptime < probingUntil {
                    self.sendRelayedMedia(self.firstPayload ?? Data())
                    return
                }
                self.firstPayload = nil
                self.keepalive?.schedule(deadline: .now() + 15, repeating: 15)
            }
            self.sendRelay(Data())
        }
        keepalive = timer; timer.resume()
        onReady?()
        activateIfAllowed()
        reportPeerGate()
    }

    func send(_ payload: Data, completion: @escaping (Bool) -> Void) {
        guard ready, socket != nil, payload.count <= RelayDatagram.maximumPayloadBytes else { completion(false); return }
        if let agent, let (packet, destination) = agent.sealData(payload) {
            let result = sendDirect(packet, to: destination)
            if result == .sent { counter.record(directSent: payload.count) }
            if !result.isFailure { completion(true); return }
            perform(agent.directSendFailed(now: SessionClock.now))
        }
        if relayChoices.count > 1, firstPayload == nil { firstPayload = payload }
        completion(sendRelayedMedia(payload))
    }

    @discardableResult
    private func sendRelayedMedia(_ payload: Data) -> Bool {
        sendRelay(payload, recordMedia: true)
    }

    func enableAssist(secret: Data) {
        guard !closed, secret.count == 32 else { return }
        self.secret = secret
        activateIfAllowed()
        reportPeerGate()
    }

    var isSelectedPrivateLAN: Bool { agent?.isSelectedPrivateLAN == true }

    func observeMediaLoss(_ loss: Double?) {
        guard !closed else { return }
        agent?.observeMediaLoss(loss, now: SessionClock.now)
    }

    func receivePeerCandidates(_ candidates: [RelayCandidate]) {
        guard !closed, serverAssistSupported else { return }
        relayCandidates = Array(candidates.prefix(RelayCandidate.maximumPeer))
        updateRemoteCandidates()
    }

    func receiveDirectPeerCandidates(_ candidates: [RelayCandidate]) {
        guard !closed, candidates.count <= RelayCandidate.maximumPeer, candidates.allSatisfy({
            $0.kind == .host && $0.port > 0 && RelayCandidate.canonicalAddress($0.address, allowLoopback: false) == $0.address
        }) else { return }
        directCandidates = candidates
        updateRemoteCandidates()
    }

    func setPeerControlSupported(_ supported: Bool) {
        guard !closed, peerControlSupported != supported else { return }
        peerControlSupported = supported
        // The first publication may have happened before the control channel was ready.
        if supported, mode != .off, let lastDirectCandidates { onDirectCandidates?(id, lastDirectCandidates) }
        reportPathDiagnostic()
        reportPeerGate()
    }

    private func updateRemoteCandidates() {
        guard let agent else { return }
        var seen = Set<RelayPeerAddress>()
        let ordered = relayCandidates.filter { $0.kind == .srflx } + directCandidates +
            relayCandidates.filter { $0.kind == .host }
        let merged = ordered.filter { seen.insert(RelayPeerAddress(host: $0.address, port: $0.port)).inserted }
        perform(agent.updateCandidates(Array(merged.prefix(RelayCandidate.maximumPeer)), now: SessionClock.now))
    }

    func setMode(_ newMode: RelayPeerAssistMode) {
        guard !closed, mode != newMode else { return }
        let previous = mode
        mode = newMode
        if let agent {
            if newMode != .off, previous == .off {
                refreshLocalCandidates(rebuildSockets: true)
                sendRelay(Data(), observeMappings: true)
            }
            perform(agent.setMode(newMode, now: SessionClock.now))
        } else {
            if newMode != .off, probePort != nil { sendRelay(Data(), observeMappings: true) }
            activateIfAllowed()
        }
        if newMode == .off {
            attempted = false
            mappingRefresh = RelayMappingRefresh()
            closeLANSockets()
            pendingRelayPackets.removeAll()
            lastConsent = nil; lastDirectCandidates = nil; localNetworkBlocked = false
        }
        reportPathDiagnostic()
        reportPeerGate()
    }

    func close() { finish(RelayTransportError.cancelled) }

    func releaseDirectMedia(reportMissing: Bool) -> Bool {
        guard !closed, ready, let agent else { return false }
        let actions = agent.directMediaFailed(now: SessionClock.now) {
            // Timestamp each fallback decision, not every background check
            // while waiting for a late reply.
            guard reportMissing else { return }
            onProbeSummary?(.status(.relayReplyMissing, state: lastPeerState, trace: peerTrace))
        }
        guard !actions.isEmpty else { return false }
        perform(actions)
        return true
    }

    private func activateIfAllowed() {
        guard agent == nil, mode != .off, ready, let secret, socket != nil else { return }
        let relay = relayChoices[relayIndex]
        let loopback = IPv4Address(relay.host)?.isLoopback == true || IPv6Address(relay.host)?.isLoopback == true
        guard let agent = try? RelayPeerAgent(side: side, leaseID: id, secret: secret, mode: mode, allowLoopback: loopback, timing: timing) else { return }
        self.agent = agent
        refreshLocalCandidates(rebuildSockets: true)
        updateRemoteCandidates()
        if !pendingRelayPackets.isEmpty {
            let buffered = pendingRelayPackets
            pendingRelayPackets.removeAll()
            let now = SessionClock.now
            for packet in buffered {
                perform(agent.receive(packet, from: nil, now: now).actions)
            }
        }
        guard !closed else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + timing.tick, repeating: timing.tick)
        timer.setEventHandler { [weak self] in
            guard let self, let agent = self.agent else { return }
            self.perform(agent.tick(now: SessionClock.now))
        }
        ticker = timer; timer.resume()
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self, !self.closed else { return }
            let route = MonitoredRoute(transport: LocalNetworkPath.Transport(path),
                                       preferredInterface: path.availableInterfaces.first?.index,
                                       gateways: Set(path.gateways))
            if self.refreshNetworkPath(route), let agent = self.agent {
                self.perform(agent.networkChanged(now: SessionClock.now))
            }
        }
        self.monitor = monitor; monitor.start(queue: queue)
    }

    /// Returns whether a new route justifies resetting the peer's retry delay.
    func refreshNetworkPath(_ route: MonitoredRoute) -> Bool {
        let previous = monitoredRoute
        monitoredRoute = route
        guard !closed, mode != .off, let previous else { return false }
        mappingRefresh = RelayMappingRefresh()
        // Refresh the node's view of our mapping right away rather than at the next 15-second keepalive.
        sendRelay(Data(), observeMappings: true)
        // NWPathMonitor can repeat an unchanged route. Refresh our mapping
        // and candidates, but don't cancel a failed video's retry delay.
        let oldAddresses = localCandidateAddresses
        refreshLocalCandidates(rebuildSockets: true)
        return previous != route || oldAddresses != localCandidateAddresses
    }

    private func refreshLocalCandidates(rebuildSockets: Bool) {
        guard !closed, mode != .off, let socket else { return }
        let interfaces = interfaceCandidates ? RelayPeerLocalCandidates.interfaces() : []
        if rebuildSockets { rebuildLANSockets(interfaces: interfaces) }
        localCandidateAddresses = Set(interfaces.map(\.address))
        let ports = Dictionary(uniqueKeysWithValues: lanRoutes.map { ($0.name, $0.socket.port) })
        let candidates = RelayPeerLocalCandidates.gather(port: socket.port, interfacePorts: ports,
                                                         limit: RelayCandidate.maximumPeer, interfaces: interfaces)
        let local = Array(candidates.prefix(RelayCandidate.maximumLocal))
        if serverAssistSupported, lastConsent != local {
            lastConsent = local
            onConsent?(local)
        }
        if lastDirectCandidates != candidates {
            lastDirectCandidates = candidates
            if peerControlSupported != false { onDirectCandidates?(id, candidates) }
        }
    }

    private func rebuildLANSockets(interfaces: [RelayPeerLocalCandidates.InterfaceAddress]) {
        // Path updates also arrive when nothing about these interfaces changed. A socket that is
        // carrying the direct path keeps its port, or the peer would be sending to a closed one.
        let previous = lanRoutes
        lanRoutes.removeAll()
        defer {
            let closing = previous.filter { old in !lanRoutes.contains { $0.socket === old.socket } }
            closing.forEach { $0.socket.close() }
            directRoutes = directRoutes.filter { _, route in !closing.contains { $0.socket === route.socket } }
        }
        let physical = interfaces.filter { !$0.tunnel }
        let names = physical.map(\.name)
        let preferred = names.filter { $0.lowercased().hasPrefix("en") }
        var seen = Set<String>()
        for name in preferred + names where seen.insert(name).inserted {
            let index = if_nametoindex(name)
            guard index > 0, let socket = previous.first(where: { $0.name == name && $0.index == index })?.socket
                    ?? (try? RelayPeerSocket.bound(to: index, queue: queue)) else { continue }
            let addresses = physical.filter { $0.name == name }
            lanRoutes.append(LANRoute(name: name, index: index, socket: socket, ipv4Subnets: addresses.compactMap(\.ipv4Subnet),
                                      globalIPv6: addresses.map(\.address).filter { IPv4Address($0) == nil }))
            socket.onPacket = { [weak self, weak socket] data, source in
                guard let self, let socket, self.lanRoutes.contains(where: { $0.socket === socket }) else { return }
                self.receiveDirect(data, from: source, on: socket)
            }
            if lanRoutes.count == 2 { break }
        }
    }

    private func closeLANSockets() {
        lanRoutes.forEach { $0.socket.close() }
        lanRoutes.removeAll()
        localCandidateAddresses.removeAll()
        directRoutes.removeAll()
    }

    static func isObservedIPv6Target(_ destination: RelayPeerAddress, candidates: [RelayCandidate]) -> Bool {
        IPv6Address(destination.host) != nil && candidates.contains {
            $0.kind == .srflx && $0.port == destination.port && $0.address == destination.host
        }
    }

    private func sendDirect(_ data: Data, to destination: RelayPeerAddress) -> RelayPeerSocket.SendResult {
        let routed: RelayPeerSocket?
        if let remembered = directRoutes[destination] { routed = remembered.socket }
        // Traffic addressed to this machine can be delivered over lo0 even when
        // the destination belongs to a physical interface.
        else if localCandidateAddresses.contains(destination.host) { routed = nil }
        else if let v4 = IPv4Address(destination.host) {
            routed = lanRoutes.first { $0.ipv4Subnets.contains { $0.contains(v4) } }?.socket
        } else if let v6 = IPv6Address(destination.host), v6.rawValue.first.map({ ($0 & 0xe0) == 0x20 }) == true {
            // An IPv6 firewall may admit only the exact pair of ports that
            // punched each other. Reserve interface sockets for host candidates.
            if observedIPv6Socket === socket, Self.isObservedIPv6Target(destination, candidates: relayCandidates) {
                routed = socket
            } else {
                routed = lanRoutes.first { !$0.globalIPv6.isEmpty }?.socket
            }
        } else { routed = nil }
        if let routed, routed !== socket {
            let result = routed.send(data, to: destination)
            if result == .localNetworkBlocked { localNetworkBlocked = true }
            if !result.isFailure { return result }
        }
        let result = socket?.send(data, to: destination) ?? .failed
        if result == .localNetworkBlocked { localNetworkBlocked = true }
        return result
    }

    private func receiveDirect(_ data: Data, from source: RelayPeerAddress, on receivingSocket: RelayPeerSocket) {
        guard !closed, mode != .off, let agent, RelayPeerAgent.isPeerPacket(data) else { return }
        let now = SessionClock.now
        let result = agent.receive(data, from: source, now: now) { address in
            if self.directRoutes[address] == nil, self.directRoutes.count >= 64,
               let oldest = self.directRoutes.min(by: { $0.value.lastReceived < $1.value.lastReceived })?.key {
                self.directRoutes.removeValue(forKey: oldest)
            }
            self.directRoutes[address] = DirectRoute(socket: receivingSocket, lastReceived: now)
        }
        perform(result.actions)
        if let payload = result.payload { counter.record(directReceived: payload.count); deliver(payload) }
    }

    private func receive(_ data: Data, from source: RelayPeerAddress, on receivingSocket: RelayPeerSocket, relayAddress: RelayPeerAddress) {
        guard !closed else { return }
        if data.starts(with: Self.relayMagic) || RelayDatagram.isShort(data) {
            guard let packet = try? RelayDatagram.decode(data, key: key), packet.id == id, packet.side == side, packet.downstream,
                  replay.accept(packet.sequence), !packet.payload.isEmpty else { return }
            if !relayRegistered, IPv6Address(relayAddress.host) != nil { observedIPv6Socket = receivingSocket }
            relayRegistered = true
            if relayChoices.count > 1 {
                // The node learned this socket's port from our registration at relayAddress.
                // Its reply may use a different source IP behind a load balancer.
                relayChoices = [relayAddress]; relayIndex = 0; firstPayload = nil
                socket = receivingSocket
                directRoutes = directRoutes.filter { _, route in
                    route.socket === receivingSocket || lanRoutes.contains { $0.socket === route.socket }
                }
                attempts.removeAll { attempt in
                    if attempt.socket === receivingSocket { return false }
                    attempt.socket.close(); return true
                }
                keepalive?.schedule(deadline: .now() + 15, repeating: 15)
                sendRelay(Data(), observeMappings: true)
                if agent != nil { refreshLocalCandidates(rebuildSockets: false) }
            }
            // DTLS content types and QDM1 records are distinct from the QDP1 control magic.
            if RelayPeerAgent.isPeerPacket(packet.payload) {
                if mode == .off { return }
                if let agent {
                    perform(agent.receive(packet.payload, from: nil, now: SessionClock.now).actions)
                } else if pendingRelayPackets.count < 4 {
                    pendingRelayPackets.append(packet.payload)
                }
                return
            }
            counter.record(relayedReceived: packet.payload.count)
            deliver(packet.payload)
        } else if receivingSocket === socket {
            receiveDirect(data, from: source, on: receivingSocket)
        }
    }

    private func deliver(_ payload: Data) {
        if payload.starts(with: RelayMediaRecords.magic) {
            guard let mediaLink else { return }
            mediaLink.enqueue(payload)
            return
        }
        guard let onPayload, delivering < 256 else { return }
        delivering += 1
        let once = NSLock()
        var finished = false
        onPayload(payload) { [weak self] _ in
            guard once.withLock({ () -> Bool in defer { finished = true }; return !finished }) else { return }
            self?.queue.async { self?.delivering -= 1 }
        }
    }

    private func advanceRelay() {
        if let socket { directRoutes = directRoutes.filter { $0.value.socket !== socket } }
        relayIndex = (relayIndex + 1) % relayChoices.count
        socket = nil
    }

    private func relaySocket(for address: RelayPeerAddress) -> RelayPeerSocket? {
        if let attempt = attempts.first(where: { $0.address == address }) { return attempt.socket }
        guard let newSocket = try? RelayPeerSocket(queue: queue) else { return nil }
        // Keep delayed replies eligible while bounding descriptors for long DNS answer lists.
        if attempts.count >= 8 { attempts.removeFirst().socket.close() }
        newSocket.onPacket = { [weak self, weak newSocket] data, source in
            guard let newSocket else { return }
            self?.receive(data, from: source, on: newSocket, relayAddress: address)
        }
        attempts.append((address, newSocket))
        return newSocket
    }

    @discardableResult
    private func sendRelay(_ payload: Data, observeMappings: Bool = false, recordMedia: Bool = false) -> Bool {
        guard ready, sequence < .max else { return false }
        sequence += 1
        guard let data = try? RelayDatagram(side: side, sequence: sequence, id: id, payload: payload,
                                              short: shortDatagrams && sequence < 1 << 48).encode(key: key) else {
            finish(RelayTransportError.network); return false
        }
        for _ in relayChoices.indices {
            let address = relayChoices[relayIndex]
            socket = socket ?? relaySocket(for: address)
            if let socket {
                let result = socket.send(data, to: address)
                if result.isFailure { advanceRelay(); continue }
                if recordMedia, result == .sent { counter.record(relayedSent: payload.count) }
                if observeMappings, let probePort, mode != .off {
                    probeMappings(from: socket, activeRelay: address, probePort: probePort, registration: data)
                }
                return true
            }
            advanceRelay()
        }
        finish(RelayTransportError.network); return false
    }

    // A failed auxiliary check must never advance the relay, close a working
    // lease or replace a socket carrying media. Use the registered source port.
    private func refreshObservedMappings() {
        guard ready, serverAssistSupported, mode != .off, agent?.selected == nil,
              relayChoices.count == 1, let address = relayChoices.first, let socket, sequence < .max else { return }
        sequence += 1
        guard let registration = try? RelayDatagram(side: side, sequence: sequence, id: id, payload: Data(),
                                                    short: shortDatagrams && sequence < 1 << 48).encode(key: key) else { return }
        _ = socket.send(registration, to: address)
        if let probePort {
            probeMappings(from: socket, activeRelay: address, probePort: probePort, registration: registration)
        }
    }

    private func probeMappings(from socket: RelayPeerSocket, activeRelay: RelayPeerAddress, probePort: UInt16, registration: Data) {
        // The auxiliary listener authenticates the registration with an independent replay window.
        _ = socket.send(registration, to: RelayPeerAddress(host: activeRelay.host, port: probePort))
        let activeIsIPv4 = IPv4Address(activeRelay.host) != nil
        // An empty packet arriving before the primary can take the node's
        // forwarding slot. The first authenticated downlink confirms the
        // primary socket and triggers a fresh observation on that same port.
        guard relayRegistered, sequence < .max,
              let alternate = resolvedRelays.first(where: { (IPv4Address($0.host) != nil) != activeIsIPv4 }) else { return }
        // The other family uses the main listener and therefore its shared sequence space.
        sequence += 1
        guard let packet = try? RelayDatagram(side: side, sequence: sequence, id: id, payload: Data(),
                                                short: shortDatagrams && sequence < 1 << 48).encode(key: key) else { return }
        if socket.send(packet, to: alternate) == .sent, activeIsIPv4 { observedIPv6Socket = socket }
    }

    private func perform(_ actions: [RelayPeerAgent.Action]) {
        for action in actions where !closed {
            switch action {
            case .send(let data, let address):
                if sendDirect(data, to: address) == .sent, RelayPeerAgent.isDirectCheck(data) { sentChecks += 1 }
            case .sendViaRelay(let data): sendRelay(data)
            case .state(let state):
                let renew = mappingRefresh.observe(state, now: SessionClock.now)
                let previous = lastPeerState
                lastPeerState = state
                if state == .checking {
                    attempted = true
                    lastPeerStatus = nil
                    sentChecks = 0
                    requestedRefresh = renew && serverAssistSupported && relayChoices.count == 1
                    if requestedRefresh { refreshObservedMappings() }
                } else if let summary = agent?.lastProbeSummary {
                    onProbeSummary?(summary.withDelivery(sent: sentChecks, auxiliary: probePort != nil,
                                                         refresh: requestedRefresh, trace: peerTrace,
                                                         disabled: mode == .off, localNetworkBlocked: localNetworkBlocked))
                } else if previous.isDirect, !state.isDirect, mode != .off {
                    reportPeerStatus(state == .relayFaster ? .relayFaster : .directLost)
                }
                switch state {
                case .checking, .direct: localNetworkBlocked = false
                default: break
                }
                onPathState?(state)
                reportPathDiagnostic()
            }
        }
    }

    // A lease can spend its entire life without a check round. Keep gate
    // observations separate from round totals and suppress repeated statuses.
    private func reportPeerGate(afterWait: Bool = false) {
        guard !closed, ready else { return }
        if mode == .off { reportPeerStatus(.disabled) }
        else if secret == nil { reportPeerStatus(.waitingForAuthorization) }
        else if !attempted {
            if !serverAssistSupported, peerControlSupported == false { reportPeerStatus(.notNegotiated) }
            else if afterWait, agent != nil, relayCandidates.isEmpty, directCandidates.isEmpty {
                reportPeerStatus(.noCandidates)
            } else { reportPeerStatus(.notStarted) }
        }
    }

    private func reportPeerStatus(_ reason: RelayPeerProbeReason) {
        guard lastPeerStatus != reason else { return }
        lastPeerStatus = reason
        if reason == .notStarted {
            queue.asyncAfter(deadline: .now() + timing.attempt) { [weak self] in
                guard let self, self.lastPeerStatus == .notStarted else { return }
                self.reportPeerGate(afterWait: true)
            }
        }
        onProbeSummary?(.status(reason, state: lastPeerState, trace: peerTrace))
    }

    private func reportPathDiagnostic() {
        let diagnostic: RelayPeerPathDiagnostic?
        if mode == .off { diagnostic = nil }
        else if agent?.state == .unreachable, localNetworkBlocked { diagnostic = .localNetworkBlocked }
        else if !serverAssistSupported, peerControlSupported == false { diagnostic = .peerAndRelayUnsupported }
        else { diagnostic = nil }
        guard lastPathDiagnostic != diagnostic else { return }
        lastPathDiagnostic = diagnostic
        onPathDiagnostic?(diagnostic)
    }

    private func finish(_ error: Error) {
        guard !closed else { return }
        closed = true; ready = false
        mediaLink = nil
        closeLANSockets()
        keepalive?.cancel(); ticker?.cancel(); monitor?.cancel(); attempts.forEach { $0.socket.close() }
        keepalive = nil; ticker = nil; monitor = nil; attempts.removeAll(); socket = nil; agent = nil
        let callback = onClose
        onClose = nil; onReady = nil; onPayload = nil; onConsent = nil; onDirectCandidates = nil
        onPathState = nil; onPathDiagnostic = nil; onProbeSummary = nil
        callback?(error)
    }

    deinit {
        keepalive?.cancel(); ticker?.cancel(); monitor?.cancel()
        closeLANSockets()
        attempts.forEach { $0.socket.close() }
    }
}
