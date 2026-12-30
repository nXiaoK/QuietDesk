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
    private struct Empty: Encodable {}
    private struct Acknowledgement: Decodable { let ok: Bool }
    private struct Accepted: Decodable { let accepted: Bool }
    private struct ServerReply: Decodable { let needsPin: Bool }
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

    let bridge: any AccountKernelBridge
    let addressBook: AccountAddressBook
    @Published private(set) var snapshot: AccountStateSnapshot?
    @Published private(set) var transportError: String?
    @Published private(set) var actionError: String?
    @Published private(set) var hostPublicationError: String?
    @Published private(set) var active = false
    @Published private(set) var busy = false
    @Published private(set) var enrollmentLink: EnrollmentLink?
    @Published private(set) var pendingDevice: PendingDevice?
    @Published private(set) var pendingCode: String?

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
        let helper = AccountHelperExecutable.accountURL
        let directory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/\(AppDataLocation.folderName())/Account", isDirectory: true)
        let process = AccountKernelProcess(executable: helper, stateDirectory: directory) {
            try AccountKernelStart.desktop(nativeDeviceID: nativeDeviceID)
        }
        self.init(bridge: process, preferences: defaults)
        incidentMonitor = AppleIncidentMonitor(defaults: defaults)
    }

    init(bridge: any AccountKernelBridge, preferences: UserDefaults = .standard,
         remembersConfiguration: Bool = true, snapshot: AccountStateSnapshot? = nil, transportError: String? = nil,
         openAccountURL: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) }) {
        self.bridge = bridge
        self.addressBook = AccountAddressBook(defaults: preferences)
        self.preferences = preferences
        self.remembersConfiguration = remembersConfiguration
        self.openAccountURL = openAccountURL
        self.snapshot = snapshot.flatMap { Self.accepts($0) ? $0 : nil }
        self.transportError = transportError
        revision = self.snapshot?.rev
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

    private static func accepts(_ state: AccountStateSnapshot) -> Bool {
        #if QUIETDESK_FIXTURE
        return true
        #else
        return OfficialAccount.isOrigin(state.server.url) && !state.server.pinned
            && (state.server.webURL.isEmpty || OfficialAccount.isOrigin(state.server.webURL))
        #endif
    }

    var hasSavedConfiguration: Bool { preferences.bool(forKey: Self.configuredKey) }

    func startIfConfigured() {
        if hasSavedConfiguration { activate() }
    }

    func publishHost(_ publication: AccountHostPublication) {
        desiredHost = publication
        updateHostIfNeeded()
    }

    private func updateHostIfNeeded() {
        guard active, snapshot != nil, hostUpdateTask == nil, desiredHost != publishedHost else { return }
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
        updateHostIfNeeded()
    }

    func setForeground(_ foreground: Bool) {
        guard foreground != self.foreground else { return }
        self.foreground = foreground
        if active { schedulePolling() }
    }

    func stop() {
        active = false
        pollTask?.cancel()
        pollTask = nil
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
            switch result {
            case .changed(let state):
                guard Self.accepts(state) else {
                    snapshot = nil
                    addressBook.invalidate()
                    enrollmentLink = nil
                    pendingDevice = nil
                    pendingCode = nil
                    incidentMonitor = nil
                    throw AccountKernelError(code: "invalid", message: "账号来源不可用，已停止恢复，请重新登录官方账号")
                }
                snapshot = state
                incidentMonitor?.reconcile(state, through: bridge)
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
            appliedSequence = sequence
            transportError = nil
            updateHostIfNeeded()
            addressBook.reconcile(snapshot, through: bridge)
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, sequence > appliedSequence else { return }
            appliedSequence = sequence
            revision = nil
            transportError = message(for: error)
        }
    }

    func probeOfficialService() {
        perform { owner in
            let response: ServerReply = try await owner.bridge.call("account.server.set", params: ["url": OfficialAccount.origin])
            guard !response.needsPin else {
                throw AccountKernelError(code: "network", message: "无法验证官方账号服务的 TLS 证书")
            }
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
        guard OfficialAccount.isEnrollmentLink(link) else {
            actionError = "请使用官方账号的登录链接。"
            return
        }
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
        try await validatedEnrollment().link
    }

    private func validatedEnrollment() async throws -> EnrollmentLink {
        let invite: EnrollmentLink = try await bridge.call("account.enroll.createLink", params: Empty())
        guard OfficialAccount.isEnrollmentLink(invite.link) else {
            throw AccountKernelError(code: "invalid", message: "无法验证官方账号登录链接")
        }
        return invite
    }

    func createEnrollmentLink() {
        enrollmentLink = nil
        perform { owner in
            owner.enrollmentLink = try await owner.validatedEnrollment()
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

    func openWeb(section: String? = nil) {
        perform { owner in
            let params: [String: String] = section.map { ["section": $0] } ?? [:]
            let response: WebReply = try await owner.bridge.call("account.webLink", params: params)
            try owner.openHTTP(response.url)
        }
    }

    func setExchangeRelayEnabled(_ node: String, enabled: Bool) {
        perform { owner in
            try await AccountLineCommands.setExchangeRelayEnabled(node, enabled: enabled, through: owner.bridge)
        }
    }

    func setPlatformRelayEnabled(_ node: String, enabled: Bool) {
        perform { owner in
            try await AccountLineCommands.setPlatformRelayEnabled(node, enabled: enabled, through: owner.bridge)
        }
    }

    func openLoginPage(_ address: String) {
        guard snapshot?.login.webURL == address else { return }
        do { try openHTTP(address) } catch { actionError = message(for: error) }
    }

    func openPublicPage(_ path: String) {
        guard let origin = snapshot?.server.webURL, OfficialAccount.isOrigin(origin),
              path == "/register" || path == "/forgot" else { return }
        do { try openHTTP(OfficialAccount.origin + path) } catch { actionError = message(for: error) }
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
        guard let url = OfficialAccount.webURL(address), openAccountURL(url) else {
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

private enum AccountHelperExecutable {
    static var accountURL: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/QuietDeskAccountHelper")
    }
}
