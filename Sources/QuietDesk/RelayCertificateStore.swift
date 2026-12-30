import Foundation
import QuietDeskCore

// Public certificates are preferences, scoped to an exact normalized node address.
// No system trust or Keychain entries are read or changed.
struct RelayCertificateStore {
    let defaults: UserDefaults

    // Keep the access key, certificate and registration owner bound to the same
    // stored spelling until the node is removed. Never probe an alternate key.
    func savedAddress(for endpoint: RelayEndpoint) -> String {
        let nodes = defaults.stringArray(forKey: "relayNodes") ?? [defaults.string(forKey: "relayAddress") ?? ""]
        let legacy = "tls://\(endpoint.host).:\(endpoint.port)"
        return !endpoint.host.contains(":") && nodes.contains(legacy) && !nodes.contains(endpoint.address) ? legacy : endpoint.address
    }

    func account(for endpoint: RelayEndpoint) -> String {
        endpoint.credentialAccount(legacyAbsoluteDNS: savedAddress(for: endpoint) != endpoint.address)
    }

    func load(for endpoint: RelayEndpoint) throws -> RelayNodeCertificate? {
        guard let value = defaults.object(forKey: account(for: endpoint) + ".certificate") else { return nil }
        guard let data = value as? Data else { throw DeskError.invalid("已保存的节点证书损坏，请重新导入或核对指纹") }
        return try RelayNodeCertificate(data: data)
    }

    func save(_ certificate: RelayNodeCertificate?, for endpoint: RelayEndpoint) throws {
        if let certificate {
            try certificate.validate(for: endpoint)
            defaults.set(certificate.der, forKey: account(for: endpoint) + ".certificate")
        } else { defaults.removeObject(forKey: account(for: endpoint) + ".certificate") }
    }
}
