import AppKit
import Foundation
import QuietDeskCore

struct BrowserHostConfiguration: Encodable {
    var origin = ""
    var target: String?
    var signal = ""
    var port = 0
    var turn = ""
    var user = ""
    var pass = ""
}

struct BrowserHostInvitation: Codable {
    let version: String
    let target: String?
    let origin: String
    let signal: String
    let route: String
    let fingerprint: String
    let ticket: String
    let expires: Int64
    let audio: Bool?

    var code: String {
        guard let data = try? JSONEncoder().encode(self) else { return "" }
        return data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

struct BrowserHostOffer: Codable, Sendable {
    let sdp: String
    let mac: String
}

struct BrowserHostAnswer: Codable, Sendable {
    let statement: String
    let signature: String
}

struct BrowserHostExchange: Encodable, Sendable {
    struct Registration: Encodable, Sendable {
        let origin: String
        let fingerprint: String
        let expires: Int64
    }
    let route: String
    var open: Registration?
    var answer: BrowserHostAnswer?
    var close = false
}

struct BrowserHostReply: Decodable, Sendable {
    let offer: BrowserHostOffer?
}

typealias BrowserHostRendezvous = @Sendable (BrowserHostExchange) async throws -> BrowserHostReply

struct BrowserHostAccount: Sendable {
    private struct Parameters: Encodable {
        let server: String
        let device: String
        let request: BrowserHostExchange
    }

    let bridge: any AccountKernelBridge
    let server: String
    let device: String

    init(bridge: any AccountKernelBridge, snapshot: AccountStateSnapshot) {
        self.bridge = bridge
        self.server = snapshot.server.url
        self.device = snapshot.device.uuid.uuidString.lowercased()
    }

    func configure(_ configuration: inout BrowserHostConfiguration) {
        configuration.target = device
        configuration.signal = server + "/api/v1/browser/signal"
        configuration.port = 0
    }

    func exchange(_ request: BrowserHostExchange) async throws -> BrowserHostReply {
        try await bridge.call("account.browserHost", params: Parameters(server: server, device: device, request: request))
    }
}

struct BrowserCollaboration: Codable {
    var feature: String
    var action: String
    var grant: String
    var text: String? = nil
    var id: String? = nil
    var size: Int64? = nil
    var offset: Int64? = nil
    var bytes: Data? = nil
}

final class BrowserHostPipe: @unchecked Sendable {
    private struct Command: Encodable {
        let type: String
        var frame: Data?
        var grant: String?
        var request: String?
        var collaboration: BrowserCollaboration? = nil
    }

    private let input: FileHandle
    private let queue = DispatchQueue(label: "quietdesk.browser-host.pipe")
    private let audioSlots = DispatchSemaphore(value: 4)
    private let frameSlot = DispatchSemaphore(value: 1)
    private let commandSlots = DispatchSemaphore(value: 8)

    init(input: FileHandle) {
        self.input = input
        _ = fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1)
    }

    func send<T: Encodable>(_ value: T) {
        queue.async { [self] in write(value) }
    }

    func command(_ type: String, grant: String? = nil, request: String? = nil, collaboration: BrowserCollaboration? = nil) -> Bool {
        guard commandSlots.wait(timeout: .now()) == .success else { return false }
        queue.async { [self] in
            defer { commandSlots.signal() }
            write(Command(type: type, grant: grant, request: request, collaboration: collaboration))
        }
        return true
    }

    func audio(_ data: Data, grant: String) {
        guard audioSlots.wait(timeout: .now()) == .success else { return }
        queue.async { [self] in
            defer { audioSlots.signal() }
            write(Command(type: "audio", frame: data, grant: grant))
        }
    }

    func frame(_ data: Data) {
        guard frameSlot.wait(timeout: .now()) == .success else { return }
        queue.async { [self] in
            defer { frameSlot.signal() }
            write(Command(type: "frame", frame: data))
        }
    }

    private func write<T: Encodable>(_ value: T) {
        guard var line = try? JSONEncoder().encode(value) else { return }
        line.append(10)
        try? input.write(contentsOf: line)
    }
}

@MainActor
final class BrowserHostSession: ObservableObject {
    private struct BrowserInput: Decodable {
        let kind: RemoteInput.Kind
        let x: Double?
        let y: Double?
        let button: Int?
        let keyCode: UInt16?
        let flags: UInt64?
        let deltaX: Double?
        let deltaY: Double?
        let clicks: Int?
        let isRepeat: Bool?

        func validatedInput() throws -> RemoteInput {
            var input = RemoteInput(kind: kind)
            input.flags = flags ?? 0
            switch kind {
            case .keyDown, .keyUp, .flags:
                guard let keyCode else { throw DeskError.invalid("网页键盘输入缺少键码") }
                input.keyCode = keyCode
                input.isRepeat = isRepeat ?? false
            case .move, .drag, .down, .up, .scroll:
                guard let x, let y else { throw DeskError.invalid("网页指针输入缺少坐标") }
                input.x = x
                input.y = y
                input.button = button ?? 0
                input.clicks = clicks ?? 1
                input.deltaX = deltaX ?? 0
                input.deltaY = deltaY ?? 0
            default:
                throw DeskError.invalid("当前网页会话不支持此输入")
            }
            try input.validate()
            return input
        }
    }

    private struct Event: Decodable {
        let type: String
        let pair: BrowserHostInvitation?
        let answer: BrowserHostAnswer?
        let x: Double?
        let y: Double?
        let grant: String?
        let request: String?
        let input: BrowserInput?
        let collaboration: BrowserCollaboration?
        let receiveFiles: Bool?
        let features: [String]?
    }

    @Published private(set) var invitation: BrowserHostInvitation?
    @Published private(set) var running = false
    @Published private(set) var connected = false
    @Published private(set) var viewing = false
    @Published private(set) var control = false
    @Published private(set) var continuous = false
    @Published private(set) var controlRequest: String?
    @Published private(set) var status = ""

    let files = BrowserHostFiles()
    @Published private(set) var browserReceivesFiles = false
    @Published private(set) var collaborationFeatures: Set<String> = []
    var collaborationReady: Bool { !collaborationFeatures.isEmpty }
    @Published private(set) var collaborationGrants: [String: String] = [:]
    @Published private(set) var chatTranscript: [String] = []
    @Published private(set) var receivedText: [String: String] = [:]

    func setCollaboration(_ feature: String, enabled: Bool, grant explicitGrant: String? = nil) {
        guard viewing, collaborationFeatures.contains(feature) else { return }
        let grant = enabled ? (explicitGrant ?? UUID().uuidString) : ""
        collaborationGrants[feature] = enabled ? grant : nil
        receivedText[feature] = nil
        if feature == "files" { files.reset() }
        if feature == "chat" { chatTranscript.removeAll() }
        sendCollaboration(.init(feature: feature, action: "permission", grant: grant))
    }

    func sendText(_ text: String, feature: String) {
        guard let grant = collaborationGrants[feature], !text.isEmpty, text.utf8.count <= (feature == "chat" ? 1024 : 4096) else { return }
        if sendCollaboration(.init(feature: feature, action: "text", grant: grant, text: text)), feature == "chat" {
            appendChat("我：" + text)
        }
    }

    private func appendChat(_ message: String) {
        if chatTranscript.count == 20 { chatTranscript.removeFirst() }
        chatTranscript.append(message)
    }

    @discardableResult
    private func sendCollaboration(_ message: BrowserCollaboration) -> Bool {
        if writer?.command("collaboration", collaboration: message) == true { return true }
        stop("网页会话繁忙，已结束")
        return false
    }

    func sendDisplayOptions(_ options: String) {
        guard let grant = collaborationGrants["displays"] else { return }
        sendCollaboration(.init(feature: "displays", action: "options", grant: grant, text: options))
    }

    var onSelectDisplay: ((String) -> Void)?
    var onClick: ((Double, Double) -> Void)?
    var onStop: (() -> Void)?
    var onInput: ((RemoteInput) -> Void)?
    var onRelease: (() -> Void)?
    private var report: ConnectionReportRecorder?
    private var process: Process?
    private var controlGrant: String?
    private var accountTask: Task<Void, Never>?
    private var leaseTask: Task<Void, Never>?
    private var closeAccountRoute: (() -> Void)?
    private var pendingAnswer: BrowserHostAnswer?
    private(set) var writer: BrowserHostPipe?

    func start(
        _ configuration: BrowserHostConfiguration,
        executable: URL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/QuietDeskTailnet"),
        stateDirectory: URL,
        rendezvous: BrowserHostRendezvous? = nil,
        diagnostics: () -> ConnectionReportRecorder? = { nil }
    ) throws {
        guard !running else { return }
        report = diagnostics()
        let child = Process()
        child.executableURL = executable
        child.arguments = ["--browser-host", stateDirectory.path]
        let input = Pipe(), output = Pipe()
        child.standardInput = input
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice
        do { try child.run() }
        catch {
            report?.finish(.unavailable)
            report = nil
            throw error
        }

        let pipe = BrowserHostPipe(input: input.fileHandleForWriting)
        writer = pipe
        files.send = { [weak self] message in
            guard let self, let grant = self.collaborationGrants["files"] else { return }
            var authorized = message
            authorized.grant = grant
            self.sendCollaboration(authorized)
        }
        process = child
        running = true
        status = "正在创建邀请"
        pipe.send(configuration)

        let events = AsyncStream<Event>(bufferingPolicy: .bufferingOldest(128)) { continuation in
            DispatchQueue.global(qos: .utility).async {
                let reader = output.fileHandleForReading
                var pending = Data()
                while true {
                    let chunk = reader.availableData
                    if chunk.isEmpty { break }
                    pending.append(chunk)
                    while let newline = pending.firstIndex(of: 10) {
                        guard let event = try? JSONDecoder().decode(Event.self, from: pending[..<newline]) else {
                            continuation.finish()
                            return
                        }
                        if case .dropped = continuation.yield(event) {
                            continuation.finish()
                            return
                        }
                        pending.removeSubrange(...newline)
                    }
                }
                continuation.finish()
            }
        }
        Task { [weak self] in
            for await event in events {
                guard let self, self.process === child else { return }
                self.receive(event, rendezvous: rendezvous)
            }
            guard let self, self.process === child else { return }
            self.stop(self.invitation == nil && !self.connected ? "网页接入未能启动，请检查接入配置" : "网页会话已结束")
        }
    }

    func grantView() {
        guard connected, !viewing, let writer else { return }
        viewing = true
        status = "已批准观看"
        if !writer.command("view") { stop("网页会话繁忙，已结束") }
    }

    func setControl(_ enabled: Bool) {
        guard viewing else { return }
        if enabled {
            guard controlRequest == nil, !continuous else { return }
            controlGrant = UUID().uuidString
            control = true
            sendControl("control")
        } else {
            let request = controlRequest
            clearControl(release: continuous)
            if writer?.command("revoke", request: request) != true {
                stop("网页会话繁忙，已结束")
            }
        }
    }

    func grantContinuousControl() {
        guard viewing, controlRequest != nil, !continuous else { return }
        controlGrant = UUID().uuidString
        continuous = true
        sendControl("continuous")
    }

    private func sendControl(_ command: String) {
        if writer?.command(command, grant: controlGrant, request: controlRequest) != true {
            stop("网页会话繁忙，已结束")
        }
    }

    private func clearControl(release: Bool) {
        if release { onRelease?() }
        control = false
        continuous = false
        controlGrant = nil
        controlRequest = nil
    }

    func stop(_ message: String = "网页会话已结束", reason: ConnectionReportRecorder.Reason = .unknown) {
        report?.finish(reason)
        report = nil
        let child = process
        process = nil
        accountTask?.cancel()
        accountTask = nil
        leaseTask?.cancel()
        leaseTask = nil
        pendingAnswer = nil
        closeAccountRoute?()
        closeAccountRoute = nil
        if child?.isRunning == true { child?.terminate() }
        writer = nil
        running = false
        connected = false
        viewing = false
        collaborationFeatures.removeAll()
        browserReceivesFiles = false
        files.reset()
        files.send = nil
        collaborationGrants.removeAll()
        receivedText.removeAll()
        chatTranscript.removeAll()
        clearControl(release: true)
        invitation = nil
        status = message
        let cleanup = onStop
        onStop = nil
        onSelectDisplay = nil
        onClick = nil
        onInput = nil
        onRelease = nil
        cleanup?()
    }

    private func renewAccountLease() {
        leaseTask?.cancel()
        leaseTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(12)) } catch { return }
            self?.stop("账号信令连接超时")
        }
    }

    private func openAccountRoute(_ invite: BrowserHostInvitation, rendezvous: @escaping BrowserHostRendezvous) {
        guard let pipe = writer else { return }
        status = "正在登记账号接入"
        renewAccountLease()
        accountTask = Task { [weak self] in
            do {
                let registration = BrowserHostExchange.Registration(
                    origin: invite.origin, fingerprint: invite.fingerprint, expires: invite.expires)
                _ = try await rendezvous(.init(route: invite.route, open: registration))
                guard let self, self.writer === pipe, !Task.isCancelled else {
                    _ = try? await Task.detached { try await rendezvous(.init(route: invite.route, close: true)) }.value
                    return
                }
                self.closeAccountRoute = {
                    Task { _ = try? await rendezvous(.init(route: invite.route, close: true)) }
                }
                self.invitation = invite
                self.status = "等待浏览器配对"
                self.renewAccountLease()
                while !Task.isCancelled {
                    try await Task.sleep(for: .seconds(2))
                    let answer = self.pendingAnswer
                    self.pendingAnswer = nil
                    let reply = try await rendezvous(.init(route: invite.route, answer: answer))
                    guard self.writer === pipe, !Task.isCancelled else { return }
                    self.renewAccountLease()
                    if let offer = reply.offer {
                        struct OfferCommand: Encodable {
                            let type = "offer"
                            let offer: BrowserHostOffer
                        }
                        pipe.send(OfferCommand(offer: offer))
                    }
                }
            } catch {
                if self?.writer === pipe, !Task.isCancelled { self?.stop(error.localizedDescription) }
            }
        }
    }

    private func receive(_ event: Event, rendezvous: BrowserHostRendezvous?) {
        switch event.type {
        case "pair":
            if let invite = event.pair, let rendezvous {
                openAccountRoute(invite, rendezvous: rendezvous)
                return
            }
            invitation = event.pair
            status = "等待浏览器配对"
        case "answer":
            pendingAnswer = event.answer
        case "connected":
            report?.connected(peerPlatform: "browser")
            invitation = nil
            connected = true
            status = "浏览器已配对，等待本机批准观看"
        case "collaboration-ready":
            if viewing { collaborationFeatures = Set(event.features ?? []) }
            browserReceivesFiles = event.receiveFiles == true
        case "collaboration":
            guard let message = event.collaboration, collaborationGrants[message.feature] == message.grant else { return }
            if message.feature == "displays" {
                if let id = message.text { onSelectDisplay?(id) }
                return
            }
            if message.feature == "files" {
                files.receive(message)
                return
            }
            receivedText[message.feature] = message.text
            if message.feature == "chat", let text = message.text { appendChat("网页：" + text) }
        case "request-control":
            clearControl(release: false)
            controlRequest = event.request
        case "view-only":
            if controlRequest == event.request { clearControl(release: continuous) }
        case "input", "release":
            guard continuous, let controlGrant, event.grant == controlGrant else { return }
            if event.type == "release" {
                onRelease?()
            } else {
                do {
                    guard let input = event.input else { throw DeskError.invalid("网页输入缺少事件") }
                    onInput?(try input.validatedInput())
                } catch {
                    stop(error.localizedDescription)
                }
            }
        case "click":
            guard control, let controlGrant, event.grant == controlGrant, let x = event.x, let y = event.y else { return }
            self.controlGrant = nil
            control = false
            onClick?(x, y)
        default:
            break
        }
    }
}
