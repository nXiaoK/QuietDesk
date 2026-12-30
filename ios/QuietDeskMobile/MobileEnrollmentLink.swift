import Foundation
import QuietDeskCore

struct MobileEnrollmentLink: Hashable, Sendable {
    let value: String
    let server: URL

    #if os(macOS) && QUIETDESK_FIXTURE
    // Only the macOS interop harness loads the loopback fixture library.
    let fingerprint: String?

    static func fixtureOrigin(_ value: String) -> Bool {
        guard let url = URLComponents(string: value), let port = url.port, (1...65535).contains(port) else { return false }
        return value == "https://127.0.0.1:\(port)"
    }

    private static func fixtureLink(_ value: String) -> (URL, String)? {
        guard recognizes(value), value.utf8.count <= 512, !value.contains("#"),
              let items = URLComponents(string: value)?.queryItems, items.count == 3,
              let raw = items.first(where: { $0.name == "s" })?.value,
              let token = items.first(where: { $0.name == "t" })?.value,
              let pin = items.first(where: { $0.name == "f" })?.value,
              pin.utf8.count == 64, pin.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              let data = Data(base64Encoded: raw + String(repeating: "=", count: (4 - raw.count % 4) % 4)),
              let address = String(data: data, encoding: .utf8), fixtureOrigin(address), let url = URL(string: address),
              token.utf8.count == 43 else { return nil }
        return (url, pin)
    }
    #endif

    static func recognizes(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("quietdesk://enroll?")
    }

    init?(_ text: String) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        #if os(macOS) && QUIETDESK_FIXTURE
        if let (url, pin) = Self.fixtureLink(value) {
            self.value = value
            self.server = url
            self.fingerprint = pin
            return
        }
        self.fingerprint = nil
        #endif
        guard OfficialAccount.isEnrollmentLink(value), let server = URL(string: OfficialAccount.origin) else { return nil }
        self.value = value
        self.server = server
    }
}
