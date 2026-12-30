import Foundation

public struct AccountAddress: Equatable, Hashable, Sendable {
    public static let prefix = "qd:"

    public let nid: Int
    public var canonicalAddress: String { Self.prefix + String(nid) }
    public var displayName: String {
        let digits = String(nid)
        return "\(digits.prefix(3)) \(digits.dropFirst(3).prefix(3)) \(digits.suffix(3))"
    }

    public init(nid: Int) throws {
        guard (100_000_000...999_999_999).contains(nid) else { throw Self.invalidAddress }
        self.nid = nid
    }

    public static func hasPrefix(_ address: String) -> Bool {
        address.prefix(prefix.count).lowercased() == prefix
    }

    public static func parsed(_ address: String) throws -> AccountAddress? {
        guard hasPrefix(address) else { return nil }
        let digits = address.utf8.dropFirst(prefix.utf8.count).filter { $0 != 0x20 && $0 != 0x2d }
        guard digits.count == 9, digits.allSatisfy({ (0x30...0x39).contains($0) }),
              let nid = Int(String(decoding: digits, as: UTF8.self)) else { throw invalidAddress }
        return try AccountAddress(nid: nid)
    }

    private static var invalidAddress: DeskError { .invalid("请填写 qd: 加 9 位设备 ID") }
}
