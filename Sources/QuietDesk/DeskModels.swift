import AppKit
import Combine
import QuietDeskCore

/// State all role and viewer session models share, including a single writer for each history.
@MainActor
final class DeskServices {
    let permissionGuide = PermissionGuide()
    private struct WeakModel {
        weak var value: DeskModel?
    }

    let trafficHistoryStore = TrafficHistoryStore()
    let trafficHistory = TrafficHistoryFeed()
    let connectionReportHistoryStore = ConnectionReportHistoryStore()
    let connectionReportHistory = ConnectionReportHistoryFeed()
    let account: AccountModel
    let fileTransferTraffic = PortMappingTraffic()
    let fileTransfers = FileTransferManager(historyURL: URL.applicationSupportDirectory
        .appending(path: AppDataLocation.folderName(), directoryHint: .isDirectory)
        .appending(path: "FileCenter", directoryHint: .isDirectory)
        .appending(path: "History.json"))
    let portMappings: PortMappingManager
    let routeBenchmarkStore = RouteQualityBenchmarkStore()
    private(set) var relayRouteRevision = UUID()
    private(set) var manualRelayRouteRevision = UUID()
    private var relayRouteScope: RelayAccountScope?
    private var relayRouteConfigs: [AccountRelayConfig] = []
    private var registeredModels: [WeakModel] = []
    private var nativeIDsByAccountPeer: [UUID: UUID] = [:]
    let reverseDirectViewer = ReverseDirectViewerHub()
    let reverseDirectHost = ReverseDirectHostHub()
    private(set) var reverseDirectEnabled = UserDefaults.standard.object(forKey: "accountReverseDirect") as? Bool ?? true
    private var reverseDirectRevision = UUID()
    private var reverseDirectBackoff: [UUID: (version: String, until: TimeInterval)] = [:]
    private var reverseDirectUnreachablePeers: Set<UUID> = []
    private var reverseDirectUnreachableUntil: TimeInterval = 0
    private(set) var mediaTCPOnly = UserDefaults.standard.bool(forKey: "mediaTCPOnly")
    private(set) var autoReconnect = UserDefaults.standard.object(forKey: "autoReconnect") as? Bool ?? true
    private(set) var relayNodeChoice = UserDefaults.standard.string(forKey: "relayNodeChoice") ?? ""

    func setRelayNodeChoice(_ choice: String, manual: Bool) {
        guard relayNodeChoice != choice else { return }
        relayNodeChoice = choice
        UserDefaults.standard.set(manual ? choice : "", forKey: "relayNodeChoice")
        for model in allModels { model.objectWillChange.send() }
    }

    func setReverseDirectEnabled(_ enabled: Bool) {
        guard reverseDirectEnabled != enabled else { return }
        reverseDirectEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "accountReverseDirect")
        resetReverseDirectBackoff()
        if !enabled {
            reverseDirectHost.stopAll()
            reverseDirectViewer.stopAll()
        }
        for model in allModels { model.objectWillChange.send() }
    }

    /// A changed endpoint or setting deserves a fresh attempt with every device.
    func resetReverseDirectBackoff() {
        reverseDirectRevision = UUID()
        reverseDirectBackoff.removeAll()
        reverseDirectUnreachablePeers.removeAll()
        reverseDirectUnreachableUntil = 0
    }

    var allowsReverseDirect: Bool {
        reverseDirectEnabled && account.snapshot?.phase == .loggedIn && account.snapshot?.server.features.publicDirect == true
            && account.snapshot?.settings.accountDirect == true
    }

    /// The listener the public endpoint forwards to, while it is published and dial-back is allowed.
    func reverseDirectOffering(tcpOnly: Bool) -> AccountRouteRunner.ReverseDirectOffering? {
        guard allowsReverseDirect, account.hostPublicationError == nil, let owner = AccountInstallationBinding(snapshot: account.snapshot),
              SessionClock.now >= reverseDirectUnreachableUntil,
              let host = allModels.first(where: { $0.mode == .host && $0.activeHostListenerPort != nil }),
              let port = host.activeHostListenerPort, let endpoint = host.accountPublicEndpoint else { return nil }
        let revision = reverseDirectRevision
        return .init(endpoint: endpoint, localDatagramPort: tcpOnly ? nil : port, hub: reverseDirectViewer, mayOffer: { [weak self, weak host] peer in
            // Account approval can take long enough for sharing, the address or the peer to change.
            guard let self, self.allowsReverseDirect, self.account.hostPublicationError == nil, self.reverseDirectRevision == revision,
                  host?.activeHostListenerPort == port, host?.accountPublicEndpoint == endpoint,
                  SessionClock.now >= self.reverseDirectUnreachableUntil, let state = self.account.snapshot,
                  AccountInstallationBinding(snapshot: state) == owner,
                  state.devices.contains(where: { $0.uuid == peer.uuid && $0.nid == peer.nid && $0.dialBack == true }) else { return false }
            guard let backoff = self.reverseDirectBackoff[peer.uuid] else { return true }
            return backoff.version != peer.appVersion || SessionClock.now >= backoff.until
        }, record: { [weak self] peer, outcome in
            self?.recordReverseDirect(outcome, peer: peer)
        })
    }

    /// Every failed offer delays the connection it was made for, so each kind of failure rests for a while.
    func recordReverseDirect(_ outcome: AccountRouteRunner.ReverseDirectOffering.Outcome, peer: AccountPeerState) {
        let rest: TimeInterval
        let code: Int
        switch outcome {
        case .established: (rest, code) = (0, 0)
        case .refused(let reason):
            // A peer's directory can briefly lag behind a just-published address.
            rest = reason == .busy || reason == .invalid ? 30 : 600
            code = DiagnosticLog.reverseDirectCode(.refused(reason ?? .invalid))
        // Versions without this route close the request; a version change is asked again at once.
        case .unsupported: (rest, code) = (1800, 6)
        case .failed: (rest, code) = (120, 7)
        }
        DiagnosticLog.shared.record(.reverseDirect, role: .viewer, state: code == 0 ? .succeeded : .failed, values: [.statusCode: code])
        if outcome == .refused(.unreachable) {
            // Two devices in a row that cannot reach the endpoint point at the endpoint, not at them.
            reverseDirectUnreachablePeers.insert(peer.uuid)
            if reverseDirectUnreachablePeers.count >= 2 { reverseDirectUnreachableUntil = SessionClock.now + 300 }
        } else if outcome == .established {
            reverseDirectUnreachablePeers.removeAll()
            reverseDirectUnreachableUntil = 0
        }
        guard rest > 0 else { reverseDirectBackoff[peer.uuid] = nil; return }
        if reverseDirectBackoff.count >= 64 { reverseDirectBackoff.removeAll() }
        reverseDirectBackoff[peer.uuid] = (peer.appVersion, SessionClock.now + rest)
    }

    func setMediaTCPOnly(_ enabled: Bool) {
        guard mediaTCPOnly != enabled else { return }
        mediaTCPOnly = enabled
        UserDefaults.standard.set(enabled, forKey: "mediaTCPOnly")
        for model in allModels { model.objectWillChange.send() }
    }

    func setAutoReconnect(_ enabled: Bool) {
        guard autoReconnect != enabled else { return }
        autoReconnect = enabled
        UserDefaults.standard.set(enabled, forKey: "autoReconnect")
        for model in allModels {
            model.objectWillChange.send()
            if !enabled, model.reconnecting, !model.isAwaitingHostUpdateRestart {
                model.stop(reason: "已关闭自动重连")
            }
        }
    }

    func invalidateRelayRoutes() {
        manualRelayRouteRevision = UUID()
        relayRouteRevision = UUID()
    }

    func updateAccountRelayRoutes(scope: RelayAccountScope?, configs: [AccountRelayConfig]) {
        guard relayRouteScope != scope || relayRouteConfigs != configs else { return }
        relayRouteScope = scope
        relayRouteConfigs = configs
        relayRouteRevision = UUID()
    }

    func rememberAccountPeer(_ peer: UUID, nativeID: UUID) {
        guard nativeIDsByAccountPeer[peer] != nativeID else { return }
        nativeIDsByAccountPeer[peer] = nativeID
        notifyConnectionsChanged(excluding: nil)
    }

    func nativeID(forAccountPeer peer: UUID) -> UUID? { nativeIDsByAccountPeer[peer] }

    init(account: AccountModel? = nil) {
        self.account = account ?? AccountModel(nativeDeviceID: trafficHistoryStore.localDeviceID)
        portMappings = PortMappingManager(localDeviceID: trafficHistoryStore.localDeviceID)
        let feed = trafficHistory
        trafficHistoryStore.observe { [weak feed] records, legacyRecords, message in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { feed?.update(records: records, legacyRecords: legacyRecords, error: message) }
            }
        }
        let reports = connectionReportHistory
        connectionReportHistoryStore.observe { [weak reports] records, message in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { reports?.update(reports: records, error: message) }
            }
        }
    }

    func updateConnectionReportPopup(_ enabled: Bool) {
        let key = "connectionDiagnosticsEnabled"
        guard UserDefaults.standard.bool(forKey: key) != enabled else { return }
        UserDefaults.standard.set(enabled, forKey: key)
        for model in allModels where model.connectionDiagnosticsEnabled != enabled {
            model.connectionDiagnosticsEnabled = enabled
        }
    }

    func register(_ model: DeskModel) {
        registeredModels.removeAll { $0.value == nil || $0.value === model }
        registeredModels.append(WeakModel(value: model))
    }

    func unregister(_ model: DeskModel) {
        registeredModels.removeAll { $0.value == nil || $0.value === model }
        refreshDesktopActiveOnPortMappings()
    }

    var allModels: [DeskModel] {
        registeredModels.compactMap(\.value)
    }

    func otherModels(excluding model: DeskModel) -> [DeskModel] {
        allModels.filter { $0 !== model }
    }

    func refreshDesktopActiveOnPortMappings() {
        let hostActive = allModels.contains { $0.mode == .host && $0.hasActivePeerConnection }
        let viewerCount = allModels.filter { $0.mode == .viewer && $0.hasActivePeerConnection }.count
        let active = MultiSessionPolicy.isDesktopTrafficActive(hostPeerActive: hostActive, viewerPeersActiveCount: viewerCount)
        portMappings.setDesktopActive(active)
        fileTransferTraffic.setDesktopActive(active)
    }

    func notifyMappingSessionsChanged(excluding sender: DeskModel) {
        for model in otherModels(excluding: sender) where model.mode == .viewer {
            model.objectWillChange.send()
        }
    }

    var anyModelBlocksRelaySettings: Bool {
        fileTransfers.hasWindowsOrTasks ||
            allModels.contains { $0.active || $0.working || $0.mappingHosting || $0.fileTransferHosting || $0.isRunningRouteBenchmark }
    }

    func notifyConnectionsChanged(excluding sender: DeskModel?) {
        for item in allModels where item !== sender {
            item.reloadSavedConnections()
        }
    }
}

/// Coordinates the workspace hub viewer model, the local host sharing model, and any number of
/// concurrent outgoing remote desktop viewer sessions (`A -> {B, C}` and `A -> B -> D`).
@MainActor
final class DeskModels: ObservableObject {
    let services: DeskServices
    let desktop = DesktopWorkspace()
    let viewer: DeskModel
    let host: DeskModel
    @Published private(set) var viewerSessions: [DeskModel] = []
    /// The order the devices were dragged into in the sidebar; empty keeps the most recently connected first.
    @Published private(set) var deviceOrder: [UUID] =
        (UserDefaults.standard.stringArray(forKey: "deviceListOrder") ?? []).compactMap { UUID(uuidString: $0) }

    let screenWall = ScreenWallModel()

    var fileTransfers: FileTransferManager { services.fileTransfers }
    var openFileTransferWindow: ((UUID) -> Void)?
    var requestFileTransferCredentials: ((UUID) -> Void)?
    @Published var fileTransferError: String?

    var openSessionWindow: ((UUID) -> Void)?
    var onConnectionDiagnosticReport: ((ConnectionDiagnosticReport) -> Void)? {
        didSet {
            viewer.onConnectionDiagnosticReport = onConnectionDiagnosticReport
            for session in viewerSessions {
                session.onConnectionDiagnosticReport = onConnectionDiagnosticReport
        session.onOpenFileTransferShortcut = { [weak self, weak session] in
            guard let self, let session else { return }
            self.openFileTransfer(for: session)
        }
            }
        }
    }

    private var sessionCancellables: [UUID: AnyCancellable] = [:]
    private let sessionChangeRelay = PassthroughSubject<Void, Never>()

    var all: [DeskModel] { [viewer, host] + viewerSessions }

    init(services: DeskServices? = nil) {
        let services = services ?? DeskServices()
        self.services = services
        let viewer = DeskModel(mode: .viewer, services: services)
        let host = DeskModel(mode: .host, services: services)
        self.viewer = viewer
        self.host = host
        viewer.onOpenFileTransferShortcut = { [weak self, weak viewer] in
            guard let self, let viewer else { return }
            self.openFileTransfer(for: viewer)
        }
    }

    var changes: AnyPublisher<Void, Never> {
        Publishers.Merge4(
            viewer.objectWillChange,
            host.objectWillChange,
            viewer.portMappings.objectWillChange,
            sessionChangeRelay
        )
        .merge(with: fileTransfers.objectWillChange)
        .eraseToAnyPublisher()
    }

    var mainWindow: NSWindow? { viewer.mainWindow ?? host.mainWindow }
    var keyViewerSession: DeskModel? { viewerSessions.first { $0.mainWindow?.isKeyWindow == true } }
    var preferredCommandViewer: DeskModel { keyViewerSession ?? viewerSessions.first ?? viewer }
    var preferredAlertWindow: NSWindow? { keyViewerSession?.mainWindow ?? mainWindow ?? viewerSessions.compactMap(\.mainWindow).first }
    var updatePromptBlocked: Bool { all.contains { $0.updatePromptBlocked } }
    var hasActiveViewerSession: Bool { viewer.isControllingAnotherMac || viewerSessions.contains(where: \.isControllingAnotherMac) }
    var hasConnectedViewerSession: Bool { viewer.connected || viewerSessions.contains(where: \.connected) }
    var anyViewerFullScreen: Bool { viewer.isFullScreen || viewerSessions.contains(where: \.isFullScreen) }
    var activeSessionSummaries: [ActiveRemoteSessionSummary] { viewerSessions.map(\.activeSessionSummary) }

    /// Saved devices in the user’s chosen order, with new entries first.
    var arrangedConnections: [ConnectionRecord] {
        let records = viewer.connections
        guard !deviceOrder.isEmpty else { return records }
        let byID = Dictionary(records.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return ManualOrder.arranged(records.map(\.id), by: deviceOrder).compactMap { byID[$0] }
    }

    /// Only the order is saved. The connection records are unchanged.
    func moveDevices(from offsets: IndexSet, to destination: Int) {
        let arranged = arrangedConnections.map(\.id)
        let moved = ManualOrder.moving(arranged, from: offsets, to: destination)
        guard moved != arranged else { return }
        deviceOrder = moved
        UserDefaults.standard.set(moved.map(\.uuidString), forKey: "deviceListOrder")
    }

    func session(for id: UUID) -> DeskModel? {
        viewerSessions.first { $0.sessionID == id }
    }

    func existingSession(matching identity: RemoteSessionTargetIdentity, applicationOnly: Bool? = nil) -> DeskModel? {
        let requested = applicationOnly ?? viewer.viewerApplicationOnly
        let candidates = viewerSessions.filter { $0.usesApplicationOnly == requested }.map { (id: $0.sessionID, target: $0.sessionTargetIdentity) }
        guard let matchedID = MultiSessionPolicy.existingSessionID(matching: identity, in: candidates) else {
            return nil
        }
        return session(for: matchedID)
    }

    func existingSession(for record: ConnectionRecord) -> DeskModel? {
        let identity = RemoteSessionTargetIdentity(
            recordID: record.id,
            address: record.address,
            port: record.port,
            relayDeviceID: record.relay?.deviceID
        )
        return existingSession(matching: identity)
    }

    func devicePreview(for peer: AccountPeerState,
                       while recordIsCurrent: @escaping @MainActor () -> Bool = { true }) async -> DeviceCardPreview? {
        guard !viewer.viewerApplicationOnly, !Task.isCancelled, let target = try? viewer.accountDestination(for: peer) else { return nil }
        let account = services.account
        let membership = account.addressBook.generation
        let cutoff = account.snapshot?.revocationCutoffs[peer.uuid] ?? 0
        let authorized = { @MainActor [weak account, weak viewer] in
            guard viewer?.viewerApplicationOnly == false, let account, account.addressBook.generation == membership, let state = account.snapshot,
                  target.matches(state), (state.revocationCutoffs[peer.uuid] ?? 0) == cutoff,
                  state.devices.contains(where: { $0.uuid == peer.uuid && $0.nid == peer.nid && $0.status == .connectable }) else { return false }
            return recordIsCurrent()
        }
        let fetch = { @MainActor () async -> CGImage? in
            guard !Task.isCancelled, peer.platform.lowercased() == "macos" else { return nil }
            return try? await AccountRouteRunner(bridge: account.bridge).preview(target)
        }
        if let session = ([viewer] + viewerSessions).first(where: { $0.devicePreviewAccountID == peer.uuid }) {
            return await session.deviceCardPreview(while: authorized, fallback: fetch)
        }
        // Invalidate an independent desktop preview if this device has since acquired a live source.
        let standalone = { @MainActor [weak self] in
            guard let self, authorized() else { return false }
            return !([self.viewer] + self.viewerSessions).contains { $0.devicePreviewAccountID == peer.uuid }
        }
        guard standalone(), let image = await fetch(), !Task.isCancelled, standalone() else { return nil }
        return DeviceCardPreview(image: image, isAuthorized: standalone)
    }

    func devicePreview(for record: ConnectionRecord) async -> DeviceCardPreview? {
        let current = { @MainActor [weak viewer] in
            viewer?.viewerApplicationOnly == false && viewer?.connections.contains { $0.id == record.id && $0.deviceID == record.deviceID
                && $0.address == record.address && $0.port == record.port && $0.relay == record.relay } == true
        }
        if let address = try? AccountAddress.parsed(record.address) {
            guard let peer = services.account.snapshot?.devices.first(where: { $0.nid == address.nid && $0.uuid == record.deviceID }) else { return nil }
            return await devicePreview(for: peer, while: current)
        }
        guard let session = ([viewer] + viewerSessions).first(where: { $0.isDevicePreviewSession(for: record) }) else { return nil }
        return await session.deviceCardPreview(while: current)
    }

    private var groupableViewerWindows: [NSWindow] {
        viewerSessions.compactMap(\.mainWindow).filter {
            !$0.styleMask.contains(.fullScreen) && !$0.isMiniaturized && $0.attachedSheet == nil
        }
    }

    var canGroupViewerWindows: Bool {
        let windows = groupableViewerWindows
        guard let selected = windows.first(where: \.isKeyWindow) else { return false }
        return windows.contains { $0 !== selected && ($0.tabbedWindows?.count ?? 0) < 2 }
    }

    func groupViewerWindows() {
        let windows = groupableViewerWindows
        guard let selected = windows.first(where: \.isKeyWindow) else { return }
        for window in windows where window !== selected && (window.tabbedWindows?.count ?? 0) < 2 {
            selected.addTabbedWindow(window, ordered: .above)
        }
        selected.makeKeyAndOrderFront(nil)
    }

    func focusViewerSession(id: UUID) {
        guard let session = session(for: id) else { return }
        focusViewerSession(session)
    }

    func focusViewerSession(_ session: DeskModel) {
        if let window = session.mainWindow {
            if window.isMiniaturized { window.deminiaturize(nil) }
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        } else {
            openSessionWindow?(session.sessionID)
        }
    }

    @discardableResult
    func connectFromHub(startViewOnly: Bool = false) -> DeskModel? {
        guard let launch = viewer.prepareSessionLaunch(savedRelayRoute: nil) else { return nil }
        return activateOrSpawnViewerSession(with: launch, startViewOnly: startViewOnly)
    }

    @discardableResult
    func connectAccountDevice(_ peer: AccountPeerState, startViewOnly: Bool = false) -> DeskModel? {
        guard let launch = viewer.prepareAccountLaunch(peer) else { return nil }
        return activateOrSpawnViewerSession(with: launch, startViewOnly: startViewOnly)
    }

    @discardableResult
    func connectByID(_ address: AccountAddress, secret: String?, save: Bool, startViewOnly: Bool = false) -> DeskModel? {
        guard let launch = viewer.prepareIDLaunch(address, save: save) else { return nil }
        return activateOrSpawnViewerSession(with: launch, idSecret: secret, startViewOnly: startViewOnly)
    }

    @discardableResult
    func quickConnect(_ record: ConnectionRecord, startViewOnly: Bool = false) -> DeskModel? {
        if let existing = existingSession(for: record),
           existing.active || existing.working || existing.reconnecting {
            viewer.clearConnectionError()
            if startViewOnly { existing.applyInitialViewerViewOnly(true) }
            focusViewerSession(existing)
            return existing
        }
        guard let launch = viewer.prepareQuickConnectLaunch(record) else { return nil }
        return activateOrSpawnViewerSession(with: launch, startViewOnly: startViewOnly)
    }

    @discardableResult
    func connectSavedRecord(_ record: ConnectionRecord, viaRelayNode nodeAddress: String?, startViewOnly: Bool = false) -> DeskModel? {
        guard let launch = viewer.prepareSavedRouteLaunch(record, viaRelayNode: nodeAddress) else { return nil }
        let compatible = viewerSessions.filter { $0.usesApplicationOnly == launch.applicationOnly }
        let exactSession = compatible.first { $0.sessionTargetIdentity.recordID == record.id }
        let expectedHost = launch.target?.expectedSavedHostID
        let verifiedRecordIDs = Set(viewer.connections.filter { expectedHost != nil && $0.deviceID == expectedHost }.map(\.id))
        let sameMacSession = compatible.first {
            guard let id = $0.sessionTargetIdentity.recordID else { return false }
            return verifiedRecordIDs.contains(id)
        }
        if let existing = exactSession ?? sameMacSession {
            if existing.active || existing.working || existing.reconnecting {
                existing.stop(reason: "已切换连接线路", exitFullScreen: false)
            }
            existing.applyInitialViewerViewOnly(startViewOnly)
            existing.startLaunchedSession(launch)
            focusViewerSession(existing)
            return existing
        }
        return spawnViewerSession(with: launch, startViewOnly: startViewOnly)
    }

    @discardableResult
    func connectOrFillDiscoveredHost(_ discovered: DiscoveredLANHost) -> DeskModel? {
        let candidateIdentity = RemoteSessionTargetIdentity(
            recordID: BonjourDiscovery.matchingRecord(for: discovered, in: viewer.connections)?.id,
            address: discovered.host,
            port: discovered.port,
            relayDeviceID: nil
        )
        if let existing = existingSession(matching: candidateIdentity),
           existing.active || existing.working || existing.reconnecting {
            viewer.clearConnectionError()
            focusViewerSession(existing)
            return existing
        }
        guard let launch = viewer.prepareDiscoveredHostLaunch(discovered) else { return nil }
        return activateOrSpawnViewerSession(with: launch)
    }

    @discardableResult
    func connectUsingBenchmarkCandidate(_ candidate: RouteBenchmarkCandidate, record: ConnectionRecord?) -> DeskModel? {
        guard let launch = viewer.prepareBenchmarkCandidateLaunch(candidate, record: record) else { return nil }
        return activateOrSpawnViewerSession(with: launch)
    }

    private func activateOrSpawnViewerSession(
        with launch: DeskModel.SessionLaunch, idSecret: String? = nil, startViewOnly: Bool = false
    ) -> DeskModel {
        if let existing = existingSession(matching: launch.identity, applicationOnly: launch.applicationOnly) {
            let restarting = !existing.active && !existing.working && !existing.reconnecting
            if restarting || startViewOnly { existing.applyInitialViewerViewOnly(startViewOnly) }
            if restarting {
                existing.startLaunchedSession(launch, idSecret: idSecret)
            }
            focusViewerSession(existing)
            return existing
        }
        return spawnViewerSession(with: launch, idSecret: idSecret, startViewOnly: startViewOnly)
    }

    func sessionShowingDisplay(_ displayID: UInt32, beside source: DeskModel) -> DeskModel? {
        viewerSessions.first { session in
            session !== source && session.displayWindowGroup == source.displayWindowGroup
                && (session.displayWindowTarget == displayID
                    || (session.connected && (session.remoteSelectedDisplayID == displayID
                        || session.pendingRemoteDisplayID == displayID)))
        }
    }

    func primarySession(inGroupOf source: DeskModel) -> DeskModel? {
        viewerSessions.first { session in
            session.displayWindowGroup == source.displayWindowGroup && session.displayWindowTarget == nil
        }
    }

    func displayAvailable(_ displayID: UInt32, beside source: DeskModel) -> Bool {
        sessionShowingDisplay(displayID, beside: source) == nil
    }

    func displayPreviewFrame(for display: RemoteDisplayInfo, beside source: DeskModel) -> RemoteCanvas.DisplayPreview? {
        guard source.connected, source.viewerPermits(.view) else { return nil }
        let session = source.remoteSelectedDisplayID == display.id ? source : viewerSessions.first {
            $0.displayWindowGroup == source.displayWindowGroup && $0.remoteSelectedDisplayID == display.id
                && $0.connected && !$0.displaySwitchWorking
        }
        guard let session, session.connected, !session.displaySwitchWorking, !session.sessionInputSuspended,
              session.viewerPermits(.view), session.remoteDisplays.contains(display) else { return nil }
        return session.previewFrame(for: display)
    }

    func openDisplayWindow(_ displayID: UInt32, beside source: DeskModel, viewOnly: Bool = false) {
        guard source.connected, source.supportsDisplayWindows, !source.displaySwitchWorking,
              displayID != source.remoteSelectedDisplayID,
              displayAvailable(displayID, beside: source),
              source.remoteDisplays.contains(where: { $0.id == displayID }),
              let launch = source.displayWindowLaunch else { return }
        spawnViewerSession(with: launch, startViewOnly: viewOnly || source.viewerViewOnlyLock,
                           displayWindow: displayID, displayHostID: source.authenticatedDisplayHostID, group: source.displayWindowGroup)
    }

    @discardableResult
    private func spawnViewerSession(
        with launch: DeskModel.SessionLaunch, idSecret: String? = nil, startViewOnly: Bool = false,
        displayWindow: UInt32? = nil, displayHostID: UUID? = nil, group: UUID = UUID()
    ) -> DeskModel {
        let session = DeskModel(mode: .viewer, services: services)
        session.onConnectionDiagnosticReport = onConnectionDiagnosticReport
        session.onOpenFileTransferShortcut = { [weak self, weak session] in
            guard let self, let session else { return }
            self.openFileTransfer(for: session)
        }
        session.displayWindowGroup = group
        session.displayAvailableInWindow = { [weak self, weak session] display in
            guard let self, let session else { return false }
            return self.displayAvailable(display, beside: session)
        }
        session.idCodeRequested = { [weak self, weak session] nid in
            guard let self, let session else { return }
            let appOnly = session.usesApplicationOnly
            let viewOnly = session.viewerViewOnlyLock
            self.desktop.showPage("byId") { [weak self] workspace in
                self?.viewer.viewerApplicationOnly = appOnly
                workspace.requestedID = nid
                workspace.viewOnly = viewOnly
            }
        }
        session.applyInitialViewerViewOnly(startViewOnly)
        registerViewerSession(session)
        openSessionWindow?(session.sessionID)
        session.startLaunchedSession(launch, idSecret: idSecret, displayWindow: displayWindow, displayHostID: displayHostID)
        return session
    }

    private func registerViewerSession(_ session: DeskModel) {
        guard !viewerSessions.contains(where: { $0.sessionID == session.sessionID }) else { return }
        sessionCancellables[session.sessionID] = session.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
            self?.sessionChangeRelay.send(())
        }
        viewerSessions.append(session)
        sessionChangeRelay.send(())
    }

    func disconnectViewerSession(id: UUID) {
        guard let session = session(for: id) else { return }
        let window = session.mainWindow ?? session.canvas.window
        session.stop(exitFullScreen: false)
        unregisterViewerSession(id: id)
        // AppKit closes the full-screen Space along with its window. Toggling full screen
        // first races the close against an animation that can order the window back in.
        window?.close()
    }

    func disconnectAllViewerSessions() {
        for session in viewerSessions {
            disconnectViewerSession(id: session.sessionID)
        }
        if viewer.active || viewer.working || viewer.reconnecting {
            viewer.stop()
        }
    }

    func windowDidCloseForSession(id: UUID) {
        if let session = session(for: id) {
            if session.active || session.working || session.reconnecting || session.connected {
                session.stop(exitFullScreen: false)
            }
            unregisterViewerSession(id: id)
        }
    }

    private func unregisterViewerSession(id: UUID) {
        sessionCancellables.removeValue(forKey: id)
        if let removed = viewerSessions.first(where: { $0.sessionID == id }) {
            services.unregister(removed)
        }
        viewerSessions.removeAll { $0.sessionID == id }
        sessionChangeRelay.send(())
    }

    func releaseAllViewerControls() {
        viewer.canvas.releaseControl()
        for session in viewerSessions {
            session.canvas.releaseControl()
        }
    }

    func attachWindow(_ window: NSWindow) {
        viewer.attachWindow(window)
        host.attachWindow(window)
    }

    /// The host model owns launch handling: minimizing at login and starting automatic sharing.
    func initialLaunch(atLogin: Bool) {
        services.account.startIfConfigured()
        host.initialLaunch(atLogin: atLogin)
    }
    func prepareShowWindow() { all.forEach { $0.prepareShowWindow() } }
    func minimizeForBackgroundLaunch() { host.minimizeForBackgroundLaunch() }
    func setPerformanceDiagnosticsEnabled(_ enabled: Bool) { all.forEach { $0.setPerformanceDiagnosticsEnabled(enabled) } }
    func flushPerformanceDiagnostics() { all.forEach { $0.flushPerformanceDiagnostics() } }

    func canOpenFileTransferWithoutPrompt(_ record: ConnectionRecord) -> Bool {
        if let target = try? viewer.fileTransferTarget(for: record), fileTransfers.session(for: target.identities) != nil {
            return true
        }
        return viewer.hasFileTransferPairing(for: record)
    }

    func distributeFiles(_ sources: [URL], folder: URL, records: [ConnectionRecord]) -> [UUID] {
        var targets: [FileTransferTarget] = []
        for record in records {
            let target: FileTransferTarget
            do { target = try viewer.fileTransferTarget(for: record) }
            catch {
                let reason = error.localizedDescription
                target = .init(identities: [record.id.uuidString], title: ConnectionEntryPresentation.title(record)) {
                    throw DeskError.invalid(reason)
                }
            }
            guard !targets.contains(where: { !$0.identities.isDisjoint(with: target.identities) }) else { continue }
            targets.append(target)
        }
        return fileTransfers.distribute(sources, in: folder, to: targets,
                                        deviceID: services.trafficHistoryStore.localDeviceID,
                                        traffic: services.fileTransferTraffic)
    }

    func reviewFileTransfer(_ entry: FileTransferHistoryEntry) -> UUID? {
        let target: FileTransferTarget?
        if let owner = entry.owner {
            guard owner == services.account.fileTransferHistoryOwner,
                  let peer = services.account.snapshot?.devices.first(where: { !$0.isSelf && $0.uuid.uuidString == entry.target }) else {
                return nil
            }
            target = try? viewer.fileTransferTarget(for: peer, recovering: true)
        } else {
            target = arrangedConnections.lazy.compactMap { try? self.viewer.fileTransferTarget(for: $0, recovering: true) }
                .first { $0.recoveryIdentity == entry.target && $0.recoveryOwner == nil }
        }
        guard let target else { return nil }
        return fileTransfers.restore(entry, target: target, deviceID: services.trafficHistoryStore.localDeviceID,
                                     traffic: services.fileTransferTraffic)
    }

    func openScopedFileTransfer(_ record: ConnectionRecord, folder: URL) {
        do { showFileTransfer(try viewer.fileTransferTarget(for: record), folder: folder) }
        catch { fileTransferError = error.localizedDescription }
    }

    func openFileTransfer(_ record: ConnectionRecord) {
        do {
            let target = try viewer.fileTransferTarget(for: record)
            if let existing = fileTransfers.session(for: target.identities) {
                openFileTransferWindow?(fileTransfers.focus(existing))
            } else if viewer.hasFileTransferPairing(for: record) {
                showFileTransfer(target)
            } else {
                requestFileTransferCredentials?(record.id)
            }
        } catch { fileTransferError = error.localizedDescription }
    }

    func openFileTransfer(_ draft: ConnectionEntryDraft) {
        do { showFileTransfer(try viewer.fileTransferTarget(for: draft)) }
        catch { fileTransferError = error.localizedDescription }
    }

    func openFileTransfer(_ peer: AccountPeerState) {
        do { showFileTransfer(try viewer.fileTransferTarget(for: peer)) }
        catch { fileTransferError = error.localizedDescription }
    }

    func openFileTransfer(for model: DeskModel) {
        model.releaseControlForLocalUI()
        defer { model.resumeControlAfterLocalUI() }
        if let target = model.activeAccountFileTransferTarget {
            showFileTransfer(target)
        } else if let record = model.selectedFileTransferRecord {
            openFileTransfer(record)
        } else if let draft = model.activeFileTransferDraft {
            openFileTransfer(draft)
        }
    }

    private func showFileTransfer(_ target: FileTransferTarget, folder: URL? = nil) {
        let id = fileTransfers.open(target, deviceID: services.trafficHistoryStore.localDeviceID,
                                    traffic: services.fileTransferTraffic, folder: folder)
        openFileTransferWindow?(id)
    }

    func stopAll() {
        screenWall.close()
        services.account.stop()
        viewer.portMappings.stopAllMappings()
        host.setMappingHosting(false)
        host.setFileTransferHosting(false)
        fileTransfers.shutdown()
        for session in viewerSessions {
            session.stop()
            services.unregister(session)
        }
        sessionCancellables.removeAll()
        viewerSessions.removeAll()
        viewer.stop()
        host.stop()
        services.connectionReportHistoryStore.flush()
    }
}
