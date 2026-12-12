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
    private var stageWindows: [PerformanceMetric: DiagnosticExport.Stage] = [:]

    private init(platform: DiagnosticExport.Platform, environment: DiagnosticExport.Environment) {
        report = DiagnosticExport(platform: platform, environment: environment)
        report.state = .connecting
    }

    public static func begin(platform: DiagnosticExport.Platform, environment: DiagnosticExport.Environment = .unknown) -> DiagnosticExportRecorder {
        let recorder = DiagnosticExportRecorder(platform: platform, environment: environment)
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

    public func update(_ apply: (inout DiagnosticExport) -> Void) { lock.withLock { apply(&report) } }

    public func connected(hello: Hello) {
        update {
            $0.state = .connected
            $0.connectedMilliseconds = $0.connectedMilliseconds ?? elapsedMilliseconds
            $0.canControl = hello.canControl
            $0.liveSettings = hello.liveSettings == true
            $0.remoteAudio = hello.remoteAudioV1 == true
            $0.width = hello.width
            $0.height = hello.height
        }
    }

    public func route(_ route: DiagnosticRoute) {
        update {
            $0.controlRoute = route.control
            $0.mediaRoute = route.media
            $0.routeSelectionReason = route.selectionReason
        }
    }

    public func firstFrame() {
        update { $0.firstFrameMilliseconds = $0.firstFrameMilliseconds ?? elapsedMilliseconds }
    }

    public func record(_ summary: PerformanceSummary) {
        guard summary.messageKind == nil else { return }
        lock.withLock { stageWindows[summary.metric] = .init(summary) }
    }

    private var elapsedMilliseconds: Double { (SessionClock.now - startedAt) * 1_000 }
}
