import CryptoKit
import Foundation

public struct RelayAccountScope: Equatable, Sendable {
    private let digest: String

    public init?(_ snapshot: AccountStateSnapshot?) {
        guard let snapshot, snapshot.phase == .loggedIn, let account = snapshot.account else { return nil }
        let scope = Data((snapshot.server.url + "\0" + account.id.uuidString.lowercased()).utf8)
        digest = SHA256.hash(data: scope).map { String(format: "%02x", $0) }.joined()
    }

    public func reference(to id: String) -> String { digest + "/" + id }
}

public struct AccountRelayConfig: Codable, Equatable, Identifiable, Sendable, CustomDebugStringConvertible {
    public let id: String
    public let name: String
    public let address: String
    public let accessKey: String
    public let certSHA256: String?

    public init(id: String, name: String, address: String, accessKey: String, certSHA256: String? = nil) {
        self.id = id
        self.name = name
        self.address = address
        self.accessKey = accessKey
        self.certSHA256 = certSHA256
    }

    public var debugDescription: String { "AccountRelayConfig(\(id), \(address))" }

    public func endpoint() throws -> RelayEndpoint {
        guard id.hasPrefix("rc_"), id.utf8.count == 25, id.utf8.dropFirst(3).allSatisfy({
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }), address.hasPrefix("tls://"), accessKey.utf8.count == 64 else {
            throw RelayServiceError.invalid
        }
        return try RelayEndpoint(address: address)
    }

    public func credentials(scopedTo scope: RelayAccountScope? = nil) throws -> RelayConfiguredCredentials {
        _ = try endpoint()
        let key = try PairingKey(code: accessKey)
        return RelayConfiguredCredentials(accessKey: key.data, leafPin: try RelayLeafPin(sha256: certSHA256),
                                          accountRelayID: scope?.reference(to: id) ?? id)
    }
}

public struct RelayConfiguredCredentials: Sendable {
    public let accessKey: Data
    public let certificate: RelayNodeCertificate?
    public let leafPin: RelayLeafPin?
    public let accountRelayID: String?

    public init(accessKey: Data, certificate: RelayNodeCertificate? = nil,
                leafPin: RelayLeafPin? = nil, accountRelayID: String? = nil) {
        self.accessKey = accessKey
        self.certificate = certificate
        self.leafPin = leafPin
        self.accountRelayID = accountRelayID
    }
}
