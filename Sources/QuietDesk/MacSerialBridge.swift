import Foundation
import QuietDeskCore

@MainActor
final class MacSerialBridge: ObservableObject {
    enum Phase { case idle, offered, awaitingPeer, forwarding }
    enum Action: UInt8 { case offer = 1, accept, data, credit, stop }
    static let chunkSize = 1024

    @Published private(set) var phase = Phase.idle
    @Published private(set) var device: SessionSerialDevice?
    @Published private(set) var status: String?
    @Published private(set) var available = false

    let host: Bool
    private(set) var requestedAt: TimeInterval = 0
    private weak var extensions: AppleSessionExtensions?
    private var allowed: () -> Bool = { false }
    private var send: (Message) -> Void = { _ in }
    private var id: UUID?
    private var port: SessionSerialPort?
    private var pending = Data()
    private var awaitingCredit = false
    private let clock = ContinuousClock()
    private let idleLimit: Duration
    private var expiry: ContinuousClock.Instant?
    private var idleExpiry: ContinuousClock.Instant?
    private var timer: Task<Void, Never>?

    init(host: Bool, idleLimit: Duration = .seconds(30)) {
        self.host = host
        self.idleLimit = idleLimit
    }

    private var permitted: Bool {
        extensions?.capabilities?.negotiated.isSuperset(of: [.serialBridge, .sessionPermissions]) == true && allowed()
    }

    func register(in extensions: AppleSessionExtensions, allowed: @escaping () -> Bool,
                  send: @escaping (Message) -> Void) {
        self.extensions = extensions
        self.allowed = allowed
        self.send = send
        extensions.register(.serialBridge, requiring: .serialBridge,
                            consent: { .init(hostAllows: true, viewerAllows: true) }, onEnd: { [weak self] in
            self?.available = false
            self?.finish("桌面会话已结束", notify: false)
        }) { [weak self] in self?.receive($0.payload) }
    }

    func accessChanged() {
        let current = permitted
        if available != current { available = current }
        if !current, id != nil { finish("串口授权已撤销") }
    }

    func approve(_ device: SessionSerialDevice) {
        guard phase == (host ? .idle : .offered) else { return }
        guard permitted else {
            finish("当前会话没有串口转发权限")
            return
        }
        do {
            port = try SessionSerialPort(device: device, reading: host)
        } catch let error as POSIXError {
            finish(error.code == .EBUSY || error.code == .EWOULDBLOCK
                   ? "串口已占用" : "无法打开串口：\(error.localizedDescription)")
            return
        } catch {
            finish("无法打开串口")
            return
        }
        self.device = device
        status = nil
        if host {
            let id = UUID()
            begin(id, phase: .awaitingPeer)
            send(Self.message(.offer, id: id))
        } else if let id {
            phase = .forwarding
            recordProgress()
            send(Self.message(.accept, id: id))
        }
    }

    func stop() { finish(phase == .offered ? "已拒绝串口转发" : "已停止串口转发") }

    static func message(_ action: Action, id: UUID, bytes: Data = Data()) -> Message {
        var payload = Data([action.rawValue])
        withUnsafeBytes(of: id.uuid) { payload.append(contentsOf: $0) }
        payload.append(bytes)
        return Message(.serialBridge, payload)
    }

    private func receive(_ payload: Data) {
        accessChanged()
        guard available, (17...(17 + Self.chunkSize)).contains(payload.count),
              let value = payload.first, let action = Action(rawValue: value),
              (payload.count > 17) == (action == .data) else { return }
        let packetID = payload.dropFirst().withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
        if action == .offer {
            if !host, phase == .idle {
                status = nil
                begin(packetID, phase: .offered)
            } else if !host, packetID != id {
                send(Self.message(.stop, id: packetID))
            }
            return
        }
        guard id == packetID else { return }
        switch action {
        case .accept where host && phase == .awaitingPeer:
            do {
                try port?.discardInput()
                phase = .forwarding
                recordProgress()
            } catch {
                finish("无法清除串口输入缓冲区")
            }
        case .data where !host && phase == .forwarding && pending.isEmpty:
            pending = Data(payload.dropFirst(17))
        case .credit where host && phase == .forwarding && awaitingCredit:
            awaitingCredit = false
            recordProgress()
        case .stop:
            finish("对端已拒绝或结束串口转发", notify: false)
        default:
            break
        }
    }

    private func begin(_ id: UUID, phase: Phase) {
        self.id = id
        requestedAt = ProcessInfo.processInfo.systemUptime
        self.phase = phase
        expiry = clock.now.advanced(by: .seconds(300))
        recordProgress()
        timer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(25)) } catch { return }
                guard let self else { return }
                self.tick(id)
            }
        }
    }

    private func recordProgress() {
        idleExpiry = clock.now.advanced(by: idleLimit)
    }

    private func tick(_ id: UUID) {
        guard self.id == id else { return }
        accessChanged()
        guard let expiry, let idleExpiry else { return }
        let now = clock.now
        guard now < min(expiry, idleExpiry) else {
            finish(phase == .forwarding ? "串口转发已超时" : "等待串口批准已超时")
            return
        }
        guard let port else { return }
        do {
            try port.checkConnected()
            guard phase == .forwarding else { return }
            if host, !awaitingCredit {
                let bytes = try port.readChunk(limit: Self.chunkSize)
                if !bytes.isEmpty {
                    awaitingCredit = true
                    send(Self.message(.data, id: id, bytes: bytes))
                }
            } else if !host, !pending.isEmpty {
                pending.removeFirst(try port.writeChunk(pending))
                if pending.isEmpty {
                    recordProgress()
                    send(Self.message(.credit, id: id))
                }
            }
        } catch {
            finish("串口已拔出或 I/O 失败")
        }
    }

    private func finish(_ status: String, notify: Bool = true) {
        let previous = id
        id = nil
        timer?.cancel()
        timer = nil
        port = nil
        pending.removeAll()
        awaitingCredit = false
        expiry = nil
        idleExpiry = nil
        device = nil
        phase = .idle
        self.status = status
        if notify, let previous { send(Self.message(.stop, id: previous)) }
    }
}
