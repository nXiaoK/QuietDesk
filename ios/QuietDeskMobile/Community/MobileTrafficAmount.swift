import Foundation

/// Wire counters are nonnegative decimal strings. Preserve exact values
/// even above 2^53 when switching between MB and GB.
struct MobileTrafficAmount: Decodable, Equatable, Sendable {
    let bytes: Int64
    init(_ bytes: Int64) { self.bytes = bytes }

    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        let raw = try value.decode(String.self)
        guard let count = Int64(raw), count >= 0, String(count) == raw else {
            throw DecodingError.dataCorruptedError(in: value, debugDescription: "Invalid byte count")
        }
        bytes = count
    }

    enum Unit: String, CaseIterable {
        case mb = "MB", gb = "GB"
        var factor: Int64 { self == .mb ? 1 << 20 : 1 << 30 }
    }

    static let maximum: Int64 = 1 << 40

    private static func rounded(_ value: Decimal, scale: Int) -> Decimal {
        var original = value, result = Decimal()
        NSDecimalRound(&result, &original, scale, .plain)
        return result
    }

    func value(in unit: Unit, places: Int) -> String {
        let count = Decimal(bytes) / Decimal(unit.factor)
        return NSDecimalNumber(decimal: Self.rounded(count, scale: places)).stringValue
    }

    var text: String {
        guard bytes >= 0 else { return "—" }
        let unit: Unit = bytes >= Unit.gb.factor ? .gb : .mb
        let label = value(in: unit, places: 2)
        if label == "0" && bytes > 0 { return "<0.01 MB" }
        return label + " " + unit.rawValue
    }

    var editUnit: Unit { bytes.isMultiple(of: Unit.gb.factor) ? .gb : .mb }

    static func threshold(_ input: String, unit: Unit) -> Self? {
        let raw = input.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
        guard raw.utf8.count <= 14, raw.range(of: #"^[0-9]{1,7}(\.[0-9]{1,6})?$"#, options: .regularExpression) != nil,
              let value = Decimal(string: raw, locale: Locale(identifier: "en_US_POSIX")) else { return nil }
        let count = rounded(value * Decimal(unit.factor), scale: 0)
        guard count >= 1, count <= Decimal(maximum) else { return nil }
        return .init(NSDecimalNumber(decimal: count).int64Value)
    }

    static func percent(_ permille: Int?) -> String {
        guard let permille, (0...1000).contains(permille) else { return "—" }
        return NSDecimalNumber(decimal: Decimal(permille) / Decimal(10)).stringValue + "%"
    }
}
