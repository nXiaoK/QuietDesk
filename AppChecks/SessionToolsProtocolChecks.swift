import Foundation
import QuietDeskCore

@main
struct SessionToolsProtocolChecks {
    static let sessionID = UUID(uuidString: "01020304-0506-4708-890a-0b0c0d0e0f10")!

    static func negotiate(_ local: Set<SessionCapability>) throws -> (SessionCapabilities, SessionCapabilities) {
        var host = SessionCapabilities.host(local: local)
        var viewer = SessionCapabilities.viewer(hostAdvertised: true, local: local)
        let reply = try host.receive(viewer.initialOffer()!.payload)!
        try viewer.receive(reply.payload)
        return (host, viewer)
    }

    static func golden(_ name: String, _ outbound: Message) throws -> Message {
        let root = URL(fileURLWithPath: "protocol/fixtures/rwp-18")
        let swift = root.appendingPathComponent("swift/" + name + ".bin")
        let frame = try outbound.framed()
        if ProcessInfo.processInfo.environment["QUIETDESK_UPDATE_RWP18"]?.split(separator: ",").contains(Substring(name)) == true {
            try frame.write(to: swift)
        }
        let swiftGolden = try MessageFrame.read(swift)
        let rustGolden = try MessageFrame.read(root.appendingPathComponent("rust/" + name + ".bin"))
        precondition(swiftGolden.kind == outbound.kind && rustGolden.kind == outbound.kind)
        let payload = try JSONSerialization.jsonObject(with: outbound.payload) as! NSDictionary
        let fixture = try JSONSerialization.jsonObject(with: swiftGolden.payload) as! NSDictionary
        precondition(payload.isEqual(to: fixture as! [AnyHashable: Any]), name)
        return rustGolden
    }

    static func main() throws {
        let (host, viewer) = try negotiate([.sessionPermissions])
        let owner = SessionPermissionBinding(sessionID: sessionID, actorID: "owner", targetID: "host")
        let guest = SessionPermissionBinding(actorID: "guest", targetID: "host")
        let first = SessionPermissionGate(binding: owner, permissions: [.view, .input, .filesToViewer])
        let second = SessionPermissionGate(binding: guest, permissions: [.view])
        let stale = first.authorize(.input, for: owner)!
        let replacement = SessionPermissionGate(binding: owner, permissions: [.view, .input])
        precondition(!replacement.perform(stale, requiring: .input) {})
        let wrongActor = SessionPermissionBinding(sessionID: owner.sessionID, actorID: "guest", targetID: owner.targetID)
        precondition(first.authorize(.input, for: wrongActor) == nil)
        precondition(second.authorize(.view, for: owner) == nil)
        precondition(second.authorize(.input, for: guest) == nil)
        precondition(second.authorize(.view, for: guest) != nil)
        let wrongDirection = try first.snapshot.message(using: viewer)
        precondition(wrongDirection == nil)
        let snapshot = try golden("sessionPermissions", first.snapshot.message(using: host)!)
        var mirror = SessionPermissionMirror()
        do {
            try mirror.receive(snapshot, using: host)
            preconditionFailure("host accepted a viewer snapshot")
        } catch SessionPermissionError.unexpected {}
        try mirror.receive(snapshot, using: viewer)
        precondition(mirror.snapshot == first.snapshot)
        let legacy = try first.snapshot.message(using: .viewer(hostAdvertised: false))
        precondition(legacy == nil)
        let published = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            first.replace([.view])
            published.signal()
        }
        published.wait()
        let ran = first.perform(stale, requiring: .input) { preconditionFailure("stale input executed") }
        precondition(!ran)
        let removed = try mirror.receive(first.snapshot.message(using: host)!, using: viewer)
        precondition(removed == [.input, .filesToViewer])
        do {
            try mirror.receive(snapshot, using: viewer)
            preconditionFailure("old snapshot accepted")
        } catch SessionPermissionError.stale {}
        first.replace([.view, .input])
        precondition(!first.perform(stale, requiring: .input) {})
        let current = first.authorize(.input, for: owner)!
        precondition(first.perform(current, requiring: .input) {})
        precondition(!first.perform(current, requiring: .filesToViewer) {})
        first.end()
        precondition(second.authorize(.view, for: guest) != nil && !first.perform(current, requiring: .input) {})
        second.replace([.view, .clipboardToHost, .filesToViewer])
        let queuedChunk = second.authorize(.filesToViewer, for: guest)!
        precondition(second.authorize(.filesToHost, for: guest) == nil)
        precondition(second.authorize(.clipboardToViewer, for: guest) == nil)
        second.replace([.view, .clipboardToHost])
        precondition(!second.perform(queuedChunk, requiring: .filesToViewer) {})
        let permittedText = second.authorize(.clipboardToHost, for: guest)!
        precondition(second.perform(permittedText, requiring: .clipboardToHost) {})
        let expired = SessionPermissionGate(binding: guest, permissions: [.view], deadline: .now - .seconds(1))
        precondition(expired.authorize(.view, for: guest) == nil)
        try checkChat()
        try checkRecording()
        try checkSummary()
        try checkQualityPreset()
        try checkPowerOutcome()
        print("Swift isolated session tools passed")
    }
    static func checkChat() throws {
        let (hostCaps, viewerCaps) = try negotiate([.sessionPermissions, .textChat])
        var host = SessionChat(sessionID: sessionID, capabilities: hostCaps)!
        var viewer = SessionChat(sessionID: sessionID, capabilities: viewerCaps)!
        let now = ContinuousClock.now
        let viewerConsent = try viewer.setConsent(true)
        let beforeConsent = try viewer.send("premature", now: now)
        precondition(beforeConsent == nil)
        let hostConsent = try host.setConsent(true)
        _ = try host.receive(viewerConsent, now: now)
        _ = try viewer.receive(hostConsent, now: now)
        do {
            _ = try viewer.send(String(repeating: "雪", count: 342), now: now)
            preconditionFailure("oversized chat accepted")
        } catch DeskError.invalid {}
        let first = try viewer.send("SYNTHETIC 双向", now: now)!
        let foreign = try golden("textChat", first)
        let delivered = try host.receive(foreign, now: now)
        precondition(delivered == .text("SYNTHETIC 双向"))
        let throttled = try viewer.send("rate", now: now)
        precondition(throttled == nil)
        let late = try viewer.send("late", now: now + .seconds(1))!
        let withdrawn = try host.setConsent(false)
        _ = try viewer.receive(withdrawn, now: now)
        _ = try host.setConsent(true)
        let lateDelivery = try host.receive(late, now: now + .seconds(1))
        precondition(lateDelivery == nil)
        viewer.resetConsent()
        host.resetConsent()
        _ = try host.receive(viewer.setConsent(true), now: now)
        _ = try viewer.receive(host.setConsent(true), now: now)
        let duplicate = try host.receive(first, now: now + .seconds(2))
        precondition(duplicate == nil)
        let oversizedPacket = Message(.sessionChat, Data(repeating: 0x20, count: Wire.maximumControlBytes + 1))
        do {
            _ = try host.receive(oversizedPacket)
            preconditionFailure("oversized wire frame accepted")
        } catch DeskError.invalid {}
    }

    static func checkRecording() throws {
        let (hostCaps, viewerCaps) = try negotiate([.sessionPermissions, .recordingConsent])
        var host = RecordingConsent(sessionID: sessionID, role: .host, capabilities: hostCaps)!
        var viewer = RecordingConsent(sessionID: sessionID, role: .viewer, capabilities: viewerCaps)!
        let now = ContinuousClock.now
        let request = try golden("recordingConsent", viewer.request(now: now)!)
        guard case .requested(let denied, remoteAudio: false) = try host.receive(request, now: now) else {
            preconditionFailure("expected video-only request")
        }
        var bytes = 0
        func sample(using approval: RecordingTicket?, remoteAudio: Bool = false) {
            if let approval { viewer.writeSample(approval, remoteAudio: remoteAudio) { bytes += 4 } }
        }
        sample(using: viewer.ticket)
        let denial = try golden("recordingDecision", host.decide(denied, allow: false, now: now)!)
        let result = try viewer.receive(denial, now: now)
        precondition(result == .decided(false))
        sample(using: viewer.ticket)
        precondition(bytes == 0)

        guard case .requested(let next, _) = try host.receive(viewer.request(now: now)!, now: now) else {
            preconditionFailure("expected second request")
        }
        let stale = try host.decide(denied, allow: true, now: now)
        precondition(stale == nil)
        let approval = try host.decide(next, allow: true, now: now)!
        _ = try viewer.receive(approval, now: now)
        let ticket = viewer.ticket!
        sample(using: ticket)
        sample(using: ticket, remoteAudio: true)
        precondition(bytes == 4)
        let stop = try golden("recordingStop", host.stop()!)
        let stopped = try viewer.receive(stop, now: now)
        precondition(stopped == .stopped)
        sample(using: ticket)
        let late = try viewer.receive(approval, now: now)
        precondition(bytes == 4 && late == nil)

        guard case .requested(let third, _) = try host.receive(viewer.request(now: now)!, now: now) else {
            preconditionFailure("expected third request")
        }
        _ = try viewer.receive(host.decide(third, allow: true, now: now)!, now: now)
        sample(using: ticket)
        sample(using: viewer.ticket)
        precondition(bytes == 8)
        _ = try host.receive(viewer.stop()!, now: now)

        guard case .requested(let expiring, _) = try host.receive(viewer.request(now: now)!, now: now) else {
            preconditionFailure("expected pending request")
        }
        let expires = try host.decide(expiring, allow: true, now: now + .seconds(30))
        precondition(expires == nil)
        let inFlight = try host.decide(expiring, allow: true, now: now + .seconds(29))!
        let lateApproval = try viewer.receive(inFlight, now: now + .seconds(30))
        precondition(lateApproval == nil && viewer.ticket == nil)
        let timeoutStop = try viewer.expire(now: now + .seconds(30))!
        let hostResult = try host.receive(timeoutStop, now: now + .seconds(31))
        precondition(hostResult == .stopped)
    }

    static func checkSummary() throws {
        let (host, viewer) = try negotiate([.systemSummary, .sessionPermissions])
        var query = SessionSystemSummaryQuery(sessionID: sessionID, capabilities: viewer)!
        let now = ContinuousClock.now
        let id = UUID(uuidString: "11020304-0506-4708-890a-0b0c0d0e0f10")!
        let request = try golden("systemSummary", query.request(id: id, now: now)!)
        let extra = try query.request(now: now)
        precondition(extra == nil)
        let received = try SessionSystemSummaryRequest.receive(request, sessionID: sessionID, using: host)
        let summary = SessionSystemSummary(architecture: "arm64", logicalProcessors: 8)
        let reply = try golden("systemSummaryResult", received.reply(.available(summary)))
        let outcome = try query.receive(reply, now: now)
        precondition(outcome == .available(summary))
        let replay = try query.receive(reply, now: now)
        precondition(replay == nil)

        let newRequest = try SessionSystemSummaryRequest.receive(query.request(now: now)!, sessionID: sessionID, using: host)
        let denied = try query.receive(newRequest.reply(.failed(.denied)), now: now)
        precondition(denied == .failed(.denied))
        let expiring = try SessionSystemSummaryRequest.receive(query.request(now: now)!, sessionID: sessionID, using: host)
        let late = try query.receive(expiring.reply(.available(summary)), now: now + .seconds(10))
        precondition(late == nil)
    }

    static func checkQualityPreset() throws {
        let (host, viewer) = try negotiate([.qualityPreset])
        let legacy = SessionCapabilities.viewer(hostAdvertised: false)
        let custom = StreamSettings(longestEdge: 1920, framesPerSecond: 30, megabits: 8)
        var request = StreamSettingsRequest(id: sessionID, settings: custom)
        request.setPresetID("clearOffice", using: legacy)
        let legacyMessage = try Wire.json(.streamSettingsRequest, request)
        let legacyObject = try JSONSerialization.jsonObject(with: legacyMessage.payload) as! [String: Any]
        precondition(legacyObject["presetID"] == nil)
        request.setPresetID("clearOffice", using: viewer)
        let foreign = try golden("qualityPreset", Wire.json(.streamSettingsRequest, request))
        let decoded = try Wire.readJSON(StreamSettingsRequest.self, foreign.payload)
        try decoded.validate()
        precondition(decoded.negotiatedPresetID(using: host) == "clearOffice" && decoded.negotiatedPresetID(using: legacy) == nil)
        precondition(decoded.settings == custom)
    }

    static func checkPowerOutcome() throws {
        let (host, viewer) = try negotiate([.powerActionOutcome])
        let legacy = SessionCapabilities.host(advertised: false)
        let request = DesktopActionRequest(id: sessionID, action: .restartSystem)
        let binding = SessionPermissionBinding(sessionID: sessionID, actorID: "guest", targetID: "host")
        let gate = SessionPermissionGate(binding: binding, permissions: [.view, .power])
        precondition(gate.authorize(request.action.requiredSessionPermissions, for: binding) == nil)
        let denial = DesktopActionResult(for: request, powerOutcome: .denied, error: "SYNTHETIC denied", using: host)
        let foreign = try golden("powerActionOutcome", Wire.json(.desktopActionResult, denial))
        let result = try Wire.readJSON(DesktopActionResult.self, foreign.payload)
        precondition(result.negotiatedPowerOutcome(for: request, using: viewer) == .denied)
        precondition(result.negotiatedPowerOutcome(for: DesktopActionRequest(action: .restartSystem), using: viewer) == nil)
        let uncertain = DesktopActionResult(for: request, powerOutcome: .unconfirmed, using: legacy)
        let legacyMessage = try Wire.json(.desktopActionResult, uncertain)
        let fields = try JSONSerialization.jsonObject(with: legacyMessage.payload) as! [String: Any]
        precondition(fields["powerOutcome"] == nil && uncertain.error != nil)
        let partial = DesktopActionResult(for: request, powerOutcome: .submitted, error: "SYNTHETIC incomplete", using: host)
        precondition(partial.error == "SYNTHETIC incomplete")
        precondition(partial.negotiatedPowerOutcome(for: request, using: viewer) == .unconfirmed)
    }

}

private enum MessageFrame {
    static func read(_ url: URL) throws -> Message {
        let frame = try Data(contentsOf: url)
        var reader = ByteReader(frame)
        let length: UInt32 = try reader.take()
        precondition(reader.remaining == length)
        return try Wire.decodeBody(Data(frame.dropFirst(4)))
    }
}
