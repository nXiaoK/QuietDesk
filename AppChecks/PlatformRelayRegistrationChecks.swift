import Foundation
import QuietDeskCore

// Keep ticket requests in flight. No credentials, network or key storage are used.
private actor TicketBridge: AccountKernelBridge {
    private var primary = 0
    private var extras: [String] = []
    private var cancelled = 0

    func request(_ json: Data) async throws -> Data {
        let request = try JSONSerialization.jsonObject(with: json) as? [String: Any]
        switch request?["op"] as? String {
        case "relay.hostTicket":
            primary += 1
        case "relay.extraHostTicket":
            guard let params = request?["params"] as? [String: Any], let node = params["node"] as? String else {
                fatalError("Missing node")
            }
            extras.append(node)
        default:
            fatalError("Unexpected relay operation")
        }
        do { try await Task.sleep(for: .seconds(30)) }
        catch { cancelled += 1; throw error }
        fatalError("Ticket outlived test")
    }

    func expect(_ primary: Int, extras: Int, cancelled: Int) async throws {
        for _ in 0..<200 {
            if self.primary == primary && self.extras.count == extras && self.cancelled == cancelled {
                precondition(Set(self.extras).count == extras, "Duplicate extra ticket")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        fatalError("Unexpected ticket lifecycle: \(self.primary) primary, \(self.extras.count) extra, \(self.cancelled) cancelled")
    }
}

@main
private struct PlatformRelayRegistrationChecks {
    @MainActor
    static func main() async throws {
        let bridge = TicketBridge()
        let owner = UUID(), device = UUID()
        func state(_ epoch: UInt64, account: UUID? = nil, enabled: Bool = true,
                   direct: Bool = true, switching: Bool = true) -> AccountStateSnapshot {
            AccountStateSnapshot(rev: 1, phase: .loggedIn,
                server: .init(url: "https://account.example", features: .init(platformRelay: enabled, clientRouteSwitch: switching)),
                account: .init(id: account ?? owner, username: "test", displayName: "Test"),
                device: .init(uuid: device, name: "Test"), settings: .init(accountDirect: direct),
                relayRequests: ["n0"] + (0..<12).map { "n\($0)" }, relayEpoch: epoch)
        }
        var current: AccountStateSnapshot?
        var controller: PlatformRelayRegistrations? = PlatformRelayRegistrations(
            bridge: bridge, snapshot: { current }, peerAssist: .automatic,
            onPeerPath: { _ in fatalError("Unexpected connection") }, onProbe: { _ in fatalError("Unexpected probe") })
        func update(_ state: AccountStateSnapshot?, _ port: UInt16? = 5908) {
            current = state
            controller?.reconcile(state, port: port)
        }
        update(nil)
        update(state(1, enabled: false))
        update(state(1), nil)
        update(state(1))
        update(state(1, direct: false))
        update(state(1, switching: false))
        try await bridge.expect(1, extras: 0, cancelled: 0)
        update(state(1))
        update(state(1))
        try await bridge.expect(1, extras: 8, cancelled: 0)
        update(state(2))
        try await bridge.expect(2, extras: 8, cancelled: 9)
        update(state(2), 5909)
        try await bridge.expect(3, extras: 8, cancelled: 10)
        update(state(2, account: UUID()), 5909)
        try await bridge.expect(4, extras: 8, cancelled: 11)
        update(nil)
        try await bridge.expect(4, extras: 8, cancelled: 12)
        precondition(controller?.registrations.isEmpty == true)
        update(state(3))
        try await bridge.expect(5, extras: 8, cancelled: 12)
        controller = nil
        try await bridge.expect(5, extras: 8, cancelled: 13)
        print("PASS platform relay ownership, request deduplication, cap, epoch, port, logout and cancellation")
    }
}
