import Foundation
import QuietDeskCore
import Security

/// Pluggable relay-access-key secret store. Production iOS uses the default app Keychain
/// (`local.quietdesk.mobile.relay`, zero paid entitlements); automated checks use `InMemoryMobileRelaySecretStore`.
public protocol MobileRelaySecretStoring: Sendable {
    func saveAccessKey(_ keyData: Data, for account: String) throws
    func loadAccessKey(for account: String) -> Data?
    func deleteAccessKey(for account: String)
}

public final class KeychainMobileRelaySecretStore: MobileRelaySecretStoring, @unchecked Sendable {
    private let service: String

    public init(service: String = "local.quietdesk.mobile.relay") {
        self.service = service
    }

    public func saveAccessKey(_ keyData: Data, for account: String) throws {
        guard keyData.count == 32 else {
            throw DeskError.invalid("中继接入密钥长度必须为 32 字节（64 位十六进制）")
        }
        let baseQuery: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account
        ]
        let update = [kSecValueData: keyData] as CFDictionary
        var status = SecItemUpdate(baseQuery as CFDictionary, update)
        if status == errSecItemNotFound {
            var insert = baseQuery
            insert[kSecValueData] = keyData
            insert[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(insert as CFDictionary, nil)
            if status == errSecDuplicateItem { status = SecItemUpdate(baseQuery as CFDictionary, update) }
        }
        guard status == errSecSuccess else {
            throw DeskError.system("无法保存中继密钥到安全存储", status)
        }
    }

    public func loadAccessKey(for account: String) -> Data? {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              data.count == 32 else {
            return nil
        }
        return data
    }

    public func deleteAccessKey(for account: String) {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}

public final class InMemoryMobileRelaySecretStore: MobileRelaySecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var map: [String: Data] = [:]

    public init() {}

    public func saveAccessKey(_ keyData: Data, for account: String) throws {
        guard keyData.count == 32 else {
            throw DeskError.invalid("中继接入密钥长度必须为 32 字节")
        }
        lock.withLock { map[account] = keyData }
    }

    public func loadAccessKey(for account: String) -> Data? {
        lock.withLock { map[account] }
    }

    public func deleteAccessKey(for account: String) {
        lock.withLock { _ = map.removeValue(forKey: account) }
    }
}

public struct MobileRelayNodeRecord: Codable, Equatable, Identifiable, Sendable {
    public var id: String { Self.selectionID(endpoint.address, accountRelayID) }
    static func selectionID(_ address: String, _ accountRelayID: String?) -> String {
        accountRelayID.map { $0 + "|" + address } ?? address
    }

    // Older records have no disabled field and remain enabled.
    fileprivate var disabled: Bool?
    fileprivate var legacyAbsoluteDNS: Bool?
    public var isEnabled: Bool { disabled != true }
    public var endpoint: RelayEndpoint
    public var customName: String
    public var pinnedCertificateDER: Data?
    public var peerAssist: RelayPeerAssistMode
    public let accountRelayID: String?
    private let accountCertSHA256: String?

    public init(
        endpoint: RelayEndpoint,
        customName: String = "",
        pinnedCertificateDER: Data? = nil,
        peerAssist: RelayPeerAssistMode = .automatic,
        accountRelayID: String? = nil,
        accountCertSHA256: String? = nil
    ) {
        self.endpoint = endpoint
        self.customName = RelayNodeNaming.sanitize(customName) ?? ""
        self.pinnedCertificateDER = pinnedCertificateDER
        self.peerAssist = peerAssist
        self.accountRelayID = accountRelayID
        self.accountCertSHA256 = accountCertSHA256
    }

    public var displayTitle: String {
        let title = customName.isEmpty ? endpoint.address : "\(customName)（\(endpoint.host):\(endpoint.port)）"
        return title + " · " + QuietDeskText.text(accountRelayID == nil ? "本机中继" : "来自账号")
    }

    public var pinnedFingerprint: String? {
        if let accountCertSHA256 { return accountCertSHA256 }
        guard let der = pinnedCertificateDER, let cert = try? RelayNodeCertificate(data: der) else { return nil }
        return cert.fingerprint
    }
}

/// Persists configured self-hosted Relay Nodes, leaf certificate pins, and `QDP1` hole-punching preferences.
public final class MobileRelayStore: @unchecked Sendable {
    private struct Envelope: Codable {
        var nodes: [MobileRelayNodeRecord]
        var keyVersions: [String: UUID]?

        // Read the old serialized host before RelayEndpoint drops the final dot.
        // Preserve that binding across metadata-only writes until key rotation.
        static func load(_ data: Data) throws -> Self {
            struct Saved: Decodable {
                struct Node: Decodable {
                    struct Endpoint: Decodable { let host: String }
                    let endpoint: Endpoint
                }
                let nodes: [Node]
            }
            var state = try JSONDecoder().decode(Self.self, from: data)
            let saved = try JSONDecoder().decode(Saved.self, from: data)
            for index in state.nodes.indices where saved.nodes[index].endpoint.host.hasSuffix(".") {
                state.nodes[index].legacyAbsoluteDNS = true
            }
            return state
        }

        func account(for endpoint: RelayEndpoint) -> String {
            let manual = nodes.first { $0.endpoint == endpoint }
            return endpoint.credentialAccount(legacyAbsoluteDNS: manual?.legacyAbsoluteDNS == true)
        }

        func keyAccount(for endpoint: RelayEndpoint) -> String {
            let account = account(for: endpoint)
            return keyVersions?[account].map { account + "." + $0.uuidString } ?? account
        }
    }

    private let fileURL: URL
    public let secrets: MobileRelaySecretStoring
    private let lock = NSLock()
    private var state: Envelope
    private var damaged = false
    private struct AccountNode {
        let record: MobileRelayNodeRecord
        let credentials: RelayConfiguredCredentials
    }
    private var accountNodes: [AccountNode] = []

    public init(directory: URL? = nil, secrets: MobileRelaySecretStoring = KeychainMobileRelaySecretStore()) {
        let baseDir = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("QuietDeskMobile", isDirectory: true)
        try? FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
        self.fileURL = baseDir.appendingPathComponent("relay_nodes.json")
        self.secrets = secrets
        if let raw = try? Data(contentsOf: fileURL),
           let decoded = try? Envelope.load(raw),
           decoded.nodes.allSatisfy({ $0.accountRelayID == nil }),
           Set(decoded.nodes.map(\.endpoint)).count == decoded.nodes.count {
            self.state = decoded
        } else {
            let empty = Envelope(nodes: [])
            self.state = empty
            damaged = FileManager.default.fileExists(atPath: fileURL.path)
        }
    }

    public static func parseAccessKeyHex(_ raw: String) throws -> Data {
        let key = try PairingKey(code: raw)
        return key.data
    }

    public func replaceAccountNodes(_ configs: [AccountRelayConfig], scope: RelayAccountScope?) {
        guard let scope else {
            lock.withLock { accountNodes = [] }
            return
        }
        var seen = Set<RelayEndpoint>()
        let prepared = configs.compactMap { config -> AccountNode? in
            guard let endpoint = try? config.endpoint(), let credentials = try? config.credentials(scopedTo: scope),
                  seen.insert(endpoint).inserted else { return nil }
            let record = MobileRelayNodeRecord(endpoint: endpoint, customName: config.name,
                                             accountRelayID: credentials.accountRelayID, accountCertSHA256: config.certSHA256)
            return AccountNode(record: record, credentials: credentials)
        }
        lock.withLock { accountNodes = prepared }
    }

    public func nodes() -> [MobileRelayNodeRecord] {
        lock.withLock {
            state.nodes + accountNodes.map(\.record)
        }
    }

    public func node(for endpoint: RelayEndpoint) -> MobileRelayNodeRecord? {
        lock.withLock {
            state.nodes.first { $0.endpoint == endpoint } ?? accountNodes.first { $0.record.endpoint == endpoint }?.record
        }
    }

    public func node(for endpoint: RelayEndpoint, requiring accountRelayID: String?) -> MobileRelayNodeRecord? {
        lock.withLock {
            if let accountRelayID {
                return accountNodes.first { $0.record.endpoint == endpoint && $0.record.accountRelayID == accountRelayID }?.record
            }
            return state.nodes.first { $0.endpoint == endpoint }
        }
    }

    public func credentials(for endpoint: RelayEndpoint, requiring accountRelayID: String? = nil) throws -> RelayConfiguredCredentials? {
        try lock.withLock {
            let synced = accountNodes.first { $0.record.endpoint == endpoint }
            if let accountRelayID {
                guard let synced, synced.record.accountRelayID == accountRelayID else {
                    throw DeskError.invalid("来自账号的中继节点已不可用")
                }
                return synced.credentials
            }
            // A saved manual route must not silently adopt a synced credential.
            guard let manual = state.nodes.first(where: { $0.endpoint == endpoint }), manual.isEnabled else { return nil }
            guard let key = secrets.loadAccessKey(for: state.keyAccount(for: endpoint)) else { return nil }
            let cert = try manual.pinnedCertificateDER.map { try RelayNodeCertificate(data: $0) }
            try cert?.validate(for: endpoint)
            return RelayConfiguredCredentials(accessKey: key, certificate: cert)
        }
    }

    public func loadAccessKeyData(for endpoint: RelayEndpoint) -> Data? {
        try? credentials(for: endpoint)?.accessKey
    }

    public func loadAccessKeyHex(for endpoint: RelayEndpoint) -> String? {
        guard let data = loadAccessKeyData(for: endpoint) else { return nil }
        return data.map { String(format: "%02x", $0) }.joined()
    }

    public func loadCertificate(for endpoint: RelayEndpoint) throws -> RelayNodeCertificate? {
        let manual = lock.withLock { state.nodes.first { $0.endpoint == endpoint } }
        guard let der = manual?.pinnedCertificateDER else { return nil }
        let cert = try RelayNodeCertificate(data: der)
        try cert.validate(for: endpoint)
        return cert
    }

    /// Capture the exact key generation reviewed in the editor. Never expose synced keys for export.
    struct OfflineRevision: Equatable, Sendable {
        let endpoint: RelayEndpoint
        let node: MobileRelayNodeRecord?
        fileprivate let version: UUID?
    }

    private func revisionLocked(_ endpoint: RelayEndpoint) -> OfflineRevision? {
        let node = state.nodes.first { $0.endpoint == endpoint }
        guard !damaged, node?.accountRelayID == nil else { return nil }
        return OfflineRevision(endpoint: endpoint, node: node, version: state.keyVersions?[state.account(for: endpoint)])
    }

    func offlineRevision(_ endpoint: RelayEndpoint) -> OfflineRevision? {
        lock.withLock { revisionLocked(endpoint) }
    }

    func offlineKey(_ revision: OfflineRevision) -> String? {
        lock.withLock {
            guard revision.node != nil, revisionLocked(revision.endpoint) == revision,
                  let data = secrets.loadAccessKey(for: state.keyAccount(for: revision.endpoint)), data.count == 32 else { return nil }
            return data.map { String(format: "%02x", $0) }.joined()
        }
    }

    @discardableResult
    public func upsert(
        endpoint: RelayEndpoint,
        customName: String = "",
        accessKeyHex: String,
        pinnedCertificate: RelayNodeCertificate? = nil,
        peerAssist: RelayPeerAssistMode = .automatic
    ) throws -> MobileRelayNodeRecord {
        try save(endpoint: endpoint, customName: customName, accessKeyHex: accessKeyHex,
                 pinnedCertificate: pinnedCertificate, peerAssist: peerAssist, reviewed: nil)
    }

    @discardableResult
    func save(endpoint: RelayEndpoint, customName: String, accessKeyHex: String,
              pinnedCertificate: RelayNodeCertificate?, peerAssist: RelayPeerAssistMode,
              reviewed: OfflineRevision?) throws -> MobileRelayNodeRecord {
        let keyData = try Self.parseAccessKeyHex(accessKeyHex)
        if let pinnedCertificate {
            try pinnedCertificate.validate(for: endpoint)
        }
        var record = MobileRelayNodeRecord(
            endpoint: endpoint,
            customName: customName,
            pinnedCertificateDER: pinnedCertificate?.der,
            peerAssist: peerAssist
        )
        try lock.withLock {
            if damaged { throw DeskError.invalid(QuietDeskText.text("无法读取本机中继设置，已保留原文件。")) }
            if let reviewed, reviewed.endpoint != endpoint || revisionLocked(endpoint) != reviewed {
                throw DeskError.invalid(QuietDeskText.text("节点已变化，请重新选择。"))
            }
            var next = state
            let oldAccount = state.keyAccount(for: endpoint)
            if let idx = next.nodes.firstIndex(where: { $0.endpoint == endpoint }) {
                record.disabled = next.nodes[idx].disabled
                next.nodes[idx] = record
            } else {
                next.nodes.append(record)
            }
            var versions = next.keyVersions ?? [:]
            versions[state.account(for: endpoint)] = nil
            versions[endpoint.credentialAccount] = UUID()
            next.keyVersions = versions
            let newAccount = next.keyAccount(for: endpoint)
            do {
                try secrets.saveAccessKey(keyData, for: newAccount)
                try persist(next)
            } catch {
                secrets.deleteAccessKey(for: newAccount)
                throw error
            }
            state = next
            secrets.deleteAccessKey(for: oldAccount)
        }
        return record
    }

    func setEnabled(_ enabled: Bool, reviewed: OfflineRevision) throws {
        try lock.withLock {
            guard reviewed == revisionLocked(reviewed.endpoint),
                  let index = state.nodes.firstIndex(where: { $0.endpoint == reviewed.endpoint }) else {
                throw DeskError.invalid(QuietDeskText.text("节点已变化，请重新选择。"))
            }
            var next = state
            next.nodes[index].disabled = enabled ? nil : true
            try persist(next)
            state = next
        }
    }

    public func remove(_ endpoint: RelayEndpoint) throws {
        try remove(endpoint, reviewed: nil)
    }

    func remove(_ endpoint: RelayEndpoint, reviewed: OfflineRevision?) throws {
        try lock.withLock {
            if damaged { throw DeskError.invalid(QuietDeskText.text("无法读取本机中继设置，已保留原文件。")) }
            if let reviewed, reviewed.endpoint != endpoint || revisionLocked(endpoint) != reviewed {
                throw DeskError.invalid(QuietDeskText.text("节点已变化，请重新选择。"))
            }
            guard state.nodes.contains(where: { $0.endpoint == endpoint }) else { return }
            var next = state
            next.nodes.removeAll { $0.endpoint == endpoint }
            next.keyVersions?[state.account(for: endpoint)] = nil
            try persist(next)
            let oldAccount = state.keyAccount(for: endpoint)
            state = next
            secrets.deleteAccessKey(for: oldAccount)
        }
    }

    public static func probeCertificate(endpoint: RelayEndpoint) async throws -> RelayNodeCertificate {
        final class ProbeRetainer: @unchecked Sendable {
            let lock = NSLock()
            var probe: RelayCertificateProbe?
        }
        let retainer = ProbeRetainer()
        return try await withCheckedThrowingContinuation { continuation in
            let probe = RelayCertificateProbe(endpoint: endpoint) { result in
                retainer.lock.withLock { retainer.probe = nil }
                continuation.resume(with: result)
            }
            retainer.lock.withLock { retainer.probe = probe }
            probe.start()
        }
    }

    public func inspectNode(
        endpoint: RelayEndpoint,
        requiring accountRelayID: String? = nil,
        targetDeviceID: UUID? = nil,
        currentAppVersion: String = "0.7.3"
    ) async throws -> (measurement: RelayNodeProbe.Measurement, info: RelayNodeInspector.Info) {
        guard let credentials = try credentials(for: endpoint, requiring: accountRelayID) else {
            throw RelayServiceError.unauthorized
        }
        let measurement = await RelayNodeProbe.measure(endpoint, attempts: 2, timeout: 2.5)
        guard let current = try self.credentials(for: endpoint, requiring: accountRelayID),
              current.accessKey == credentials.accessKey, current.certificate?.der == credentials.certificate?.der,
              current.leafPin == credentials.leafPin else { throw RelayServiceError.unauthorized }
        let infoResult = await RelayNodeInspector.inspect(
            endpoint: endpoint,
            credential: .accessKey(credentials.accessKey),
            trustedCertificate: credentials.certificate,
            leafPin: credentials.leafPin,
            targetDeviceID: targetDeviceID,
            currentAppVersion: currentAppVersion,
            timeout: 4.0
        )
        let info = try infoResult.get()
        return (measurement, info)
    }

    private func persist(_ envelope: Envelope) throws {
        let encoded = try JSONEncoder().encode(envelope)
        #if os(iOS)
        try encoded.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try encoded.write(to: fileURL, options: [.atomic])
        #endif
    }
}
