import Foundation
@testable import QuietDeskCore

private struct TelemetryFixture: AccountKernelBridge {
    let enabled: Bool
    let owner: UUID
    let device: UUID
    var validReceipt = true
    var connections = false

    func request(_ data: Data) async throws -> Data {
        let input = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        precondition(input["op"] as? String == (connections ? "account.connectionReports.set" : "account.telemetry.set"))
        let params = input["params"] as! [String: Any]
        precondition(params.count == 5 && params["enabled"] as? Bool == enabled)
        precondition(params["server"] as? String == "https://account.example")
        precondition(params["accountID"] as? String == owner.uuidString.lowercased())
        precondition(params["deviceUUID"] as? String == device.uuidString.lowercased())
        let marker = String(repeating: "a", count: 32)
        precondition(params["revision"] as? String == (enabled ? "" : marker))
        let result = enabled == validReceipt ? ["revision": marker] : [:]
        return try JSONSerialization.data(withJSONObject: ["id": input["id"]!, "result": result])
    }
}

private actor ReportSink: AccountKernelBridge {
    var payloads: [Data] = []
    func request(_ json: Data) async throws -> Data {
        let envelope = try JSONSerialization.jsonObject(with: json) as! [String: Any]
        precondition(envelope["op"] as? String == "account.connectionReports.submit")
        let params = envelope["params"] as! [String: Any]
        precondition(params.count == 2 && params["revision"] as? String == String(repeating: "b", count: 32))
        payloads.append(try JSONSerialization.data(withJSONObject: params["report"]!))
        return try JSONSerialization.data(withJSONObject: ["id": envelope["id"]!, "result": ["ok": true]])
    }
}

@main
private struct AccountTelemetryChecks {
    static func main() async throws {
        let owner = UUID(), device = UUID(), marker = String(repeating: "a", count: 32)
        func snapshot(_ revision: String?, support: Bool? = true, phase: AccountPhase = .loggedIn,
                      source: UUID? = nil, reports: String? = nil) throws -> AccountStateSnapshot {
            let state = AccountStateSnapshot(
                rev: 7, phase: phase,
                server: .init(url: "https://account.example", features: .init(clientIncidents: support, connectionReports: support)),
                account: .init(id: source ?? owner, username: "test", displayName: "Test"),
                device: .init(uuid: device, name: "Test"), telemetryRevision: revision, connectionReportRevision: reports)
            return try JSONDecoder().decode(AccountStateSnapshot.self, from: JSONEncoder().encode(state))
        }
        let off = AccountTelemetry(try snapshot(nil))!
        let on = AccountTelemetry(try snapshot(marker))!
        let downgraded = AccountTelemetry(try snapshot(marker, support: nil))
        let legacy = AccountTelemetry(try snapshot(nil, support: nil))
        let wrong = AccountTelemetry(try snapshot(marker, source: UUID()))
        let invalid = AccountTelemetry(try snapshot("bad"))
        let signedOut = AccountTelemetry(try snapshot(marker, phase: .loggedOut))
        precondition(!off.enabled && on.enabled && downgraded == on)
        precondition(legacy == nil && signedOut == nil && on != wrong && invalid == nil)
        let enabled = try snapshot(nil, reports: String(repeating: "b", count: 32))
        let independent = AccountTelemetry.available(enabled)
        precondition(independent.map(\.enabled) == [false, true])
        let uploadOff = AccountTelemetry(try snapshot(marker), kind: .connections)!
        let uploadOn = AccountTelemetry(try snapshot(nil, reports: marker), kind: .connections)!
        for value in [off, on, uploadOff, uploadOn] {
            var bridge = TelemetryFixture(enabled: !value.enabled, owner: owner, device: device, connections: value.kind == .connections)
            try await value.setEnabled(!value.enabled, through: bridge)
            bridge.validReceipt = false
            do {
                try await value.setEnabled(!value.enabled, through: bridge)
                fatalError("mismatched telemetry acknowledgement")
            } catch {}
        }
        precondition(ConnectionReportRecorder.Reason.classify(AccountKernelError(code: "not_allowed", message: "private")) == .permission)
        precondition(ConnectionReportRecorder.Reason.classify(URLError(.timedOut)) == .timeout)
        let sink = ReportSink()
        for state in try [snapshot(marker), snapshot(nil, reports: "bad"), snapshot(marker, support: nil, reports: marker),
                          snapshot(nil, phase: .loggedOut, reports: marker)] {
            precondition(ConnectionReportRecorder(state, through: sink, role: .viewer, entry: .id) == nil)
        }
        let viewer = ConnectionReportRecorder(enabled, through: sink, role: .viewer, entry: .id)!
        let host = ConnectionReportRecorder(enabled, through: sink, role: .host, entry: .incoming)!
        let export = DiagnosticExportRecorder.begin(platform: .macOS, upload: viewer)
        export.route(.init(control: .relay, media: .negotiating, node: "private.address.invalid"))
        let hello = Hello(name: "Private host", width: 1920, height: 1080, settings: .automaticDefault, canControl: true,
                          hostPlatform: "private.platform.invalid")
        export.connected(hello: hello)
        export.connected(hello: hello)
        export.update { $0.roundTripMilliseconds = 12.6; $0.codec = .hevc }
        export.firstFrame()
        let probe = RelayPeerProbeSummary.status(.directLost, state: .relay, trace: 456)
        for i in 1...70 {
            export.recordPeerProbe(probe)
            export.recordMediaPath(.init(connectionID: 123, phase: .committed, epoch: UInt32(i), path: .udp,
                relayedUDP: true, directPeer: i < 70, samePath: false, cause: nil, failure: nil,
                retryMilliseconds: nil, retryAttempt: nil, pongAge: 12, videoAge: nil, decodeAge: nil, feedbackAge: nil,
                repairAge: nil, expiredAge: nil, incompleteRepair: false, settledFragments: 0, lostFragments: 0, lossPermille: nil))
        }
        // A relay-to-peer or peer-to-relay change at teardown is not a decoded keyframe.
        export.recordMediaPath(.init(connectionID: 123, phase: .outerChanged, epoch: 70, path: .udp,
            relayedUDP: true, directPeer: true, samePath: false, cause: nil, failure: nil,
            retryMilliseconds: nil, retryAttempt: nil, pongAge: 12, videoAge: nil, decodeAge: nil, feedbackAge: nil,
            repairAge: nil, expiredAge: nil, incompleteRepair: false, settledFragments: 0, lostFragments: 0, lossPermille: nil))
        export.route(.init(control: .relay, media: .punchedUDP, node: "private.address.invalid"))
        export.update { $0.roundTripMilliseconds = 13 }
        _ = DiagnosticExportRecorder.begin(platform: .iOS)
        export.finishReporting(.local, traffic: .init(sentBytes: 12, receivedBytes: 765))
        await viewer.finish(.network)?.value
        await host.finish(.permission)?.value
        let payloads = await sink.payloads
        let records = try payloads.map { try JSONSerialization.jsonObject(with: $0) as! [String: Any] }
        let viewers = records.filter { $0["role"] as? String == "viewer" }
        let hosts = records.filter { $0["role"] as? String == "host" }
        precondition(viewers.compactMap { $0["result"] as? String } == ["connecting", "connected", "ended"])
        precondition(hosts.compactMap { $0["result"] as? String } == ["connecting", "denied"])
        precondition(Set(records.compactMap { $0["reportID"] as? String }).count == 2)
        precondition(hosts.last?["connectedMs"] == nil && hosts.last?["reason"] as? String == "permission")
        let final = viewers.last!
        let media = final["mediaTransitions"] as! [[String: Any]]
        let probes = final["peerObservations"] as! [[String: Any]]
        precondition(media.count == 64 && media[0]["epoch"] as? Int == 8 && final["droppedMedia"] as? Int == 7)
        precondition(media.last?["phase"] as? Int == 7 && media.last?["directPeer"] as? Bool == true)
        precondition(probes.count == 32 && probes[31]["peerTrace"] as? Int == 456 && final["droppedPeer"] as? Int == 38)
        precondition(final["mediaRoute"] as? String == "relayUDP" && final["receivedBytes"] as? Int == 765)
        precondition(final["firstFrameMs"] != nil && final["roundTripMs"] as? Int == 13)
        precondition(final["width"] as? Int == 1920 && final["codec"] as? String == "hevc")
        for data in payloads {
            let text = String(decoding: data, as: UTF8.self).lowercased()
            precondition(data.count < 48 * 1024 && !text.contains("private") && !text.contains("test"))
            precondition(!text.contains(owner.uuidString.lowercased()) && !text.contains(device.uuidString.lowercased()))
        }
        let pictureSink = ReportSink()
        let pictureViewer = ConnectionReportRecorder(enabled, through: pictureSink, role: .viewer, entry: .id)!
        let pictureExport = DiagnosticExportRecorder.begin(platform: .macOS, upload: pictureViewer)
        pictureExport.connected(hello: hello)
        let original = StreamSettings(longestEdge: 8192, framesPerSecond: 30, megabits: 15)
        pictureExport.update(settings: original, chroma: .yuv444) {
            $0.codec = .hevc
            $0.width = 3200
            $0.height = 1800
        }
        pictureExport.update { $0.roundTripMilliseconds = 15 }
        for phase in [MediaPathDiagnostic.Phase.requested, .committed] {
            pictureExport.recordMediaPath(.init(connectionID: 70, phase: phase, epoch: 2, path: .udp,
                relayedUDP: true, directPeer: false, samePath: true, cause: .policy(.mediaTimeout), failure: nil,
                retryMilliseconds: nil, retryAttempt: nil, pongAge: 12, videoAge: 890, decodeAge: nil, feedbackAge: nil,
                repairAge: nil, expiredAge: nil, incompleteRepair: false, settledFragments: 0, lostFragments: 0, lossPermille: nil))
        }
        pictureExport.update(settings: .init(longestEdge: 2560, framesPerSecond: 30, megabits: 3), chroma: .yuv420) {
            $0.width = 2560
            $0.height = 1440
        }
        await pictureViewer.finish(.local)?.value
        let lastVideo = try JSONSerialization.jsonObject(with: await pictureSink.payloads.last!) as! [String: Any]
        let changes = lastVideo["mediaTransitions"] as! [[String: Any]]
        let before = changes[0]["picture"] as! [String: Any]
        precondition(before["chroma"] as? String == "yuv444" && before["videoKbps"] as? Int == 15000 && before["width"] as? Int == 3200)
        precondition(changes[1]["picture"] == nil && lastVideo["chroma"] as? String == "yuv420" && lastVideo["videoKbps"] as? Int == 3000)
        let local = try DiagnosticExportRecorder.snapshot(platform: .macOS).json()
        precondition(!String(decoding: local, as: UTF8.self).contains("picture"))
        for (route, expected) in [(DiagnosticRoute.Control.direct, "directCompatibleTCP"),
                                  (.relay, "relayCompatibleTCP"), (.tailnet, "tailnetCompatibleTCP")] {
            let legacyHost = ConnectionReportRecorder(enabled, through: sink, role: .host, entry: .incoming)!
            legacyHost.video(original, width: 3200, height: 1800, codec: .hevc, chroma: .yuv444)
            legacyHost.connected(hello: hello, control: route)
            legacyHost.legacyFrameSent()
            legacyHost.firstFrame()
            await legacyHost.finish(.remote)?.value
            let data = await sink.payloads.last!
            let end = try JSONSerialization.jsonObject(with: data) as! [String: Any]
            precondition(end["mediaRoute"] as? String == expected && end["firstFrameMs"] != nil)
            precondition(end["chroma"] as? String == "yuv444" && end["width"] as? Int == 3200)
            precondition((end["mediaTransitions"] as? [Any])?.isEmpty == true)
        }
        let assist = ConnectionReportRecorder(enabled, through: sink, role: .host, entry: .assist)!
        assist.connected(control: .relay)
        await assist.finish(.local)?.value
        let last = try JSONSerialization.jsonObject(with: await sink.payloads.last!) as! [String: Any]
        precondition(last["mediaRoute"] as? String == "relayCompatibleTCP" && last["firstFrameMs"] == nil)
        print("PASS independent consent, per-connection lifetime, concurrent roles, bounded events and privacy")
    }
}
