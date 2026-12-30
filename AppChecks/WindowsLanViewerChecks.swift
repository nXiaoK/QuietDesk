import AppKit
import QuietDeskCore
@testable import QuietDesk

private struct OfflineBridge: AccountKernelBridge {
    func request(_ json: Data) async throws -> Data { throw DeskError.invalid("Offline viewer fixture") }
}

private final class ViewerPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private struct Options {
    let host: String
    let port: UInt16
    let seconds, warmup, minimum: Double
    let quality: StreamSettings
    let window, tcp, requireUDP: Bool
    let output: URL

    init(root: URL) throws {
        let invalid = DeskError.invalid("Invalid LAN viewer arguments")
        var flags = Set<String>(), values = [String: String]()
        var args = CommandLine.arguments.dropFirst().makeIterator()
        while let name = args.next() {
            switch name {
            case "--window", "--tcp-only", "--require-udp", "--allow-loopback":
                flags.insert(name)
            case "--host", "--port", "--seconds", "--warmup", "--quality", "--min-fps", "--output":
                guard let value = args.next(), !value.isEmpty, values[name] == nil else { throw invalid }
                values[name] = value
            default: throw invalid
            }
        }
        guard let address = values["--host"], let port = UInt16(values["--port"] ?? ""), port > 0,
              let duration = Double(values["--seconds"] ?? "30"), duration > 0, duration <= 3600,
              let delay = Double(values["--warmup"] ?? "5"), (0...3600).contains(delay),
              let fps = Double(values["--min-fps"] ?? "0"), fps >= 0, fps.isFinite else { throw invalid }
        let ip = address.split(separator: ".", omittingEmptySubsequences: false).compactMap { UInt8($0) }
        guard ip.count == 4, ip.map(String.init).joined(separator: ".") == address,
              ip[0] == 10 || (ip[0] == 172 && (16...31).contains(ip[1])) ||
              (ip[0] == 192 && ip[1] == 168) || (flags.contains("--allow-loopback") && ip[0] == 127)
        else { throw invalid }
        let parts = (values["--quality"] ?? "1280,60,8").split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count == 3, let edge = Int(parts[0]), let rate = Int(parts[1]), let mb = Int(parts[2]) else { throw invalid }
        quality = StreamSettings(longestEdge: edge, framesPerSecond: rate, megabits: mb)
        try quality.validateControlValues()
        host = address; self.port = port; seconds = duration; warmup = delay; minimum = fps
        window = flags.contains("--window"); tcp = flags.contains("--tcp-only"); requireUDP = flags.contains("--require-udp")
        output = values["--output"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? root.appending(path: "run-\(Date().ISO8601Format())-\(getpid())")
    }
}

private struct Measurement {
    var first: Double?
    var start = Double.infinity
    var end = Double.infinity
    var width: Int?
    var height: Int?
    var codec: VideoCodec?
    var decoded = [Double]()
    var displayed = [Double]()
    var samples = [PerformanceMetric: [Int]]()

    func report(_ options: Options, connected: Bool, transport: String?, complete: Bool) throws -> Bool {
        let duration = start.isFinite ? max(0, end - start) : 0
        let target = options.quality.framesPerSecond
        func number(_ value: Double?) -> String { value.map { String(format: "%.3f", $0) } ?? "na" }
        func percentile(_ sorted: [Double], _ p: Double) -> String {
            sorted.isEmpty ? "na" : number(sorted[Int(ceil(p * Double(sorted.count))) - 1])
        }
        func timing(_ metric: PerformanceMetric, _ p: Double? = nil) -> String {
            guard let values = samples[metric] else { return "na" }
            let ms = values.map { Double($0) / 1000 }
            if let p { return percentile(ms.sorted(), p) }
            return number(ms.reduce(0, +) / Double(ms.count))
        }
        func count(_ metric: PerformanceMetric) -> String {
            decoded.isEmpty ? "na" : String(samples[metric, default: []].reduce(0, +))
        }
        var fields = ["connected=\(connected)", "width=\(width.map(String.init) ?? "na")",
                      "height=\(height.map(String.init) ?? "na")", "target_fps=\(target)",
                      "transport=\(transport ?? "na")", "codec=\(codec?.rawValue ?? "na")",
                      "decoder_hardware=\(samples[.decoderHardware]?.last.map(String.init) ?? "na")",
                      "seconds=\(number(duration))"]
        func cadence(_ times: [Double], prefix: String, label: String) {
            let intervals = zip(times.dropFirst(), times).map { ($0 - $1) * 1000 }.sorted()
            fields += ["\(label)_frames=\(times.count)", "\(label)_fps=\(number(duration > 0 ? Double(times.count) / duration : nil))"]
            for p in [50, 95, 99] {
                fields.append("\(prefix)_interval_p\(p)_ms=\(percentile(intervals, Double(p) / 100))")
            }
            fields += ["\(prefix)_interval_max_ms=\(number(intervals.last))",
                       "\(prefix)_over_1_5x=\(intervals.filter { $0 > 1500 / Double(target) }.count)",
                       "\(prefix)_over_2x=\(intervals.filter { $0 > 2000 / Double(target) }.count)"]
        }
        cadence(decoded, prefix: "decode", label: "decoded")
        fields += ["decode_ms_mean=\(timing(.decode))", "decode_ms_p95=\(timing(.decode, 0.95))",
                   "reassembly_ms_p95=\(timing(.mediaReassembly, 0.95))", "media_expired=\(count(.mediaExpired))",
                   "media_recovery=\(count(.mediaRecovery))", "round_trip_ms_p50=\(timing(.roundTrip, 0.5))"]
        if options.window {
            cadence(displayed, prefix: "display", label: "display")
            fields += ["decode_to_display_ms_mean=\(timing(.decodeToDisplay))",
                       "decode_to_display_ms_p95=\(timing(.decodeToDisplay, 0.95))", "display_replaced=\(count(.displayReplaced))"]
        }
        print("QD_LAN_VIEWER " + fields.joined(separator: " "))
        var csv = "stage,elapsed_ms,interval_ms\n"
        for (stage, times) in [("decode", decoded), ("display", displayed)] {
            for (index, time) in times.enumerated() {
                let gap = index == 0 ? "" : number((time - times[index - 1]) * 1000)
                csv += "\(stage),\(number((time - start) * 1000)),\(gap)\n"
            }
        }
        try csv.write(to: options.output.appending(path: "frames.csv"), atomically: true, encoding: .utf8)
        return complete && connected && !decoded.isEmpty && (!options.window || !displayed.isEmpty)
            && (!options.requireUDP || transport == "udp") && Double(decoded.count) >= options.minimum * duration
    }
}

private final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Measurement()
    var first: Double? { lock.withLock { data.first } }

    func attach(_ diagnostics: PerformanceDiagnostics, window: Bool) {
        diagnostics.checkDecoded = { [self] width, height, codec in
            lock.withLock {
                let now = SessionClock.now
                if data.first == nil { data.first = now }
                guard now < data.end else { return }
                data.width = width; data.height = height; data.codec = codec
                if now >= data.start { data.decoded.append(now) }
            }
        }
        diagnostics.checkSample = { [self] metric, value in
            switch metric {
            case .decode, .decoderHardware, .roundTrip, .mediaReassembly, .mediaExpired, .mediaRecovery,
                 .displayEnqueue, .decodeToDisplay, .displayReplaced: break
            default: return
            }
            lock.withLock {
                let now = SessionClock.now
                guard now >= data.start, now < data.end else { return }
                if metric == .displayEnqueue {
                    if window { data.displayed.append(now) }
                } else { data.samples[metric, default: []].append(value) }
            }
        }
    }

    func begin(seconds: Double) -> Double {
        lock.withLock {
            data.start = SessionClock.now
            data.end = data.start + seconds
            return data.end
        }
    }

    func finish() -> Measurement {
        lock.withLock {
            data.end = min(data.end, SessionClock.now)
            return data
        }
    }
}

@main
@MainActor
private struct WindowsLanViewerChecks {
    static func main() {
        let prefix = "local.quietdesk.checks.lan-viewer."
        let fixture = Bundle.main.bundleURL.deletingLastPathComponent()
        let home = fixture.appending(path: "viewer-home")
        guard let bundle = Bundle.main.bundleIdentifier, bundle.hasPrefix(prefix),
              UUID(uuidString: String(bundle.dropFirst(prefix.count))) != nil,
              AppDataLocation.folderName() == "QuietDesk-" + bundle,
              home.resolvingSymlinksInPath().path == fixture.resolvingSymlinksInPath().appending(path: "viewer-home").path,
              URL.applicationSupportDirectory.resolvingSymlinksInPath().path.hasPrefix(home.resolvingSymlinksInPath().path + "/")
        else { fail("Isolated LAN viewer bundle and home required") }
        guard let options = try? Options(root: fixture.deletingLastPathComponent()) else {
            fail("Expected --host private IPv4 --port 1...65535 and valid viewer options")
        }
        guard let code = ProcessInfo.processInfo.environment["QUIETDESK_LAN_CHECK_CODE"],
              let key = try? PairingKey(code: code) else { fail("Missing or invalid QUIETDESK_LAN_CHECK_CODE") }
        unsetenv("QUIETDESK_LAN_CHECK_CODE")
        let app = NSApplication.shared
        app.setActivationPolicy(options.window ? .accessory : .prohibited)
        Task {
            do {
                let passed = try await run(options, key: key)
                exit(passed ? 0 : 1)
            } catch { fail("Cannot prepare or export LAN viewer checks") }
        }
        app.run()
    }

    static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data((message + "\n").utf8))
        exit(2)
    }

    static func run(_ options: Options, key: PairingKey) async throws -> Bool {
        try FileManager.default.createDirectory(at: options.output, withIntermediateDirectories: true)
        FileHandle.standardError.write(Data("LAN viewer output: \(options.output.path)\n".utf8))
        let defaults = UserDefaults.standard
        for name in ["autoReconnect", "relayEnabled", "accountReverseDirect", "lanDiscoveryAdvertise",
                     "clipboardEnabled", "capsLockActions", "remoteAudioEnabled", "relativeMouseEnabled"] {
            defaults.set(false, forKey: name)
        }
        defaults.set(true, forKey: "viewerViewOnlyLock")
        defaults.set(true, forKey: "disableIdleAutoPause")
        defaults.set(options.tcp, forKey: "mediaTCPOnly")
        let services = DeskServices(account: AccountModel(bridge: OfflineBridge(), remembersConfiguration: false))
        defer { withExtendedLifetime(services) {} }
        let model = DeskModel(mode: .viewer, services: services)
        guard model.viewerViewOnlyLock, !model.clipboardEnabled, !model.remoteAudioEnabled,
              !model.capsLockEnabled, !model.relayEnabled, !services.autoReconnect, services.mediaTCPOnly == options.tcp,
              model.connections.isEmpty, try OutboundProxySettings.profile(.direct) == nil else { fail("Unsafe viewer preferences") }
        model.canvas.onInput = nil
        model.canvas.onRelease = nil
        model.canvas.onFocus = nil
        model.canvas.onPaste = nil
        model.canvas.onDirectPaste = nil
        model.canvas.onDropFiles = nil
        model.canvas.canAcceptFileDrop = nil
        let recorder = Recorder()
        model.checkDiagnostics = { recorder.attach($0, window: options.window) }
        model.checkQuality = options.quality
        model.address = options.host
        model.port = String(options.port)
        model.viewerCode = key.code
        var panel: ViewerPanel?
        if options.window {
            let window = ViewerPanel(contentRect: NSRect(x: 0, y: 0, width: 960, height: 720),
                styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
            window.title = "QuietDesk 局域网检查（合成，不接收输入）"
            window.isReleasedWhenClosed = false
            window.ignoresMouseEvents = true
            window.hidesOnDeactivate = false
            window.contentView = model.canvas
            window.center()
            window.orderFrontRegardless()
            panel = window
        }
        let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                            reason: "Measure LAN video cadence")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        model.connect()
        let timeout = SessionClock.now + 30
        var end: Double?
        var path: String?
        var observedFallback = false
        while model.active || model.working {
            let now = SessionClock.now
            if let current = model.checkTransport {
                path = current
                if end != nil && current != "udp" { observedFallback = true }
            }
            if let end {
                if now >= end || !model.connected { break }
            } else if let first = recorder.first {
                if now >= first + options.warmup {
                    model.setPerformanceDiagnosticsEnabled(true)
                    end = recorder.begin(seconds: options.seconds)
                }
            } else if now >= timeout { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let data = recorder.finish()
        let connected = model.connected
        model.setPerformanceDiagnosticsEnabled(false)
        model.stop()
        panel?.close()
        let passed = try data.report(options, connected: connected, transport: path, complete: end == data.end)
        let log = options.output.appending(path: "viewer.jsonl")
        try await DiagnosticLog.shared.export(to: log)
        if !options.window {
            // RemoteCanvas may enqueue offscreen. Those timings do not measure a visible window.
            let lines = try Data(contentsOf: log).split(separator: 0x0A)
            var filtered = Data()
            for line in lines {
                let row = try JSONSerialization.jsonObject(with: line) as? [String: Any]
                if let performance = row?["performance"] as? [String: Any],
                   let metric = performance["metric"] as? String,
                   ["displayEnqueue", "decodeToDisplay", "displayReplaced"].contains(metric) { continue }
                filtered.append(line)
                filtered.append(0x0A)
            }
            try filtered.write(to: log, options: .atomic)
        }
        return passed && !(options.requireUDP && observedFallback)
    }
}
