import Darwin
import Foundation
import QuietDeskCore

/// Only the opaque, test-generated signaling objects travel over desktop
/// control. The synthetic encoded stream goes to the isolated RTP sender.
private final class Transport {
    private let child = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var buffer = Data()

    init(executable: String) throws {
        child.executableURL = URL(fileURLWithPath: executable)
        child.standardInput = input
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice
        child.environment = ["GOMAXPROCS": "3"]
        try child.run()
        try input.fileHandleForReading.close()
        try output.fileHandleForWriting.close()
    }

    func command(_ request: Trial) throws -> Trial {
        var data = try JSONEncoder().encode(request)
        try require(data.count < 8 << 20, "Experiment command too large")
        data.append(10)
        try input.fileHandleForWriting.write(contentsOf: data)
        let deadline = SessionClock.uptime + 10
        let reader = output.fileHandleForReading
        while !buffer.contains(10) {
            var fd = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
            let milliseconds = Int32(max(0, (deadline - SessionClock.uptime) * 1000))
            guard milliseconds > 0, poll(&fd, 1, milliseconds) > 0 else { throw LabFailure("Transport worker timeout") }
            let part = reader.availableData
            try require(!part.isEmpty && buffer.count + part.count < 8 << 20, "Transport worker stopped or oversized record")
            buffer.append(part)
        }
        guard let end = buffer.firstIndex(of: 10) else { throw LabFailure("Missing delimiter") }
        let line = buffer.prefix(upTo: end)
        buffer.removeSubrange(...end)
        let value = try JSONDecoder().decode(Trial.self, from: line)
        try require(value.addressed(to: request), "Transport worker changed scope")
        return value
    }

    func stop() {
        try? input.fileHandleForWriting.close()
        let deadline = SessionClock.uptime + 1
        while child.isRunning && SessionClock.uptime < deadline { Thread.sleep(forTimeInterval: 0.005) }
        if child.isRunning { child.terminate() }
        child.waitUntilExit()
        try? output.fileHandleForReading.close()
    }
}

private final class Comparison {
    let fixture: DesktopFixture
    let relay: Bool
    let clip: [AccessUnit]
    let executable: String

    init(executable: String, relay: Bool, clip: [AccessUnit]) throws {
        self.executable = executable
        self.relay = relay
        self.clip = clip
        fixture = try DesktopFixture(relay: relay)
    }

    func ticket() throws -> SessionPermissionTicket {
        guard let ticket = fixture.gate.authorize(.view, for: fixture.gate.binding) else { throw LabFailure("No video grant") }
        return ticket
    }

    func pace(_ index: Int, _ start: Double) {
        let delay = start + Double(index) / 30 - SessionClock.uptime
        if delay > 0 { Thread.sleep(forTimeInterval: delay) }
    }

    func native(_ count: Int, round: Int) throws {
        let permission = try ticket()
        var sample = Samples()
        sample.first = fixture.firstDecoded
        for i in 0..<count {
            if i > 0 { pace(i, sample.started) }
            let unit = clip[i % clip.count]
            sample.add(try fixture.native(unit, ticket: permission), size: unit.avc.count)
        }
        try sample.report(relay ? "native-proxy-tcp" : "native-direct-dtls", round: round, seconds: (count - 2) / 30)
    }

    private func establish(_ worker: Transport, _ permission: SessionPermissionTicket) throws -> Trial {
        var request = Trial(kind: "request", session: fixture.sessionID.uuidString, trial: UUID().uuidString,
                            mode: relay ? "turn" : "direct", revision: permission.revision)
        request.viewerV1 = true
        request.forceRelay = relay
        request.privateRelay = relay
        request.needsBilling = false
        var capability = try fixture.exchange(request, ticket: permission)
        capability.kind = "capable"
        capability.hostV1 = true
        capability.allowed = true
        var start = try fixture.exchange(capability, ticket: permission)
        start.kind = "start"
        let offer = try worker.command(start)
        try require(offer.kind == "offer", "No RTC offer")
        let answer = try worker.command(fixture.exchange(offer, ticket: permission))
        try require(answer.kind == "answer", "No RTC answer")
        let ready = try worker.command(fixture.exchange(answer, ticket: permission))
        try require(ready.kind == "ready", "No permitted ICE pair")
        return ready
    }

    func rtc(_ count: Int, round: Int) throws {
        let worker = try Transport(executable: executable)
        defer { worker.stop() }
        let decoder = VideoDecoder()
        defer { decoder.stop() }
        let permission = try ticket()
        let begin = SessionClock.uptime
        let ready = try establish(worker, permission)
        var sample = Samples()
        var last = ready
        for i in 0..<count {
            if i > 0 { pace(i, sample.started) }
            let unit = clip[i % clip.count]
            var request = ready.next("frame")
            request.sequence = UInt32(i + 1)
            request.frame = unit.annexB
            try require(fixture.gate.perform(permission, requiring: .view, {}), "Stale send grant")
            let reply = try worker.command(request)
            guard reply.kind == "received", reply.sequence == request.sequence, let avc = reply.frame else {
                throw LabFailure("No complete RTC frame at \(i + 1), \(reply.reason ?? "invalid")")
            }
            let packet = try unit.packet(UInt32(i + 1), received: avc)
            try FixtureVideo.decode(packet, decoder: decoder)
            let admitted = fixture.gate.perform(permission, requiring: .view) {
                sample.add(Double(reply.deliveryUS ?? 0) / 1000, size: avc.count)
            }
            try require(admitted, "Revoked frame reached candidate presentation")
            if i == 0 {
                sample.first = (SessionClock.uptime - begin) * 1000
                var decoded = ready.next("decoded")
                decoded.sequence = 1
                decoded.decoded = true
                var confirmed = try fixture.exchange(decoded, ticket: permission)
                confirmed.kind = "commit"
                try require(try worker.command(confirmed).kind == "committed", "Candidate did not commit after the decoded keyframe")
            }
            last = reply
        }
        let incoming = last.turnIngress ?? 0, outgoing = last.turnEgress ?? 0
        try require(relay ? incoming > 0 && outgoing > 0 : incoming == 0 && outgoing == 0, "Wrong TURN accounting scope")
        try sample.report(relay ? "rtc-private-turn" : "rtc-direct", round: round, seconds: (count - 2) / 30, ingress: incoming, egress: outgoing)
        if round.isMultiple(of: 2) {
            try require(try worker.command(ready.next("cut")).kind == "cut", "Could not interrupt candidate")
            var afterCut = ready.next("frame")
            afterCut.sequence = UInt32(count + 1)
            afterCut.frame = clip[0].annexB
            let detected = try worker.command(afterCut)
            try require(detected.kind == "fallback" && detected.reason == "ice-lost", "ICE loss ignored")
        } else {
            _ = try fixture.exchange(ready.next("withdraw"), ticket: permission)
            _ = fixture.gate.replace([])
            try require(try worker.command(ready.next("revoke")).kind == "revoked", "RTC did not stop")
            var stale = ready.next("frame")
            stale.sequence = UInt32(count + 1)
            stale.frame = clip[0].annexB
            try require(try worker.command(stale).kind == "rejected", "End of grant allowed RTC data")
            _ = fixture.gate.replace(.view)
            try require(!fixture.gate.perform(permission, requiring: .view, {}), "Old ticket remained valid")
        }
        _ = try fixture.native(clip[0], ticket: ticket())
        print("PASS \(ready.mode) \(round.isMultiple(of: 2) ? "ICE failure" : "revoke, deny and re-grant") and native IDR recovery")
    }

    func testPolicy() throws {
        let worker = try Transport(executable: executable)
        defer { worker.stop() }
        let permission = try ticket()
        let candidate = Trial(kind: "start", session: fixture.sessionID.uuidString, trial: UUID().uuidString,
                              mode: relay ? "turn" : "direct", revision: permission.revision,
                              hostV1: true, viewerV1: true, allowed: true, forceRelay: relay, privateRelay: relay)
        var oldHost = candidate, oldViewer = candidate, metered = candidate, wrongRoute = candidate
        oldHost.hostV1 = nil
        oldViewer.viewerV1 = nil
        metered.needsBilling = true
        if relay { wrongRoute.privateRelay = false } else { wrongRoute.forceRelay = true }
        for request in [oldHost, oldViewer, metered, wrongRoute] {
            let reply = try worker.command(request)
            try require(reply.kind == "fallback" && reply.reason == "policy" && reply.sdp == nil && reply.turnIngress == nil,
                        "A disallowed path created an offer or relay traffic")
            _ = try fixture.native(clip[0], ticket: permission)
        }
        print("PASS \(candidate.mode) legacy peer, metering and route restrictions kept native video")
    }

    func testOpeningTimeout() throws {
        let worker = try Transport(executable: executable)
        defer { worker.stop() }
        let permission = try ticket()
        let opened = try establish(worker, permission)
        Thread.sleep(forTimeInterval: 2.1)
        var late = opened.next("frame")
        late.sequence = 1; late.frame = clip[0].annexB
        let result = try worker.command(late)
        try require(result.kind == "fallback" && result.reason == "key-timeout", "Late IDR committed")
        _ = try fixture.native(clip[0], ticket: permission)
        print("PASS first-decode timeout retained the authenticated native connection")
    }

    func run(seconds: Int, round: Int) throws {
        defer { fixture.close() }
        try fixture.open(clip[0])
        // Include both endpoints of the interval plus one frame so the
        // interval between completions also covers the requested duration.
        let n = seconds * 30 + 2
        if round == 1 { try testPolicy() }
        if round == 1 && !relay { try testOpeningTimeout() }
        if !round.isMultiple(of: 2) { try native(n, round: round) }
        do { try rtc(n, round: round) } catch {
            // A failed comparison is a test failure even if the user would
            // continue to receive the original route's video.
            if let grant = try? ticket() { _ = try fixture.native(clip[0], ticket: grant) }
            throw error
        }
        if round.isMultiple(of: 2) { try native(n, round: round) }
    }
}

@main
private enum MediaPathLab {
    static func main() {
        signal(SIGPIPE, SIG_IGN)
        setbuf(stdout, nil)
        do {
            let args = CommandLine.arguments
            guard args.count == 4, let seconds = Int(args[2]), (1...120).contains(seconds),
                  let rounds = Int(args[3]), (1...5).contains(rounds) else {
                throw LabFailure("Expected a worker path, seconds (1...120) and rounds (1...5)")
            }
            let clip = try FixtureVideo.make()
            for round in 1...rounds {
                for relay in [false, true] {
                    try Comparison(executable: args[1], relay: relay, clip: clip).run(seconds: seconds, round: round)
                }
            }
            print("PASS H.264 access units verified by byte comparison and actual decode")
        } catch {
            // Never print the descriptions, credentials or media bytes from a worker.
            print("FAIL \(error as? LabFailure ?? LabFailure("Transport or codec error"))")
            exit(1)
        }
    }
}
