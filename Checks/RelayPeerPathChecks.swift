import Foundation
import Network
@testable import QuietDeskCore

// Drives the real RelayPeerAgent through a synthetic two-NAT network with a millisecond clock.
private final class SimulatedPeerNetwork {
    enum NAT: Equatable {
        case fullCone, portRestricted, symmetric
        case linearSymmetric(step: Int)
    }
    final class Endpoint {
        let agent: RelayPeerAgent
        let privateAddress: RelayPeerAddress
        let publicIP: String
        let nat: NAT
        var mappings: [String: UInt16] = [:]
        var permissions: Set<String> = []
        var nextPort: UInt16
        var delivered: [Data] = []
        var states: [RelayPeerPathState] = []
        init(agent: RelayPeerAgent, privateAddress: RelayPeerAddress, publicIP: String, nat: NAT, firstPort: UInt16) {
            self.agent = agent; self.privateAddress = privateAddress; self.publicIP = publicIP; self.nat = nat; nextPort = firstPort
        }
    }

    let relay = RelayPeerAddress(host: "198.18.0.1", port: 7443)
    let relayProbe = RelayPeerAddress(host: "198.18.0.1", port: 7444)
    let viewer: Endpoint
    let host: Endpoint
    var directLatency: TimeInterval = 0.02
    var relayLatency: TimeInterval = 0.06
    var dropNextRelayPackets = 0
    var blackhole = false
    var dropViewerToHost = false
    var legacyProbePeer = false
    var dropLargeReplies = false
    var largeChecks = 0
    var largeReplies = 0
    var dropNominationAck = false
    var blockFirstNominationTarget = false
    var nominationTargets: [RelayPeerAddress] = []
    var sameLAN = false
    var clockStep = 10
    private(set) var milliseconds = 0
    var now: TimeInterval { Double(milliseconds) / 1000 }
    private var events: [(at: Int, run: () -> Void)] = []

    init(viewerNAT: NAT, hostNAT: NAT, mode: RelayPeerAssistMode = .automatic, hostMode: RelayPeerAssistMode = .automatic,
         sharedPublicIP: Bool = false, secret: Data = Data(repeating: 7, count: 32)) throws {
        let lease = Data(repeating: 3, count: 16)
        viewer = Endpoint(agent: try RelayPeerAgent(side: 0, leaseID: lease, secret: secret, mode: mode),
                          privateAddress: RelayPeerAddress(host: "10.0.0.2", port: 50_000), publicIP: "198.51.100.10", nat: viewerNAT, firstPort: 40_000)
        host = Endpoint(agent: try RelayPeerAgent(side: 1, leaseID: lease, secret: secret, mode: hostMode),
                        privateAddress: RelayPeerAddress(host: sharedPublicIP ? "10.0.0.3" : "192.168.1.3", port: 60_000),
                        publicIP: sharedPublicIP ? "198.51.100.10" : "203.0.113.20", nat: hostNAT, firstPort: 30_000)
    }

    func mapping(_ endpoint: Endpoint, toward destination: RelayPeerAddress) -> RelayPeerAddress {
        let key: String
        let step: Int
        switch endpoint.nat {
        case .fullCone, .portRestricted:
            key = "*"; step = 1
        case .symmetric:
            key = destination.description; step = 1
        case .linearSymmetric(let portStep):
            key = destination.description; step = portStep
        }
        let port = endpoint.mappings[key] ?? { () -> UInt16 in
            let port = endpoint.nextPort
            endpoint.nextPort = UInt16(clamping: Int(port) + step)
            endpoint.mappings[key] = port
            return port
        }()
        endpoint.permissions.insert("\(port)|\(destination.host)|\(destination.port)")
        return RelayPeerAddress(host: endpoint.publicIP, port: port)
    }

    /// The node announces each side's observed mappings and interface address to the other side.
    func announce(includeInterfaceCandidates: Bool = true, includeProbe: Bool = false, includeIPv6Mapping: Bool = false) {
        func candidates(for endpoint: Endpoint) -> [RelayCandidate] {
            let mapped = mapping(endpoint, toward: relay)
            var result = [RelayCandidate(kind: .srflx, address: mapped.host, port: mapped.port)]
            if includeIPv6Mapping {
                result.append(RelayCandidate(kind: .srflx, address: endpoint === viewer ? "2001:db8::2" : "2001:db8::3", port: mapped.port))
            }
            if includeProbe {
                let probed = mapping(endpoint, toward: relayProbe)
                if mapped != probed { result.append(RelayCandidate(kind: .srflx, address: probed.host, port: probed.port)) }
            }
            if includeInterfaceCandidates {
                result.append(RelayCandidate(kind: .host, address: endpoint.privateAddress.host, port: endpoint.privateAddress.port))
            }
            return result
        }
        let viewerCandidates = candidates(for: viewer), hostCandidates = candidates(for: host)
        perform(viewer.agent.updateCandidates(hostCandidates, now: now), by: viewer)
        perform(host.agent.updateCandidates(viewerCandidates, now: now), by: host)
    }

    func perform(_ actions: [RelayPeerAgent.Action], by sender: Endpoint) {
        let peer = sender === viewer ? host : viewer
        for action in actions {
            switch action {
            case .state(let state): sender.states.append(state)
            case .sendViaRelay(let data):
                if legacyProbePeer, data.count > 5, data[5] & 0x7f == RelayPeerAgent.Kind.videoProbe.rawValue { continue }
                if dropNextRelayPackets > 0 {
                    dropNextRelayPackets -= 1
                    continue
                }
                schedule(relayLatency) { [self] in
                    let result = peer.agent.receive(data, from: nil, now: now)
                    perform(result.actions, by: peer)
                }
            case .send(let data, let destination): send(data, from: sender, to: destination)
            }
        }
    }

    func send(_ data: Data, from sender: Endpoint, to destination: RelayPeerAddress) {
        if sender === viewer, data.count > 5, data[5] == RelayPeerAgent.Kind.nominate.rawValue {
            if nominationTargets.last != destination { nominationTargets.append(destination) }
            if blockFirstNominationTarget, destination == nominationTargets.first { return }
        }
        if data.count == RelayPeerAgent.overhead + RelayPeerAgent.maximumPayloadBytes,
           data[5] == RelayPeerAgent.Kind.videoProbe.rawValue {
            if sender === host {
                largeReplies += 1
                if dropLargeReplies { return }
            } else { largeChecks += 1 }
        }
        if dropNominationAck, data.count > 5, data[5] == RelayPeerAgent.Kind.nominateAck.rawValue { return }
        let peer = sender === viewer ? host : viewer
        let source: RelayPeerAddress
        if destination == peer.privateAddress {
            guard sameLAN else { return }
            source = sender.privateAddress
        } else {
            // No hairpinning: two Macs behind one public address only meet on their LAN addresses.
            guard destination.host == peer.publicIP, sender.publicIP != peer.publicIP else { return }
            source = mapping(sender, toward: destination)
        }
        schedule(directLatency) { [self] in
            guard !blackhole, !(dropViewerToHost && sender === viewer) else { return }
            if destination != peer.privateAddress {
                guard peer.mappings.values.contains(destination.port) else { return }
                if peer.nat != .fullCone, !peer.permissions.contains("\(destination.port)|\(source.host)|\(source.port)") { return }
            }
            let result = peer.agent.receive(data, from: source, now: now)
            if let payload = result.payload { peer.delivered.append(payload) }
            perform(result.actions, by: peer)
        }
    }

    func sendVideo(_ payload: Data) -> Bool {
        guard let (packet, destination) = host.agent.sealData(payload) else { return false }
        send(packet, from: host, to: destination); return true
    }

    private func schedule(_ delay: TimeInterval, _ run: @escaping () -> Void) {
        events.append((milliseconds + Int((delay * 1000).rounded()), run))
    }

    func run(for seconds: TimeInterval) {
        let end = milliseconds + Int(seconds * 1000)
        while milliseconds < end {
            milliseconds += clockStep
            let due = events.filter { $0.at <= milliseconds }
            events.removeAll { $0.at <= milliseconds }
            due.forEach { $0.run() }
            if milliseconds % 50 == 0 {
                perform(viewer.agent.tick(now: now), by: viewer)
                perform(host.agent.tick(now: now), by: host)
            }
        }
    }

    var bothDirect: Bool {
        if case .direct = viewer.agent.state, case .direct = host.agent.state { return viewer.agent.selected != nil && host.agent.selected != nil }
        return false
    }
}

func runRelayPeerPathChecks() {
    run("Relay traffic keeps exact path and direction totals") {
        let counter = RelayPeerTrafficCounter()
        counter.record(relayedSent: 20)
        counter.record(relayedReceived: 55)
        counter.record(directSent: 100)
        counter.record(directReceived: 270)
        counter.record(relayedSent: 5, directReceived: 3)
        let detailed = counter.detailedSnapshot
        try check(detailed == .init(relayedSent: 25, relayedReceived: 55, directSent: 100, directReceived: 273),
                  "Directional byte totals crossed paths or directions")
        let aggregate = counter.snapshot
        try check(aggregate.relayed == 80 && aggregate.direct == 373, "Legacy path totals diverged from the directional meter")
    }

    run("NAT classification distinguishes cone, linear and random observed mappings") {
        func mappings(_ ports: UInt16...) -> [RelayPeerAddress] { ports.map { RelayPeerAddress(host: "198.51.100.10", port: $0) } }
        try check(NATClassifier.classify(mappedAddresses: []) == .blockedOrUnknown, "Empty observations classified as a usable mapping")
        try check(NATClassifier.classify(mappedAddresses: [RelayPeerAddress(host: "invalid.test", port: 40_000)] + mappings(0)) == .blockedOrUnknown,
                  "Invalid mapping addresses or ports were accepted")
        try check(NATClassifier.classify(mappedAddresses: mappings(40_000)) == .cone, "A single mapping did not use the cone heuristic")
        try check(NATClassifier.classify(mappedAddresses: mappings(40_000, 40_000, 40_000)) == .cone, "A stable mapping was not cone")
        for step: UInt16 in [1, 2, 4] {
            try check(NATClassifier.classify(mappedAddresses: mappings(40_000, 40_000 + step, 40_000 + 2 * step)) == .linearSymmetric(step: Int(step)),
                      "Positive linear step \(step) was misclassified")
        }
        try check(NATClassifier.classify(mappedAddresses: mappings(40_000, 40_002, 40_006)) == .linearSymmetric(step: 2),
                  "A small step variation should keep the first observed positive step")
        for irregular in [mappings(40_000, 40_001, 40_005), mappings(40_000, 39_999), mappings(40_000, 40_017),
                          mappings(40_000) + [RelayPeerAddress(host: "2001:db8::10", port: 40_001)]] {
            try check(NATClassifier.classify(mappedAddresses: irregular) == .randomSymmetric, "An irregular mapping claimed a stable step")
        }
    }
    run("Hole-punch strategy matrix and address predictions stay bounded") {
        let strategies: [(NATType, NATType, HolePunchingStrategy)] = [
            (.blockedOrUnknown, .cone, .skipToRelay), (.randomSymmetric, .randomSymmetric, .skipToRelay),
            (.cone, .cone, .directPunch), (.cone, .linearSymmetric(step: 2), .singleSidePortPrediction(step: 2)),
            (.linearSymmetric(step: 0), .cone, .singleSidePortPrediction(step: 1)),
            (.linearSymmetric(step: 2), .linearSymmetric(step: 4), .dualLinearPortPrediction(localStep: 2, remoteStep: 4)),
            (.cone, .randomSymmetric, .burstPortScan(window: 6)), (.randomSymmetric, .linearSymmetric(step: 4), .burstPortScan(window: 6)),
            (.linearSymmetric(step: 4), .blockedOrUnknown, .skipToRelay),
        ]
        for (local, remote, expected) in strategies {
            try check(HolePunchingMatrix.strategy(local: local, remote: remote) == expected, "Wrong strategy for \(local) and \(remote)")
        }
        func predict(_ port: UInt16, _ nat: NATType, count: Int = 4) -> [UInt16] {
            HolePunchingMatrix.predictAddresses(base: RelayPeerAddress(host: "198.51.100.10", port: port), remoteNAT: nat, maxCount: count).map(\.port)
        }
        try check(predict(40_000, .linearSymmetric(step: 2)) == [40_002, 40_004, 40_006, 40_008], "Linear prediction did not use the step")
        try check(predict(65_504, .linearSymmetric(step: Int.max), count: Int.max) == [65_520], "Prediction crossed the maximum port or step")
        try check(predict(1022, .linearSymmetric(step: 1)) == [1024, 1025, 1026], "Prediction targeted privileged ports")
        try check(predict(40_000, .randomSymmetric, count: 8) == [40_001, 39_999, 40_002, 39_998, 40_003, 39_997], "Neighbor scan order or limit changed")
        try check(predict(1024, .randomSymmetric, count: 2) == [1025, 1026] && predict(65_535, .randomSymmetric) == [65_534, 65_533, 65_532],
                  "Neighbor scan did not skip invalid ports before applying the count")
        try check(predict(40_000, .cone).isEmpty && predict(40_000, .randomSymmetric, count: 0).isEmpty, "Inactive predictions produced ports")
    }
    run("Transport path quality steps down, waits for healthy P2P and honors manual switches") {
        var policy = TransportPathStateMachine()
        try check(TransportPathKind.allCases == [.p2p, .udpRelay, .tlsRelay] && TransportPathKind.p2p < .udpRelay && TransportPathKind.udpRelay < .tlsRelay,
                  "Transport path priority changed")
        for time in 0..<15 { policy.update(loss: 0.10, latency: 0.2, now: Double(time)) }
        try check(policy.path == .p2p, "Metrics equal to the downgrade thresholds triggered a downgrade")
        var degraded = TransportPathStateMachine()
        for time in 0..<14 { degraded.update(loss: 0.11, latency: 0.08, now: Double(time)) }
        try check(degraded.path == .p2p, "Too few samples caused a downgrade")
        try check(degraded.update(loss: 0.11, latency: 0.08, now: 14) == .udpRelay, "Loss did not downgrade P2P to UDP relay")
        for time in 15..<29 { degraded.update(loss: 0, latency: 0.21, now: Double(time)) }
        try check(degraded.path == .udpRelay, "A downgrade reused the previous path's sample window")
        try check(degraded.update(loss: 0, latency: 0.21, now: 29) == .tlsRelay, "Latency did not downgrade UDP relay to TLS relay")
        for time in 30..<60 { degraded.update(loss: 0, latency: 0.04, p2pProbeLoss: 0.01, p2pProbeLatency: 0.07, now: Double(time)) }
        try check(degraded.path == .tlsRelay, "P2P returned before 30 healthy seconds")
        degraded.update(loss: 0, latency: 0.04, p2pProbeLoss: 0.02, p2pProbeLatency: 0.07, now: 60)
        for time in 61..<91 { degraded.update(loss: 0, latency: 0.04, p2pProbeLoss: 0.01, p2pProbeLatency: 0.07, now: Double(time)) }
        try check(degraded.path == .tlsRelay, "An unhealthy probe did not restart the P2P recovery timer")
        try check(degraded.update(loss: 0, latency: 0.04, p2pProbeLoss: 0.01, p2pProbeLatency: 0.07, now: 91) == .p2p,
                  "Healthy P2P did not return after 30 seconds")
        degraded.switchManually(to: .udpRelay)
        for time in 92...125 { degraded.update(loss: 0.3, latency: 0.4, p2pProbeLoss: 0, p2pProbeLatency: 0.01, now: Double(time)) }
        try check(degraded.manualSwitched && degraded.path == .udpRelay, "Automatic quality switched a manual path")
        degraded.resumeAutomaticSelection()
        try check(!degraded.manualSwitched && degraded.update(loss: 0, latency: 0.01, now: 126) == .udpRelay,
                  "Resuming automatic selection reused samples collected during the manual switch")
    }
    run("Relay media records reject tampering, reflection, replay and cross-session delivery") {
        let keys = Data(0..<64)
        guard var viewer = RelayMediaRecords(exported: keys, host: false),
              var host = RelayMediaRecords(exported: keys, host: true),
              var other = RelayMediaRecords(exported: Data(repeating: 99, count: 64), host: true) else {
            throw CheckFailure("Missing keys")
        }
        let payload = Data(repeating: 77, count: MediaFragment.maximumDatagramBytes + 2)
        guard let first = viewer.seal(payload), let second = viewer.seal(Data([0])) else {
            throw CheckFailure("No authenticated records")
        }
        try check(first.count <= RelayDatagram.maximumPayloadBytes && !first.contains(payload), "Record leaked or exceeded the MTU")
        try check(viewer.seal(payload + Data([0])) == nil && viewer.seal(Data()) == nil, "Invalid record lengths")
        try check(other.open(first) == nil && viewer.open(first) == nil, "Direction or connection keys were reused")
        for index in [0, 4, 11, 12, first.count - 1] {
            var bad = first
            bad[index] ^= 0x80
            try check(host.open(bad) == nil, "An unauthenticated record was delivered")
        }
        try check(host.open(second) == Data([0]) && host.open(first) == payload && host.open(first) == nil,
                  "Invalid input advanced replay state, or reordering/replay was mishandled")
        try check(host.seal(payload).flatMap { viewer.open($0) } == payload, "Reverse direction did not interoperate")
        try check(try MediaControl.read(MediaControl(.request, relayMediaV1: true).message().payload).relayMediaV1 == true,
                  "Relay media opt-in missing")
        try check(try MediaControl.read(MediaControl(.request).message().payload).relayMediaV1 == nil, "Legacy opt-in changed")
    }
    run("A delayed DTLS authentication stays bound to its admitted relay lease") {
        let queue = DispatchQueue(label: "relay-lease-test")
        let bindings = RelayHostDatagramBindings(queue: queue)
        let first = UUID(), second = UUID()
        var deliveries: [Data] = []
        var observed: [Int] = []
        let probe = RelayPeerProbeSummary()
        try queue.sync {
            bindings.record(first, port: 51000, observe: { $0?(probe) }) { deliveries.append($0) }
            guard let stale = bindings.binding(for: 51000, onProbe: { _ in observed.append(1) }) else { throw CheckFailure("Missing original binding") }
            stale(Data([1]))
            bindings.remove(first)
            bindings.record(second, port: 51000, observe: { $0?(probe) }) { deliveries.append($0) }
            bindings.binding(for: 51000, onProbe: { _ in observed.append(2) })?(Data([2]))
        }
        queue.sync {}
        try check(observed == [2], "Connection diagnostics crossed a lease replacement")
        try check(deliveries == [Data([2])], "Authentication crossed a lease replacement on the same port")
    }
    run("Assisted relay messages stay optional, bounded and limited to literal addresses") {
        let id = Data(repeating: 1, count: 16)
        let legacy = try JSONEncoder().encode(RelayMessage(.datagram, accessKey: Data(count: 32), deviceID: UUID()))
        try check(!String(decoding: legacy, as: UTF8.self).contains("assist") && !String(decoding: legacy, as: UTF8.self).contains("candidates"),
                  "Unnegotiated relay messages changed their wire fields")
        let consent = RelayMessage(.assist, datagramID: id, candidates: [RelayCandidate(kind: .host, address: "192.168.1.8", port: 50_000),
                                                                         RelayCandidate(kind: .host, address: "2001:db8::8", port: 50_000)])
        let decoded = try RelayMessage.decode(Data(try consent.framed().dropFirst(4)))
        try check(decoded.candidates == consent.candidates, "Candidate consent did not round-trip")
        let peer = RelayMessage(.peerCandidates, datagramID: id, candidates: [RelayCandidate(kind: .srflx, address: "127.0.0.1", port: 9)])
        _ = try peer.framed()
        let invalid: [[RelayCandidate]] = [
            [RelayCandidate(kind: .host, address: "relay.example.com", port: 1)],
            [RelayCandidate(kind: .host, address: "127.0.0.1", port: 1)],
            [RelayCandidate(kind: .host, address: "fe80::1", port: 1)],
            [RelayCandidate(kind: .host, address: "fe80::1%en0", port: 1)],
            [RelayCandidate(kind: .host, address: "224.0.0.251", port: 1)],
            [RelayCandidate(kind: .host, address: "0.0.0.0", port: 1)],
            [RelayCandidate(kind: .host, address: "::ffff:192.0.2.1", port: 1)],
            [RelayCandidate(kind: .host, address: "192.0.2.1", port: 0)],
            [RelayCandidate(kind: .prflx, address: "192.0.2.1", port: 1)],
            [RelayCandidate(kind: .srflx, address: "192.0.2.1", port: 1)],
            Array(repeating: RelayCandidate(kind: .host, address: "192.0.2.1", port: 1), count: 5),
        ]
        for candidates in invalid {
            try rejects("Invalid candidate consent accepted: \(candidates)") { _ = try RelayMessage(.assist, datagramID: id, candidates: candidates).framed() }
        }
        try rejects("Unbounded peer candidate list accepted") {
            _ = try RelayMessage(.peerCandidates, datagramID: id, candidates: Array(repeating: RelayCandidate(kind: .srflx, address: "192.0.2.1", port: 1), count: 9)).framed()
        }
        try rejects("Candidate list without a lease accepted") { _ = try RelayMessage(.peerCandidates, candidates: []).framed() }
        try check(RelayCandidate.canonicalAddress("::FFFF:192.0.2.1", allowLoopback: false) == "192.0.2.1" &&
                  RelayCandidate.canonicalAddress("2001:DB8:0:0::1", allowLoopback: false) == "2001:db8::1" &&
                  RelayCandidate.canonicalAddress("127.0.0.1", allowLoopback: false) == nil &&
                  RelayCandidate.canonicalAddress("::1", allowLoopback: true) == "::1", "Candidate addresses were not canonicalized")
        let port = NWEndpoint.Port(rawValue: 54321)!
        let loopbackEndpoints: [NWEndpoint] = [
            .hostPort(host: .ipv4(IPv4Address("127.0.0.1")!), port: port),
            .hostPort(host: .ipv4(IPv4Address("127.0.0.1%lo0") ?? IPv4Address("127.0.0.1")!), port: port),
            .hostPort(host: .ipv6(IPv6Address("::1")!), port: port),
            .hostPort(host: .ipv6(IPv6Address("::ffff:127.0.0.1")!), port: port),
            .hostPort(host: .name("127.0.0.1%lo0", nil), port: port),
            .hostPort(host: .name("::ffff:127.0.0.1%lo0", nil), port: port),
        ]
        for endpoint in loopbackEndpoints {
            try check(RelayHostRegistration.loopbackPort(of: endpoint) == 54321,
                      "Loopback endpoint \(endpoint) did not extract port 54321")
        }
        let nonLoopbackEndpoints: [NWEndpoint] = [
            .hostPort(host: .ipv4(IPv4Address("192.168.1.10")!), port: port),
            .hostPort(host: .ipv6(IPv6Address("::ffff:192.168.1.10")!), port: port),
            .hostPort(host: .ipv6(IPv6Address("2001:db8::1")!), port: port),
            .hostPort(host: .name("192.168.1.10%en0", nil), port: port),
        ]
        for endpoint in nonLoopbackEndpoints {
            try check(RelayHostRegistration.loopbackPort(of: endpoint) == nil,
                      "Non-loopback endpoint \(endpoint) matched as loopback")
        }
        try check(!RelayPeerLocalCandidates.isUsableInterface(name: "utun4", ipv4: Data([198, 18, 0, 1])) &&
                  !RelayPeerLocalCandidates.isUsableInterface(name: "utun5", ipv4: Data([198, 19, 255, 1])) &&
                  !RelayPeerLocalCandidates.isUsableInterface(name: "awdl0", ipv4: Data([192, 168, 1, 5])) &&
                  !RelayPeerLocalCandidates.isUsableInterface(name: "llw0", ipv4: Data([192, 168, 1, 6])) &&
                  RelayPeerLocalCandidates.isUsableInterface(name: "en0", ipv4: Data([192, 168, 1, 5])) &&
                  RelayPeerLocalCandidates.isUsableInterface(name: "utun3", ipv4: Data([100, 64, 1, 2])),
                  "Local interface filtering did not reject Fake-IP/AWDL or preserve LAN/VPN interfaces")
        try check(RelayPeerLocalCandidates.interfacePriority(name: "en0", address: "192.168.1.5", preferred: "192.168.1.5", tunnel: false) == 0 &&
                  RelayPeerLocalCandidates.interfacePriority(name: "en1", address: "192.168.2.5", preferred: "192.168.1.5", tunnel: false) == 1 &&
                  RelayPeerLocalCandidates.interfacePriority(name: "bridge0", address: "192.168.3.1", preferred: "192.168.1.5", tunnel: false) == 2 &&
                  RelayPeerLocalCandidates.interfacePriority(name: "utun3", address: "100.64.1.2", preferred: "192.168.1.5", tunnel: true) == 3,
                  "Local interface priority ordering was wrong")
        let v6Addr = RelayPeerAddress(host: "2001:db8::1", port: 28443)
        let v4Addr = RelayPeerAddress(host: "203.0.113.10", port: 28443)
        try check(RelayPeerAddress.selectResolved([v6Addr, v4Addr], isRoutable: { _ in true }) == v4Addr,
                  "Dual-stack resolution did not prefer routable IPv4 for NAT mapping compatibility")
        try check(RelayPeerAddress.selectResolved([v4Addr, v6Addr], isRoutable: { $0 == v6Addr }) == v6Addr,
                  "Resolution did not fall back to routable IPv6 when IPv4 is unreachable")
    }
    run("Physical IPv4 survives dual-stack candidate limits and a tunnel default route") {
        let tunnel = "100.64.1.2"
        try check(RelayPeerLocalCandidates.interfacePriority(name: "utun3", address: tunnel, preferred: tunnel, tunnel: true) == 3,
                  "A preferred tunnel received physical-interface priority")
        let interfaces: [RelayPeerLocalCandidates.InterfaceAddress] = [
            .init(name: "utun3", address: tunnel, tunnel: true),
            .init(name: "bridge0", address: "192.168.3.1", tunnel: false),
            .init(name: "en0", address: "192.168.1.5", tunnel: false),
            .init(name: "en1", address: "10.0.0.2", tunnel: false),
            .init(name: "en1", address: "172.16.0.2", tunnel: false),
            .init(name: "en0", address: "2001:db8::1", tunnel: false),
            .init(name: "en1", address: "2001:db8::2", tunnel: false),
            .init(name: "en1", address: "2001:db8::3", tunnel: false),
            .init(name: "en1", address: "2001:db8::4", tunnel: false)
        ]
        let mainPort: UInt16 = 5000
        let ports: [String: UInt16] = ["en0": 5001, "en1": 5002, "utun3": 5999]
        func gather(_ interfaces: [RelayPeerLocalCandidates.InterfaceAddress], limit: Int = RelayCandidate.maximumLocal) -> [RelayCandidate] {
            RelayPeerLocalCandidates.gather(port: mainPort, interfacePorts: ports, limit: limit, interfaces: interfaces,
                                            routedIPv4: tunnel, preferredV6: "2001:db8::2")
        }
        let local = gather(interfaces)
        try check(local.map(\.address) == ["192.168.1.5", "10.0.0.2", "2001:db8::2", "2001:db8::1"] &&
                  local.map(\.port) == [5001, 5002, 5002, 5001], "IPv6 or the tunnel displaced physical IPv4 or its bound port")
        let extended = gather(interfaces, limit: RelayCandidate.maximumPeer)
        try check(Array(extended.prefix(RelayCandidate.maximumLocal)) == local &&
                  extended.dropFirst(local.count).map(\.address) == local.map(\.address) &&
                  extended.dropFirst(local.count).allSatisfy({ $0.port == mainPort }),
                  "Extended exchange omitted the unbound fallback ports")
        let onlyIPv4 = gather(interfaces.filter { IPv4Address($0.address) != nil })
        try check(onlyIPv4.count == 4 && onlyIPv4.allSatisfy { $0.address != tunnel }, "Available IPv4 slots went unused or to the tunnel")
        let onlyIPv6 = gather(interfaces.filter { IPv6Address($0.address) != nil })
        try check(onlyIPv6.count == 4 && onlyIPv6[0].address == "2001:db8::2", "IPv6-only interfaces were artificially limited")
        try check(gather(interfaces.filter(\.tunnel)).first?.port == mainPort, "A tunnel used an interface-bound port")
    }
    run("Direct-path packets are authenticated, path-bound and never replayed") {
        let lease = Data(repeating: 9, count: 16)
        let viewer = try RelayPeerAgent(side: 0, leaseID: lease, secret: Data(repeating: 1, count: 32), mode: .automatic)
        let host = try RelayPeerAgent(side: 1, leaseID: lease, secret: Data(repeating: 1, count: 32), mode: .automatic)
        let outsider = try RelayPeerAgent(side: 1, leaseID: lease, secret: Data(repeating: 2, count: 32), mode: .automatic)
        let target = RelayPeerAddress(host: "203.0.113.5", port: 4000), source = RelayPeerAddress(host: "198.51.100.5", port: 5000)
        let actions = viewer.updateCandidates([RelayCandidate(kind: .srflx, address: target.host, port: target.port)], now: 0)
        guard let probe = actions.compactMap({ action -> Data? in if case .send(let data, target) = action { return data }; return nil }).first,
              let attempt = actions.compactMap({ action -> Data? in if case .sendViaRelay(let data) = action { return data }; return nil }).first else {
            throw CheckFailure("Viewer did not punch and ask the host to punch")
        }
        try check(probe.count == RelayPeerAgent.overhead + 8 && RelayPeerAgent.isPeerPacket(probe), "Direct check packet changed shape")
        let answered = host.receive(probe, from: source, now: 0.01).actions
        try check(answered.contains { if case .send(_, source) = $0 { return true }; return false }, "Host did not answer a valid check")
        try check(host.receive(probe, from: source, now: 0.02).actions.isEmpty, "A replayed check was answered")
        try check(host.receive(attempt, from: source, now: 0.02).actions.isEmpty, "A relay-stream packet was accepted from the direct path")
        try check(outsider.receive(probe, from: source, now: 0.01).actions.isEmpty, "A packet authenticated under another session key")
        for index in [0, 4, 5, 13, 20, 31, 40, probe.count - 1] {
            var damaged = probe; damaged[index] ^= 1
            let fresh = try RelayPeerAgent(side: 1, leaseID: lease, secret: Data(repeating: 1, count: 32), mode: .automatic)
            try check(fresh.receive(damaged, from: source, now: 0).actions.isEmpty, "Modified direct packet byte \(index) authenticated")
        }
        try check(host.sealData(Data([23, 1])) == nil, "Host sent video directly before any nomination")
        try check(answered.count == 1 && (1...110).allSatisfy { step in
            host.tick(now: 0.01 + Double(step) * 0.05).isEmpty
        }, "One authenticated packet started a probe round toward an unverified source")
        let silent = try RelayPeerAgent(side: 1, leaseID: lease, secret: Data(repeating: 1, count: 32), mode: .off)
        try check(silent.receive(probe, from: source, now: 0).actions.isEmpty, "A host with assistance off answered a direct check")

        let routeHost = try RelayPeerAgent(side: 1, leaseID: lease, secret: Data(repeating: 1, count: 32), mode: .on)
        var acceptedSources: [RelayPeerAddress] = []
        let remember: (RelayPeerAddress) -> Void = { acceptedSources.append($0) }
        _ = routeHost.receive(attempt, from: source, now: 0, onAuthenticatedSource: remember)
        _ = outsider.receive(probe, from: source, now: 0, onAuthenticatedSource: remember)
        _ = routeHost.receive(probe, from: source, now: 0, onAuthenticatedSource: remember)
        _ = routeHost.receive(probe, from: source, now: 0.01, onAuthenticatedSource: remember)
        try check(acceptedSources == [source], "Unauthenticated, wrong-path or replayed packets selected an ingress socket")
    }
    run("Mixed public and interface targets share the existing probe budget without starving LAN") {
        let local = (1...5).map { RelayCandidate(kind: .host, address: "192.168.1.\($0)", port: 5000) }
        let v4 = RelayCandidate(kind: .srflx, address: "203.0.113.1", port: 41555)
        let v6 = RelayCandidate(kind: .host, address: "2001:db8::1", port: 5000)
        func schedule(_ candidates: [RelayCandidate], side: UInt8) throws -> [(Int, String)] {
            let agent = try RelayPeerAgent(side: side, leaseID: Data(count: 16), secret: Data(count: 32), mode: .automatic)
            var result: [(Int, String)] = []
            for step in 0...99 {
                let actions = step == 0 ? agent.updateCandidates(candidates, now: 0) : agent.tick(now: Double(step) * 0.05)
                for case .send(_, let address) in actions { result.append((step, address.host)) }
            }
            return result
        }
        for side: UInt8 in [0, 1] {
            let mixed = try schedule(local + [v4], side: side)
            let baseline = try schedule(local + [.init(kind: .host, address: "100.70.1.2", port: 5000)], side: side)
            try check(mixed.map { $0.0 } == baseline.map { $0.0 }, "Mixed targets changed the send schedule")
            let publicSlots = mixed.filter { $0.1 == v4.address }.map { $0.0 }
            try check(publicSlots.count * 2 >= mixed.count && zip(publicSlots, publicSlots.dropFirst()).allSatisfy { $1 - $0 >= 2 },
                      "Public mapping lost its share or was probed too quickly")
            let dual = try schedule(local + [v4, v6], side: side)
            for address in [v4, v6] {
                try check(dual.filter { $0.1 == address.address }.count >= 18, "A public family was starved")
            }
            for address in local {
                try check(mixed.prefix(12).contains { $0.1 == address.address } && dual.prefix(12).contains { $0.1 == address.address },
                          "LAN target was starved")
            }
        }
    }
    run("A first signalling list matching a learned mapping starts the viewer exactly once") {
        let net = try SimulatedPeerNetwork(viewerNAT: .fullCone, hostNAT: .fullCone)
        let viewer = net.mapping(net.viewer, toward: net.relay), host = net.mapping(net.host, toward: net.relay)
        let target = [RelayCandidate(kind: .srflx, address: host.host, port: host.port)]
        net.perform(net.host.agent.updateCandidates([.init(kind: .srflx, address: viewer.host, port: viewer.port)], now: 0), by: net.host)
        net.run(for: 0.2)
        try check(net.viewer.agent.state == .relay, "Authenticated source started a round before signalling")
        net.perform(net.viewer.agent.updateCandidates(target, now: net.now), by: net.viewer)
        try check(net.viewer.agent.updateCandidates(target, now: net.now).isEmpty, "Repeated list reset a round")
        net.run(for: 1)
        try check(net.bothDirect && net.viewer.states.filter { $0 == .checking }.count == 1, "Prelearned mapping blocked nomination")
    }
    run("Port-restricted NATs on both sides punch through and move video off the relay") {
        let network = try SimulatedPeerNetwork(viewerNAT: .portRestricted, hostNAT: .portRestricted)
        network.announce(); network.run(for: 2)
        try check(network.bothDirect && network.viewer.agent.state == .direct(.srflx), "Simultaneous punching did not establish: \(network.viewer.states)")
        try check(network.viewer.states.first == .checking, "Viewer did not report its checking phase first")
        let direct = network.viewer.agent.directRoundTrip ?? 1, relay = network.viewer.agent.relayRoundTrip ?? 0
        try check(direct < 0.06 && relay > 0.1, "Round trips were not measured on their own paths: \(direct) \(relay)")
        try check(network.sendVideo(Data([23, 254, 253, 1])), "Nominated host did not route video directly")
        network.run(for: 0.1)
        try check(network.viewer.delivered == [Data([23, 254, 253, 1])], "Direct video payload was not delivered unchanged")
    }
    run("A symmetric NAT facing a port-restricted NAT stays on the relay and backs off") {
        let network = try SimulatedPeerNetwork(viewerNAT: .symmetric, hostNAT: .portRestricted)
        network.announce(); network.run(for: 6)
        try check(network.viewer.agent.state == .unreachable && network.viewer.agent.selected == nil && network.host.agent.selected == nil,
                  "Unpunchable NATs were reported as direct: \(network.viewer.states)")
        try check(!network.sendVideo(Data([23])), "Unreachable path still carried video")
        network.run(for: 25)
        try check(network.viewer.states.filter { $0 == .checking }.count == 1, "Retry did not wait for the 30-second backoff")
        network.run(for: 5)
        try check(network.viewer.states.filter { $0 == .checking }.count == 2, "Backoff never retried")
    }
    run("Peer probe diagnostics separate missing authorization and candidates from actual attempts") {
        let queue = DispatchQueue(label: "checks.relay-peer-status")
        var timing = RelayPeerAgent.Timing()
        timing.attempt = 0.1
        let pipe = try RelayAssistedPipe(endpoint: RelayEndpoint(address: "tls://127.0.0.1:9"), id: Data(repeating: 3, count: 16),
            key: Data(repeating: 5, count: 32), side: 0, mode: .automatic, queue: queue,
            counter: RelayPeerTrafficCounter(), serverAssistSupported: false, timing: timing)
        defer { queue.sync { pipe.close() } }
        let history = Box([RelayPeerProbeSummary]())
        let ready = DispatchSemaphore(value: 0), waited = DispatchSemaphore(value: 0)
        pipe.onProbeSummary = { summary in
            history.update { $0.append(summary) }
            if summary.reason == .noCandidates { waited.signal() }
        }
        pipe.onReady = { ready.signal() }
        queue.sync { pipe.start() }
        try check(ready.wait(timeout: .now() + 2) == .success, "Pipe did not start")
        queue.sync {
            pipe.setMode(.off)
            pipe.enableAssist(secret: Data(repeating: 7, count: 32))
            pipe.setPeerControlSupported(false)
            pipe.setMode(.on)
            pipe.setPeerControlSupported(true)
        }
        try check(waited.wait(timeout: .now() + 2) == .success, "Missing quiet no-candidate status")
        let summaries = history.read()
        try check(summaries.map(\.reason) == [.waitingForAuthorization, .disabled, .notNegotiated, .notStarted, .noCandidates] &&
                  summaries.allSatisfy { $0.peerTrace == 1326419176 && $0.statusOnly && $0.checksIssued == 0 },
                  "Gate status counted as a failed round or lost lease correlation")
    }
    run("An unconfirmed nomination can use one other verified route without a new round") {
        let network = try SimulatedPeerNetwork(viewerNAT: .fullCone, hostNAT: .fullCone)
        network.sameLAN = true
        network.blockFirstNominationTarget = true
        network.announce()
        network.run(for: 1)
        try check(!network.bothDirect && network.nominationTargets.count == 1, "The first nomination did not get its full window")
        network.run(for: 1.6)
        try check(network.bothDirect && network.nominationTargets.count == 2 &&
                  network.viewer.agent.selected == network.nominationTargets.last &&
                  network.viewer.states.filter { $0 == .checking }.count == 1, "No direct path via the second verified address")
        try check(network.sendVideo(Data([7])), "No host return path after nomination retry")
        network.run(for: 0.1)
        try check(network.viewer.delivered.last == Data([7]), "Video missed the second path")
    }
    run("Peer probe diagnostics distinguish one-way checks and missing nomination acknowledgement") {
        let oneWay = try SimulatedPeerNetwork(viewerNAT: .fullCone, hostNAT: .fullCone)
        oneWay.dropViewerToHost = true
        oneWay.announce()
        oneWay.run(for: 7)
        try check(oneWay.viewer.agent.lastProbeSummary?.reason == .incomingChecksOnly, "No direct reply despite incoming checks")
        let noAck = try SimulatedPeerNetwork(viewerNAT: .portRestricted, hostNAT: .portRestricted)
        noAck.dropNominationAck = true
        noAck.announce()
        noAck.run(for: 3)
        try check(noAck.viewer.agent.lastProbeSummary?.reason == .nominationUnconfirmed, "A missing final acknowledgement was counted as no reply")
    }
    run("Probe summaries distinguish unreturned checks, relay replies and nomination per round") {
        let net = try SimulatedPeerNetwork(viewerNAT: .portRestricted, hostNAT: .portRestricted)
        net.blackhole = true
        net.announce(includeInterfaceCandidates: true, includeIPv6Mapping: true)
        net.run(for: 10)
        guard let failed = net.viewer.agent.lastProbeSummary, let host = net.host.agent.lastProbeSummary else {
            throw CheckFailure("Missing completed probe summaries")
        }
        try check(failed.reason == .noReply && failed.outcome == .unreachable && host.outcome == .relay && failed.observedIPv4 == 1 &&
                  failed.observedIPv6 == 1 && failed.targets == 3 && failed.checksIssued > 0 && host.checksIssued > 0 &&
                  failed.checksReceived == 0 && failed.directReplies == 0 && failed.relayReplies > 0 && !failed.nomination,
                  "A blocked peer was mistaken for a successful handshake")
        try check(failed.remoteMapping == .stable && failed.remotePortStep == nil && failed.predictedTargets == 0 &&
                  failed.targetsIPv6 == 1 && failed.checksReceivedIPv6 == 0 && failed.checksFromUnlistedSources == 0 &&
                  failed.directRepliesIPv6 == 0, "A single stable mapping was not summarised as such")
        net.blackhole = false
        net.run(for: 27)
        guard let good = net.viewer.agent.lastProbeSummary else { throw CheckFailure("Missing recovered probe summary") }
        try check(net.bothDirect && good.reason == .direct && good.directReplies > 0 && good.nomination && good.checksIssued < failed.checksIssued,
                  "Counters leaked across attempts or missed the acknowledgement")
        try check(good.directRepliesIPv6 == 0 && good.checksFromUnlistedSources == 0, "An IPv4 srflx reply was attributed to another class")
    }
    run("Probe summaries classify the peer's observed mappings and count checks from unlisted sources") {
        let stepped = try SimulatedPeerNetwork(viewerNAT: .portRestricted, hostNAT: .linearSymmetric(step: 4))
        stepped.blackhole = true
        stepped.announce(includeInterfaceCandidates: false, includeProbe: true)
        stepped.run(for: 6)
        guard let linear = stepped.viewer.agent.lastProbeSummary else { throw CheckFailure("Missing stepped summary") }
        try check(linear.remoteMapping == .steppedPorts && linear.remotePortStep == 4 && linear.predictedTargets == 4 &&
                  linear.observedIPv4 == 2 && linear.targets == 6 && linear.targetsIPv6 == 0,
                  "A stepped mapping lost its class, step or predicted targets: \(linear)")

        func summary(_ candidates: [RelayCandidate]) throws -> RelayPeerProbeSummary {
            let agent = try RelayPeerAgent(side: 0, leaseID: Data(count: 16), secret: Data(count: 32), mode: .automatic)
            _ = agent.updateCandidates(candidates, now: 0)
            _ = agent.tick(now: 6)
            guard let summary = agent.lastProbeSummary else { throw CheckFailure("Missing crafted summary") }
            return summary
        }
        func srflx(_ host: String, _ port: UInt16) -> RelayCandidate { RelayCandidate(kind: .srflx, address: host, port: port) }
        let backwards = try summary([srflx("203.0.113.1", 41_000), srflx("203.0.113.1", 40_000)])
        try check(backwards.remoteMapping == .irregular && backwards.remotePortStep == -1000, "A backwards port step was not irregular")
        let far = try summary([srflx("203.0.113.1", 1_100), srflx("203.0.113.1", 60_000)])
        try check(far.remoteMapping == .irregular && far.remotePortStep == 4096, "A distant port step was not clamped")
        let pooled = try summary([srflx("203.0.113.1", 41_000), srflx("203.0.113.2", 41_000)])
        try check(pooled.remoteMapping == .irregular && pooled.remotePortStep == nil, "Two public addresses reported a port step")
        let hostOnly = try summary([RelayCandidate(kind: .host, address: "192.168.1.9", port: 50_000),
                                    RelayCandidate(kind: .host, address: "2001:db8::9", port: 50_000)])
        try check(hostOnly.remoteMapping == .unobserved && hostOnly.remotePortStep == nil && hostOnly.targetsIPv6 == 1,
                  "Interface candidates were mistaken for observed mappings")

        let learned = try SimulatedPeerNetwork(viewerNAT: .fullCone, hostNAT: .symmetric)
        learned.announce(includeInterfaceCandidates: false)
        learned.run(for: 2)
        guard let viewer = learned.viewer.agent.lastProbeSummary else { throw CheckFailure("Missing learned summary") }
        try check(learned.bothDirect && viewer.outcome == .direct(.prflx) && viewer.checksReceived > 0 &&
                  viewer.checksFromUnlistedSources > 0 && viewer.checksReceivedIPv6 == 0,
                  "Checks from a symmetric peer's new mapping were not counted as unlisted: \(viewer)")
    }
    run("Mapping refresh is limited to retries on either endpoint, never an established path") {
        for failure in [RelayPeerPathState.unreachable, .relay] {
            var policy = RelayMappingRefresh()
            try check(!policy.observe(.checking, now: 0) && !policy.observe(failure, now: 5), "First round requested an extra observation")
            try check(policy.observe(.checking, now: 35), "Retry skipped mapping refresh")
            _ = policy.observe(failure, now: 40)
            try check(!policy.observe(.checking, now: 44), "Frequent candidate changes caused a refresh loop")
            _ = policy.observe(.direct(.srflx), now: 45)
            try check(!policy.observe(.checking, now: 80), "Confirmed path triggered another refresh")
            _ = policy.observe(.relayFaster, now: 81)
            try check(!policy.observe(.checking, now: 150), "RTT preference counted as reachability failure")
        }
    }
    run("Retry accepts a changed auxiliary mapping without extending the deadline or resetting backoff") {
        let agent = try RelayPeerAgent(side: 0, leaseID: Data(count: 16), secret: Data(count: 32), mode: .automatic)
        let primary = RelayCandidate(kind: .srflx, address: "203.0.113.1", port: 41555)
        _ = agent.updateCandidates([primary], now: 0)
        _ = agent.tick(now: 5)
        _ = agent.tick(now: 35)
        for step in 1...4 {
            let refreshed = RelayCandidate(kind: .srflx, address: primary.address, port: primary.port + UInt16(step))
            try check(agent.updateCandidates([primary, refreshed], now: 35 + Double(step)).isEmpty, "Refresh restarted the attempt")
        }
        _ = agent.tick(now: 40)
        try check(agent.state == .unreachable && agent.tick(now: 99).isEmpty, "Refresh changed the retry budget")
        _ = agent.tick(now: 100)
        try check(agent.state == .checking, "Second backoff no longer expires")
    }
    run("A retry can use a new observed mapping while keeping the relay lease") {
        let network = try SimulatedPeerNetwork(viewerNAT: .portRestricted, hostNAT: .portRestricted)
        network.blackhole = true
        network.announce(includeInterfaceCandidates: false)
        network.run(for: 34.9)
        network.host.mappings.removeAll()
        network.host.permissions.removeAll()
        network.blackhole = false
        network.run(for: 0.3)
        network.announce(includeInterfaceCandidates: false, includeProbe: true)
        network.run(for: 1)
        try check(network.bothDirect && network.viewer.states.filter { $0 == .checking }.count == 2, "New observation did not recover the retry")
        try check(network.sendVideo(Data([23, 4])), "Recovered path did not accept video")
        network.run(for: 0.1)
        try check(network.viewer.delivered == [Data([23, 4])], "Recovered payload changed")
    }
    run("Two observed mappings predict the linear symmetric NAT port and carry direct video") {
        for step: UInt16 in [1, 2, 4] {
            let network = try SimulatedPeerNetwork(viewerNAT: .portRestricted, hostNAT: .linearSymmetric(step: Int(step)))
            network.announce(includeInterfaceCandidates: false, includeProbe: true)
            network.run(for: 2)
            let predicted = RelayPeerAddress(host: network.host.publicIP, port: 30_000 + 2 * step)
            try check(network.bothDirect && network.viewer.agent.state == .direct(.srflx) && network.host.agent.state == .direct(.srflx)
                      && network.viewer.agent.selected == predicted, "The predicted step \(step) did not nominate an srflx path: \(network.viewer.states)")
            let video = Data([23, 254, 253, UInt8(step)])
            try check(network.sendVideo(video), "The nominated host did not send video directly")
            network.run(for: 0.1)
            try check(network.viewer.delivered == [video], "Predicted mapping did not carry the video payload unchanged")
        }
    }
    run("Both endpoint-dependent mappings get a simultaneous first check within the existing prediction budget") {
        for (viewer, host) in [(1, 1), (4, 4), (16, 16), (-1, 4), (-4, -4), (64, -71), (-100, 101), (128, -128)] {
            let net = try SimulatedPeerNetwork(viewerNAT: .linearSymmetric(step: viewer), hostNAT: .linearSymmetric(step: host))
            net.announce(includeInterfaceCandidates: true, includeProbe: true, includeIPv6Mapping: true)
            net.run(for: 3)
            let video = Data([23, 254, 253])
            try check(net.bothDirect && net.sendVideo(video), "First mapping was consumed too early for \(viewer)/\(host)")
            net.run(for: 0.1)
            try check(net.viewer.delivered == [video], "No direct payload for \(viewer)/\(host)")
            guard let summary = net.viewer.agent.lastProbeSummary else { throw CheckFailure("Missing summary") }
            try check(summary.predictedTargets <= 4 && summary.checksIssued <= 100, "Prediction expanded the send budget")
            if host < 0 || host > NATClassifier.maxLinearStep {
                try check(summary.remoteMapping == .irregular, "A prediction was reported as a proven linear mapping")
            }
        }
    }
    run("An irregular NAT hint stays on a single public host and never wraps or adds prediction slots") {
        let address = "203.0.113.5"
        func checkHint(_ a: UInt16, _ b: UInt16, host: String = "203.0.113.5", expected: UInt16? = nil) throws {
            let pair = [RelayPeerAddress(host: host, port: a), RelayPeerAddress(host: host, port: b)]
            let hints = HolePunchingMatrix.orderedPredictions(observed: pair, type: NATClassifier.classify(mappedAddresses: pair))
            let all = [hints.first].compactMap { $0 } + hints.rest
            try check(hints.first?.port == expected && all.count <= 4 && Set(all).count == all.count &&
                      all.allSatisfy { $0.host == host && $0.port >= 1024 && !pair.contains($0) }, "Invalid hint for \(a), \(b)")
        }
        try checkHint(40_000, 39_900, expected: 39_800)
        try checkHint(40_000, 40_129)
        try checkHint(40_000, 39_871)
        try checkHint(40_000, 39_900, host: "192.168.1.2")
        try checkHint(65_430, 65_530)
        try checkHint(1_150, 1_050)
        let pooled = [RelayPeerAddress(host: address, port: 40_000), RelayPeerAddress(host: "203.0.113.6", port: 40_004)]
        let hints = HolePunchingMatrix.orderedPredictions(observed: pooled, type: .randomSymmetric)
        try check(hints.first == nil && hints.rest.isEmpty, "Guessed across different public addresses")
    }
    run("Observed IPv6 mappings do not disrupt IPv4 NAT port prediction") {
        let viewer = try RelayPeerAgent(side: 0, leaseID: Data(count: 16), secret: Data(count: 32), mode: .on)
        let v4 = RelayPeerAddress(host: "198.51.100.11", port: 40_000)
        let v6 = RelayPeerAddress(host: "2001:db8::1", port: 40_000)
        let candidates = [v4, v6].map { RelayCandidate(kind: .srflx, address: $0.host, port: $0.port) }
        let actions = viewer.updateCandidates(candidates, now: 0) +
            (1...20).flatMap { viewer.tick(now: Double($0) * 0.05) }
        let targets = actions.compactMap { action -> RelayPeerAddress? in
            if case .send(_, let destination) = action { return destination }
            return nil
        }
        try check(Set(targets) == Set([v4, v6]), "One IPv4 and one IPv6 mapping incorrectly triggered port scanning")

        let network = try SimulatedPeerNetwork(viewerNAT: .portRestricted, hostNAT: .linearSymmetric(step: 4))
        network.announce(includeInterfaceCandidates: false, includeProbe: true, includeIPv6Mapping: true)
        network.run(for: 2)
        let predicted = RelayPeerAddress(host: network.host.publicIP, port: 30_008)
        try check(network.bothDirect && network.viewer.agent.selected == predicted,
                  "A mixed IPv4/IPv6 observation suppressed successful IPv4 prediction: \(network.viewer.states)")
    }
    run("A symmetric NAT reaches a full-cone host through a learned peer-reflexive address") {
        let network = try SimulatedPeerNetwork(viewerNAT: .symmetric, hostNAT: .fullCone)
        network.announce(); network.run(for: 2)
        try check(network.bothDirect && network.host.agent.state == .direct(.prflx), "Peer-reflexive path was not learned: \(network.host.states)")
        try check(network.sendVideo(Data([23, 7])), "Host could not use the learned mapping")
        network.run(for: 0.1)
        try check(network.viewer.delivered == [Data([23, 7])], "Learned mapping did not deliver video")
    }
    run("A proved NAT remapping can replace an old peer-reflexive candidate at capacity") {
        let network = try SimulatedPeerNetwork(viewerNAT: .symmetric, hostNAT: .fullCone, mode: .on)
        network.announce()
        let hostAddress = network.mapping(network.host, toward: network.relay)
        for _ in 0..<25 {
            network.run(for: 2)
            let current = network.mapping(network.viewer, toward: hostAddress)
            try check(network.bothDirect && network.host.agent.selected == current,
                      "The host could not nominate the viewer's newly verified NAT mapping")
            network.perform(network.viewer.agent.setMode(.off, now: network.now), by: network.viewer)
            network.run(for: 0.2)
            network.viewer.mappings.removeValue(forKey: hostAddress.description)
            network.perform(network.viewer.agent.setMode(.on, now: network.now), by: network.viewer)
        }
    }
    run("A late check acknowledgement cannot restart punching after either side withdraws") {
        for hostWithdraws in [false, true] {
            let network = try SimulatedPeerNetwork(viewerNAT: .fullCone, hostNAT: .fullCone, mode: .on)
            network.relayLatency = 0.01
            network.directLatency = 0.1
            network.announce()
            network.run(for: 0.12) // Both checks arrived; their direct replies are still in flight.
            let side = hostWithdraws ? network.host : network.viewer
            network.perform(side.agent.setMode(.off, now: network.now), by: side)
            network.run(for: 0.05)
            try check(network.host.agent.state == .relay, "Withdrawal did not stop host checks")
            let stateCount = network.host.states.count
            network.run(for: 0.5)
            try check(network.host.agent.state == .relay && network.host.states.count == stateCount,
                      "An outstanding acknowledgement restarted host probes after withdrawal")
        }
    }
    run("Macs behind one public address meet on their LAN addresses") {
        let network = try SimulatedPeerNetwork(viewerNAT: .portRestricted, hostNAT: .portRestricted, sharedPublicIP: true)
        network.sameLAN = true; network.directLatency = 0.002
        network.announce(); network.run(for: 2)
        try check(network.bothDirect && network.viewer.agent.state == .direct(.host), "LAN candidate was not chosen: \(network.viewer.states)")
    }
    run("Automatic mode nominates a fast RFC1918 LAN path alongside an even faster relay") {
        for latency in [0.002, 0.020] {
            let network = try SimulatedPeerNetwork(viewerNAT: .portRestricted, hostNAT: .portRestricted, sharedPublicIP: true)
            network.clockStep = 1
            network.sameLAN = true
            network.directLatency = latency
            network.relayLatency = 0.001
            network.announce(); network.run(for: 2)
            try check(network.bothDirect && network.viewer.agent.state == .direct(.host),
                      "Automatic mode declined LAN latency \(latency): \(network.viewer.states)")
        }
    }
    run("Automatic mode keeps a faster relay while On uses any working direct path") {
        let automatic = try SimulatedPeerNetwork(viewerNAT: .portRestricted, hostNAT: .portRestricted)
        automatic.directLatency = 0.15; automatic.relayLatency = 0.03
        automatic.announce(); automatic.run(for: 3)
        try check(automatic.viewer.agent.state == .relayFaster && automatic.viewer.agent.lastProbeSummary?.reason == .relayFaster && !automatic.bothDirect, "A slower direct path replaced a faster relay")
        let forced = try SimulatedPeerNetwork(viewerNAT: .portRestricted, hostNAT: .portRestricted, mode: .on)
        forced.directLatency = 0.15; forced.relayLatency = 0.03
        forced.announce(); forced.run(for: 3)
        try check(forced.bothDirect, "On mode refused a working direct path: \(forced.viewer.states)")
    }
    run("Automatic mode returns to the relay when the direct path degrades") {
        let network = try SimulatedPeerNetwork(viewerNAT: .portRestricted, hostNAT: .portRestricted)
        network.announce(); network.run(for: 2)
        try check(network.bothDirect, "Direct path did not establish")
        network.directLatency = 0.2
        network.run(for: 4)
        try check(network.bothDirect, "One slow sample abandoned the direct path immediately")
        network.run(for: 4)
        try check(network.viewer.agent.state == .relayFaster && network.host.agent.selected == nil && !network.sendVideo(Data([23])),
                  "A persistently slower direct path kept carrying video: \(network.viewer.states)")

        let mediaLossNet = try SimulatedPeerNetwork(viewerNAT: .portRestricted, hostNAT: .portRestricted)
        mediaLossNet.announce(); mediaLossNet.run(for: 6)
        try check(mediaLossNet.bothDirect, "Direct path did not establish before media loss test")
        for _ in 0..<12 {
            mediaLossNet.viewer.agent.observeMediaLoss(0.10, now: mediaLossNet.now)
            mediaLossNet.run(for: 0.5)
        }
        try check(mediaLossNet.viewer.agent.state == .relayFaster && mediaLossNet.host.agent.selected == nil,
                  "Sustained video fragment loss on P2P did not fall back to clean relay: \(mediaLossNet.viewer.states)")
    }
    run("Simultaneous path renewal leaves the relay probe last on the shared socket") {
        let network = try SimulatedPeerNetwork(viewerNAT: .portRestricted, hostNAT: .portRestricted, mode: .on)
        network.announce(); network.run(for: 2)
        let viewer = network.viewer.agent, host = network.host.agent
        guard network.bothDirect, let (packet, _) = host.sealData(Data([1])) else { throw CheckFailure("Missing direct path") }
        // Let the previous relay evidence expire while direct data still arrives.
        let now = network.now + 4
        _ = viewer.receive(packet, from: viewer.selected, now: now)
        let actions = viewer.tick(now: now)
        try check(actions.contains {
            if case .send(let data, _) = $0 { return data[5] == RelayPeerAgent.Kind.nominate.rawValue }
            return false
        }, "The direct nomination was skipped")
        // Model a UDP mapping that only returns the last destination's reply in a burst.
        guard case .sendViaRelay(let probe) = actions.last,
              case .sendViaRelay(let reply) = host.receive(probe, from: nil, now: now + 0.01).actions.first
        else { throw CheckFailure("Direct maintenance displaced the relay check") }
        _ = viewer.receive(reply, from: nil, now: now + 0.02)
        try check(!viewer.directMediaFailed(now: now + 0.03).isEmpty, "No live relay available for recovery")
    }
    run("A failed direct frame chain releases both endpoints to warm UDP before TCP") {
        for mode in [RelayPeerAssistMode.automatic, .on] {
            let network = try SimulatedPeerNetwork(viewerNAT: .portRestricted, hostNAT: .portRestricted, mode: mode)
            network.announce(); network.run(for: 3)
            try check(network.bothDirect, "Missing direct path")
            try check(network.host.agent.directMediaFailed(now: network.now).isEmpty, "Host overrode the viewer")
            network.dropViewerToHost = true
            var missing = false
            let release = network.viewer.agent.directMediaFailed(now: network.now) { missing = true }
            try check(!missing, "A successful relay trial reported a missing probe reply")
            try check(release.count == 4, "Expected both releases, the optional probe offer and a path update")
            network.perform(release, by: network.viewer)
            network.run(for: 0.2)
            try check(network.viewer.agent.state == .relay && network.host.agent.selected == nil, "Host kept sending on P2P")
            try check(network.viewer.agent.directMediaFailed(now: network.now).isEmpty, "Repeated UDP rescue")
            network.dropViewerToHost = false
            network.announce(includeInterfaceCandidates: false)
            network.run(for: 55)
            try check(network.viewer.agent.state == .relay, "Refreshed candidates bypassed the relay hold")
            network.run(for: 8)
            try check(network.bothDirect, "Direct checks never resumed after the hold")
            try check(network.largeReplies > 0, "Promoted a recovered path without verifying media-size datagrams")
        }
    }
    run("Failed video-size checks never displace a working relay and back off until recovery") {
        let network = try SimulatedPeerNetwork(viewerNAT: .portRestricted, hostNAT: .portRestricted)
        network.announce(); network.run(for: 3)
        try check(network.bothDirect && network.largeChecks == 0, "Added a probe to initial punching")
        network.dropLargeReplies = true
        network.perform(network.viewer.agent.directMediaFailed(now: network.now), by: network.viewer)
        network.run(for: 63)
        let round = network.viewer.agent.lastProbeSummary
        try check(network.viewer.agent.state == .relay && network.host.agent.selected == nil, "Failed validation hijacked video")
        try check((round?.directReplies ?? 0) > 0 && round?.reason == .videoProbeFailed && round?.nomination == false,
                  "Small checks incorrectly authorized a nomination")
        try check((1...4).contains(network.largeReplies) && (1...4).contains(network.largeChecks), "Datagram checks expected 1 to 4, saw \(network.largeChecks) requests and \(network.largeReplies) replies")
        network.dropLargeReplies = false
        network.run(for: 65)
        try check(network.viewer.agent.state == .relay, "Retried the same failed video path every minute")
        network.run(for: 57)
        try check(network.bothDirect && network.sendVideo(Data([8, 9])), "A verified path could not recover")
    }
    run("A network refresh after losing direct video must still verify the new path") {
        let network = try SimulatedPeerNetwork(viewerNAT: .portRestricted, hostNAT: .portRestricted)
        network.announce(); network.run(for: 3)
        network.dropLargeReplies = true
        network.perform(network.viewer.agent.directMediaFailed(now: network.now), by: network.viewer)
        network.run(for: 1)
        network.perform(network.viewer.agent.networkChanged(now: network.now), by: network.viewer)
        network.run(for: 4)
        try check(network.largeReplies > 0 && network.viewer.agent.state == .relay && network.host.agent.selected == nil,
                  "A path update bypassed the negotiated video check")
        network.dropLargeReplies = false
        network.perform(network.viewer.agent.networkChanged(now: network.now), by: network.viewer)
        network.run(for: 4)
        try check(network.bothDirect, "Refused a recovered new network after valid video checks")
    }
    run("Losing the optional probe offer preserves legacy nominations and network changes reset video backoff") {
        let network = try SimulatedPeerNetwork(viewerNAT: .portRestricted, hostNAT: .portRestricted)
        network.legacyProbePeer = true
        network.announce(); network.run(for: 3)
        network.perform(network.viewer.agent.directMediaFailed(now: network.now), by: network.viewer)
        network.run(for: 64)
        try check(network.bothDirect && network.largeChecks == 0, "Sent an unnegotiated probe")
        network.perform(network.viewer.agent.directMediaFailed(now: network.now), by: network.viewer)
        network.run(for: 64)
        try check(network.viewer.agent.state == .relay, "Repeated legacy outages did not extend the relay hold")
        network.perform(network.viewer.agent.networkChanged(now: network.now), by: network.viewer)
        network.run(for: 4)
        try check(network.bothDirect, "Network change did not give a new path a chance")
    }
    run("Automatic selection never abandons working P2P based on a stale relay reply") {
        let network = try SimulatedPeerNetwork(viewerNAT: .portRestricted, hostNAT: .portRestricted)
        network.announce(); network.run(for: 2)
        try check(network.bothDirect, "Direct path did not establish")
        network.dropNextRelayPackets = 100
        network.directLatency = 0.16
        network.run(for: 9)
        var missing = 0
        let host = network.host.agent.directMediaFailed(now: network.now) { missing += 1 }
        try check(host.isEmpty && missing == 0, "The host made a viewer-only recovery decision")
        let release = network.viewer.agent.directMediaFailed(now: network.now) { missing += 1 }
        try check(release.isEmpty && missing == 1 && RelayPeerProbeReason.relayReplyMissing.rawValue == 16,
                  "A stale relay must be reported without trying to switch to it")
        try check(network.bothDirect && network.sendVideo(Data([4])), "Expired relay RTT retired a working direct path")
        network.dropNextRelayPackets = 0
        network.run(for: 8)
        try check(network.viewer.agent.state == .relayFaster && network.host.agent.selected == nil,
                  "Current faster relay samples did not restart the sustained comparison")
    }
    run("A dead direct path falls back to the warm relay within a second and retries later") {
        let network = try SimulatedPeerNetwork(viewerNAT: .portRestricted, hostNAT: .portRestricted)
        network.announce(); network.run(for: 2)
        try check(network.bothDirect, "Direct path did not establish")
        network.blackhole = true
        network.run(for: 1.0)
        try check(network.viewer.agent.selected == nil && network.host.agent.selected == nil && !network.sendVideo(Data([23])),
                  "A blackholed direct path still carried video after a second")
        try check(network.viewer.agent.state == .unreachable && network.host.agent.state == .relay, "Fallback was not reported")
        network.blackhole = false
        network.run(for: 20)
        try check(!network.bothDirect, "Retry ignored the 30-second backoff")
        network.run(for: 12)
        try check(network.bothDirect, "The direct path never returned after the network recovered: \(network.viewer.states)")
    }
    run("A host that timed out alone returns to the direct path the viewer still reports") {
        let network = try SimulatedPeerNetwork(viewerNAT: .portRestricted, hostNAT: .portRestricted)
        network.announce(); network.run(for: 2)
        try check(network.bothDirect, "Direct path did not establish")
        // Video keeps the viewer's path alive while its own packets are lost.
        network.dropViewerToHost = true
        for _ in 0..<10 { _ = network.sendVideo(Data([23])); network.run(for: 0.1) }
        try check(network.host.agent.selected == nil, "The host kept a path it heard nothing on")
        network.dropViewerToHost = false
        for _ in 0..<20 { _ = network.sendVideo(Data([23])); network.run(for: 0.1) }
        try check(network.bothDirect && network.sendVideo(Data([23])),
                  "The viewer reported a direct path while the host sent video through the relay: \(network.viewer.agent.state) \(network.host.agent.state)")
        network.run(for: 10)
        try check(network.bothDirect, "Old keepalive losses retired a recovered path: \(network.viewer.states)")
    }
    run("Automatic selection returns to the relay on recurring direct probe loss") {
        let network = try SimulatedPeerNetwork(viewerNAT: .portRestricted, hostNAT: .portRestricted)
        network.announce(); network.run(for: 2)
        try check(network.bothDirect, "Direct path did not establish")
        for _ in 0..<12 {
            network.dropViewerToHost = true
            network.run(for: 0.3)
            network.dropViewerToHost = false
            network.run(for: 0.7)
        }
        try check(network.viewer.agent.state == .relayFaster && network.host.agent.selected == nil,
                  "Recurring probe loss was ignored: \(network.viewer.states)")
    }
    run("Dual-stack relay matches observed IPv6 ports separately from interface candidates") {
        let target = RelayPeerAddress(host: "2001:db8::4", port: 3021)
        let observed = RelayCandidate(kind: .srflx, address: target.host, port: target.port)
        let interface = RelayCandidate(kind: .host, address: target.host, port: 4012)
        try check(RelayAssistedPipe.isObservedIPv6Target(target, candidates: [interface, observed]), "Lost IPv6 observation")
        let other = RelayPeerAddress(host: target.host, port: interface.port)
        try check(!RelayAssistedPipe.isObservedIPv6Target(other, candidates: [observed, interface]), "Host and observed ports were conflated")
        try check(!RelayAssistedPipe.isObservedIPv6Target(target, candidates: []), "An unknown target overrode interface routing")
    }
    run("Dual-stack relay observes the alternate family only after a verified primary reply") {
        let queue = DispatchQueue(label: "checks.relay-dual-stack")
        let node = try RelayPeerSocket(queue: queue), auxiliary = try RelayPeerSocket(queue: queue)
        let id = Data(repeating: 3, count: 16), key = Data(repeating: 5, count: 32)
        let endpoint = try RelayEndpoint(address: "tls://localhost:\(node.port)")
        let addresses = RelayPeerAddress.resolve(host: endpoint.host, port: node.port)
        guard addresses.contains(where: { $0.host == "::1" }), addresses.contains(where: { $0.host == "127.0.0.1" }) else { return }
        let pipe = try RelayAssistedPipe(endpoint: endpoint, id: id, key: key, side: 0, mode: .automatic, queue: queue,
                                         counter: RelayPeerTrafficCounter(), probePort: auxiliary.port, interfaceCandidates: false)
        defer { queue.sync { pipe.close(); node.close(); auxiliary.close() } }
        let registered = DispatchSemaphore(value: 0), alternate = DispatchSemaphore(value: 0)
        let first = Box<RelayPeerAddress?>(nil)
        node.onPacket = { data, address in
            guard let packet = try? RelayDatagram.decode(data, key: key), packet.payload.isEmpty else { return }
            if let primary = first.read() {
                if address.port == primary.port, address.host != primary.host { alternate.signal() }
            } else {
                first.update { $0 = address }
                registered.signal()
            }
        }
        queue.sync { pipe.start() }
        try check(registered.wait(timeout: .now() + 2) == .success, "Missing primary binding")
        try check(alternate.wait(timeout: .now() + 0.08) == .timedOut, "The alternate family could win the node binding before primary confirmation")
        guard let destination = first.read() else { throw RelayServiceError.invalid }
        let reply = try RelayDatagram(side: 0, downstream: true, sequence: 1, id: id, payload: Data([42])).encode(key: key)
        try check(queue.sync { node.send(reply, to: destination) } == .sent, "Could not send authenticated downlink")
        try check(alternate.wait(timeout: .now() + 2) == .success, "Alternate mapping did not use the confirmed source port")
    }
    run("A path update without an interface change keeps the LAN sockets and their ports") {
        let queue = DispatchQueue(label: "checks.relay-peer-pipe")
        let pipe = try RelayAssistedPipe(endpoint: RelayEndpoint(address: "tls://127.0.0.1:9"), id: Data(repeating: 3, count: 16),
                                         key: Data(repeating: 5, count: 32), side: 0, mode: .automatic, queue: queue,
                                         counter: RelayPeerTrafficCounter())
        let published = Box([[RelayCandidate]]())
        let ready = DispatchSemaphore(value: 0)
        pipe.onDirectCandidates = { _, candidates in published.update { $0.append(candidates) } }
        pipe.onReady = { ready.signal() }
        queue.sync { pipe.start() }
        try check(ready.wait(timeout: .now() + 5) == .success, "The pipe never opened its relay socket")
        queue.sync { pipe.enableAssist(secret: Data(repeating: 7, count: 32)) }
        let first = published.read()
        try check(first.count == 1 && first[0].contains { $0.kind == .host }, "No interface candidate was published: \(first)")
        let transport = LocalNetworkPath.Transport(NWPathMonitor().currentPath)
        let route = RelayAssistedPipe.MonitoredRoute(transport: transport, preferredInterface: 1, gateways: [])
        let gateway = RelayAssistedPipe.MonitoredRoute(transport: transport, preferredInterface: 1,
                                                       gateways: [.hostPort(host: "192.0.2.1", port: 1)])
        let moved = RelayAssistedPipe.MonitoredRoute(transport: transport, preferredInterface: 2, gateways: gateway.gateways)
        let resets = queue.sync {
            _ = pipe.refreshNetworkPath(route)
            return [route, gateway, gateway, moved, moved].map { pipe.refreshNetworkPath($0) }
        }
        try check(resets == [false, true, false, true, false],
                  "Only a changed gateway or interface should interrupt video retry backoff: \(resets)")
        let after = published.read()
        queue.sync { pipe.close() }
        try check(after.count == 1, "An unchanged network replaced the candidate ports: \(after)")
    }
    run("Turning assistance off returns both Macs to the relay; turning it back on punches again") {
        let network = try SimulatedPeerNetwork(viewerNAT: .portRestricted, hostNAT: .portRestricted)
        network.announce(); network.run(for: 2)
        try check(network.bothDirect, "Direct path did not establish")
        network.perform(network.viewer.agent.setMode(.off, now: network.now), by: network.viewer)
        network.run(for: 0.2)
        try check(network.viewer.agent.state == .relay && network.host.agent.state == .relay && !network.sendVideo(Data([23])),
                  "Off left video on the direct path")
        network.run(for: 5)
        try check(network.viewer.agent.state == .relay, "Off still punched")
        network.perform(network.viewer.agent.setMode(.automatic, now: network.now), by: network.viewer)
        network.run(for: 2)
        try check(network.bothDirect, "Re-enabled assistance did not punch again")
        let refusing = try SimulatedPeerNetwork(viewerNAT: .portRestricted, hostNAT: .portRestricted)
        refusing.announce(); refusing.run(for: 2)
        refusing.perform(refusing.host.agent.setMode(.off, now: refusing.now), by: refusing.host)
        refusing.run(for: 1)
        try check(refusing.viewer.agent.selected == nil && refusing.host.agent.selected == nil, "Host turning assistance off was ignored")
    }
    run("Port-restricted NATs still punch when candidates arrive asynchronously or initial attempt drops") {
        let network = try SimulatedPeerNetwork(viewerNAT: .portRestricted, hostNAT: .portRestricted)
        let viewerMapping = network.mapping(network.viewer, toward: network.relay)
        let hostMapping = network.mapping(network.host, toward: network.relay)
        network.dropNextRelayPackets = 1
        network.perform(network.viewer.agent.updateCandidates([
            RelayCandidate(kind: .srflx, address: hostMapping.host, port: hostMapping.port),
            RelayCandidate(kind: .host, address: network.host.privateAddress.host, port: network.host.privateAddress.port),
        ], now: network.now), by: network.viewer)
        network.run(for: 0.35)
        network.perform(network.host.agent.updateCandidates([
            RelayCandidate(kind: .srflx, address: viewerMapping.host, port: viewerMapping.port),
            RelayCandidate(kind: .host, address: network.viewer.privateAddress.host, port: network.viewer.privateAddress.port),
        ], now: network.now), by: network.host)
        network.run(for: 2.0)
        try check(network.bothDirect && network.viewer.agent.state == .direct(.srflx),
                  "Asynchronous candidates or dropped initial attempt prevented punching: \(network.viewer.states)")
    }
    run("One mapped candidate survives a slow first RTT but yields to a consistently faster relay") {
        for recovers in [true, false] {
            let network = try SimulatedPeerNetwork(viewerNAT: .portRestricted, hostNAT: .portRestricted)
            network.relayLatency = 0.02; network.directLatency = 0.08
            network.announce(includeInterfaceCandidates: false)
            network.run(for: 0.20)
            try check(network.viewer.agent.state == .checking, "One slow direct sample prematurely selected the relay")
            if recovers { network.directLatency = 0.01 }
            network.run(for: 0.8)
            let chosen = recovers ? network.bothDirect : network.viewer.agent.state == .relayFaster
            try check(chosen, "The single candidate did not settle after the sampling grace period")
        }
    }
    run("Automatic mode ignores a single burst-inflated initial direct sample when subsequent checks are fast") {
        let network = try SimulatedPeerNetwork(viewerNAT: .portRestricted, hostNAT: .portRestricted)
        network.relayLatency = 0.03
        network.directLatency = 0.09
        network.announce()
        network.run(for: 0.05)
        network.directLatency = 0.015
        network.run(for: 2.0)
        try check(network.bothDirect && network.viewer.agent.state == .direct(.srflx),
                  "Initial burst jitter falsely rejected direct path: \(network.viewer.states)")
    }
}

func runRelayPeerControlProtocolChecks() {
    run("Desktop peer assist fields are optional and direct candidates have a strict wire shape") {
        let session = UUID()
        let key = Data(repeating: 7, count: 32)
        let lease = Data(repeating: 4, count: 16)
        let host = RelayCandidate(kind: .host, address: "192.168.10.20", port: 5_400)
        for control in [MediaControl(.request), MediaControl(.offer, sessionID: session, token: key, datagramKey: key)] {
            let payload = try control.message().payload
            let legacy = try MediaControl.read(payload)
            let json = try JSONSerialization.jsonObject(with: payload) as? [String: Any]
            try check(legacy.peerAssistV1 == nil && json?["peerAssistV1"] == nil &&
                      json?["peerDatagramID"] == nil && json?["peerCandidates"] == nil,
                      "A legacy request or offer gained peer assist fields")
        }
        let request = try MediaControl.read(MediaControl(.request, peerAssistV1: true).message().payload)
        let offer = try MediaControl.read(MediaControl(.offer, sessionID: session, token: key, datagramKey: key,
                                                      peerAssistV1: true).message().payload)
        try check(request.peerAssistV1 == true && offer.peerAssistV1 == true, "Peer assist capability was lost")
        for candidates in [[], [host], Array(repeating: host, count: RelayCandidate.maximumPeer)] {
            let encoded = try MediaControl(.peerCandidates, sessionID: session, peerDatagramID: lease,
                                           peerCandidates: candidates).message()
            let decoded = try MediaControl.read(encoded.payload)
            try check(decoded.operation == .peerCandidates && decoded.sessionID == session && decoded.peerDatagramID == lease &&
                      decoded.peerCandidates == candidates, "Lease candidates changed in transit")
        }

        let invalidCandidates = [
            RelayCandidate(kind: .srflx, address: "192.168.10.20", port: 5_400),
            RelayCandidate(kind: .prflx, address: "192.168.10.20", port: 5_400),
            RelayCandidate(kind: .host, address: "192.168.10.20", port: 0),
            RelayCandidate(kind: .host, address: "127.0.0.1", port: 5_400),
            RelayCandidate(kind: .host, address: "::ffff:192.168.10.20", port: 5_400),
            RelayCandidate(kind: .host, address: "fe80::1%en0", port: 5_400),
            RelayCandidate(kind: .host, address: "quietdesk.local", port: 5_400),
        ]
        let invalidMessages = invalidCandidates.map {
            MediaControl(.peerCandidates, sessionID: session, peerDatagramID: lease, peerCandidates: [$0])
        } + [
            MediaControl(.peerCandidates, sessionID: session, peerDatagramID: lease,
                         peerCandidates: Array(repeating: host, count: RelayCandidate.maximumPeer + 1)),
            MediaControl(.peerCandidates, sessionID: session, peerDatagramID: Data(count: 15), peerCandidates: []),
            MediaControl(.peerCandidates, peerDatagramID: lease, peerCandidates: []),
            MediaControl(.peerCandidates, sessionID: session, peerDatagramID: lease),
            MediaControl(.peerCandidates, sessionID: session, role: .video, peerDatagramID: lease, peerCandidates: []),
            MediaControl(.peerCandidates, sessionID: session, peerAssistV1: true, peerDatagramID: lease, peerCandidates: []),
            MediaControl(.request, peerDatagramID: lease),
            MediaControl(.request, peerCandidates: []),
            MediaControl(.stats, sessionID: session, encodeMilliseconds: 3, peerAssistV1: true),
        ]
        for value in invalidMessages {
            let payload = try JSONEncoder().encode(value)
            try rejects("Accepted invalid peer assist payload: \(String(decoding: payload, as: UTF8.self))") {
                _ = try MediaControl.read(payload)
            }
        }
    }
}
