#if os(iOS)
import Foundation
import QuietDeskCore

enum MobileDeviceFilter: String, CaseIterable {
    case all = "全部", account = "账号", saved = "已保存", nearby = "附近"
    var title: String { QuietDeskText.text(rawValue) }
}

struct MobileDeviceEntry: Identifiable {
    let id: String
    let title: String
    let subtitle: String
    let symbol: String
    let available: Bool
    let online: Bool
    let applications: Bool
    var route: MobileDeviceRoute?
    var record: ConnectionRecord?
    var nearby: DiscoveredLANHost?

    enum Action: String, CaseIterable {
        case desktop = "进入桌面"
        case details = "设备详情"
        case files = "传文件"
        case view = "仅观看"
        case applications = "远程应用"
        case wake = "唤醒设备"
        case profile = "编辑设备资料"
        case edit = "编辑连接"
        case save = "保存设备"
        case delete = "删除已保存的设备"
        case remove = "从账号移除设备"

        var symbol: String {
            switch self {
            case .desktop: "display"
            case .details: "info.circle"
            case .files: "folder"
            case .view: "eye"
            case .applications: "macwindow.on.rectangle"
            case .wake: "power"
            case .profile: "person.text.rectangle"
            case .edit: "pencil"
            case .save: "bookmark"
            case .delete: "trash"
            case .remove: "person.crop.circle.badge.minus"
            }
        }

        var destructive: Bool { self == .delete || self == .remove }
    }

    func actions(addressBook: Bool) -> [Action] {
        var list: [Action] = [.details, .files, .view, .applications, .wake]
        if route != nil, addressBook { list.append(.profile) }
        if record != nil { list += [.edit, .delete] }
        else if nearby != nil { list.append(.save) }
        if route != nil { list.append(.remove) }
        return list
    }

    func enabled(_ action: Action) -> Bool {
        switch action {
        case .desktop, .view, .files: available
        case .applications: available && applications
        case .wake: record?.wakeOnLAN != nil
        case .edit, .delete: record != nil
        case .save: nearby != nil
        case .remove, .profile: route != nil
        case .details: true
        }
    }
}

/// Build a presentation index without changing any destination. An account
/// directory ID and a Bonjour endpoint have separate trust and lookup rules.
@MainActor
struct MobileDeviceCatalog {
    let entries: [MobileDeviceEntry]

    init(_ filter: MobileDeviceFilter, query: String, snapshot: AccountStateSnapshot?, book: AccountAddressBook,
         saved: [ConnectionRecord], nearby: [DiscoveredLANHost], tcpOnly: (UUID) -> Bool) {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let digits = search.filter { $0 != "-" && !$0.isWhitespace }
        func matches(_ values: String...) -> Bool {
            search.isEmpty || values.contains { $0.localizedCaseInsensitiveContains(search) }
        }
        func endpoint(_ address: String, _ port: UInt16) -> String { address.lowercased() + "|" + String(port) }
        var byID: [UUID: ConnectionRecord] = [:]
        var direct: [UUID: ConnectionRecord] = [:]
        var byNumber: [Int: ConnectionRecord] = [:]
        var byAddress: [String: ConnectionRecord] = [:]
        for record in saved.reversed() {
            if let id = record.deviceID { byID[id] = record }
            if let address = try? AccountAddress.parsed(record.address) {
                byNumber[address.nid] = record
            } else if !AccountAddress.hasPrefix(record.address), record.relay?.strategy != .relay {
                if let id = record.deviceID { direct[id] = record }
                byAddress[endpoint(record.address, record.port)] = record
            }
        }
        func local(_ host: DiscoveredLANHost) -> ConnectionRecord? {
            if let id = host.deviceID, let record = direct[id] { return record }
            guard let record = byAddress[endpoint(host.host, host.port)],
                  host.deviceID == nil || record.deviceID == nil || record.deviceID == host.deviceID else { return nil }
            return record
        }

        var visited = Set<String>()
        let found = nearby.filter { !$0.host.isEmpty && !AccountAddress.hasPrefix($0.host) && $0.port > 0 && visited.insert($0.id).inserted }
        var discovered: [UUID: DiscoveredLANHost] = [:]
        for host in found { if let record = local(host) { discovered[record.id] = host } }
        var output = [MobileDeviceEntry]()
        var represented = Set<UUID>(), merged = Set<UUID>()

        if let state = snapshot, filter == .all || filter == .account,
           state.phase == .loggedIn || state.phase == .suspended {
            let revoked = Set(state.revoked)
            var listed = Set<UUID>()
            for item in state.devices where !item.isSelf && item.representedBy != nil {
                represented.insert(item.uuid)
                if let alias = byID[item.uuid] { merged.insert(alias.id) }
            }
            for peer in book.ordered(state.devices.filter { !$0.isSelf }) {
                let route = MobileDeviceRoute(state, peer)
                guard !revoked.contains(peer.uuid), listed.insert(peer.uuid).inserted,
                      let number = try? AccountAddress(nid: peer.nid) else { continue }
                let existing = byID[peer.uuid] ?? peer.nativeDeviceID.flatMap { byID[$0] } ?? byNumber[peer.nid]
                let record = existing.flatMap { item -> ConnectionRecord? in
                    if AccountAddress.hasPrefix(item.address) && (item.address != number.canonicalAddress ||
                        item.deviceID != nil && !peer.matchesSavedDeviceID(item.deviceID)) { return nil }
                    return item
                }
                let label = book.title(peer)
                let tags = book.details(peer) ?? ""
                let text = QuietDeskText.text(peer.status.title)
                let status = peer.status == .offline && peer.lastSeen > 0
                    ? text + " · " + Date(timeIntervalSince1970: TimeInterval(peer.lastSeen)).formatted(date: .abbreviated, time: .shortened)
                    : text
                let subtitle = [status, number.displayName, peer.mobilePlatformName, tags].filter { !$0.isEmpty }.joined(separator: " · ")
                guard matches(label, peer.name, subtitle, record?.displayName ?? "", record?.address ?? "",
                              record?.relay?.endpoint.address ?? "") || !digits.isEmpty && String(peer.nid).contains(digits) else { continue }
                if let record { merged.insert(record.id) }
                represented.insert(peer.uuid)
                if let native = peer.nativeDeviceID { represented.insert(native) }
                let pinned = book.value(peer.bookReference)?.pinned == true
                let prefix = pinned ? "★ " : ""
                output.append(.init(id: "account-" + peer.uuid.uuidString, title: prefix + (label.isEmpty ? number.displayName : label),
                    subtitle: subtitle, symbol: peer.mobileDeviceSymbol, available: state.phase == .loggedIn && peer.online && peer.status == .connectable, online: peer.online,
                    applications: peer.mobilePlatformName == "macOS", route: route, record: record))
            }
        }
        if filter == .saved || filter == .all {
            for record in saved where !merged.contains(record.id) {
                let host = discovered[record.id]
                let address = (try? AccountAddress.parsed(record.address))?.displayName
                let label = record.address.contains(":") ? "[\(record.address)]" : record.address
                var items = [String]()
                if host != nil { items.append(QuietDeskText.text("局域网已发现")) }
                if !label.isEmpty { items.append(address ?? "\(label):\(record.port)") }
                if let relay = record.relay {
                    items.append(relay.strategy.title)
                    if record.address.isEmpty { items.append(relay.endpoint.address) }
                }
                if tcpOnly(record.id) { items.append(QuietDeskText.text("仅 TCP")) }
                let detail = items.joined(separator: " · ")
                guard matches(record.displayName, record.name, record.address, detail, record.relay?.endpoint.address ?? "",
                              host?.serviceName ?? "", host?.endpointLabel ?? "") else { continue }
                merged.insert(record.id)
                output.append(.init(id: "saved-" + record.id.uuidString, title: record.displayName,
                    subtitle: detail, symbol: "desktopcomputer", available: true, online: host != nil,
                    applications: true, record: record, nearby: host))
            }
        }
        if filter == .nearby || filter == .all {
            for host in found {
                let record = local(host)
                if filter == .all && (host.deviceID.map(represented.contains) == true || record.map { merged.contains($0.id) } == true) { continue }
                guard matches(host.serviceName, host.endpointLabel, record?.displayName ?? "") else { continue }
                let detail = QuietDeskText.text(record == nil ? "需要配对" : "已保存") + " · " + host.endpointLabel
                output.append(.init(id: "nearby-" + host.id, title: host.serviceName, subtitle: detail,
                    symbol: "wifi", available: true, online: true, applications: true, record: record, nearby: host))
            }
        }
        entries = output
    }
}
#endif
