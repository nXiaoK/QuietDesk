import Foundation
import QuietDeskCore

struct ConnectionEntryDraft {
    var address = ""
    var port = "5908"
    var code = ""
    var strategy: RelayConnectionStrategy = .direct
    var deviceID = ""
    var recordID: UUID?
    var startViewOnly = false
}

enum ConnectionEntryPresentation {
    enum Field: Hashable { case address, port, code, deviceID }
    /// Safe display metadata only. Credentials, secret-bearing addresses and
    /// private route hashes never become searchable WebView data.
    static func searchTerms(_ record: ConnectionRecord, relayNodeNames: [String: String] = [:]) -> [String] {
        var terms = [record.name, String(record.port)]
        if !record.address.contains("://"), !record.address.contains("@") { terms.append(record.address) }
        if let name = record.customName { terms.append(name) }
        if let device = record.deviceID { terms.append(device.uuidString) }
        if let address = record.wakeOnLAN?.macAddress { terms.append(address.formatted) }
        if let relay = record.relay {
            terms += [relay.deviceID.uuidString, relay.endpoint.host, String(relay.endpoint.port)]
            if let name = relayNodeNames[relay.endpoint.address] { terms.append(name) }
        }
        if let device = record.knownRelayDeviceID { terms.append(device.uuidString) }
        if let digests = record.hostRelayNodeDigests {
            for (address, name) in relayNodeNames where !terms.contains(name) {
                if let endpoint = try? RelayEndpoint(address: address), digests.contains(RelayNodeNaming.endpointDigest(endpoint)) {
                    terms.append(name)
                }
            }
        }
        return terms.filter { !$0.isEmpty }
    }

    static func title(_ record: ConnectionRecord) -> String {
        let name = record.displayName
        return name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? (record.address.isEmpty ? "已保存的 Mac" : record.address) : name
    }

    static func endpoint(_ record: ConnectionRecord, relayNodeNames: [String: String] = [:]) -> String {
        if let relay = record.relay {
            return RelayNodeNaming.fullTitle(for: relay.endpoint, names: relayNodeNames)
        }
        return directEndpoint(record)
    }

    static func directEndpoint(_ record: ConnectionRecord) -> String {
        let host = record.address.contains(":") && !record.address.hasPrefix("[") ? "[\(record.address)]" : record.address
        return "\(host):\(record.port)"
    }

    static func route(_ record: ConnectionRecord) -> String {
        (record.relay?.strategy ?? .direct).title
    }

    static func status(session: ActiveRemoteSessionSummary?, liveTitle: String?) -> String {
        guard let session else { return "未连接" }
        if session.connected { return liveTitle ?? "已连接" }
        if session.reconnecting { return "正在重连" }
        return session.working ? "正在连接" : "未连接"
    }

    static func savedQualityLabel(_ record: ConnectionRecord) -> String {
        if let video = record.videoSettings {
            var summary = video.summary
            if record.chromaSubsampling == .yuv444 {
                summary += " · 4:4:4 真彩"
            }
            return "已记忆：\(summary)"
        }
        return "画质：自动适配上限"
    }

    static func firstIncompleteField(relayEnabled: Bool, strategy: RelayConnectionStrategy, address: String,
                                     port: String, deviceID: String, code: String) -> Field? {
        let entered = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if entered.lowercased().hasPrefix("qd:") {
            return (try? AccountAddress.parsed(entered)) != nil ? nil : .address
        }
        if relayEnabled && strategy != .direct,
           UUID(uuidString: deviceID.trimmingCharacters(in: .whitespacesAndNewlines)) == nil { return .deviceID }
        if !relayEnabled || strategy != .relay {
            let host = address.trimmingCharacters(in: .whitespacesAndNewlines)
            if host.isEmpty {
                if !relayEnabled || strategy == .direct { return .address }
            } else {
                if host.contains("://") || host.contains("/") { return .address }
                if UInt16(port).map({ $0 > 0 }) != true { return .port }
            }
        }
        return (try? PairingKey(code: code)) == nil ? .code : nil
    }

    /// The draft with a whole invitation, pasted into any of its fields, spread over address, port and code;
    /// nil when `text` is not one, so that ordinary input stays exactly as typed.
    static func adopting(_ text: String, into draft: ConnectionEntryDraft, relayEnabled: Bool) -> ConnectionEntryDraft? {
        guard let invitation = ConnectionInvitation(text: text) else { return nil }
        var filled = draft
        filled.address = invitation.address
        filled.port = String(invitation.port)
        filled.code = invitation.code
        // The invitation names an address, which a relay-only connection has no field for.
        if relayEnabled, filled.strategy == .relay { filled.strategy = .direct }
        return filled
    }
}
