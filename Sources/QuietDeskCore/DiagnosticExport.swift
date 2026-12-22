import Foundation
import os

public struct DiagnosticExport: Encodable, Sendable {
    public enum Platform: String, Encodable, Sendable { case macOS, iOS }
    public enum Environment: String, Encodable, Sendable { case unknown, simulator, loopback }
    public enum State: String, Encodable, Sendable { case connecting, connected, reconnecting, ended }
    public enum Failure: String, Encodable, Sendable { case interrupted, connectionFailed }
    public struct Stage: Encodable, Sendable {
        public let metric: PerformanceMetric
        public let unit: PerformanceUnit
        public let count: Int
        public let mean: Int
        public let p95UpperBound: Int
        public let windowMilliseconds: Int

        public init(_ summary: PerformanceSummary) {
            metric = summary.metric
            unit = summary.unit
            count = summary.count
            mean = summary.mean
            p95UpperBound = summary.p95UpperBound
            windowMilliseconds = summary.windowMilliseconds
        }
    }

    /// Last few local observations, in milliseconds since the recording began.
    /// Both projections have an explicit allowlist of bounded numeric fields.
    public struct MediaTransition: Encodable, Sendable {
        let atMs, connectionID, phase, path: Int
        let epoch: UInt32?
        let cause, failure, retryMs, pongAgeMs, videoAgeMs, decodeAgeMs, feedbackAgeMs: Int?
        let repairAgeMs, expiredAgeMs, lossPermille: Int?
        let relayedUDP, directPeer, incompleteRepair: Bool
        // Filled only in the separate authorized connection report.
        var picture: ConnectionReportRecorder.Picture?
    }
    public struct PeerObservation: Encodable, Sendable {
        let atMs, reason: Int
        let peerTrace: Int?
        let statusOnly: Bool
        let targets, targetsIPv6, checksIssued, checksSent, checksReceived, directReplies, relayReplies: Int
        let nomination: Bool
    }

    public let schemaVersion = 1
    public let platform: Platform
    public let environment: Environment
    public var state: State?
    public var failure: Failure?
    public var connectedMilliseconds: Double?
    public var firstFrameMilliseconds: Double?
    public var roundTripMilliseconds: Double?
    public var controlRoute: DiagnosticRoute.Control?
    public var routeSelectionReason: DiagnosticRoute.SelectionReason?
    public var mediaRoute: DiagnosticRoute.Media?
    public var codec: VideoCodec?
    public var width: Int?
    public var height: Int?
    public var canControl: Bool?
    public var liveSettings: Bool?
    public var remoteAudio: Bool?
    public var stages: [Stage] = []
    public fileprivate(set) var mediaTransitions: [MediaTransition]?
    public fileprivate(set) var peerObservations: [PeerObservation]?
    public enum GPUUtilization: String, Encodable, Sendable { case unknown }
    public let gpuUtilization = GPUUtilization.unknown

    public init(platform: Platform, environment: Environment = .unknown) {
        self.platform = platform
        self.environment = environment
    }

    public func json() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }
}

public final class DiagnosticExportRecorder: @unchecked Sendable {
    private static let latest = OSAllocatedUnfairLock(initialState: Optional<DiagnosticExportRecorder>.none)
    private let lock = NSLock()
    private let startedAt = SessionClock.now
    private var report: DiagnosticExport
    private var upload: ConnectionReportRecorder?
    private var stageWindows: [PerformanceMetric: DiagnosticExport.Stage] = [:]

    private init(platform: DiagnosticExport.Platform, environment: DiagnosticExport.Environment) {
        report = DiagnosticExport(platform: platform, environment: environment)
        report.state = .connecting
    }

    public static func begin(platform: DiagnosticExport.Platform, environment: DiagnosticExport.Environment = .unknown,
                             upload: ConnectionReportRecorder? = nil) -> DiagnosticExportRecorder {
        let recorder = DiagnosticExportRecorder(platform: platform, environment: environment)
        recorder.upload = upload
        latest.withLock { $0 = recorder }
        return recorder
    }

    public static func snapshot(platform: DiagnosticExport.Platform, environment: DiagnosticExport.Environment = .unknown) -> DiagnosticExport {
        guard let recorder = latest.withLock({ $0 }) else {
            return DiagnosticExport(platform: platform, environment: environment)
        }
        return recorder.lock.withLock {
            var report = recorder.report
            guard report.platform == platform else { return DiagnosticExport(platform: platform, environment: environment) }
            report.stages = recorder.stageWindows.values.sorted { $0.metric.rawValue < $1.metric.rawValue }
            return report
        }
    }

    public func update(settings: StreamSettings? = nil, chroma: VideoChromaSubsampling? = nil,
                       _ apply: (inout DiagnosticExport) -> Void) {
        lock.withLock {
            let previousRoute = report.mediaRoute
            apply(&report)
            upload?.observeViewer(report, previousRoute: previousRoute, settings: settings, chroma: chroma)
        }
    }

    public func finishReporting(_ reason: ConnectionReportRecorder.Reason, traffic: TrafficTotals? = nil) {
        lock.withLock {
            upload?.finish(reason, traffic: traffic)
            upload = nil
        }
    }

    public func connected(hello: Hello) {
        update {
            $0.state = .connected
            $0.connectedMilliseconds = $0.connectedMilliseconds ?? elapsedMilliseconds
            $0.canControl = hello.canControl
            $0.liveSettings = hello.liveSettings == true
            $0.remoteAudio = hello.remoteAudioV1 == true
            $0.width = hello.applicationOnlyV1 == true ? nil : hello.width
            $0.height = hello.applicationOnlyV1 == true ? nil : hello.height
            upload?.connected(hello: hello)
        }
    }

    public func route(_ route: DiagnosticRoute) {
        update {
            $0.controlRoute = route.control
            $0.mediaRoute = route.media
            $0.routeSelectionReason = route.selectionReason
        }
    }

    public func recordMediaPath(_ event: MediaPathDiagnostic) {
        lock.withLock {
            let entry = DiagnosticExport.MediaTransition(event, atMs: Int(elapsedMilliseconds))
            report.mediaTransitions = Array((report.mediaTransitions ?? []).suffix(11)) + [entry]
            upload?.recordMediaPath(event)
        }
    }

    public func recordPeerProbe(_ probe: RelayPeerProbeSummary) {
        lock.withLock {
            let entry = DiagnosticExport.PeerObservation(probe, atMs: Int(elapsedMilliseconds))
            report.peerObservations = Array((report.peerObservations ?? []).suffix(5)) + [entry]
            upload?.recordPeerProbe(probe)
        }
    }

    public func firstFrame() {
        lock.withLock {
            guard report.firstFrameMilliseconds == nil else { return }
            report.firstFrameMilliseconds = elapsedMilliseconds
            upload?.firstFrame()
        }
    }

    public func record(_ summary: PerformanceSummary) {
        guard summary.messageKind == nil else { return }
        lock.withLock { stageWindows[summary.metric] = .init(summary) }
    }

    private var elapsedMilliseconds: Double { (SessionClock.now - startedAt) * 1_000 }
}

extension DiagnosticExport.MediaTransition {
    init(_ event: MediaPathDiagnostic, atMs: Int) {
        self.init(atMs: atMs, connectionID: event.connectionID,
                phase: event.phase.rawValue, path: event.pathCode, epoch: event.epoch,
                cause: event.cause?.diagnosticCode, failure: event.failure?.rawValue, retryMs: event.retryMilliseconds,
                pongAgeMs: event.pongAge, videoAgeMs: event.videoAge, decodeAgeMs: event.decodeAge, feedbackAgeMs: event.feedbackAge,
                repairAgeMs: event.repairAge, expiredAgeMs: event.expiredAge, lossPermille: event.lossPermille,
                relayedUDP: event.relayedUDP, directPeer: event.directPeer, incompleteRepair: event.incompleteRepair)
    }
}

extension DiagnosticExport.PeerObservation {
    init(_ probe: RelayPeerProbeSummary, atMs: Int) {
        self.init(atMs: atMs, reason: probe.reason.rawValue,
                peerTrace: probe.peerTrace, statusOnly: probe.statusOnly, targets: probe.targets, targetsIPv6: probe.targetsIPv6,
                checksIssued: probe.checksIssued, checksSent: probe.checksSent, checksReceived: probe.checksReceived, directReplies: probe.directReplies,
                relayReplies: probe.relayReplies, nomination: probe.nomination)
    }
}
