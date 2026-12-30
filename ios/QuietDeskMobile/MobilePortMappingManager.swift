import Combine
import Foundation
import QuietDeskCore

public struct MobilePortMappingRule: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var title: String
    public var deviceRecordID: UUID
    public var accountDeviceID: UUID?
    public var targetHost: String
    public var targetPort: UInt16
    public var localPort: UInt16

    public init(
        id: UUID = UUID(),
        title: String = "",
        deviceRecordID: UUID,
        targetHost: String,
        targetPort: UInt16,
        localPort: UInt16,
        accountDeviceID: UUID? = nil
    ) {
        self.id = id
        self.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        self.deviceRecordID = deviceRecordID
        self.accountDeviceID = accountDeviceID
        self.targetHost = targetHost.trimmingCharacters(in: .whitespacesAndNewlines)
        self.targetPort = targetPort
        self.localPort = localPort
    }

    public var displayTitle: String {
        title.isEmpty ? "\(targetHost):\(targetPort)" : title
    }
}

/// Manages local `127.0.0.1:<port>` TCP port mappings on iOS/iPadOS over Direct LAN,
/// Self-Hosted Relay, or Account Relay routes.
@MainActor
public final class MobilePortMappingManager: ObservableObject {
    private struct Envelope: Codable {
        var rules: [MobilePortMappingRule]
    }

    private final class ActiveEntry {
        let viewer: PortMappingViewer
        var relayBridge: RelayViewerBridge?
        let accountRoute: MobileAccountRoute?

        init(
            viewer: PortMappingViewer,
            relayBridge: RelayViewerBridge? = nil,
            accountRoute: MobileAccountRoute? = nil
        ) {
            self.viewer = viewer
            self.relayBridge = relayBridge
            self.accountRoute = accountRoute
        }
    }

    @Published public private(set) var rules: [MobilePortMappingRule] = []
    @Published public private(set) var states: [UUID: PortMappingState] = [:]

    public let traffic = PortMappingTraffic()
    private let fileURL: URL
    private let deviceStore: MobileDeviceStore
    private let relayStore: MobileRelayStore?
    private let account: MobileAccountManager?
    private var accountObservation: AnyCancellable?
    private var knownAccountRevocations: [UUID: Int64] = [:]
    private var pendingAccount: [UUID: (device: UUID, task: Task<Void, Never>)] = [:]
    private var active: [UUID: ActiveEntry] = [:]

    public init(
        directory: URL? = nil,
        deviceStore: MobileDeviceStore,
        relayStore: MobileRelayStore? = nil,
        account: MobileAccountManager? = nil
    ) {
        let baseDir = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("QuietDeskMobile", isDirectory: true)
        try? FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
        self.fileURL = baseDir.appendingPathComponent("port_mappings.json")
        self.deviceStore = deviceStore
        self.relayStore = relayStore
        self.account = account
        if let raw = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode(Envelope.self, from: raw) {
            self.rules = decoded.rules
        }
        accountObservation = account?.$snapshot.sink { [weak self] state in
            Task { @MainActor [weak self] in self?.applyAccountState(state) }
        }
    }

    deinit {
        for request in pendingAccount.values { request.task.cancel() }
    }

    @discardableResult
    public func upsertRule(
        existingID: UUID? = nil,
        title: String = "",
        deviceRecordID: UUID,
        targetHost: String,
        targetPort: UInt16,
        localPort: UInt16,
        accountDeviceID: UUID? = nil
    ) throws -> MobilePortMappingRule {
        let target = try PortMappingTarget(host: targetHost, port: targetPort)
        let rule = MobilePortMappingRule(
            id: existingID ?? UUID(),
            title: title,
            deviceRecordID: deviceRecordID,
            targetHost: target.host,
            targetPort: target.port,
            localPort: localPort,
            accountDeviceID: accountDeviceID
        )
        if let idx = rules.firstIndex(where: { $0.id == rule.id }) {
            stopRule(rule.id)
            rules[idx] = rule
        } else {
            rules.append(rule)
        }
        persist()
        return rule
    }

    public func deleteRule(_ id: UUID) {
        stopRule(id)
        rules.removeAll { $0.id == id }
        states.removeValue(forKey: id)
        persist()
    }

    public func startRule(_ id: UUID) {
        guard active[id] == nil, pendingAccount[id] == nil,
              let rule = rules.first(where: { $0.id == id }) else { return }
        if let accountDevice = rule.accountDeviceID {
            startAccountRule(rule, device: accountDevice)
            return
        }
        guard let record = deviceStore.records().first(where: { $0.id == rule.deviceRecordID }) else {
            states[id] = .failed("未找到关联的远端设备记录")
            return
        }
        if AccountAddress.hasPrefix(record.address) {
            guard let address = try? AccountAddress.parsed(record.address),
                  let device = account?.snapshot?.devices.first(where: { $0.nid == address.nid }) else {
                states[id] = .failed("未在本账号目录中找到该设备")
                return
            }
            startAccountRule(rule, device: device.uuid)
            return
        }
        guard let code = deviceStore.loadPairingCode(for: record.id),
              let key = try? PairingKey(code: code) else {
            states[id] = .failed("缺少该设备的配对码，请先在设备列表中填写配对码")
            return
        }

        let target: PortMappingTarget
        do {
            target = try PortMappingTarget(host: rule.targetHost, port: rule.targetPort)
        } catch {
            states[id] = .failed(error.localizedDescription)
            return
        }

        states[id] = .authorizing
        let localDeviceID = deviceStore.localIdentity.id

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                var dialHost = record.address
                var dialPort = record.port
                var relayBridge: RelayViewerBridge?

                if let relay = record.relay, (relay.strategy == .relay || record.address.isEmpty) {
                    guard let relayStore = self.relayStore,
                          let credentials = try relayStore.credentials(for: relay.endpoint, requiring: record.accountRelayID) else {
                        throw DeskError.invalid("未配置中继节点 \(relay.endpoint.address) 的接入密钥")
                    }
                    let rb = try RelayViewerBridge(
                        endpoint: relay.endpoint,
                        credential: .accessKey(credentials.accessKey),
                        deviceID: relay.deviceID,
                        udpEnabled: false,
                        trustedCertificate: credentials.certificate,
                        leafPin: credentials.leafPin,
                        peerAssist: .off
                    )
                    final class OnceBox: @unchecked Sendable {
                        let lock = NSLock()
                        var resumed = false
                        func claim() -> Bool {
                            lock.withLock {
                                guard !resumed else { return false }
                                resumed = true
                                return true
                            }
                        }
                    }
                    let once = OnceBox()
                    let readyPort: UInt16 = try await withCheckedThrowingContinuation { cont in
                        rb.onReady = { port in
                            if once.claim() { cont.resume(returning: port) }
                        }
                        rb.onClose = { err in
                            if once.claim() { cont.resume(throwing: err) }
                        }
                        rb.start()
                    }
                    relayBridge = rb
                    dialHost = "127.0.0.1"
                    dialPort = readyPort
                }

                let viewer = try PortMappingViewer(
                    host: dialHost,
                    port: dialPort,
                    key: key,
                    target: target,
                    localPort: rule.localPort,
                    traffic: self.traffic,
                    deviceID: localDeviceID,
                    outboundProxy: relayBridge == nil ? try OutboundProxyRouting.proxy(.direct) : nil
                )
                self.install(ActiveEntry(viewer: viewer, relayBridge: relayBridge), for: id)
            } catch {
                self.states[id] = .failed(error.localizedDescription)
            }
        }
    }

    private func startAccountRule(_ rule: MobilePortMappingRule, device: UUID) {
        guard let account, account.snapshot?.phase == .loggedIn else {
            states[rule.id] = .failed("请先登录账号")
            return
        }
        let target: PortMappingTarget
        do {
            target = try PortMappingTarget(host: rule.targetHost, port: rule.targetPort)
        } catch {
            states[rule.id] = .failed(error.localizedDescription)
            return
        }
        let id = rule.id
        states[id] = .authorizing
        let task = Task { @MainActor [weak self] in
            do {
                let route = try await account.openRoute(to: device, tool: .init(.port))
                guard let self, !Task.isCancelled, self.pendingAccount[id] != nil else {
                    route.close()
                    return
                }
                self.pendingAccount.removeValue(forKey: id)
                do {
                    let viewer = try PortMappingViewer(host: route.endpoint.host, port: route.endpoint.port,
                                                       key: route.credential.pairingKey, target: target,
                                                       localPort: rule.localPort, traffic: self.traffic,
                                                       deviceID: self.deviceStore.localIdentity.id,
                                                       outboundProxy: route.isDirect ? try OutboundProxyRouting.proxy(.direct) : nil)
                    self.install(ActiveEntry(viewer: viewer, accountRoute: route), for: id)
                } catch {
                    route.close()
                    self.states[id] = .failed(error.localizedDescription)
                }
            } catch {
                guard let self, !Task.isCancelled, self.pendingAccount.removeValue(forKey: id) != nil else { return }
                self.states[id] = .failed(error.localizedDescription)
            }
        }
        pendingAccount[id] = (device, task)
    }

    private func install(_ entry: ActiveEntry, for id: UUID) {
        active[id] = entry
        entry.viewer.onState = { [weak self, weak entry] state in
            Task { @MainActor [weak self, weak entry] in
                guard let self, let entry, self.active[id] === entry else { return }
                self.states[id] = state
                switch state {
                case .failed, .stopped:
                    self.active.removeValue(forKey: id)
                    self.closeRoutes(entry)
                default:
                    break
                }
            }
        }
        entry.viewer.start()
    }

    private func closeRoutes(_ entry: ActiveEntry) {
        entry.relayBridge?.stop()
        entry.accountRoute?.close()
    }

    private func applyAccountState(_ snapshot: AccountStateSnapshot?) {
        guard let snapshot else { return }
        let newlyRevoked = snapshot.revocations(newerThan: knownAccountRevocations)
        knownAccountRevocations = snapshot.revocationCutoffs
        let present = Set(snapshot.devices.map(\.uuid))
        func unavailable(_ id: UUID) -> Bool {
            snapshot.phase != .loggedIn || newlyRevoked.contains(id) || !present.contains(id)
        }
        let pending = pendingAccount.filter { unavailable($0.value.device) }
        let established = active.filter { item in
            guard let route = item.value.accountRoute else { return false }
            return unavailable(route.target.uuid)
        }
        for id in Set(pending.keys).union(established.keys) { stopRule(id) }
    }

    public func stopRule(_ id: UUID) {
        pendingAccount.removeValue(forKey: id)?.task.cancel()
        guard let entry = active.removeValue(forKey: id) else {
            states[id] = .stopped
            return
        }
        entry.viewer.stop()
        closeRoutes(entry)
        states[id] = .stopped
    }

    public func stopAll() {
        for id in Set(active.keys).union(pendingAccount.keys) {
            stopRule(id)
        }
    }

    public func isActive(_ id: UUID) -> Bool {
        active[id] != nil || pendingAccount[id] != nil
    }

    private func persist() {
        guard let encoded = try? JSONEncoder().encode(Envelope(rules: rules)) else { return }
        #if os(iOS)
        try? encoded.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try? encoded.write(to: fileURL, options: [.atomic])
        #endif
    }
}
