import Foundation
import QuietDeskCore

/// Offline-only format shared with Android's RelayCode. A scan never starts a connection.
struct MobileRelayCode: Sendable {
    private static let prefix = "quietdesk-relay:1|"
    let endpoint: RelayEndpoint
    let name: String
    let assist: RelayPeerAssistMode
    let fingerprint: String
    private let key: String

    static func validName(_ raw: String) -> Bool {
        raw.unicodeScalars.count <= 40 && raw.unicodeScalars.allSatisfy {
            switch $0.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: false
            default: true
            }
        }
    }

    static func address(_ value: String) -> RelayEndpoint? {
        guard value.hasPrefix("tls://"), value.utf8.count <= 272, value.utf8.allSatisfy({ (33...126).contains($0) }),
              !value.contains("%"), let endpoint = try? RelayEndpoint(address: value) else { return nil }
        let authority = value.dropFirst(6)
        let port: Substring
        if authority.first == "[" {
            guard let end = authority.firstIndex(of: "]"), endpoint.host.contains(":") else { return nil }
            port = authority[authority.index(after: end)...]
        } else {
            let host = authority.prefix(while: { $0 != ":" })
            let domain = host.last == "." ? host.dropLast() : host
            guard !domain.isEmpty, domain.first != ".", domain.last != ".", !domain.contains(".."),
                  host.allSatisfy({ $0.isLetter || $0.isNumber || ".-_".contains($0) }) else { return nil }
            port = authority.dropFirst(host.count)
        }
        guard port.isEmpty || (port.first == ":" && (2...6).contains(port.count)
            && port.dropFirst().allSatisfy(\.isNumber) && UInt16(port.dropFirst()) == endpoint.port) else { return nil }
        return endpoint
    }

    init?(_ raw: String) {
        guard raw.utf8.count <= 512, raw.hasPrefix(Self.prefix), raw.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
        let fields = raw.dropFirst(Self.prefix.count).split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        func digest(_ value: String) -> Bool { value.count == 64 && value.allSatisfy(\.isHexDigit) }
        guard fields.count == 5, let endpoint = Self.address(fields[0]), digest(fields[1]),
              fields[2].isEmpty || digest(fields[2]), let assist = RelayPeerAssistMode(rawValue: fields[3]),
              fields[4].count <= 214 else { return nil }
        let base64 = fields[4].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let padding = String(repeating: "=", count: (4 - base64.count % 4) % 4)
        guard let data = Data(base64Encoded: base64 + padding), let name = String(data: data, encoding: .utf8),
              Self.validName(name), Self.encodeName(name) == fields[4] else { return nil }
        self.endpoint = endpoint
        self.name = name
        self.assist = assist
        self.key = fields[1].lowercased()
        self.fingerprint = fields[2].lowercased()
    }

    private static func encodeName(_ name: String) -> String {
        Data(name.utf8).base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    static func export(_ revision: MobileRelayStore.OfflineRevision, from store: MobileRelayStore) -> String? {
        guard let node = revision.node, node.accountRelayID == nil, let key = store.offlineKey(revision) else { return nil }
        let pin = node.pinnedFingerprint?.replacingOccurrences(of: ":", with: "").lowercased() ?? ""
        guard (node.pinnedCertificateDER == nil) == pin.isEmpty else { return nil }
        let body = [node.endpoint.address, key, pin, node.peerAssist.rawValue, encodeName(node.customName)].joined(separator: "|")
        let raw = prefix + body
        guard Self(raw)?.endpoint == node.endpoint else { return nil }
        return raw
    }

    /// The public leaf is probed only after the user reviews the address. No access key is sent during verification.
    func save(in store: MobileRelayStore, reviewed: MobileRelayStore.OfflineRevision,
              certificate: RelayNodeCertificate?) throws {
        if let certificate {
            guard !fingerprint.isEmpty,
                  certificate.fingerprint.replacingOccurrences(of: ":", with: "").lowercased() == fingerprint else {
                throw DeskError.invalid(QuietDeskText.text("证书与二维码中的指纹不符，已阻止保存。"))
            }
            try certificate.validate(for: endpoint)
        } else if !fingerprint.isEmpty {
            throw DeskError.invalid(QuietDeskText.text("无法获取有效证书，请核对节点地址。"))
        }
        try store.save(endpoint: endpoint, customName: name, accessKeyHex: key,
                       pinnedCertificate: certificate, peerAssist: assist, reviewed: reviewed)
    }
}
