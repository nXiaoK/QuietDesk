import Foundation
import QuietDeskCore

@main
private struct ConfiguredRelayRegistrationChecks {
    @MainActor
    static func main() async throws {
        let list = ConfiguredRelayRegistrations()
        var serving = true
        var updates = 0
        // Create registrations but never start them. Call the installed callbacks
        // and drain the main queue in order, including callbacks queued before stop.
        func add(_ host: String) throws -> RelayHostRegistration {
            let registration = try RelayHostRegistration(endpoint: RelayEndpoint(address: host),
                credential: .accessKey(Data(count: 32)), deviceID: UUID(), ownerKey: Data(count: 32), localPort: 5908)
            list.add(registration, serving: { serving }) { _, _ in updates += 1 }
            return registration
        }
        func drain() async {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
        let old = try add("first.example")
        precondition(list.statusText(displayName: { $0 }) == "正在连接中继服务…")
        old.onStatus?(.online)
        await drain()
        precondition(list.onlineAddresses == [old.endpoint.address] && updates == 1)
        old.onStatus?(.failed(DeskError.invalid("old")))
        list.stop([old.endpoint])
        let current = try add("first.example")
        let other = try add("second.example")
        old.onPeerPath?(.unreachable)
        old.onPeerPathDiagnostic?(nil)
        old.onServerInfo?("old", [])
        old.onStatus?(.online)
        await drain()
        precondition(list.onlineAddresses.isEmpty && updates == 1, "Received stale registration event")
        current.onStatus?(.online)
        other.onStatus?(.failed(DeskError.invalid("offline")))
        current.onPeerPath?(.relay)
        await drain()
        let text = list.statusText(displayName: { $0 })
        precondition(text.contains("1/2") && text.contains("offline") && updates == 4)
        serving = false
        other.onStatus?(.online)
        await drain()
        precondition(list.onlineAddresses == [current.endpoint.address] && updates == 4)
        list.stop([other.endpoint])
        precondition(list.contains(current.endpoint) && !list.contains(other.endpoint))
        precondition(list.statusText(displayName: { _ in "A" }) == "已在中继登记 · A")
        list.stop()
        precondition(list.registrations.isEmpty)
        print("PASS configured relays ignore removed, replaced and inactive registration events")
    }
}
