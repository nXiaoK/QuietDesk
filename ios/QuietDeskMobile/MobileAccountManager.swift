import Combine
import Foundation
import Network
import QuietDeskCore
#if os(iOS)
import QuietDeskAccountHelper
import UIKit
#else
import Darwin
#endif

private final class MobileAccountCABI: @unchecked Sendable {
    typealias Start = @convention(c) (UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>?
    typealias Request = @convention(c) (UInt64, UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>?
    typealias Stop = @convention(c) (UInt64) -> Void
    typealias Free = @convention(c) (UnsafeMutablePointer<CChar>?) -> Void

    let start: Start
    let request: Request
    let stop: Stop
    let free: Free
    private let library: UnsafeMutableRawPointer?

    #if os(iOS)
    init() {
        self.library = nil
        self.start = qd_account_start
        self.request = qd_account_request
        self.stop = qd_account_stop
        self.free = qd_mobile_free_string
    }
    #else
    init(dylibPath: String) throws {
        // The Go runtime owns threads and signal handlers beyond an account's
        // lifetime. Keep its image mapped when the next native client starts.
        guard let library = dlopen(dylibPath, RTLD_NOW | RTLD_LOCAL | RTLD_NODELETE) else {
            throw DeskError.invalid("无法加载账号内核")
        }
        func load<T>(_ name: String) throws -> T {
            guard let symbol = dlsym(library, name) else {
                throw DeskError.invalid("账号内核缺少所需接口")
            }
            return unsafeBitCast(symbol, to: T.self)
        }
        do {
            self.start = try load("qd_account_start")
            self.request = try load("qd_account_request")
            self.stop = try load("qd_account_stop")
            self.free = try load("qd_mobile_free_string")
        } catch {
            dlclose(library)
            throw error
        }
        self.library = library
    }
    #endif

    deinit {
        if let library { dlclose(library) }
    }

    func take(_ pointer: UnsafeMutablePointer<CChar>?) throws -> Data {
        guard let pointer else { throw DeskError.invalid("账号内核没有返回结果") }
        defer { free(pointer) }
        return Data(String(cString: pointer).utf8)
    }
}

private final class MobileAccountTransport: AccountKernelBridge, @unchecked Sendable {
    private struct Startup: Decodable {
        var ok: Bool
        var handle: UInt64?
        var error: String?
    }

    private let native: MobileAccountCABI
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "local.quietdesk.mobile.account", qos: .userInitiated, attributes: .concurrent)
    private var handle: UInt64 = 0

    init(native: MobileAccountCABI) { self.native = native }

    deinit {
        let active = lock.withLock { handle }
        if active != 0 {
            queue.async { [native] in native.stop(active) }
        }
    }

    func start(_ data: Data) async throws {
        try await blocking {
            try self.lock.withLock {
                guard self.handle == 0 else { return }
                let raw = try String(decoding: data, as: UTF8.self).withCString { try self.native.take(self.native.start($0)) }
                let result = try JSONDecoder().decode(Startup.self, from: raw)
                guard result.ok, let handle = result.handle, handle > 0 else {
                    throw DeskError.invalid(result.error ?? "账号内核启动失败")
                }
                self.handle = handle
            }
        }
    }

    func request(_ json: Data) async throws -> Data {
        try await blocking {
            let active = self.lock.withLock { self.handle }
            guard active != 0 else {
                throw AccountKernelError(code: "not_started", message: "账号内核尚未启动")
            }
            return try String(decoding: json, as: UTF8.self).withCString {
                try self.native.take(self.native.request(active, $0))
            }
        }
    }

    private func blocking<Result: Sendable>(_ work: @escaping @Sendable () throws -> Result) async throws -> Result {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Swift.Result { try work() }) }
        }
    }
}

@MainActor
public final class MobileAccountManager: ObservableObject, AccountKernelBridge {
    public struct ServerProbe: Decodable, Sendable {
        public let name: String?
        public let registration: String?
        public let needsPin: Bool
        public let fingerprint: String?
    }

    public struct PendingDevice: Decodable, Sendable {
        public struct Device: Decodable, Sendable {
            public let name: String
            public let platform: String
            public let model: String
            public let ip: String
            public let createdAt: Int64
        }

        public let device: Device
    }

    public struct IssuedLink: Decodable, Sendable {
        public let link: String
        public let expiresAt: Int64
    }

    private struct Startup: Encodable {
        struct Device: Encodable, Sendable {
            let name: String
            let platform = "ios"
            let model: String
            let appVersion: String
            let osVersion: String
            let caps = ["viewer", "qdax1", "public-nodes1"]
        }

        let storageKey: Data
        let stateDir: String
        let device: Device
        let foreground: Bool
        let outboundProxy: OutboundProxy?
    }

    private struct OK: Decodable { let ok: Bool }
    private struct Accepted: Decodable { let accepted: Bool }
    private struct Empty: Encodable {}
    private struct StatusCode: Decodable {
        let userCode: String
        let expiresAt: Int64
    }

    public let addressBook: AccountAddressBook
    @Published public private(set) var snapshot: AccountStateSnapshot?
    @Published public private(set) var runtimeError: String?
    @Published public private(set) var isStarting = false
    private var startTask: Task<Void, any Error>?
    private var pollTask: Task<Void, Never>?
    private var foregroundTask: Task<Void, Never>?
    private let pathMonitor = NWPathMonitor()
    private var networkSignature: String?
    private var networkTask: Task<Void, Never>?
    private var foreground = true
    private var appliedForeground: Bool?
    private let transport: MobileAccountTransport
    private let stateDirectory: URL
    private let loadKey: @Sendable () throws -> Data
    private let defaults: UserDefaults?
    private let incidentMonitor: AppleIncidentMonitor?
    private let device: Startup.Device
    private static let resumeKey = "local.quietdesk.mobile.account.resume"
    private lazy var executor = MobileAccountRouteExecutor(bridge: self)

    #if os(iOS)
    public convenience init() {
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("QuietDeskMobile/Account", isDirectory: true)
        let device = UIDevice.current
        self.init(native: MobileAccountCABI(), directory: directory, defaults: .standard,
                  device: .init(name: "QuietDesk \(device.model)", model: device.model,
                                appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
                                osVersion: device.systemVersion),
                  loadKey: { try MobileAccountStorageKey.loadOrCreate() })
    }
    #else
    public convenience init(dylibPath: String, directory: URL, storageKey: Data) throws {
        self.init(native: try MobileAccountCABI(dylibPath: dylibPath), directory: directory,
                  defaults: nil, device: .init(name: "iOS interop fixture", model: "Synthetic iPhone",
                                                appVersion: "0.8.0", osVersion: "17"),
                  loadKey: { storageKey })
    }
    #endif

    private init(native: MobileAccountCABI, directory: URL,
                 defaults: UserDefaults?, device: Startup.Device, loadKey: @escaping @Sendable () throws -> Data) {
        self.transport = MobileAccountTransport(native: native)
        self.stateDirectory = directory
        self.defaults = defaults
        self.incidentMonitor = defaults.map { AppleIncidentMonitor(defaults: $0) }
        self.addressBook = AccountAddressBook(defaults: defaults ?? UserDefaults(suiteName: directory.path) ?? .standard)
        self.device = device
        self.loadKey = loadKey
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let signature = "\(path.status) \(path.availableInterfaces.map(\.name))"
            Task { @MainActor [weak self] in self?.networkPathChanged(signature) }
        }
        pathMonitor.start(queue: DispatchQueue(label: "quietdesk.account.network"))
    }

    /// 默认网络变化（Wi‑Fi/蜂窝切换、断网恢复）后通知内核立即重查账号线路，不等下一轮定时检查。
    private func networkPathChanged(_ signature: String) {
        let first = networkSignature == nil
        guard networkSignature != signature else { return }
        networkSignature = signature
        guard !first else { return }
        networkTask?.cancel()
        networkTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            guard let self, self.appliedForeground == true else { return }
            try? await self.checked("account.networkChanged", params: [String: Bool]())
        }
    }

    deinit {
        pathMonitor.cancel()
        networkTask?.cancel()
        startTask?.cancel()
        pollTask?.cancel()
        foregroundTask?.cancel()
    }

    public func resumeIfConfigured() {
        guard defaults?.bool(forKey: Self.resumeKey) == true else { return }
        Task { [weak self] in try? await self?.activate() }
    }

    public func activate() async throws {
        if let startTask {
            try await startTask.value
            if snapshot == nil { try await refresh() }
            return
        }
        if appliedForeground != nil {
            try await refresh()
            startPolling()
            return
        }

        isStarting = true
        runtimeError = nil
        let initialForeground = foreground
        let usesAppConfiguration = defaults != nil
        let task = Task.detached(priority: .userInitiated) { [transport, loadKey, stateDirectory, device] in
            let config = Startup(storageKey: try loadKey(), stateDir: stateDirectory.path, device: device,
                                 foreground: initialForeground,
                                 outboundProxy: usesAppConfiguration ? try OutboundProxyRouting.proxy(.account) : nil)
            try await transport.start(JSONEncoder().encode(config))
        }
        startTask = task
        defer {
            startTask = nil
            isStarting = false
        }
        do {
            try await task.value
            appliedForeground = initialForeground
            syncForeground()
            try await refresh()
            startPolling()
        } catch {
            runtimeError = error.localizedDescription
            throw error
        }
    }

    public func request(_ json: Data) async throws -> Data {
        try await transport.request(json)
    }

    public func setForeground(_ active: Bool) {
        guard foreground != active else { return }
        foreground = active
        syncForeground()
        startPolling()
    }

    private func syncForeground() {
        guard appliedForeground != nil, foregroundTask == nil else { return }
        foregroundTask = Task { [weak self] in
            guard let self else { return }
            defer { self.foregroundTask = nil }
            while !Task.isCancelled && self.appliedForeground != self.foreground {
                let desired = self.foreground
                do {
                    try await self.checked("account.setForeground", params: ["foreground": desired])
                    self.appliedForeground = desired
                    if desired { try await self.refresh() }
                } catch {
                    self.runtimeError = error.localizedDescription
                    return
                }
            }
        }
    }

    private func startPolling() {
        pollTask?.cancel()
        guard appliedForeground != nil else { return }
        pollTask = Task { [weak self, interval = foreground ? 1.0 : 5.0] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(interval))
                    guard !Task.isCancelled else { return }
                    try await self?.refresh()
                } catch is CancellationError {
                    return
                } catch {
                    self?.runtimeError = error.localizedDescription
                }
                if self == nil { return }
            }
        }
    }

    public func refresh() async throws {
        let update: AccountStateUpdate = try await call("account.state", params: AccountStateParameters(since: snapshot?.rev))
        try Task.checkCancellation()
        runtimeError = nil
        guard case .changed(let next) = update, next.rev >= (snapshot?.rev ?? 0) else {
            addressBook.reconcile(snapshot, through: transport)
            return
        }
        #if !os(macOS) || !QUIETDESK_FIXTURE
        guard OfficialAccount.isOrigin(next.server.url), !next.server.pinned else {
            throw DeskError.invalid("账号服务地址无效，请重新登录。")
        }
        #endif
        executor.reconcile(next, previouslyRevoked: snapshot?.revocationCutoffs ?? [:])
        addressBook.reconcile(next, through: transport)
        snapshot = next
        incidentMonitor?.reconcile(next, through: transport)
        defaults?.set(!next.server.url.isEmpty || next.account != nil, forKey: Self.resumeKey)
    }

    public func refreshLoginOptions() async throws {
        guard snapshot?.phase == .loggedOut else { return }
        let probe: ServerProbe = try await call("account.server.set", params: ["url": OfficialAccount.origin])
        guard !probe.needsPin else { throw DeskError.invalid("无法验证官方账号服务的证书。") }
        try await refresh()
    }

    #if os(macOS) && QUIETDESK_FIXTURE
    // The macOS interop harness loads a separate fixture library. No address
    // or certificate override is compiled into the iOS app.
    public func configureServer(_ url: String, fingerprint: String? = nil) async throws -> ServerProbe {
        guard MobileEnrollmentLink.fixtureOrigin(url) else {
            throw DeskError.invalid("测试服务必须位于本机")
        }
        var params = ["url": url]
        if let fingerprint { params["fingerprint"] = fingerprint }
        let result: ServerProbe = try await call("account.server.set", params: params)
        if !result.needsPin {
            if snapshot?.server.url != url { addressBook.invalidate() }
            try await refresh()
        }
        return result
    }
    #endif

    public func login(username: String, password: String, totp: String? = nil) async throws {
        var params = ["username": username, "password": password]
        if let totp { params["totp"] = totp }
        let result: Accepted = try await call("account.login.password", params: params)
        guard result.accepted else { throw DeskError.invalid("账号登录请求未被接受") }
        try await refresh()
    }

    public func login(link: String) async throws {
        guard MobileEnrollmentLink(link) != nil else { throw DeskError.invalid("请使用官方账号的登录二维码。") }
        let result: Accepted = try await call("account.login.link", params: ["link": link])
        guard result.accepted else { throw DeskError.invalid("账号登录请求未被接受") }
        try await refresh()
    }

    public func requestDeviceCode() async throws {
        let _: StatusCode = try await call("account.login.deviceCode", params: Empty())
        try await refresh()
    }

    public func cancelLogin() async throws {
        try await checked("account.login.cancel", params: Empty())
        try await refresh()
    }

    public func rename(_ device: UUID, to name: String) async throws {
        try await checked("account.devices.rename", params: ["uuid": device.uuidString.lowercased(), "name": name])
        try await refresh()
    }

    public func remove(_ device: UUID) async throws {
        try await checked("account.devices.remove", params: ["uuid": device.uuidString.lowercased()])
        try await refresh()
    }

    public func createLink() async throws -> IssuedLink {
        let issued: IssuedLink = try await call("account.enroll.createLink", params: Empty())
        guard MobileEnrollmentLink(issued.link) != nil else { throw DeskError.invalid("无法生成登录二维码。") }
        return issued
    }

    public func lookup(_ userCode: String) async throws -> PendingDevice {
        try await call("account.enroll.lookup", params: ["userCode": userCode])
    }

    public func approve(_ userCode: String, allow: Bool) async throws {
        struct Params: Encodable { let userCode: String; let approve: Bool }
        try await checked("account.enroll.approve", params: Params(userCode: userCode, approve: allow))
    }

    public func webLink(sharedNodes: Bool = false) async throws -> URL {
        guard let scope = MobileHubScope(snapshot) else { throw CancellationError() }
        return try await scope.link(sharedNodes ? .nodes : .home, through: self)
    }

    public func setExchangeRelayEnabled(_ node: String, enabled: Bool) async throws {
        try await AccountLineCommands.setExchangeRelayEnabled(node, enabled: enabled, through: self)
        try await refresh()
    }

    public func dismissNotice(_ id: String) async throws {
        try await checked("account.notices.dismiss", params: ["id": id])
        try await refresh()
    }

    public func logout() async throws {
        do {
            try await checked("account.logout", params: Empty())
            addressBook.invalidate()
        } catch {
            try? await refresh()
            throw error
        }
        try await refresh()
    }

    public func openRoute(to device: UUID, reuse: Bool = true, tool: AccountTrafficIntent? = nil) async throws -> MobileAccountRoute {
        try await openRoute(to: device, reuse: reuse, onProxy: nil, requireProxy: false, tool: tool)
    }

    func openRoute(to device: UUID, reuse: Bool = true, unattendedPIN: String = "", onProxy: (@MainActor (UUID) -> Void)?,
                   requireProxy: Bool, selectedRelay: MobileRelaySelection? = nil, tool: AccountTrafficIntent? = nil) async throws -> MobileAccountRoute {
        guard let membership = MobileAccountMembership(snapshot) else {
            throw AccountKernelError(code: "not_logged_in", message: "请先登录账号")
        }
        let route = try await executor.open(device: device, membership: membership, reuse: reuse,
                                            unattendedPIN: unattendedPIN, onProxy: onProxy, requireProxy: requireProxy,
                                            selectedRelay: selectedRelay, tool: tool)
        try validate(route)
        return route
    }

    func openIDRoute(to address: AccountAddress, secret: String?, approval: MobileIDApproval?,
                     onAwaitingHostResult: @escaping @Sendable () async -> Void,
                     onProxy: (@MainActor (UUID) -> Void)? = nil, requireProxy: Bool = false) async throws -> MobileAccountRoute {
        guard let membership = MobileAccountMembership(snapshot) else {
            throw AccountKernelError(code: "not_logged_in", message: "请先登录账号")
        }
        let route = try await executor.open(address: address, membership: membership, secret: secret,
                                           approval: approval, onAwaitingHostResult: onAwaitingHostResult,
                                           onProxy: onProxy, requireProxy: requireProxy)
        try validate(route)
        return route
    }

    func validate(_ route: MobileAccountRoute) throws {
        do {
            try Self.validate(snapshot, membership: route.membership, deviceID: route.target.uuid, offerID: route.offer?.id)
        } catch {
            route.close()
            throw error
        }
    }

    static func validate(_ snapshot: AccountStateSnapshot?, membership: MobileAccountMembership,
                         deviceID: UUID, offerID: String? = nil) throws {
        try Task.checkCancellation()
        guard MobileAccountMembership(snapshot) == membership else { throw CancellationError() }
        if let offerID {
            guard snapshot?.endedSessions?.contains(offerID) != true else {
                throw AccountKernelError(code: "no_session", message: "连接已过期，请重新发起。")
            }
        } else if snapshot?.devices.contains(where: { $0.uuid == deviceID }) != true {
            throw AccountKernelError(code: "not_found", message: "对端设备已从账号中移除")
        }
    }

    public func invalidateCredential(for device: UUID) {
        executor.invalidate(device)
    }

    private func checked<T: Encodable>(_ operation: String, params: T) async throws {
        let reply: OK = try await call(operation, params: params)
        guard reply.ok else { throw DeskError.invalid("账号操作未完成") }
    }
}
