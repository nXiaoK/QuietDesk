import Foundation
import QuietDeskCore
import Security

struct AccountKernelStart: Encodable, Sendable {
    struct Device: Encodable, Sendable {
        let name: String
        let platform: String
        let model: String
        let appVersion: String
        let osVersion: String
        let caps: [String]
        var nativeDeviceID: String? = nil
    }

    let storageKey: Data
    let device: Device
    let defaultServer: String
    let foreground: Bool
    var outboundProxy: OutboundProxy? = nil

    static func desktop(nativeDeviceID: UUID?) throws -> Self {
        let keyAccount = "account.kernel.storage"
        let key: Data
        if let stored = try KeyStore.loadSecret(account: keyAccount) {
            guard let decoded = Data(base64Encoded: stored), decoded.count == 32 else {
                throw AccountKernelError(code: "storage", message: "无法读取本机账号存储密钥，已保留原始数据")
            }
            key = decoded
        } else {
            var generated = Data(count: 32)
            let status = generated.withUnsafeMutableBytes { bytes in
                SecRandomCopyBytes(kSecRandomDefault, bytes.count, bytes.baseAddress!)
            }
            guard status == errSecSuccess else {
                throw AccountKernelError(code: "storage", message: "无法生成本机账号存储密钥")
            }
            do {
                try KeyStore.saveSecret(generated.base64EncodedString(), account: keyAccount)
            } catch {
                throw AccountKernelError(code: "storage", message: "无法保存本机账号存储密钥")
            }
            key = generated
        }
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let scalars = (Host.current().localizedName ?? "Mac").unicodeScalars
            .filter { !CharacterSet.controlCharacters.contains($0) }.prefix(64)
        let normalizedName = String(String.UnicodeScalarView(scalars))
        let name = normalizedName.isEmpty ? "Mac" : normalizedName
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.7.3"
        return Self(storageKey: key, device: Device(
            name: name, platform: "macos", model: hardwareModel(), appVersion: version,
            osVersion: "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
            caps: ["host", "viewer", "qdax1", "scope-full1", "public-nodes1", "dial-back1"], nativeDeviceID: nativeDeviceID?.uuidString.lowercased()
        ), defaultServer: OfficialAccount.origin, foreground: true, outboundProxy: try OutboundProxyRouting.proxy(.account))
    }

    private static func hardwareModel() -> String {
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 1, size < 256 else { return "Mac" }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &buffer, &size, nil, 0) == 0 else { return "Mac" }
        return String(cString: buffer)
    }
}

struct AccountHostPublication: Encodable, Equatable, Sendable {
    let sharing: Bool
    let port: UInt16
    let udp: Bool
    let lan: [String]
    var publicDirect: AccountPublicDirectEndpoint?
}

private struct DialBackEndpointCheck: Encodable {
    struct Reply: Decodable { let ok: Bool }
    let uuid: String
    let endpoint: AccountPublicDirectEndpoint
}

extension AccountKernelBridge {
    /// Consult only the helper's current directory. A missing publication or an old helper keeps the original route.
    func matchesDialBackEndpoint(_ endpoint: ReverseDirectOffer.Endpoint, for peer: UUID) async -> Bool {
        guard let address = AccountPublicDirectEndpoint(ip: endpoint.host, port: endpoint.port) else { return false }
        let check = DialBackEndpointCheck(uuid: peer.uuidString.lowercased(), endpoint: address)
        let result: DialBackEndpointCheck.Reply? = try? await call("account.dialBack.check", params: check)
        return result?.ok == true
    }
}

actor AccountKernelProcess: AccountKernelBridge {
    static let maximumLineBytes = 1 << 20
    private static let bootstrapID = UInt64.max
    private static let hostPublicationID = UInt64.max - 1

    private struct Identifier: Decodable { let id: UInt64 }
    private struct StartRequest: Encodable {
        let id: UInt64
        let op = "account.start"
        let params: AccountKernelStart
    }
    private struct StartReply: Decodable {
        struct Result: Decodable { let rev: Int64 }
        let result: Result?
        let error: AccountKernelError?
    }
    private struct HostRequest: Encodable {
        let id = AccountKernelProcess.hostPublicationID
        let op = "account.host.set"
        let params: AccountHostPublication
    }
    private struct HostReply: Decodable {
        struct Result: Decodable { let ok: Bool }
        let result: Result?
        let error: AccountKernelError?
    }
    private struct Pending {
        let continuation: CheckedContinuation<Data, Error>
        let timeout: Task<Void, Never>
    }
    private struct Child {
        let generation: UUID
        let process: Process
        let input: FileHandle
        let output: FileHandle
    }

    private let executable: URL
    private let stateDirectory: URL
    private let startParameters: @Sendable () throws -> AccountKernelStart
    private let requestTimeout: Duration
    private let restartInterval: Duration
    #if QUIETDESK_FIXTURE
    private let testLoopback: Bool
    #endif
    private let clock = ContinuousClock()
    private var child: Child?
    private var launchTask: Task<Void, Error>?
    private var readTask: Task<Void, Never>?
    private var lastLaunch: ContinuousClock.Instant?
    private var readBuffer = Data()
    private var pending: [UInt64: Pending] = [:]
    private var stopped = false
    private var desiredHost: AccountHostPublication?
    private var publishedHost: AccountHostPublication?
    private var hostPublication: Task<Void, Error>?

    init(executable: URL, stateDirectory: URL, requestTimeout: Duration = .seconds(18),
         restartInterval: Duration = .seconds(5), testLoopback: Bool = false,
         startParameters: @escaping @Sendable () throws -> AccountKernelStart) {
        self.executable = executable
        self.stateDirectory = stateDirectory
        self.requestTimeout = requestTimeout
        self.restartInterval = restartInterval
        #if QUIETDESK_FIXTURE
        self.testLoopback = testLoopback
        #endif
        self.startParameters = startParameters
    }

    func request(_ json: Data) async throws -> Data {
        guard json.count <= Self.maximumLineBytes, let identifier = try? JSONDecoder().decode(Identifier.self, from: json),
              identifier.id != 0, identifier.id < Self.hostPublicationID else { throw Self.badMessage }
        try await ensureAvailable()
        return try await send(json, id: identifier.id)
    }

    func setHost(_ value: AccountHostPublication) async throws {
        desiredHost = value
        try await ensureAvailable()
        try await publishHost()
    }

    private func publishHost() async throws {
        if let hostPublication { return try await hostPublication.value }
        guard desiredHost != publishedHost else { return }
        let task = Task { try await sendHostUpdates() }
        hostPublication = task
        defer { hostPublication = nil }
        try await task.value
    }

    private func sendHostUpdates() async throws {
        while let desiredHost, desiredHost != publishedHost {
            guard let generation = child?.generation else { throw Self.exited }
            let bytes = try JSONEncoder().encode(HostRequest(params: desiredHost))
            let response = try await send(bytes, id: Self.hostPublicationID)
            guard child?.generation == generation else { throw Self.exited }
            let reply = try JSONDecoder().decode(HostReply.self, from: response)
            if let error = reply.error { throw error }
            guard reply.result?.ok == true else { throw Self.badMessage }
            publishedHost = desiredHost
        }
    }

    func stop() {
        stopped = true
        launchTask?.cancel()
        if let child { close(child.generation, with: CancellationError()) }
    }

    private func ensureAvailable() async throws {
        if let launchTask { return try await launchTask.value }
        if child != nil { return }
        guard !stopped else { throw CancellationError() }
        guard lastLaunch.map({ $0.duration(to: clock.now) >= restartInterval }) ?? true else {
            throw AccountKernelError(code: "restarting", message: "账号辅助程序正在等待重启")
        }
        lastLaunch = clock.now
        let task = Task { try await launch() }
        launchTask = task
        defer { launchTask = nil }
        try await task.value
    }

    private func launch() async throws {
        try Task.checkCancellation()
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw AccountKernelError(code: "helper_missing", message: "找不到账号辅助程序，请重新安装 QuietDesk")
        }
        let parameters = try startParameters()
        #if !QUIETDESK_FIXTURE
        guard OfficialAccount.isOrigin(parameters.defaultServer) else { throw Self.badMessage }
        #endif
        let process = Process()
        let stdin = Pipe()
        let stdout = Pipe()
        let generation = UUID()
        process.executableURL = executable
        process.arguments = ["--account", "--state-dir", stateDirectory.path]
        #if QUIETDESK_FIXTURE
        if testLoopback { process.arguments?.append("--test-loopback") }
        #endif
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [weak self] _ in
            Task { await self?.close(generation, with: Self.exited) }
        }
        do { try process.run() } catch { throw Self.exited }
        let output = stdout.fileHandleForReading
        let input = stdin.fileHandleForWriting
        child = Child(generation: generation, process: process, input: input, output: output)
        let (stream, continuation) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .bufferingOldest(16))
        output.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                continuation.finish()
            } else if case .dropped = continuation.yield(chunk) {
                handle.readabilityHandler = nil
                continuation.finish()
            }
        }
        readTask = Task { [weak self] in
            for await chunk in stream { await self?.receive(chunk, generation: generation) }
            await self?.close(generation, with: Self.exited)
        }
        do {
            let bytes = try JSONEncoder().encode(StartRequest(id: Self.bootstrapID, params: parameters))
            let response = try await send(bytes, id: Self.bootstrapID)
            let reply = try JSONDecoder().decode(StartReply.self, from: response)
            if let error = reply.error { throw error }
            guard reply.result != nil else { throw Self.badMessage }
            try await publishHost()
        } catch {
            close(generation, with: error)
            throw error
        }
    }

    private func send(_ json: Data, id: UInt64) async throws -> Data {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled, let child else {
                    continuation.resume(throwing: Task.isCancelled ? CancellationError() : Self.exited)
                    return
                }
                guard pending[id] == nil else {
                    continuation.resume(throwing: Self.badMessage)
                    return
                }
                let timeout = Task { [weak self, requestTimeout] in
                    do { try await Task.sleep(for: requestTimeout) } catch { return }
                    await self?.finish(id, with: .failure(Self.timedOut))
                }
                pending[id] = Pending(continuation: continuation, timeout: timeout)
                var line = json
                line.append(10)
                do { try child.input.write(contentsOf: line) }
                catch { close(child.generation, with: Self.exited) }
            }
        } onCancel: { [weak self] in
            Task { await self?.finish(id, with: .failure(CancellationError())) }
        }
    }

    private func receive(_ bytes: Data, generation: UUID) {
        guard child?.generation == generation else { return }
        readBuffer.append(bytes)
        while let newline = readBuffer.firstIndex(of: 10) {
            let frame = Data(readBuffer.prefix(upTo: newline))
            readBuffer.removeSubrange(...newline)
            guard frame.count <= Self.maximumLineBytes,
                  let id = try? JSONDecoder().decode(Identifier.self, from: frame).id, id != 0 else {
                close(generation, with: Self.badMessage)
                return
            }
            finish(id, with: .success(frame))
        }
        if readBuffer.count > Self.maximumLineBytes { close(generation, with: Self.badMessage) }
    }

    private func finish(_ id: UInt64, with result: Result<Data, Error>) {
        guard let request = pending.removeValue(forKey: id) else { return }
        request.timeout.cancel()
        request.continuation.resume(with: result)
    }

    private func close(_ generation: UUID, with error: Error) {
        guard let child, child.generation == generation else { return }
        self.child = nil
        publishedHost = nil
        readTask?.cancel()
        readTask = nil
        readBuffer.removeAll(keepingCapacity: false)
        child.output.readabilityHandler = nil
        try? child.input.close()
        try? child.output.close()
        child.process.terminationHandler = nil
        for id in Array(pending.keys) { finish(id, with: .failure(error)) }
        let process = child.process
        Task.detached {
            try? await Task.sleep(for: .seconds(2))
            if process.isRunning { process.terminate() }
        }
    }

    private static let badMessage = AccountKernelError(code: "bridge", message: "账号辅助程序返回了无效消息")
    private static let exited = AccountKernelError(code: "helper_exited", message: "账号辅助程序已退出")
    private static let timedOut = AccountKernelError(code: "timeout", message: "账号请求超时")
}
