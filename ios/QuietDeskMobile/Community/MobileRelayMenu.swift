import Foundation
import QuietDeskCore

/// The selected tariff and target are checked again against the server plan before opening a tunnel.
struct MobileRelaySelection: Equatable, Sendable {
    let id: String
    let peer: UUID
    let nid: Int
    let path: SessionLinkSummary.Path

    func matches(_ plan: AccountRoutePlan) -> Bool {
        guard plan.mode == .account, plan.target.uuid == peer, plan.target.nid == nid, plan.session == nil,
              plan.routes.count == 1, let route = plan.routes.first, route.relayChoiceID == id,
              route.kind == .relay, route.relay?.deviceID == peer else { return false }
        return SessionLinkSummary(route: route, local: false, punched: false, rtt: nil, loss: nil, usage: nil).path == path
    }
}

struct MobileRelayMenu {
    struct Scope: Equatable {
        let attempt: UInt64
        let login: MobileHubScope
        let current: String
        let peer: UUID
        let nid: Int
    }

    struct Choice: Identifiable, Equatable {
        let selection: MobileRelaySelection
        let name: String
        let detail: String
        var id: String { selection.id }
    }

    let scope: Scope
    let choices: [Choice]

    init(scope: Scope, nodes: [AccountIDConnection.RelayNode]) throws {
        self.scope = scope
        let invalid = DeskError.invalid(QuietDeskText.text("中继节点列表已变化，请刷新重试。"))
        guard nodes.count <= 64, Set(nodes.map(\.id)).count == nodes.count else { throw invalid }
        choices = try nodes.map { node in
            guard node.node.range(of: #"^r[a-z0-9]{1,15}$"#, options: .regularExpression) != nil,
                  (node.node + node.name + (node.region ?? "")).unicodeScalars.allSatisfy({
                      !CharacterSet.controlCharacters.contains($0) && !(0x2028...0x202e).contains($0.value) && !(0x2066...0x2069).contains($0.value)
                  }), node.name.utf8.count <= 512, (node.region?.utf8.count ?? 0) <= 512 else { throw invalid }
            let path: SessionLinkSummary.Path
            var detail: [String] = []
            if let region = node.region, !region.isEmpty { detail.append(region) }
            switch (node.exchange == true, node.billing) {
            case (false, nil):
                path = .platform
                detail.append(QuietDeskText.text("常规中继"))
            case (true, "owned"):
                path = .owned
                detail += [QuietDeskText.text("自有节点"), QuietDeskText.text("免费")]
            case (true, "platform"):
                path = .platform
                detail.append(QuietDeskText.text("使用平台日配额"))
            case (true, "mutual"):
                guard let raw = node.available, let count = Int64(raw), count >= 0, String(count) == raw else { throw invalid }
                path = .mutual
                detail.append(QuietDeskText.format("互助流量 1∶1 · 可用 %@", MobileTrafficAmount(count).text))
            default: throw invalid
            }
            guard path == .mutual || node.available == nil else { throw invalid }
            if node.favorite == true { detail.append(QuietDeskText.text("已收藏")) }
            if node.preferredRegion == true { detail.append(QuietDeskText.text("偏好地区")) }
            let selection = MobileRelaySelection(id: node.id, peer: scope.peer, nid: scope.nid, path: path)
            return Choice(selection: selection, name: node.name.isEmpty ? node.node : node.name,
                          detail: detail.joined(separator: " · "))
        }
    }
}
