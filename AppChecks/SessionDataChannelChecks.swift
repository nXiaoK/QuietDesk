import Foundation
import QuietDeskCore

private struct ChannelCheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

private func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    guard try condition() else { throw ChannelCheckFailure(message) }
}

private final class ChannelBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func read() -> Value { lock.withLock { value } }
    func update(_ body: (inout Value) -> Void) { lock.withLock { body(&value) } }
}

private func onBackground(_ body: @escaping () throws -> Void) throws {
    let done = DispatchSemaphore(value: 0)
    let failure = ChannelBox<Error?>(nil)
    DispatchQueue.global().async {
        do { try body() } catch { failure.update { $0 = error } }
        done.signal()
    }
    try require(done.wait(timeout: .now() + 5) == .success, "Data path waited for the blocked main thread")
    if let error = failure.read() { throw error }
}

private func videoMessage(_ sequence: UInt32, keyFrame: Bool) throws -> Message {
    let packet = VideoPacket(sequence: sequence, sps: keyFrame ? Data([0x67, 1]) : Data(),
                             pps: keyFrame ? Data([0x68]) : Data(), avcc: Data([0, 0, 0, 2, 0x65, 0x88]))
    return Message(.video, try packet.encode())
}

@main
private struct SessionDataChannelChecks {
    static func main() {
        var passed = 0, failed = 0
        func run(_ name: String, _ body: () throws -> Void) {
            do { try body(); passed += 1; print("PASS \(name)") }
            catch { failed += 1; print("FAIL \(name): \(error)") }
        }

        run("Video parsing and decode acknowledgement finish while the main thread is blocked") {
            let sent = ChannelBox<[Message]>([]), decoded = ChannelBox<[UInt32]>([])
            let touchedMain = ChannelBox(false)
            let channel = SessionDataChannel(send: { message in
                sent.update { $0.append(message) }
                if Thread.isMainThread { touchedMain.update { $0 = true } }
            }, onFreshFrame: { _ in })
            channel.configureVideo { packet, complete in
                decoded.update { $0.append(packet.sequence) }
                if Thread.isMainThread { touchedMain.update { $0 = true } }
                complete()
            }
            try onBackground {
                try require(channel.receive(try videoMessage(0xFEED_BEEF, keyFrame: true)), "Video missed the data endpoint")
            }
            let messages = sent.read()
            try require(decoded.read() == [0xFEED_BEEF] && messages.count == 1 && !touchedMain.read(), "Video parsing or ack required main")
            try require(messages[0].kind == .acknowledgement && messages[0].payload.count == 4, "Invalid acknowledgement envelope")
            var reader = ByteReader(messages[0].payload)
            try require(try reader.take() as UInt32 == 0xFEED_BEEF, "Acknowledged the wrong frame")
            let metrics = channel.takeMetrics()
            try require(metrics.frames == 1 && metrics.bytes == 0, "Decoded frame metrics were not recorded")
            try require(channel.invalidate() == nil, "An ordinary connection measured benchmark timing")
        }

        run("Benchmark timing records the first successful decode once across legacy and modern video") {
            for legacyFirst in [true, false] {
                let clock = ChannelBox(1.0), reads = ChannelBox(0)
                let channel = SessionDataChannel(send: { _ in }, firstFrameClock: {
                    reads.update { $0 += 1 }
                    return clock.read()
                }, onFreshFrame: { _ in })
                let pending = ChannelBox<(() -> Void)?>(nil)
                channel.configureVideo { _, complete in pending.update { $0 = complete } }
                try onBackground {
                    _ = try channel.receive(try videoMessage(1, keyFrame: true))
                    guard let complete = pending.read() else { throw ChannelCheckFailure("Missing legacy decoder completion") }
                    try require(reads.read() == 0, "Packet arrival started benchmark timing before decode")
                    clock.update { $0 = 2 }
                    if legacyFirst { complete() } else { channel.recordFrame() }
                    clock.update { $0 = 5 }
                    if legacyFirst { channel.recordFrame() } else { complete() }
                    for _ in 0..<240 { channel.recordFrame() }
                }
                try require(channel.invalidate() == 2 && reads.read() == 1, "Wrong first decode time or repeated timing work")
                try require(!channel.recordFrame() && channel.invalidate() == nil, "A closed channel reused its first-frame time")
            }
        }

        run("A fresh-frame token completes only after a keyframe decode") {
            let fresh = ChannelBox<[UUID]>([]), completions = ChannelBox<[() -> Void]>([])
            let channel = SessionDataChannel(send: { _ in }, onFreshFrame: { token in fresh.update { $0.append(token) } })
            channel.configureVideo { _, complete in completions.update { $0.append(complete) } }
            let token = UUID()
            channel.expectFreshFrame(token)
            try onBackground {
                try require(channel.receive(try videoMessage(1, keyFrame: false)), "Predictive frame was not routed")
                try require(channel.receive(try videoMessage(2, keyFrame: true)), "Keyframe was not routed")
            }
            try require(fresh.read().isEmpty, "Receiving a packet completed the fresh-frame barrier before decode")
            try onBackground { completions.read()[0]() }
            try require(fresh.read().isEmpty, "Predictive frame completed the fresh-frame barrier")
            try onBackground { completions.read()[1]() }
            try require(fresh.read() == [token], "Decoded keyframe failed to complete its token")
            channel.expectFreshFrame(nil)
            try onBackground {
                _ = try channel.receive(try videoMessage(3, keyFrame: true))
                completions.read()[2]()
            }
            try require(fresh.read() == [token], "A cleared token reappeared on another keyframe")
        }

        run("Acknowledgements use the background endpoint and reject every non-four-byte payload") {
            let sequences = ChannelBox<[UInt32]>([]), touchedMain = ChannelBox(false)
            let channel = SessionDataChannel(send: { _ in }, onFreshFrame: { _ in })
            channel.configureAcknowledgement { sequence in
                sequences.update { $0.append(sequence) }
                if Thread.isMainThread { touchedMain.update { $0 = true } }
            }
            try onBackground {
                for count in [0, 1, 2, 3, 5, 8, 256] {
                    do {
                        _ = try channel.receive(Message(.acknowledgement, Data(count: count)))
                    } catch { continue }
                    throw ChannelCheckFailure("Accepted an acknowledgement containing \(count) bytes")
                }
                let storage = Data(repeating: 0, count: 17) + Data([255, 255, 255, 255])
                try require(channel.receive(Message(.acknowledgement, storage.dropFirst(17))), "Valid sliced acknowledgement missed its endpoint")
            }
            try require(sequences.read() == [UInt32.max] && !touchedMain.read(), "Invalid ack reached the endpoint or valid ack required main")
        }

        run("Clipboard streaming messages enter the configured endpoint directly and control messages retain fallback") {
            let received = ChannelBox<[MessageKind]>([]), touchedMain = ChannelBox(false)
            let channel = SessionDataChannel(send: { _ in }, onFreshFrame: { _ in })
            channel.configureClipboard { message in
                received.update { $0.append(message.kind) }
                if Thread.isMainThread { touchedMain.update { $0 = true } }
            }
            let kinds: [MessageKind] = [
                .clipboardManifest, .clipboardPull,
                .clipboardBegin, .clipboardEntry, .clipboardChunk, .clipboardEnd, .clipboardReceipt, .clipboardCancel
            ]
            try onBackground {
                for kind in kinds { try require(channel.receive(Message(kind, Data([1, 2, 3]))), "Clipboard message missed its endpoint") }
                for kind: MessageKind in [.hello, .clipboardSettings, .requestClipboard, .input] {
                    try require(!channel.receive(Message(kind)), "Control message was swallowed by the data endpoint")
                }
                channel.configureClipboard(nil)
                try require(!channel.receive(Message(.clipboardBegin)), "A missing clipboard endpoint swallowed a message")
            }
            try require(received.read() == kinds && !touchedMain.read(), "Clipboard traffic visited main or changed order")
            let empty = SessionDataChannel(send: { _ in }, onFreshFrame: { _ in })
            try require(!empty.receive(try videoMessage(1, keyFrame: true)) && !empty.receive(Message(.acknowledgement)),
                        "Unconfigured data endpoints changed fallback behavior")
        }

        run("Negotiated media routing preserves legacy fallback and invalidation") {
            let routed = ChannelBox<[MessageKind]>([])
            let channel = SessionDataChannel(send: { _ in }, onFreshFrame: { _ in })
            channel.configureMedia { message in
                guard message.kind == .mediaControl else { return false }
                routed.update { $0.append(message.kind) }
                return true
            }
            try onBackground {
                try require(channel.receive(Message(.mediaControl)), "Media negotiation missed its endpoint")
                try require(!channel.receive(Message(.hello)), "Media swallowed a legacy control message")
                channel.invalidate()
                try require(channel.receive(Message(.mediaControl)), "Closed endpoint did not consume a late packet")
            }
            try require(routed.read() == [.mediaControl], "Invalidation allowed late media negotiation")
        }

        run("Reliable data can bind after clipboard creation without changing legacy sends") {
            let legacy = ChannelBox<[MessageKind]>([]), media = ChannelBox<[MessageKind]>([])
            let channel = SessionDataChannel(send: { message in legacy.update { $0.append(message.kind) } }, onFreshFrame: { _ in })
            try onBackground {
                channel.sendReliableData(Message(.clipboardBegin))
                channel.configureReliableData { message in media.update { $0.append(message.kind) } }
                channel.sendReliableData(Message(.clipboardChunk))
                channel.invalidate()
                channel.sendReliableData(Message(.clipboardEnd))
            }
            try require(legacy.read() == [.clipboardBegin] && media.read() == [.clipboardChunk],
                        "Late binding changed the default transport or sent data after invalidation")
        }

        run("Report exactly one first frame even after polling and invalidation") {
            let channel = SessionDataChannel(send: { _ in }, onFreshFrame: { _ in })
            var calls = 0
            channel.recordFrame { calls += 1 }
            _ = channel.takeMetrics()
            channel.recordFrame { calls += 1 }
            channel.invalidate()
            channel.recordFrame { calls += 1 }
            try require(calls == 1, "Duplicate first frame after polling or channel close")
        }

        run("Candidate decode metrics do not complete the fresh-frame token before media commit") {
            let fresh = ChannelBox<[UUID]>([]), sent = ChannelBox<[Message]>([])
            let channel = SessionDataChannel(send: { message in sent.update { $0.append(message) } },
                                             onFreshFrame: { token in fresh.update { $0.append(token) } })
            let token = UUID()
            channel.expectFreshFrame(token)
            channel.recordFrame()
            try require(fresh.read().isEmpty, "Decoded candidate completed the commit barrier")
            let stream = MediaStreamID(sessionID: UUID(), transportEpoch: 1, codecEpoch: 1)
            channel.mediaFrameReceived(MediaFrameHeader(stream: stream, frameID: 1, isIDR: true))
            channel.mediaStreamCommitted(stream)
            try require(fresh.read() == [token] && sent.read().isEmpty, "Media commit sent a duplicate legacy ACK or lost its barrier")
            channel.invalidate()
            channel.mediaStreamCommitted(stream)
            try require(fresh.read() == [token], "Late commit completed a closed barrier")
        }

        run("An older candidate cannot complete a newly requested fresh-frame token") {
            let fresh = ChannelBox<[UUID]>([])
            let channel = SessionDataChannel(send: { _ in }, onFreshFrame: { token in fresh.update { $0.append(token) } })
            let old = MediaStreamID(sessionID: UUID(), transportEpoch: 1, codecEpoch: 1)
            channel.mediaFrameReceived(MediaFrameHeader(stream: old, frameID: 1, isIDR: true))
            let token = UUID()
            channel.expectFreshFrame(token)
            channel.mediaStreamCommitted(old)
            try require(fresh.read().isEmpty, "Old candidate unlocked a later recovery token")
            let next = MediaStreamID(sessionID: old.sessionID, transportEpoch: 2, codecEpoch: 2)
            channel.mediaFrameReceived(MediaFrameHeader(stream: next, frameID: 1, isIDR: true))
            channel.mediaStreamCommitted(next)
            try require(fresh.read() == [token], "New candidate failed to unlock its token")
        }

        run("Managed recovery waits for the first enqueued sample from the new stream") {
            let fresh = ChannelBox<[UUID]>([])
            let channel = SessionDataChannel(send: { _ in }, onFreshFrame: { token in fresh.update { $0.append(token) } })
            let old = MediaStreamID(sessionID: UUID(), transportEpoch: 1, codecEpoch: 1)
            channel.mediaStreamCommitted(old)
            channel.expectFreshFrame(nil, requireEnqueue: true)
            let token = UUID()
            channel.expectFreshFrame(token, requireEnqueue: true)
            channel.configureVideo { _, complete in complete() }
            _ = try channel.receive(videoMessage(11, keyFrame: true))
            channel.mediaFrameReceived(MediaFrameHeader(stream: old, frameID: 12, isIDR: true))
            channel.mediaStreamCommitted(old, enqueued: true)
            try require(fresh.read().isEmpty, "A late pre-lock sample uncovered the desktop")

            let next = MediaStreamID(sessionID: old.sessionID, transportEpoch: 2, codecEpoch: 2)
            channel.mediaFrameReceived(MediaFrameHeader(stream: next, frameID: 1, isIDR: true))
            channel.mediaStreamCommitted(next)
            try require(fresh.read().isEmpty, "Commit uncovered the desktop before the canvas got a sample")
            channel.mediaStreamCommitted(next, enqueued: true)
            channel.mediaStreamCommitted(next, enqueued: true)
            try require(fresh.read() == [token], "The new stream did not uncover the desktop exactly once")
        }

        run("Invalidation fences late decode completions, endpoints and drained session metrics") {
            let sent = ChannelBox<[Message]>([]), fresh = ChannelBox<[UUID]>([])
            let completions = ChannelBox<[() -> Void]>([]), endpointCalls = ChannelBox(0)
            let channel = SessionDataChannel(send: { message in sent.update { $0.append(message) } },
                                             onFreshFrame: { token in fresh.update { $0.append(token) } })
            channel.configureVideo { _, complete in completions.update { $0.append(complete) } }
            channel.configureAcknowledgement { _ in endpointCalls.update { $0 += 1 } }
            channel.configureClipboard { _ in endpointCalls.update { $0 += 1 } }
            channel.expectFreshFrame(UUID())
            try onBackground { _ = try channel.receive(try videoMessage(4, keyFrame: true)) }
            channel.recordBytes(512)
            channel.recordFrame()
            channel.invalidate()
            try onBackground {
                completions.read()[0]()
                for kind: MessageKind in [.video, .acknowledgement, .clipboardChunk, .hello] {
                    try require(channel.receive(Message(kind)), "Invalidated channel did not discard old-session traffic")
                }
                channel.recordBytes(256)
                channel.recordFrame()
            }
            let metrics = channel.takeMetrics()
            try require(sent.read().isEmpty && fresh.read().isEmpty && endpointCalls.read() == 0,
                        "Old session completion sent an ack, released input or reached an endpoint")
            try require(metrics.bytes == 0 && metrics.frames == 0, "Invalidation retained or accepted metrics")
        }

        run("Concurrent byte and frame producers drain each metric exactly once") {
            let channel = SessionDataChannel(send: { _ in }, onFreshFrame: { _ in })
            let drained = ChannelBox((bytes: 0, frames: 0))
            try onBackground {
                DispatchQueue.concurrentPerform(iterations: 8) { _ in
                    for index in 0..<1_000 {
                        channel.recordBytes(17); channel.recordFrame()
                        if index % 113 == 0 {
                            let metrics = channel.takeMetrics()
                            drained.update { $0.bytes += metrics.bytes; $0.frames += metrics.frames }
                        }
                    }
                }
            }
            let first = channel.takeMetrics(), second = channel.takeMetrics()
            try require(drained.read().bytes + first.bytes == 136_000 && drained.read().frames + first.frames == 8_000,
                        "Concurrent metric updates or drains were lost")
            try require(second.bytes == 0 && second.frames == 0, "Metrics were drained more than once")
        }

        run("Diagnostic route boundaries, reconnection and display polling share accurate channel counters") {
            var now: TimeInterval = 0
            let recording = ViewerConnectionDiagnostics(startedAt: Date(), clock: { now })
            let first = SessionDataChannel(send: { _ in }, onFreshFrame: { _ in })
            let node = "tls://relay.example:7443"
            first.recordBytes(16) // hello arrived before the main queue handled readiness
            now = 0.5
            recording.attach(first, relayed: false, node: node)
            try onBackground {
                recording.setVideoPath(.trialUDP(relayed: true), on: first)
                first.recordDiagnosticFragments(settled: 25, lost: 20)
                now = 1
                recording.setVideoPath(.committed(.udp, relayedUDP: true), on: first)
            }
            first.recordBytes(400); first.recordFrame(); first.recordDiagnosticFragments(settled: 100, lost: 4)
            _ = first.takeMetrics()
            now = 2
            recording.setPeerPath(.direct(.srflx))
            first.recordBytes(600); first.recordDiagnosticFragments(settled: 300, lost: 1)
            now = 3
            recording.detach()
            first.invalidate()
            recording.waiting(.reconnecting)
            now = 7
            recording.sample()

            let next = SessionDataChannel(send: { _ in }, onFreshFrame: { _ in })
            now = 8
            recording.attach(next, relayed: true, node: node)
            recording.setVideoPath(.committed(.shared, relayedUDP: false), on: next)
            recording.setVideoPath(.committed(.udp, relayedUDP: true), on: first)
            next.recordBytes(200)
            now = 8.5
            let report = recording.finish(remoteName: "Fixture", reason: "Ended")
            try require(report.routes.first { $0.route.media == .udpTrial }?.quality.loss.lostFragments == 20,
                        "Loss during a UDP trial was discarded or charged to the committed path")
            let relayed = report.routes.first { $0.route.media == .relayUDP }
            let direct = report.routes.first { $0.route.media == .punchedUDP }
            try require(relayed?.route.control == .direct && relayed?.route.node == node && relayed?.quality.bytes == 400
                        && relayed?.quality.loss.lostFragments == 4 && direct?.quality.loss.lostFragments == 1,
                        "Did not partition direct control / relayed video and punched video at the switch")
            try require(report.routes.contains { $0.route.media == .relayCompatibleTCP && $0.quality.loss.mean == nil }
                        && report.totals.bytes == 1216 && report.totals.frames == 1 && report.totals.measuredSeconds == 3,
                        "Lost a partial interval, counted the offline gap or reused a previous channel")
        }

        run("Tailscale video transport measurements preserve the overlay and TCP fallback") {
            var now: TimeInterval = 0
            let recording = ViewerConnectionDiagnostics(clock: { now })
            let channel = SessionDataChannel(send: { _ in }, onFreshFrame: { _ in })
            recording.attach(channel, relayed: false, node: nil, tailnet: true)
            recording.setVideoPath(.committed(.udp, relayedUDP: false), on: channel)
            channel.recordDiagnosticFragments(settled: 100, lost: 3)
            now = 1
            recording.setVideoPath(.committed(.tcp, relayedUDP: false), on: channel)
            now = 4
            let report = recording.finish(remoteName: "Fixture", reason: "Ended")
            let udp = report.routes.first { $0.route.media == .tailnetUDP }
            let candidate = RouteBenchmarkCandidate(kind: .directUDP, address: "tailscale:100.99.0.2", port: 5908)
            let metrics = RouteBenchmarkMetrics.from(report: report, candidate: candidate,
                connectMilliseconds: nil, firstFrameMilliseconds: nil, finalRouteLabel: "Tailscale TCP 视频",
                appliedQualitySummary: "", hostSupportsQualityProbe: false)
            try require(udp?.route.control == .tailnet && udp?.quality.loss.lostFragments == 3 &&
                        metrics.fellBackToTCP && !metrics.punchedDirect,
                        "Overlay transport or physical route was misreported")
        }

        run("Out-of-order cursor datagrams do not overwrite newer queued samples") {
            let channel = SessionDataChannel(send: { _ in }, onFreshFrame: { _ in })
            var delivered: [CursorPosition] = []
            channel.configureCursorPosition { delivered.append($0) }
            let cursorID = UUID()
            let newer = try CursorPosition(cursorID: cursorID, epoch: 2, sequence: 5, insideDisplay: true, x: 0.7, y: 0.8)
            let olderSequence = try CursorPosition(cursorID: cursorID, epoch: 2, sequence: 4, insideDisplay: true, x: 0.1, y: 0.2)
            let olderEpoch = try CursorPosition(cursorID: cursorID, epoch: 1, sequence: 99, insideDisplay: true, x: 0.3, y: 0.4)
            try onBackground {
                try require(channel.receiveCursorPosition(newer), "Newer cursor position should be accepted")
                try require(channel.receiveCursorPosition(olderSequence), "Out-of-order cursor sequence should be coalesced safely")
                try require(channel.receiveCursorPosition(olderEpoch), "Out-of-order cursor epoch should be coalesced safely")
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
            try require(delivered.count == 1 && delivered.first?.epoch == 2 && delivered.first?.sequence == 5,
                        "Expected newer cursor sample (epoch 2, seq 5), got \(delivered)")
        }

        run("Audio packets require negotiated handler and stop immediately on channel invalidation") {
            let unconfigured = SessionDataChannel(send: { _ in }, onFreshFrame: { _ in })
            let samplePacket = try RemoteAudioPacket(epoch: 1, sequence: 1, opusPayload: Data([0xFC, 0x01, 0x02]))
            try require(!(try unconfigured.receive(Message(.audioFrame, samplePacket.encode()))),
                        "Unconfigured channel must reject unsolicited .audioFrame so caller can enforce negotiation")
            try require(!unconfigured.receiveAudioPacket(samplePacket),
                        "Unconfigured channel must ignore direct datagram audio packet")

            let channel = SessionDataChannel(send: { _ in }, onFreshFrame: { _ in })
            let received = ChannelBox<[RemoteAudioPacket]>([])
            channel.configureAudioPacket { pkt in received.update { $0.append(pkt) } }
            try onBackground {
                try require(try channel.receive(Message(.audioFrame, samplePacket.encode())),
                            "Configured channel should accept .audioFrame")
                let second = try RemoteAudioPacket(epoch: 1, sequence: 2, opusPayload: Data([0xFC, 0x03, 0x04]))
                try require(channel.receiveAudioPacket(second),
                            "Configured channel should accept datagram audio packet")
            }
            try require(received.read().map(\.sequence) == [1, 2], "Audio packets were not delivered in order")
            channel.invalidate()
            try require(!channel.receiveAudioPacket(samplePacket), "Invalidated channel delivered late audio packet")
        }

        print("\(passed) passed, \(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }
}
