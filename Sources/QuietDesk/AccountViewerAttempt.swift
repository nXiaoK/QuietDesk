import Combine
import Foundation
import QuietDeskCore

/// One account destination may reconnect over multiple leases. Keep reusable
/// credentials and the requested relay across retries, and settle each lease once.
@MainActor
final class AccountViewerAttempt {
    let destination: AccountLaunchTarget
    var cache: AccountRouteRunner.Cache?
    private(set) var lease: AccountRouteLease?
    var work: Task<Void, Never>?
    var switching: Task<Void, Never>?
    var selectedRelay: AccountRouteRunner.RelaySelection?
    var restoreRelay: AccountRouteRunner.RelaySelection?
    var relaySwitchAllowed = false
    private var idSwitch = false
    var subscription: AnyCancellable?
    private(set) var startedAt: Date?
    private(set) var trafficBaseline: DiagnosticTrafficBreakdown?
    var finishedTraffic: DiagnosticTrafficBreakdown?
    var lastPathProbe: ContinuousClock.Instant?
    var readingUsage = false
    private(set) var reusedCredential = false
    var requiresProxy = false
    var allowsPublicDirect = true
    var allowsReverseDirect = true
    private(set) var serviceSession: String?
    private var secret: String?
    var label = ""
    private(set) var windowsEndpoint: String?

    // Bind the description to the authenticated lease. The directory may start
    // representing the desktop with its companion service while we are connected.
    static func windowsEndpoint(peer: AccountPeerState?, authenticatedID: UUID, devices: [AccountPeerState],
                                lease: AccountRouteLease) -> String? {
        guard let peer, peer.uuid == authenticatedID, peer.platform.lowercased() == "windows" else { return nil }
        var title = "Windows"
        if peer.windowsUnattended == true {
            title = QuietDeskText.text("Windows 后台服务")
        } else if devices.contains(where: { $0.windowsUnattended == true && $0.representedBy == peer.uuid }) {
            title = QuietDeskText.text("Windows 桌面端")
        }
        if lease.route.usesDirectSocket, lease.reverse == nil, lease.relay == nil, lease.port > 0 {
            title += " · " + QuietDeskText.text("端口") + " " + String(lease.port)
        }
        return title
    }

    private let bridge: any AccountKernelBridge

    init(_ destination: AccountLaunchTarget, secret: String?, bridge: any AccountKernelBridge) {
        self.destination = destination
        self.secret = secret
        self.bridge = bridge
    }

    func takeSecret() -> String? {
        defer { secret = nil }
        return secret
    }

    func switchableNode(in snapshot: AccountStateSnapshot?) -> String? {
        guard destination.matches(snapshot), let snapshot, let cache,
              let relay = lease?.route.relay, relay.deviceID == cache.host.uuid else { return nil }
        if let id = serviceSession {
            guard idSwitch, snapshot.server.features.idRelaySwitch == true, snapshot.server.features.idConnect, snapshot.server.features.platformRelay,
                  snapshot.server.features.clientRouteSwitch == true, snapshot.endedSessions?.contains(id) != true,
                  cache.credential.scope == .desktop, cache.valid || cache.credential.persistent else { return nil }
        } else {
            guard cache.credential.scope == .full, snapshot.allowsRelaySwitch(toDevice: cache.host.uuid) else { return nil }
        }
        return lease?.route.relayChoiceID
    }

    /// Classify before closing the lease. An accepted reverse offer already
    /// proved the credential even when its loopback connection fails.
    struct Disconnect {
        let beforeHello: Bool
        let refreshAccountCredential: Bool
        let failedDialBack: Bool
        let failedPublicDirect: Bool
        let restDialBack: Bool

        init(connected: Bool, helloReceived: Bool, reused: Bool, crossAccount: Bool,
             reverse: Bool, publicDirect: Bool, elapsed: TimeInterval?) {
            beforeHello = !connected && !helloReceived
            // A new same-account exchange can select another route without user input.
            refreshAccountCredential = beforeHello && reused && !crossAccount
            failedDialBack = beforeHello && reverse
            failedPublicDirect = beforeHello && publicDirect
            restDialBack = reverse && (!connected || (elapsed ?? 0) < 60)
        }
    }

    func disconnect(connected: Bool, helloReceived: Bool, onDialBackFailure: (AccountPeerState) -> Void) -> Disconnect {
        let loss = Disconnect(connected: connected, helloReceived: helloReceived, reused: reusedCredential,
                              crossAccount: serviceSession != nil, reverse: lease?.reverse != nil,
                              publicDirect: lease?.route.kind == .publicDirect, elapsed: startedAt.map { Date().timeIntervalSince($0) })
        if loss.restDialBack {
            allowsReverseDirect = false
            if let peer = destination.peer { onDialBackFailure(peer) }
        }
        return loss
    }

    func trafficEndpoint(for resolved: AccountRouteRunner.Resolved) throws -> TrafficEndpoint {
        // A dial-back link ends on loopback. Count bytes against the host that dialled us.
        if let remote = resolved.lease.reverse?.remoteEndpoint,
           let endpoint = try? TrafficEndpoint(remoteEndpoint: remote, listeningPort: resolved.lease.route.port) { return endpoint }
        do { return try TrafficEndpoint(address: resolved.lease.host, port: resolved.lease.port) }
        catch { discard(resolved); throw error }
    }

    /// A resolved route that lost its generation, expired or failed validation
    /// has not yet been adopted. It cannot rely on session teardown for cleanup.
    func discard(_ resolved: AccountRouteRunner.Resolved) {
        resolved.lease.close()
        if let id = resolved.session, id != serviceSession { end(id, result: .failed) }
    }

    func adopt(_ resolved: AccountRouteRunner.Resolved, snapshot: AccountStateSnapshot?, baseline: DiagnosticTrafficBreakdown?) {
        let continuing = serviceSession != nil && serviceSession == resolved.session
        idSwitch = resolved.idSwitch
        lease = resolved.lease
        windowsEndpoint = Self.windowsEndpoint(peer: destination.peer, authenticatedID: resolved.cache.host.uuid,
                                               devices: snapshot?.devices ?? [], lease: resolved.lease)
        requiresProxy = AccountRouteRunner.requiresProxy(resolved.lease.route)
        lastPathProbe = nil
        readingUsage = false
        cache = resolved.cache
        serviceSession = resolved.session
        reusedCredential = resolved.reusedCredential
        if !continuing { startedAt = Date() }
        relaySwitchAllowed = switchableNode(in: snapshot) != nil
        trafficBaseline = baseline
        label = AccountRouteRunner.label(resolved.lease)
    }

    func finish(connected: Bool, current: DiagnosticTrafficBreakdown?, handingOff: Bool = false) {
        work?.cancel()
        work = nil
        if handingOff, serviceSession != nil {
            lease?.close()
            lease = nil
            return
        }
        if let lease, let startedAt {
            if let id = serviceSession {
                end(id, result: connected ? .ok : .failed, seconds: max(0, Int64(Date().timeIntervalSince(startedAt))))
            } else {
                let traffic = SessionTrafficReport.viewer(baseline: trafficBaseline, current: current, finished: finishedTraffic)
                AccountRouteRunner(bridge: bridge).report(target: destination, route: lease.route, startedAt: startedAt,
                                                         success: connected, traffic: traffic)
            }
        }
        lease?.close()
        lease = nil
        windowsEndpoint = nil
        serviceSession = nil
        startedAt = nil
        trafficBaseline = nil
        finishedTraffic = nil
        label = ""
    }

    private func end(_ id: String, result: AccountIDConnection.Result, seconds: Int64 = 0) {
        Task.detached { [bridge] in try? await AccountIDConnection.end(id, result: result, seconds: seconds, through: bridge) }
    }
}
