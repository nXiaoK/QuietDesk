import AppKit
import Combine
import Network
import QuietDeskCore

@MainActor
final class AccountModel: ObservableObject {
    struct EnrollmentLink: Decodable, Sendable {
        let link: String
        let expiresAt: Int64
    }
    struct PendingDevice: Decodable, Sendable {
        let name: String
        let platform: String
        let model: String
        let ip: String
        let createdAt: Int64
    }
    struct ServerPin: Equatable, Sendable {
        let url: String
        let fingerprint: String
    }

    private struct Empty: Encodable {}
    private struct Acknowledgement: Decodable { let ok: Bool }
    private struct Accepted: Decodable { let accepted: Bool }
    private struct ServerRequest: Encodable { let url: String; let fingerprint: String? }
    private struct ServerReply: Decodable { let needsPin: Bool; let fingerprint: String? }
    private struct PasswordRequest: Encodable { let username: String; let password: String; let totp: String? }
    private struct LinkRequest: Encodable { let link: String }
    private struct DeviceCode: Decodable { let userCode: String; let expiresAt: Int64 }
    private struct DeviceKey: Encodable { let uuid: String }
    private struct Rename: Encodable { let uuid: String; let name: String }
    private struct CodeLookup: Encodable { let userCode: String }
    private struct CodeApproval: Encodable { let userCode: String; let approve: Bool }
    private struct LookupReply: Decodable { let device: PendingDevice }
    private struct WebReply: Decodable { let url: String }
    private struct Settings: Encodable { let accountDirect: Bool?; let confirmAccountDirect: Bool? }
    private struct NoticeKey: Encodable { let id: String }

    private struct HostPolicy: Decodable {
        let organizationId: UUID?
        let required: Bool
        let detached: Bool?
    }
    private static let managedHostBindingKey = "managedHostAccess.bound"
    let managedHostAccess = ManagedHostAccess()
    @Published private(set) var managedHostMode: ManagedHostMode = .personal
    @Published private(set) var managedHostBound = false
    private var managedHostIdentity: AccountInstallationBinding?
    private var managedHostBinding: AccountInstallationBinding?
    private var managedHostTask: Task<Void, Never>?
    private var managedHostExpiry: Task<Void, Never>?

    let bridge: any AccountKernelBridge
    let addressBook: AccountAddressBook
    let wake = AccountWake()
    let defaultServer: String
    @Published private(set) var snapshot: AccountStateSnapshot?
    @Published private(set) var transportError: String?
    @Published private(set) var actionError: String?
    @Published private(set) var hostPublicationError: String?
    @Published private(set) var active = false
    @Published private(set) var busy = false
    @Published private(set) var pendingPin: ServerPin?
    @Published private(set) var enrollmentLink: EnrollmentLink?
    @Published private(set) var pendingDevice: PendingDevice?
    @Published private(set) var pendingCode: String?
    @Published private(set) var lineLogin: AccountLineLoginHandoff?

    private let preferences: UserDefaults
    private let remembersConfiguration: Bool
    private let openAccountURL: (URL) -> Bool
    private let pathMonitor = NWPathMonitor()
    private var networkSignature: String?
    private var networkTask: Task<Void, Never>?
    private var foreground = true
    private var pollTask: Task<Void, Never>?
    private var hostUpdateTask: Task<Void, Never>?
    private var desiredHost: AccountHostPublication?
    private var publishedHost: AccountHostPublication?
    private var requestSequence: UInt64 = 0
    private var appliedSequence: UInt64 = 0
    private var revision: UInt64?
    private var incidentMonitor: AppleIncidentMonitor?
    private static let configuredKey = "account.kernel.serverConfigured"

    convenience init(nativeDeviceID: UUID? = nil) {
        let defaults = UserDefaults.standard
        let bundled = (Bundle.main.object(forInfoDictionaryKey: "QuietDeskAccountServer") as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let helper = EmbeddedTailnetExecutable.accountURL
        let directory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/\(AppDataLocation.folderName())/Account", isDirectory: true)
        let process = AccountKernelProcess(executable: helper, stateDirectory: directory) {
            try AccountKernelStart.desktop(defaultServer: bundled, nativeDeviceID: nativeDeviceID)
        }
        self.init(bridge: process, defaultServer: bundled, preferences: defaults)
        incidentMonitor = AppleIncidentMonitor(defaults: defaults)
    }

    init(bridge: any AccountKernelBridge, defaultServer: String = "", preferences: UserDefaults = .standard,
         remembersConfiguration: Bool = true, snapshot: AccountStateSnapshot? = nil, transportError: String? = nil,
         openAccountURL: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) }) {
        self.bridge = bridge
        self.addressBook = AccountAddressBook(defaults: preferences)
        self.defaultServer = defaultServer
        self.preferences = preferences
        self.remembersConfiguration = remembersConfiguration
        self.openAccountURL = openAccountURL
        self.snapshot = snapshot
        self.transportError = transportError
        revision = snapshot?.rev
        if let stored = preferences.data(forKey: Self.managedHostBindingKey),
           let binding = try? JSONDecoder().decode(AccountInstallationBinding.self, from: stored) {
            managedHostBinding = binding
            managedHostBound = true
            setManagedHostMode(.blocked)
        }
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let signature = "\(path.status) \(path.availableInterfaces.map(\.name))"
            Task { @MainActor [weak self] in self?.networkPathChanged(signature) }
        }
        pathMonitor.start(queue: DispatchQueue(label: "quietdesk.account.network"))
    }

    deinit { pathMonitor.cancel() }

    /// 默认网络变化（换 Wi‑Fi、插拔网线、断网恢复）后通知内核立即重查账号线路，不等下一轮定时检查。
    private func networkPathChanged(_ signature: String) {
        let first = networkSignature == nil
        guard networkSignature != signature else { return }
        networkSignature = signature
        guard !first else { return }
        networkTask?.cancel()
        networkTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            guard let self, self.active else { return }
            let _: Acknowledgement? = try? await self.bridge.call("account.networkChanged", params: Empty())
        }
    }

    var fileTransferHistoryOwner: String? {
        guard let snapshot, snapshot.phase == .loggedIn, let account = snapshot.account else { return nil }
        return FileTransferTarget.accountOwner(server: snapshot.server.url, account: account.id,
                                               installation: snapshot.device.uuid)
    }

    var isLoggedIn: Bool { snapshot?.phase == .loggedIn || snapshot?.phase == .suspended }
    var configuredServer: String { snapshot?.server.url ?? defaultServer }

    var hasSavedConfiguration: Bool { preferences.bool(forKey: Self.configuredKey) }

    func startIfConfigured() {
        if hasSavedConfiguration { activate() }
    }

    func publishHost(_ publication: AccountHostPublication) {
        desiredHost = publication
        updateHostIfNeeded()
    }

    private func updateHostIfNeeded() {
        guard active, hostUpdateTask == nil, desiredHost != publishedHost else { return }
        hostUpdateTask = Task { [weak self] in
            guard let self else { return }
            defer { self.hostUpdateTask = nil }
            while !Task.isCancelled, let value = self.desiredHost, value != self.publishedHost {
                do {
                    if let process = self.bridge as? AccountKernelProcess {
                        try await process.setHost(value)
                    } else {
                        let response: Acknowledgement = try await self.bridge.call("account.host.set", params: value)
                        guard response.ok else {
                            throw AccountKernelError(code: "bridge", message: "账号共享状态上报失败")
                        }
                    }
                    self.publishedHost = value
                    self.hostPublicationError = nil
                } catch is CancellationError {
                    return
                } catch {
                    self.hostPublicationError = self.message(for: error)
                    return
                }
            }
        }
    }

    func activate() {
        guard !active else { return }
        active = true
        schedulePolling()
        managedHostTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.checkManagedHost()
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
            }
        }
        updateHostIfNeeded()
    }

    func setForeground(_ foreground: Bool) {
        guard foreground != self.foreground else { return }
        self.foreground = foreground
        if active { schedulePolling() }
    }

    func stop() {
        active = false
        lineLogin = nil
        pollTask?.cancel()
        pollTask = nil
        managedHostTask?.cancel()
        managedHostTask = nil
        managedHostExpiry?.cancel()
        if managedHostBound { setManagedHostMode(.blocked) }
        hostUpdateTask?.cancel()
        hostUpdateTask = nil
        if let process = bridge as? AccountKernelProcess { Task { await process.stop() } }
    }

    func retry() {
        transportError = nil
        revision = nil
        if active { schedulePolling() } else { activate() }
    }

    private func schedulePolling() {
        pollTask?.cancel()
        let interval: Duration = .seconds(foreground ? 1 : 5)
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                do { try await Task.sleep(for: interval) } catch { return }
            }
        }
    }

    func refresh(force: Bool = false) async {
        requestSequence &+= 1
        let sequence = requestSequence
        do {
            let result: AccountStateUpdate = try await bridge.call("account.state", params: AccountStateParameters(since: force ? nil : revision))
            guard !Task.isCancelled, sequence > appliedSequence else { return }
            appliedSequence = sequence
            transportError = nil
            updateHostIfNeeded()
            switch result {
            case .changed(let state):
                snapshot = state
                incidentMonitor?.reconcile(state, through: bridge)
                reconcileManagedHostIdentity()
                revision = state.rev
                if remembersConfiguration {
                    preferences.set(!state.server.url.isEmpty, forKey: Self.configuredKey)
                }
                if state.account == nil {
                    enrollmentLink = nil
                    pendingDevice = nil
                    pendingCode = nil
                }
            case .unchanged(let rev):
                revision = rev
            }
            addressBook.reconcile(snapshot, through: bridge)
            wake.reconcile(snapshot)
            deliverLineLogin()
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, sequence > appliedSequence else { return }
            appliedSequence = sequence
            revision = nil
            transportError = message(for: error)
        }
    }

    private func reconcileManagedHostIdentity() {
        let identity = AccountInstallationBinding(snapshot: snapshot)
        guard identity != managedHostIdentity else { return }
        managedHostIdentity = identity
        managedHostExpiry?.cancel()
        setManagedHostMode(managedHostBound ? .blocked : .personal)
    }

    private func checkManagedHost() async {
        guard let identity = managedHostIdentity else { return }
        let started = ContinuousClock.now
        do {
            let policy: HostPolicy = try await bridge.call("account.organization.hostAccess", params: Empty())
            guard !Task.isCancelled, identity == managedHostIdentity else { return }
            managedHostExpiry?.cancel()
            guard managedHostBinding == nil || managedHostBinding == identity else { return }
            if policy.organizationId != nil || policy.detached == true {
                managedHostBinding = identity
                managedHostBound = true
                if remembersConfiguration, let data = try? JSONEncoder().encode(identity) {
                    preferences.set(data, forKey: Self.managedHostBindingKey)
                }
            }
            guard policy.organizationId != nil else {
                setManagedHostMode(managedHostBound ? .blocked : .personal)
                return
            }
            let deadline = started.advanced(by: .seconds(12))
            guard deadline > ContinuousClock.now else { setManagedHostMode(.blocked); return }
            setManagedHostMode(policy.required ? .organization : .personal, until: deadline)
            managedHostExpiry = Task { [weak self] in
                do { try await ContinuousClock().sleep(until: deadline) } catch { return }
                self?.setManagedHostMode(.blocked)
            }
        } catch {
            guard !Task.isCancelled, identity == managedHostIdentity else { return }
            if !managedHostBound { setManagedHostMode(.personal) }
        }
    }

    func clearManagedHostBinding() {
        guard managedHostIdentity == nil, managedHostBound else { return }
        managedHostBound = false
        managedHostBinding = nil
        preferences.removeObject(forKey: Self.managedHostBindingKey)
        setManagedHostMode(.personal)
    }

    private func setManagedHostMode(_ mode: ManagedHostMode, until deadline: ContinuousClock.Instant? = nil) {
        managedHostAccess.update(mode, until: deadline)
        if managedHostMode != mode { managedHostMode = mode }
    }

    func setServer(_ url: String) { configure(url, fingerprint: nil) }
    func rejectServerPin() { pendingPin = nil }

    func trustServer() {
        guard let pin = pendingPin else { return }
        configure(pin.url, fingerprint: pin.fingerprint)
    }

    func clearServer() {
        perform { owner in
            let _: Acknowledgement = try await owner.bridge.call("account.server.clear", params: Empty())
            owner.addressBook.invalidate()
            owner.wake.invalidate()
            owner.pendingPin = nil
        }
    }

    private func configure(_ url: String, fingerprint: String?) {
        perform { owner in
            let response: ServerReply = try await owner.bridge.call("account.server.set", params: ServerRequest(url: url, fingerprint: fingerprint))
            if !response.needsPin, owner.snapshot?.server.url != url {
                owner.addressBook.invalidate()
                owner.wake.invalidate()
            }
            owner.pendingPin = response.needsPin ? response.fingerprint.map { ServerPin(url: url, fingerprint: $0) } : nil
        }
    }

    func login(username: String, password: String, totp: String) {
        perform { owner in
            let _: Accepted = try await owner.bridge.call("account.login.password", params: PasswordRequest(
                username: username, password: password, totp: totp.isEmpty ? nil : totp
            ))
        }
    }

    func login(link: String) {
        perform { owner in
            let _: Accepted = try await owner.bridge.call("account.login.link", params: LinkRequest(link: link))
        }
    }

    func startDeviceCode() {
        perform { owner in
            let _: DeviceCode = try await owner.bridge.call("account.login.deviceCode", params: Empty())
        }
    }

    func cancelLogin() {
        perform { owner in
            let _: Acknowledgement = try await owner.bridge.call("account.login.cancel", params: Empty())
        }
    }

    func logout() {
        perform { owner in
            let _: Acknowledgement = try await owner.bridge.call("account.logout", params: Empty())
            owner.addressBook.invalidate()
            owner.wake.invalidate()
        }
    }

    func rename(_ uuid: UUID, to name: String) {
        perform { owner in
            let _: Acknowledgement = try await owner.bridge.call("account.devices.rename", params: Rename(uuid: uuid.uuidString.lowercased(), name: name))
        }
    }

    func remove(_ uuid: UUID) {
        perform { owner in
            let _: Acknowledgement = try await owner.bridge.call("account.devices.remove", params: DeviceKey(uuid: uuid.uuidString.lowercased()))
        }
    }

    /// A one-time link that signs this Mac's login window in as its own device of this account.
    func loginWindowEnrollmentLink() async throws -> String {
        let invite: EnrollmentLink = try await bridge.call("account.enroll.createLink", params: Empty())
        return invite.link
    }

    func createEnrollmentLink() {
        perform { owner in
            owner.enrollmentLink = try await owner.bridge.call("account.enroll.createLink", params: Empty())
        }
    }

    func lookupDeviceCode(_ code: String) {
        perform { owner in
            let response: LookupReply = try await owner.bridge.call("account.enroll.lookup", params: CodeLookup(userCode: code))
            owner.pendingDevice = response.device
            owner.pendingCode = code
        }
    }

    func approveDeviceCode(_ approve: Bool) {
        guard let code = pendingCode else { return }
        perform { owner in
            let _: Acknowledgement = try await owner.bridge.call("account.enroll.approve", params: CodeApproval(userCode: code, approve: approve))
            owner.pendingDevice = nil
            owner.pendingCode = nil
        }
    }

    func openWeb() {
        perform { owner in
            let response: WebReply = try await owner.bridge.call("account.webLink", params: Empty())
            try owner.openHTTP(response.url)
        }
    }

    func setPlatformRelayEnabled(_ node: String, enabled: Bool) {
        perform { owner in
            try await AccountLineCommands.setPlatformRelayEnabled(node, enabled: enabled, through: owner.bridge)
        }
    }

    func setLineEnabled(_ line: String, enabled: Bool) {
        perform { owner in
            try await AccountLineCommands.setEnabled(line, enabled: enabled, through: owner.bridge)
        }
    }

    func setPublicNetworkMode(_ mode: String, fixedNodeID: String? = nil) {
        perform { owner in
            _ = try await AccountLineCommands.setPublicNetworkMode(mode, fixedNodeID: fixedNodeID, through: owner.bridge)
        }
    }

    func startLineLogin(_ line: String) {
        guard lineLogin == nil, let handoff = AccountLineLoginHandoff(lineID: line, snapshot: snapshot) else { return }
        perform { owner in
            try await AccountLineCommands.startLogin(line, through: owner.bridge)
            guard owner.active else { return }
            owner.lineLogin = handoff
        }
    }

    func cancelLineLoginWait() { lineLogin = nil }

    private func deliverLineLogin() {
        guard let lineLogin else { return }
        switch lineLogin.state(in: snapshot) {
        case .waiting:
            break
        case .ready(let url):
            self.lineLogin = nil
            if !openAccountURL(url) { actionError = "无法打开线路网页登录" }
        case .finished:
            self.lineLogin = nil
        case .invalidURL:
            self.lineLogin = nil
            actionError = "账号内核返回的线路登录地址无效"
        }
    }

    func openLoginPage(_ address: String) {
        guard snapshot?.login.webURL == address else { return }
        do { try openHTTP(address) } catch { actionError = message(for: error) }
    }

    func openPublicPage(_ path: String) {
        guard let origin = snapshot?.server.webURL, !origin.isEmpty else { return }
        do { try openHTTP(origin + path) } catch { actionError = message(for: error) }
    }

    func updateSettings(accountDirect: Bool? = nil, confirmAccountDirect: Bool? = nil) {
        perform { owner in
            let _: AccountSettingsState = try await owner.bridge.call("account.settings.set", params: Settings(
                accountDirect: accountDirect, confirmAccountDirect: confirmAccountDirect
            ))
        }
    }

    func updateTelemetry(_ reviewed: AccountTelemetry, enabled: Bool, canEnable: @escaping () -> Bool) {
        perform { owner in
            guard reviewed == AccountTelemetry(owner.snapshot, kind: reviewed.kind), !enabled || canEnable() else {
                throw DeskError.invalid("账号或本机控制状态已变化")
            }
            try await reviewed.setEnabled(enabled, through: owner.bridge)
        }
    }

    func updateIDConnect(_ patch: AccountIDConnectPatch) {
        perform { owner in _ = try await AccountIDConnection.set(patch, through: owner.bridge) }
    }

    func saveIDConnectPassword(_ password: String) {
        perform { owner in try await AccountIDConnection.savePassword(password, through: owner.bridge) }
    }

    func refreshIDConnectCode() {
        perform { owner in _ = try await AccountIDConnection.refreshCode(through: owner.bridge) }
    }

    func dismissNotice(_ id: String) {
        perform { owner in
            let _: Acknowledgement = try await owner.bridge.call("account.notices.dismiss", params: NoticeKey(id: id))
        }
    }

    private func openHTTP(_ address: String) throws {
        guard let url = URL(string: address), url.scheme == "https", url.host != nil, url.user == nil, url.password == nil,
              openAccountURL(url) else {
            throw AccountKernelError(code: "web", message: "无法打开账号网页")
        }
    }

    private func perform(_ operation: @escaping @MainActor (AccountModel) async throws -> Void) {
        guard !busy else { return }
        activate()
        actionError = nil
        busy = true
        Task { [weak self] in
            guard let self else { return }
            defer { self.busy = false }
            do {
                try await operation(self)
                await self.refresh(force: true)
            } catch {
                self.actionError = self.message(for: error)
            }
        }
    }

    private func message(for error: Error) -> String {
        (error as? AccountKernelError)?.message ?? "账号功能暂时不可用，请重试"
    }
}

private enum EmbeddedTailnetExecutable {
    static var accountURL: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/QuietDeskTailnet")
    }
}
