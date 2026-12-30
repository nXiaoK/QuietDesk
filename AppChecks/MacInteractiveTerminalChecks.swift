import Foundation
import QuietDeskCore

@main @MainActor
struct MacInteractiveTerminalChecks {
    struct Failure: Error { let message: String }

    static func main() async {
        do { try await run() }
        catch {
            let message = (error as? Failure)?.message ?? error.localizedDescription
            FileHandle.standardError.write(Data((message + "\n").utf8))
            exit(1)
        }
    }

    static func run() async throws {
        let fixture = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let client = CommandLine.arguments[2]
        let port = UInt16(CommandLine.arguments[3])!
        let serverOutput = fixture.appendingPathComponent("server.log")
        let diagnostics = DiagnosticLog(directory: fixture.appendingPathComponent("diagnostics"))

        let incompatible = try Session(registerHost: false)
        try require(!incompatible.viewer.available && incompatible.viewer.socketPath == nil,
                    "Legacy/view-only credential negotiated terminal access")
        let viewing = try Session(allowed: false)
        viewing.viewer.request()
        try await wait("host denies view-only access") { viewing.viewer.state == .ended(.denied) }
        try require(!viewing.host.hasSession && viewing.viewer.socketPath == nil, "View-only request opened a bridge")
        var valid = true
        let unattended = try Session(unattendedApproval: { (port, { valid }) })
        unattended.viewer.request()
        try require(unattended.host.state == .approved, "The eligible request still required approval")
        valid = false
        unattended.host.accessChanged()
        try require(unattended.viewer.state == .ended(.revoked) && !unattended.host.hasSession,
                    "Revocation did not close the unattended terminal session")
        let locked = try Session(mayRequest: false, unattendedApproval: { (port, { true }) })
        locked.viewer.request()
        try require(locked.viewer.state == .ended(.denied), "Unattended approval bypassed the request gate")
        print("unattended terminal approval, revocation and locked-console gate passed")

        let modes = ["normal", "unknown-key", "revoked", "host-disconnected", "viewer-closed", "expired"]
        for mode in modes {
            let session = try Session(fastExpiry: mode == "expired", diagnostics: diagnostics)
            defer { session.hostExtensions.end(); session.viewerExtensions.end() }
            let viewer = session.viewer
            let host = session.host
            viewer.request()
            try require(host.state == .requested && viewer.socketPath == nil, "Bridge exists before approval")
            host.approve(port: port, duration: .five)
            try require(host.port == port && host.leaseMinutes == 5, "Drawer must show the approved service and lease")
            try await wait("private terminal socket") { viewer.socketPath != nil }
            let socketPath = viewer.socketPath!
            let socketDirectory = URL(fileURLWithPath: socketPath).deletingLastPathComponent().path
            let permissions = try FileManager.default.attributesOfItem(atPath: socketDirectory)[.posixPermissions] as? Int
            try require(permissions == 0o700, "Terminal socket directory is public")
            let command = viewer.sshCommand(user: "terminal-fixture", alias: "fixture")!
            let knownHosts = fixture.appendingPathComponent(mode == "unknown-key" ? "empty-hosts" : "known_hosts").path
            let log = fixture.appendingPathComponent(mode + ".log")
            let streamClosedBefore = occurrences("SSH closed", in: serverOutput)
            let process = try launch(["python3", client, command, fixture.appendingPathComponent("identity").path, knownHosts, mode], log: log)
            defer { if process.isRunning { process.terminate() } }

            if mode != "normal" && mode != "unknown-key" {
                try await wait("interactive SSH before \(mode)") { occurrences("INTERACTIVE", in: log) == 1 }
                try require(host.state == .connected && viewer.state == .connected, "Disconnected before the test action")
                switch mode {
                case "revoked": host.close()
                case "host-disconnected":
                    // No terminal end frame can cross a broken desktop connection.
                    session.deliveryEnabled = false
                    session.hostExtensions.end()
                    session.viewerExtensions.end()
                case "viewer-closed": viewer.close()
                default: break
                }
            }
            try await wait("system SSH process exits after \(mode)") { !process.isRunning }
            if process.terminationStatus != 0 {
                throw Failure(message: "\(mode): \(try String(contentsOf: log, encoding: .utf8))")
            }
            if mode != "unknown-key" {
                try await wait("server detects SSH connection closed after \(mode)") {
                    occurrences("SSH closed", in: serverOutput) == streamClosedBefore + 1
                }
            }
            try await wait("session cleanup after \(mode)") { !host.hasSession && !viewer.hasSession }
            if mode == "expired" {
                try require(viewer.state == .ended(.expired), "Host lease did not expire")
            }
            try require(!FileManager.default.fileExists(atPath: socketDirectory), "Private socket directory leaked")
            print("\(mode) passed")
        }

        let export = fixture.appendingPathComponent("terminal-diagnostics.log")
        try await diagnostics.export(to: export)
        let records = try String(contentsOf: export, encoding: .utf8).split(separator: "\n").map {
            try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] ?? [:]
        }
        let terminalEvents = records.filter { ($0["event"] as? String)?.hasPrefix("terminal") == true }
        try require(terminalEvents.allSatisfy { Set($0.keys) == ["event", "role", "timestamp"] },
                    "Unexpected detail in terminal diagnostics")
        for role in ["host", "viewer"] {
            let events = terminalEvents.filter { $0["role"] as? String == role }.compactMap { $0["event"] as? String }
            try require(events == modes.flatMap { _ in ["terminalStarted", "terminalStopped"] },
                        "Expected only SSH bridge start/stop events")
        }
        let performance = PerformanceDiagnostics(enabled: true)
        performance.record(.sendCompletion, since: performance.start(), kind: .terminalSession)
        performance.recordValue(.pendingSendBytes, 1024, kind: .terminalSession)
        try require(performance.drain().isEmpty, "Terminal frames appeared in performance diagnostics")
        print("diagnostics contain only start and stop events")
    }

    @MainActor
    final class Session {
        let hostExtensions = AppleSessionExtensions()
        let viewerExtensions = AppleSessionExtensions()
        let host: MacInteractiveTerminal
        let viewer = MacInteractiveTerminal(host: false)
        var deliveryEnabled = true
        init(registerHost: Bool = true, allowed: Bool = true, fastExpiry: Bool = false,
             mayRequest: Bool = true, unattendedApproval: @escaping () -> (UInt16, () -> Bool)? = { nil },
             diagnostics: DiagnosticLog? = nil) throws {
            host = MacInteractiveTerminal(host: true, sleepUntilExpiry: { seconds in
                try await Task.sleep(for: .seconds(fastExpiry && seconds == 300 ? 3 : seconds))
            })
            if registerHost {
                host.register(in: hostExtensions, allowed: { allowed }, mayRequest: { mayRequest },
                              unattendedApproval: unattendedApproval, activity: {
                    diagnostics?.recordTerminalActivity(started: $0, role: .host)
                }) {
                    [weak self] in self?.toViewer($0)
                }
            }
            viewer.register(in: viewerExtensions, allowed: { true }, activity: {
                diagnostics?.recordTerminalActivity(started: $0, role: .viewer)
            }) {
                [weak self] in self?.toHost($0)
            }
            hostExtensions.beginHost(advertised: true)
            toHost(viewerExtensions.beginViewer(hostAdvertised: true)!)
            viewer.accessChanged()
        }

        private func toHost(_ message: Message) {
            if deliveryEnabled { _ = try! hostExtensions.receive(message, reply: { toViewer($0) }) }
        }

        private func toViewer(_ message: Message) {
            if deliveryEnabled { _ = try! viewerExtensions.receive(message, reply: { toHost($0) }) }
        }
    }

    private static func launch(_ args: [String], log: URL) throws -> Process {
        try Data().write(to: log)
        let output = try FileHandle(forWritingTo: log)
        defer { try? output.close() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = args
        process.standardOutput = output
        process.standardError = output
        try process.run()
        return process
    }

    private static func occurrences(_ value: String, in url: URL) -> Int {
        ((try? String(contentsOf: url, encoding: .utf8)) ?? "").components(separatedBy: value).count - 1
    }

    private static func require(_ value: Bool, _ message: String) throws {
        guard value else { throw Failure(message: message) }
    }

    private static func wait(_ message: String, _ completed: () -> Bool) async throws {
        let limit = ContinuousClock.now + .seconds(15)
        while !completed() {
            try require(ContinuousClock.now < limit, "Timed out: \(message)")
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
