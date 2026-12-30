import Foundation
import Network

/// Measures how quickly a relay node accepts a TCP connection, which takes about one network round
/// trip. No TLS handshake or relay credential is involved. Nodes are ranked by the fastest attempt,
/// and every attempt that did not connect adds a penalty, so a fast but lossy node ranks lower.
public enum RelayNodeProbe {
    public static let failurePenaltyMilliseconds = 200.0

    public struct Measurement: Equatable, Sendable {
        /// Fastest connect time in milliseconds, or nil when no attempt connected.
        public let milliseconds: Double?
        public let attempts: Int
        public let failures: Int
        public init(milliseconds: Double?, attempts: Int, failures: Int) {
            self.milliseconds = milliseconds; self.attempts = attempts; self.failures = failures
        }
        /// Lower is better; nil for a node that never connected.
        public var score: Double? { milliseconds.map { $0 + Double(failures) * RelayNodeProbe.failurePenaltyMilliseconds } }
    }

    public static func measure(_ endpoint: RelayEndpoint, attempts: Int = 3, timeout: TimeInterval = 3) async -> Measurement {
        var best: Double?
        var failures = 0
        var made = 0
        for _ in 0..<max(1, attempts) where !Task.isCancelled {
            made += 1
            if let value = await connectTime(endpoint, timeout: timeout) { best = min(best ?? value, value) }
            else { failures += 1 }
        }
        return Measurement(milliseconds: best, attempts: made, failures: failures)
    }

    public enum Presence: Sendable {
        case online, sharedConfiguration, unknown, offline
    }

    public static func prefersAlternative(to primary: Measurement, alternative: Measurement) -> Bool {
        guard primary.attempts == 2, alternative.attempts == 2, alternative.failures == 0,
              let candidate = alternative.score, candidate.isFinite, candidate >= 0 else { return false }
        guard let baseline = primary.score else { return primary.failures == primary.attempts }
        return candidate + 25 < baseline && candidate < baseline * 0.75
    }

    public struct Candidate: Sendable {
        public let endpoint: RelayEndpoint
        public let reason: DiagnosticRoute.SelectionReason
    }

    /// Keeps unproven paths as fallbacks. Only a real circuit can confirm availability and capacity.
    public static func ranked(_ nodes: [RelayEndpoint], by measurements: [RelayEndpoint: Measurement],
                              presence: [RelayEndpoint: Presence] = [:]) -> [Candidate] {
        let scored = nodes.enumerated().map { index, node in
            let availability = presence[node] ?? .unknown
            let measurement = measurements[node]
            let score = measurement?.score
            let tier: Int
            let reason: DiagnosticRoute.SelectionReason
            if availability == .offline || (measurement.map { $0.attempts > 0 } == true && score == nil) {
                tier = 4
                reason = .relayAvailabilityUnconfirmed
            } else if availability == .online {
                tier = 0
                reason = .relayHostOnline
            } else if score != nil {
                tier = 1
                reason = .relayProbeQuality
            } else if availability == .sharedConfiguration {
                tier = 2
                reason = .relaySharedConfiguration
            } else {
                tier = 3
                reason = .configuredOrder
            }
            return (rank: (tier, score ?? .infinity, index), candidate: Candidate(endpoint: node, reason: reason))
        }
        return scored.sorted { $0.rank < $1.rank }.map(\.candidate)
    }

    /// A route-selection request runs at most two probes at a time.
    public static func measure(_ endpoints: [RelayEndpoint], attempts: Int, timeout: TimeInterval) async
        -> [RelayEndpoint: Measurement] {
        await withTaskGroup(of: (RelayEndpoint, Measurement).self) { group in
            var pending = endpoints.makeIterator()
            for _ in 0..<2 {
                guard let endpoint = pending.next() else { break }
                group.addTask { (endpoint, await measure(endpoint, attempts: attempts, timeout: timeout)) }
            }
            var results: [RelayEndpoint: Measurement] = [:]
            for await (endpoint, measurement) in group {
                if measurement.attempts > 0 { results[endpoint] = measurement }
                if !Task.isCancelled, let next = pending.next() {
                    group.addTask { (next, await measure(next, attempts: attempts, timeout: timeout)) }
                }
            }
            return results
        }
    }

    private final class Attempt: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Double?, Never>?
        let connection: NWConnection
        init(_ connection: NWConnection, _ continuation: CheckedContinuation<Double?, Never>) {
            self.connection = connection; self.continuation = continuation
        }
        func finish(_ value: Double?) {
            let pending: CheckedContinuation<Double?, Never>? = lock.withLock {
                defer { continuation = nil }
                return continuation
            }
            guard let pending else { return }
            connection.cancel()
            pending.resume(returning: value)
        }
    }

    static func connectTime(_ endpoint: RelayEndpoint, timeout: TimeInterval) async -> Double? {
        guard let port = NWEndpoint.Port(rawValue: endpoint.port) else { return nil }
        let queue = DispatchQueue(label: "quietdesk.relay-probe")
        let parameters = NWParameters.tcp
        let upstream: NWEndpoint
        do {
            upstream = try OutboundProxyRouting.proxy(.relay)?.endpoint(for: endpoint.host, port: port, using: parameters)
                ?? .hostPort(host: NWEndpoint.Host(endpoint.host), port: port)
        } catch { return nil }
        let connection = NWConnection(to: upstream, using: parameters)
        return await withCheckedContinuation { continuation in
            let attempt = Attempt(connection, continuation)
            let started = DispatchTime.now().uptimeNanoseconds
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: attempt.finish(Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000)
                // Waiting means refused or no route; a probe does not wait for the path to improve.
                case .waiting, .failed, .cancelled: attempt.finish(nil)
                default: break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { attempt.finish(nil) }
        }
    }
}

public enum RelayNodeInspector {
    public typealias Info = (versionStatus: RelayNodeVersionStatus, serverVersion: String?, capabilities: Set<String>, deviceOnline: Bool?)

    public static func inspect(endpoint: RelayEndpoint, accessKey: Data, trustedCertificate: RelayNodeCertificate?,
                               targetDeviceID: UUID?, currentAppVersion: String, timeout: TimeInterval = 4) async -> Result<Info, Error> {
        await inspect(endpoint: endpoint, credential: .accessKey(accessKey), trustedCertificate: trustedCertificate,
                      targetDeviceID: targetDeviceID, currentAppVersion: currentAppVersion, timeout: timeout)
    }

    public static func inspect(endpoint: RelayEndpoint, credential: RelayAccessCredential,
                               trustedCertificate: RelayNodeCertificate? = nil, leafPin: RelayLeafPin? = nil,
                               targetDeviceID: UUID?, currentAppVersion: String, timeout: TimeInterval = 4) async -> Result<Info, Error> {
        do {
            let reply = try await query(endpoint: endpoint, credential: credential, trustedCertificate: trustedCertificate,
                                        leafPin: leafPin, targetDeviceID: targetDeviceID, timeout: timeout)
            if reply.op == .error { return .success((.legacyUnversioned, nil, [], nil)) }
            return .success((RelayNodeVersionStatus.evaluate(serverVersion: reply.serverVersion, currentAppVersion: currentAppVersion),
                             reply.serverVersion, Set(reply.capabilities ?? []), targetDeviceID == nil ? nil : reply.deviceOnline))
        } catch {
            return .failure(error)
        }
    }

    static func query(endpoint: RelayEndpoint, credential: RelayAccessCredential, certificateAuthorities: [Data] = [],
                      trustedCertificate: RelayNodeCertificate?, leafPin: RelayLeafPin?,
                      targetDeviceID: UUID?, timeout: TimeInterval) async throws -> RelayMessage {
        try credential.validateConfiguration()
        guard timeout.isFinite, timeout > 0 else { throw RelayServiceError.invalid }
        let queue = DispatchQueue(label: "quietdesk.relay-inspector")
        let channel = try RelayTLSChannel(endpoint: endpoint, queue: queue, certificateAuthorities: certificateAuthorities,
                                          trustedCertificate: trustedCertificate, leafPin: leafPin)
        defer { channel.close() }
        // Older nodes require a well-formed device ID on info, even when only node metadata is requested.
        let legacyPlaceholder = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
        let deviceID = targetDeviceID ?? (credential.usesTicket ? nil : legacyPlaceholder)
        let request = RelayMessage(.info, deviceID: deviceID)
        let reply: RelayMessage = try await CallbackOperation.run { finish in
            channel.onReady = { [weak channel] in
                channel?.request(request, credential: credential, timeout: timeout, completion: finish)
            }
            channel.onClose = { finish(.failure($0)) }
            channel.start()
            queue.asyncAfter(deadline: .now() + timeout) { finish(.failure(RelayTransportError.timeout)) }
        }
        switch reply.op {
        case .nodeInfo:
            try credential.validateCapabilities(reply)
        case .error where reply.error == .unsupported:
            if credential.usesTicket { throw RelayTransportError.ticketRejected }
        case .error:
            throw reply.error ?? .invalid
        default:
            throw RelayServiceError.invalid
        }
        return reply
    }
}
