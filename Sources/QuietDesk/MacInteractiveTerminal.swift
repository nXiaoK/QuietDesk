import Combine
import Darwin
import Foundation
import Network
import QuietDeskCore

// The desktop connection carries opaque SSH bytes. Only one chunk per direction can
// be outstanding, so terminal traffic cannot fill the desktop transport's send queue.
@MainActor
final class MacInteractiveTerminal: ObservableObject {
    enum Duration: Int, CaseIterable {
        case five = 5, fifteen = 15, thirty = 30
    }

    enum State: Equatable {
        case idle, requested, approved, connecting, connected, ended(End)
    }

    enum End: String, Codable {
        case denied, closed, revoked, expired, unavailable, disconnected, failed

        var title: String {
            switch self {
            case .denied: "被控端未批准此次终端请求"
            case .closed: "终端连接已结束"
            case .revoked: "被控端已撤销终端授权"
            case .expired: "终端授权已到期"
            case .unavailable: "当前会话无法使用交互式终端"
            case .disconnected: "桌面会话已断开，终端连接已关闭"
            case .failed: "终端连接失败，请检查被控端的 SSH 服务和端口"
            }
        }
    }

    private enum Operation: Codable {
        case request, approve(Int), connect, ready, data(Data), ack, end(End)
    }

    private struct Frame: Codable {
        let id: UUID
        let operation: Operation
    }

    private static let chunkSize = 8192
    private static let frameLimit = 11264
    private let host: Bool
    private let sleepUntilExpiry: (Int) async throws -> Void
    private let queue = DispatchQueue(label: "quietdesk.interactive-terminal", qos: .utility)
    private weak var extensions: AppleSessionExtensions?
    private var send: (Message) -> Void = { _ in }
    private var allowed: () -> Bool = { false }
    private var mayRequest: () -> Bool = { false }
    private var unattendedApproval: () -> (UInt16, () -> Bool)? = { nil }
    private var unattendedValid: (() -> Bool)?
    private var unattendedMonitor: Task<Void, Never>?
    private var activity: (Bool) -> Void = { _ in }
    private var id: UUID?
    private var listener: NWListener?
    private var directory: String?
    private var socket: NWConnection?
    private var deadline: Task<Void, Never>?
    private var connectDeadline: Task<Void, Never>?
    private(set) var port: UInt16?
    private var readEnd: End?
    private var awaitingAck = false
    private var writing = false

    @Published private(set) var state = State.idle
    @Published private(set) var available = false
    @Published private(set) var socketPath: String?
    @Published private(set) var leaseMinutes: Int?
    private(set) var requestedAt: TimeInterval = 0
    var hasRequest: Bool { state == .requested }
    var hasSession: Bool { id != nil }
    var stateChanged: (() -> Void)?

    init(host: Bool, sleepUntilExpiry: @escaping (Int) async throws -> Void = {
        try await Task.sleep(for: .seconds($0))
    }) {
        self.host = host
        self.sleepUntilExpiry = sleepUntilExpiry
    }

    func register(in extensions: AppleSessionExtensions, allowed: @escaping () -> Bool,
                  mayRequest: @escaping () -> Bool = { true },
                  unattendedApproval: @escaping () -> (UInt16, () -> Bool)? = { nil },
                  activity: @escaping (Bool) -> Void, send: @escaping (Message) -> Void) {
        self.extensions = extensions
        self.allowed = allowed
        self.mayRequest = mayRequest
        self.unattendedApproval = unattendedApproval
        self.activity = activity
        self.send = send
        extensions.registerOutbound(.unattendedTerminal)
        extensions.register(.terminalSession, requiring: .interactiveTerminal,
                            consent: { .init(hostAllows: true, viewerAllows: true) },
                            onEnd: { [weak self] in self?.sessionEnded() }) { [weak self] message in
            self?.receive(message)
        }
    }

    func accessChanged() {
        available = extensions?.capabilities?.negotiated.contains(.interactiveTerminal) == true && allowed()
        if !available { finish(.unavailable) }
        else if unattendedValid?() == false { finish(.revoked) }
    }

    func request() {
        accessChanged()
        guard !host, available, id == nil else { return }
        let id = UUID()
        self.id = id
        update(.requested)
        expire(after: 65, reason: .denied)
        send(.request, id: id)
    }

    func approve(port: UInt16, duration: Duration) {
        guard host, let id, state == .requested, port != 0 else { return }
        guard allowed() else { finish(.unavailable); return }
        self.port = port
        leaseMinutes = duration.rawValue
        update(.approved)
        expire(after: duration.rawValue * 60, reason: .expired)
        send(.approve(duration.rawValue), id: id)
    }

    func close() {
        finish(host ? (state == .requested ? .denied : .revoked) : .closed)
    }

    private func sessionEnded() {
        available = false
        finish(.disconnected, notifyPeer: false)
    }

    private func receive(_ message: Message) {
        guard message.payload.count <= Self.frameLimit,
              let frame = try? Wire.readJSON(Frame.self, message.payload) else {
            finish(.failed)
            return
        }
        if host, case .request = frame.operation {
            if id == frame.id { return }
            guard id == nil, allowed(), mayRequest() else { send(.end(.denied), id: frame.id); return }
            id = frame.id
            requestedAt = SessionClock.uptime
            if extensions?.capabilities?.negotiated.contains(.unattendedTerminal) == true,
               let (port, valid) = unattendedApproval(), valid() {
                unattendedValid = valid
                state = .requested
                approve(port: port, duration: .five)
                unattendedMonitor = Task { [weak self] in
                    while !Task.isCancelled {
                        do { try await Task.sleep(for: .seconds(1)) } catch { return }
                        guard let self else { return }
                        self.accessChanged()
                    }
                }
                return
            }
            update(.requested)
            expire(after: 60, reason: .denied)
            return
        }
        guard id == frame.id else { return }
        guard unattendedValid?() != false else { finish(.revoked); return }
        switch frame.operation {
        case .approve(let minutes) where !host && state == .requested:
            guard Duration(rawValue: minutes) != nil else { finish(.failed); return }
            leaseMinutes = minutes
            update(.approved)
            expire(after: minutes * 60, reason: .expired)
            do { try listen(id: frame.id) } catch { finish(.failed) }
        case .connect where host && state == .approved:
            guard allowed(), let port else { finish(.unavailable); return }
            let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
            startSocket(connection, id: frame.id)
        case .ready where !host && state == .connecting:
            connectDeadline?.cancel()
            update(.connected)
            activity(true)
            read(id: frame.id)
        case .data(let data) where state == .connected && !writing && !data.isEmpty && data.count <= Self.chunkSize:
            writing = true
            socket?.send(content: data, completion: .contentProcessed { [weak self] error in
                Task { @MainActor in
                    guard let self, self.id == frame.id else { return }
                    guard error == nil else { self.finish(.failed); return }
                    self.writing = false
                    self.send(.ack, id: frame.id)
                }
            })
        case .ack where state == .connected && awaitingAck:
            awaitingAck = false
            if let readEnd { finish(readEnd) } else { read(id: frame.id) }
        case .end(let reason):
            finish(host ? .closed : reason, notifyPeer: false)
        default:
            finish(.failed)
        }
    }

    private func listen(id: UUID) throws {
        // mkdtemp creates a 0700 directory. A Unix socket also avoids exposing an
        // unclaimed terminal attachment to other accounts on the viewer Mac.
        var template = Array("/tmp/qd-ssh.XXXXXXXX".utf8CString)
        guard let directory = template.withUnsafeMutableBufferPointer({ buffer in
            mkdtemp(buffer.baseAddress!).map { String(cString: $0) }
        }) else {
            throw DeskError.invalid("无法创建本机终端套接字目录")
        }
        self.directory = directory
        let path = directory + "/ssh"
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .unix(path: path)
        let listener = try NWListener(using: parameters)
        self.listener = listener
        listener.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self, self.id == id, self.listener != nil else { return }
                switch state {
                case .ready: self.socketPath = path
                case .failed, .waiting: self.finish(.failed)
                default: break
                }
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in
                guard let self, self.id == id, self.state == .approved, self.listener != nil
                else { connection.cancel(); return }
                self.closeListener()
                self.startSocket(connection, id: id)
            }
        }
        listener.start(queue: queue)
    }

    private func startSocket(_ connection: NWConnection, id: UUID) {
        socket = connection
        update(.connecting)
        connectDeadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(12)) } catch { return }
            self?.finish(.failed)
        }
        connection.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self, self.id == id else { return }
                guard self.unattendedValid?() != false else { self.finish(.revoked); return }
                switch state {
                case .ready where self.state == .connecting:
                    if self.host {
                        self.connectDeadline?.cancel()
                        self.update(.connected)
                        self.activity(true)
                        self.send(.ready, id: id)
                        self.read(id: id)
                    } else {
                        self.send(.connect, id: id)
                    }
                case .failed, .waiting:
                    self.finish(.failed)
                default: break
                }
            }
        }
        connection.start(queue: queue)
    }

    private func read(id: UUID) {
        socket?.receive(minimumIncompleteLength: 1, maximumLength: Self.chunkSize) { [weak self] data, _, ended, error in
            Task { @MainActor in
                guard let self, self.id == id else { return }
                guard self.unattendedValid?() != false else { self.finish(.revoked); return }
                if let data, !data.isEmpty {
                    self.awaitingAck = true
                    self.send(.data(data), id: id)
                    if ended || error != nil { self.readEnd = error == nil ? .closed : .failed }
                } else if ended || error != nil {
                    self.finish(error == nil ? .closed : .failed)
                } else {
                    self.read(id: id)
                }
            }
        }
    }

    private func expire(after seconds: Int, reason: End) {
        deadline?.cancel()
        deadline = Task { [weak self, sleepUntilExpiry] in
            do { try await sleepUntilExpiry(seconds) } catch { return }
            self?.finish(reason)
        }
    }

    private func closeListener() {
        listener?.cancel()
        listener = nil
        socketPath = nil
        if let directory {
            try? FileManager.default.removeItem(atPath: directory)
            self.directory = nil
        }
    }

    private func finish(_ reason: End, notifyPeer: Bool = true) {
        guard let id else { return }
        self.id = nil
        unattendedMonitor?.cancel()
        unattendedMonitor = nil
        unattendedValid = nil
        deadline?.cancel()
        connectDeadline?.cancel()
        closeListener()
        socket?.cancel()
        socket = nil
        port = nil
        leaseMinutes = nil
        writing = false
        readEnd = nil
        awaitingAck = false
        if state == .connected { activity(false) }
        update(.ended(reason))
        if notifyPeer { send(.end(reason), id: id) }
    }

    private func update(_ state: State) {
        self.state = state
        stateChanged?()
    }

    private func send(_ operation: Operation, id: UUID) {
        if let message = try? Wire.json(.terminalSession, Frame(id: id, operation: operation)) {
            send(message)
        }
    }

    func sshCommand(user: String, alias: String) -> String? {
        guard let socketPath, Self.validLogin(user), Self.validLogin(alias) else { return nil }
        // The socket path is generated above and both fields use a narrow ASCII alphabet.
        return "LANG=en_US.UTF-8 /usr/bin/ssh -F /dev/null -tt -e none "
            + "-oStrictHostKeyChecking=ask -oHostKeyAlias=\(alias) -oCheckHostIP=no "
            + "-oClearAllForwardings=yes -oForwardAgent=no -oForwardX11=no "
            + "-oProxyCommand='exec /usr/bin/nc -U \(socketPath)' -l \(user) quietdesk-terminal"
    }

    private static func validLogin(_ value: String) -> Bool {
        let bytes = value.utf8
        return (1...64).contains(bytes.count) && bytes.first != 45 && bytes.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                || $0 == 45 || $0 == 46 || $0 == 95
        }
    }
}
