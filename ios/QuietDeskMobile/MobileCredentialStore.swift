import Foundation
import QuietDeskCore
import Security
#if canImport(UIKit)
import UIKit
#endif

struct MobileAccountMembership: Codable, Equatable, Sendable {
    let server: String
    let accountID: UUID
    let installationID: UUID

    init?(_ snapshot: AccountStateSnapshot?) {
        guard let snapshot, snapshot.phase == .loggedIn, let accountID = snapshot.account?.id else { return nil }
        server = snapshot.server.url
        self.accountID = accountID
        installationID = snapshot.device.uuid
    }
}

public struct MobileIDApproval: Sendable {
    let membership: MobileAccountMembership
    let target: AccountDeviceIdentity
    let credential: ApprovedConnectionCredential
}

/// Pluggable pairing-code secret backend. Production iOS uses the default app Keychain
/// (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, zero paid Keychain Sharing entitlements);
/// automated checks use `InMemoryMobileSecretStore` so host Keychain is never touched.
public protocol MobileSecretStoring: Sendable {
    func savePairingCode(_ code: String, for recordID: UUID) throws
    func loadPairingCode(for recordID: UUID) -> String?
    func deletePairingCode(for recordID: UUID)
    func saveApprovedConnection(_ credential: ApprovedConnectionCredential, for recordID: UUID) throws
    func loadApprovedConnection(for recordID: UUID) -> ApprovedConnectionCredential?
    func deleteApprovedConnection(for recordID: UUID)
    func saveIDApproval(_ approval: MobileIDApproval, for recordID: UUID) throws
    func loadIDApproval(for recordID: UUID) -> MobileIDApproval?
}

public final class KeychainMobileSecretStore: MobileSecretStoring, @unchecked Sendable {
    private let service: String

    public init(service: String = "local.quietdesk.mobile.pairing") {
        self.service = service
    }

    public func savePairingCode(_ code: String, for recordID: UUID) throws {
        let key = try PairingKey(code: code)
        let data = Data(key.code.utf8)
        let account = recordID.uuidString.lowercased()
        let baseQuery: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account
        ]
        let update = [kSecValueData: data] as CFDictionary
        var status = SecItemUpdate(baseQuery as CFDictionary, update)
        if status == errSecItemNotFound {
            var insert = baseQuery
            insert[kSecValueData] = data
            insert[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(insert as CFDictionary, nil)
            if status == errSecDuplicateItem { status = SecItemUpdate(baseQuery as CFDictionary, update) }
        }
        guard status == errSecSuccess else {
            throw DeskError.system("无法保存配对码到系统安全存储", status)
        }
    }

    public func loadPairingCode(for recordID: UUID) -> String? {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: recordID.uuidString.lowercased(),
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let text = String(data: data, encoding: .utf8),
              let valid = try? PairingKey(code: text) else {
            return nil
        }
        return valid.code
    }

    public func deletePairingCode(for recordID: UUID) {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: recordID.uuidString.lowercased()
        ]
        SecItemDelete(query as CFDictionary)
    }

    private struct IDBinding: Codable {
        let membership: MobileAccountMembership
        let target: AccountDeviceIdentity
    }

    private struct StoredApproval: Codable {
        let id: UUID
        let code: String
        var binding: IDBinding?
    }

    private func approvalQuery(_ recordID: UUID) -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: "\(service).approved-connections",
            kSecAttrAccount: recordID.uuidString.lowercased()
        ]
    }

    public func saveApprovedConnection(_ credential: ApprovedConnectionCredential, for recordID: UUID) throws {
        try saveApproval(StoredApproval(id: credential.id, code: credential.key.code), for: recordID)
    }

    public func saveIDApproval(_ approval: MobileIDApproval, for recordID: UUID) throws {
        try saveApproval(StoredApproval(id: approval.credential.id, code: approval.credential.key.code,
                                        binding: IDBinding(membership: approval.membership, target: approval.target)), for: recordID)
    }

    private func saveApproval(_ approval: StoredApproval, for recordID: UUID) throws {
        let data = try JSONEncoder().encode(approval)
        let query = approvalQuery(recordID)
        var status = SecItemUpdate(query as CFDictionary, [kSecValueData: data] as CFDictionary)
        if status == errSecItemNotFound {
            var insert = query
            insert[kSecValueData] = data
            insert[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(insert as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw DeskError.system("无法保存已获准设备的凭据", status)
        }
    }

    public func loadApprovedConnection(for recordID: UUID) -> ApprovedConnectionCredential? {
        guard let stored = loadApproval(for: recordID), stored.binding == nil,
              let key = try? PairingKey(code: stored.code) else { return nil }
        return ApprovedConnectionCredential(id: stored.id, key: key)
    }

    public func loadIDApproval(for recordID: UUID) -> MobileIDApproval? {
        guard let stored = loadApproval(for: recordID), let binding = stored.binding,
              let key = try? PairingKey(code: stored.code) else { return nil }
        return MobileIDApproval(membership: binding.membership, target: binding.target,
                                credential: .init(id: stored.id, key: key))
    }

    private func loadApproval(for recordID: UUID) -> StoredApproval? {
        var query = approvalQuery(recordID)
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return try? JSONDecoder().decode(StoredApproval.self, from: data)
    }

    public func deleteApprovedConnection(for recordID: UUID) {
        SecItemDelete(approvalQuery(recordID) as CFDictionary)
    }
}

public final class InMemoryMobileSecretStore: MobileSecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var map: [UUID: String] = [:]
    private var approvals: [UUID: ApprovedConnectionCredential] = [:]
    private var idApprovals: [UUID: MobileIDApproval] = [:]

    public init() {}

    public func savePairingCode(_ code: String, for recordID: UUID) throws {
        let key = try PairingKey(code: code)
        lock.withLock { map[recordID] = key.code }
    }

    public func loadPairingCode(for recordID: UUID) -> String? {
        lock.withLock { map[recordID] }
    }

    public func deletePairingCode(for recordID: UUID) {
        lock.withLock { _ = map.removeValue(forKey: recordID) }
    }

    public func saveApprovedConnection(_ credential: ApprovedConnectionCredential, for recordID: UUID) throws {
        lock.withLock {
            idApprovals.removeValue(forKey: recordID)
            approvals[recordID] = credential
        }
    }

    public func loadApprovedConnection(for recordID: UUID) -> ApprovedConnectionCredential? {
        lock.withLock { approvals[recordID] }
    }

    public func deleteApprovedConnection(for recordID: UUID) {
        lock.withLock {
            approvals.removeValue(forKey: recordID)
            idApprovals.removeValue(forKey: recordID)
        }
    }

    public func saveIDApproval(_ approval: MobileIDApproval, for recordID: UUID) throws {
        lock.withLock {
            approvals.removeValue(forKey: recordID)
            idApprovals[recordID] = approval
        }
    }

    public func loadIDApproval(for recordID: UUID) -> MobileIDApproval? {
        lock.withLock { idApprovals[recordID] }
    }
}

enum MobileAccountStorageKey {
    static func loadOrCreate() throws -> Data {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: "local.quietdesk.mobile.account",
            kSecAttrAccount: "kernel.storage"
        ]
        var fetch = query
        fetch[kSecReturnData] = true
        fetch[kSecMatchLimit] = kSecMatchLimitOne
        return try loadOrCreate(read: {
            var value: CFTypeRef?
            let status = SecItemCopyMatching(fetch as CFDictionary, &value)
            return (status, value as? Data)
        }, add: { key in
            var entry = query
            entry[kSecValueData] = key
            entry[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            return SecItemAdd(entry as CFDictionary, nil)
        })
    }

    static func loadOrCreate(read: () -> (OSStatus, Data?), add: (Data) -> OSStatus) throws -> Data {
        func existing(_ status: OSStatus, _ data: Data?) throws -> Data {
            switch status {
            case errSecSuccess:
                guard let data, data.count == 32 else {
                    throw DeskError.invalid("账号存储密钥无效")
                }
                return data
            case errSecInteractionNotAllowed, errSecNotAvailable:
                throw DeskError.system("请先解锁设备以读取账号存储密钥", status)
            default:
                throw DeskError.system("无法读取账号存储密钥", status)
            }
        }
        let (status, data) = read()
        guard status == errSecItemNotFound else { return try existing(status, data) }
        var key = Data(count: 32)
        let random = key.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
        guard random == errSecSuccess else {
            throw DeskError.system("无法生成账号存储密钥", random)
        }
        let saved = add(key)
        if saved == errSecDuplicateItem {
            let (status, data) = read()
            return try existing(status, data)
        }
        guard saved == errSecSuccess else {
            throw DeskError.system("无法保存账号存储密钥", saved)
        }
        return key
    }
}

/// Persists non-secret `ConnectionRecord` entries and the viewer's stable `DeviceIdentity`.
public final class MobileDeviceStore: @unchecked Sendable {
    private struct StoredEnvelope: Codable {
        var viewerDeviceID: UUID
        var records: [ConnectionRecord]
        var tcpOnlyRecordIDs: Set<UUID>
        var approvalRecordIDs: Set<UUID>?
        var pairingSlots: [UUID: UUID]?
        var approvalSlots: [UUID: UUID]?

        func pairingSlot(_ id: UUID) -> UUID { pairingSlots?[id] ?? id }
        func approvalSlot(_ id: UUID) -> UUID { approvalSlots?[id] ?? id }
    }

    private let fileURL: URL
    private let secrets: MobileSecretStoring
    let loadError: Error?
    private let lock = NSLock()
    private var state: StoredEnvelope

    public init(directory: URL? = nil, secrets: MobileSecretStoring = KeychainMobileSecretStore()) {
        let baseDir = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("QuietDeskMobile", isDirectory: true)
        self.fileURL = baseDir.appendingPathComponent("devices.json")
        self.secrets = secrets
        let empty = StoredEnvelope(viewerDeviceID: UUID(), records: [], tcpOnlyRecordIDs: [])
        do {
            let state: StoredEnvelope
            do {
                state = try JSONDecoder().decode(StoredEnvelope.self, from: Data(contentsOf: fileURL))
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
                try Self.persist(empty, to: fileURL)
                state = empty
            }
            self.state = state
            self.loadError = nil
        } catch {
            self.state = empty
            self.loadError = error
        }
    }

    public var localIdentity: DeviceIdentity {
        let id = lock.withLock { state.viewerDeviceID }
        #if canImport(UIKit)
        let rawName = UIDevice.current.name
        #else
        let rawName = Host.current().localizedName ?? "QuietDesk Mobile"
        #endif
        return DeviceIdentity(id: id, name: rawName)
    }

    public func records() -> [ConnectionRecord] {
        lock.withLock {
            state.records.sorted { $0.lastConnected > $1.lastConnected }
        }
    }

    public func isTCPOnly(_ id: UUID) -> Bool {
        lock.withLock { state.tcpOnlyRecordIDs.contains(id) }
    }

    public func usesConnectionApproval(_ id: UUID) -> Bool {
        lock.withLock { state.approvalRecordIDs?.contains(id) == true }
    }

    public func loadPairingCode(for id: UUID) -> String? {
        lock.withLock {
            guard state.records.contains(where: { $0.id == id }) else { return nil }
            return secrets.loadPairingCode(for: state.pairingSlot(id))
        }
    }

    public func loadApprovedConnection(for id: UUID) -> ApprovedConnectionCredential? {
        lock.withLock {
            guard state.approvalRecordIDs?.contains(id) == true else { return nil }
            return secrets.loadApprovedConnection(for: state.approvalSlot(id))
        }
    }

    public func loadIDApproval(for id: UUID) -> MobileIDApproval? {
        lock.withLock {
            guard state.records.contains(where: { $0.id == id && AccountAddress.hasPrefix($0.address) }) else { return nil }
            return secrets.loadIDApproval(for: state.approvalSlot(id))
        }
    }

    public func saveApprovedConnection(_ credential: ApprovedConnectionCredential, for recordID: UUID) throws {
        try lock.withLock {
            if let loadError { throw loadError }
            guard state.approvalRecordIDs?.contains(recordID) == true else {
                throw DeskError.invalid("连接记录已更改，请重新发起连接")
            }
            try secrets.saveApprovedConnection(credential, for: state.approvalSlot(recordID))
        }
    }

    @discardableResult
    public func upsert(
        id: UUID? = nil,
        address: String,
        port: UInt16,
        name: String,
        customName: String? = nil,
        code: String,
        tcpOnly: Bool = false,
        videoSettings: StreamSettings? = nil,
        relay: RelayConnectionInfo? = nil,
        deviceID: UUID? = nil,
        wakeOnLAN: WakeOnLANConfiguration? = nil,
        resetApproval: Bool = false,
        accountRelayID: String? = nil,
        replaceRelaySource: Bool = false,
        idApproval: MobileIDApproval? = nil,
        replaceIDApproval: Bool = false
    ) throws -> ConnectionRecord {
        let trimmedAddress = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let accountAddress = try AccountAddress.parsed(trimmedAddress)
        let normalizedAddress = accountAddress?.canonicalAddress ?? trimmedAddress
        let relayOnly = relay?.strategy == .relay
        guard (!normalizedAddress.isEmpty && port > 0) || relayOnly else {
            throw DeskError.invalid("请填写有效的直连地址与端口，或选择通过中继节点连接")
        }
        let effectivePort: UInt16 = accountAddress != nil ? 5908 : (port > 0 ? port : 5908)
        let normalizedCode = code.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = accountAddress != nil || normalizedCode.isEmpty ? nil : try PairingKey(code: normalizedCode)

        return try lock.withLock {
            if let loadError { throw loadError }
            let existingIndex = state.records.firstIndex { rec in
                if let id { return rec.id == id }
                if accountAddress == nil, let deviceID, rec.deviceID == deviceID { return true }
                if let r = relay, rec.relay?.deviceID == r.deviceID { return true }
                return !normalizedAddress.isEmpty
                    && rec.address.caseInsensitiveCompare(normalizedAddress) == .orderedSame
                    && rec.port == effectivePort
            }
            if replaceIDApproval {
                let current = existingIndex.map { state.records[$0] }
                guard accountAddress != nil, current?.id == id,
                      current == nil || current?.address == normalizedAddress,
                      current?.deviceID == nil || current?.deviceID == deviceID,
                      idApproval == nil || (idApproval?.target.uuid == deviceID && idApproval?.target.nid == accountAddress?.nid) else {
                    throw DeskError.invalid("连接记录已更改，请重新发起连接")
                }
            }
            let recordID = existingIndex.map { state.records[$0].id } ?? id ?? UUID()
            var next = state
            let oldPairingSlot = state.pairingSlot(recordID)
            let oldApprovalSlot = state.approvalSlot(recordID)
            var stagedPairing: UUID?
            var stagedIDApproval: UUID?
            var retirePairing = false
            var retireApproval = false
            if accountAddress != nil {
                next.approvalRecordIDs?.remove(recordID)
                if replaceIDApproval {
                    let slot = UUID()
                    if let idApproval {
                        try secrets.saveIDApproval(idApproval, for: slot)
                        stagedIDApproval = slot
                    }
                    next.approvalSlots = next.approvalSlots ?? [:]
                    next.approvalSlots?[recordID] = slot
                    retireApproval = true
                }
            } else if let key {
                let slot = UUID()
                try secrets.savePairingCode(key.code, for: slot)
                stagedPairing = slot
                next.pairingSlots = next.pairingSlots ?? [:]
                next.pairingSlots?[recordID] = slot
                next.approvalRecordIDs?.remove(recordID)
                retirePairing = true
                retireApproval = true
            } else {
                next.pairingSlots = next.pairingSlots ?? [:]
                next.pairingSlots?[recordID] = UUID()
                retirePairing = true
                let destinationChanged = existingIndex.map { index in
                    let current = state.records[index]
                    return current.address.caseInsensitiveCompare(normalizedAddress) != .orderedSame
                        || current.port != effectivePort
                        || current.relay?.endpoint != relay?.endpoint
                        || current.relay?.deviceID != relay?.deviceID
                        || (replaceRelaySource && current.accountRelayID != accountRelayID)
                } ?? false
                if resetApproval || destinationChanged {
                    retireApproval = true
                }
                if next.approvalRecordIDs == nil { next.approvalRecordIDs = [] }
                next.approvalRecordIDs?.insert(recordID)
            }
            if retireApproval && !replaceIDApproval {
                next.approvalSlots = next.approvalSlots ?? [:]
                next.approvalSlots?[recordID] = UUID()
            }
            let alias = customName?.trimmingCharacters(in: .whitespacesAndNewlines)
            let record: ConnectionRecord
            if let existingIndex {
                var updated = state.records[existingIndex]
                updated.address = normalizedAddress
                updated.port = effectivePort
                if !name.isEmpty { updated.name = name }
                if let alias { updated.customName = alias.isEmpty ? nil : alias }
                updated.lastConnected = Date()
                if let videoSettings { updated.videoSettings = videoSettings }
                let existingScope = relay != nil && updated.relay?.endpoint == relay?.endpoint ? updated.accountRelayID : nil
                updated.relay = relay
                updated.accountRelayID = replaceRelaySource ? accountRelayID : existingScope ?? accountRelayID
                if let deviceID { updated.deviceID = deviceID }
                if let wakeOnLAN { updated.wakeOnLAN = wakeOnLAN }
                next.records[existingIndex] = updated
                record = updated
            } else {
                let fallbackTitle = normalizedAddress.isEmpty
                    ? (relay.map { "中继设备 \($0.deviceID.uuidString.prefix(8))" } ?? "远程桌面")
                    : normalizedAddress
                var created = ConnectionRecord(
                    id: recordID,
                    address: normalizedAddress,
                    port: effectivePort,
                    name: name.isEmpty ? fallbackTitle : name,
                    lastConnected: Date(),
                    videoSettings: videoSettings,
                    relay: relay,
                    deviceID: deviceID,
                    wakeOnLAN: wakeOnLAN,
                    accountRelayID: accountRelayID
                )
                if let alias, !alias.isEmpty { created.customName = alias }
                next.records.insert(created, at: 0)
                record = created
            }
            if tcpOnly { next.tcpOnlyRecordIDs.insert(recordID) }
            else { next.tcpOnlyRecordIDs.remove(recordID) }
            do {
                try commitLocked(next)
            } catch {
                if let stagedPairing { secrets.deletePairingCode(for: stagedPairing) }
                if let stagedIDApproval { secrets.deleteApprovedConnection(for: stagedIDApproval) }
                throw error
            }
            if retirePairing { secrets.deletePairingCode(for: oldPairingSlot) }
            if retireApproval { secrets.deleteApprovedConnection(for: oldApprovalSlot) }
            return record
        }
    }

    func renameAccountRecordIfUnchanged(recordID: UUID, address: AccountAddress, deviceID: UUID?,
                                        customName: String?, snapshot: AccountStateSnapshot?) throws -> ConnectionRecord? {
        guard let snapshot, snapshot.phase == .loggedIn else { throw DeskError.invalid("请先登录账号") }
        return try lock.withLock {
            if let loadError { throw loadError }
            guard let index = state.records.firstIndex(where: { $0.id == recordID }),
                  state.records[index].deviceID == deviceID else {
                throw DeskError.invalid("连接记录已更改，请重新发起连接")
            }
            guard try AccountAddress.parsed(state.records[index].address) == address else { return nil }
            if let peer = snapshot.devices.first(where: { $0.nid == address.nid }),
               peer.isSelf || (deviceID != nil && peer.uuid != deviceID) {
                throw DeskError.invalid("连接记录已更改，请重新发起连接")
            }
            var next = state
            let alias = customName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            next.records[index].customName = alias.isEmpty ? nil : alias
            if next.records[index] != state.records[index] { try commitLocked(next) }
            return next.records[index]
        }
    }

    /// Saving a signed-in directory device is an address bookmark. No session credentials are retained.
    func saveDirectoryDevice(_ peer: AccountPeerState) throws -> ConnectionRecord {
        let address = try AccountAddress(nid: peer.nid).canonicalAddress
        return try lock.withLock {
            if let loadError { throw loadError }
            guard !peer.isSelf, !state.records.contains(where: {
                peer.matchesSavedDeviceID($0.deviceID) || $0.address.caseInsensitiveCompare(address) == .orderedSame
            }) else { throw DeskError.invalid(QuietDeskText.text("已存在相同设备或地址，原有记录保持不变")) }
            let record = ConnectionRecord(address: address, port: 5908, name: peer.name.isEmpty ? address : peer.name,
                                          lastConnected: Date(), deviceID: peer.uuid)
            var next = state
            next.records.insert(record, at: 0)
            try commitLocked(next)
            return record
        }
    }

    /// A Bonjour advertisement can suggest an endpoint but cannot authorize a write.
    /// A saved entry is compared in full so a delayed approval cannot overwrite edits.
    func saveVerifiedNearby(_ host: DiscoveredLANHost, authenticatedID id: UUID, name: String,
                            matching previous: ConnectionRecord?, approval: ApprovedConnectionCredential?,
                            updateAddress: Bool = true) throws -> ConnectionRecord {
        try lock.withLock {
            if let loadError { throw loadError }
            guard host.port > 0, !host.host.isEmpty, !AccountAddress.hasPrefix(host.host),
                  host.deviceID == nil || host.deviceID == id, id != state.viewerDeviceID else {
                throw DeskError.invalid("对端返回的设备身份无效")
            }
            var next = state
            let record: ConnectionRecord
            if var current = previous {
                guard let index = state.records.firstIndex(of: current),
                      !AccountAddress.hasPrefix(current.address), current.relay?.strategy != .relay,
                      current.deviceID == nil || current.deviceID == id,
                      current.matches(address: host.host, port: host.port) || (current.deviceID == id && host.deviceID == id),
                      approval == nil || state.approvalRecordIDs?.contains(current.id) == true else {
                    throw DeskError.invalid("连接记录已更改，请重新发起连接")
                }
                if updateAddress {
                    current.address = host.host
                    current.port = host.port
                }
                current.deviceID = id
                current.lastConnected = Date()
                if !name.isEmpty { current.name = name }
                next.records[index] = current
                record = current
            } else {
                guard approval != nil, updateAddress,
                      !state.records.contains(where: { $0.deviceID == id || $0.matches(address: host.host, port: host.port) }) else {
                    throw DeskError.invalid("已存在相同设备或地址，原有记录保持不变")
                }
                record = ConnectionRecord(address: host.host, port: host.port,
                    name: name.isEmpty ? host.serviceName : name, lastConnected: Date(), deviceID: id)
                next.records.insert(record, at: 0)
                next.approvalRecordIDs = next.approvalRecordIDs ?? []
                next.approvalRecordIDs?.insert(record.id)
            }
            let prior = state.approvalSlot(record.id)
            if let approval {
                let slot = UUID()
                try secrets.saveApprovedConnection(approval, for: slot)
                next.approvalSlots = next.approvalSlots ?? [:]
                next.approvalSlots?[record.id] = slot
            }
            do { try commitLocked(next) }
            catch {
                if approval != nil { secrets.deleteApprovedConnection(for: next.approvalSlot(record.id)) }
                throw error
            }
            if previous != nil && approval != nil { secrets.deleteApprovedConnection(for: prior) }
            return record
        }
    }

    public func updateConfirmedHost(
        recordID: UUID,
        remoteName: String,
        remoteDeviceID: UUID?,
        remoteRelayDeviceID: UUID? = nil,
        remoteRelayNodeDigests: [String]? = nil
    ) throws {
        try lock.withLock {
            if let loadError { throw loadError }
            guard let idx = state.records.firstIndex(where: { $0.id == recordID }) else { return }
            var next = state
            if !remoteName.isEmpty { next.records[idx].name = remoteName }
            if let remoteDeviceID { next.records[idx].deviceID = remoteDeviceID }
            if let remoteRelayDeviceID { next.records[idx].knownRelayDeviceID = remoteRelayDeviceID }
            if let remoteRelayNodeDigests { next.records[idx].hostRelayNodeDigests = remoteRelayNodeDigests }
            next.records[idx].lastConnected = Date()
            try commitLocked(next)
        }
    }

    public func remove(_ id: UUID) throws {
        try lock.withLock {
            if let loadError { throw loadError }
            var next = state
            next.records.removeAll { $0.id == id }
            next.tcpOnlyRecordIDs.remove(id)
            next.approvalRecordIDs?.remove(id)
            next.pairingSlots?.removeValue(forKey: id)
            next.approvalSlots?.removeValue(forKey: id)
            let pairingSlot = state.pairingSlot(id), approvalSlot = state.approvalSlot(id)
            try commitLocked(next)
            secrets.deletePairingCode(for: pairingSlot)
            secrets.deleteApprovedConnection(for: approvalSlot)
        }
    }

    private func commitLocked(_ next: StoredEnvelope) throws {
        try Self.persist(next, to: fileURL)
        state = next
    }

    private static func persist(_ state: StoredEnvelope, to fileURL: URL) throws {
        let encoded = try JSONEncoder().encode(state)
        #if os(iOS)
        try encoded.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try encoded.write(to: fileURL, options: [.atomic])
        #endif
    }
}

/// The lock screen password of one controlled computer, kept for automatic unlocking.
/// It stays in this device's Keychain and is removed when automatic unlocking is switched off.
enum MobileUnlockPasswordStore {
    private static func query(_ device: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "local.quietdesk.mobile.remote-unlock", kSecAttrAccount: device]
    }

    static func save(_ password: String, for device: String) throws {
        try SessionUnlockRequest.validate(password)
        let update = [kSecValueData: Data(password.utf8)] as CFDictionary
        var status = SecItemUpdate(query(device) as CFDictionary, update)
        if status == errSecItemNotFound {
            var insert = query(device)
            insert[kSecValueData] = Data(password.utf8)
            insert[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            status = SecItemAdd(insert as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw DeskError.system("无法保存锁屏密码到系统安全存储", status) }
    }

    static func load(for device: String) -> String? {
        var request = query(device)
        request[kSecReturnData] = true
        request[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func remove(for device: String) { SecItemDelete(query(device) as CFDictionary) }
}
