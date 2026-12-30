#if os(iOS)
import Combine
import QuietDeskCore
import SwiftUI
import UIKit

@main
struct QuietDeskMobileApp: App {
    @StateObject private var viewModel = MobileHomeViewModel()

    init() { OutboundProxySettings.install() }

    var body: some Scene {
        WindowGroup {
            MobileRootView(viewModel: viewModel)
        }
    }
}

/// Launch options are values scoped to a single connection or its retry.
struct MobileConnectionMode: Hashable {
    var viewOnly = false
    var applicationOnly = false
    var files = false
    static let desktop = Self()
}

@MainActor
final class MobileHomeViewModel: ObservableObject {
    @Published var savedRecords: [ConnectionRecord] = []
    @Published var relayNodes: [MobileRelayNodeRecord] = []
    @Published var discoveredHosts: [DiscoveredLANHost] = []
    @Published var searchText: String = ""
    @Published var alertMessage: String?
    @Published var activeSession: MobileViewerSession?

    let store: MobileDeviceStore
    let relayStore: MobileRelayStore
    let account: MobileAccountManager
    let portMappings: MobilePortMappingManager
    let updater: MobileUpdateManager
    private let scanner: BonjourLANScanner
    private var accountRelayObservation: AnyCancellable?

    init(
        store: MobileDeviceStore = MobileDeviceStore(),
        relayStore: MobileRelayStore = MobileRelayStore(),
        discoverNearby: Bool = true
    ) {
        self.store = store
        self.relayStore = relayStore
        let account = MobileAccountManager()
        self.account = account
        self.portMappings = MobilePortMappingManager(
            deviceStore: store,
            relayStore: relayStore,
            account: account
        )
        self.updater = MobileUpdateManager()
        self.scanner = BonjourLANScanner(excludedDeviceID: store.localIdentity.id)
        self.savedRecords = store.records()
        self.alertMessage = store.loadError?.localizedDescription
        self.relayNodes = relayStore.nodes()
        accountRelayObservation = account.$snapshot.sink { [weak self] snapshot in
            self?.applyAccountRelays(snapshot)
        }

        scanner.onUpdate = { [weak self] hosts in
            Task { @MainActor [weak self] in
                self?.discoveredHosts = hosts
            }
        }
        if discoverNearby { scanner.start() }
    }

    deinit {
        scanner.stop()
    }

    private func applyAccountRelays(_ snapshot: AccountStateSnapshot?) {
        relayStore.replaceAccountNodes(snapshot?.relayConfigs ?? [], scope: RelayAccountScope(snapshot))
        let nodes = relayStore.nodes()
        if nodes != relayNodes { relayNodes = nodes }
    }

    func reload() {
        savedRecords = store.records()
        relayNodes = relayStore.nodes()
    }

    private func present(_ session: MobileViewerSession, mode: MobileConnectionMode) {
        session.touchMode = MobileInputPreferences.read().trackpad ? .trackpad : .directTouch
        session.viewOnly = mode.viewOnly || mode.files
        session.openFilesWhenReady = mode.files
        activeSession = session
    }

    func connectNearby(_ host: DiscoveredLANHost, matching record: ConnectionRecord?, mode: MobileConnectionMode = .desktop) {
        guard discoveredHosts.contains(host) else {
            alertMessage = "设备状态已变化，请刷新后重试。"
            return
        }
        do {
            let nearby = try MobileNearbySession(host, saved: record)
            if let record {
                connectSaved(record, nearby: nearby, mode: mode)
            } else {
                let session = MobileViewerSession(store: store, portMappingTraffic: portMappings.traffic)
                present(session, mode: mode)
                let target = MobileViewerSession.Target(displayTitle: host.serviceName, host: host.host, port: host.port,
                                                         key: nil, applicationOnly: mode.applicationOnly)
                session.start(target, idAddress: nil, secret: nil, nearby: nearby)
            }
        } catch { alertMessage = error.localizedDescription }
    }

    func connectSaved(_ record: ConnectionRecord, nearby: MobileNearbySession? = nil, mode: MobileConnectionMode = .desktop) {
        if AccountAddress.hasPrefix(record.address) {
            guard let address = try? AccountAddress.parsed(record.address) else {
                alertMessage = "账号设备 ID 无效"
                return
            }
            connectID(address, secret: nil, record: record, mode: mode)
            return
        }
        let key: PairingKey?
        if store.usesConnectionApproval(record.id) {
            key = store.loadApprovedConnection(for: record.id)?.pairingKey
        } else if let code = store.loadPairingCode(for: record.id), let manualKey = try? PairingKey(code: code) {
            key = manualKey
        } else {
            alertMessage = "未找到该设备的配对码，请编辑连接并重新填入配对码或扫码导入"
            return
        }
        var relayCredentials: RelayConfiguredCredentials?
        var relayAssist: RelayPeerAssistMode = .automatic
        if let relayInfo = record.relay {
            do {
                relayCredentials = try relayStore.credentials(for: relayInfo.endpoint, requiring: record.accountRelayID)
                if relayInfo.strategy == .relay && relayCredentials == nil {
                    throw DeskError.invalid("尚未配置中继节点 \(relayInfo.endpoint.address) 的接入密钥")
                }
                relayAssist = relayStore.node(for: relayInfo.endpoint, requiring: record.accountRelayID)?.peerAssist ?? .automatic
            } catch {
                alertMessage = error.localizedDescription
                return
            }
        }
        let session = MobileViewerSession(
            store: store,
            portMappingTraffic: portMappings.traffic,
            relayStore: relayStore
        )
        present(session, mode: mode)
        session.start(MobileViewerSession.Target(
            recordID: record.id,
            displayTitle: record.displayName,
            host: nearby?.host.host ?? record.address,
            port: nearby?.host.port ?? record.port,
            key: key,
            preferredSettings: record.videoSettings,
            preferredChroma: record.chromaSubsampling,
            udpEnabled: !store.isTCPOnly(record.id),
            autoReconnect: true,
            relay: record.relay,
            relayAccessKey: relayCredentials?.accessKey,
            relayCertificate: relayCredentials?.certificate,
            relayLeafPin: relayCredentials?.leafPin,
            accountRelayID: record.accountRelayID ?? relayCredentials?.accountRelayID,
            relayPeerAssist: relayAssist, applicationOnly: mode.applicationOnly
        ), idAddress: nil, secret: nil, nearby: nearby)
    }

    func connectID(_ address: AccountAddress, secret: String?, record: ConnectionRecord? = nil, mode: MobileConnectionMode = .desktop) {
        guard account.snapshot?.phase == .loggedIn else {
            alertMessage = "请先登录账号"
            return
        }
        let preferences = record.flatMap { $0.address == address.canonicalAddress ? $0 : nil }
            ?? savedRecords.first { $0.address == address.canonicalAddress }
        let session = MobileViewerSession(store: store, portMappingTraffic: portMappings.traffic,
                                          account: account)
        present(session, mode: mode)
        session.startID(MobileViewerSession.Target(
            recordID: preferences?.id, displayTitle: preferences?.displayName ?? address.displayName,
            host: address.canonicalAddress, port: 5908, key: nil,
            preferredSettings: preferences?.videoSettings, preferredChroma: preferences?.chromaSubsampling,
            udpEnabled: preferences.map { !store.isTCPOnly($0.id) } ?? true,
            autoReconnect: true, applicationOnly: mode.applicationOnly
        ), address: address, secret: secret)
    }

    func connectAccount(_ peer: AccountPeerState, record: ConnectionRecord? = nil, mode: MobileConnectionMode = .desktop) {
        guard account.snapshot?.phase == .loggedIn else {
            alertMessage = "请先登录账号"
            return
        }
        guard let state = account.snapshot, MobileDeviceRoute(state, peer).available(state) else {
            alertMessage = "设备状态已变化，请刷新后重试。"
            return
        }
        guard let address = try? AccountAddress(nid: peer.nid) else {
            alertMessage = "账号设备 ID 无效"
            return
        }
        let preferences = record ?? savedRecords.first(where: { matches($0, to: peer) })
        let session = MobileViewerSession(store: store, portMappingTraffic: portMappings.traffic,
                                          account: account)
        present(session, mode: mode)
        session.start(MobileViewerSession.Target(
            displayTitle: peer.name, host: address.canonicalAddress, port: 5908, key: nil,
            preferredSettings: preferences?.videoSettings, preferredChroma: preferences?.chromaSubsampling,
            udpEnabled: preferences.map { !store.isTCPOnly($0.id) } ?? true, accountDeviceID: peer.uuid,
            applicationOnly: mode.applicationOnly
        ))
    }

    func matches(_ record: ConnectionRecord, to peer: AccountPeerState) -> Bool {
        peer.matchesSavedDeviceID(record.deviceID)
    }

    func saveAndConnect(
        editingID: UUID?,
        name: String,
        customName: String?,
        address: String,
        portText: String,
        code: String,
        tcpOnly: Bool,
        wolMAC: String,
        deviceID: UUID?,
        relayStrategy: RelayConnectionStrategy,
        relayEndpointAddress: String,
        accountRelayID: String?,
        relayDeviceIDText: String,
        resetApproval: Bool,
        mode: MobileConnectionMode
    ) throws {
        let trimmedAddress = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if let accountAddress = try AccountAddress.parsed(trimmedAddress) {
            if let editingID, let saved = try store.renameAccountRecordIfUnchanged(
                recordID: editingID, address: accountAddress, deviceID: deviceID,
                customName: customName, snapshot: account.snapshot
            ) {
                reload()
                connectID(accountAddress, secret: nil, record: saved, mode: mode)
                return
            }
            guard account.snapshot?.phase == .loggedIn,
                  let peer = account.snapshot?.devices.first(where: { $0.nid == accountAddress.nid && !$0.isSelf }) else {
                throw DeskError.invalid("请先登录账号，并确认此设备在本账号目录中")
            }
            let saved = try store.upsert(id: editingID, address: accountAddress.canonicalAddress, port: 5908,
                                         name: peer.name, customName: customName, code: "", tcpOnly: tcpOnly,
                                         deviceID: peer.uuid)
            reload()
            connectAccount(peer, record: saved, mode: mode)
            return
        }
        let parsedPort = UInt16(portText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 5908
        if relayStrategy != .relay {
            guard !trimmedAddress.isEmpty, parsedPort > 0 else {
                throw DeskError.invalid("直连或自动模式下请填写有效的目标地址与端口")
            }
        }
        let relayInfo: RelayConnectionInfo?
        if relayStrategy != .direct {
            let trimmedNode = relayEndpointAddress.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedNode.isEmpty else {
                throw DeskError.invalid("请选择要使用的自建中继节点")
            }
            let endpoint = try RelayEndpoint(address: trimmedNode)
            let trimmedRelayDev = relayDeviceIDText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let relayDevUUID = UUID(uuidString: trimmedRelayDev) else {
                throw DeskError.invalid("请填写目标设备在中继上的 36 位 UUID 标识")
            }
            relayInfo = try RelayConnectionInfo(endpoint: endpoint, deviceID: relayDevUUID, strategy: relayStrategy)
        } else {
            relayInfo = nil
        }

        let wolConfig: WakeOnLANConfiguration?
        let trimmedMAC = wolMAC.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedMAC.isEmpty {
            wolConfig = try WakeOnLANConfiguration(macAddress: try MACAddress(parsing: trimmedMAC))
        } else {
            wolConfig = nil
        }
        if let relayInfo, relayStore.node(for: relayInfo.endpoint, requiring: accountRelayID)?.isEnabled != true {
            throw DeskError.invalid(QuietDeskText.text("节点已变化，请重新选择。"))
        }
        let saved = try store.upsert(
            id: editingID,
            address: trimmedAddress,
            port: parsedPort,
            name: name,
            customName: customName,
            code: code,
            tcpOnly: tcpOnly,
            relay: relayInfo,
            deviceID: deviceID,
            wakeOnLAN: wolConfig,
            resetApproval: resetApproval,
            accountRelayID: relayInfo == nil ? nil : accountRelayID,
            replaceRelaySource: true
        )
        reload()
        connectSaved(saved, mode: mode)
    }

    func deleteRecord(_ record: ConnectionRecord) {
        do {
            try store.remove(record.id)
            reload()
        } catch {
            alertMessage = error.localizedDescription
        }
    }

    func sendWakeOnLAN(_ record: ConnectionRecord) {
        guard let wol = record.wakeOnLAN else {
            alertMessage = "该设备尚未配置物理网卡 MAC 地址，可在编辑连接中填写"
            return
        }
        do {
            let endpoints = try WakeOnLANSender.send(wol, directHost: record.address)
            let labels = endpoints.map(\.label).joined(separator: "、")
            alertMessage = "已向 \(labels) 发送网络唤醒魔术包"
        } catch {
            alertMessage = error.localizedDescription
        }
    }
}
#endif
