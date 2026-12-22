import Foundation

/// One upload stream per logical connection, including its internal retries.
/// Never uses the global "last export", raw errors or remote names/addresses.
public final class ConnectionReportRecorder: @unchecked Sendable {
    public enum Role: String, Encodable, Sendable { case host, viewer }
    public enum Entry: String, Encodable, Sendable { case account, id, manual, lan, relay, invite, assist, incoming, browser }
    public enum Reason: String, Encodable, Sendable {
        case local, remote, network, timeout, unavailable, auth, permission, busy, media, unknown

        public static func classify(_ error: Error) -> Self {
            if let error = error as? AccountKernelError {
                switch error.code {
                case "invalid_credentials", "id_code_required", "token_invalid": return .auth
                case "denied", "not_allowed", "device_revoked", "account_disabled": return .permission
                case "no_route", "line_unavailable", "target_unavailable": return .unavailable
                case "capacity", "rate_limited": return .busy
                case "expired": return .timeout
                default: return .unknown
                }
            }
            if let error = error as? URLError { return error.code == .timedOut ? .timeout : .network }
            return .unknown
        }
    }

    struct Picture: Encodable, Sendable {
        let codec: VideoCodec?
        let chroma: VideoChromaSubsampling?
        let width, height, fps, videoKbps: Int?
    }

    private struct Report: Encodable, Sendable {
        let reportID = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        let startedAt = Int64(Date().timeIntervalSince1970)
        let role: Role
        let entry: Entry
        var result = "connecting"
        var reason: Reason?
        var durationMs = 0
        var connectedMs, firstFrameMs, roundTripMs: Int?
        var controlRoute: DiagnosticRoute.Control?
        var mediaRoute: DiagnosticRoute.Media?
        var peerPlatform: String?
        var codec: VideoCodec?
        var chroma: VideoChromaSubsampling?
        var width, height, fps, videoKbps: Int?
        var sentBytes, receivedBytes: UInt64?
        var droppedMedia: UInt32 = 0
        var droppedPeer: UInt32 = 0
        var mediaTransitions: [DiagnosticExport.MediaTransition] = []
        var peerObservations: [DiagnosticExport.PeerObservation] = []
    }

    private struct Submission: Encodable, Sendable {
        let revision: String
        let report: Report
    }

    private struct Receipt: Decodable { let ok: Bool }

    private let bridge: any AccountKernelBridge
    private let revision: String
    private let start = SessionClock.now
    private let lock = NSLock()
    private var report: Report
    // A closing P2P pipe restores its relay binding. Keep that change in
    // the timeline without replacing the last decoded transport.
    private var committedVideo = false
    private var lastSubmission: Task<Void, Never>?
    private var checkpoint: Task<Void, Never>?

    public init?(_ state: AccountStateSnapshot?, through bridge: any AccountKernelBridge, role: Role, entry: Entry) {
        guard state?.server.features.connectionReports == true,
              let preference = AccountTelemetry(state, kind: .connections), preference.enabled else { return nil }
        self.bridge = bridge
        revision = preference.revision
        report = Report(role: role, entry: entry)
        submit()
    }

    private var elapsed: Int { Int(min(31_622_400, max(0, SessionClock.now - start)) * 1000) }

    // Call under lock. Encode and persist on a worker, outside media and UI
    // queues. A late checkpoint cannot race the final snapshot past it.
    private func submit() {
        report.durationMs = elapsed
        let request = Submission(revision: revision, report: report)
        lastSubmission = Task.detached(priority: .utility) { [lastSubmission, bridge] in
            await lastSubmission?.value
            let _: Receipt? = try? await bridge.call("account.connectionReports.submit", params: request)
        }
    }

    private func scheduleCheckpoint() {
        guard checkpoint == nil else { return }
        checkpoint = Task.detached(priority: .utility) { [weak self] in
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            guard let self else { return }
            self.lock.withLock {
                self.checkpoint = nil
                if self.report.reason == nil { self.submit() }
            }
        }
    }

    public func connected(hello: Hello? = nil, control: DiagnosticRoute.Control? = nil, peerPlatform: String? = nil) {
        lock.withLock {
            guard report.reason == nil else { return }
            if let control { report.controlRoute = control }
            let platform = peerPlatform ?? (report.role == .viewer ? hello?.hostPlatform : nil)
            if let platform, ["macos", "windows", "ios", "android", "linux", "browser"].contains(platform) {
                report.peerPlatform = platform
            }
            // A host may have configured its encoder before sending Hello.
            if let hello, report.role != .host || report.codec == nil {
                updateVideo(hello.settings, width: hello.applicationOnlyV1 == true ? nil : hello.width,
                            height: hello.applicationOnlyV1 == true ? nil : hello.height, codec: nil)
            }
            guard report.connectedMs == nil else { return }
            report.connectedMs = elapsed
            report.result = "connected"
            // Temporary assistance uses one relay stream, without a separate media handshake.
            if report.entry == .assist && control == .relay { report.mediaRoute = .relayCompatibleTCP }
            submit()
        }
    }

    public func video(_ settings: StreamSettings, width: Int?, height: Int?, codec: VideoCodec?,
                      chroma: VideoChromaSubsampling? = nil) {
        lock.withLock {
            guard report.reason == nil else { return }
            updateVideo(settings, width: width, height: height, codec: codec, chroma: chroma)
        }
    }

    private func updateVideo(_ settings: StreamSettings?, width: Int?, height: Int?, codec: VideoCodec?,
                             chroma: VideoChromaSubsampling? = nil) {
        report.width = Self.bounded(width, 65_536)
        report.height = Self.bounded(height, 65_536)
        if let settings {
            report.fps = Self.bounded(settings.framesPerSecond, 1000)
            report.videoKbps = Self.bounded(settings.videoKbps, 10_000_000)
        }
        if codec != .hevc { report.chroma = nil }
        else if settings != nil { report.chroma = chroma }
        report.codec = codec
    }

    private static func bounded(_ value: Int?, _ limit: Int) -> Int? {
        guard let value, (1...limit).contains(value) else { return nil }
        return value
    }

    func observeViewer(_ export: DiagnosticExport, previousRoute: DiagnosticRoute.Media?,
                       settings: StreamSettings?, chroma: VideoChromaSubsampling?) {
        lock.withLock {
            guard report.reason == nil else { return }
            report.controlRoute = export.controlRoute
            if !committedVideo, let route = export.mediaRoute, route != previousRoute, route != report.mediaRoute {
                report.mediaRoute = route
                scheduleCheckpoint()
            }
            if let ms = export.roundTripMilliseconds, (0...86_400_000).contains(ms) {
                report.roundTripMs = Int(ms.rounded())
            }
            updateVideo(settings, width: export.width, height: export.height, codec: export.codec, chroma: chroma)
        }
    }

    public func legacyFrameSent() {
        lock.withLock {
            guard report.role == .host, report.reason == nil, !committedVideo,
                  let control = report.controlRoute, control != .unavailable else { return }
            report.mediaRoute = MediaSession.DiagnosticVideoPath.committed(.shared, relayedUDP: false)
                .diagnosticMedia(relayControl: control == .relay, directPeer: false, tailnet: control == .tailnet)
            scheduleCheckpoint()
        }
    }

    public func firstFrame() {
        lock.withLock {
            guard report.reason == nil, report.firstFrameMs == nil else { return }
            report.firstFrameMs = elapsed
            scheduleCheckpoint()
        }
    }

    public func recordMediaPath(_ event: MediaPathDiagnostic) {
        lock.withLock {
            guard report.reason == nil else { return }
            if report.mediaTransitions.count == 64 {
                report.mediaTransitions.removeFirst()
                report.droppedMedia &+= 1
            }
            var entry = DiagnosticExport.MediaTransition(event, atMs: elapsed)
            if event.phase == .requested || event.phase == .retryScheduled,
               case .policy(let reason) = event.cause,
               reason == .noPong || reason == .mediaTimeout || reason == .networkDegraded,
               report.fps != nil || report.width != nil || report.codec != nil {
                entry.picture = Picture(codec: report.codec, chroma: report.chroma, width: report.width,
                                        height: report.height, fps: report.fps, videoKbps: report.videoKbps)
            }
            report.mediaTransitions.append(entry)
            if event.phase == .committed, let path = event.committedPath {
                committedVideo = true
                report.mediaRoute = path.diagnosticMedia(relayControl: report.controlRoute == .relay,
                                                        directPeer: event.directPeer, tailnet: report.controlRoute == .tailnet)
            }
            scheduleCheckpoint()
        }
    }

    public func recordPeerProbe(_ probe: RelayPeerProbeSummary) {
        lock.withLock {
            guard report.reason == nil else { return }
            if report.peerObservations.count == 32 {
                report.peerObservations.removeFirst()
                report.droppedPeer &+= 1
            }
            report.peerObservations.append(.init(probe, atMs: elapsed))
            scheduleCheckpoint()
        }
    }

    @discardableResult
    public func finish(_ reason: Reason, traffic: TrafficTotals? = nil) -> Task<Void, Never>? {
        lock.withLock {
            guard report.reason == nil else { return lastSubmission }
            checkpoint?.cancel()
            checkpoint = nil
            report.reason = reason
            report.sentBytes = traffic?.sentBytes
            report.receivedBytes = traffic?.receivedBytes
            if report.connectedMs != nil {
                report.result = reason == .local || reason == .remote ? "ended" : "interrupted"
            } else {
                switch reason {
                case .local: report.result = "cancelled"
                case .auth, .permission, .busy: report.result = "denied"
                default: report.result = "failed"
                }
            }
            submit()
            return lastSubmission
        }
    }
}
