import Foundation

public enum AccountIDListMode: String, Codable, CaseIterable, Sendable {
    case none, blacklist, whitelist
}

public enum AccountIDList: String, Encodable, Sendable {
    case blacklist, whitelist
}

public enum AccountIDListTarget: Hashable, Sendable {
    case account(UUID)
    case device(Int)
}

public struct AccountIDListEntry: Decodable, Equatable, Identifiable, Sendable {
    public let id: AccountIDListTarget
    public let label: String
    public let addedAt: Int64

    private enum Kind: String, Codable { case account, device }
    private enum CodingKeys: String, CodingKey { case kind, accountID, deviceID, label, addedAt }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        switch try fields.decode(Kind.self, forKey: .kind) {
        case .account: id = .account(try fields.decode(UUID.self, forKey: .accountID))
        case .device: id = .device(try fields.decode(Int.self, forKey: .deviceID))
        }
        label = try fields.decodeIfPresent(String.self, forKey: .label) ?? ""
        addedAt = try fields.decode(Int64.self, forKey: .addedAt)
    }
}

public struct AccountIDListState: Decodable, Equatable, Sendable {
    public let mode: AccountIDListMode
    public let blacklist: [AccountIDListEntry]
    public let whitelist: [AccountIDListEntry]

    public subscript(_ list: AccountIDList) -> [AccountIDListEntry] {
        switch list {
        case .blacklist: blacklist
        case .whitelist: whitelist
        }
    }
}

public struct AccountIDVisit: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let accountID: UUID
    public let accountName: String
    public let deviceID: Int
    public let deviceName: String
    public let at: Int64
    public let result: String
}

public struct AccountIDRestriction: Codable, Equatable, Sendable {
    public enum Field: String, Codable, Sendable { case codeStyle, verify, rotate }
    public let field: Field
    public let value: String
    public let reason: String
}

public enum AccountIDReportReason: String, Codable, CaseIterable, Sendable {
    case spam, harassment, fraud, other
}

public enum AccountIDHostPolicy {
    public static func lists(through bridge: any AccountKernelBridge) async throws -> AccountIDListState {
        try await bridge.call("idconnect.lists", params: Empty())
    }

    public static func setMode(_ mode: AccountIDListMode, through bridge: any AccountKernelBridge) async throws -> AccountIDListState {
        try await bridge.call("idconnect.list.mode", params: SetMode(mode: mode))
    }

    public static func add(_ target: AccountIDListTarget, label: String?, to list: AccountIDList,
                           through bridge: any AccountKernelBridge) async throws -> AccountIDListState {
        try await bridge.call("idconnect.list.add", params: Entry(list: list, target: target, label: label))
    }

    public static func remove(_ target: AccountIDListTarget, from list: AccountIDList,
                              through bridge: any AccountKernelBridge) async throws -> AccountIDListState {
        try await bridge.call("idconnect.list.remove", params: Entry(list: list, target: target, label: nil))
    }

    public static func blockVisit(_ id: String, through bridge: any AccountKernelBridge) async throws -> AccountIDListState {
        try await bridge.call("idconnect.list.blockVisit", params: Visit(id: id))
    }

    public static func report(_ session: String, reason: AccountIDReportReason,
                              through bridge: any AccountKernelBridge) async throws {
        let _: ReportReceipt = try await bridge.call("report.submit", params: Report(session: session, reason: reason))
    }

    private struct Empty: Encodable {}
    private struct SetMode: Encodable { let mode: AccountIDListMode }
    private struct Visit: Encodable { let id: String }
    private struct Report: Encodable { let session: String; let reason: AccountIDReportReason }
    private struct ReportReceipt: Decodable { let id: UUID }

    private struct Entry: Encodable {
        let list: AccountIDList
        let target: AccountIDListTarget
        let label: String?

        private enum CodingKeys: String, CodingKey { case list, kind, accountID, deviceID, label }

        func encode(to encoder: any Encoder) throws {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(list, forKey: .list)
            try fields.encodeIfPresent(label, forKey: .label)
            switch target {
            case .account(let id):
                try fields.encode("account", forKey: .kind)
                try fields.encode(id.uuidString.lowercased(), forKey: .accountID)
            case .device(let id):
                try fields.encode("device", forKey: .kind)
                try fields.encode(id, forKey: .deviceID)
            }
        }
    }
}
