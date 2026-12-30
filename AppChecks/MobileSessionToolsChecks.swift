import AVFoundation
import CoreVideo
import Foundation
import os
import QuietDeskCore

@main
struct MobileSessionToolsChecks {
    struct Failure: Error { let detail: String }

    static func check(_ passed: @autoclosure () throws -> Bool, _ detail: String) throws {
        guard try passed() else { throw Failure(detail: detail) }
    }

    @MainActor
    static func main() async throws {
        try await checkPickedFiles()
        if CommandLine.arguments.contains("--files-only") { return }
        let tools = ViewerSessionTools()
        let viewer = AppleSessionExtensions()
        var outbound: [Message] = []
        tools.register(in: viewer, send: { outbound.append($0) }, permissionsChanged: { _ in })

        let legacy = AppleSessionExtensions()
        ViewerSessionTools().register(in: legacy, send: { _ in }, permissionsChanged: { _ in })
        try check(legacy.beginViewer(hostAdvertised: false) == nil, "Legacy hosts must never receive an offer")
        let supported: Set<SessionCapability> = [.sessionPermissions, .textChat, .systemSummary, .recordingConsent]
        var host = SessionCapabilities.host(local: supported)
        guard let offer = viewer.beginViewer(hostAdvertised: true), let reply = try host.receive(offer.payload) else {
            throw Failure(detail: "Missing offer exchange")
        }
        func receive(_ message: Message) throws {
            try check(viewer.receive(message, reply: { _ in }), "A mobile extension message fell through")
        }
        try receive(reply)

        let binding = SessionPermissionBinding(actorID: "synthetic-viewer", targetID: "synthetic-host")
        let gate = SessionPermissionGate(binding: binding, permissions: [.view, .chat, .systemSummary])
        func publishPermissions() throws {
            guard let packet = try gate.snapshot.message(using: host) else { throw Failure(detail: "Missing snapshot") }
            try receive(packet)
        }
        try publishPermissions()
        try check(tools.hasChat && tools.hasSummary && tools.allows(.chat), "Snapshot did not enable granted tools")
        guard var hostChat = SessionChat(sessionID: binding.sessionID, capabilities: host) else {
            throw Failure(detail: "No host chat")
        }

        try tools.setChatConsent(true)
        try check(try hostChat.receive(outbound.removeFirst()) == .peerConsent(true), "Host did not receive consent")
        do {
            try tools.sendChat("requires both sides")
            throw Failure(detail: "Message sent with one-sided consent")
        } catch is DeskError {}
        try receive(hostChat.setConsent(true))
        try tools.sendChat("from iOS")
        try check(try hostChat.receive(outbound.removeFirst()) == .text("from iOS"), "Host did not receive iOS text")
        guard let answer = try hostChat.send("from host") else { throw Failure(detail: "Host could not send") }
        try receive(answer)
        try check(tools.transcript.map(\.text) == ["from iOS", "from host"], "Both directions must render")

        try tools.requestSummary()
        let request = try SessionSystemSummaryRequest.receive(outbound.removeFirst(), sessionID: binding.sessionID, using: host)
        try receive(request.reply(.available(.init(osVersion: "Synthetic OS", logicalProcessors: 2))))
        try check(tools.summary == .available(.init(osVersion: "Synthetic OS", logicalProcessors: 2)), "Missing real reply")
        try tools.requestSummary()
        let outstanding = try SessionSystemSummaryRequest.receive(outbound.removeFirst(), sessionID: binding.sessionID, using: host)
        gate.replace([.view])
        try publishPermissions()
        try check(try hostChat.receive(outbound.removeFirst()) == .peerConsent(false), "Revocation did not withdraw local consent")
        try receive(outstanding.reply(.available(.init(osVersion: "Stale reply"))))
        try check(tools.transcript.isEmpty && tools.summary == nil && !tools.summaryPending, "Revoked content or request survived")
        viewer.end()
        try check(tools.snapshot == nil && !tools.hasChat && !tools.hasSummary, "Disconnect retained negotiated session state")
        try checkQualityAttribution()
        try await checkRecording()
        print("Mobile session tools: legacy, snapshot, two-way consent, text, summary, withdrawal and teardown passed")
    }

    private struct FileObservation {
        var offer: ClipboardFileOffer?
        var received: [URL] = []
        var messages: [MessageKind] = []
        var completion: Bool?
    }

    private static func checkPickedFiles() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let source = root.appendingPathComponent("相册原图.HEIC")
        let original = Data("synthetic image file, not PNG".utf8)
        try original.write(to: source)
        do {
            _ = try MobileOutgoingFiles(copying: [source, root.appendingPathComponent("missing")], temporaryDirectory: root)
            throw Failure(detail: "Partial selection silently sent fewer files")
        } catch is CocoaError {}
        do {
            _ = try await Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try MobileOutgoingFiles(copying: [source], temporaryDirectory: root)
            }.value
            throw Failure(detail: "Cancelled photo selection kept a staged file")
        } catch is CancellationError {}
        try check(try manager.contentsOfDirectory(atPath: root.path) == [source.lastPathComponent], "Cancelled or failed import leaked files")

        let folder = root.appendingPathComponent("Album")
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        try original.write(to: folder.appendingPathComponent("one"))
        try original.write(to: folder.appendingPathComponent(".two"))
        try manager.createDirectory(at: folder.appendingPathComponent("empty"), withIntermediateDirectories: false)
        let tree = try MobileOutgoingFiles(copying: [folder, source], temporaryDirectory: root)
        try check(tree.bytes == UInt64(original.count * 3), "Staged size omitted nested, hidden or multiple files")
        try manager.createSymbolicLink(at: folder.appendingPathComponent("link"), withDestinationURL: source)
        try check((try? MobileOutgoingFiles(copying: [folder], temporaryDirectory: root)) == nil, "Staged a symbolic link")
        let blocked = OSAllocatedUnfairLock(initialState: FileObservation())
        let checked = MobileClipboardCoordinator(baseDirectory: root.appendingPathComponent("check")) { message in
            blocked.withLock { $0.messages.append(message.kind) }
        }
        defer { checked.stop() }
        try Data("Size changed after confirmation".utf8).write(to: tree.urls[1])
        checked.sendFiles(tree, permits: { _ in true }) { accepted in blocked.withLock { $0.completion = accepted } }
        let cutoff = ContinuousClock.now + .seconds(3)
        while blocked.withLock({ $0.completion == nil }) && ContinuousClock.now < cutoff {
            try await Task.sleep(for: .milliseconds(10))
        }
        try check(blocked.withLock { $0.completion == false && $0.messages.isEmpty }, "Stale size disclosed a manifest")

        func exercise(_ permissions: SessionPermission, accept: Bool?) async throws {
            let observation = OSAllocatedUnfairLock(initialState: FileObservation())
            let storage = root.appendingPathComponent(UUID().uuidString)
            try manager.createDirectory(at: storage, withIntermediateDirectories: true)
            let receiver = ClipboardTransfer(storage: storage, requireFileApproval: true, allowsChunkWindow: true,
                                             allowsDecoupledFileTransfer: true, allowsOnDemandClipboard: true)
            let sender = MobileClipboardCoordinator(baseDirectory: root.appendingPathComponent("sender")) { message in
                observation.withLock { $0.messages.append(message.kind) }
                receiver.receive(message)
            }
            defer { sender.stop(); receiver.stop() }
            receiver.onSend = { [weak sender] message in _ = sender?.receive(message) }
            receiver.onFileOffer = { offer in observation.withLock { $0.offer = offer } }
            receiver.onExplicitFilesReceived = { urls in observation.withLock { $0.received = urls } }
            let staged: URL
            do {
                let selected = try MobileOutgoingFiles(copying: [source], temporaryDirectory: root)
                staged = selected.urls[0]
                sender.sendFiles(selected, permits: permissions.contains) { success in
                    observation.withLock { $0.completion = success }
                }
            }
            let deadline = ContinuousClock.now + .seconds(4)
            if permissions.contains(.filesToHost) {
                while observation.withLock({ $0.offer == nil }), ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
                guard let offer = observation.withLock({ $0.offer }) else { throw Failure(detail: "No explicit file offer") }
                try check(offer.isExplicitDrop && offer.names == [source.lastPathComponent] && offer.bytes == original.count,
                          "Photo was not offered under its original name and size")
                try check(try Data(contentsOf: staged) == original, "Photo disappeared or changed before confirmation")
                if let accept { receiver.respondToFileOffer(id: offer.id, accept: accept) } else { sender.stop() }
            }
            while observation.withLock({ $0.completion == nil }) || manager.fileExists(atPath: staged.deletingLastPathComponent().path) {
                guard ContinuousClock.now < deadline else { throw Failure(detail: "File transfer did not finish or leaked staging") }
                try await Task.sleep(for: .milliseconds(10))
            }
            let state = observation.withLock { $0 }
            let expected = permissions.contains(.filesToHost) && accept == true
            try check(state.completion == expected && state.received.count == (expected ? 1 : 0), "Incorrect file permission or completion")
            try check(!state.messages.contains(.clipboardManifest) && !state.messages.contains(.clipboard), "Photo touched the clipboard lane")
            if !permissions.contains(.filesToHost) { try check(state.messages.isEmpty, "Clipboard-only permission sent a file") }
            if let received = state.received.first {
                try check(received.lastPathComponent == source.lastPathComponent, "Photo name changed")
                try check(try Data(contentsOf: received) == original, "Photo contents changed")
            }
            try check(try Data(contentsOf: source) == original, "Staging cleanup touched the original")
        }
        try await exercise(.filesToHost, accept: true)
        try await exercise(.clipboardToHost, accept: true)
        try await exercise([.filesToHost, .clipboardToHost], accept: true)
        try await exercise(.filesToHost, accept: false)
        try await exercise(.filesToHost, accept: nil)
        print("Mobile file selection: permissions, original bytes/name, cancellation, rejection, disconnect and cleanup passed")
    }

    @MainActor
    private static func checkQualityAttribution() throws {
        let viewer = AppleSessionExtensions()
        var host = SessionCapabilities.host(local: [.qualityPreset])
        guard let offer = viewer.beginViewer(hostAdvertised: true, outbound: [.qualityPreset]),
              let reply = try host.receive(offer.payload) else { throw Failure(detail: "Missing quality offer") }
        _ = try viewer.receive(reply, reply: { _ in })
        guard let negotiated = viewer.capabilities else { throw Failure(detail: "Missing viewer agreement") }
        let settings = StreamSettings(longestEdge: 1920, framesPerSecond: 30, megabits: 8)
        var request = StreamSettingsRequest(settings: settings)
        request.setPresetID("mobile.bitrate.8m", using: negotiated)
        let packet = try Wire.json(.streamSettingsRequest, request)
        let decoded = try Wire.readJSON(StreamSettingsRequest.self, packet.payload)
        try check(decoded.settings == settings, "Tag changed the requested picture settings")
        try check(decoded.negotiatedPresetID(using: host) == "mobile.bitrate.8m", "Negotiated host lost the preset tag")
        request.setPresetID("mobile.bitrate.8m", using: .viewer(hostAdvertised: false))
        let legacy = try Wire.json(.streamSettingsRequest, request)
        try check(try Wire.readJSON(StreamSettingsRequest.self, legacy.payload).negotiatedPresetID(using: host) == nil,
                  "Legacy host received a preset field")
    }

    @MainActor
    private static func checkRecording() async throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let recordingDirectory = scratch.appendingPathComponent("movies")
        let tools = ViewerSessionTools(recordingDirectory: recordingDirectory)
        let viewer = AppleSessionExtensions()
        var outbound: [Message] = []
        tools.register(in: viewer, send: { outbound.append($0) }, permissionsChanged: { _ in })
        let hostExtensions = AppleSessionExtensions()
        let host = MacHostSessionTools(binding: .init(actorID: "viewer", targetID: "host"))
        var replies: [Message] = []
        host.register(in: hostExtensions) { replies.append($0) }
        host.setPermissions([.view, .recording])
        hostExtensions.beginHost(advertised: true)
        guard let offer = viewer.beginViewer(hostAdvertised: true) else {
            throw Failure(detail: "No recording offer")
        }
        _ = try hostExtensions.receive(offer, reply: { replies.append($0) })
        try host.negotiated()
        func deliverReplies() throws {
            while !replies.isEmpty { _ = try viewer.receive(replies.removeFirst(), reply: { _ in }) }
        }
        func deliverRequests() throws {
            while !outbound.isEmpty { _ = try hostExtensions.receive(outbound.removeFirst(), reply: { _ in }) }
        }
        try deliverReplies()
        defer { hostExtensions.end() }
        let packets = try await makeRecordingFrames()
        func startRequest() throws -> RecordingTicket {
            try tools.requestRecording()
            try deliverRequests()
            guard case .requested(let ticket) = host.recordingNotice else {
                throw Failure(detail: "Host did not receive a video recording request")
            }
            return ticket
        }
        func decide(_ allow: Bool, ticket: RecordingTicket) throws {
            try host.decideRecording(ticket, allow: allow)
            try deliverReplies()
        }

        let refused = try startRequest()
        tools.record(packets[0], receivedAt: SessionClock.uptime)
        try check(!FileManager.default.fileExists(atPath: recordingDirectory.path), "Pending consent created a file")
        try decide(false, ticket: refused)
        tools.record(packets[0], receivedAt: SessionClock.uptime)
        try check(!FileManager.default.fileExists(atPath: recordingDirectory.path), "Refused consent wrote a file")

        let approved = try startRequest()
        try host.decideRecording(refused, allow: true)
        try check(host.recordingNotice == .requested(approved) && replies.isEmpty, "Stale approval touched a new request")
        let oldFrameTime = SessionClock.uptime
        try await Task.sleep(for: .milliseconds(5))
        try decide(true, ticket: approved)
        tools.record(packets[0], receivedAt: oldFrameTime)
        try check(!FileManager.default.fileExists(atPath: recordingDirectory.path), "Pre-consent frame entered a new recording")
        let base = SessionClock.uptime
        for (index, packet) in packets.enumerated() {
            tools.record(packet, frameID: UInt64(index + 1), receivedAt: base + Double(index) / 30)
            try await Task.sleep(for: .milliseconds(12))
        }
        try check(tools.recordingState == .recording(.h264), "Valid video encoded no samples")
        // The next encoded format closes the old movie before any new-format samples are written.
        let nextCodec: VideoCodec = VideoEncoder.hardwareHEVCAvailable ? .hevc : .h264
        let changed = try await makeRecordingFrames(width: 480, height: 320, codec: nextCodec)
        let changedBase = SessionClock.uptime
        tools.record(changed[0], receivedAt: changedBase)
        let formatDeadline = ContinuousClock.now + .seconds(5)
        while tools.recordingURLs.isEmpty, ContinuousClock.now < formatDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try check(tools.recordingState == .recording(nextCodec) && tools.recordingURLs.count == 1,
                  "Format change failed to save the old movie and start the next one on its first keyframe")
        for (index, packet) in changed.enumerated().dropFirst() {
            tools.record(packet, receivedAt: changedBase + Double(index) / 30)
            try await Task.sleep(for: .milliseconds(12))
        }
        host.setPermissions([.view])
        try deliverReplies()
        try check(!tools.recordingState.canStop && !tools.mayRequestRecording, "Permission withdrawal left writes active")
        try deliverRequests()
        try check(host.recordingNotice == nil, "Host retained notice after revoke")
        tools.record(packets[0], receivedAt: base + 1)
        let deadline = ContinuousClock.now + .seconds(5)
        while tools.recordingState == .finalizing, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        try check(tools.recordingURLs.count == 2, "Finalize did not save both segments")
        let changedAsset = AVURLAsset(url: tools.recordingURLs[1])
        guard let changedTrack = try await changedAsset.loadTracks(withMediaType: .video).first else {
            throw Failure(detail: "Changed segment has no video track")
        }
        let actualSize = try await changedTrack.load(.naturalSize)
        try check(actualSize == CGSize(width: 480, height: 320),
                  "Second movie has the wrong resolution")
        let changedReader = try AVAssetReader(asset: changedAsset)
        let changedOutput = AVAssetReaderTrackOutput(track: changedTrack, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        changedReader.add(changedOutput)
        try check(changedReader.startReading() && changedOutput.copyNextSampleBuffer() != nil,
                  "Changed segment could not decode from its first frame")
        changedReader.cancelReading()
        let movie = tools.recordingURLs[0]
        let asset = AVURLAsset(url: movie)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        try check(tracks.count == 1, "Movie has no independent video track")
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        try check(audioTracks.isEmpty, "Video-only recording added audio")
        let reader = try AVAssetReader(asset: asset)
        let track = AVAssetReaderTrackOutput(track: tracks[0], outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        reader.add(track)
        try check(reader.startReading(), "Movie could not start playback decode")
        var count = 0
        while let sample = track.copyNextSampleBuffer() {
            try check(CMSampleBufferGetImageBuffer(sample) != nil, "Decoded sample was missing its image")
            count += 1
        }
        try check(reader.status == .completed && count == packets.count, "Unexpected decoded frame count: \(count)")
        if let output = ProcessInfo.processInfo.environment["QUIETDESK_RWP21_SAMPLE"] {
            try FileManager.default.copyItem(at: movie, to: URL(fileURLWithPath: output))
        }

        try FileManager.default.removeItem(at: recordingDirectory)
        try Data("blocks directory creation".utf8).write(to: recordingDirectory)
        host.setPermissions([.view, .recording])
        try deliverReplies()
        let blocked = try startRequest()
        try decide(true, ticket: blocked)
        tools.record(packets[0], receivedAt: SessionClock.uptime)
        guard case .stopped(let reason) = tools.recordingState else {
            throw Failure(detail: "Storage failure did not stop the recording")
        }
        try check(reason.contains("写入失败"), "Storage failure was reported as an ordinary stop")
        try deliverRequests()
        try check(host.recordingNotice == nil, "Storage failure did not clear host consent")
        viewer.end()
        print("Mobile recording: refused, waiting, stale sample, revoke, decoded \(count) H.264 frames, no audio, resolution/\(nextCodec) segments, storage failure")
    }

    private static func makeRecordingFrames(width: Int = 320, height: Int = 240,
                                            codec: VideoCodec = .h264) async throws -> [VideoPacket] {
        let count = 8
        let settings = StreamSettings(longestEdge: 1280, framesPerSecond: 30, megabits: 4)
        let encoder = try VideoEncoder(width: width, height: height, settings: settings, codec: codec)
        defer { encoder.stop() }
        return try await withCheckedThrowingContinuation { continuation in
            let collector = RecordingFrameCollector(remaining: count, continuation: continuation)
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
                collector.receive(.failure(Failure(detail: "Timed out encoding synthetic frames")))
            }
            encoder.onOutput = { collector.receive($0) }
            do {
                for index in 0..<count {
                    var storage: CVPixelBuffer?
                    let status = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
                                                    [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &storage)
                    guard status == kCVReturnSuccess, let pixelBuffer = storage else {
                        throw Failure(detail: "Fixture pixel buffer allocation failed")
                    }
                    CVPixelBufferLockBaseAddress(pixelBuffer, [])
                    if let bytes = CVPixelBufferGetBaseAddress(pixelBuffer) {
                        memset(bytes, Int32(index * 23), CVPixelBufferGetBytesPerRow(pixelBuffer) * height)
                    }
                    CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
                    try encoder.encode(pixelBuffer, time: CMTime(value: Int64(index), timescale: 30),
                                       sequence: UInt32(index + 1), forceKeyFrame: index == 0)
                }
                encoder.stop()
            } catch {
                collector.receive(.failure(error))
            }
        }
    }

    private final class RecordingFrameCollector: @unchecked Sendable {
        private let lock = NSLock()
        private let target: Int
        private var packets: [VideoPacket] = []
        private var continuation: CheckedContinuation<[VideoPacket], Error>?

        init(remaining: Int, continuation: CheckedContinuation<[VideoPacket], Error>) {
            target = remaining
            self.continuation = continuation
        }

        func receive(_ result: Result<VideoPacket, Error>) {
            lock.withLock {
                guard let continuation else { return }
                switch result {
                case .success(let packet):
                    packets.append(packet)
                    guard packets.count == target else { return }
                    self.continuation = nil
                    continuation.resume(returning: packets.sorted { $0.sequence < $1.sequence })
                case .failure(let failure):
                    self.continuation = nil
                    continuation.resume(throwing: failure)
                }
            }
        }
    }

}
