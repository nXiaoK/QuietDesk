import Foundation

struct MobileEnrollmentLink: Hashable, Sendable {
    let value: String
    let server: URL
    let fingerprint: String?

    static func recognizes(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("quietdesk://enroll?")
    }

    init?(_ text: String) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.recognizes(value), value.utf8.count <= 512, !value.contains("#"),
              let components = URLComponents(string: value), let items = components.queryItems else { return nil }
        var fields: [String: String] = [:]
        for item in items {
            guard ["s", "t", "f"].contains(item.name), fields[item.name] == nil,
                  let content = item.value, !content.isEmpty else { return nil }
            fields[item.name] = content
        }
        guard let serverText = fields["s"], let serverData = Self.base64URL(serverText),
              let address = String(data: serverData, encoding: .utf8),
              let origin = URLComponents(string: address), origin.scheme == "https",
              origin.host?.isEmpty == false, origin.user == nil, origin.password == nil,
              origin.path.isEmpty, origin.query == nil, origin.fragment == nil,
              origin.port.map({ (1...65_535).contains($0) }) ?? true, let url = origin.url,
              let token = fields["t"], Self.base64URL(token)?.count == 32 else { return nil }
        if let pin = fields["f"] {
            guard pin.utf8.count == 64, pin.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                return nil
            }
        }
        self.value = value
        self.server = url
        self.fingerprint = fields["f"]
    }

    private static func base64URL(_ text: String) -> Data? {
        guard text.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
                                   (97...122).contains($0) || $0 == 45 || $0 == 95 }) else { return nil }
        let standard = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let padded = standard + String(repeating: "=", count: (4 - standard.utf8.count % 4) % 4)
        guard let result = Data(base64Encoded: padded), result.base64EncodedString() == padded else { return nil }
        return result
    }
}
