import Foundation
import CryptoKit
import Network

/// Whether relayed UDP video may move onto a hole-punched direct path between the two Macs.
public enum RelayPeerAssistMode: String, Codable, CaseIterable, Sendable {
    case automatic, on, off
    public var title: String {
        switch self { case .automatic: return "自动"; case .on: return "开"; case .off: return "关" }
    }
}

public enum RelayPeerPathState: Equatable, Sendable {
    case relay
    case checking
    case direct(RelayCandidate.Kind)
    /// Automatic mode measured the relay as faster or less lossy than the punched path.
    case relayFaster
    /// No candidate answered or the direct path stopped; video stays on the relay until a later retry.
    case unreachable

    public var isDirect: Bool {
        if case .direct = self { return true }
        return false
    }

    public var diagnosticCode: Int {
        switch self {
        case .relay: return 0
        case .checking: return 1
        case .direct: return 2
        case .relayFaster: return 3
        case .unreachable: return 4
        }
    }
}

/// Only locally observed facts. No reply does not identify the NAT type or
/// imply that the remote device rejected the user's request.
public enum RelayPeerProbeReason: Int, Sendable {
    case notStarted = 1, disabled, waitingForAuthorization, notNegotiated, noCandidates
    case sendFailed, noReply, incomingChecksOnly, noNomination, nominationUnconfirmed
    case direct, relayFaster, localNetworkBlocked, directLost
}

/// Local, numeric observations for one check round. No addresses, ports,
/// device IDs, lease identifiers or packet contents are retained here.
public struct RelayPeerProbeSummary: Equatable, Sendable {
    public fileprivate(set) var outcome: RelayPeerPathState = .relay
    public fileprivate(set) var peerTrace: Int?
    public fileprivate(set) var statusOnly = false
    fileprivate var observation: RelayPeerProbeReason?

    public var reason: RelayPeerProbeReason {
        if let observation { return observation }
        if outcome.isDirect { return .direct }
        if outcome == .relayFaster { return .relayFaster }
        if targets == 0 { return .noCandidates }
        if nomination { return .nominationUnconfirmed }
        if directReplies > 0 { return .noNomination }
        if checksReceived > 0 { return .incomingChecksOnly }
        return checksIssued == 0 ? .notStarted : .noReply
    }

    public fileprivate(set) var targets = 0
    public fileprivate(set) var observedIPv4 = 0
    public fileprivate(set) var observedIPv6 = 0
    public fileprivate(set) var checksIssued = 0
    public fileprivate(set) var checksSent = 0
    public fileprivate(set) var checksReceived = 0
    public fileprivate(set) var directReplies = 0
    public fileprivate(set) var relayReplies = 0
    public fileprivate(set) var nomination = false
    public fileprivate(set) var auxiliaryOffered = false
    public fileprivate(set) var refreshRequested = false
    public fileprivate(set) var remoteMapping = RelayPeerMappingClass.unobserved
    public fileprivate(set) var remotePortStep: Int?
    public fileprivate(set) var predictedTargets = 0
    public fileprivate(set) var targetsIPv6 = 0
    public fileprivate(set) var checksReceivedIPv6 = 0
    public fileprivate(set) var checksFromUnlistedSources = 0
    public fileprivate(set) var directRepliesIPv6 = 0
}

public enum RelayPeerMappingClass: Int, Sendable {
    case unobserved = 0, stable = 1, steppedPorts = 2, irregular = 3
}

public enum RelayPeerPathDiagnostic: Equatable, Sendable {
    case localNetworkBlocked
    case peerAndRelayUnsupported
}

public struct RelayPeerAddress: Hashable, Sendable, CustomStringConvertible {
    public let host: String
    public let port: UInt16
    public init(host: String, port: UInt16) { self.host = host; self.port = port }
    public var description: String { host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)" }

    static func text(v4 bytes: Data) -> String { bytes.map(String.init).joined(separator: ".") }

    static func text(v6 bytes: Data) -> String {
        var address = in6_addr()
        withUnsafeMutableBytes(of: &address) { $0.copyBytes(from: bytes.prefix(16)) }
        var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &address, &text, socklen_t(text.count)) != nil else { return "" }
        return String(cString: text)
    }

    init?(storage: sockaddr_storage) {
        var storage = storage
        switch Int32(storage.ss_family) {
        case AF_INET6:
            let address = withUnsafeBytes(of: &storage) { $0.load(as: sockaddr_in6.self) }
            guard address.sin6_scope_id == 0 else { return nil }
            let bytes = withUnsafeBytes(of: address.sin6_addr) { Data($0) }
            let mapped = bytes.prefix(10).allSatisfy { $0 == 0 } && bytes[10] == 0xff && bytes[11] == 0xff
            host = mapped ? Self.text(v4: Data(bytes.suffix(4))) : Self.text(v6: bytes)
            port = UInt16(bigEndian: address.sin6_port)
        case AF_INET:
            let address = withUnsafeBytes(of: &storage) { $0.load(as: sockaddr_in.self) }
            host = Self.text(v4: withUnsafeBytes(of: address.sin_addr) { Data($0) })
            port = UInt16(bigEndian: address.sin_port)
        default: return nil
        }
    }

    /// Dual-stack sockets reach IPv4 peers through IPv4-mapped IPv6 addresses.
    func withSocketAddress<Result>(_ body: (UnsafePointer<sockaddr>, socklen_t) -> Result) -> Result? {
        var bytes: Data
        if let v4 = IPv4Address(host) { bytes = Data(count: 10) + Data([0xff, 0xff]) + v4.rawValue }
        else if let v6 = IPv6Address(host), v6.interface == nil { bytes = v6.rawValue }
        else { return nil }
        var address = sockaddr_in6()
        address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size); address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_port = port.bigEndian
        withUnsafeMutableBytes(of: &address.sin6_addr) { $0.copyBytes(from: bytes) }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
        }
    }

    public static func isRoutable(_ address: RelayPeerAddress) -> Bool {
        let descriptor = socket(AF_INET6, SOCK_DGRAM, IPPROTO_UDP)
        guard descriptor >= 0 else { return false }
        defer { Darwin.close(descriptor) }
        var zero: Int32 = 0
        _ = setsockopt(descriptor, IPPROTO_IPV6, IPV6_V6ONLY, &zero, socklen_t(MemoryLayout<Int32>.size))
        return address.withSocketAddress { connect(descriptor, $0, $1) == 0 } ?? false
    }

    public static func selectResolved(_ candidates: [RelayPeerAddress], isRoutable: (RelayPeerAddress) -> Bool = Self.isRoutable) -> RelayPeerAddress? {
        guard !candidates.isEmpty else { return nil }
        let v4 = candidates.filter { IPv4Address($0.host) != nil }
        let v6 = candidates.filter { IPv4Address($0.host) == nil }
        if let routableV4 = v4.first(where: isRoutable) { return routableV4 }
        if let routableV6 = v6.first(where: isRoutable) { return routableV6 }
        return v4.first ?? candidates.first
    }

    /// Blocking resolution of the configured node; callers run it off their transport queue.
    static func resolve(host: String, port: UInt16) -> [RelayPeerAddress] {
        if let canonical = RelayCandidate.canonicalAddress(host, allowLoopback: true) { return [RelayPeerAddress(host: canonical, port: port)] }
        var hints = addrinfo(); hints.ai_family = AF_UNSPEC; hints.ai_socktype = SOCK_DGRAM; hints.ai_protocol = IPPROTO_UDP
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &result) == 0, let first = result else { return [] }
        defer { freeaddrinfo(result) }
        var resolvedList: [RelayPeerAddress] = []
        for entry in sequence(first: first, next: { $0.pointee.ai_next }) {
            guard let address = entry.pointee.ai_addr else { continue }
            var storage = sockaddr_storage()
            withUnsafeMutableBytes(of: &storage) { $0.copyMemory(from: UnsafeRawBufferPointer(start: address, count: Int(entry.pointee.ai_addrlen))) }
            if let resolved = RelayPeerAddress(storage: storage),
               let canonical = RelayCandidate.canonicalAddress(resolved.host, allowLoopback: true) {
                let candidate = RelayPeerAddress(host: canonical, port: port)
                if !resolvedList.contains(candidate) { resolvedList.append(candidate) }
            }
        }
        guard let preferred = selectResolved(resolvedList) else { return [] }
        let rest = resolvedList.filter { $0 != preferred }
        let prefersV4 = IPv4Address(preferred.host) != nil
        // Try the other family before additional records in the primary family.
        if let other = rest.first(where: { (IPv4Address($0.host) != nil) != prefersV4 }) {
            return [preferred, other] + rest.filter { $0 != other }
        }
        return [preferred] + rest
    }
}

private extension IPv4Address {
    var isPrivateLAN: Bool {
        let bytes = rawValue
        return bytes[0] == 10 || (bytes[0] == 172 && (16...31).contains(bytes[1])) ||
            (bytes[0] == 192 && bytes[1] == 168)
    }

    var networkWord: UInt32 { rawValue.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) } }
}

public enum NATType: Equatable, Sendable {
    case cone
    case linearSymmetric(step: Int)
    case randomSymmetric
    case blockedOrUnknown
}

public enum NATClassifier {
    public static let maxLinearStep = 16

    /// Observations are ordered from the primary relay endpoint to subsequent probes.
    public static func classify(mappedAddresses: [RelayPeerAddress]) -> NATType {
        let mappings = mappedAddresses.compactMap { address -> RelayPeerAddress? in
            guard address.port > 0, let host = RelayCandidate.canonicalAddress(address.host, allowLoopback: true) else { return nil }
            return RelayPeerAddress(host: host, port: address.port)
        }
        guard let first = mappings.first else { return .blockedOrUnknown }
        guard mappings.allSatisfy({ $0.host == first.host }) else { return .randomSymmetric }
        if mappings.allSatisfy({ $0.port == first.port }) { return .cone }

        let deltas = zip(mappings, mappings.dropFirst()).map { Int($0.1.port) - Int($0.0.port) }
        guard let firstDelta = deltas.first, let minimum = deltas.min(), let maximum = deltas.max(),
              minimum > 0, maximum <= maxLinearStep, maximum - minimum <= 2 else { return .randomSymmetric }
        return .linearSymmetric(step: firstDelta)
    }
}

public enum HolePunchingStrategy: Equatable, Sendable {
    case skipToRelay
    case directPunch
    case singleSidePortPrediction(step: Int)
    case dualLinearPortPrediction(localStep: Int, remoteStep: Int)
    case burstPortScan(window: Int)
}

public enum HolePunchingMatrix {
    // Two observations are a hint, not a NAT classification. At most one
    // existing prediction slot may try the signed delta outside the linear model.
    static let maximumObservedDelta = 128
    public static func strategy(local: NATType, remote: NATType) -> HolePunchingStrategy {
        switch (local, remote) {
        case (.blockedOrUnknown, _), (_, .blockedOrUnknown), (.randomSymmetric, .randomSymmetric):
            return .skipToRelay
        case (.cone, .cone):
            return .directPunch
        case (.cone, .linearSymmetric(let step)), (.linearSymmetric(let step), .cone):
            return .singleSidePortPrediction(step: max(1, step))
        case (.linearSymmetric(let localStep), .linearSymmetric(let remoteStep)):
            return .dualLinearPortPrediction(localStep: max(1, localStep), remoteStep: max(1, remoteStep))
        case (.randomSymmetric, _), (_, .randomSymmetric):
            return .burstPortScan(window: 6)
        }
    }

    public static func predictAddresses(base: RelayPeerAddress, remoteNAT: NATType, maxCount: Int = 4) -> [RelayPeerAddress] {
        guard maxCount > 0, base.port > 0,
              let host = RelayCandidate.canonicalAddress(base.host, allowLoopback: true) else { return [] }
        let port = Int(base.port)
        let ports: [Int]
        switch remoteNAT {
        case .linearSymmetric(let rawStep):
            let step = max(1, min(NATClassifier.maxLinearStep, rawStep))
            let firstOffset = max(1, (1024 - port + step - 1) / step)
            let lastOffset = min(maxCount, (Int(UInt16.max) - port) / step)
            guard firstOffset <= lastOffset else { return [] }
            ports = (firstOffset...lastOffset).map { port + step * $0 }
        case .randomSymmetric:
            ports = [1, -1, 2, -2, 3, -3].map { port + $0 }.filter { (1024...65_535).contains($0) }
        case .cone, .blockedOrUnknown:
            return []
        }
        return ports.prefix(maxCount).map { RelayPeerAddress(host: host, port: UInt16($0)) }
    }

    static func orderedPredictions(observed: [RelayPeerAddress], type: NATType) -> (first: RelayPeerAddress?, rest: [RelayPeerAddress]) {
        guard observed.count >= 2, let first = observed.first, let last = observed.last,
              observed.allSatisfy({ $0.host == first.host && $0.port >= 1024 }) else { return (nil, []) }
        var next = predictAddresses(base: last, remoteNAT: type).filter { !observed.contains($0) }
        if case .linearSymmetric = type, !next.isEmpty { return (next.removeFirst(), next) }
        guard observed.count == 2, !next.isEmpty, RelayPeerAgent.isPublicTarget(last) else { return (nil, next) }
        let delta = Int(last.port) - Int(first.port)
        let predicted = Int(last.port) + delta
        guard delta != 0, abs(delta) <= maximumObservedDelta, (1024...65535).contains(predicted) else { return (nil, next) }
        let hint = RelayPeerAddress(host: last.host, port: UInt16(predicted))
        let remaining = next.count - 1
        return (hint, Array(next.filter { $0 != hint }.prefix(remaining)))
    }
}

public enum TransportPathKind: UInt8, Comparable, CaseIterable, Sendable {
    case p2p = 0
    case udpRelay = 1
    case tlsRelay = 2

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// Quality-based path selection. Latency is in seconds and loss is a fraction from zero to one.
/// Pass missing P2P probe windows as nil; they interrupt a healthy recovery streak.
public struct TransportPathStateMachine: Sendable {
    public static let minimumSamples = 15
    public private(set) var path: TransportPathKind
    public private(set) var manualSwitched = false
    private let downgradeLoss: Double
    private let downgradeLatency: TimeInterval
    private var samples: [(loss: Double, latency: TimeInterval)] = []
    private var healthyP2PSince: TimeInterval?
    private var lastSampleAt: TimeInterval?

    public init(path: TransportPathKind = .p2p, downgradeLoss: Double = 0.10, downgradeLatency: TimeInterval = 0.2) {
        self.path = path
        self.downgradeLoss = downgradeLoss
        self.downgradeLatency = downgradeLatency
    }

    @discardableResult
    public mutating func update(loss: Double, latency: TimeInterval, p2pProbeLoss: Double? = nil,
                                p2pProbeLatency: TimeInterval? = nil, now: TimeInterval) -> TransportPathKind {
        guard !manualSwitched, now.isFinite else { return path }
        if let lastSampleAt, now < lastSampleAt { resetSamples() }
        lastSampleAt = now

        if let next = TransportPathKind(rawValue: path.rawValue + 1),
           (0...1).contains(loss), latency.isFinite, latency >= 0 {
            samples.append((loss, latency))
            if samples.count > Self.minimumSamples { samples.removeFirst() }
            if samples.count == Self.minimumSamples,
               samples.reduce(0, { $0 + ($1.loss - downgradeLoss) }) > 0
                || samples.reduce(0, { $0 + ($1.latency - downgradeLatency) }) > 0 {
                transition(to: next)
                return path
            }
        }

        guard path != .p2p, let p2pProbeLoss, (0..<0.02).contains(p2pProbeLoss),
              let p2pProbeLatency, (0..<0.08).contains(p2pProbeLatency) else {
            healthyP2PSince = nil
            return path
        }
        let since = healthyP2PSince ?? now
        healthyP2PSince = since
        if now - since >= 30 { transition(to: .p2p) }
        return path
    }

    public mutating func switchManually(to path: TransportPathKind) {
        manualSwitched = true
        transition(to: path)
    }

    public mutating func resumeAutomaticSelection() {
        manualSwitched = false
        resetSamples()
    }

    private mutating func transition(to path: TransportPathKind) {
        self.path = path
        resetSamples()
    }

    private mutating func resetSamples() {
        samples.removeAll(keepingCapacity: true)
        healthyP2PSince = nil
        lastSampleAt = nil
    }
}

/// Counts relayed and punched datagram payload bytes by their outer path and direction.
public final class RelayPeerTrafficCounter: @unchecked Sendable {
    public struct DetailedSnapshot: Equatable, Sendable {
        public var relayedSent: UInt64
        public var relayedReceived: UInt64
        public var directSent: UInt64
        public var directReceived: UInt64

        public init(relayedSent: UInt64 = 0, relayedReceived: UInt64 = 0,
                    directSent: UInt64 = 0, directReceived: UInt64 = 0) {
            self.relayedSent = relayedSent
            self.relayedReceived = relayedReceived
            self.directSent = directSent
            self.directReceived = directReceived
        }
    }

    private let lock = NSLock()
    private var totals = DetailedSnapshot()
    private var inProcessRecords: UInt64 = 0
    /// Authenticated media records delivered in memory, excluding link probes.
    public var inProcessReceived: UInt64 { lock.withLock { inProcessRecords } }
    func recordInProcess() { lock.withLock { inProcessRecords &+= 1 } }
    public init() {}
    public var snapshot: (relayed: UInt64, direct: UInt64) {
        let detail = detailedSnapshot
        return (detail.relayedSent &+ detail.relayedReceived, detail.directSent &+ detail.directReceived)
    }
    public var detailedSnapshot: DetailedSnapshot { lock.withLock { totals } }

    func record(relayedSent: Int = 0, relayedReceived: Int = 0, directSent: Int = 0, directReceived: Int = 0) {
        lock.withLock {
            totals.relayedSent &+= UInt64(relayedSent)
            totals.relayedReceived &+= UInt64(relayedReceived)
            totals.directSent &+= UInt64(directSent)
            totals.directReceived &+= UInt64(directReceived)
        }
    }
}

/// Connectivity checks, nomination and failover for one relay UDP lease. The viewer (side 0) decides
/// which path carries video; the host (side 1) follows its nomination. Every packet is authenticated
/// with keys derived from the desktop media session, which the relay node never sees. Inputs and
/// outputs are explicit so the state machine runs unchanged under a simulated network.
public final class RelayPeerAgent {
    public struct Timing: Sendable {
        public var tick: TimeInterval = 0.05
        public var attempt: TimeInterval = 5
        public var grace: TimeInterval = 0.3
        public var relayWait: TimeInterval = 1
        public var nominate: TimeInterval = 1
        public var keepalive: TimeInterval = 0.25
        // Shorter than the media layer's one-second UDP pong limit, so a dead direct path returns to
        // the warm relay lease before media gives up on UDP.
        public var timeout: TimeInterval = 0.8
        public var relayProbe: TimeInterval = 1
        /// How often the viewer repeats its nomination on an established path.
        public var renominate: TimeInterval = 1
        public var checkingRelayProbe: TimeInterval = 0.25
        public var reevaluate: TimeInterval = 60
        public var degradedFor: TimeInterval = 5
        public var retry: [TimeInterval] = [30, 60, 120, 300]
        public var stableReset: TimeInterval = 300
        public init() {}
    }

    public enum Action: Equatable {
        case send(Data, RelayPeerAddress)
        case sendViaRelay(Data)
        case state(RelayPeerPathState)
    }

    enum Kind: UInt8 { case data, check, checkAck, nominate, nominateAck, release, attempt }
    private enum Phase {
        case idle(next: TimeInterval?)
        case checking(started: TimeInterval, firstSuccess: TimeInterval?)
        case nominating(RelayPeerAddress, RelayCandidate.Kind, transaction: UInt64, started: TimeInterval, nextSend: TimeInterval)
        case direct(since: TimeInterval)
        case relayPreferred(until: TimeInterval)
    }
    private struct Remote {
        let address: RelayPeerAddress
        var kind: RelayCandidate.Kind
        var due: TimeInterval
        var sent = 0
        var roundTrip: TimeInterval?
        var lastReply: TimeInterval = -.infinity
    }
    private struct Pending { let target: RelayPeerAddress?; let sent: TimeInterval; let keepalive: Bool }

    static let magic = Data("QDP1".utf8)
    public static let overhead = 64
    public static let maximumPayloadBytes = RelayDatagram.maximumPayloadBytes
    public static func isPeerPacket(_ data: Data) -> Bool { data.starts(with: magic) }

    public static func keys(secret: Data, leaseID: Data) -> (viewer: SymmetricKey, host: SymmetricKey) {
        let material = SymmetricKey(data: secret)
        func derive(_ label: String) -> SymmetricKey {
            HKDF<SHA256>.deriveKey(inputKeyMaterial: material, salt: leaseID,
                                   info: Data("QuietDesk peer path v1 \(label)".utf8), outputByteCount: 32)
        }
        return (derive("viewer"), derive("host"))
    }

    public let side: UInt8
    public private(set) var mode: RelayPeerAssistMode
    public private(set) var state: RelayPeerPathState = .relay
    public private(set) var selected: RelayPeerAddress?
    public private(set) var lastProbeSummary: RelayPeerProbeSummary?
    private var round = RelayPeerProbeSummary()
    private var observedIPv4 = 0
    private var observedIPv6 = 0
    private var remoteMapping = RelayPeerMappingClass.unobserved
    private var remotePortStep: Int?
    private var predictedTargets = 0
    public private(set) var directRoundTrip: TimeInterval?
    public private(set) var relayRoundTrip: TimeInterval?
    public var isSelectedPrivateLAN: Bool {
        guard case .direct(.host) = state, let selected,
              IPv4Address(selected.host)?.isPrivateLAN == true,
              let rtt = directRoundTrip else { return false }
        return rtt <= 0.05
    }
    private let timing: Timing
    private let leaseID: Data
    private let sendKey: SymmetricKey
    private let receiveKey: SymmetricKey
    private let allowLoopback: Bool
    private var phase = Phase.idle(next: nil)
    private var remotes: [Remote] = []
    private static let maximumRemotes = 24
    private var cursor = 0
    private var preferredTargets: [RelayPeerAddress] = []
    private var otherTargets: [RelayPeerAddress] = []
    private var preferredCursor = 0
    private var otherCursor = 0
    private var lastPreferredCheck: TimeInterval = -.infinity
    private var preferPublic = true
    private var pending: [UInt64: Pending] = [:]
    private var failures = 0
    private var hostChecksUntil: TimeInterval = 0
    private var lastDirectReceive: TimeInterval = 0
    private var lastRenominate: TimeInterval = 0
    private var lastDirectCheckReceived: TimeInterval = -.infinity
    private var lastAttemptSent: TimeInterval = -.infinity
    private var lastKeepalive: TimeInterval = 0
    private var lastRelayProbe: TimeInterval = -.infinity
    private var lastRelayReply: TimeInterval = -.infinity
    private var candidatesChanged: TimeInterval = -.infinity
    private var degradedSince: TimeInterval?
    private var mediaLossSample: (loss: Double, at: TimeInterval)?
    private var directSamples: [Bool] = []
    private var relaySamples: [Bool] = []
    private var directSequence: UInt64 = 0
    private var relaySequence: UInt64 = 0
    private var directReplay = RelayReplayWindow()
    private var relayReplay = RelayReplayWindow()

    public init(side: UInt8, leaseID: Data, secret: Data, mode: RelayPeerAssistMode, allowLoopback: Bool = false,
                timing: Timing = Timing()) throws {
        guard side <= 1, leaseID.count == 16, secret.count == 32 else { throw RelayServiceError.invalid }
        let keys = Self.keys(secret: secret, leaseID: leaseID)
        self.side = side; self.leaseID = leaseID; self.mode = mode; self.allowLoopback = allowLoopback; self.timing = timing
        sendKey = side == 0 ? keys.viewer : keys.host
        receiveKey = side == 0 ? keys.host : keys.viewer
    }

    // MARK: Inputs

    public func updateCandidates(_ candidates: [RelayCandidate], now: TimeInterval) -> [Action] {
        var merged: [Remote] = []
        var srflxAddresses: [RelayPeerAddress] = []
        for candidate in candidates.prefix(RelayCandidate.maximumPeer) where candidate.kind != .prflx && candidate.port > 0 {
            guard let host = RelayCandidate.canonicalAddress(candidate.address, allowLoopback: allowLoopback && candidate.kind == .srflx) else { continue }
            let address = RelayPeerAddress(host: host, port: candidate.port)
            if candidate.kind == .srflx, IPv4Address(host) != nil { srflxAddresses.append(address) }
            if !merged.contains(where: { $0.address == address }) { merged.append(Remote(address: address, kind: candidate.kind, due: now)) }
        }
        // Count only unique observations, before any prediction or peer learning.
        observedIPv4 = Set(srflxAddresses).count
        observedIPv6 = merged.filter { $0.kind == .srflx && IPv6Address($0.address.host) != nil }.count
        remoteMapping = .unobserved; remotePortStep = nil; predictedTargets = 0
        if let first = srflxAddresses.first, let latest = srflxAddresses.last {
            let remoteNAT = NATClassifier.classify(mappedAddresses: srflxAddresses)
            switch remoteNAT {
            case .cone: remoteMapping = .stable
            case .linearSymmetric: remoteMapping = .steppedPorts
            case .randomSymmetric: remoteMapping = .irregular
            case .blockedOrUnknown: break
            }
            if srflxAddresses.count >= 2 {
                if srflxAddresses.allSatisfy({ $0.host == first.host }) {
                    remotePortStep = max(-4096, min(4096, Int(latest.port) - Int(first.port)))
                }
                let predictions = HolePunchingMatrix.orderedPredictions(observed: srflxAddresses, type: remoteNAT)
                // With endpoint-dependent mappings, checking another destination first
                // can consume the only port on which the peer is about to reach us.
                if let address = predictions.first, !merged.contains(where: { $0.address == address }) {
                    merged.insert(Remote(address: address, kind: .srflx, due: now), at: 0)
                    predictedTargets += 1
                }
                for address in predictions.rest where merged.count < Self.maximumRemotes && !merged.contains(where: { $0.address == address }) {
                    merged.append(Remote(address: address, kind: .srflx, due: now))
                    predictedTargets += 1
                }
            }
        }
        let hasSignalledTarget = !merged.isEmpty
        for learned in remotes where learned.kind == .prflx && !merged.contains(where: { $0.address == learned.address }) && merged.count < Self.maximumRemotes {
            merged.append(learned)
        }
        let changed = Set(merged.map(\.address)) != Set(remotes.map(\.address))
        if !changed {
            for index in remotes.indices {
                if let current = merged.first(where: { $0.address == remotes[index].address }) {
                    remotes[index].kind = current.kind
                }
            }
            // An authenticated host challenge may have taught us the entire
            // first list before signalling arrived. It still needs nomination.
            if hasSignalledTarget, side == 0, mode != .off, case .idle(next: nil) = phase {
                return startAttempt(now)
            }
            return []
        }
        // Only a replacement list means the peer moved; the first list is the ordinary start.
        if !remotes.isEmpty { candidatesChanged = now }
        // A refreshed mapping can arrive halfway through a retry. Keep its
        // original deadline and preserve results for targets that did not move.
        let previous = remotes
        remotes = merged
        guard mode != .off else { return [] }
        if side == 1 { return beginHostChecks(now, reset: true) }
        if case .direct = phase { return [] }
        if !merged.isEmpty {
            for i in remotes.indices {
                if let known = previous.first(where: { $0.address == remotes[i].address }) {
                    remotes[i].roundTrip = known.roundTrip
                    remotes[i].lastReply = known.lastReply
                    remotes[i].sent = known.sent
                    remotes[i].due = known.due
                }
            }
            if case .checking(let started, let firstSuccess) = phase {
                phase = .checking(started: started, firstSuccess: remotes.contains { $0.roundTrip != nil } ? firstSuccess : nil)
                resetTargetOrder()
                return []
            }
            if case .nominating(let target, _, _, _, _) = phase, remotes.contains(where: { $0.address == target }) {
                return []
            }
        }
        failures = 0
        return startAttempt(now)
    }

    public func setMode(_ newMode: RelayPeerAssistMode, now: TimeInterval) -> [Action] {
        guard newMode != mode else { return [] }
        let previous = mode
        mode = newMode
        degradedSince = nil
        mediaLossSample = nil
        if newMode == .off {
            let actions = releaseNotice()
            pending.removeAll()
            selected = nil; phase = .idle(next: nil); hostChecksUntil = 0
            return actions + setState(.relay)
        }
        if side == 1 {
            return previous == .off && !remotes.isEmpty ? beginHostChecks(now, reset: true) : []
        }
        if previous == .off { failures = 0; return startAttempt(now) }
        if newMode == .on, case .relayPreferred = phase { return startAttempt(now) }
        return []
    }

    /// The local network changed: our node-observed mapping and interface addresses are about to change too.
    public func networkChanged(now: TimeInterval) -> [Action] {
        failures = 0; candidatesChanged = now
        guard side == 0, mode != .off else { return [] }
        resetRelayComparison()
        pending = pending.filter { $0.value.target != nil }
        switch phase {
        case .idle, .relayPreferred: phase = .idle(next: now + 1)
        default: break
        }
        return []
    }

    public func directSendFailed(now: TimeInterval) -> [Action] {
        guard selected != nil else { return [] }
        if side == 1 { selected = nil; phase = .idle(next: nil); return setState(.relay) }
        if case .direct(let since) = phase { return lost(now, since: since) }
        return []
    }

    public func observeMediaLoss(_ loss: Double?, now: TimeInterval) {
        guard side == 0, now.isFinite else { return }
        if case .direct = phase, let loss, loss.isFinite, (0...1).contains(loss) {
            mediaLossSample = (loss, now)
        } else {
            mediaLossSample = nil
        }
    }

    public func sealData(_ payload: Data) -> (Data, RelayPeerAddress)? {
        guard let selected, mode != .off, let packet = seal(.data, payload, viaRelay: false) else { return nil }
        return (packet, selected)
    }

    /// `source` is nil for packets that arrived inside the authenticated relay datagram stream.
    public func receive(_ packet: Data, from sourceAddress: RelayPeerAddress?, now: TimeInterval) -> (payload: Data?, actions: [Action]) {
        receive(packet, from: sourceAddress, now: now, onAuthenticatedSource: nil)
    }

    func receive(_ packet: Data, from sourceAddress: RelayPeerAddress?, now: TimeInterval,
                 onAuthenticatedSource: ((RelayPeerAddress) -> Void)?) -> (payload: Data?, actions: [Action]) {
        let source: RelayPeerAddress?
        if let sourceAddress, sourceAddress != selected {
            guard sourceAddress.port > 0, let host = RelayCandidate.canonicalAddress(sourceAddress.host, allowLoopback: allowLoopback) else { return (nil, []) }
            source = RelayPeerAddress(host: host, port: sourceAddress.port)
        } else { source = sourceAddress }
        guard let (kind, payload) = open(packet, viaRelay: source == nil) else { return (nil, []) }
        if let source {
            onAuthenticatedSource?(source)
            if source == selected { lastDirectReceive = now }
        }
        switch kind {
        case .data:
            return (source == nil ? nil : payload, [])
        case .check:
            guard mode != .off, payload.count == 8 else { return (nil, []) }
            if let source {
                if state == .checking {
                    round.checksReceived += 1
                    if IPv4Address(source.host) == nil { round.checksReceivedIPv6 += 1 }
                    if !remotes.contains(where: { $0.address == source }) { round.checksFromUnlistedSources += 1 }
                }
                lastDirectCheckReceived = now
                if !verified(source), let challenge = newChallenge(to: source, now: now) {
                    return (nil, challenge)
                }
            }
            guard let reply = seal(.checkAck, payload, viaRelay: source == nil) else { return (nil, []) }
            return (nil, [source.map { .send(reply, $0) } ?? .sendViaRelay(reply)])
        case .checkAck:
            guard let id = Self.transaction(payload), let entry = pending.removeValue(forKey: id) else { return (nil, []) }
            let roundTrip = max(0.0005, now - entry.sent)
            guard let target = entry.target else {
                guard source == nil else { return (nil, []) }
                if state == .checking { round.relayReplies += 1 }
                lastRelayReply = now
                relayRoundTrip = Self.smooth(relayRoundTrip, roundTrip); Self.record(&relaySamples, true, limit: 20)
                return (nil, [])
            }
            guard source != nil else { return (nil, []) }
            lastDirectCheckReceived = now
            if state == .checking, !entry.keepalive {
                round.directReplies += 1
                if IPv4Address(target.host) == nil { round.directRepliesIPv6 += 1 }
            }
            if entry.keepalive {
                directRoundTrip = Self.smooth(directRoundTrip, roundTrip); Self.record(&directSamples, true, limit: 40)
                // A symmetric NAT may answer from another mapping; the completed round trip still proves the path.
                if target == selected { lastDirectReceive = now }
            } else if let index = indexForVerifiedRemote(target, now: now) {
                remotes[index].roundTrip = remotes[index].roundTrip.map { min($0, roundTrip) } ?? roundTrip
                remotes[index].lastReply = now
                if case .checking(let started, nil) = phase { phase = .checking(started: started, firstSuccess: now) }
            }
            return (nil, [])
        case .nominate:
            guard side == 1, mode != .off, let source, payload.count == 8 else { return (nil, []) }
            if state == .checking { round.nomination = true }
            if !verified(source) {
                return (nil, newChallenge(to: source, now: now) ?? [])
            }
            var actions: [Action] = []
            if selected != source {
                selected = source; phase = .direct(since: now)
                actions += setState(.direct(remotes.first { $0.address == source }?.kind ?? .prflx))
            }
            lastDirectReceive = now
            if let reply = seal(.nominateAck, payload, viaRelay: false) { actions.append(.send(reply, source)) }
            return (nil, actions)
        case .nominateAck:
            guard side == 0, source != nil, case .nominating(let target, let kind, let id, _, _) = phase,
                  Self.transaction(payload) == id else { return (nil, []) }
            selected = target; phase = .direct(since: now)
            lastDirectReceive = now; lastKeepalive = now; lastRenominate = now; degradedSince = nil; mediaLossSample = nil; directSamples.removeAll()
            directRoundTrip = remotes.first { $0.address == target }?.roundTrip
            return (nil, setState(.direct(kind)))
        case .release:
            if side == 1 {
                pending.removeAll()
                selected = nil; phase = .idle(next: nil); hostChecksUntil = 0
                return (nil, setState(.relay))
            }
            guard selected != nil else { return (nil, []) }
            return (nil, fail(now))
        case .attempt:
            guard side == 1, source == nil, mode != .off else { return (nil, []) }
            return (nil, beginHostChecks(now))
        }
    }

    public func tick(now: TimeInterval) -> [Action] {
        expirePending(now)
        guard mode != .off else { return [] }
        return side == 0 ? viewerTick(now) : hostTick(now)
    }

    // MARK: Viewer

    private func viewerTick(_ now: TimeInterval) -> [Action] {
        switch phase {
        case .idle(let next):
            guard let next, now >= next else { return [] }
            return startAttempt(now)
        case .relayPreferred(let until):
            return now >= until ? startAttempt(now) : []
        case .checking(let started, let firstSuccess):
            var actions = dueCheck(now)
            if firstSuccess == nil, lastDirectCheckReceived < started,
               now - lastAttemptSent >= 0.5, now - started < timing.attempt - 1 {
                lastAttemptSent = now
                if let packet = seal(.attempt, Data(), viaRelay: true) { actions.append(.sendViaRelay(packet)) }
            }
            if now - lastRelayProbe >= timing.checkingRelayProbe { actions += probeRelay(now) }
            if let firstSuccess, let best = remotes.filter({ $0.roundTrip != nil }).min(by: { $0.roundTrip! < $1.roundTrip! }),
               let direct = best.roundTrip {
                let settled = now - firstSuccess >= timing.grace || remotes.allSatisfy { $0.roundTrip != nil }
                let fastLAN = best.kind == .host && IPv4Address(best.address.host)?.isPrivateLAN == true && direct <= 0.05
                let recentRelay = recentRelayRTT(now)
                let relayKnown = fastLAN || recentRelay != nil || mode == .on || now - firstSuccess >= timing.relayWait
                guard settled, relayKnown else { return actions }
                if mode == .automatic, !fastLAN, let relay = recentRelay, Self.slower(direct, than: relay) {
                    // With a single candidate, allSatisfy is true on the first reply. Let later
                    // probes correct startup jitter before committing to the relay retry interval.
                    if remotes.count == 1, now - firstSuccess < timing.grace { return actions }
                    phase = .relayPreferred(until: now + timing.reevaluate)
                    return actions + setState(.relayFaster)
                }
                let id = nextTransaction()
                round.nomination = true
                phase = .nominating(best.address, best.kind, transaction: id, started: now, nextSend: now)
                return actions + viewerTick(now)
            }
            return now - started >= timing.attempt ? actions + fail(now) : actions
        case .nominating(let target, let kind, let id, let started, let nextSend):
            if now - started >= timing.nominate { return fail(now) }
            guard now >= nextSend else { return [] }
            phase = .nominating(target, kind, transaction: id, started: started, nextSend: now + 0.1)
            var payload = Data(); payload.put(id)
            return seal(.nominate, payload, viaRelay: false).map { [.send($0, target)] } ?? []
        case .direct(let since):
            guard let selected else { return fail(now) }
            if now - lastDirectReceive > timing.timeout { return lost(now, since: since) }
            var actions: [Action] = []
            if now - lastKeepalive >= timing.keepalive { lastKeepalive = now; actions += check(selected, now, keepalive: true) }
            if now - lastRelayProbe >= timing.relayProbe { actions += probeRelay(now) }
            // The host drops the path after its own timeout or when our source port moves, and only a
            // nomination makes it send here again. Without one it relays video while we report a direct path.
            if now - lastRenominate >= timing.renominate {
                lastRenominate = now
                var payload = Data(); payload.put(nextTransaction())
                if let packet = seal(.nominate, payload, viaRelay: false) { actions.append(.send(packet, selected)) }
            }
            if mode == .automatic, degraded(now) {
                actions += releaseNotice()
                self.selected = nil; mediaLossSample = nil; phase = .relayPreferred(until: now + timing.reevaluate)
                actions += setState(.relayFaster)
            }
            return actions
        }
    }

    private func startAttempt(_ now: TimeInterval) -> [Action] {
        guard !remotes.isEmpty else { phase = .idle(next: nil); return [] }
        reschedule(now); pending.removeAll(); selected = nil
        resetRelayComparison()
        phase = .checking(started: now, firstSuccess: nil)
        lastAttemptSent = now
        // Ask the host to punch toward us at the same time; one-sided checks cannot open port-restricted NATs.
        var actions = seal(.attempt, Data(), viaRelay: true).map { [Action.sendViaRelay($0)] } ?? []
        actions += setState(.checking)
        return actions + viewerTick(now)
    }

    private func fail(_ now: TimeInterval) -> [Action] {
        selected = nil; mediaLossSample = nil; failures += 1
        phase = .idle(next: now + timing.retry[min(failures - 1, timing.retry.count - 1)])
        return setState(.unreachable)
    }

    private func lost(_ now: TimeInterval, since: TimeInterval) -> [Action] {
        // The host may still receive our keepalives while its video toward us is lost, so tell it explicitly.
        let actions = releaseNotice()
        if now - since >= timing.stableReset { failures = 0 }
        if now - candidatesChanged < 10 {
            selected = nil; mediaLossSample = nil; phase = .idle(next: now + 1)
            return actions + setState(.unreachable)
        }
        return actions + fail(now)
    }

    private func resetRelayComparison() {
        lastRelayReply = -.infinity
        lastRelayProbe = -.infinity
        relayRoundTrip = nil
        relaySamples.removeAll(keepingCapacity: true)
        degradedSince = nil
    }

    private func recentRelayRTT(_ now: TimeInterval) -> TimeInterval? {
        now - lastRelayReply <= 3 * timing.relayProbe ? relayRoundTrip : nil
    }

    private func degraded(_ now: TimeInterval) -> Bool {
        guard let direct = directRoundTrip, let relay = recentRelayRTT(now) else { degradedSince = nil; return false }
        let directLoss = Self.loss(directSamples), relayLoss = Self.loss(relaySamples)
        let probeLossy = directSamples.count >= 10 && relaySamples.count >= 5 && directLoss >= 0.1 && directLoss > relayLoss + 0.05
        let mediaLoss = mediaLossSample.flatMap { now - $0.at <= 3 ? $0.loss : nil } ?? 0
        let mediaLossy = relaySamples.count >= 5 && mediaLoss >= 0.08 && mediaLoss > relayLoss + 0.05
        guard Self.slower(direct, than: relay) || probeLossy || mediaLossy else { degradedSince = nil; return false }
        let since = degradedSince ?? now
        degradedSince = since
        return now - since >= timing.degradedFor
    }

    private func probeRelay(_ now: TimeInterval) -> [Action] {
        lastRelayProbe = now
        return check(nil, now, keepalive: true)
    }

    // MARK: Host

    private func beginHostChecks(_ now: TimeInterval, reset: Bool = false) -> [Action] {
        let alreadyChecking = now < hostChecksUntil
        hostChecksUntil = max(hostChecksUntil, now + timing.attempt)
        if reset || !alreadyChecking {
            reschedule(now)
        }
        return (selected == nil ? setState(.checking) : []) + hostTick(now)
    }

    private func hostTick(_ now: TimeInterval) -> [Action] {
        var actions: [Action] = []
        if selected != nil, now - lastDirectReceive > timing.timeout {
            selected = nil; phase = .idle(next: nil)
            actions += setState(.relay)
        }
        if selected == nil {
            if now < hostChecksUntil { actions += dueCheck(now) }
            else if state == .checking { actions += setState(.relay) }
        }
        return actions
    }

    // MARK: Shared

    private func reschedule(_ now: TimeInterval) {
        for index in remotes.indices { remotes[index].due = now; remotes[index].sent = 0; remotes[index].roundTrip = nil }
        resetTargetOrder()
    }

    private func resetTargetOrder() {
        cursor = 0
        preferredTargets.removeAll(keepingCapacity: true)
        otherTargets.removeAll(keepingCapacity: true)
        for remote in remotes {
            if Self.isPublicTarget(remote.address) { preferredTargets.append(remote.address) }
            else { otherTargets.append(remote.address) }
        }
        preferredCursor = 0; otherCursor = 0
        lastPreferredCheck = -.infinity; preferPublic = true
    }

    fileprivate static func isPublicTarget(_ address: RelayPeerAddress) -> Bool {
        if let v4 = IPv4Address(address.host) {
            let ip = v4.rawValue
            return !v4.isPrivateLAN && !v4.isLoopback && ip[0] != 0 && ip[0] < 224 &&
                !(ip[0] == 100 && (64...127).contains(ip[1])) &&
                !(ip[0] == 198 && (18...19).contains(ip[1]))
        }
        guard let first = IPv6Address(address.host)?.rawValue.first else { return false }
        return first & 0xe0 == 0x20
    }

    // Reuse the original round-robin time slots and packet limits. Until the first
    // verified reply, split slots between public and other addresses when LAN or
    // tunnel candidates would otherwise crowd out a sparse public mapping.
    private func targetForSlot(_ index: Int, now: TimeInterval) -> RelayPeerAddress {
        guard !preferredTargets.isEmpty, preferredTargets.count < otherTargets.count,
              !remotes.contains(where: { $0.roundTrip != nil }) else { return remotes[index].address }
        if preferPublic, now - lastPreferredCheck >= 0.1 - 0.000001 {
            let target = preferredTargets[preferredCursor]
            preferredCursor = (preferredCursor + 1) % preferredTargets.count
            lastPreferredCheck = now; preferPublic = false
            return target
        }
        let target = otherTargets[otherCursor]
        otherCursor = (otherCursor + 1) % otherTargets.count
        preferPublic = true
        return target
    }

    // One check per tick across all candidates keeps punching near 20 packets per second.
    private func dueCheck(_ now: TimeInterval) -> [Action] {
        guard !remotes.isEmpty else { return [] }
        let interval = max(0.1, timing.tick * Double(remotes.count))
        let limit = Int((timing.attempt / interval).rounded(.up))
        for pass in 0..<2 {
            for offset in 0..<remotes.count {
                let index = (cursor + offset) % remotes.count
                guard (pass == 0) == (remotes[index].roundTrip == nil),
                      remotes[index].due <= now, remotes[index].sent < limit else { continue }
                remotes[index].due = now + interval; remotes[index].sent += 1
                cursor = (index + 1) % remotes.count
                return check(targetForSlot(index, now: now), now, keepalive: false)
            }
        }
        return []
    }

    private func check(_ target: RelayPeerAddress?, _ now: TimeInterval, keepalive: Bool) -> [Action] {
        let id = nextTransaction()
        var payload = Data(); payload.put(id)
        guard let packet = seal(.check, payload, viaRelay: target == nil) else { return [] }
        if pending.count >= 128, let oldest = pending.min(by: { $0.value.sent < $1.value.sent }) { pending.removeValue(forKey: oldest.key) }
        if target != nil, !keepalive, state == .checking { round.checksIssued += 1 }
        pending[id] = Pending(target: target, sent: now, keepalive: keepalive)
        return [target.map { .send(packet, $0) } ?? .sendViaRelay(packet)]
    }

    private func expirePending(_ now: TimeInterval) {
        for (id, entry) in pending where now - entry.sent > 1 {
            pending.removeValue(forKey: id)
            guard entry.keepalive else { continue }
            if entry.target == nil { Self.record(&relaySamples, false, limit: 20) } else { Self.record(&directSamples, false, limit: 40) }
        }
    }

    private func verified(_ address: RelayPeerAddress) -> Bool {
        selected == address || remotes.contains { $0.address == address && $0.roundTrip != nil }
    }

    // A new source gets at most one reply per incoming packet. It enters the timed
    // probe schedule only after answering a challenge sent to that address.
    private func newChallenge(to source: RelayPeerAddress, now: TimeInterval) -> [Action]? {
        guard !pending.values.contains(where: { $0.target == source }) else { return nil }
        return check(source, now, keepalive: false)
    }

    private func indexForVerifiedRemote(_ address: RelayPeerAddress, now: TimeInterval) -> Int? {
        if let index = remotes.firstIndex(where: { $0.address == address }) { return index }
        if remotes.count == Self.maximumRemotes {
            let replaceable = remotes.indices.filter { remotes[$0].kind == .prflx && remotes[$0].address != selected }
            guard let oldest = replaceable.min(by: { remotes[$0].lastReply < remotes[$1].lastReply }) else { return nil }
            remotes.remove(at: oldest)
        }
        remotes.append(Remote(address: address, kind: .prflx, due: now))
        return remotes.count - 1
    }

    private func releaseNotice() -> [Action] {
        var actions = seal(.release, Data(), viaRelay: true).map { [Action.sendViaRelay($0)] } ?? []
        if let selected, let packet = seal(.release, Data(), viaRelay: false) { actions.append(.send(packet, selected)) }
        return actions
    }

    private func setState(_ next: RelayPeerPathState) -> [Action] {
        guard next != state else { return [] }
        lastProbeSummary = nil
        if next == .checking {
            round = RelayPeerProbeSummary()
        } else if state == .checking {
            round.outcome = next
            round.targets = remotes.count
            round.targetsIPv6 = remotes.filter { IPv4Address($0.address.host) == nil }.count
            round.predictedTargets = predictedTargets
            round.observedIPv4 = observedIPv4
            round.observedIPv6 = observedIPv6
            round.remoteMapping = remoteMapping
            round.remotePortStep = remotePortStep
            lastProbeSummary = round
        }
        state = next
        return [.state(next)]
    }

    private func nextTransaction() -> UInt64 {
        // A paired peer can observe earlier IDs. Its next challenge must still be unpredictable.
        var id: UInt64
        repeat { id = UInt64.random(in: 1...UInt64.max) } while pending[id] != nil
        return id
    }

    private static func transaction(_ payload: Data) -> UInt64? {
        guard payload.count == 8 else { return nil }
        var reader = ByteReader(payload)
        return try? reader.take()
    }

    private static func slower(_ direct: TimeInterval, than relay: TimeInterval) -> Bool {
        direct > relay + max(0.02, relay * 0.3)
    }

    private static func smooth(_ current: TimeInterval?, _ sample: TimeInterval) -> TimeInterval {
        current.map { $0 * 0.75 + sample * 0.25 } ?? sample
    }

    private static func record(_ samples: inout [Bool], _ value: Bool, limit: Int) {
        samples.append(value)
        if samples.count > limit { samples.removeFirst(samples.count - limit) }
    }

    private static func loss(_ samples: [Bool]) -> Double {
        samples.isEmpty ? 0 : Double(samples.filter { !$0 }.count) / Double(samples.count)
    }

    fileprivate static func isDirectCheck(_ packet: Data) -> Bool {
        packet.count >= overhead && packet[packet.startIndex + 5] == Kind.check.rawValue
    }

    // MARK: Wire format
    // "QDP1", sender side, kind (high bit: carried inside the relay stream), sequence, lease ID,
    // payload length, payload, HMAC-SHA256. The fixed 64-byte overhead matches relay datagrams.

    private func seal(_ kind: Kind, _ payload: Data, viaRelay: Bool) -> Data? {
        guard payload.count <= Self.maximumPayloadBytes else { return nil }
        let sequence: UInt64
        if viaRelay {
            guard relaySequence < .max else { return nil }
            relaySequence += 1; sequence = relaySequence
        } else {
            guard directSequence < .max else { return nil }
            directSequence += 1; sequence = directSequence
        }
        var data = Data(capacity: Self.overhead + payload.count)
        data.append(Self.magic)
        data.append(side); data.append(kind.rawValue | (viaRelay ? 0x80 : 0))
        data.put(sequence); data.append(leaseID); data.put(UInt16(payload.count)); data.append(payload)
        data.append(contentsOf: HMAC<SHA256>.authenticationCode(for: data, using: sendKey))
        return data
    }

    private func open(_ data: Data, viaRelay: Bool) -> (Kind, Data)? {
        guard data.count >= Self.overhead, data.count <= Self.overhead + Self.maximumPayloadBytes, Self.isPeerPacket(data) else { return nil }
        let tagStart = data.endIndex - 32
        let body = data[data.startIndex..<tagStart]
        guard HMAC<SHA256>.isValidAuthenticationCode(data[tagStart...], authenticating: body, using: receiveKey) else { return nil }
        var reader = ByteReader(body)
        guard (try? reader.skip(4)) != nil, let sender: UInt8 = try? reader.take(), let flags: UInt8 = try? reader.take(),
              let sequence: UInt64 = try? reader.take(), let lease = try? reader.bytes(16), let length: UInt16 = try? reader.take(),
              sender == 1 - side, lease == leaseID, Int(length) == reader.remaining, (flags & 0x80 != 0) == viaRelay,
              let kind = Kind(rawValue: flags & 0x7f), let payload = try? reader.bytes(Int(length)) else { return nil }
        let fresh = viaRelay ? relayReplay.accept(sequence) : directReplay.accept(sequence)
        return fresh ? (kind, payload) : nil
    }
}

/// A non-blocking dual-stack UDP socket, optionally scoped to a local interface.
final class RelayPeerSocket {
    enum SendResult {
        case sent, dropped, localNetworkBlocked, failed
        var isFailure: Bool { self == .failed || self == .localNetworkBlocked }
    }
    var onPacket: ((Data, RelayPeerAddress) -> Void)?
    let port: UInt16
    private let descriptor: Int32
    private let source: DispatchSourceRead
    private var buffer = [UInt8](repeating: 0, count: 2048)
    private var closed = false

    private enum InterfaceBindingError: Error { case ipv4OptionUnsupported }

    convenience init(queue: DispatchQueue, boundInterfaceIndex: UInt32? = nil) throws {
        try self.init(queue: queue, boundInterfaceIndex: boundInterfaceIndex, useIPv6BindingOptionOnly: false)
    }

    /// Binds one fixed local port, as a port-forwarded listener needs; fails while another socket holds it.
    convenience init(queue: DispatchQueue, localPort: UInt16) throws {
        try self.init(queue: queue, boundInterfaceIndex: nil, useIPv6BindingOptionOnly: false, localPort: localPort)
    }

    static func bound(to index: UInt32, queue: DispatchQueue) throws -> RelayPeerSocket {
        do {
            return try RelayPeerSocket(queue: queue, boundInterfaceIndex: index)
        } catch InterfaceBindingError.ipv4OptionUnsupported {
            // Darwin's IPv6 option sets the shared PCB interface for IPv6 and mapped IPv4.
            return try RelayPeerSocket(queue: queue, boundInterfaceIndex: index, useIPv6BindingOptionOnly: true)
        }
    }

    private init(queue: DispatchQueue, boundInterfaceIndex: UInt32?, useIPv6BindingOptionOnly: Bool, localPort: UInt16 = 0) throws {
        let descriptor = socket(AF_INET6, SOCK_DGRAM, IPPROTO_UDP)
        guard descriptor >= 0 else { throw RelayTransportError.network }
        func option(_ level: Int32, _ name: Int32, _ value: Int32) -> Bool {
            var value = value
            return setsockopt(descriptor, level, name, &value, socklen_t(MemoryLayout<Int32>.size)) == 0
        }
        var address = sockaddr_in6()
        address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size); address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_addr = in6addr_any
        address.sin6_port = localPort.bigEndian
        var length = socklen_t(MemoryLayout<sockaddr_in6>.size)
        let bound = option(IPPROTO_IPV6, IPV6_V6ONLY, 0) && option(SOL_SOCKET, SO_NOSIGPIPE, 1) &&
            withUnsafeMutablePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(descriptor, $0, length) == 0 && getsockname(descriptor, $0, &length) == 0
                }
            } && fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK) == 0
        guard bound else { Darwin.close(descriptor); throw RelayTransportError.network }
        if let boundInterfaceIndex, boundInterfaceIndex > 0 {
            let index = Int32(bitPattern: boundInterfaceIndex)
            guard option(IPPROTO_IPV6, IPV6_BOUND_IF, index) else {
                Darwin.close(descriptor)
                throw RelayTransportError.network
            }
            if !useIPv6BindingOptionOnly, !option(IPPROTO_IP, IP_BOUND_IF, index) {
                let error = errno
                Darwin.close(descriptor)
                if error == EINVAL { throw InterfaceBindingError.ipv4OptionUnsupported }
                throw RelayTransportError.network
            }
        }
        // Video bursts are much larger than the default UDP buffers; a smaller system limit only means more drops.
        if !option(SOL_SOCKET, SO_RCVBUF, 4 << 20) { _ = option(SOL_SOCKET, SO_RCVBUF, 2 << 20) }
        if !option(SOL_SOCKET, SO_SNDBUF, 4 << 20) { _ = option(SOL_SOCKET, SO_SNDBUF, 2 << 20) }
        // The punched path carries the same interactive video as the relayed one.
        _ = option(SOL_SOCKET, SO_NET_SERVICE_TYPE, NET_SERVICE_TYPE_VI)
        self.descriptor = descriptor
        port = UInt16(bigEndian: address.sin6_port)
        source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [weak self] in self?.drain() }
        source.setCancelHandler { Darwin.close(descriptor) }
        source.resume()
    }

    private func drain() {
        for _ in 0..<256 where !closed {
            var storage = sockaddr_storage()
            var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let count = buffer.withUnsafeMutableBytes { bytes in
                withUnsafeMutablePointer(to: &storage) { pointer in
                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(descriptor, bytes.baseAddress, bytes.count, 0, $0, &length) }
                }
            }
            guard count >= 0 else { return }
            guard let from = RelayPeerAddress(storage: storage) else { continue }
            onPacket?(Data(buffer[0..<count]), from)
        }
    }

    func send(_ data: Data, to destination: RelayPeerAddress) -> SendResult {
        guard !closed else { return .failed }
        var written: Int?
        var error: Int32 = 0
        for attempt in 0..<2 {
            written = data.withUnsafeBytes { bytes in
                destination.withSocketAddress { sendto(descriptor, bytes.baseAddress, bytes.count, 0, $0, $1) }
            }
            guard let current = written else { return .failed }
            if current == data.count { return .sent }
            guard current < 0 else { return .failed }
            error = errno
            if error == EINTR { continue }
            if attempt == 0 && error == ENOBUFS {
                sched_yield()
                continue
            }
            break
        }
        if error == EAGAIN || error == EWOULDBLOCK || error == ENOBUFS { return .dropped }
        if error == EPERM || error == EACCES || error == EHOSTUNREACH,
           IPv4Address(destination.host)?.isPrivateLAN == true { return .localNetworkBlocked }
        return .failed
    }

    func close() {
        guard !closed else { return }
        closed = true; onPacket = nil; source.cancel()
    }

    /// Closes and reports once the descriptor is gone and its port can be bound again.
    func close(then released: @escaping @Sendable () -> Void) {
        guard !closed else { released(); return }
        let descriptor = descriptor
        source.setCancelHandler { Darwin.close(descriptor); released() }
        close()
    }

    deinit { close() }
}

public enum RelayPeerLocalCandidates {
    private static let ignoredPrefixes = ["awdl", "llw", "anpi", "ipsec", "gif", "stf", "xhc", "pktap"]

    struct IPv4Subnet {
        let address: UInt32
        let netmask: UInt32

        func contains(_ destination: IPv4Address) -> Bool {
            (destination.networkWord & netmask) == (address & netmask)
        }
    }

    struct InterfaceAddress {
        let name: String
        let address: String
        let tunnel: Bool
        var ipv4Subnet: IPv4Subnet?
    }

    public static func isUsableInterface(name: String, ipv4 bytes: Data) -> Bool {
        guard bytes.count == 4 else { return false }
        // Exclude proxy TUN Fake-IP benchmark range (198.18.0.0/15) and Class E reserved (240.0.0.0/4).
        if bytes[0] == 198 && (bytes[1] & 0xfe) == 18 { return false }
        if bytes[0] >= 240 { return false }
        let lower = name.lowercased()
        if ignoredPrefixes.contains(where: { lower.hasPrefix($0) }) { return false }
        return true
    }

    public static func isUsableIPv6Interface(name: String, ipv6 bytes: Data) -> Bool {
        guard bytes.count == 16, let first = bytes.first, (first & 0xe0) == 0x20 else { return false }
        let lower = name.lowercased()
        return !lower.hasPrefix("utun") && !ignoredPrefixes.contains(where: { lower.hasPrefix($0) })
    }

    public static func interfacePriority(name: String, address: String, preferred: String?, tunnel: Bool) -> Int {
        if !tunnel && address == preferred { return 0 }
        let lower = name.lowercased()
        if !tunnel && lower.hasPrefix("en") { return 1 }
        if !tunnel { return 2 }
        return 3
    }

    /// Interface addresses another Mac on the same LAN or IPv6 internet can try. Loopback,
    /// link-local and multicast addresses are never reported.
    public static func gather(port: UInt16, interfacePorts: [String: UInt16] = [:],
                              limit: Int = RelayCandidate.maximumLocal) -> [RelayCandidate] {
        gather(port: port, interfacePorts: interfacePorts, limit: limit, interfaces: interfaces())
    }

    static func gather(port: UInt16, interfacePorts: [String: UInt16], limit: Int,
                       interfaces: [InterfaceAddress]) -> [RelayCandidate] {
        guard !interfaces.isEmpty else { return [] }
        return gather(port: port, interfacePorts: interfacePorts, limit: limit, interfaces: interfaces,
                      routedIPv4: routedIPv4(), preferredV6: preferredIPv6())
    }

    static func gather(port: UInt16, interfacePorts: [String: UInt16], limit: Int,
                       interfaces: [InterfaceAddress], routedIPv4: String?, preferredV6: String?) -> [RelayCandidate] {
        guard port > 0, limit > 0 else { return [] }
        let preferredV4 = preferredIPv4(routed: routedIPv4, interfaces: interfaces)
        var seen = Set<String>()
        func ordered(_ list: [InterfaceAddress], preferred: String?) -> [InterfaceAddress] {
            list.enumerated().map { entry in
                (entry.offset, entry.element, interfacePriority(name: entry.element.name, address: entry.element.address,
                                                               preferred: preferred, tunnel: entry.element.tunnel))
            }
            .sorted { ($0.2, $0.0) < ($1.2, $1.0) }
            .map { $0.1 }
            .filter { seen.insert($0.address).inserted }
        }
        let physicalIPv4 = ordered(interfaces.filter { !$0.tunnel && IPv4Address($0.address) != nil }, preferred: preferredV4)
        let globalIPv6 = ordered(interfaces.filter { !$0.tunnel && IPv4Address($0.address) == nil }, preferred: preferredV6)
        let tunnelIPv4 = ordered(interfaces.filter { $0.tunnel && IPv4Address($0.address) != nil }, preferred: nil)
        let orderedAddresses = Array(physicalIPv4.prefix(2)) + Array(globalIPv6.prefix(2)) +
            physicalIPv4.dropFirst(2) + globalIPv6.dropFirst(2) + tunnelIPv4
        let primary = orderedAddresses.map { entry in
            let boundPort = entry.tunnel ? 0 : interfacePorts[entry.name] ?? 0
            return RelayCandidate(kind: .host, address: entry.address, port: boundPort > 0 ? boundPort : port)
        }
        if limit <= RelayCandidate.maximumLocal { return Array(primary.prefix(limit)) }
        // Keep the primary candidates at the front, then advertise their unbound fallback ports.
        let first = primary.prefix(RelayCandidate.maximumLocal)
        let fallback = first.compactMap { candidate in
            candidate.port != port ? RelayCandidate(kind: .host, address: candidate.address, port: port) : nil
        }
        return Array((Array(first) + fallback + primary.dropFirst(first.count)).prefix(limit))
    }

    static func interfaces() -> [InterfaceAddress] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        return sequence(first: first, next: { $0.pointee.ifa_next }).compactMap { pointer in
            let entry = pointer.pointee, flags = Int32(entry.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_LOOPBACK == 0,
                  let namePointer = entry.ifa_name, let address = entry.ifa_addr else { return nil }
            let name = String(cString: namePointer)
            let tunnel = flags & IFF_POINTOPOINT != 0 || name.lowercased().hasPrefix("utun")
            switch Int32(address.pointee.sa_family) {
            case AF_INET:
                let ipv4Address = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                let bytes = withUnsafeBytes(of: ipv4Address) { Data($0) }
                guard isUsableInterface(name: name, ipv4: bytes),
                      let canonical = RelayCandidate.canonicalAddress(RelayPeerAddress.text(v4: bytes), allowLoopback: false) else { return nil }
                var subnet: IPv4Subnet?
                if let mask = entry.ifa_netmask, mask.pointee.sa_family == sa_family_t(AF_INET) {
                    let netmask = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
                    if netmask != 0 { subnet = IPv4Subnet(address: ipv4Address.s_addr, netmask: netmask) }
                }
                return InterfaceAddress(name: name, address: canonical, tunnel: tunnel, ipv4Subnet: subnet)
            case AF_INET6:
                let ipv6Address = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
                let bytes = withUnsafeBytes(of: ipv6Address.sin6_addr) { Data($0) }
                guard !tunnel, ipv6Address.sin6_scope_id == 0, isUsableIPv6Interface(name: name, ipv6: bytes),
                      let canonical = RelayCandidate.canonicalAddress(RelayPeerAddress.text(v6: bytes), allowLoopback: false) else { return nil }
                return InterfaceAddress(name: name, address: canonical, tunnel: false)
            default: return nil
            }
        }
    }

    private static func preferredIPv4(routed: String?, interfaces: [InterfaceAddress]) -> String? {
        let physical = interfaces.filter { !$0.tunnel }
        if let routed, physical.contains(where: { $0.address == routed }) { return routed }
        let privateLAN = physical.filter { IPv4Address($0.address)?.isPrivateLAN == true }
        return (privateLAN.first { $0.name.lowercased().hasPrefix("en") } ?? privateLAN.first)?.address
    }

    private static func routedIPv4() -> String? {
        let descriptor = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard descriptor >= 0 else { return nil }
        defer { Darwin.close(descriptor) }
        var remote = sockaddr_in()
        remote.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        remote.sin_family = sa_family_t(AF_INET)
        remote.sin_port = UInt16(9).bigEndian
        remote.sin_addr.s_addr = inet_addr("192.0.2.1")
        let connected = withUnsafePointer(to: &remote) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        var storage = sockaddr_storage(), length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        guard connected, withUnsafeMutablePointer(to: &storage, {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) == 0 }
        }), let local = RelayPeerAddress(storage: storage) else { return nil }
        return RelayCandidate.canonicalAddress(local.host, allowLoopback: false)
    }

    // connect() on a UDP socket only consults the routing table, so this sends nothing. The chosen
    // source prefers a temporary privacy address over the stable one when the system uses them.
    private static func preferredIPv6() -> String? {
        let descriptor = socket(AF_INET6, SOCK_DGRAM, IPPROTO_UDP)
        guard descriptor >= 0 else { return nil }
        defer { Darwin.close(descriptor) }
        let connected = RelayPeerAddress(host: "2001:db8::1", port: 9).withSocketAddress { connect(descriptor, $0, $1) == 0 } ?? false
        var storage = sockaddr_storage(), length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        guard connected, withUnsafeMutablePointer(to: &storage, {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) == 0 }
        }), let local = RelayPeerAddress(storage: storage), let v6 = IPv6Address(local.host), !v6.isIPv4Mapped,
              v6.rawValue.first.map({ $0 & 0xe0 == 0x20 }) == true else { return nil }
        return RelayCandidate.canonicalAddress(local.host, allowLoopback: false)
    }
}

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
    private var monitorPrimed = false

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
        monitor.pathUpdateHandler = { [weak self] _ in
            guard let self, !self.closed else { return }
            guard self.monitorPrimed else { self.monitorPrimed = true; return }
            self.networkPathChanged()
        }
        self.monitor = monitor; monitor.start(queue: queue)
    }

    func networkPathChanged() {
        guard !closed, mode != .off, let agent else { return }
        mappingRefresh = RelayMappingRefresh()
        // Refresh the node's view of our mapping right away rather than at the next 15-second keepalive.
        sendRelay(Data(), observeMappings: true)
        refreshLocalCandidates(rebuildSockets: true)
        perform(agent.networkChanged(now: SessionClock.now))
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
                } else if var summary = agent?.lastProbeSummary {
                    summary.checksSent = sentChecks
                    summary.auxiliaryOffered = probePort != nil
                    summary.refreshRequested = requestedRefresh
                    summary.peerTrace = peerTrace
                    if mode == .off { summary.observation = .disabled }
                    else if !state.isDirect, state != .relayFaster, summary.directReplies == 0 {
                        if localNetworkBlocked { summary.observation = .localNetworkBlocked }
                        else if sentChecks == 0, summary.checksIssued > 0 { summary.observation = .sendFailed }
                    }
                    onProbeSummary?(summary)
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
        var summary = RelayPeerProbeSummary()
        summary.peerTrace = peerTrace
        summary.statusOnly = true
        summary.observation = reason
        summary.outcome = lastPeerState
        onProbeSummary?(summary)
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
