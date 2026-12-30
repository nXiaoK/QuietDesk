import QuietDeskCore
import ReplayKit

final class SampleHandler: RPBroadcastSampleHandler {
    @MainActor private var session: BroadcastSession?

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        onMain {
            do {
                let session = try BroadcastSession { [weak self] reason in
                    self?.reportFailure(DeskError.invalid(reason))
                }
                self.session = session
                session.start()
            } catch {
                reportFailure(error)
            }
        }
    }

    override func broadcastPaused() { onMain { session?.pause() } }

    override func broadcastResumed() { onMain { session?.resume() } }

    override func broadcastFinished() {
        onMain {
            session?.end(.ended)
            session = nil
        }
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        guard sampleBufferType == .video else { return }
        // ReplayKit owns this sample only until the callback returns. Encode from the
        // downscaled buffer owned by our pool, and let the original go synchronously.
        onMain { session?.offer(sampleBuffer) }
    }

    private func reportFailure(_ error: Error) {
        DispatchQueue.main.async { [weak self] in self?.finishBroadcastWithError(error) }
    }

    private func onMain(_ work: @MainActor () -> Void) {
        if Thread.isMainThread { MainActor.assumeIsolated { work() } }
        else { DispatchQueue.main.sync { work() } }
    }
}

@MainActor
private final class BroadcastSession {
    private let mailbox: BroadcastMailbox
    private let invitation: BroadcastInvitation
    private let guest: BroadcastGuestService
    private let encoder: VideoEncoder
    private let finishSystem: (String) -> Void
    private let clock = ContinuousClock()
    private let canvas: BroadcastVideoCanvas

    private var host: TemporaryAssistanceHost?
    private var sender: ((VideoPacket) -> Void)?
    private var worker: Task<Void, Never>?
    private var monitor: Task<Void, Never>?
    private var deadline: ContinuousClock.Instant?
    private var lastSample: ContinuousClock.Instant?
    private var nextFrame: ContinuousClock.Instant?
    private var pendingFrame: (sequence: UInt32, since: ContinuousClock.Instant)?
    private var sequence: UInt32 = 0
    private var forceKeyFrame = true
    private var paused = false
    private var ended = false
    private var phase = BroadcastPhase.connecting

    init(finishSystem: @escaping (String) -> Void) throws {
        guard let mailbox = BroadcastMailbox() else { throw DeskError.invalid("共享容器不可用") }
        let invitation = try mailbox.consume()
        self.mailbox = mailbox
        self.invitation = invitation
        guest = BroadcastGuestService(origin: invitation.origin, token: invitation.token)
        self.finishSystem = finishSystem
        do {
            canvas = try BroadcastVideoCanvas()
            encoder = try VideoEncoder(width: BroadcastVideoCanvas.side, height: BroadcastVideoCanvas.side,
                                       settings: BroadcastVideoCanvas.settings, h264Baseline: true)
        } catch {
            try? mailbox.publish(.revoked, for: invitation.id)
            throw error
        }
    }

    func start() {
        encoder.onDropped = { [weak self] sequence in
            DispatchQueue.main.async {
                guard let self, self.pendingFrame?.sequence == sequence else { return }
                self.pendingFrame = nil
                self.forceKeyFrame = true
            }
        }
        encoder.onOutput = { [weak self] result in
            DispatchQueue.main.async {
                guard let self, !self.ended else { return }
                switch result {
                case .failure(let error): self.revoke(error.localizedDescription)
                case .success(let packet):
                    guard self.pendingFrame?.sequence == packet.sequence else { return }
                    guard !self.paused, self.hasPermit else {
                        self.pendingFrame = nil
                        return
                    }
                    self.sender?(packet)
                    self.phase = .sharing
                }
            }
        }
        monitor = Task {
            do {
                while !Task.isCancelled {
                    if !hasPermit || deadline.map({ clock.now >= $0 }) == true {
                        revoke("临时共享授权已失效")
                        return
                    }
                    if let pendingFrame, clock.now - pendingFrame.since > .seconds(6) {
                        revoke("技术员未确认收到画面")
                        return
                    }
                    if !paused, sender != nil, let lastSample, clock.now - lastSample > .seconds(4) {
                        phase = .unavailable
                    }
                    try mailbox.publish(phase, for: invitation.id)
                    try await clock.sleep(for: .milliseconds(500))
                }
            } catch where !Task.isCancelled {
                revoke("系统已中断广播或无法访问共享容器")
            } catch {}
        }
        worker = Task {
            do { try await connect() }
            catch where !Task.isCancelled { revoke(error.localizedDescription) }
            catch {}
        }
    }

    private var hasPermit: Bool { mailbox.invitation?.id == invitation.id }

    private func connect() async throws {
        let sent = clock.now
        let reply = try await guest.request("handoff", invite: invitation.invite)
        try Task.checkCancellation()
        guard reply.invite == invitation.invite, reply.state == "approved", let route = reply.handoff else {
            throw DeskError.invalid(reply.endingMessage)
        }
        let lease = try reply.deadline(since: sent)
        guard clock.now < lease else { throw DeskError.invalid("协助授权已过期") }
        deadline = lease
        let host = try TemporaryAssistanceHost(route: route, hello: BroadcastVideoCanvas.hello, deadline: lease)
        self.host = host
        host.onAdmitted = { [weak self, weak host] in
            guard let self, let host, self.sender == nil else { return }
            self.sender = host.frameSender()
            self.lastSample = self.clock.now
            self.phase = self.paused ? .paused : .waitingForFrames
        }
        host.onAcknowledgement = { [weak self] sequence in
            if self?.pendingFrame?.sequence == sequence { self?.pendingFrame = nil }
        }
        host.onEnd = { [weak self] reason in self?.revoke(reason) }
        host.start()
        var reported = false
        while !Task.isCancelled {
            try await clock.sleep(for: reply.pollInterval)
            let requested = clock.now
            let report = sender != nil && !reported
            let next = try await guest.request(report ? "connected" : "status", invite: invitation.invite)
            try Task.checkCancellation()
            guard next.invite == invitation.invite, next.state == "approved" || next.state == "connected" else {
                throw DeskError.invalid(next.endingMessage)
            }
            let renewal = try next.deadline(since: requested)
            guard clock.now < renewal, host.renew(until: renewal) else {
                throw DeskError.invalid("协助授权已过期")
            }
            deadline = max(deadline ?? renewal, renewal)
            reported = next.state == "connected"
        }
    }

    func offer(_ sample: CMSampleBuffer) {
        guard !ended, !paused, sender != nil, hasPermit, let deadline, clock.now < deadline,
              let input = CMSampleBufferGetImageBuffer(sample) else { return }
        let now = clock.now
        lastSample = now
        guard pendingFrame == nil, nextFrame.map({ now >= $0 }) ?? true else { return }
        let orientation = (CMGetAttachment(sample, key: RPVideoSampleOrientationKey as CFString,
                                           attachmentModeOut: nil) as? NSNumber)?.int32Value ?? 1
        guard let output = canvas.render(input, orientation: orientation) else { return }
        sequence &+= 1
        pendingFrame = (sequence, now)
        nextFrame = now.advanced(by: .milliseconds(100))
        do {
            try encoder.encode(output, time: CMSampleBufferGetPresentationTimeStamp(sample), sequence: sequence,
                               forceKeyFrame: forceKeyFrame)
            forceKeyFrame = false
        } catch { revoke(error.localizedDescription) }
    }

    func pause() {
        guard !ended else { return }
        paused = true
        phase = .paused
        pendingFrame = nil
    }

    func resume() {
        guard !ended else { return }
        paused = false
        phase = sender == nil ? .connecting : .waitingForFrames
        forceKeyFrame = true
        lastSample = clock.now
    }

    func end(_ phase: BroadcastPhase) {
        guard !ended else { return }
        ended = true
        sender = nil
        host?.stop()
        host = nil
        encoder.stop()
        worker?.cancel()
        monitor?.cancel()
        if hasPermit { try? mailbox.publish(phase, for: invitation.id) }
        Task { [guest, invitation] in
            _ = try? await guest.request("close", invite: invitation.invite)
            guest.invalidate()
        }
    }

    private func revoke(_ reason: String) {
        guard !ended else { return }
        end(.revoked)
        finishSystem(reason)
    }
}
