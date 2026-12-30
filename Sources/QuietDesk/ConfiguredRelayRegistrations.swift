import Foundation
import QuietDeskCore

/// Ordered registrations for the configured nodes. An endpoint can be removed
/// and immediately re-added, so callbacks check object identity on the main actor.
@MainActor
final class ConfiguredRelayRegistrations {
    enum Update {
        case probe(RelayPeerProbeSummary)
        case path(RelayPeerPathState)
        case diagnostic(RelayPeerPathDiagnostic?)
        case server(String?, [String])
        case status(RelayRegistrationStatus)
    }

    private struct Entry {
        let registration: RelayHostRegistration
        var status: RelayRegistrationStatus = .connecting
    }
    private var entries: [Entry] = []
    var registrations: [RelayHostRegistration] { entries.map(\.registration) }

    var onlineAddresses: [String] {
        entries.compactMap {
            guard case .online = $0.status else { return nil }
            return $0.registration.endpoint.address
        }
    }

    func contains(_ endpoint: RelayEndpoint) -> Bool {
        entries.contains { $0.registration.endpoint == endpoint }
    }

    func add(_ registration: RelayHostRegistration, serving: @escaping () -> Bool,
             onUpdate: @escaping (RelayEndpoint, Update) -> Void) {
        entries.append(Entry(registration: registration))
        let publish: (Update) -> Void = { [weak self, weak registration] update in
            DispatchQueue.main.async {
                guard let self, let registration,
                      let index = self.entries.firstIndex(where: { $0.registration === registration }) else { return }
                if case .status(let status) = update {
                    guard serving() else { return }
                    self.entries[index].status = status
                }
                onUpdate(registration.endpoint, update)
            }
        }
        registration.onPeerProbe = { publish(.probe($0)) }
        registration.onPeerPath = { publish(.path($0)) }
        registration.onPeerPathDiagnostic = { publish(.diagnostic($0)) }
        registration.onServerInfo = { publish(.server($0, $1)) }
        registration.onStatus = { publish(.status($0)) }
    }

    func stop(_ endpoints: Set<RelayEndpoint>? = nil) {
        entries.removeAll { entry in
            guard endpoints?.contains(entry.registration.endpoint) != false else { return false }
            entry.registration.stop()
            return true
        }
    }

    func statusText(displayName: (String) -> String) -> String {
        let states = entries.map { ($0.registration.endpoint, $0.status) }
        if states.count == 1, let (endpoint, state) = states.first {
            switch state {
            case .connecting: return "正在连接中继服务…"
            case .online: return "已在中继登记 · \(displayName(endpoint.address))"
            case .failed(let error): return "中继不可用：\(error.localizedDescription)"
            }
        }
        var online: [String] = [], failed: [String] = [], connecting = 0
        for (endpoint, state) in states {
            switch state {
            case .connecting: connecting += 1
            case .online: online.append(displayName(endpoint.address))
            case .failed(let error): failed.append("\(displayName(endpoint.address)) 不可用：\(error.localizedDescription)")
            }
        }
        var parts = ["已在 \(online.count)/\(states.count) 个中继登记" + (online.isEmpty ? "" : " · " + online.joined(separator: "、"))]
        if connecting > 0 { parts.append("\(connecting) 个正在连接") }
        parts += failed
        return parts.joined(separator: "；")
    }
}
