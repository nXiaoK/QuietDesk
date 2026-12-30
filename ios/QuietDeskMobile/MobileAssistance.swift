import CoreVideo
import Network
import QuietDeskCore
import Combine

@MainActor
final class MobileAssistance: ObservableObject {
    @Published private(set) var status = "领取求助者发来的协助码，或为对方生成邀请。"
    @Published private(set) var code: String?
    @Published private(set) var running = false
    @Published private(set) var viewing = false
    @Published private(set) var control = false

    let stage = MobileViewerSession()
    private let account: MobileAccountManager
    private var report: ConnectionReportRecorder?
    private let clock = ContinuousClock()
    private var accountObservation: AnyCancellable?
    private var owner: MobileAccountMembership?
    private var attempt: UUID?
    private var invite: String?
    private var lease: ContinuousClock.Instant?
    private var expiry: Task<Void, Never>?
    private var polling: Task<Void, Never>?
    private var setupRetry: Task<Void, Never>?
    private var relay: RelayViewerBridge?
    private var peer: Peer?
    private var admission: TemporaryAssistance.ViewerAdmission?
    private var decoder: VideoDecoder?

    init(account: MobileAccountManager) {
        self.account = account
        stage.configureAssistanceInput { [weak self] in
            guard let self, self.control, self.authorized else { return nil }
            return self.peer
        }
        accountObservation = account.$snapshot.sink { [weak self] snapshot in
            guard let self, let owner = self.owner, MobileAccountMembership(snapshot) != owner else { return }
            self.finish("账号已更改")
        }
    }

    private var authorized: Bool {
        guard let lease else { return false }
        return clock.now < lease && owner == MobileAccountMembership(account.snapshot)
    }

    func start(code input: String?) {
        guard !running, account.snapshot?.server.features.temporaryAssist == true,
              let membership = MobileAccountMembership(account.snapshot) else { return }
        let id = UUID()
        attempt = id
        report = ConnectionReportRecorder(account.snapshot, through: account, role: .viewer, entry: .assist)
        owner = membership
        running = true
        status = "正在联系账号服务器…"
        // Let a submitted create or claim finish so a late successful result can be closed.
        Task {
            do {
                let request: TemporaryAssistance.Request
                if let input { request = .init("claim", code: input) }
                else { request = try await TemporaryAssistance.newInvitation(through: account) }
                guard attempt == id, membership == MobileAccountMembership(account.snapshot) else { return }
                let result: TemporaryAssistance.Status
                do {
                    result = try await TemporaryAssistance.request(request, through: account)
                } catch let error as AccountKernelError where error.code == "network" && attempt == id &&
                    membership == MobileAccountMembership(account.snapshot) {
                    result = try await TemporaryAssistance.request(request, through: account)
                }
                guard attempt == id else {
                    closeInvitation(result.invite, owner: membership)
                    return
                }
                invite = result.invite
                code = result.state == "waiting" ? request.code : nil
                monitor(result, id: id)
            } catch {
                if attempt == id { finish(error.localizedDescription, reason: .classify(error)) }
            }
        }
    }

    private func monitor(_ initial: TemporaryAssistance.Status, id: UUID) {
        polling = Task { [weak self] in
            guard let self else { return }
            var latest = initial
            do {
                while attempt == id {
                    guard owner == MobileAccountMembership(account.snapshot) else {
                        finish("账号已更改")
                        return
                    }
                    switch latest.state {
                    case "waiting":
                        status = "等待求助者领取邀请"
                    case "confirmation":
                        code = nil
                        status = "等待求助者在现场同意观看"
                    case "approved", "connected":
                        if lease == nil {
                            code = nil
                            let sent = clock.now
                            let response = try await TemporaryAssistance.request(.init("handoff", invite: latest.invite), through: account)
                            guard attempt == id else { return }
                            guard let route = response.handoff, response.state == "approved" else {
                                finish(response.endingMessage)
                                return
                            }
                            try renew(response, since: sent)
                            status = "正在建立加密连接…"
                            try open(route)
                        }
                    default:
                        finish(latest.endingMessage)
                        return
                    }
                    try await clock.sleep(for: latest.pollInterval)
                    let sent = clock.now
                    latest = try await TemporaryAssistance.request(.init("status", invite: latest.invite), through: account)
                    guard attempt == id else { return }
                    if lease != nil, latest.state == "approved" || latest.state == "connected" {
                        try renew(latest, since: sent)
                    }
                }
            } catch {
                if attempt == id { finish(error.localizedDescription, reason: .classify(error)) }
            }
        }
    }

    private func renew(_ response: TemporaryAssistance.Status, since sent: ContinuousClock.Instant) throws {
        let deadline = try response.deadline(since: sent)
        let now = clock.now
        guard now < deadline, lease.map({ now < $0 }) ?? true else {
            throw DeskError.invalid("协助授权已过期")
        }
        lease = deadline
        expiry?.cancel()
        expiry = Task { [weak self, clock] in
            do { try await clock.sleep(until: deadline) } catch { return }
            self?.finish("协助授权已过期", reason: .timeout)
        }
    }

    private func open(_ route: TemporaryAssistance.Route) throws {
        if let port = route.localPort, port != 0, let endpoint = NWEndpoint.Port(rawValue: port) {
            connect(route.session, port: endpoint, key: try route.transportKey(), bridge: nil)
            return
        }
        let (bridge, key) = try route.viewerTransport()
        relay = bridge
        bridge.onReady = { [weak self, weak bridge] port in
            DispatchQueue.main.async {
                guard let self, let bridge, self.relay === bridge, self.authorized,
                      let endpoint = NWEndpoint.Port(rawValue: port) else { return }
                self.connect(route.session, port: endpoint, key: key, bridge: bridge)
            }
        }
        bridge.onClose = { [weak self, weak bridge] error in
            DispatchQueue.main.async {
                guard let self, let bridge, self.relay === bridge else { return }
                if self.admission?.receivedHello != true, (error as? RelayServiceError) == .offline {
                    self.closeTransport()
                    self.setupRetry = Task { [weak self] in
                        do {
                            try await Task.sleep(for: .milliseconds(750))
                            guard let self, self.authorized else { return }
                            try self.open(route)
                        } catch is CancellationError {
                        } catch {
                            self?.finish(error.localizedDescription, reason: .classify(error))
                        }
                    }
                } else {
                    self.finish(error.localizedDescription, reason: .classify(error))
                }
            }
        }
        bridge.start()
    }

    private func connect(_ session: UUID, port: NWEndpoint.Port, key: PairingKey, bridge: RelayViewerBridge?) {
        admission = .init(session: session)
        decoder = VideoDecoder()
        let candidate = Peer(connection: NWConnection(host: "127.0.0.1", port: port,
            using: SecureTransport.parameters(key: key)), handshakeTimeout: 12)
        peer = candidate
        candidate.onMessageHandled = { [weak self, weak candidate] message, done in
            DispatchQueue.main.async {
                defer { done() }
                guard let self, let candidate, self.peer === candidate, self.authorized else { return }
                do { try self.receive(message, from: candidate) }
                catch { self.finish(error.localizedDescription, reason: .classify(error)) }
            }
        }
        candidate.onClose = { [weak self, weak candidate, weak bridge] reason in
            DispatchQueue.main.async {
                guard let self, let candidate, self.peer === candidate else { return }
                if self.admission?.receivedHello != true, (bridge?.setupFailure as? RelayServiceError) == .offline { return }
                self.finish(reason)
            }
        }
        candidate.start()
    }

    private func receive(_ message: Message, from peer: Peer) throws {
        switch message.kind {
        case .hello:
            if let (hello, offer) = try admission?.acceptHello(message) {
                report?.connected(hello: hello, control: .relay)
                stage.updateAssistanceInput(hello: hello)
                peer.send(offer)
            }
        case .capabilityOffer:
            try admission?.acceptCapabilities(message)
        case .sessionPermissions:
            try admission?.acceptPermissions(message)
            let allowed = admission?.permissions.contains(.input) == true
            if control != allowed {
                control = allowed
                stage.updateAssistanceControl(allowed)
                if viewing { showPermission() }
            }
        case .video where admission?.permissions.contains(.view) == true:
            let packet = try VideoPacket.decode(message.payload)
            decoder?.decode(packet) { [weak self, weak peer] result in
                DispatchQueue.main.async {
                    guard let self, let peer, self.peer === peer, self.authorized else { return }
                    switch result {
                    case .failure(let error):
                        self.finish(error.localizedDescription, reason: .classify(error))
                    case .success(let buffer):
                        guard self.stage.mailbox.offer(buffer) else { return }
                        self.stage.updateAssistanceFrame(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
                        if !self.viewing {
                            self.report?.firstFrame()
                            self.viewing = true
                            self.showPermission()
                        }
                        var ack = Data()
                        ack.put(packet.sequence)
                        peer.send(Message(.acknowledgement, ack))
                    }
                }
            }
        default:
            break
        }
    }

    private func showPermission() {
        status = control ? "已获准键鼠控制" : "仅观看。需要控制时，请求助者在现场批准。"
    }

    private func closeTransport() {
        let closing = peer
        peer = nil
        closing?.close()
        relay?.stop()
        relay = nil
        admission = nil
        decoder?.stop()
        decoder = nil
        control = false
        viewing = false
        stage.updateAssistanceControl(false)
        stage.clearAssistanceFrame()
    }

    private func closeInvitation(_ invite: String, owner: MobileAccountMembership) {
        Task {
            guard owner == MobileAccountMembership(account.snapshot) else { return }
            _ = try? await TemporaryAssistance.request(.init("close", invite: invite), through: account)
        }
    }

    func finish(_ message: String, reason: ConnectionReportRecorder.Reason = .unknown) {
        guard running else { return }
        report?.finish(reason, traffic: peer?.trafficMeter.snapshot().totals)
        report = nil
        attempt = nil
        expiry?.cancel()
        polling?.cancel()
        setupRetry?.cancel()
        expiry = nil
        polling = nil
        setupRetry = nil
        closeTransport()
        lease = nil
        if let invite, let owner { closeInvitation(invite, owner: owner) }
        invite = nil
        owner = nil
        code = nil
        running = false
        status = message
    }
}
