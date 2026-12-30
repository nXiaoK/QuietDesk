import CoreMedia
import Foundation
import Network
import os
@testable import QuietDeskCore

private enum CheckError: Error { case missingFrame, timedOut, invalidExport }

@main
struct DiagnosticExportChecks {
    static func main() throws {
        let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let inconsistent = OSAllocatedUnfairLock(initialState: false)
        DispatchQueue.concurrentPerform(iterations: 200) { index in
            let platform: DiagnosticExport.Platform = index.isMultiple(of: 2) ? .macOS : .iOS
            let session = DiagnosticExportRecorder.begin(platform: platform, environment: .loopback)
            session.update { $0.width = index; $0.height = index + 1 }
            let report = DiagnosticExportRecorder.snapshot(platform: platform)
            if report.platform != platform || report.height != report.width.map({ $0 + 1 }) {
                inconsistent.withLock { $0 = true }
            }
        }
        guard !inconsistent.withLock({ $0 }) else { throw CheckError.invalidExport }
        for platform in [DiagnosticExport.Platform.macOS, .iOS] {
            let session = DiagnosticExportRecorder.begin(platform: platform, environment: .loopback)
            session.connected(hello: Hello(name: "Test", width: 640, height: 480, settings: StreamSettings(), canControl: false))
            let desktop = DiagnosticExportRecorder.snapshot(platform: platform)
            guard desktop.width == 640, desktop.height == 480 else { throw CheckError.invalidExport }
            session.connected(hello: .applicationPicker(name: "Test", settings: StreamSettings(), canControl: true, deviceID: nil))
            let picker = DiagnosticExportRecorder.snapshot(platform: platform)
            guard picker.state == .connected, picker.width == nil, picker.height == nil else { throw CheckError.invalidExport }
        }
        let syntheticWindow = PerformanceSummary(metric: .decode, unit: .microseconds,
                                                 count: 1, minimum: 1, maximum: 1, mean: 1, p95UpperBound: 1,
                                                 worstIdentifier: 987654321, windowMilliseconds: 5)
        var projection = DiagnosticExport(platform: .macOS)
        projection.stages = [.init(syntheticWindow)]
        let stage = String(decoding: try projection.json(), as: UTF8.self)
        guard stage.contains("\"decode\""), !stage.contains("987654321"),
              !stage.contains("worstIdentifier") else { throw CheckError.invalidExport }
        let oldRoute = try JSONDecoder().decode(DiagnosticRoute.self, from: Data(#"{"control":"relay","media":"relayTCP"}"#.utf8))
        guard oldRoute.selectionReason == nil else { throw CheckError.invalidExport }
        let recorder = DiagnosticExportRecorder.begin(platform: .macOS)
        recorder.route(DiagnosticRoute(control: .relay, media: .relayTCP, node: "tls://[2001:db8:face::5]:7443",
                                      selectionReason: .relayCapacityFallback))
        let export = DiagnosticExportRecorder.snapshot(platform: .macOS)
        try verify(export, expected: ["state", "controlRoute", "mediaRoute", "routeSelectionReason"])
        guard export.routeSelectionReason == .relayCapacityFallback else { throw CheckError.invalidExport }
        recorder.route(DiagnosticRoute(control: .relay, media: .relayTCP, node: "FAKE_DEVICE_NAME_74"))
        try verify(DiagnosticExportRecorder.snapshot(platform: .macOS), expected: ["state", "controlRoute", "mediaRoute"])
        recorder.route(DiagnosticRoute(control: .direct, media: .directTCP))
        let reconnected = DiagnosticExportRecorder.snapshot(platform: .macOS)
        try verify(reconnected, expected: ["state", "controlRoute", "mediaRoute"])
        let sessionID = UUID()
        let connection = MediaPathDiagnostic.connectionID(for: sessionID)
        let agent = try RelayPeerAgent(side: 0, leaseID: Data(repeating: 5, count: 16),
                                       secret: Data(repeating: 6, count: 32), mode: .automatic)
        _ = agent.updateCandidates([RelayCandidate(kind: .srflx, address: "192.0.2.89", port: 41234)], now: 0)
        _ = agent.tick(now: 6)
        guard let probe = agent.lastProbeSummary else { throw CheckError.invalidExport }
        for index in 1...20 {
            recorder.recordPeerProbe(probe)
            recorder.recordMediaPath(.init(connectionID: connection, phase: .requested, epoch: UInt32(index), path: .tcp,
                relayedUDP: false, directPeer: false, samePath: false, cause: .policy(.noPong), failure: nil,
                retryMilliseconds: 5000, retryAttempt: 1, pongAge: 1015, videoAge: 1008, decodeAge: 1007, feedbackAge: nil,
                repairAge: nil, expiredAge: nil, incompleteRepair: false, settledFragments: 8, lostFragments: 1, lossPermille: nil))
        }
        let bounded = DiagnosticExportRecorder.snapshot(platform: .macOS)
        let text = String(decoding: try bounded.json(), as: UTF8.self).lowercased()
        guard bounded.mediaTransitions?.count == 12, bounded.peerObservations?.count == 6,
              bounded.mediaTransitions?.first?.epoch == 9, bounded.mediaTransitions?.last?.cause == 14,
              bounded.peerObservations?.last?.reason == RelayPeerProbeReason.noReply.rawValue,
              !text.contains(sessionID.uuidString.lowercased()), !text.contains("192.0.2.89"), !text.contains("port\""),
              !text.contains("devicename"), !text.contains("sessionid"), text.utf8.count < 12_288 else { throw CheckError.invalidExport }
        let packet = try makePacket()
        let key = try PairingKey.generate()
        var measured = 0
        var failures: [Int] = []
        for attempt in 1...20 {
            guard let report = try? measure(packet: packet, key: key, closeOnAccept: false),
                  let time = report.firstFrameMilliseconds else {
                print("\(attempt),")
                failures.append(attempt)
                continue
            }
            measured += 1
            print("\(attempt),\(time)")
            if measured == 1 {
                try verify(report, expected: ["state", "firstFrameMilliseconds", "connectedMilliseconds", "codec", "width", "height", "controlRoute", "mediaRoute", "canControl", "liveSettings", "remoteAudio"])
                try report.json().write(to: output.appendingPathComponent("normal-loopback.json"), options: .atomic)
            }
        }
        let failed = try measure(packet: packet, key: key, closeOnAccept: true)
        guard failed.firstFrameMilliseconds == nil, failed.connectedMilliseconds == nil,
              failed.failure == .connectionFailed else { throw CheckError.invalidExport }
        try verify(failed, expected: ["state", "failure"])
        try failed.json().write(to: output.appendingPathComponent("failed-loopback.json"), options: .atomic)
        guard failures.isEmpty else { throw CheckError.missingFrame }
    }

    private static func verify(_ report: DiagnosticExport, expected: Set<String>) throws {
        let data = try report.json()
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let metadata: Set<String> = ["schemaVersion", "platform", "environment", "gpuUtilization", "stages"]
        let removed = ["FAKE_PAIRING_KEY_7K", "2001:db8:face::5", "FAKE_DEVICE_NAME_74",
                       "/private/FAKE_FILE_PATH/example.txt", "FAKE_CLIPBOARD_MARKER_39", "987654321"]
        let text = String(decoding: data, as: UTF8.self)
        let stageKeys: Set<String> = ["count", "mean", "metric", "p95UpperBound", "unit", "windowMilliseconds"]
        guard let object, Set(object.keys) == metadata.union(expected), object["gpuUtilization"] as? String == "unknown",
              let stages = object["stages"] as? [[String: Any]], stages.allSatisfy({ Set($0.keys) == stageKeys }),
              data.count < 4096, !removed.contains(where: text.contains) else { throw CheckError.invalidExport }
    }

    private static func makePacket() throws -> VideoPacket {
        let configured = StreamSettings(longestEdge: 1280, framesPerSecond: 30, megabits: 5)
        let encoder = try VideoEncoder(width: 320, height: 240, settings: configured, codec: .h264)
        defer { encoder.stop() }
        let ready = DispatchSemaphore(value: 0)
        var packet: Result<VideoPacket, Error>?
        encoder.onOutput = { packet = $0; ready.signal() }
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 320, 240, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        guard let buffer else { throw CheckError.missingFrame }
        CVPixelBufferLockBaseAddress(buffer, [])
        if let bytes = CVPixelBufferGetBaseAddress(buffer) {
            memset(bytes, 64, CVPixelBufferGetBytesPerRow(buffer) * 240)
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        try encoder.encode(buffer, time: .zero, sequence: 1, forceKeyFrame: true)
        encoder.stop()
        guard ready.wait(timeout: .now() + 5) == .success, let packet else { throw CheckError.timedOut }
        return try packet.get()
    }

    private static func measure(packet: VideoPacket, key: PairingKey, closeOnAccept: Bool) throws -> DiagnosticExport {
        let ready = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        let params = SecureTransport.parameters(key: key)
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: params)
        defer { listener.cancel() }
        let settings = StreamSettings(longestEdge: 1280, framesPerSecond: 30, megabits: 5)
        let hostHello = Hello(name: "FAKE_DEVICE_NAME_74 FAKE_PAIRING_KEY_7K /private/FAKE_FILE_PATH/example.txt FAKE_CLIPBOARD_MARKER_39",
                              width: 320, height: 240, settings: settings, canControl: false, clipboardSync: false)
        let hello = try Wire.json(.hello, hostHello)
        let video = try Message(.video, packet.encode())
        var host: Peer?
        let listenerQueue = DispatchQueue(label: "quietdesk.diagnostics.loopback")
        listener.newConnectionHandler = { connection in
            if closeOnAccept {
                connection.start(queue: listenerQueue)
                connection.cancel()
                return
            }
            let peer = Peer(connection: connection)
            host = peer
            peer.onReady = { [weak peer] in peer?.send(hello); peer?.send(video) }
            peer.start()
        }
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.start(queue: listenerQueue)
        guard ready.wait(timeout: .now() + 5) == .success, let port = listener.port else { throw CheckError.timedOut }
        let recorder = DiagnosticExportRecorder.begin(platform: .macOS, environment: .loopback)
        let route = DiagnosticRoute(control: .direct, media: .directCompatibleTCP,
                                    node: "2001:db8:face::5")
        let diagnostics = PerformanceDiagnostics(enabled: true)
        let viewer = Peer(connection: NWConnection(host: "127.0.0.1", port: port, using: SecureTransport.parameters(key: key)),
                          handshakeTimeout: 4, diagnostics: diagnostics)
        let decoder = VideoDecoder(diagnostics: diagnostics)
        defer { viewer.close(); listenerQueue.sync { host?.close() } }
        viewer.onClose = { _ in
            if closeOnAccept {
                recorder.update { $0.state = .ended; $0.failure = .connectionFailed }
                done.signal()
            }
        }
        viewer.onMessage = { message in
            if message.kind == .hello, let hello = try? Wire.readJSON(Hello.self, message.payload) {
                recorder.connected(hello: hello)
            } else if message.kind == .video, let received = try? VideoPacket.decode(message.payload) {
                decoder.decode(received) { result in
                    if case .success(let image) = result {
                        recorder.firstFrame()
                        recorder.route(route)
                        recorder.update {
                            $0.codec = received.codec
                            $0.width = CVPixelBufferGetWidth(image)
                            $0.height = CVPixelBufferGetHeight(image)
                        }
                    }
                    done.signal()
                }
            }
        }
        viewer.start()
        guard done.wait(timeout: .now() + 6) == .success else { throw CheckError.timedOut }
        for summary in diagnostics.drain() { recorder.record(summary) }
        return DiagnosticExportRecorder.snapshot(platform: .macOS)
    }
}
