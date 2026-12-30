import AppKit
import VideoToolbox
import ScreenCaptureKit
@testable import QuietDeskCore

private struct VideoCheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

private func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    guard condition() else { throw VideoCheckFailure(message) }
}

private func cursorSample(_ time: CMTime, width: Int = 64, height: Int = 64) throws -> CMSampleBuffer {
    var pixelBuffer: CVPixelBuffer?
    let created = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &pixelBuffer)
    guard created == kCVReturnSuccess, let pixelBuffer else { throw VideoCheckFailure("Could not create synthetic cursor sample pixels") }
    var format: CMVideoFormatDescription?
    let described = CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixelBuffer, formatDescriptionOut: &format)
    guard described == noErr, let format else { throw VideoCheckFailure("Could not describe synthetic cursor sample") }
    var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time, decodeTimeStamp: .invalid)
    var sample: CMSampleBuffer?
    let status = CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pixelBuffer, formatDescription: format,
                                                         sampleTiming: &timing, sampleBufferOut: &sample)
    guard status == noErr, let sample else { throw VideoCheckFailure("Could not create synthetic cursor sample") }
    return sample
}

// Each row has a reproducible shade, so an offset moves existing pixels and
// exposes new rows without capturing a real display.
private func scrollingPixels(offset: Int, width: Int = 3840, height: Int = 2160,
                             bgra: Bool = false, movingWidth: Int? = nil) throws -> CVPixelBuffer {
    var made: CVPixelBuffer?
    let format = bgra ? kCVPixelFormatType_32BGRA : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    guard CVPixelBufferCreate(nil, width, height, format, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary,
                              &made) == kCVReturnSuccess, let image = made,
          CVPixelBufferLockBaseAddress(image, []) == kCVReturnSuccess else {
        throw VideoCheckFailure("Could not create synthetic scrolling pixels")
    }
    defer { CVPixelBufferUnlockBaseAddress(image, []) }
    let base = (bgra ? CVPixelBufferGetBaseAddress(image) : CVPixelBufferGetBaseAddressOfPlane(image, 0))!
    let pitch = bgra ? CVPixelBufferGetBytesPerRow(image) : CVPixelBufferGetBytesPerRowOfPlane(image, 0)
    if !bgra {
        memset(CVPixelBufferGetBaseAddressOfPlane(image, 1)!, 128, CVPixelBufferGetBytesPerRowOfPlane(image, 1) * height / 2)
    }
    if movingWidth != nil { memset(base, 235, pitch * height) }
    for y in 0..<height {
        let line = UInt32(truncatingIfNeeded: y + offset)
        let shade = 16 + ((line &* 2_654_435_761) >> 24) % 220
        memset(base + y * pitch, Int32(shade), (movingWidth ?? width) * (bgra ? 4 : 1))
    }
    return image
}

private final class EncodedRecoveryPacket: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<VideoPacket, Error>?
    private var timing = VideoEncodeTiming()
    private var callbacks = 0
    private var duration: TimeInterval?
    func begin(encoderID: UUID, sequence: UInt32) {
        _ = lock.withLock { timing.begin(encoderID: encoderID, sequence: sequence, at: SessionClock.now) }
    }
    func set(_ result: Result<VideoPacket, Error>, encoderID: UUID) {
        let callbackAt = SessionClock.now
        lock.withLock {
            self.result = result
            callbacks += 1
            if case .success(let packet) = result {
                duration = timing.complete(encoderID: encoderID, sequence: packet.sequence, at: callbackAt)
            } else { timing.cancel(encoderID: encoderID) }
        }
    }
    func get() -> (result: Result<VideoPacket, Error>?, callbacks: Int, duration: TimeInterval?) {
        lock.withLock { (result, callbacks, duration) }
    }
}

@main
private struct VideoPipelineChecks {
    static func main() async {
        var passed = 0, failed = 0
        func run(_ name: String, _ body: () throws -> Void) {
            do { try body(); passed += 1; print("PASS \(name)") }
            catch { failed += 1; print("FAIL \(name): \(error)") }
        }

        func predictiveFlow(sequence: UInt32 = 0) -> VideoFrameFlow {
            var flow = VideoFrameFlow(sequence: sequence)
            let initial = flow.begin(at: 0)!
            _ = flow.encoded(initial.sequence, at: 0)
            _ = flow.acknowledge(initial.sequence)
            return flow
        }
        func completed(_ frame: VideoFrameFlow.Encoding, dropped: Bool = false, at: TimeInterval = 1) -> VideoFrameFlow.Completion {
            let packet = dropped ? nil : VideoPacket(sequence: frame.sequence, sps: Data(), pps: Data(), avcc: Data([0, 0, 0, 2, 0x41, 0]))
            return .init(sequence: frame.sequence, packet: packet, callbackAt: at, duration: nil, diagnostic: nil)
        }

        let liveRateChange = await Task {
            enum Rejection: Error { case capture, encoder }
            let previous = ScreenStreamer.configuration(width: 64, height: 64, settings: .init(framesPerSecond: 30))
            let requested = ScreenStreamer.configuration(width: 64, height: 64, settings: .init(framesPerSecond: 60))
            let change = ScreenStreamer.CaptureFrameRateChange(previous: previous, requested: requested)
            var captureRate = 30, encoderAttempts = 0, rollbackErrors = 0
            do {
                try await change.apply(updateCapture: { _, reply in DispatchQueue.global().async { reply(Rejection.capture) } },
                    commit: { encoderAttempts += 1 }, rollbackFailed: { _ in rollbackErrors += 1 })
                throw VideoCheckFailure("A rejected capture interval reported success")
            } catch Rejection.capture {}
            try require(encoderAttempts == 0, "Encoder changed before capture acknowledged the new interval")
            do {
                try await change.apply(updateCapture: { configuration, reply in
                        captureRate = Int(configuration.minimumFrameInterval.timescale)
                        reply(nil)
                    },
                    commit: {
                        try require(captureRate == 60, "Encoder ran before capture switched")
                        encoderAttempts += 1
                        throw Rejection.encoder
                    }, rollbackFailed: { _ in rollbackErrors += 1 })
                throw VideoCheckFailure("A rejected encoder update reported success")
            } catch Rejection.encoder {}
            try require(encoderAttempts == 1 && captureRate == 30 && rollbackErrors == 0,
                        "Encoder rejection left capture at the unconfirmed frame rate")
            let cancelled = Task {
                try await change.apply(updateCapture: { configuration, reply in
                    captureRate = Int(configuration.minimumFrameInterval.timescale)
                    if configuration === requested {
                        withUnsafeCurrentTask { $0?.cancel() }
                        DispatchQueue.global().async { reply(nil) }
                    } else { reply(nil) }
                }, commit: { encoderAttempts += 1 }, rollbackFailed: { _ in rollbackErrors += 1 })
            }
            do {
                try await cancelled.value
                throw VideoCheckFailure("Cancelled frame rate change reported success")
            } catch is CancellationError {}
            try require(encoderAttempts == 1 && captureRate == 30 && rollbackErrors == 0,
                        "Cancellation lost the rollback of a late capture acknowledgement")
        }.result
        run("A live frame rate needs capture and encoder confirmation and rolls back on encoder rejection") {
            try liveRateChange.get()
        }

        run("VideoToolbox rate-control drops and empty successful output are nonfatal") {
            for flags: VTEncodeInfoFlags in [[], [.frameDropped]] {
                let packet = try VideoEncoder.output(status: noErr, info: flags, sample: nil, sequence: 4).get()
                try require(packet == nil, "A dropped frame produced an invalid video packet")
            }
        }

        run("A real VideoToolbox error is fatal even if marked dropped") {
            let result = VideoEncoder.output(status: -12915, info: [.frameDropped], sample: nil, sequence: 4)
            guard case .failure = result else { throw VideoCheckFailure("An encoder error was hidden as a normal drop") }
        }

        run("Dropping the first keyframe drains encoding and preserves its replacement") {
            var flow = VideoFrameFlow()
            let first = flow.begin(at: 0)!
            try require(first.forceKeyFrame && !flow.isIdle, "The initial frame was not a forced keyframe")
            try require(flow.dropped(first.sequence) && flow.isIdle, "A drop left the pipeline waiting for an impossible ack")
            let next = flow.begin(at: 1)
            try require(next?.forceKeyFrame == true, "The replacement keyframe was lost after a normal encoder drop")
        }

        run("Three sustained drops request a keyframe and successful output resets the streak") {
            var flow = VideoFrameFlow()
            let first = flow.begin(at: 0)!
            _ = flow.encoded(first.sequence, at: 0)
            _ = flow.acknowledge(first.sequence)
            for index in 1...3 {
                let frame = flow.begin(at: Double(index))!
                try require(!frame.forceKeyFrame, "A keyframe was requested before the drop threshold")
                _ = flow.dropped(frame.sequence)
                try require(flow.forceKeyFrame == (index == 3), "The consecutive drop threshold was not respected")
            }
            let recovery = flow.begin(at: 4)!
            _ = flow.encoded(recovery.sequence, at: 4)
            _ = flow.acknowledge(recovery.sequence)
            let normal = flow.begin(at: 5)!
            _ = flow.dropped(normal.sequence)
            try require(!flow.forceKeyFrame, "A successful output did not reset the drop streak")
        }

        run("Brief VT drops and recent keyframes do not create a repeating IDR cycle") {
            var flow = predictiveFlow()
            let good = flow.begin(at: 2)!
            _ = flow.encoded(good.sequence, at: 2)
            _ = flow.acknowledge(good.sequence)
            for tick in 1...5 {
                let frame = flow.begin(at: 2 + Double(tick) / 30)!
                try require(!frame.forceKeyFrame, "A short rate-control gap forced an IDR")
                _ = flow.dropped(frame.sequence)
            }
            let late = flow.begin(at: 2.25)!
            _ = flow.dropped(late.sequence)
            let automatic = flow.begin(at: 2.3)!
            try require(automatic.forceKeyFrame && automatic.recoveringDrops, "A persistent stall lost its recovery")
            _ = flow.encoded(automatic.sequence, at: 2.31)
            _ = flow.acknowledge(automatic.sequence)
            for tick in 1...30 {
                let frame = flow.begin(at: 2.31 + Double(tick) / 30 + 0.001)!
                try require(!frame.forceKeyFrame, "Forced a second IDR inside the rate window")
                _ = flow.dropped(frame.sequence)
            }
            let retry = flow.begin(at: 3.4)!
            try require(retry.recoveringDrops, "A prolonged stall never retried")
            _ = flow.dropped(retry.sequence)
            try require(!flow.forceKeyFrame, "A dropped speculative IDR retried immediately")
            flow.requestKeyFrame()
            let mandatory = flow.begin(at: 3.41)!
            try require(mandatory.forceKeyFrame && !mandatory.recoveringDrops, "Explicit IDR was throttled")
            _ = flow.dropped(mandatory.sequence)
            try require(flow.forceKeyFrame, "Lost the replacement of a mandatory IDR")
        }

        run("Rejected optional sharpening after a sender drain cannot force the next scroll to start with an IDR") {
            var flow = predictiveFlow()
            for at in [2.0, 2.25, 2.75, 3.75] {
                let pass = flow.begin(at: at, isRefinement: true)!
                try require(!pass.forceKeyFrame && flow.dropped(pass.sequence, oneMbpsScreen: true) && flow.isIdle && !flow.forceKeyFrame,
                            "An optional pass started a replacement keyframe streak")
            }
            for at in [4.0, 4.1, 4.2] {
                let update = flow.begin(at: at)!
                try require(!update.forceKeyFrame && flow.dropped(update.sequence, oneMbpsScreen: true), "A motion drop inherited a still pass")
            }
            try require(flow.begin(at: 4.3)?.recoveringDrops == true, "Three real drops no longer requested a replacement")

            flow = predictiveFlow()
            for at in [2.0, 2.25, 2.75] {
                let diagnostic = flow.begin(at: at, isRefinement: true)!
                _ = flow.dropped(diagnostic.sequence)
            }
            try require(flow.forceKeyFrame, "A non-optional pass lost its existing drop handling")

            // A retained picture may still represent a previously lost change.
            // Preserve its recovery path and the peer's explicit requests.
            flow = predictiveFlow()
            let change = flow.begin(at: 2)!
            _ = flow.dropped(change.sequence, oneMbpsScreen: true)
            for at in [2.25, 2.5] {
                let pass = flow.begin(at: at, isRefinement: true)!
                _ = flow.dropped(pass.sequence, oneMbpsScreen: true)
            }
            try require(flow.begin(at: 2.75)?.recoveringDrops == true, "Lost the repair of a changed picture")

            flow = predictiveFlow()
            let pass = flow.begin(at: 2, isRefinement: true)!
            flow.requestKeyFrame()
            try require(flow.dropped(pass.sequence, oneMbpsScreen: true) && flow.forceKeyFrame, "A still drop consumed an explicit request")
            let mandatory = flow.begin(at: 2.1, isRefinement: true)!
            try require(mandatory.forceKeyFrame && !mandatory.recoveringDrops && flow.dropped(mandatory.sequence, oneMbpsScreen: true)
                        && flow.forceKeyFrame, "A lost required IDR was treated as optional")

            flow = predictiveFlow()
            let pending = flow.begin(at: 2)!
            _ = flow.encoded(pending.sequence, at: 2)
            for at in [2.25, 2.5, 3.0] {
                let pass = flow.begin(at: at, isRefinement: true)!
                _ = flow.dropped(pass.sequence, oneMbpsScreen: true)
            }
            try require(flow.forceKeyFrame && flow.acknowledge(pending.sequence), "An outstanding update was ignored")
        }

        run("A long 1 Mbps sender drain does not spend the live prediction retry interval") {
            for mode in ["live", "explicit", "idle", "normal", "otherRate", "repeated"] {
                var flow = predictiveFlow()
                let previous = flow.begin(at: 2)!
                _ = flow.encoded(previous.sequence, at: 2)
                _ = flow.acknowledge(previous.sequence)
                for at in [3.13, 3.16, 3.19] {
                    let next = flow.begin(at: at)!
                    _ = flow.dropped(next.sequence, lowRateMotion: mode != "normal", oneMbpsScreen: mode != "otherRate")
                }
                if mode == "normal" || mode == "otherRate" {
                    try require(flow.begin(at: 3.20)?.recoveringDrops == true, "Changed recovery outside 1 Mbps motion")
                    continue
                }
                try require(!flow.forceKeyFrame, "The pacing delay counted as a continuous encoder failure")
                if mode == "explicit" {
                    flow.requestKeyFrame()
                    let key = flow.begin(at: 3.20)!
                    try require(key.forceKeyFrame && !key.recoveringDrops, "A required IDR inherited the new grace")
                    continue
                }
                if mode == "repeated" {
                    let good = flow.begin(at: 3.21)!
                    _ = flow.encoded(good.sequence, at: 3.21)
                    _ = flow.acknowledge(good.sequence)
                    for at in [4.00, 4.03, 4.06] {
                        let frame = flow.begin(at: at)!
                        _ = flow.dropped(frame.sequence, lowRateMotion: true, oneMbpsScreen: true)
                    }
                    try require(!flow.forceKeyFrame, "A previous outage survived a successful prediction")
                    continue
                }
                let last = flow.begin(at: 3.31)!
                _ = flow.dropped(last.sequence, lowRateMotion: mode != "idle", oneMbpsScreen: true)
                if mode == "live" {
                    try require(!flow.forceKeyFrame, "A short motion burst displaced a prediction")
                    let overdue = flow.begin(at: 3.34)!
                    _ = flow.dropped(overdue.sequence, lowRateMotion: true, oneMbpsScreen: true)
                }
                try require(flow.begin(at: 3.36)?.recoveringDrops == true, "No fallback after a persistent drop or stop")
            }
        }

        run("Low-rate live drops leave half a second for prediction and still bound automatic recovery") {
            var flow = predictiveFlow()
            let good = flow.begin(at: 2)!
            _ = flow.encoded(good.sequence, at: 2)
            _ = flow.acknowledge(good.sequence)
            for at in [2.03, 2.07, 2.21, 2.32, 2.48, 2.51] {
                let frame = flow.begin(at: at)!
                try require(!frame.forceKeyFrame, "Local rate pressure spent another IDR too soon")
                _ = flow.dropped(frame.sequence, lowRateMotion: true)
            }
            try require(flow.begin(at: 2.54)?.recoveringDrops == true, "An encoder outage never recovered")
        }

        run("Reference refresh reports actual output once and does not race automatic keyframes") {
            for outcome in ["encoded", "dropped", "cancelled"] {
                var flow = predictiveFlow()
                var results = [UInt32?]()
                for at in [2.0, 2.03] {
                    let frame = flow.begin(at: at)!
                    _ = flow.dropped(frame.sequence)
                }
                let refresh = flow.begin(at: 2.07)!
                flow.awaitReferenceOutput { results.append($0) }
                try require(results.isEmpty, "Advertised a reference before VT produced a frame")
                _ = flow.dropped(refresh.sequence &- 1)
                if outcome == "encoded" {
                    _ = flow.encoded(refresh.sequence, at: 2.08)
                    _ = flow.acknowledge(refresh.sequence)
                } else if outcome == "dropped" {
                    _ = flow.dropped(refresh.sequence)
                } else {
                    flow.cancelEncoding()
                }
                flow.cancelEncoding()
                _ = flow.encoded(refresh.sequence, at: 2.09)
                try require(results == [outcome == "encoded" ? refresh.sequence : nil], "Wrong or duplicate refresh result")
                for at in [2.10, 2.20, 2.36, 2.70] {
                    let next = flow.begin(at: at)!
                    try require(!next.forceKeyFrame, "A local IDR raced the pending media repair")
                    _ = flow.dropped(next.sequence)
                }
                flow.requestKeyFrame()
                try require(flow.begin(at: 2.72)?.forceKeyFrame == true, "An explicit request was throttled")
            }
            var empty = predictiveFlow()
            var failed = false
            empty.awaitReferenceOutput { failed = $0 == nil }
            try require(failed, "A blocked submission did not release the media coordinator")
        }

        run("A dropped reference may retain one credit for exactly one low-rate repair") {
            for outcome in ["encoded", "dropped", "cancelled", "recovery"] {
                var flow = predictiveFlow()
                var results = [UInt32?]()
                let first = flow.begin(at: 1)!
                flow.awaitReferenceOutput({ results.append($0) }, retryOnDrop: true)
                _ = flow.complete(.init(sequence: first.sequence, packet: nil, callbackAt: 1.01,
                                        duration: nil, diagnostic: nil))
                let held = flow.takeCompleted()
                try require(held?.0.canRetryReference == true && flow.takeCompleted() == nil
                            && !flow.isIdle && flow.outstanding == 1 && results.isEmpty,
                            "A dropped refresh did not retain its callback and reservation")
                try require(flow.begin(at: 1.02, maximumConcurrentEncodes: 2) == nil
                            && flow.takeReferenceRetry(first.sequence &- 1) == nil,
                            "A live prediction or stale timer raced the repair")
                if outcome == "cancelled" { flow.cancelEncoding() }
                if outcome == "recovery" { flow.prepareMediaRecovery() }
                if let result = flow.takeReferenceRetry(first.sequence) {
                    try require(outcome == "encoded" || outcome == "dropped", "Cancelled refresh restarted")
                    let second = flow.begin(at: 1.05)!
                    try require(!second.forceKeyFrame && results.isEmpty, "Refresh triggered an automatic IDR")
                    flow.awaitReferenceOutput(result)
                    try require(flow.takeReferenceRetry(second.sequence) == nil, "Repeated an LTR retry")
                    if outcome == "encoded" {
                        _ = flow.encoded(second.sequence, at: 1.06)
                        _ = flow.acknowledge(second.sequence)
                    } else {
                        _ = flow.dropped(second.sequence)
                    }
                    try require(results == [outcome == "encoded" ? second.sequence : nil], "Wrong refresh result")
                } else {
                    try require(results == [nil], "Aborted refresh was not released")
                }
                flow.cancelEncoding()
                try require(flow.takeReferenceRetry(first.sequence) == nil && flow.isIdle && results.count == 1,
                            "Stale retry delivered twice or retained a credit")
            }
        }

        run("A successful second reservation clears speculative recovery but not a required IDR") {
            for required in [false, true] {
                var flow = predictiveFlow()
                for i in 1...2 {
                    let frame = flow.begin(at: Double(i))!
                    _ = flow.dropped(frame.sequence)
                }
                let third = flow.begin(at: 3, maximumConcurrentEncodes: 2)!
                let fourth = flow.begin(at: 3.02, maximumConcurrentEncodes: 2)!
                _ = flow.dropped(third.sequence)
                try require(flow.forceKeyFrame, "Missing speculative IDR")
                if required { flow.requestKeyFrame() }
                _ = flow.encoded(fourth.sequence, at: 3.04)
                try require(flow.forceKeyFrame == required, "A later prediction cleared the wrong keyframe request")
            }
        }

        run("An unrelated drop cannot release the active encoder or overwrite a keyframe request") {
            var flow = VideoFrameFlow()
            let first = flow.begin(at: 0)!
            try require(!flow.dropped(first.sequence &+ 1) && flow.encoding.first?.sequence == first.sequence,
                        "A stale drop released another frame")
            flow.requestKeyFrame()
            _ = flow.encoded(first.sequence, at: 1)
            _ = flow.acknowledge(first.sequence)
            try require(flow.begin(at: 2)?.forceKeyFrame == true, "A pending reconfiguration keyframe request was overwritten")
        }

        run("Desktop startup needs a usable frame within one transaction and keeps the HDR and window deadlines") {
            let cases: [(ScreenStreamer.InitialFrame, TimeInterval, String)] = [
                (.desktop, 5, "屏幕采集"), (.hdr, 2, "HDR"), (.window, 10, "所选窗口")
            ]
            for (source, deadline, expected) in cases {
                let waiting = try source.check(received: false, elapsed: deadline - 0.01)
                let ready = try source.check(received: true, elapsed: deadline)
                try require(!waiting && ready, "A missing image passed startup or a retained static image was rejected")
                do {
                    _ = try source.check(received: false, elapsed: deadline)
                    throw VideoCheckFailure("ScreenCaptureKit startup succeeded without an image")
                } catch let error as DeskError {
                    try require(error.localizedDescription.contains(expected), "Missing image reported the wrong capture source")
                }
            }
        }

        run("Failed submissions release encoding and dropped frames cannot trip the watchdog") {
            var flow = VideoFrameFlow()
            let first = flow.begin(at: 0)!
            try require(flow.stalled(at: 91)?.contains("编码") == true, "A stuck encoder escaped the watchdog")
            _ = flow.dropped(first.sequence)
            try require(flow.isIdle && flow.stalled(at: 100) == nil, "A normal drop left a stalled frame")
            _ = flow.begin(at: 100)
            flow.cancelEncoding()
            try require(flow.isIdle && flow.stalled(at: 200) == nil, "A failed submission did not drain its encoder state")
        }

        run("Two encoder reservations still share three total credits and the legacy default remains one") {
            var flow = predictiveFlow()
            let first = flow.begin(at: 1, maximumConcurrentEncodes: 2)!
            let second = flow.begin(at: 2, maximumConcurrentEncodes: 2)!
            try require(flow.encoding.count == 2 && flow.outstanding == 2
                        && flow.begin(at: 3, maximumConcurrentEncodes: 3) == nil,
                        "The encoder window exceeded two reservations")
            _ = flow.encoded(first.sequence, at: 3)
            let third = flow.begin(at: 4, maximumConcurrentEncodes: 2)!
            try require(flow.outstanding == 3 && flow.begin(at: 5, maximumConcurrentEncodes: 2) == nil
                        && !flow.acknowledge(second.sequence), "Encoding bypassed the three-credit limit")
            _ = flow.dropped(second.sequence)
            try require(flow.outstanding == 2 && flow.encoding.first?.sequence == third.sequence
                        && flow.waiting[first.sequence] != nil, "A drop released an unrelated credit")
            _ = flow.acknowledge(first.sequence)
            try require(flow.begin(at: 6) == nil, "The default call allowed overlapping encodes")
            try require(flow.begin(at: 6, maximumConcurrentEncodes: 2) != nil && flow.outstanding == 2,
                        "An ACK did not return exactly its own credit")
        }

        run("Frame credits respect the viewer's receive window when the frame rate changes") {
            for advertised: Int? in [nil, MediaBufferLimits.receiveFrameWindow] {
                let request = try MediaControl.read(MediaControl(.request, receiveFrameWindow: advertised).message().payload)
                let stream = MediaStreamID(sessionID: UUID(), transportEpoch: 1, codecEpoch: 1)
                let limits = MediaBufferLimits(maximumFrames: advertised ?? 3)
                let receiver = try MediaFrameReassembler(stream: stream, limits: limits, clock: { 0 })
                var flow = VideoFrameFlow()
                func submit(atFPS fps: Int) throws -> MediaFrameHeader? {
                    let limit = VideoFrameFlow.maximumOutstandingFrames(for: StreamSettings(framesPerSecond: fps),
                                                                        receiverLimit: request.receiveFrameWindow)
                    guard let frame = flow.begin(at: 0, maximumConcurrentEncodes: 2,
                                                 maximumOutstandingFrames: limit) else { return nil }
                    _ = flow.encoded(frame.sequence, at: 0)
                    let header = MediaFrameHeader(stream: stream, frameID: UInt64(frame.sequence), isIDR: frame.forceKeyFrame)
                    let packet = VideoPacket(sequence: frame.sequence, sps: frame.forceKeyFrame ? Data([0x67]) : Data(),
                        pps: frame.forceKeyFrame ? Data([0x68]) : Data(), avcc: Data([0, 0, 0, 1, frame.forceKeyFrame ? 0x65 : 0x41]))
                    _ = try receiver.receive(MediaFrame(header: header, packet: packet))
                    return header
                }

                guard let initial = try submit(atFPS: 30) else { throw VideoCheckFailure("Initial IDR had no credit") }
                _ = receiver.decoded(initial, success: true)
                _ = flow.acknowledge(UInt32(initial.frameID))
                for _ in 0..<7 { _ = try submit(atFPS: 30) }
                try require(flow.waiting.count == (advertised == nil ? 3 : 4), "Wrong frame window at 30 fps")
                for _ in 0..<7 { _ = try submit(atFPS: 60) }
                try require(flow.waiting.count == (advertised == nil ? 3 : 6) && !receiver.requiresRecovery,
                            "An unacknowledged frame overflowed the viewer's reassembly window")
                let afterReduction = try submit(atFPS: 30)
                try require(afterReduction == nil, "Lowering the frame rate released another credit")
            }
            try require(VideoFrameFlow.maximumOutstandingFrames(for: StreamSettings(framesPerSecond: 120), receiverLimit: 18) == 18,
                        "Dynamic BDP receiver limit above 6 was clamped back to static window")
            try require(VideoFrameFlow.maximumOutstandingFrames(for: StreamSettings(framesPerSecond: 240), receiverLimit: 40)
                        == MediaBufferLimits.maximumDynamicFrameWindow,
                        "Dynamic BDP receiver limit exceeded maximumDynamicFrameWindow")
        }

        run("Out-of-order encoder completions are bounded and delivered in submission order") {
            var flow = predictiveFlow()
            let first = flow.begin(at: 1, maximumConcurrentEncodes: 2)!
            let second = flow.begin(at: 2, maximumConcurrentEncodes: 2)!
            try require(flow.complete(completed(second)) && !flow.complete(completed(second))
                        && flow.takeCompleted() == nil && !flow.encoded(second.sequence, at: 3),
                        "A later or duplicate callback escaped the ordering barrier")
            try require(flow.complete(completed(first)), "The first callback was not retained")
            let a = flow.takeCompleted()!
            try require(a.0.sequence == first.sequence && a.1.packet?.sequence == first.sequence
                        && flow.outstanding == 2, "Taking a completion released its reservation early")
            _ = flow.encoded(first.sequence, at: 3)
            let b = flow.takeCompleted()!
            try require(b.0.sequence == second.sequence && b.1.packet?.sequence == second.sequence,
                        "The buffered output lost submission order")
            _ = flow.encoded(second.sequence, at: 3)
            try require(!flow.complete(completed(first)) && flow.takeCompleted() == nil && flow.waiting.count == 2,
                        "A stale callback was delivered twice")
        }

        run("A dropped head releases the buffered second result without inventing an ACK") {
            var flow = predictiveFlow()
            let first = flow.begin(at: 1, maximumConcurrentEncodes: 2)!
            let second = flow.begin(at: 2, maximumConcurrentEncodes: 2)!
            _ = flow.complete(completed(second))
            _ = flow.complete(completed(first, dropped: true))
            let a = flow.takeCompleted()!
            try require(a.1.packet == nil && flow.dropped(a.0.sequence), "A dropped head could not drain")
            let b = flow.takeCompleted()!
            _ = flow.encoded(b.0.sequence, at: 3)
            try require(!flow.acknowledge(first.sequence) && flow.acknowledge(second.sequence) && flow.isIdle,
                        "A drop consumed the surviving frame's acknowledgement")
        }

        run("Initial, requested and dropped IDRs remain serialized with two encoder slots") {
            var flow = VideoFrameFlow()
            let initial = flow.begin(at: 0, maximumConcurrentEncodes: 2)!
            try require(initial.forceKeyFrame && flow.begin(at: 1, maximumConcurrentEncodes: 2) == nil,
                        "Prediction was submitted before the initial IDR completed")
            _ = flow.encoded(initial.sequence, at: 1)
            _ = flow.acknowledge(initial.sequence)
            let normal = flow.begin(at: 2, maximumConcurrentEncodes: 2)!
            flow.requestKeyFrame()
            try require(flow.begin(at: 3, maximumConcurrentEncodes: 2) == nil,
                        "An explicit IDR overlapped an older encoder reservation")
            _ = flow.encoded(normal.sequence, at: 3)
            let key = flow.begin(at: 4, maximumConcurrentEncodes: 2)!
            try require(key.forceKeyFrame && flow.begin(at: 5, maximumConcurrentEncodes: 2) == nil,
                        "Prediction overtook a requested IDR")
            _ = flow.dropped(key.sequence)
            try require(flow.begin(at: 6, maximumConcurrentEncodes: 2)?.forceKeyFrame == true,
                        "A dropped IDR was replaced with a P frame")
        }

        run("Encoder failure fences both reservations and buffered results until a fresh recovery generation") {
            var flow = predictiveFlow()
            let first = flow.begin(at: 1, maximumConcurrentEncodes: 2)!
            let second = flow.begin(at: 2, maximumConcurrentEncodes: 2)!
            _ = flow.complete(completed(second))
            flow.failEncoding()
            try require(flow.encodingFailed && flow.isIdle && flow.takeCompleted() == nil
                        && !flow.complete(completed(first)) && flow.begin(at: 3, maximumConcurrentEncodes: 2) == nil
                        && flow.stalled(at: 100) == nil, "A fatal generation continued producing output")
            flow.prepareMediaRecovery()
            flow.requestMediaRecoveryFrame()
            let recovery = flow.begin(at: 4, maximumConcurrentEncodes: 2)!
            try require(recovery.forceKeyFrame && flow.begin(at: 5, maximumConcurrentEncodes: 2) == nil
                        && !flow.complete(completed(second)), "Old output revived or recovery produced two frames")
            _ = flow.encoded(recovery.sequence, at: 5)
            _ = flow.acknowledge(recovery.sequence)
            try require(flow.begin(at: 6, maximumConcurrentEncodes: 2) == nil && flow.resumeMediaFrames(),
                        "An ACK crossed the recovery commit barrier")
            try require(flow.begin(at: 7, maximumConcurrentEncodes: 2) != nil
                        && flow.begin(at: 8, maximumConcurrentEncodes: 2) != nil,
                        "A committed replacement could not use its two slots")
        }

        run("Replacing an encoder during a media-held configuration preserves the fresh recovery barrier") {
            for oldStage in 0...2 {
                var flow = predictiveFlow()
                flow.prepareMediaRecovery()
                if oldStage >= 1 { flow.requestMediaRecoveryFrame() }
                if oldStage == 2 {
                    let oldRecovery = flow.begin(at: 1, maximumConcurrentEncodes: 2)!
                    _ = flow.encoded(oldRecovery.sequence, at: 1)
                    _ = flow.acknowledge(oldRecovery.sequence)
                }
                let previousSequence = flow.sequence
                let wasMediaHeld = flow.mediaHold
                flow = VideoFrameFlow(sequence: flow.sequence)
                if wasMediaHeld { flow.prepareMediaRecovery() }
                try require(flow.mediaHold && !flow.mediaRecoveryFrameEncoded && flow.isIdle
                            && flow.sequence == previousSequence
                            && flow.begin(at: 2, maximumConcurrentEncodes: 2) == nil && !flow.resumeMediaFrames(),
                            "Configuration replacement bypassed or inherited an old recovery barrier")
                flow.requestMediaRecoveryFrame()
                let recovery = flow.begin(at: 3, maximumConcurrentEncodes: 2)!
                flow.requestMediaRecoveryFrame()
                try require(recovery.forceKeyFrame && recovery.sequence == previousSequence &+ 1
                            && flow.begin(at: 4, maximumConcurrentEncodes: 2) == nil,
                            "The replacement produced more than one recovery frame")
                _ = flow.encoded(recovery.sequence, at: 4)
                _ = flow.acknowledge(recovery.sequence)
                try require(flow.begin(at: 5, maximumConcurrentEncodes: 2) == nil && flow.resumeMediaFrames(),
                            "A replacement IDR ACK released prediction before media commit")
                try require(flow.begin(at: 6, maximumConcurrentEncodes: 2) != nil
                            && flow.begin(at: 7, maximumConcurrentEncodes: 2) != nil,
                            "Media commit did not restore the replacement's two-frame window")
            }
        }

        run("Pause boundaries and cancellation account for every encoding and buffered completion") {
            var flow = predictiveFlow()
            let first = flow.begin(at: 1, maximumConcurrentEncodes: 2)!
            let second = flow.begin(at: 2, maximumConcurrentEncodes: 2)!
            _ = flow.complete(completed(second))
            try require(!flow.isIdle && flow.stalled(at: 92)?.contains("编码") == true,
                        "A later completion hid the oldest stalled encoder")
            _ = flow.complete(completed(first))
            for _ in 0..<2 {
                let next = flow.takeCompleted()!
                _ = flow.encoded(next.0.sequence, at: 3)
            }
            _ = flow.acknowledge(second.sequence)
            try require(!flow.isIdle, "A pause completed before the oldest ACK")
            _ = flow.acknowledge(first.sequence)
            try require(flow.isIdle, "The full pause boundary could not drain")
            let third = flow.begin(at: 4, maximumConcurrentEncodes: 2)!
            let fourth = flow.begin(at: 5, maximumConcurrentEncodes: 2)!
            _ = flow.complete(completed(fourth))
            flow.cancelEncoding()
            try require(flow.isIdle && flow.takeCompleted() == nil && !flow.complete(completed(third)),
                        "Cancelled reservations retained a queued completion")
        }

        run("Two in-progress encodes preserve wraparound order and ignore duplicate ACKs") {
            var flow = predictiveFlow(sequence: UInt32.max - 2)
            let first = flow.begin(at: 1, maximumConcurrentEncodes: 2)!
            let second = flow.begin(at: 2, maximumConcurrentEncodes: 2)!
            try require(first.sequence == UInt32.max && second.sequence == 0, "Parallel capture identities did not wrap")
            _ = flow.complete(completed(second)); _ = flow.complete(completed(first))
            for expected in [UInt32.max, 0] {
                let next = flow.takeCompleted()!
                try require(next.0.sequence == expected, "Numeric sorting reordered a wrapped output")
                _ = flow.encoded(next.0.sequence, at: 3)
            }
            try require(flow.acknowledge(0) && !flow.acknowledge(0) && flow.waiting[UInt32.max] != nil,
                        "A wrapped or duplicate ACK released another frame")
            _ = flow.acknowledge(UInt32.max)
            try require(flow.isIdle, "Wrapped output did not drain")
        }

        run("Scroll onset defers one imminent pass without spending or starving it") {
            var refinement = StaticFrameRefinement()
            try require(!refinement.deferForScroll(at: 0), "Gesture created a new static pass")
            refinement.encoded(bytes: 1, keyFrame: true, budgetBytes: 100, at: 0)
            try require(!refinement.deferForScroll(at: 0) && !refinement.deferForScroll(at: .infinity),
                        "A distant pass moved")
            try require(refinement.deferForScroll(at: 0.20) && !refinement.isDue(at: 0.26)
                        && refinement.nextPassNumber == 1, "Stale still entered the scroll queue")
            try require(!refinement.deferForScroll(at: 0.34) && refinement.isDue(at: 0.38),
                        "Repeated gesture starts starved static detail")
            refinement.wait()
            try require(!refinement.deferForScroll(at: 0.39), "In-flight pass was rearmed")
            refinement.refined(at: 0.40)
            try require(refinement.deferForScroll(at: 0.60) && refinement.nextPassNumber == 2,
                        "Deferral leaked into the next pass")
            refinement.cancel()
            try require(!refinement.isDue(at: 1) && !refinement.deferForScroll(at: 1), "Canceled pass revived")
        }

        run("A concurrent capture cannot overwrite the identity of an in-progress refinement") {
            var flow = predictiveFlow()
            var refinement = StaticFrameRefinement()
            refinement.encoded(bytes: 1, keyFrame: true, budgetBytes: 100, at: 0)
            let pass = flow.begin(at: 1, maximumConcurrentEncodes: 2, isRefinement: true)!
            let capture = flow.begin(at: 2, maximumConcurrentEncodes: 2)!
            _ = flow.complete(completed(capture, dropped: true))
            _ = flow.complete(completed(pass, dropped: true))
            let first = flow.takeCompleted()!
            try require(first.0.isRefinement, "The new capture overwrote the pass identity")
            _ = flow.dropped(first.0.sequence)
            refinement.dropped(isRefinement: first.0.isRefinement, at: 3)
            let second = flow.takeCompleted()!
            try require(!second.0.isRefinement, "A capture consumed a refinement attempt")
            _ = flow.dropped(second.0.sequence)
            refinement.dropped(isRefinement: second.0.isRefinement, at: 3)
            try require(refinement.remaining == 3 && flow.isIdle, "One pass spent more than one attempt")
            _ = flow.begin(at: 4, maximumConcurrentEncodes: 2)
            try require(flow.begin(at: 5, maximumConcurrentEncodes: 2, isRefinement: true) == nil,
                        "A refinement competed with a busy capture encoder")
        }

        run("Three outstanding frames fill the credit window and encoding also reserves a credit") {
            var flow = VideoFrameFlow()
            var sent: [UInt32] = []
            for index in 0..<3 {
                guard let frame = flow.begin(at: Double(index)) else { throw VideoCheckFailure("The window stopped before three frames") }
                try require(flow.begin(at: Double(index)) == nil, "More than one encoding operation was submitted")
                _ = flow.encoded(frame.sequence, at: Double(index))
                sent.append(frame.sequence)
            }
            try require(flow.waiting.count == 3 && flow.begin(at: 3) == nil, "The window exceeded its three-frame bound")
            _ = flow.acknowledge(sent[1])
            let fourth = flow.begin(at: 4)
            try require(fourth != nil && flow.waiting.count == 2, "A released credit did not allow another frame")
            try require(flow.begin(at: 4) == nil, "An encoding frame was not counted against the window")
            _ = flow.encoded(fourth!.sequence, at: 4)
            try require(flow.waiting.count == 3 && flow.begin(at: 5) == nil, "An encoded replacement overfilled the window")
        }

        run("Reverse sharing waits for each viewer's legacy acknowledgement or media commit") {
            var legacy = VideoFrameFlow(), media = VideoFrameFlow()
            let first = legacy.begin(at: 0)!
            _ = legacy.encoded(first.sequence, at: 0)
            try require(!legacy.acknowledge(first.sequence &+ 1, legacyViewer: true) && !legacy.firstFrameConfirmed,
                        "An unknown legacy ACK unlocked reverse playback")
            try require(legacy.acknowledge(first.sequence, legacyViewer: true) && legacy.firstFrameConfirmed,
                        "A matching legacy ACK did not confirm the first picture")
            let discarded = media.begin(at: 0)!
            _ = media.encoded(discarded.sequence, at: 0)
            try require(media.acknowledge(discarded.sequence) && !media.firstFrameConfirmed,
                        "Locally returned media credit was mistaken for delivery")
            media.prepareMediaRecovery()
            try require(!media.resumeMediaFrames() && !media.firstFrameConfirmed,
                        "An empty transaction unlocked reverse playback")
            media.requestMediaRecoveryFrame()
            let idr = media.begin(at: 1)!
            _ = media.encoded(idr.sequence, at: 1)
            _ = media.acknowledge(idr.sequence)
            try require(![legacy, media].allSatisfy(\.firstFrameConfirmed),
                        "An uncommitted viewer could lose its first picture to reverse playback")
            try require(media.resumeMediaFrames() && [legacy, media].allSatisfy(\.firstFrameConfirmed),
                        "A committed viewer still blocked reverse playback")
        }

        run("Out-of-order and duplicate acknowledgements release only their own credit") {
            var flow = VideoFrameFlow()
            var sent: [UInt32] = []
            for index in 0..<3 {
                let frame = flow.begin(at: Double(index))!
                _ = flow.encoded(frame.sequence, at: Double(index))
                sent.append(frame.sequence)
            }
            try require(!flow.acknowledge(sent[2] &+ 1) && flow.waiting.count == 3, "An unknown ack released a credit")
            try require(flow.acknowledge(sent[2]) && flow.waiting.count == 2, "An out-of-order ack was ignored")
            try require(!flow.acknowledge(sent[2]) && flow.waiting.count == 2, "A duplicate ack released a second credit")
            try require(!flow.isIdle, "A partial acknowledgement drained the frame boundary")
            _ = flow.acknowledge(sent[0])
            try require(!flow.isIdle, "The boundary ignored the remaining older frame")
            _ = flow.acknowledge(sent[1])
            try require(flow.isIdle, "All acknowledged frames did not drain the boundary")
        }

        run("Static refinement measures half a frame using the negotiated fractional video rate") {
            for (rate, fps) in [(195, 10), (390, 15), (780, 30), (1000, 30), (5000, 120)] {
                var settings = StreamSettings(longestEdge: 1280, framesPerSecond: fps, megabits: max(1, rate / 1000))
                if rate < 1000 { settings.relayVideoKbpsV1 = rate }
                let budget = StaticFrameRefinement.frameBudgetBytes(for: settings)
                let half = rate * 125 / min(60, fps) / 2
                var refinement = StaticFrameRefinement()
                refinement.encoded(bytes: half - 1, keyFrame: false, budgetBytes: budget, at: 0)
                try require(refinement.remaining == 0, "Smaller changes earned an extra pass at \(rate) kbps")
                refinement.encoded(bytes: half, keyFrame: false, budgetBytes: budget, at: 1)
                try require(refinement.remaining == 4, "A half-budget delta lost static refinement at \(rate) kbps")
            }
        }

        run("Static refinement spends extra attempts only while below target and improving") {
            var plan = StaticFrameRefinement()
            func start() { plan.encoded(bytes: 100, keyFrame: false, budgetBytes: 100, at: 0) }
            plan.encoded(bytes: 100, keyFrame: true, budgetBytes: 100, at: 0)
            plan.refined(at: 0.25, lumaMSE: 20)
            try require(plan.remaining == 3, "Startup spent an extra motion pass")
            start()
            plan.refined(at: 0.25, lumaMSE: 2)
            try require(plan.remaining == 3, "Already sharp picture earned another pass")
            start()
            plan.refined(at: 0.25, lumaMSE: 20)
            try require(plan.remaining == 4 && plan.dueAt == 0.5, "First soft picture lost its extra attempt")
            plan.refined(at: 0.5, lumaMSE: 19)
            try require(plan.remaining == 3, "A gain below 0.3 dB extended the budget")
            plan.refined(at: 0.75, lumaMSE: 19)
            try require(plan.remaining == 2 && plan.dueAt == 1.25, "A stall did not restore regular timing")
            plan.refined(at: 1.25, lumaMSE: 16)
            try require(plan.remaining == 2 && plan.dueAt == 1.5, "A regular pass could not resume rapid improvement")
            plan.dropped(isRefinement: true, at: 1.5)
            for i in 0..<4 { plan.refined(at: 2 + Double(i), lumaMSE: 14 - Double(i) * 2) }
            try require(plan.remaining == 1, "A drop or an improving pass spent the wrong budget")
            plan.refined(at: 6, lumaMSE: 6)
            try require(plan.dueAt == nil && plan.remaining == 0, "More than six extra passes were allowed")
            start()
            plan.refined(at: 0.25, lumaMSE: 20)
            try require(plan.remaining == 4, "New capture inherited the previous quality or count")
            plan.cancel()
            plan.noteScroll()
            plan.refined(at: 1, lumaMSE: 10)
            try require(plan.remaining == 3, "Cancellation retained motion eligibility")
            start()
            for time in [0.25, 0.5, 1, 2] {
                try require(plan.dueAt == time, "Missing feedback changed the original cadence")
                plan.refined(at: time)
            }
            try require(plan.dueAt == nil, "Missing feedback extended refinement")
        }

        run("A keyframe or a large frame earns four refinement passes once the screen stays still") {
            var refinement = StaticFrameRefinement()
            refinement.encoded(bytes: 10_000, keyFrame: false, budgetBytes: 100_000, at: 0)
            try require(refinement.remaining == 0 && refinement.dueAt == nil && !refinement.isDue(at: 10),
                        "A small change asked for refinement on its own")
            refinement.encoded(bytes: 900_000, keyFrame: true, budgetBytes: 100_000, at: 1)
            try require(refinement.remaining == 4 && !refinement.isDue(at: 1.2) && refinement.isDue(at: 1.25),
                        "A keyframe was not refined a quarter second after the screen went still")
            var time = 1.25
            for (index, gap) in [0.25, 0.5, 1].enumerated() {
                refinement.wait()
                try require(!refinement.isDue(at: time + 5), "A pass handed to the encoder was scheduled again before its output")
                refinement.refined(at: time)
                try require(refinement.remaining == 3 - index && !refinement.isDue(at: time + gap - 0.01)
                            && refinement.isDue(at: time + gap), "Refinement passes did not slow down after each output")
                time += gap
            }
            refinement.wait()
            refinement.refined(at: time)
            try require(refinement.remaining == 0 && refinement.dueAt == nil, "Refinement continued past four passes")
            refinement.encoded(bytes: 50_000, keyFrame: false, budgetBytes: 100_000, at: time + 1)
            try require(refinement.remaining == 4, "A frame using half its budget did not earn new passes")
        }

        run("New frames postpone refinement, small changes keep the passes left and cancellation clears them") {
            var refinement = StaticFrameRefinement()
            refinement.encoded(bytes: 300_000, keyFrame: false, budgetBytes: 100_000, at: 0)
            refinement.wait()
            refinement.refined(at: 0.25)
            try require(refinement.remaining == 3, "The first pass was not counted")
            refinement.wait()
            try require(!refinement.isDue(at: 100), "A captured frame did not postpone the pending pass")
            refinement.encoded(bytes: 2_000, keyFrame: false, budgetBytes: 100_000, at: 0.3)
            try require(refinement.remaining == 3 && !refinement.isDue(at: 0.5) && refinement.isDue(at: 0.55),
                        "A small change reset or dropped the remaining passes instead of waiting for stillness")
            refinement.cancel()
            try require(refinement.remaining == 0 && refinement.dueAt == nil && !refinement.isDue(at: 100),
                        "Cancellation left a refinement pass scheduled")
            refinement.encoded(bytes: 0, keyFrame: true, budgetBytes: 0, at: .nan)
            try require(refinement.remaining == 4 && refinement.dueAt == nil, "An invalid clock reading scheduled a pass")
        }

        run("A missing last capture can retry with no refinement budget and no extra frame credit") {
            var retry = LastCaptureRetry()
            var flow = predictiveFlow()
            var refinement = StaticFrameRefinement()
            let pending = flow.begin(at: 0.1)!
            _ = flow.encoded(pending.sequence, at: 0.1)
            let dropped = flow.begin(at: 0.2, maximumOutstandingFrames: 2)!
            _ = flow.dropped(dropped.sequence)
            refinement.cancel() // The sender brake has cancelled optional sharpening.
            try require(retry.schedule(at: 0.2, isRefinement: false, hasNewerFrame: false)
                        && refinement.dueAt == nil, "No last capture retry under backlog")
            let deadline = retry.dueAt!
            try require(flow.begin(at: deadline, maximumOutstandingFrames: 1) == nil
                        && retry.attempts == 0 && retry.dueAt == deadline,
                        "A retry bypassed the receiver window or spent an attempt without a credit")
            _ = flow.acknowledge(pending.sequence)
            let replay = flow.begin(at: deadline, maximumOutstandingFrames: 1)!
            retry.submitted()
            try require(retry.dueAt == nil && retry.attempts == 1 && !replay.isRefinement,
                        "A last capture retry was treated as sharpening")
        }

        run("Full-chroma motion grace applies only to fresh low-rate SDR HEVC predictions") {
            var retry = LastCaptureRetry()
            var flow = predictiveFlow()
            let live = flow.begin(at: 2)!
            func allowed(_ frame: VideoFrameFlow.Encoding, rate: Int = 2, fps: Int = 30, pixels: Int = 1920 * 1080,
                         codec: VideoCodec = .hevc, chroma: VideoChromaSubsampling = .yuv444, hdr: Bool = false) -> Bool {
                retry.allowsFullChromaGrace(for: frame, settings: .init(framesPerSecond: fps, megabits: rate),
                                            pixels: pixels, codec: codec, chroma: chroma, hdr: hdr)
            }
            try require(allowed(live) && allowed(live, rate: 3) && allowed(live, rate: 4, fps: 60),
                        "Lost full-chroma motion grace at a supported low rate")
            try require(!allowed(live, rate: 1) && !allowed(live, rate: 5) && !allowed(live, fps: 15)
                        && !allowed(live, pixels: 1280 * 720) && !allowed(live, codec: .h264)
                        && !allowed(live, chroma: .yuv420) && !allowed(live, hdr: true),
                        "Motion exception escaped its low-rate full-chroma profile")
            flow.awaitReferenceOutput { _ in }
            try require(!allowed(flow.encoding[0]), "Delayed a media refresh")
            _ = flow.dropped(live.sequence)
            let refinement = flow.begin(at: 3, isRefinement: true)!
            try require(!allowed(refinement), "Optional static pass used live motion grace")
            _ = flow.dropped(refinement.sequence)
            flow.requestKeyFrame()
            let mandatory = flow.begin(at: 3.1)!
            try require(mandatory.forceKeyFrame && !allowed(mandatory), "Explicit recovery treated as a live drop")
            try require(retry.schedule(at: 3.2, isRefinement: false, hasNewerFrame: false, fullChromaMotion: true),
                        "Missing the first retained submission")
            retry.submitted()
            try require(!allowed(live), "Retained capture inherited the live motion deadline")
        }

        run("Live 4:4:4 drops allow the next prediction but still recover a sustained outage") {
            var flow = predictiveFlow()
            let good = flow.begin(at: 2)!
            _ = flow.encoded(good.sequence, at: 2)
            _ = flow.acknowledge(good.sequence)
            let retry = LastCaptureRetry()
            for time in [2.12, 2.16, 2.21, 2.26, 2.49, 2.51] {
                let frame = flow.begin(at: time)!
                let grace = retry.allowsFullChromaGrace(for: frame, settings: .init(framesPerSecond: 30, megabits: 2),
                                                        pixels: 1920 * 1080, codec: .hevc, chroma: .yuv444, hdr: false)
                try require(grace && !frame.forceKeyFrame, "An early IDR displaced a low-rate prediction")
                _ = flow.dropped(frame.sequence, lowRateMotion: grace)
                if time == 2.21 {
                    var paused = flow
                    paused.requestKeyFrame()
                    try require(paused.begin(at: 2.22)?.forceKeyFrame == true, "Delayed a required IDR")
                    var resumed = flow
                    let prediction = resumed.begin(at: 2.23)!
                    _ = resumed.encoded(prediction.sequence, at: 2.25)
                    try require(!prediction.forceKeyFrame && !resumed.forceKeyFrame, "Resumed output still forced an IDR")
                }
            }
            try require(flow.begin(at: 2.55)?.recoveringDrops == true, "Sustained drops never recovered")
        }

        run("A retained 1 Mbps update splits the last prediction wait without moving the IDR fallback") {
            for mandatory in [false, true] {
                var flow = predictiveFlow()
                var retry = LastCaptureRetry()
                var now = 2.0
                let change = flow.begin(at: now)!
                _ = flow.dropped(change.sequence, lowRateMotion: true, oneMbpsScreen: true)
                for (index, offset) in [0.04, 0.11, 0.17, 0.23, 0.68].enumerated() {
                    try require(retry.schedule(at: now, isRefinement: false, hasNewerFrame: false, predictionMbps: 1),
                                "Missing a low-rate retry")
                    now = retry.dueAt!
                    try require(abs(now - 2 - offset) < 0.001 && retry.preferPrediction == (index < 4),
                                "Wrong prediction deadline or priority")
                    if mandatory && index == 2 { flow.requestKeyFrame() }
                    let frame = flow.begin(at: now, deferDropRecovery: retry.preferPrediction)!
                    retry.submitted()
                    if mandatory && index == 2 {
                        try require(frame.forceKeyFrame && !frame.recoveringDrops, "Extra prediction displaced a required IDR")
                        break
                    }
                    try require(retry.allowsMotionGrace == (index < 3) && frame.forceKeyFrame == (index == 4)
                                && frame.recoveringDrops == (index == 4), "Motion grace outlived the last prediction")
                    _ = flow.dropped(frame.sequence, lowRateMotion: retry.allowsMotionGrace, oneMbpsScreen: true)
                }
                if !mandatory {
                    try require(!retry.schedule(at: now, isRefinement: false, hasNewerFrame: false, predictionMbps: 1),
                                "Unbounded 1 Mbps terminal retries")
                }
            }
        }

        run("Live bitrate changes cannot shorten or extend a split terminal wait") {
            for (rate, next) in [(1, 2), (1, nil), (2, 1)] as [(Int, Int?)] {
                var retry = LastCaptureRetry()
                var now = 0.0
                let offsets = rate == 1 ? [0.04, 0.11, 0.17, 0.23, 0.68] : [0.04, 0.11, 0.23, 0.68]
                for (index, offset) in offsets.enumerated() {
                    let budget = index < 3 ? rate : next
                    try require(retry.schedule(at: now, isRefinement: false, hasNewerFrame: false, predictionMbps: budget),
                                "Bitrate change cancelled the final retry")
                    now = retry.dueAt!
                    try require(abs(now - offset) < 0.001 && retry.preferPrediction == (budget != nil && index < offsets.count - 1),
                                "Bitrate change moved a retry or altered the recovery priority")
                    retry.submitted()
                }
                try require(!retry.schedule(at: now, isRefinement: false, hasNewerFrame: false, predictionMbps: next),
                            "Bitrate change extended the retry budget")
            }
        }

        run("Low-rate last captures try small predictions before automatic recovery, never before a required IDR") {
            for mandatory in [false, true] {
                var retry = LastCaptureRetry()
                var flow = predictiveFlow()
                var now = 2.0
                let last = flow.begin(at: now)!
                _ = flow.dropped(last.sequence)
                for (index, delay) in [0.04, 0.07, 0.12, 0.45].enumerated() {
                    try require(retry.schedule(at: now, isRefinement: false, hasNewerFrame: false, predictionMbps: 2)
                                && abs(retry.dueAt! - now - delay) < 0.001, "Wrong low-rate retry deadline")
                    now = retry.dueAt!
                    if mandatory && index == 2 { flow.requestKeyFrame() }
                    let frame = flow.begin(at: now, deferDropRecovery: retry.preferPrediction)!
                    retry.submitted()
                    if mandatory && index == 2 {
                        try require(frame.forceKeyFrame && !frame.recoveringDrops, "Prediction hid a required IDR")
                        break
                    }
                    try require(frame.forceKeyFrame == (index == 3) && frame.recoveringDrops == (index == 3),
                                "Automatic IDR displaced a cheaper prediction or lost its last chance")
                    _ = flow.dropped(frame.sequence)
                }
            }
        }

        run("Interrupted low-rate retries keep live motion predictive and preserve the final IDR fallback") {
            for retries in 1...3 {
                var flow = predictiveFlow()
                var retry = LastCaptureRetry()
                let good = flow.begin(at: 2)!
                _ = flow.encoded(good.sequence, at: 2)
                // Two live drops followed by a short input gap. The first
                // retry lands just past 200 ms, with the last output in flight.
                for at in [2.139, 2.168] {
                    let frame = flow.begin(at: at)!
                    _ = flow.dropped(frame.sequence, lowRateMotion: retry.allowsMotionGrace)
                }
                var now = 2.172
                for _ in 0..<retries {
                    try require(retry.schedule(at: now, isRefinement: false, hasNewerFrame: false, predictionMbps: 2),
                                "Lost the prediction retry")
                    now = retry.dueAt!
                    let frame = flow.begin(at: now, deferDropRecovery: retry.preferPrediction)!
                    retry.submitted()
                    try require(!frame.forceKeyFrame, "Prediction retry spent an IDR")
                    _ = flow.dropped(frame.sequence, lowRateMotion: retry.allowsMotionGrace)
                }
                if retries < 3 {
                    var mandatory = flow
                    mandatory.requestKeyFrame()
                    try require(mandatory.begin(at: now + 0.01)?.forceKeyFrame == true, "Required IDR was delayed")
                    let live = flow.begin(at: now + 0.016)!
                    try require(!live.forceKeyFrame, "A superseded retry forced an IDR on resumed scrolling")
                    _ = flow.dropped(live.sequence, lowRateMotion: true)
                    let expired = flow.begin(at: 2.51)!
                    _ = flow.dropped(expired.sequence, lowRateMotion: true)
                    try require(flow.begin(at: 2.54)?.recoveringDrops == true, "Continuous local drops lost recovery")
                } else {
                    try require(retry.schedule(at: now, isRefinement: false, hasNewerFrame: false, predictionMbps: 2),
                                "Missing last chance after the three predictions")
                    let last = flow.begin(at: retry.dueAt!, deferDropRecovery: retry.preferPrediction)!
                    try require(last.recoveringDrops, "A stopped page lost its final IDR fallback")
                }
            }
        }

        run("A newer capture supersedes retries and a permanently dropping encoder cannot spin") {
            var retry = LastCaptureRetry()
            try require(!retry.schedule(at: 0, isRefinement: true, hasNewerFrame: false)
                        && !retry.schedule(at: 0, isRefinement: false, hasNewerFrame: true)
                        && !retry.schedule(at: .nan, isRefinement: false, hasNewerFrame: false),
                        "Retried a stale or ineligible frame")
            var now = 1.0
            for delay in [0.07, 0.14, 0.25, 0.45] {
                try require(retry.schedule(at: now, isRefinement: false, hasNewerFrame: false)
                            && abs(retry.dueAt! - now - delay) < 0.001
                            && !retry.schedule(at: now, isRefinement: false, hasNewerFrame: false),
                            "Duplicate or incorrectly paced retry")
                now = retry.dueAt!
                retry.submitted()
            }
            try require(!retry.schedule(at: now, isRefinement: false, hasNewerFrame: false)
                        && retry.dueAt == nil && now < 2, "Last frame retries were unbounded")
        }

        run("Full-chroma retries after a sender drain can evenly space early predictions without losing either late fallback") {
            for mode in ["drained", "lateAck", "waiting", "explicit", "resumed", "held", "other"] {
                var flow = predictiveFlow()
                var retry = LastCaptureRetry()
                if mode == "waiting" || mode == "lateAck" {
                    let prior = flow.begin(at: 1)!
                    _ = flow.encoded(prior.sequence, at: 1)
                }
                let change = flow.begin(at: 2)!
                _ = flow.dropped(change.sequence)
                var now = 2.0
                let early = mode != "waiting" && mode != "other"
                let offsets = early ? [0.05, 0.125, 0.185, 0.245, 0.305, 0.365, 0.545, 0.945]
                                    : [0.05, 0.125, 0.225, 0.365, 0.545, 0.945]
                for (i, offset) in offsets.enumerated() {
                    try require(retry.schedule(at: now, isRefinement: false, hasNewerFrame: false,
                                               fullChromaMotion: true, drainedPrediction: mode != "other" && flow.allowsDrainedPrediction),
                                "Exhausted full-chroma retry budget too early")
                    now = retry.dueAt!
                    try require(abs(now - 2 - offset) < 0.00001, "Late retry drifted or backlog used fast slots")
                    if i == 2 {
                        try require(flow.forceKeyFrame, "Test setup never requested automatic recovery")
                        if mode == "explicit" { flow.requestKeyFrame() }
                        if mode == "held" { flow.prepareMediaRecovery() }
                        if mode == "resumed" {
                            try require(flow.begin(at: now)?.recoveringDrops == true, "Retained credit was applied to a newer frame")
                            break
                        }
                    }
                    if mode == "lateAck" && i == 1 {
                        try require(flow.acknowledge(change.sequence - 1), "Could not release prior credit")
                    }
                    let budget = retry.canUseDrainedBudget(flow: flow)
                    if i == 2 && mode == "held" {
                        try require(!budget && flow.begin(at: now) == nil, "Issued an unrequested frame during a recovery hold")
                        break
                    }
                    let frame = flow.begin(at: now, deferDropRecovery: budget)!
                    if i == 2 && mode == "explicit" {
                        try require(!budget && frame.forceKeyFrame && !frame.recoveringDrops, "An explicit IDR lost priority")
                        break
                    }
                    if i == 2 && !early {
                        try require(!budget && frame.recoveringDrops, "A busy stream deferred its replacement IDR")
                    }
                    if early && (2...5).contains(i) {
                        try require(budget && !frame.forceKeyFrame, "Automatic recovery displaced an eligible retained prediction")
                    }
                    if early && i == 6 {
                        try require(!budget && frame.recoveringDrops, "A drained stream lost the fallback at 545 ms")
                    }
                    retry.submitted()
                    try require(flow.dropped(frame.sequence) && !retry.canUseDrainedBudget(flow: flow), "Leaked drained budget")
                }
                if mode == "drained" || mode == "lateAck" || !early {
                    try require(!retry.schedule(at: now, isRefinement: false, hasNewerFrame: false,
                                                fullChromaMotion: true, drainedPrediction: true), "Exceeded the bounded retry schedule")
                }
            }
        }

        run("Full-chroma last frames retry within a second and only use drained credit after the first miss") {
            var retry = LastCaptureRetry()
            var flow = predictiveFlow()
            let prior = flow.begin(at: 1)!
            _ = flow.encoded(prior.sequence, at: 1)
            var now = 1.0
            for i in 0..<6 {
                try require(retry.schedule(at: now, isRefinement: false, hasNewerFrame: false, fullChromaMotion: true),
                            "Full-chroma terminal update was stranded")
                now = retry.dueAt!
                if i == 1 {
                    try require(!retry.canUseDrainedBudget(flow: flow), "Relaxed a peak before the previous picture was acknowledged")
                    _ = flow.acknowledge(prior.sequence)
                }
                if i == 5 { flow.requestKeyFrame() }
                try require(retry.canUseDrainedBudget(flow: flow) == (1...4).contains(i) && !retry.preferPrediction,
                            "A first retry or required IDR used the retained prediction budget")
                retry.submitted()
                try require(!retry.canUseDrainedBudget(flow: flow), "A consumed retry leaked into live video")
            }
            try require(now < 2 && !retry.schedule(at: now, isRefinement: false, hasNewerFrame: false, fullChromaMotion: true),
                        "Unbounded full-chroma retries")
            retry = LastCaptureRetry()
            try require(!retry.schedule(at: now, isRefinement: false, hasNewerFrame: true, fullChromaMotion: true)
                        && !retry.schedule(at: now, isRefinement: true, hasNewerFrame: false, fullChromaMotion: true),
                        "Full-chroma retried a stale capture or a sharpening pass")
        }

        run("Dropping the last captured frame preserves and reschedules only the remaining refinement attempts") {
            var flow = VideoFrameFlow()
            var refinement = StaticFrameRefinement()
            let first = flow.begin(at: 0)!
            _ = flow.encoded(first.sequence, at: 0)
            refinement.encoded(bytes: 300_000, keyFrame: true, budgetBytes: 100_000, at: 0)
            _ = flow.acknowledge(first.sequence)
            refinement.wait()
            let capture = flow.begin(at: 0.1)!
            try require(flow.dropped(capture.sequence), "The captured frame did not release its encoding credit")
            refinement.dropped(isRefinement: false, at: 0.2)
            try require(flow.isIdle && refinement.remaining == 4 && !refinement.isDue(at: 0.4)
                        && refinement.isDue(at: 0.45), "The last captured frame's drop stranded or consumed refinement")

            var now = 0.45
            for remaining in stride(from: 3, through: 0, by: -1) {
                refinement.wait()
                let pass = flow.begin(at: now)!
                try require(flow.dropped(pass.sequence), "A dropped refinement retained its encoding credit")
                refinement.dropped(isRefinement: true, at: now)
                try require(refinement.remaining == remaining, "A dropped refinement failed to consume one attempt")
                if let next = refinement.dueAt { now = next }
            }
            try require(flow.isIdle && refinement.dueAt == nil, "Repeated drops created unbounded retries")
            refinement.dropped(isRefinement: false, at: 10)
            try require(refinement.remaining == 0 && refinement.dueAt == nil, "A normal drop invented new attempts")
        }

        run("A capture arriving during refinement can be dropped without losing the remaining passes") {
            var flow = VideoFrameFlow()
            var refinement = StaticFrameRefinement()
            refinement.encoded(bytes: 300_000, keyFrame: true, budgetBytes: 100_000, at: 0)
            refinement.wait()
            let pass = flow.begin(at: 0.25)!
            // A new capture replaces the retained picture while the pass is still encoding.
            refinement.wait()
            try require(flow.begin(at: 0.3) == nil, "The new capture overlapped the active encoder")
            _ = flow.encoded(pass.sequence, at: 0.35)
            refinement.refined(at: 0.35)
            let capture = flow.begin(at: 0.35)!
            _ = flow.acknowledge(pass.sequence)
            _ = flow.dropped(capture.sequence)
            refinement.dropped(isRefinement: false, at: 0.4)
            try require(flow.isIdle && refinement.remaining == 3 && !refinement.isDue(at: 0.6)
                        && refinement.isDue(at: 0.65), "A replacement capture lost or replenished remaining passes")
            refinement.cancel()
            refinement.dropped(isRefinement: false, at: 0.5)
            try require(refinement.remaining == 0 && refinement.dueAt == nil, "A cancelled refinement restarted on drop")
        }

        run("An overdue refinement survives a media hold without spending an attempt") {
            var flow = VideoFrameFlow()
            var refinement = StaticFrameRefinement()
            flow.prepareMediaRecovery()
            flow.requestMediaRecoveryFrame()
            let recovery = flow.begin(at: 0)!
            _ = flow.encoded(recovery.sequence, at: 0)
            refinement.encoded(bytes: 300_000, keyFrame: true, budgetBytes: 100_000, at: 0)
            _ = flow.acknowledge(recovery.sequence)
            try require(refinement.isDue(at: 1) && flow.begin(at: 1) == nil && refinement.remaining == 4,
                        "A hold either lost an overdue pass or let it start")
            try require(flow.resumeMediaFrames() && refinement.isDue(at: 2), "Resume lost the expired deadline")
            refinement.wait()
            let pass = flow.begin(at: 2)!
            _ = flow.encoded(pass.sequence, at: 2)
            refinement.refined(at: 2)
            try require(refinement.remaining == 3 && refinement.isDue(at: 2.25), "Resume spent more than one pass")
        }

        run("A reconfiguration or pause boundary waits for both all acknowledgements and encoding") {
            var flow = VideoFrameFlow()
            let first = flow.begin(at: 0)!
            _ = flow.encoded(first.sequence, at: 0)
            let second = flow.begin(at: 1)!
            _ = flow.acknowledge(first.sequence)
            try require(!flow.isIdle, "The boundary resumed while a frame was still encoding")
            _ = flow.dropped(second.sequence)
            try require(flow.isIdle, "A dropped final frame prevented the boundary from draining")
            flow.requestKeyFrame()
            try require(flow.begin(at: 2)?.forceKeyFrame == true, "Resume did not preserve its mandatory keyframe")
        }

        run("A drop returns the encoding credit without releasing older in-flight frames") {
            var flow = VideoFrameFlow()
            for index in 0..<2 {
                let frame = flow.begin(at: Double(index))!
                _ = flow.encoded(frame.sequence, at: Double(index))
            }
            let dropped = flow.begin(at: 2)!
            _ = flow.dropped(dropped.sequence)
            try require(flow.waiting.count == 2 && !flow.isIdle, "A drop released an unrelated frame or drained the boundary")
            try require(!flow.acknowledge(dropped.sequence), "A dropped frame incorrectly required an ack")
            try require(flow.begin(at: 3) != nil, "A dropped frame consumed its credit permanently")
        }

        run("New frames and acknowledgements cannot hide the oldest missing acknowledgement") {
            var flow = VideoFrameFlow()
            let first = flow.begin(at: 0)!
            _ = flow.encoded(first.sequence, at: 0)
            let second = flow.begin(at: 30)!
            _ = flow.encoded(second.sequence, at: 30)
            let third = flow.begin(at: 60)!
            _ = flow.encoded(third.sequence, at: 60)
            _ = flow.acknowledge(second.sequence)
            _ = flow.acknowledge(third.sequence)
            try require(flow.stalled(at: 91)?.contains("确认") == true, "Recent frames extended an older frame's timeout")
            _ = flow.acknowledge(first.sequence)
            try require(flow.stalled(at: 91) == nil, "An acknowledged frame remained in the watchdog")
        }

        run("The credit window and per-frame acknowledgements survive sequence wraparound") {
            var flow = VideoFrameFlow(sequence: UInt32.max - 1)
            var sent: [UInt32] = []
            for index in 0..<3 {
                let frame = flow.begin(at: Double(index))!
                _ = flow.encoded(frame.sequence, at: Double(index))
                sent.append(frame.sequence)
            }
            try require(sent == [UInt32.max, 0, 1], "Frame sequence did not wrap without trapping")
            try require(flow.acknowledge(0) && !flow.acknowledge(0), "A wrapped sequence was ignored or acknowledged twice")
            _ = flow.acknowledge(UInt32.max)
            try require(!flow.isIdle && flow.waiting[1] != nil, "A pre-wrap acknowledgement released a post-wrap frame")
            _ = flow.acknowledge(1)
            try require(flow.isIdle, "Wrapped frames did not drain")
        }

        run("Media recovery clears lost credits immediately while preserving the capture sequence") {
            var flow = VideoFrameFlow()
            for index in 0..<3 {
                let frame = flow.begin(at: Double(index))!
                _ = flow.encoded(frame.sequence, at: Double(index))
            }
            let lastSequence = flow.sequence
            flow.prepareMediaRecovery()
            try require(flow.isIdle && flow.mediaHold && flow.sequence == lastSequence && flow.stalled(at: 1_000) == nil,
                        "Recovery waited for a missing acknowledgement or reset capture identity")
            try require(flow.begin(at: 4) == nil && !flow.resumeMediaFrames(), "Prepare allowed P frames before its recovery IDR")
            flow.requestMediaRecoveryFrame()
            let recovery = flow.begin(at: 5)!
            try require(recovery.sequence == lastSequence + 1 && recovery.forceKeyFrame, "Recovery did not reserve a new forced keyframe")
        }

        run("Repeated media preparation cannot renew the watchdog for a missing recovery keyframe") {
            for mode in ["no-capture", "no-callback", "drop"] {
                var flow = predictiveFlow()
                for attempt in 0..<12 {
                    let now = Double(attempt) * 8.5
                    flow.prepareMediaRecovery(at: now)
                    flow.requestMediaRecoveryFrame(at: now + 0.5)
                    if mode != "no-capture" {
                        let frame = flow.begin(at: now + 0.5)!
                        if mode == "drop" { _ = flow.dropped(frame.sequence) }
                    }
                    try require((flow.stalled(at: now + 8.5) == nil) == (attempt < 11),
                                "Wrong watchdog deadline for \(mode) at attempt \(attempt)")
                }
            }
        }

        run("Suspension retires an interrupted recovery until a new frame is requested") {
            for stage in ["no-capture", "encoding", "dropped", "awaiting-ack"] {
                var flow = predictiveFlow()
                flow.prepareMediaRecovery(at: 0)
                flow.requestMediaRecoveryFrame(at: 0)
                flow.prepareMediaRecovery(at: 80)
                flow.requestMediaRecoveryFrame(at: 81)
                if stage != "no-capture" {
                    let frame = flow.begin(at: 82)!
                    if stage == "dropped" { _ = flow.dropped(frame.sequence) }
                    if stage == "awaiting-ack" { _ = flow.encoded(frame.sequence, at: 83) }
                }
                let old = flow.sequence
                flow.suspendMediaFrames()
                try require(flow.stalled(at: 1_000) == nil && flow.isIdle && flow.mediaHold
                            && !flow.encoded(old, at: 1_000) && !flow.acknowledge(old)
                            && flow.begin(at: 1_000) == nil && !flow.resumeMediaFrames(),
                            "Locked recovery retained a stale timer, callback or permit at \(stage)")
                flow.prepareMediaRecovery(at: 1_000)
                flow.requestMediaRecoveryFrame(at: 1_001)
                try require(flow.stalled(at: 1_090) == nil && flow.stalled(at: 1_092) != nil,
                            "Reauthentication did not start a fresh watchdog at \(stage)")
                let fresh = flow.begin(at: 1_090)!
                try require(fresh.forceKeyFrame && fresh.sequence != old && flow.encoded(fresh.sequence, at: 1_090)
                            && flow.acknowledge(fresh.sequence) && flow.resumeMediaFrames(),
                            "Verified viewer could not commit a new keyframe at \(stage)")
            }
            var failed = predictiveFlow()
            failed.prepareMediaRecovery(at: 0)
            failed.requestMediaRecoveryFrame(at: 1)
            _ = failed.begin(at: 1)
            failed.failEncoding()
            failed.suspendMediaFrames()
            try require(failed.encodingFailed && failed.begin(at: 1_000) == nil,
                        "Idle lock concealed a failed encoder before recovery could replace it")
        }

        run("The recovery watchdog excludes preparation, pause, idle screens and successfully produced keyframes") {
            var flow = predictiveFlow()
            flow.prepareMediaRecovery(at: 0)
            flow.requestMediaRecoveryFrame(at: 1)
            flow.prepareMediaRecovery(at: 81)
            try require(flow.stalled(at: 10_000) == nil, "Waiting for a produce request counted as local encoding time")
            flow.requestMediaRecoveryFrame(at: 10_000)
            flow.requestMediaRecoveryFrame(at: 10_009)
            try require(flow.stalled(at: 10_010) == nil && flow.stalled(at: 10_011) != nil,
                        "A duplicate request reset the watchdog or preparation time was counted")
            flow.prepareMediaRecovery(at: 10_012)
            flow.resetRecoveryWait()
            flow.requestMediaRecoveryFrame(at: 20_000)
            let frame = flow.begin(at: 20_000)!
            try require(flow.stalled(at: 20_080) == nil, "Pause did not clear an expired recovery")
            _ = flow.encoded(frame.sequence, at: 20_080)
            _ = flow.acknowledge(frame.sequence)
            try require(flow.stalled(at: 30_000) == nil && flow.resumeMediaFrames(), "A retained frame timed out before commit")
            try require(flow.stalled(at: 40_000) == nil, "A static screen was mistaken for a missing keyframe")
            flow.prepareMediaRecovery(at: 40_000)
            flow.requestMediaRecoveryFrame(at: 40_001)
            try require(flow.stalled(at: 40_020) == nil, "Successful output left an earlier wait in the watchdog")
            flow.cancelEncoding()
            try require(flow.stalled(at: 50_000) == nil, "Cancelled recovery interrupted private playback")
        }

        run("Media hold produces one recovery output and cannot release prediction before commit") {
            var flow = VideoFrameFlow()
            flow.prepareMediaRecovery()
            flow.requestMediaRecoveryFrame()
            let recovery = flow.begin(at: 0)!
            _ = flow.encoded(recovery.sequence, at: 0)
            _ = flow.acknowledge(recovery.sequence)
            flow.requestMediaRecoveryFrame()
            try require(flow.mediaRecoveryFrameEncoded && flow.begin(at: 1) == nil,
                        "Repeated produce or an ACK released another frame while awaiting commit")
            try require(flow.resumeMediaFrames(), "A completed recovery could not commit")
            try require(flow.begin(at: 2)?.forceKeyFrame == false, "Commit did not resume the new encoder prediction chain")
        }

        run("An idle screen retries a dropped recovery IDR only within the active recovery permit") {
            var flow = predictiveFlow()
            var retry = LastCaptureRetry()
            flow.prepareMediaRecovery()
            try require(!flow.allowsLastCaptureRetry, "Prepare alone allowed a retained capture")
            flow.requestMediaRecoveryFrame()
            let initial = flow.begin(at: 1)!
            try require(initial.forceKeyFrame && !flow.allowsLastCaptureRetry, "Duplicate recovery while encoding")
            try require(flow.dropped(initial.sequence) && flow.allowsLastCaptureRetry
                        && retry.schedule(at: 1.01, isRefinement: false, hasNewerFrame: false),
                        "A rate-control drop stranded the last screen during recovery")
            let replacement = flow.begin(at: retry.dueAt!)!
            retry.submitted()
            try require(replacement.forceKeyFrame && !replacement.recoveringDrops
                        && flow.encoded(replacement.sequence, at: 1.09) && !flow.allowsLastCaptureRetry
                        && flow.begin(at: 1.1) == nil, "Recovery retry released prediction before commit")
            flow.prepareMediaRecovery()
            try require(!flow.allowsLastCaptureRetry && !flow.dropped(replacement.sequence),
                        "An old retry entered the next recovery")
        }

        run("Old media callbacks cannot release new encoding and dropped recovery output stays an IDR") {
            var flow = VideoFrameFlow(sequence: UInt32.max - 1)
            let old = flow.begin(at: 0)!
            flow.prepareMediaRecovery()
            flow.requestMediaRecoveryFrame()
            let recovery = flow.begin(at: 1)!
            try require(recovery.sequence == 0 && !flow.encoded(old.sequence, at: 2)
                        && !flow.dropped(old.sequence) && !flow.acknowledge(old.sequence)
                        && flow.encoding.first?.sequence == recovery.sequence, "An old callback changed the replacement frame")
            _ = flow.dropped(recovery.sequence)
            let retry = flow.begin(at: 3)
            try require(retry?.forceKeyFrame == true && !flow.mediaRecoveryFrameEncoded,
                        "A rate-control drop left recovery stuck or released a P frame")
            flow.prepareMediaRecovery()
            try require(flow.begin(at: 4) == nil && !flow.resumeMediaFrames(), "Abort reused the candidate reference chain")
        }

        run("Encode duration is independent of diagnostics and matches one encoder generation and sequence") {
            var timing = VideoEncodeTiming()
            let old = UUID(), replacement = UUID()
            timing.begin(encoderID: old, sequence: UInt32.max, at: 10)
            timing.cancel()
            timing.begin(encoderID: replacement, sequence: 0, at: 20)
            try require(timing.complete(encoderID: old, sequence: UInt32.max, at: 21) == nil,
                        "Old generation produced a new-session duration")
            timing.cancel(encoderID: old)
            try require(timing.complete(encoderID: replacement, sequence: 1, at: 21) == nil,
                        "Wrong capture sequence consumed the active timing")
            let duration = timing.complete(encoderID: replacement, sequence: 0, at: 20.025)
            try require(duration.map({ abs($0 - 0.025) < 0.000_001 }) == true,
                        "Duration included queueing after its callback or an unrelated frame")
            try require(timing.complete(encoderID: replacement, sequence: 0, at: 21) == nil,
                        "Duplicate output reported duration twice")
        }

        run("Encode duration cancellation and invalid clock readings cannot leave a stale sample") {
            var timing = VideoEncodeTiming()
            let id = UUID()
            timing.begin(encoderID: id, sequence: 1, at: 10)
            try require(timing.complete(encoderID: id, sequence: 1, at: 9) == nil,
                        "A backwards clock produced negative duration")
            try require(timing.complete(encoderID: id, sequence: 1, at: 11) == nil,
                        "An invalid completion kept a stale timing slot")
            timing.begin(encoderID: id, sequence: 2, at: 10)
            try require(timing.complete(encoderID: id, sequence: 2, at: .infinity) == nil,
                        "An infinite duration escaped validation")
            timing.begin(encoderID: id, sequence: 3, at: .nan)
            try require(timing.complete(encoderID: id, sequence: 3, at: 11) == nil,
                        "An invalid start time produced a duration")
            timing.begin(encoderID: id, sequence: 4, at: 10)
            timing.cancel(encoderID: id)
            try require(timing.complete(encoderID: id, sequence: 4, at: 11) == nil,
                        "Stopped encoder still produced a duration")
        }

        run("Overlapping encode timing preserves total latency but excludes previous-frame queueing from adaptation") {
            var timing = VideoEncodeTiming()
            let id = UUID()
            try require(timing.begin(encoderID: id, sequence: 1, at: 0)
                        && timing.begin(encoderID: id, sequence: 2, at: 0.01)
                        && !timing.begin(encoderID: id, sequence: 3, at: 0.012)
                        && !timing.begin(encoderID: id, sequence: 1, at: 0.013),
                        "Timing reservations overwrote or exceeded two pending frames")
            let second = timing.complete(encoderID: id, sequence: 2, at: 0.03)!
            let first = timing.complete(encoderID: id, sequence: 1, at: 0.02)!
            try require(abs(first - 0.02) < 0.000_001 && abs(second - 0.02) < 0.000_001,
                        "Per-frame total latency was lost by another frame's callback")
            let firstService = timing.serviceDuration(encoderID: id, latency: first, completedAt: 0.02)!
            let secondService = timing.serviceDuration(encoderID: id, latency: second, completedAt: 0.03)!
            try require(abs(firstService - 0.02) < 0.000_001 && abs(secondService - 0.01) < 0.000_001,
                        "Adaptive encode pressure double-counted the previous frame's work")
            try require(timing.serviceDuration(encoderID: id, latency: 0.005, completedAt: 10.005).map { abs($0 - 0.005) < 0.000_001 } == true,
                        "Idle time became codec pressure")
            let replacement = UUID()
            timing.cancel(); timing.begin(encoderID: replacement, sequence: 1, at: 20)
            timing.cancel(encoderID: id)
            try require(timing.complete(encoderID: id, sequence: 1, at: 20.01) == nil
                        && timing.serviceDuration(encoderID: id, latency: 1, completedAt: 21) == nil
                        && timing.complete(encoderID: replacement, sequence: 1, at: 20) == 0,
                        "A stale generation consumed the replacement's synchronous completion")
        }

        run("One encoder timeline minimally advances repeated or late capture timestamps after a replay") {
            var timeline = VideoPresentationTimeline()
            let id = UUID(), replacement = UUID()
            let original = CMTime(value: 120, timescale: 60)
            let first = try timeline.next(encoderID: id, time: original)
            let repeated = try timeline.next(encoderID: id, time: original)
            let late = try timeline.next(encoderID: id, time: CMTime(value: 119, timescale: 60))
            try require(CMTimeCompare(first, original) == 0
                        && abs(CMTimeGetSeconds(CMTimeSubtract(repeated, first)) - 0.000_001) < 0.000_000_1
                        && abs(CMTimeGetSeconds(CMTimeSubtract(late, repeated)) - 0.000_001) < 0.000_000_1,
                        "A replay made timestamps duplicate or introduced a whole synthetic frame interval")
            let fresh = CMTime(value: 121, timescale: 60)
            let acceptedFresh = try timeline.next(encoderID: id, time: fresh)
            try require(CMTimeCompare(acceptedFresh, fresh) == 0,
                        "A newer SCK timestamp was unnecessarily changed")
            let restarted = try timeline.next(encoderID: replacement, time: .zero)
            try require(CMTimeCompare(restarted, .zero) == 0, "The replacement encoder inherited an old PTS watermark")
            for invalid in [CMTime.invalid, CMTime.indefinite, CMTime.positiveInfinity, CMTime.negativeInfinity] {
                do {
                    _ = try timeline.next(encoderID: replacement, time: invalid)
                    throw VideoCheckFailure("An invalid timestamp was silently invented")
                } catch is DeskError {}
            }
            let validAfterFailure = try timeline.next(encoderID: replacement, time: CMTime(value: 1, timescale: 60))
            try require(CMTimeCompare(validAfterFailure, CMTime(value: 1, timescale: 60)) == 0,
                        "Invalid PTS corrupted the following valid submission")
        }

        run("High-refresh capture reserves five bounded buffers while lower rates retain three") {
            for rate in StreamSettings.frameRates {
                let configuration = ScreenStreamer.configuration(width: 3024, height: 1964,
                    settings: StreamSettings(longestEdge: 8192, framesPerSecond: rate, megabits: 100))
                try require(configuration.width == 3024 && configuration.height == 1964
                            && configuration.queueDepth == (rate >= 60 ? 5 : 3),
                            "The high-refresh buffer budget changed native size or the lower-rate default")
            }
        }

        run("Screen capture configuration carries each higher rate without a hidden 60 fps clamp") {
            for rate in [75, 90, 120, 144, 165, 240] {
                let settings = StreamSettings(framesPerSecond: rate)
                let configuration = ScreenStreamer.configuration(width: 1920, height: 1080, settings: settings)
                try require(CMTimeCompare(configuration.minimumFrameInterval, CMTime(value: 1, timescale: Int32(rate))) == 0,
                            "Screen capture did not receive \(rate) fps")
            }
        }

        run("Cursor capture keeps the old default and each explicit configuration inherits its selected mode") {
            let settings = StreamSettings(framesPerSecond: 60, megabits: 12)
            let original = ScreenStreamer.configuration(width: 1920, height: 1080, settings: settings)
            let separate = ScreenStreamer.configuration(width: 1920, height: 1080, settings: settings, includesCursor: false)
            let restored = ScreenStreamer.configuration(width: 1280, height: 720, settings: settings, includesCursor: true)
            try require(original.showsCursor && !separate.showsCursor && restored.showsCursor,
                        "Cursor configuration changed the legacy default or ignored its session mode")
            let streamer = ScreenStreamer()
            try require(streamer.currentCursorIncluded == nil && streamer.targetCursorIncluded == nil,
                        "An unstarted stream claimed an actual cursor capture mode")
            let onQueue = streamer.queue.sync { (streamer.currentCursorIncluded, streamer.targetCursorIncluded) }
            try require(onQueue.0 == nil && onQueue.1 == nil, "Reading cursor state from the capture queue was not reentrant")
        }

        run("Cursor freshness blocks old and in-flight samples until configuration acknowledgement") {
            var gate = CursorCaptureGate()
            let original = try cursorSample(CMTime(value: 10, timescale: 60))
            try require(gate.included && gate.observe(original, displayTime: nil).retain,
                        "Legacy sampling unexpectedly required cursor metadata")
            let request = gate.request(included: false)
            let inFlight = try cursorSample(CMTime(value: 20, timescale: 60))
            try require(!gate.observe(inFlight, displayTime: 150).retain && gate.needsFreshFrame,
                        "An in-flight sample was retained before SCK configuration completed")
            try require(gate.arm(id: request, afterDisplayTime: 200, width: 64, height: 64), "Fresh cursor gate could not arm")
            try require(!gate.observe(original, displayTime: 201).retain, "A sample below the SCK PTS watermark was reused")
            let next = try cursorSample(CMTime(value: 21, timescale: 60))
            try require(!gate.observe(next, displayTime: 199).retain && !gate.observe(next, displayTime: 200).retain,
                        "A frame displayed before the configuration barrier was accepted")
            let fresh = try cursorSample(CMTime(value: 22, timescale: 60))
            let accepted = gate.observe(fresh, displayTime: 201)
            try require(accepted.retain && accepted.completed == request && !gate.needsFreshFrame && !gate.included,
                        "A verified post-configuration sample did not complete its generation")
            try require(gate.observe(fresh, displayTime: 201).completed == nil, "The same fresh-frame request completed twice")
            try require(!gate.cancel(id: request), "A late timeout consumed an already completed cursor generation")
        }

        run("Cursor freshness fails closed on missing timestamps, invalid PTS and wrong dimensions") {
            var gate = CursorCaptureGate()
            let request = gate.request(included: false)
            _ = gate.arm(id: request, afterDisplayTime: 100, width: 64, height: 64)
            let valid = try cursorSample(CMTime(value: 10, timescale: 60))
            let wrongSize = try cursorSample(CMTime(value: 11, timescale: 60), width: 128)
            let invalidTime = try cursorSample(.invalid)
            try require(!gate.observe(valid, displayTime: nil).retain, "A missing display timestamp was guessed to be fresh")
            try require(!gate.observe(wrongSize, displayTime: 101).retain, "Old-size output crossed a configuration fence")
            try require(!gate.observe(invalidTime, displayTime: 102).retain && gate.needsFreshFrame,
                        "A nonnumeric timestamp released the capture pump")
            try require(gate.cancel(id: request) && !gate.cancel(id: request), "Timeout/cancel could consume one request twice")
            try require(!gate.observe(valid, displayTime: 103).retain, "A late frame revived a canceled cursor request")
        }

        run("Paused cursor changes defer freshness and rollback also requires a new captured frame") {
            var gate = CursorCaptureGate()
            let deferred = gate.request(included: false)
            let old = try cursorSample(CMTime(value: 10, timescale: 60))
            try require(!gate.configurationApplied && !gate.observe(old, displayTime: 100).retain,
                        "A paused target was treated as an applied cursor mode")
            _ = gate.arm(id: deferred, afterDisplayTime: 200, width: 64, height: 64)
            let new = try cursorSample(CMTime(value: 11, timescale: 60))
            try require(gate.observe(new, displayTime: 201).completed == deferred, "Resume did not require a post-configuration frame")
            let rollback = gate.request(included: true)
            _ = gate.arm(id: rollback, afterDisplayTime: 300, width: 64, height: 64)
            try require(!gate.observe(new, displayTime: 301).retain, "Rollback reused the previous cursor mode's retained frame")
            let restored = try cursorSample(CMTime(value: 12, timescale: 60))
            try require(gate.observe(restored, displayTime: 302).completed == rollback && gate.included,
                        "Rollback could not verify a fresh frame with its restored mode")
        }

        run("Cursor request replacement fences old completions and stop resets the capture gate") {
            var gate = CursorCaptureGate()
            let old = gate.request(included: false)
            _ = gate.arm(id: old, afterDisplayTime: 100, width: 64, height: 64)
            let replacement = gate.request(included: true)
            try require(!gate.arm(id: old, afterDisplayTime: 200, width: 64, height: 64)
                        && !gate.cancel(id: old) && gate.requestID == replacement,
                        "An old SCK callback changed the replacement request")
            _ = gate.arm(id: replacement, afterDisplayTime: 200, width: 64, height: 64)
            let fresh = try cursorSample(CMTime(value: 2, timescale: 60))
            try require(gate.observe(fresh, displayTime: 201).completed == replacement,
                        "The replacement cursor request did not complete once")
            gate = CursorCaptureGate()
            try require(gate.included && !gate.needsFreshFrame && gate.requestID == nil,
                        "Stopped capture retained a cursor generation or changed the next session default")
        }

        run("Static-screen cursor fallback requires armed post-barrier capture time and matching dimensions") {
            var gate = CursorCaptureGate()
            let initial = try cursorSample(CMTime(value: 30, timescale: 60))
            _ = gate.observe(initial, displayTime: 500)
            let request = gate.request(included: false)
            var validBuffer: CVPixelBuffer?
            var wrongBuffer: CVPixelBuffer?
            guard CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &validBuffer) == kCVReturnSuccess,
                  CVPixelBufferCreate(nil, 128, 64, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &wrongBuffer) == kCVReturnSuccess,
                  let validBuffer, let wrongBuffer else {
                throw VideoCheckFailure("Could not allocate static cursor check pixel buffers")
            }
            try require(gate.completeStaticSample(id: request, image: validBuffer, capturedAfterDisplayTime: 600) == nil,
                        "Static cursor fallback completed before SCStream configuration armed")
            try require(gate.arm(id: request, afterDisplayTime: 550, width: 64, height: 64), "Static cursor gate did not arm")
            try require(gate.completeStaticSample(id: request, image: validBuffer, capturedAfterDisplayTime: 550) == nil,
                        "Static cursor fallback accepted a pre-barrier capture timestamp")
            try require(gate.completeStaticSample(id: request, image: wrongBuffer, capturedAfterDisplayTime: 551) == nil,
                        "Static cursor fallback accepted mismatched dimensions")
            guard let resolved = gate.completeStaticSample(id: request, image: validBuffer, capturedAfterDisplayTime: 551,
                                                           sampleTime: CMTime(value: 0, timescale: 60)) else {
                throw VideoCheckFailure("Static cursor fallback rejected a verified post-barrier screenshot")
            }
            try require(!gate.needsFreshFrame && CMTimeCompare(resolved, CMTime(value: 30, timescale: 60)) > 0,
                        "Static cursor fallback did not advance watermark above previous SCK PTS")
            try require(gate.completeStaticSample(id: request, image: validBuffer, capturedAfterDisplayTime: 552) == nil,
                        "Static cursor fallback completed the same request twice")
        }

        run("Single-pass independent cursor startup initializes CursorCaptureGate with includesCursor=false") {
            var gate = CursorCaptureGate(included: false)
            let initial = try cursorSample(CMTime(value: 1, timescale: 60))
            try require(!gate.included && !gate.needsFreshFrame && gate.observe(initial, displayTime: 100).retain,
                        "Initial independent-cursor gate reverted to included=true or blocked initial frames")
            let disableIndependent = gate.request(included: true)
            try require(gate.included && gate.needsFreshFrame && gate.requestID == disableIndependent,
                        "Turning off independent cursor after single-pass startup was ignored")
            try require(gate.arm(id: disableIndependent, afterDisplayTime: 110, width: 64, height: 64),
                        "Follow-up cursor toggle could not arm")
            let restored = try cursorSample(CMTime(value: 2, timescale: 60))
            try require(gate.observe(restored, displayTime: 111).completed == disableIndependent && gate.included,
                        "Follow-up cursor toggle did not complete cleanly")
        }

        run("Fresh encoders produce real IDR frames when replaying the same retained pixel buffer") {
            var pixelBuffer: CVPixelBuffer?
            let status = CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &pixelBuffer)
            guard status == kCVReturnSuccess, let pixelBuffer else { throw VideoCheckFailure("Could not create an offline video buffer") }
            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            for plane in 0..<CVPixelBufferGetPlaneCount(pixelBuffer) {
                if let base = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, plane) {
                    memset(base, plane == 0 ? 16 : 128,
                           CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, plane) * CVPixelBufferGetHeightOfPlane(pixelBuffer, plane))
                }
            }
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
            for sequence: UInt32 in [UInt32.max, 0] {
                let output = EncodedRecoveryPacket()
                let done = DispatchSemaphore(value: 0)
                let encoderID = UUID()
                let encoder = try VideoEncoder(width: 64, height: 64, settings: StreamSettings(framesPerSecond: 60, megabits: 3))
                encoder.onOutput = { result in output.set(result, encoderID: encoderID); done.signal() }
                encoder.onDropped = { _ in done.signal() }
                defer { encoder.stop() }
                output.begin(encoderID: encoderID, sequence: sequence)
                try encoder.encode(pixelBuffer, time: CMTime(value: 1, timescale: 60), sequence: sequence, forceKeyFrame: true)
                encoder.stop()
                guard done.wait(timeout: .now() + 10) == .success else {
                    throw VideoCheckFailure("Fresh encoder did not output the retained recovery frame")
                }
                let observation = output.get()
                guard let result = observation.result else { throw VideoCheckFailure("Native recovery frame was dropped") }
                let packet = try result.get()
                let idr = try MediaFrame.containsIDR(packet.avcc)
                try require(idr && !packet.sps.isEmpty && !packet.pps.isEmpty && packet.sequence == sequence,
                            "Recovery output was not a real IDR with its original capture identity")
                try require(observation.callbacks == 1 && observation.duration.map({ $0.isFinite && $0 >= 0 }) == true,
                            "Native output was counted twice or did not produce a finite independent duration")
            }
        }

        run("Two native submissions preserve H264 order and decode across a live bitrate change") {
            var pixelBuffer: CVPixelBuffer?
            guard CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &pixelBuffer) == kCVReturnSuccess,
                  let pixelBuffer else { throw VideoCheckFailure("Could not create immutable native test pixels") }
            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            for plane in 0..<CVPixelBufferGetPlaneCount(pixelBuffer) {
                if let base = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, plane) {
                    memset(base, plane == 0 ? 64 : 128,
                           CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, plane) * CVPixelBufferGetHeightOfPlane(pixelBuffer, plane))
                }
            }
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
            final class Outputs: @unchecked Sendable {
                private let lock = NSLock()
                private var sequences: [UInt32] = [], packets: [VideoPacket] = []
                private var errors = 0
                func encoded(_ result: Result<VideoPacket, Error>) {
                    lock.withLock {
                        if case .success(let packet) = result { sequences.append(packet.sequence); packets.append(packet) }
                        else { errors += 1 }
                    }
                }
                func dropped(_ sequence: UInt32) { lock.withLock { sequences.append(sequence) } }
                func decoded(_ result: Result<CVPixelBuffer, Error>) {
                    lock.withLock {
                        if case .success(let image) = result, CVPixelBufferGetWidth(image) == 64, CVPixelBufferGetHeight(image) == 64 {} else { errors += 1 }
                    }
                }
                var snapshot: ([UInt32], [VideoPacket], Int) { lock.withLock { (sequences, packets, errors) } }
            }
            let outputs = Outputs(), done = DispatchSemaphore(value: 0)
            let encoder = try VideoEncoder(width: 64, height: 64, settings: StreamSettings(framesPerSecond: 60, megabits: 20))
            encoder.onOutput = { outputs.encoded($0); done.signal() }
            encoder.onDropped = { outputs.dropped($0); done.signal() }
            defer { encoder.stop() }
            try encoder.encode(pixelBuffer, time: CMTime(value: 1, timescale: 60), sequence: 1, forceKeyFrame: true)
            try encoder.completePendingFrames()
            try require(done.wait(timeout: .now() + 10) == .success, "Initial native keyframe did not complete")
            for first: UInt32 in [2, 4] {
                try encoder.encode(pixelBuffer, time: CMTime(value: Int64(first), timescale: 60), sequence: first)
                if first == 2 { try encoder.updateBitrate(megabits: 4) }
                try encoder.encode(pixelBuffer, time: CMTime(value: Int64(first + 1), timescale: 60), sequence: first + 1)
                try encoder.completePendingFrames()
                for _ in 0..<2 { try require(done.wait(timeout: .now() + 10) == .success, "An overlapping native submission did not terminate") }
            }
            let (sequences, packets, errors) = outputs.snapshot
            try require(errors == 0 && sequences == [1, 2, 3, 4, 5] && packets.count >= 2 && packets.first?.sequence == 1,
                        "Native overlapping callbacks lost order, keyframe or completion identity")
            let firstIDR = try MediaFrame.containsIDR(packets[0].avcc)
            try require(firstIDR, "Native first output was not an IDR")
            for packet in packets.dropFirst() {
                let isIDR = try MediaFrame.containsIDR(packet.avcc)
                try require(!isIDR, "Overlapping bitrate update restarted the reference chain")
            }
            let decoder = VideoDecoder()
            for packet in packets {
                decoder.decode(packet) { outputs.decoded($0); done.signal() }
                try require(done.wait(timeout: .now() + 10) == .success, "The overlapping reference chain did not decode")
            }
            try require(outputs.snapshot.2 == 0, "Overlapping native frames did not decode at their original size")
        }

        run("Changing a running encoder's bitrate keeps its reference chain without a new keyframe") {
            var pixelBuffer: CVPixelBuffer?
            let status = CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &pixelBuffer)
            guard status == kCVReturnSuccess, let pixelBuffer else { throw VideoCheckFailure("Could not create an offline video buffer") }
            final class Outputs: @unchecked Sendable {
                private let lock = NSLock(); private var values: [Bool] = []; private var errors = 0
                func add(_ result: Result<VideoPacket, Error>) {
                    lock.withLock {
                        if case .success(let packet) = result, let idr = try? MediaFrame.containsIDR(packet.avcc) { values.append(idr) }
                        else { errors += 1 }
                    }
                }
                var snapshot: ([Bool], Int) { lock.withLock { (values, errors) } }
            }
            let outputs = Outputs(), done = DispatchSemaphore(value: 0)
            let encoder = try VideoEncoder(width: 64, height: 64, settings: StreamSettings(framesPerSecond: 60, megabits: 20))
            encoder.onOutput = { outputs.add($0); done.signal() }
            encoder.onDropped = { _ in done.signal() }
            defer { encoder.stop() }
            for index in 1...6 {
                CVPixelBufferLockBaseAddress(pixelBuffer, [])
                for plane in 0..<CVPixelBufferGetPlaneCount(pixelBuffer) {
                    if let base = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, plane) {
                        memset(base, Int32(plane == 0 ? 16 + index * 20 : 128),
                               CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, plane) * CVPixelBufferGetHeightOfPlane(pixelBuffer, plane))
                    }
                }
                CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
                if index == 3 { try encoder.updateBitrate(megabits: 4) }
                try encoder.encode(pixelBuffer, time: CMTime(value: Int64(index), timescale: 60), sequence: UInt32(index), forceKeyFrame: index == 1)
                try encoder.completePendingFrames()
                guard done.wait(timeout: .now() + 10) == .success else { throw VideoCheckFailure("Encoder produced no output") }
            }
            let (frames, errors) = outputs.snapshot
            try require(errors == 0 && frames.first == true && frames.count >= 4 && !frames.dropFirst().contains(true),
                        "A live bitrate change failed or forced a keyframe: \(frames), errors \(errors)")
        }

        run("Scroll patches preserve stationary edges, changed pixels, chroma and odd shifts without touching padding") {
            let width = 1058, height = 384
            func withSidebars(_ offset: Int) throws -> CVPixelBuffer {
                let image = try scrollingPixels(offset: offset, width: width, height: height)
                CVPixelBufferLockBaseAddress(image, [])
                defer { CVPixelBufferUnlockBaseAddress(image, []) }
                for row in 0..<height {
                    let start = CVPixelBufferGetBaseAddressOfPlane(image, 0)! + row * CVPixelBufferGetBytesPerRowOfPlane(image, 0)
                    memset(start, Int32(row % 200), 122)
                    memset(start + 650, Int32(row % 180), width - 650)
                }
                return image
            }
            let first = try withSidebars(0)
            var pool: CVPixelBufferPool?
            for delta in [33, -19, 0] {
                let next = try withSidebars(delta)
                CVPixelBufferLockBaseAddress(next, [])
                let y = CVPixelBufferGetBaseAddressOfPlane(next, 0)!.assumingMemoryBound(to: UInt8.self)
                y[53 * CVPixelBufferGetBytesPerRowOfPlane(next, 0) + 148] = 37
                let uv = CVPixelBufferGetBaseAddressOfPlane(next, 1)!.assumingMemoryBound(to: UInt8.self)
                uv[24 * CVPixelBufferGetBytesPerRowOfPlane(next, 1) + 1057] = 198
                CVPixelBufferUnlockBaseAddress(next, [])
                for exact in [true, false] {
                    guard let patch = ScreenScrollPatch.make(previous: first, current: next, shift: delta,
                                                             budget: 32_000, preserveLuma: exact) else {
                        throw VideoCheckFailure("Expected inexpensive patch")
                    }
                    let packet = VideoPacket(sequence: 2, scrollPatch: patch)
                    let stream = MediaStreamID(sessionID: UUID(), transportEpoch: 1, codecEpoch: 1)
                    let header = MediaFrameHeader(stream: stream, frameID: 2, isIDR: false)
                    let encoded = try MediaFrame(header: header, packet: packet).encode()
                    let roundTrip = try MediaFrame.decode(encoded)
                    try require(roundTrip.packet.scrollDisplacement == delta && !roundTrip.packet.hasParameterSets,
                                "Patch displacement or frame type changed")
                    try require((try? packet.encode()) == nil && (try? VideoPacket.decode(roundTrip.packetBytes)) == nil,
                                "A patch escaped into a legacy packet")
                    guard let decoded = roundTrip.packet.scrollPatch else { throw VideoCheckFailure("Lost scroll patch") }
                    let image = try decoded.apply(to: first, pool: &pool)
                    CVPixelBufferLockBaseAddress(next, .readOnly)
                    CVPixelBufferLockBaseAddress(image, .readOnly)
                    defer {
                        CVPixelBufferUnlockBaseAddress(image, .readOnly)
                        CVPixelBufferUnlockBaseAddress(next, .readOnly)
                    }
                    for plane in 0...1 {
                        let source = CVPixelBufferGetBaseAddressOfPlane(next, plane)!.assumingMemoryBound(to: UInt8.self)
                        let output = CVPixelBufferGetBaseAddressOfPlane(image, plane)!.assumingMemoryBound(to: UInt8.self)
                        let sourcePitch = CVPixelBufferGetBytesPerRowOfPlane(next, plane)
                        let outputPitch = CVPixelBufferGetBytesPerRowOfPlane(image, plane)
                        for line in 0..<(height >> plane) {
                            for x in 0..<width {
                                let difference = abs(Int(source[line * sourcePitch + x]) - Int(output[line * outputPitch + x]))
                                if difference > (plane == 0 && !exact ? 8 : 0) { throw VideoCheckFailure("Incorrect patch pixel") }
                            }
                        }
                    }
                }
            }
        }

        run("Scroll patches reject malformed geometry, over-budget literals, wrong bases and recovery flags") {
            let first = try scrollingPixels(offset: 0, width: 512, height: 512)
            let next = try scrollingPixels(offset: 48, width: 512, height: 512)
            var pipeline = ScreenScrollPatchEncoder()
            try require(pipeline.submit(first, sequence: 1, completed: 0, shift: 48, frameBudget: 16_000) == nil,
                        "Initial scroll picture needs native video")
            try require(pipeline.submit(next, sequence: 2, completed: 0, shift: 48, frameBudget: 16_000) == nil,
                        "A dropped/in-flight reference became a patch")
            guard let patch = pipeline.submit(first, sequence: 3, completed: 2, shift: -48, frameBudget: 16_000)
            else { throw VideoCheckFailure("Consecutive reference rejected") }
            var transient = ScreenScrollPatchEncoder()
            _ = transient.submit(first, sequence: 1, completed: 0, shift: 48, frameBudget: 30)
            try require(transient.submit(next, sequence: 2, completed: 1, shift: 48, frameBudget: 30) == nil,
                        "Expected transient over-budget patch miss")
            try require(transient.submit(first, sequence: 3, completed: 2, shift: -48, frameBudget: 16_000) != nil,
                        "Single transient dense frame permanently exhausted scroll patch encoder")
            let data = patch.encode(sequence: 3)
            try require(ScreenScrollPatch.make(previous: first, current: next, shift: 48, budget: 19) == nil,
                        "Used an oversized patch instead of HEVC")
            let header = MediaFrameHeader(stream: MediaStreamID(sessionID: UUID(), transportEpoch: 1, codecEpoch: 1),
                                          frameID: 1, isIDR: true)
            try require((try? MediaFrame(header: header, packetBytes: data)) == nil, "Accepted patch as recovery keyframe")
            for range in [8..<10, 10..<12, 12..<14, 14..<18] {
                var bad = data
                for i in range { bad[i] = 0 }
                if range.lowerBound == 12 { bad[13] = 193 }
                try require((try? ScreenScrollPatch.decodeMedia(bad)) == nil, "Invalid geometry or length allowed")
            }
            var pool: CVPixelBufferPool?
            let wrong = try scrollingPixels(offset: 0, width: 256, height: 512)
            try require((try? patch.apply(to: wrong, pool: &pool)) == nil, "Wrong canvas accepted")
            var damaged = data
            damaged[18] ^= 0xff
            let corrupt = try ScreenScrollPatch.decodeMedia(damaged)
            try require((try? corrupt.scrollPatch?.apply(to: first, pool: &pool)) == nil, "Invalid compression accepted")
            var refinement = StaticFrameRefinement()
            for shift in [128, -128, 128, -128] {
                refinement.noteScroll()
                refinement.encoded(bytes: 420, keyFrame: false, budgetBytes: 20_000, at: 0, scrollDisplacement: shift, height: 512)
            }
            try require(refinement.isDue(at: 0.25), "Back-and-forth motion incorrectly counted as a full viewport")
            for n in 1...4 {
                refinement.noteScroll()
                refinement.encoded(bytes: 420, keyFrame: false, budgetBytes: 20_000, at: Double(n), scrollDisplacement: -128, height: 512)
                try require((refinement.dueAt == nil) == (n == 4), "Re-encoded an already replenished screen or stopped too early")
            }
            refinement.encoded(bytes: 20_000, keyFrame: true, budgetBytes: 20_000, at: 5)
            try require(refinement.isDue(at: 5.25), "Native sharpening failed to resume")
        }

        if VideoEncoder.hardwareHEVCAvailable {
            run("Native HEVC resumes after screen reuse, rejects missing patch bases and recovers from an IDR") {
                let encoder = try VideoEncoder.screen(width: 2560, height: 1440,
                    settings: StreamSettings(longestEdge: 2560, framesPerSecond: 60, megabits: 20), codec: .hevc)
                let decoder = VideoDecoder(allowsScrollPatches: true)
                let interrupted = VideoDecoder(allowsScrollPatches: true)
                let legacy = VideoDecoder()
                defer { encoder.stop(); decoder.stop(); interrupted.stop(); legacy.stop() }
                let ready = DispatchSemaphore(value: 0)
                var output: Result<VideoPacket, Error>?
                encoder.onOutput = { output = $0; ready.signal() }
                encoder.onDropped = { _ in output = nil; ready.signal() }
                func decode(_ packet: VideoPacket, on decoder: VideoDecoder) throws -> Bool {
                    var succeeded = false
                    decoder.decode(packet) { result in
                        if case .success(let image) = result {
                            succeeded = CVPixelBufferGetWidth(image) == 2560 && CVPixelBufferGetHeight(image) == 1440
                        }
                        ready.signal()
                    }
                    try require(ready.wait(timeout: .now() + 5) == .success, "Missing decode callback")
                    return succeeded
                }
                var reused = 0
                for i in 1...28 {
                    let offset = i < 22 ? i * 32 : 21 * 32 + (i == 22 ? 4 : 4 - (i - 23) * 32)
                    let image = try scrollingPixels(offset: offset, width: 2560, height: 1440)
                    let idr = i == 1 || i == 28
                    try encoder.encode(image, time: CMTime(value: Int64(i), timescale: 60), sequence: UInt32(i),
                                       forceKeyFrame: idr, previousScreenFrameBytes: 40_000,
                                       scrollReferenceSequence: i == 26 ? nil : UInt32(i - 1))
                    guard ready.wait(timeout: .now() + 5) == .success, let packet = try output?.get() else {
                        throw VideoCheckFailure("Native encoder dropped a test frame")
                    }
                    let displayed = try decode(packet, on: decoder)
                    try require(displayed && packet.hasParameterSets == idr, "Unexpected keyframe or broken native reference chain")
                    if idr {
                        let recovered = try decode(packet, on: interrupted)
                        let supported = try decode(packet, on: legacy)
                        try require(recovered && supported, "Failed to recover native video")
                    }
                    if (22...25).contains(i) {
                        try require(packet.isScrollPatch, "Deceleration, stillness or reversal lost a valid patch base")
                    }
                    if i == 26 { try require(!packet.isScrollPatch, "Opt-out kept sending patches") }
                    if packet.isScrollPatch {
                        reused += 1
                        if reused == 1 {
                            let acceptedGap = try decode(packet, on: interrupted)
                            let acceptedLegacy = try decode(packet, on: legacy)
                            try require(!acceptedGap && !acceptedLegacy, "Decoded a gap or an unnegotiated patch")
                        }
                    }
                }
                try require(reused >= 3 && !encoder.needsScrollReference, "Missing consecutive patches or retained pre-IDR reference")
            }
        }

        run("Two consistent costly screen translations earn a temporary rate limit") {
            let settings = StreamSettings(longestEdge: 3840, framesPerSecond: 60, megabits: 20)
            var control = ScreenScrollRateControl()
            var time = 0.0
            func sample(_ offset: Int, bytes: Int = 40_000, width: Int? = nil,
                        bgra: Bool = false, rate: StreamSettings? = nil) throws -> Int? {
                time += 1.0 / 60
                let pixels = try scrollingPixels(offset: offset, bgra: bgra, movingWidth: width)
                return control.limit(for: pixels, at: time, settings: rate ?? settings, codec: .hevc, previousFrameBytes: bytes)
            }
            for i in 0..<2 {
                let limit = try sample(32 * i)
                try require(limit == nil, "A single jump reduced quality")
            }
            let fast = try sample(64)
            let sustained = try sample(112)
            try require(fast == 10 && sustained == 10, "4K60 HEVC missed early motion or its readable floor")
            try require(control.patchHint?.shift == 48, "Normal scroll did not qualify for reuse")
            _ = try sample(228)
            let cooled = try sample(260)
            try require(cooled == 10 && control.patchHint == nil, "A fast gesture entered reuse on a single cheap line")
            let reversed = try sample(80)
            try require(reversed == nil, "A reversal inherited the previous direction's budget")
            for step in [0, 5, 32, 250] {
                control.reset()
                for i in 0...20 {
                    let limit = try sample(i * step, bytes: step == 32 ? 8_000 : 40_000)
                    try require(limit == nil, "Still, slow, inexpensive or unrelated frames were limited")
                }
            }
            for i in 0...20 {
                let limit = try sample(i * 32, width: 600)
                try require(limit == nil, "A small moving region counted as scrolling the whole screen")
            }
            control.reset()
            var color: Int?
            for i in 0...18 { color = try sample(-i * 36, bgra: true) }
            try require(color == 15, "Full chroma lost its additional bitrate allowance")
            time += 0.25
            let resumed = try sample(-19 * 36, bgra: true)
            try require(resumed == nil, "Idle time counted towards a new scroll")
            for lower in [StreamSettings(framesPerSecond: 60, megabits: 8), StreamSettings(framesPerSecond: 24, megabits: 20)] {
                for i in 0...20 {
                    let limit = try sample(i * 32, rate: lower)
                    try require(limit == nil, "A low bitrate or low frame rate was limited")
                }
            }
        }

        run("1080p30 scroll limits the third picture in both chroma modes and clears on a stop") {
            for bgra in [false, true] {
                let settings = StreamSettings(longestEdge: 1920, framesPerSecond: 30, megabits: 12)
                var control = ScreenScrollRateControl()
                for (i, offset) in [0, 24, 48, 48].enumerated() {
                    let image = try scrollingPixels(offset: offset, width: 1920, height: 1080, bgra: bgra)
                    let limit = control.limit(for: image, at: Double(i) / 30, settings: settings, codec: .hevc,
                                              previousFrameBytes: 48_000)
                    try require(limit == (i == 2 ? 6 : nil), "Incorrect 1080p30 motion budget")
                }
            }
        }

        run("Motion after refinement requires two translations and expires its onset limit") {
            let settings = StreamSettings(longestEdge: 1920, framesPerSecond: 30, megabits: 12)
            for bgra in [false, true] {
                var control = ScreenScrollRateControl()
                func image(_ offset: Int) throws -> CVPixelBuffer {
                    try scrollingPixels(offset: offset, width: 1920, height: 1080, bgra: bgra)
                }
                func begin() throws {
                    control.prime(try image(0), at: 0, fps: 30, still: true)
                    control.prime(try image(36), at: 2, fps: 30, still: false)
                }
                func next(_ tick: Int, _ offset: Int, bytes: Int = 40_000) throws -> Int? {
                    control.limit(for: try image(offset), at: 2 + Double(tick) / 30, settings: settings,
                                  codec: .hevc, previousFrameBytes: bytes)
                }
                try begin()
                let cheap = try next(1, 72, bytes: 500)
                try begin()
                let reverse = try next(1, 0)
                try begin()
                let still = try next(1, 36)
                try require(cheap == nil && reverse == nil && still == nil, "Unverified onset lowered detail")
                try begin()
                for tick in [1, 2, 4, 5, 6, 7] {
                    let limit = try next(tick, (tick + 1) * 36)
                    try require(limit == (tick < 6 ? 2 : 6), "Initial cap did not expire into sustained scrolling")
                }
                let stopped = try next(8, 288)
                try require(stopped == nil && control.patchHint == nil, "Stop retained a temporary limit")
            }
        }

        run("Scroll translation survives sparse luma dithering in either direction but rejects noise and stillness") {
            let settings = StreamSettings(longestEdge: 1920, framesPerSecond: 60, megabits: 15)
            for shift in [28, -28, 0] {
                for (spacing, amplitude) in [(11, 1), (10, 1), (8, 1), (5, 1), (4, 1), (8, 3)] {
                    var control = ScreenScrollRateControl()
                    for step in 0..<12 {
                        let image = try scrollingPixels(offset: 1000 + step * shift, width: 1920, height: 1080)
                        if step > 0 {
                            try require(CVPixelBufferLockBaseAddress(image, []) == kCVReturnSuccess, "Luma lock failed")
                            defer { CVPixelBufferUnlockBaseAddress(image, []) }
                            let y = CVPixelBufferGetBaseAddressOfPlane(image, 0)!.assumingMemoryBound(to: UInt8.self)
                            let pitch = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
                            for row in stride(from: 0, to: 1080, by: spacing) {
                                let delta = (row + step).isMultiple(of: 2) ? amplitude : -amplitude
                                memset(y + row * pitch, Int32(Int(y[row * pitch]) + delta), 1920)
                            }
                        }
                        let cap = control.limit(for: image, at: Double(step) / 60, settings: settings,
                                                codec: .hevc, previousFrameBytes: 40_000)
                        let moving = step >= 2 && shift != 0 && spacing >= 8 && amplitude == 1
                        try require((cap != nil) == moving && control.patchHint?.shift == (moving ? shift : nil),
                                    "Unexpected scroll decision for shift \(shift), spacing \(spacing), delta \(amplitude), frame \(step)")
                    }
                }
            }
        }

        run("Full-chroma motion sheds excess burst credit after stillness and restores it after scrolling") {
            guard VideoEncoder.hardwareHEVC444Available else { return }
            var bytes: Int?
            let encoder = try VideoEncoder(width: 1920, height: 1080, settings: .init(framesPerSecond: 30, megabits: 12),
                                           codec: .hevc, chromaSubsampling: .yuv444, screenRateLimits: true) { session, key, value in
                let status = VTSessionSetProperty(session, key: key, value: value)
                if status == noErr, key == kVTCompressionPropertyKey_DataRateLimits {
                    bytes = (value as? [NSNumber])?.first?.intValue
                }
                return status
            }
            defer { encoder.stop() }
            for i in 0...9 {
                let image = try scrollingPixels(offset: min(i, 8) * 36, width: 1920, height: 1080, bgra: true)
                try encoder.encode(image, time: CMTime(value: i == 0 ? 0 : Int64(60 + i), timescale: 30),
                                   sequence: UInt32(i + 1), refinementPass: i == 0 ? 1 : nil,
                                   previousScreenFrameBytes: i > 1 ? 40_000 : nil, paceScreenMotion: true)
                if i == 2 { try require(bytes == 150_000, "Onset retained the full burst allowance") }
                if i == 8 { try require(bytes == 900_000, "Motion retained the onset limit") }
            }
            try require(bytes == 1_800_000 && encoder.scrollBitrateLimit == nil, "Stop did not restore the original allowance")
        }

        run("Sub-megabit relay video keeps its exact encoder rate through live changes, backlog and refinement") {
            var settings = StreamSettings(longestEdge: 1280, framesPerSecond: 10, megabits: 1)
            settings.relayVideoKbpsV1 = 195
            var average = 0, peak = 0
            let encoder = try VideoEncoder(width: 1280, height: 720, settings: settings, screenRateLimits: true) { session, key, value in
                let status = VTSessionSetProperty(session, key: key, value: value)
                if status == noErr, key == kVTCompressionPropertyKey_AverageBitRate { average = (value as? NSNumber)?.intValue ?? 0 }
                if status == noErr, key == kVTCompressionPropertyKey_DataRateLimits { peak = (value as? [NSNumber])?.first?.intValue ?? 0 }
                return status
            }
            defer { encoder.stop() }
            let image = try scrollingPixels(offset: 0, width: 1280, height: 720, bgra: false)
            for (index, kbps) in [195, 390, 780].enumerated() {
                if index > 0 { try encoder.updateBitrate(megabits: 1, relayVideoKbpsV1: kbps) }
                try require(average == kbps * 1000 && peak == kbps * 125, "Whole Mbps used instead of \(kbps) kbps")
                try encoder.setVideoSendBacklogLimited(true)
                try encoder.setVideoSendBacklogLimited(false)
                try encoder.encode(image, time: CMTime(value: Int64(index), timescale: 10), sequence: UInt32(index + 1),
                                   forceKeyFrame: index == 0, refinementPass: index == 0 ? nil : 1)
                try encoder.completePendingFrames()
                try require(average == kbps * 1000 && peak == kbps * 125, "Boost broke the relay limit")
            }
            try encoder.updateBitrate(megabits: 1)
            try require(average == 1_000_000 && peak == 150_000, "Direct video retained the relay cap")
        }

        run("Oversized relay IDRs retry once on the same permit without retiring a picture the peer never saw") {
            var flow = VideoFrameFlow()
            flow.prepareMediaRecovery()
            flow.requestMediaRecoveryFrame()
            guard let first = flow.begin(at: 0) else { throw VideoCheckFailure("Missing recovery permit") }
            var settings = StreamSettings(longestEdge: 1280, framesPerSecond: 10, megabits: 1)
            try require(!flow.retryOversizedRelayIDR(first.sequence, bytes: 300_000, settings: settings), "Direct IDR was retried")
            settings.relayVideoKbpsV1 = 195
            try require(!flow.retryOversizedRelayIDR(first.sequence, bytes: 159_744, settings: settings),
                        "A deliverable first picture lost quality")
            try require(!flow.retryOversizedRelayIDR(first.sequence + 1, bytes: 300_000, settings: settings),
                        "Wrong submission consumed the permit")
            try require(flow.retryOversizedRelayIDR(first.sequence, bytes: 300_000, settings: settings)
                        && flow.waiting.isEmpty && !flow.mediaRecoveryFrameEncoded, "Unsent IDR required an acknowledgement")
            guard let second = flow.begin(at: 0.1) else { throw VideoCheckFailure("Lost retry permit") }
            try require(second.forceKeyFrame && flow.retryingOversizedRelayIDR
                        && !flow.retryOversizedRelayIDR(second.sequence, bytes: 300_000, settings: settings),
                        "Repeated IDR retry")
            try require(flow.encoded(second.sequence, at: 0.2) && flow.acknowledge(second.sequence)
                        && flow.resumeMediaFrames() && !flow.retryingOversizedRelayIDR, "Retry kept the stream suspended")
        }

        run("Only a retried fractional IDR limits quantization and restores it before prediction or direct video") {
            let image = try scrollingPixels(offset: 0, width: 1280, height: 720)
            for codec in [VideoCodec.h264, .hevc] {
                for reject in [false, true] {
                    var settings = StreamSettings(longestEdge: 1280, framesPerSecond: 10, megabits: 1)
                    settings.relayVideoKbpsV1 = 195
                    var writes = [Int](), supported = false, applied = false
                    guard let encoder = try? VideoEncoder(width: 1280, height: 720, settings: settings, codec: codec,
                        lowLatencyRateControl: true, screenRateLimits: true, writeProperty: { session, key, value in
                            if key == kVTCompressionPropertyKey_MinAllowedFrameQP, let qp = value as? NSNumber {
                                writes.append(qp.intValue)
                                if reject { return kVTPropertyNotSupportedErr }
                            }
                            let result = VTSessionSetProperty(session, key: key, value: value)
                            if key == kVTCompressionPropertyKey_MinAllowedFrameQP,
                               let value = value as? NSNumber, value.intValue >= 44 { applied = result == noErr }
                            if key == kVTCompressionPropertyKey_DataRateLimits {
                                var saved: Unmanaged<CFTypeRef>?
                                if VTSessionCopyProperty(session, key: kVTCompressionPropertyKey_MinAllowedFrameQP,
                                                         allocator: nil, valueOut: &saved) == noErr,
                                   let initial = saved?.takeRetainedValue() as? NSNumber, initial.intValue < 44 {
                                    supported = true
                                }
                            }
                            return result
                        }) else { continue }
                    defer { encoder.stop() }
                    func submit(_ index: Int, key: Bool, retry: Bool = false) throws {
                        try encoder.encode(image, time: CMTime(value: Int64(index), timescale: 10),
                                           sequence: UInt32(index + 1), forceKeyFrame: key, recoveryFrame: retry)
                        try encoder.completePendingFrames()
                    }
                    try submit(0, key: true)
                    if !supported { continue }
                    try require(writes.isEmpty, "A normal opening frame lost quality")
                    try submit(1, key: true, retry: true)
                    try require(writes == [46], "A 195 kbps IDR retry did not request a temporary QP floor")
                    try submit(2, key: false)
                    try require(!applied ? writes == [46] : writes.count == 2 && writes[1] < 44,
                                "An unsupported or stale QP floor leaked into prediction")
                    writes.removeAll()
                    try encoder.updateBitrate(megabits: 1, relayVideoKbpsV1: 390)
                    try submit(3, key: true, retry: true)
                    try require(writes == [44], "IDR limit did not follow a changed ticket")
                    try encoder.updateBitrate(megabits: 1)
                    try submit(4, key: true)
                    try require(!applied ? writes == [44] : writes.count == 2 && writes[1] < 44,
                                "Direct video retained the relay IDR limit")
                }
            }
        }

        run("A drained full-chroma retry restores only the peak window for one prediction") {
            guard VideoEncoder.hardwareHEVC444Available else { return }
            for reject in [false, true] {
                var rate = 0, peak = 0
                var rejectPeak = false
                let encoder = try VideoEncoder(width: 1920, height: 1080, settings: .init(framesPerSecond: 30, megabits: 4),
                                               codec: .hevc, chromaSubsampling: .yuv444, screenRateLimits: true) { session, key, value in
                    if rejectPeak && key == kVTCompressionPropertyKey_DataRateLimits { return kVTPropertyNotSupportedErr }
                    let status = VTSessionSetProperty(session, key: key, value: value)
                    if status == noErr, key == kVTCompressionPropertyKey_AverageBitRate {
                        rate = (value as? NSNumber)?.intValue ?? 0
                    }
                    if status == noErr, key == kVTCompressionPropertyKey_DataRateLimits {
                        peak = (value as? [NSNumber])?.first?.intValue ?? 0
                    }
                    return status
                }
                defer { encoder.stop() }
                let image = try scrollingPixels(offset: 0, width: 1920, height: 1080, bgra: true)
                func submit(_ index: Int, retry: Bool) throws {
                    try encoder.encode(image, time: CMTime(value: Int64(index), timescale: 30), sequence: UInt32(index + 1),
                                       forceKeyFrame: index == 0, drainedScreenRetry: retry)
                    try encoder.completePendingFrames()
                }
                try encoder.setVideoSendBacklogLimited(true)
                try submit(0, retry: true)
                try require(peak == 300_000, "Startup used the retained picture allowance")
                rejectPeak = reject
                try submit(1, retry: true)
                try require(peak == (reject ? 300_000 : 600_000) && rate == 2_000_000, "Retry changed the average or ignored the negotiated peak")
                rejectPeak = false
                try submit(2, retry: false)
                try require(peak == 300_000 && rate == 2_000_000, "A live frame retained the temporary peak")
            }
        }

        run("Large full-chroma predictions bound the next burst across backlog and release on stop or recovery") {
            guard VideoEncoder.hardwareHEVC444Available else { return }
            var rate = 0
            let encoder = try VideoEncoder(width: 1920, height: 1080, settings: .init(framesPerSecond: 30, megabits: 12),
                                           codec: .hevc, chromaSubsampling: .yuv444, screenRateLimits: true) { session, key, value in
                let status = VTSessionSetProperty(session, key: key, value: value)
                if status == noErr, key == kVTCompressionPropertyKey_AverageBitRate {
                    rate = (value as? NSNumber)?.intValue ?? 0
                }
                return status
            }
            defer { encoder.stop() }
            let image = try scrollingPixels(offset: 0, width: 1920, height: 1080, bgra: true)
            func submit(_ i: Int, _ bytes: Int?, motion: Bool = true, recover: Bool = false, refine: Bool = false) throws {
                try encoder.encode(image, time: CMTime(value: Int64(i), timescale: 30), sequence: UInt32(i + 1),
                                   forceKeyFrame: recover, refinementPass: refine ? 1 : nil, previousScreenFrameBytes: bytes,
                                   recoveryFrame: recover, paceScreenMotion: motion)
            }
            try submit(0, nil, refine: true)
            try submit(1, nil)
            try submit(2, 175_000)
            try require(rate == 12_000_000, "A modest picture lost full detail")
            try submit(3, 375_000)
            try require(rate == 4_000_000, "A large prediction left the full burst available")
            try encoder.setVideoSendBacklogLimited(true)
            try submit(4, nil)
            try require(rate == 4_000_000, "Backlog multiplied or removed the burst limit")
            try encoder.setVideoSendBacklogLimited(false)
            try submit(10, 8_000)
            try require(rate == 4_000_000, "Releasing credit reopened the burst")
            try submit(19, 8_000)
            try require(rate == 12_000_000, "Burst deadline did not expire")
            try submit(20, 450_000)
            try require(rate == 12_000_000, "Later large frames restarted the onset window")
            try submit(21, nil, refine: true)
            try submit(22, nil)
            try submit(23, 450_000)
            try submit(24, nil, recover: true)
            try require(rate == 4_000_000 && encoder.scrollBitrateLimit == nil, "Recovery inherited a motion cap")
            try submit(25, nil)
            try submit(26, 450_000, motion: false)
            try require(rate == 12_000_000, "Recovery or non-screen output retained a cap")
            try submit(27, nil, refine: true)
            try submit(28, nil)
            try submit(29, 450_000)
            try encoder.updateBitrate(megabits: 9)
            try submit(30, 5_000)
            try require(rate == 9_000_000, "Live bitrate update retained an old cap")
            try submit(31, nil, refine: true)
            try submit(32, nil)
            try submit(33, 450_000)
            try submit(34, nil, refine: true)
            try require(rate > 9_000_000 && encoder.scrollBitrateLimit == nil, "Burst suppressed detail after stop")
        }

        run("Scroll rate leaves recovery, backlog, live changes and still-frame sharpening independent") {
            var rates: [Int] = []
            var rejectLimitsOnce = false
            let settings = StreamSettings(longestEdge: 2560, framesPerSecond: 60, megabits: 20)
            let encoder = try VideoEncoder(width: 2560, height: 1440, settings: settings) { session, key, value in
                if rejectLimitsOnce, key == kVTCompressionPropertyKey_DataRateLimits {
                    rejectLimitsOnce = false
                    return kVTParameterErr
                }
                if key == kVTCompressionPropertyKey_AverageBitRate, let number = value as? NSNumber {
                    rates.append(number.intValue / 1_000_000)
                }
                return VTSessionSetProperty(session, key: key, value: value)
            }
            defer { encoder.stop() }
            var frame = 0
            func submit(_ count: Int, force: Bool = false, refine: Bool = false, screen: Bool = true) throws {
                for _ in 0..<count {
                    frame += 1
                    let pixels = try scrollingPixels(offset: 32 * frame, width: 2560, height: 1440)
                    try encoder.encode(pixels, time: CMTime(value: Int64(frame), timescale: 60), sequence: UInt32(frame),
                                       forceKeyFrame: force, refinementPass: refine ? 1 : nil,
                                       previousScreenFrameBytes: screen ? 40_000 : nil)
                }
            }
            try submit(20)
            try require(rates == [20, 10], "Scroll reconfigured each frame or ignored the negotiated target")
            try submit(1, force: true)
            try require(rates.last == 20 && encoder.scrollBitrateLimit == nil, "Recovery IDR kept a scroll limit")
            try submit(20)
            try encoder.setVideoSendBacklogLimited(true)
            try require(rates.last == 10 && encoder.scrollBitrateLimit == nil, "Backlog and scroll reductions stacked")
            try encoder.updateBitrate(megabits: 30)
            try encoder.setVideoSendBacklogLimited(false)
            try require(rates.suffix(2) == [15, 30], "Clearing backlog restored stale settings")
            try submit(20)
            try require(encoder.scrollBitrateLimit == 15, "Scroll did not use the new settings")
            try submit(1, refine: true)
            try require(rates.last == 54 && encoder.scrollBitrateLimit == nil, "Refinement retained the temporary reduction")
            try submit(1, screen: false)
            try require(rates.last == 30, "Regular motion did not regain the selected rate")
            try submit(20)
            rejectLimitsOnce = true
            try submit(1, screen: false)
            try require(rates.suffix(2) == [30, 15] && encoder.scrollBitrateLimit == 15, "Failed restore lost its rollback")
            try submit(1, screen: false)
            try require(rates.last == 30 && encoder.scrollBitrateLimit == nil, "A failed restore left a stale rate in place")
            var refinement = StaticFrameRefinement()
            refinement.noteScroll()
            refinement.encoded(bytes: 500, keyFrame: false, budgetBytes: 60_000, at: 1)
            try require(refinement.isDue(at: 1.25) && refinement.nextPassNumber == 1, "A small last scroll frame stayed soft")
        }

        run("Motion after refinement and a live settings change uses the latest encoder budget") {
            let initial = StreamSettings(framesPerSecond: 60, megabits: 8)
            var session: VTCompressionSession?
            let encoder = try VideoEncoder(width: 64, height: 64, settings: initial) { native, key, value in
                session = native
                return VTSessionSetProperty(native, key: key, value: value)
            }
            defer { encoder.stop() }
            guard let session, let pixels = CMSampleBufferGetImageBuffer(try cursorSample(.zero)) else {
                throw VideoCheckFailure("Missing synthetic encoder session or frame")
            }
            func number(_ key: CFString) -> NSNumber? {
                var value: Unmanaged<CFTypeRef>?
                guard VTSessionCopyProperty(session, key: key, allocator: nil, valueOut: &value) == noErr else { return nil }
                return value?.takeRetainedValue() as? NSNumber
            }
            let initialQuality = number(kVTCompressionPropertyKey_Quality)
            var sequence: UInt32 = 0
            func submit(refinementPass: Int? = nil) throws {
                sequence += 1
                try encoder.encode(pixels, time: CMTime(value: Int64(sequence), timescale: 60),
                                   sequence: sequence, refinementPass: refinementPass)
            }
            for fps in [initial.framesPerSecond, 30] {
                try submit(refinementPass: 4)
                try require(number(kVTCompressionPropertyKey_ExpectedFrameRate)?.intValue == 15,
                            "Test frame did not activate static refinement")
                let megabits = fps == initial.framesPerSecond ? 12 : 20
                if fps == initial.framesPerSecond { try encoder.updateBitrate(megabits: megabits) }
                else { try encoder.updateEncodingParameters(settings: .init(framesPerSecond: fps, megabits: megabits)) }
                try submit()
                try require(number(kVTCompressionPropertyKey_ExpectedFrameRate)?.intValue == fps
                            && number(kVTCompressionPropertyKey_AverageBitRate)?.intValue == megabits * 1_000_000
                            && number(kVTCompressionPropertyKey_Quality) == initialQuality,
                            "Motion retained refinement properties after switching to \(fps) fps at \(megabits) Mbps")
            }
        }

        run("Low-rate screen HEVC preserves live rate limits and restores motion QP on stillness") {
            guard VideoEncoder.hardwareHEVCAvailable else { return }
            for reject in [false, true] {
                var rates = [Int](), changes = [Int]()
                guard let encoder = try? VideoEncoder(width: 1920, height: 1080,
                    settings: .init(framesPerSecond: 30, megabits: 5), codec: .hevc,
                    lowLatencyRateControl: true, screenRateLimits: true, writeProperty: { session, key, value in
                        if let number = value as? NSNumber {
                            if key == kVTCompressionPropertyKey_AverageBitRate { rates.append(number.intValue / 1_000_000) }
                            if key == kVTCompressionPropertyKey_MaxAllowedFrameQP {
                                changes.append(number.intValue)
                                if reject { return kVTPropertyNotSupportedErr }
                            }
                        }
                        return VTSessionSetProperty(session, key: key, value: value)
                    }) else { continue } // Some hardware only supports the profile encoder.
                defer { encoder.stop() }
                try encoder.setVideoSendBacklogLimited(true)
                try encoder.updateBitrate(megabits: 3)
                try encoder.updateBitrate(megabits: 5)
                try encoder.setVideoSendBacklogLimited(false)
                try require(rates.suffix(4) == [3, 2, 3, 5], "The low-rate brake lost the negotiated target")
                for i in 0...5 {
                    let image = try scrollingPixels(offset: min(i, 2) * 36, width: 1920, height: 1080)
                    if i == 5 { try encoder.updateBitrate(megabits: 12) }
                    try encoder.encode(image, time: CMTime(value: Int64(i), timescale: 30), sequence: UInt32(i + 1),
                                       forceKeyFrame: i == 0, refinementPass: i == 3 ? 1 : nil, paceScreenMotion: true)
                    try encoder.completePendingFrames()
                    if i == 0 { try require(changes.isEmpty, "Initial IDR was altered") }
                }
                if !changes.isEmpty {
                    try require(changes == (reject ? [50] : [50, -1, 50, -1]),
                                "Motion QP leaked into refinement or was retried after rejection")
                }
            }
        }

        run("Only tight screen replacement IDRs use the lower byte budget and restore QP before prediction") {
            guard VideoEncoder.hardwareHEVCAvailable else { return }
            for reject in [false, true] {
                var writes = [Int]()
                guard let encoder = try? VideoEncoder(width: 1920, height: 1080,
                    settings: .init(framesPerSecond: 30, megabits: 2), codec: .hevc,
                    lowLatencyRateControl: true, screenRateLimits: true, writeProperty: { session, key, value in
                        if key == kVTCompressionPropertyKey_MinAllowedFrameQP, let number = value as? NSNumber {
                            writes.append(number.intValue)
                            if reject { return kVTPropertyNotSupportedErr }
                        }
                        return VTSessionSetProperty(session, key: key, value: value)
                    }) else { continue }
                defer { encoder.stop() }
                let image = try scrollingPixels(offset: 0, width: 1920, height: 1080)
                func send(_ i: Int, forced: Bool = false, recovery: Bool = false) throws {
                    try encoder.encode(image, time: CMTime(value: Int64(i), timescale: 30),
                                       sequence: UInt32(i + 1), forceKeyFrame: forced, recoveryFrame: recovery)
                    try encoder.completePendingFrames()
                }
                try send(0, forced: true)
                try send(1, recovery: true)
                try require(writes.isEmpty, "Startup or a prediction used the recovery QP")
                try send(2, forced: true, recovery: true)
                if writes.isEmpty { continue } // Optional property is not readable on every VT encoder.
                try require(writes == [45], "Tight recovery did not limit its IDR")
                try send(3)
                try require(reject ? writes == [45] : writes.count == 2 && writes[1] < 42,
                            "Recovery QP leaked or a rejected change was restored")
                try encoder.setVideoSendBacklogLimited(true)
                try send(4, forced: true, recovery: true)
                try require(writes.last == 46, "A backlogged 2 Mbps IDR missed the tighter recovery budget")
                try send(5)
                try require(reject ? writes == [45, 46] : writes.last == writes[1],
                            "Tight recovery QP persisted during backlog or restored a rejected change")
                try encoder.updateBitrate(megabits: 3)
                try send(6, forced: true, recovery: true)
                try require(writes.last == 42, "A temporary backlog brake applied the 2 Mbps tier")
            }
        }

        run("Tight post-refinement motion bounds one burst and restores detail at each boundary") {
            guard VideoEncoder.hardwareHEVCAvailable else { return }
            var writes = [Int]()
            guard let encoder = try? VideoEncoder(width: 1920, height: 1080,
                settings: .init(framesPerSecond: 30, megabits: 2), codec: .hevc,
                lowLatencyRateControl: true, screenRateLimits: true, writeProperty: { session, key, value in
                    let status = VTSessionSetProperty(session, key: key, value: value)
                    if status == noErr, key == kVTCompressionPropertyKey_MinAllowedFrameQP, let qp = value as? NSNumber {
                        writes.append(qp.intValue)
                    }
                    return status
                }) else { return }
            defer { encoder.stop() }
            let image = try scrollingPixels(offset: 0, width: 1920, height: 1080)
            func submit(_ tick: Int, still: Bool = false, recovery: Bool = false, motion: Bool = true,
                        previousBytes: Int? = nil) throws {
                try encoder.encode(image, time: CMTime(value: Int64(tick), timescale: 30), sequence: UInt32(tick + 1),
                                   forceKeyFrame: recovery, refinementPass: still ? 1 : nil,
                                   previousScreenFrameBytes: previousBytes,
                                   recoveryFrame: recovery, paceScreenMotion: motion)
                try encoder.completePendingFrames()
            }
            try submit(0)
            try submit(10, still: true)
            try require(writes.isEmpty, "Normal motion or sharpening inherited an onset cap")
            try submit(15)
            guard !writes.isEmpty else { return }
            try encoder.setVideoSendBacklogLimited(true)
            try submit(22)
            try encoder.setVideoSendBacklogLimited(false)
            try require(writes == [45], "Backlog removed or restarted the onset cap")
            try submit(25)
            try require(writes.count == 2 && writes[1] < 40, "Motion cap persisted beyond its deadline")
            let initial = writes[1]
            try submit(30, still: true)
            try submit(31)
            try submit(32, recovery: true)
            try submit(33)
            try require(writes.suffix(4) == [45, initial, 45, initial], "Onset overlapped a recovery IDR")
            try submit(34, still: true)
            try submit(35)
            try submit(36, motion: false)
            try require(writes.suffix(2) == [45, initial], "A recording retained the motion limit")
            try submit(37, still: true)
            try submit(38)
            try encoder.updateBitrate(megabits: 5)
            try submit(39)
            try submit(40, still: true)
            try submit(41)
            try require(writes.count == 10 && writes.last == initial, "Live bitrate change inherited a tight cap")
            try submit(42, previousBytes: 100_000)
            try encoder.updateBitrate(megabits: 2)
            try submit(43, previousBytes: 16_666)
            try require(writes.count == 10, "A faster stream or small prediction used the burst budget")
            try submit(44, previousBytes: 16_667)
            try encoder.setVideoSendBacklogLimited(true)
            try submit(46, previousBytes: 64_000)
            try submit(54)
            try require(writes.suffix(2) == [45, initial], "A queued picture extended the active 300 ms interval")
            try submit(55, previousBytes: 18_000)
            try submit(56, motion: false)
            try require(writes.suffix(2) == [47, initial], "Backlogged motion failed to release the extra QP limit")
        }

        run("Tight HEVC releases the temporary QP floor before still detail and falls back if zero is rejected") {
            guard VideoEncoder.hardwareHEVCAvailable else { return }
            let image = try scrollingPixels(offset: 0, width: 1920, height: 1080)
            for rejectZero in [false, true] {
                var writes = [Int]()
                var original: Int?
                guard let encoder = try? VideoEncoder(width: 1920, height: 1080,
                    settings: .init(framesPerSecond: 30, megabits: 2), codec: .hevc,
                    lowLatencyRateControl: true, screenRateLimits: true, writeProperty: { session, key, value in
                        if key == kVTCompressionPropertyKey_MinAllowedFrameQP, let qp = value as? NSNumber {
                            if writes.isEmpty {
                                var saved: Unmanaged<CFTypeRef>?
                                if VTSessionCopyProperty(session, key: key, allocator: nil, valueOut: &saved) == noErr {
                                    original = (saved?.takeRetainedValue() as? NSNumber)?.intValue
                                }
                            }
                            writes.append(qp.intValue)
                            if rejectZero && original == -1 && qp.intValue == 0 { return kVTPropertyNotSupportedErr }
                        }
                        return VTSessionSetProperty(session, key: key, value: value)
                    }) else { continue }
                defer { encoder.stop() }
                for tick in 0...2 {
                    try encoder.encode(image, time: CMTime(value: Int64(tick), timescale: 30),
                                       sequence: UInt32(tick + 1), forceKeyFrame: false,
                                       refinementPass: tick == 1 ? nil : 1, paceScreenMotion: true)
                    try encoder.completePendingFrames()
                }
                guard let original, writes.count > 1 else { continue }
                let restore = original == -1 ? 0 : original
                try require(writes.prefix(2) == [45, restore], "Still detail inherited the temporary motion floor")
                if rejectZero && original == -1 {
                    try require(writes == [45, 0, -1], "A rejected floor reset did not restore the original value")
                }
            }
        }

        run("Low-rate motion hints are optional, isolated and restored across IDRs and live settings") {
            guard VideoEncoder.hardwareHEVCAvailable else { return }
            for rejectedHint in [0, 15, 10, 8] {
                var hints = [Int]()
                guard let encoder = try? VideoEncoder(width: 1920, height: 1080,
                    settings: .init(framesPerSecond: 30, megabits: 5), codec: .hevc,
                    lowLatencyRateControl: true, screenRateLimits: true, writeProperty: { session, key, value in
                        if key == kVTCompressionPropertyKey_ExpectedFrameRate, let fps = value as? NSNumber {
                            hints.append(fps.intValue)
                            if fps.intValue == rejectedHint { return kVTPropertyNotSupportedErr }
                        }
                        return VTSessionSetProperty(session, key: key, value: value)
                    }) else { continue }
                defer { encoder.stop() }
                func send(_ i: Int, idr: Bool = false, moving: Bool = true) throws {
                    let image = try scrollingPixels(offset: i * 12, width: 1920, height: 1080)
                    try encoder.encode(image, time: CMTime(value: Int64(i), timescale: 30),
                                       sequence: UInt32(i + 1), forceKeyFrame: idr, paceScreenMotion: moving)
                    try encoder.completePendingFrames()
                }
                try send(0, idr: true)
                try send(1)
                try send(2)
                try send(3, idr: true)
                try require(hints == (rejectedHint == 15 ? [30, 15] : [30, 15, 30]), "Hint repeated or leaked into an IDR")
                try send(4)
                try encoder.updateEncodingParameters(settings: .init(framesPerSecond: 60, megabits: 5))
                try send(5)
                try send(6, moving: false)
                try send(7)
                try encoder.updateBitrate(megabits: 12)
                try send(8)
                try require(hints == (rejectedHint == 15 ? [30, 15, 60] : [30, 15, 30, 15, 60, 15, 60, 15, 60]),
                            "Lost the latest frame rate, retried an unsupported hint or changed a recording")
                hints.removeAll()
                try encoder.updateBitrate(megabits: 4)
                try send(9)
                try encoder.updateBitrate(megabits: 3)
                try send(10)
                try encoder.updateBitrate(megabits: 2)
                try send(11)
                try encoder.setVideoSendBacklogLimited(true)
                try send(12)
                try encoder.setVideoSendBacklogLimited(false)
                try encoder.updateBitrate(megabits: 4)
                try send(13)
                try send(14, moving: false)
                let expected: [Int]
                switch rejectedHint {
                case 15: expected = []
                case 10: expected = [15, 10, 60]
                case 8: expected = [15, 10, 8, 60]
                default: expected = [15, 10, 8, 15, 60]
                }
                try require(hints == expected, "Rate changes lost the restore after a tighter hint or a rejected update")
            }
        }

        run("The sender brake changes the running encoder and restores the latest bitrate target") {
            var bitrates: [Int] = []
            let encoder = try VideoEncoder(width: 64, height: 64, settings: .init(megabits: 12)) { session, key, value in
                if key == kVTCompressionPropertyKey_AverageBitRate, let rate = value as? NSNumber {
                    bitrates.append(rate.intValue)
                }
                return VTSessionSetProperty(session, key: key, value: value)
            }
            defer { encoder.stop() }
            try encoder.setVideoSendBacklogLimited(true)
            try encoder.updateBitrate(megabits: 20)
            try encoder.setVideoSendBacklogLimited(false)
            try require(bitrates == [12_000_000, 6_000_000, 10_000_000, 20_000_000],
                        "The temporary cap overwrote a negotiated bitrate or reconfigured the encoder: \(bitrates)")
        }

        run("Only paced profile HEVC returns local quality feedback and it stays off the wire") {
            guard #available(macOS 14.4, *), VideoEncoder.hardwareHEVC444Available else { return }
            for (codec, chroma) in [(VideoCodec.hevc, VideoChromaSubsampling.yuv444), (.hevc, .yuv420), (.h264, .yuv420)] {
                let encoder = try VideoEncoder(width: 1920, height: 1080, settings: .init(framesPerSecond: 60, megabits: 12),
                                               codec: codec, chromaSubsampling: chroma, lowLatencyRateControl: chroma == .yuv420,
                                               screenRateLimits: true, writeProperty: VTSessionSetProperty)
                defer { encoder.stop() }
                var result: Result<VideoPacket, Error>?
                encoder.onOutput = { result = $0 }
                let image = try scrollingPixels(offset: 0, width: 1920, height: 1080, bgra: chroma == .yuv444)
                for i in 0...2 {
                    result = nil
                    let sequence = UInt32.max - UInt32(i)
                    try encoder.encode(image, time: CMTime(value: Int64(i), timescale: 4), sequence: sequence,
                                       forceKeyFrame: i == 0, refinementPass: i == 0 ? nil : i, paceScreenMotion: i == 1)
                    try encoder.completePendingFrames()
                    guard var packet = try result?.get() else { throw VideoCheckFailure("Missing quality test output") }
                    try require(packet.sequence == sequence, "Quality reporting changed the sequence")
                    try require((packet.lumaMSE != nil) == (chroma == .yuv444 && i == 1), "Unexpected quality feedback")
                    let wire = try packet.encode()
                    packet.lumaMSE = nil
                    let plain = try packet.encode()
                    let received = try VideoPacket.decode(wire)
                    try require(wire == plain && received.lumaMSE == nil, "Local quality escaped onto the wire")
                }
            }
        }

        run("Sparse full-chroma refinement does not fund a burst in the first second of motion") {
            guard VideoEncoder.hardwareHEVC444Available else { return }
            let settings = StreamSettings(framesPerSecond: 60, megabits: 12)
            let encoder = try VideoEncoder.screen(width: 1920, height: 1080, settings: settings,
                                                  codec: .hevc, chromaSubsampling: .yuv444)
            defer { encoder.stop() }
            var result: Result<VideoPacket, Error>?
            encoder.onOutput = { result = $0 }
            var bytes = 0
            let ticks = [0, 15, 30, 60, 120]
            for i in 0..<65 {
                let image = try scrollingPixels(offset: 0, width: 1920, height: 1080, bgra: true)
                // A deterministic high-detail texture makes the encoder spend its budget.
                CVPixelBufferLockBaseAddress(image, [])
                var seed = UInt32(max(0, i - 4))
                for y in 0..<1080 {
                    let row = CVPixelBufferGetBaseAddress(image)! + y * CVPixelBufferGetBytesPerRow(image)
                    if y % 8 != 0 { memcpy(row, row - CVPixelBufferGetBytesPerRow(image), 1920 * 4); continue }
                    for x in stride(from: 0, to: 1920, by: 8) {
                        seed = seed &* 1664525 &+ 1013904223
                        memset(row + x * 4, Int32(seed >> 24), 32)
                    }
                }
                CVPixelBufferUnlockBaseAddress(image, [])
                result = nil
                let tick = i < ticks.count ? ticks[i] : 120 + i - 4
                try encoder.encode(image, time: CMTime(value: Int64(tick), timescale: 60), sequence: UInt32(i + 1),
                                   forceKeyFrame: i == 0, refinementPass: (1...4).contains(i) ? i : nil, paceScreenMotion: true)
                try encoder.completePendingFrames()
                guard let packet = try result?.get() else { throw VideoCheckFailure("Missing full-chroma frame") }
                if i >= ticks.count { bytes += packet.payloadBytes }
            }
            try require(bytes < 3_000_000, "First second exceeded twice the target: \(bytes) bytes")
        }

        run("Screen recovery removes outage credit without moving following frames backwards") {
            var clock = ScreenCompressionClock()
            let t = CMTime(value: 1, timescale: 30)
            try require(clock.next(.zero, limitGapAt: nil) == .zero, "First frame moved")
            try require(clock.next(CMTime(value: 61, timescale: 30), limitGapAt: 30) == t, "Outage credited to IDR")
            try require(clock.next(CMTime(value: 62, timescale: 30), limitGapAt: nil) == CMTimeAdd(t, t),
                        "Gap resurfaced on the first predictive frame")
            let still = clock.next(CMTime(value: 92, timescale: 30), limitGapAt: nil)
            try require(still == CMTime(value: 32, timescale: 30), "Static refinement lost elapsed time")
            let motion = clock.next(CMTime(value: 152, timescale: 30), limitGapAt: 30)
            let jitter = CMTime(value: 38, timescale: 1000)
            let next = clock.next(CMTimeAdd(CMTime(value: 152, timescale: 30), jitter), limitGapAt: 30)
            try require(motion == CMTimeAdd(still, t) && next == CMTimeAdd(motion, jitter),
                        "Motion inherited idle time or compressed capture jitter")
        }

        run("Screen recovery IDR and its refinement decode at the negotiated chroma") {
            for mode: VideoChromaSubsampling in [.yuv420, .yuv444] {
                guard mode == .yuv444 ? VideoEncoder.hardwareHEVC444Available : VideoEncoder.hardwareHEVCAvailable else { continue }
                let encoder = try VideoEncoder.screen(width: 1280, height: 720, settings: .init(framesPerSecond: 30, megabits: 8),
                                                      codec: .hevc, chromaSubsampling: mode)
                let decoder = VideoDecoder()
                defer { encoder.stop(); decoder.stop() }
                let done = DispatchSemaphore(value: 0)
                var result: Result<VideoPacket, Error>?
                encoder.onOutput = { result = $0; done.signal() }
                encoder.onDropped = { _ in result = nil; done.signal() }
                for i in 1...4 {
                    if i == 3 { try encoder.updateBitrate(megabits: 12) }
                    let image = try scrollingPixels(offset: min(i, 3) * 20, width: 1280, height: 720, bgra: mode == .yuv444)
                    try encoder.encode(image, time: CMTime(value: [0, 0, 60, 61, 70][i], timescale: 30), sequence: UInt32(i),
                                       forceKeyFrame: i <= 2, refinementPass: i == 4 ? 1 : nil, recoveryFrame: i == 2)
                    try encoder.completePendingFrames()
                    guard done.wait(timeout: .now() + 4) == .success, let packet = try result?.get() else {
                        throw VideoCheckFailure("Missing recovery or follow-up packet")
                    }
                    if i == 1 { continue } // The replacement must start a fresh decoder.
                    if i == 2 { try require(packet.hasParameterSets, "Replacement IDR lacks parameter sets") }
                    var format: OSType?
                    decoder.decode(packet) { if case .success(let pixels) = $0 { format = CVPixelBufferGetPixelFormatType(pixels) }; done.signal() }
                    let expected = mode == .yuv444 ? kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                    try require(done.wait(timeout: .now() + 4) == .success && format == expected, "Recovery changed chroma")
                }
            }
        }

        run("Native LTR keeps the decoder after a missing predictive frame and ignores unconfirmed references") {
            for codec: VideoCodec in [.h264, .hevc] {
                if codec == .hevc && !VideoEncoder.hardwareHEVCAvailable { continue }
                let encoder = try VideoEncoder.screen(width: 1280, height: 720, settings: .init(framesPerSecond: 30, megabits: 8), codec: codec)
                let decoder = VideoDecoder()
                defer { encoder.stop(); decoder.stop() }
                guard encoder.enableLongTermReferences() else {
                    print("SKIP LTR unsupported for \(codec)")
                    continue
                }
                let ready = DispatchSemaphore(value: 0)
                var output: Result<VideoPacket, Error>?
                encoder.onOutput = { output = $0; ready.signal() }
                encoder.onDropped = { _ in output = nil; ready.signal() }
                for i: UInt32 in 1...6 {
                    let pixels = try scrollingPixels(offset: 18 * Int(i), width: 1280, height: 720)
                    try encoder.encode(pixels, time: CMTime(value: Int64(i), timescale: 30), sequence: i,
                                       forceKeyFrame: i == 1 || i == 6, refreshReference: i == 4)
                    try encoder.completePendingFrames()
                    guard ready.wait(timeout: .now() + 4) == .success, let packet = try output?.get() else {
                        throw VideoCheckFailure("Missing LTR output")
                    }
                    if i == 1 || i == 6 { try require(!encoder.canRefreshReference, "IDR inherited an old token") }
                    if i == 3 { continue } // Lost in transit. Never acknowledge it.
                    if i == 4 { try require(!packet.hasParameterSets, "Refresh unexpectedly needed an IDR") }
                    var decoded = false
                    decoder.decode(packet) { result in
                        if case .success = result { decoded = true }
                        ready.signal()
                    }
                    try require(ready.wait(timeout: .now() + 4) == .success && decoded, "Reference jump failed to decode")
                    encoder.confirmDecodedReference(i)
                    if i == 2 { try require(encoder.canRefreshReference, "No acknowledged reference") }
                }
                print("Verified native LTR for \(codec)")
            }
        }

        run("Screen encoders keep both rate windows on live updates or fall back once at setup") {
            for rejectsShort in [false, true] {
                var windows = [[Double]]()
                let encoder = try VideoEncoder(width: 320, height: 180, settings: .init(megabits: 8),
                                               screenRateLimits: true) { session, key, value in
                    if key == kVTCompressionPropertyKey_DataRateLimits, let limits = value as? [NSNumber] {
                        windows.append(limits.map(\.doubleValue))
                        if limits.count == 4 {
                            if rejectsShort { return kVTParameterErr }
                            return VTSessionSetProperty(session, key: key, value: Array(limits.prefix(2)) as CFArray)
                        }
                    }
                    return VTSessionSetProperty(session, key: key, value: value)
                }
                defer { encoder.stop() }
                try encoder.updateBitrate(megabits: 12)
                try require(windows.first == [1_200_000, 1, 312_496, 0.25] &&
                            windows.last == (rejectsShort ? [1_800_000, 1] : [1_800_000, 1, 468_744, 0.25]),
                            "Incorrect short-window fallback or live update")
            }
        }

        run("A stuck software submission leaves the capture watchdog and stop responsive") {
            let capture = DispatchQueue(label: "check.capture.software")
            let work = SoftwareScreenEncoding()
            let started = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
            let finished = DispatchSemaphore(value: 0)
            defer { release.signal() }
            capture.sync {
                work.submit(at: 10, returningTo: capture, encode: {
                    started.signal()
                    _ = release.wait(timeout: .now() + 3)
                }) { _ in finished.signal() }
            }
            try require(started.wait(timeout: .now() + 2) == .success, "Software encoder did not start")
            try capture.sync {
                try require(work.busy && !work.stalled(at: 14.99) && work.stalled(at: 15),
                            "Blocked software encoder prevented timely capture watchdog")
            }
            release.signal()
            try require(finished.wait(timeout: .now() + 2) == .success, "Submission never finished")
            try require(capture.sync { !work.busy && !work.stalled(at: 100) }, "Old watchdog survived completion")
        }

        run("Software H.264 emits each screen frame without a second submission or shutdown") {
            let encoder = try VideoEncoder(width: 1920, height: 1080, settings: .automaticDefault,
                                           screenRateLimits: true, allowHardwareAcceleration: false,
                                           writeProperty: VTSessionSetProperty)
            defer { encoder.stop() }
            try require(!encoder.usesHardware && encoder.requiresScreenFrameDrain, "The software fallback check selected hardware")
            let output = EncodedRecoveryPacket()
            let done = DispatchSemaphore(value: 0)
            let id = UUID()
            encoder.onOutput = { result in output.set(result, encoderID: id); done.signal() }
            encoder.onDropped = { _ in done.signal() }
            var flow = VideoFrameFlow()
            for index in 0..<5 {
                if index == 2 {
                    flow.prepareMediaRecovery()
                    flow.requestMediaRecoveryFrame()
                }
                guard let frame = flow.begin(at: SessionClock.now) else {
                    throw VideoCheckFailure("No capture credit after frame \(index)")
                }
                let pixel = try scrollingPixels(offset: index, width: 1920, height: 1080)
                output.begin(encoderID: id, sequence: frame.sequence)
                try encoder.encode(pixel, time: CMTime(value: Int64(index), timescale: 30),
                                   sequence: frame.sequence, forceKeyFrame: frame.forceKeyFrame)
                guard done.wait(timeout: .now() + 2) == .success, let result = output.get().result else {
                    throw VideoCheckFailure("Screen H.264 stalled waiting for another frame at index \(index)")
                }
                let packet = try result.get()
                try require(packet.sequence == frame.sequence && output.get().callbacks == index + 1,
                            "Expected a single output for the pending screen frame")
                if frame.forceKeyFrame {
                    let idr = try MediaFrame.containsIDR(packet.avcc)
                    try require(packet.hasParameterSets && idr, "A forced screen frame lacked a decodable IDR")
                }
                try require(flow.encoded(frame.sequence, at: SessionClock.now) && flow.acknowledge(frame.sequence),
                            "Screen frame never returned capture credit")
                if index == 2 { try require(flow.resumeMediaFrames(), "Recovery IDR did not commit") }
            }
        }

        run("Screen H.264 supports live rate changes with write-only data rate limits") {
            let encoder = try VideoEncoder.screenH264(width: 1920, height: 1080,
                settings: StreamSettings(framesPerSecond: 60, megabits: 12), colorSpace: .sRGB)
            defer { encoder.stop() }
            try encoder.setVideoSendBacklogLimited(true)
            try encoder.updateBitrate(megabits: 16)
            try encoder.updateEncodingParameters(settings: StreamSettings(framesPerSecond: 30, megabits: 8))
            try encoder.setVideoSendBacklogLimited(false)
            try require(encoder.realTimeMode == true, "Screen H.264 failed to switch to 30 fps in place")
        }

        run("A rejected live property restores earlier writes on the running encoder") {
            var session: VTCompressionSession?, rejected: CFString?, failures = 0
            let encoder = try VideoEncoder(width: 64, height: 64, settings: StreamSettings(framesPerSecond: 30, megabits: 8)) {
                native, key, value in
                session = native
                if key == rejected { failures += 1; return kVTParameterErr }
                return VTSessionSetProperty(native, key: key, value: value)
            }
            defer { encoder.stop() }
            guard let session else { throw VideoCheckFailure("Missing native encoder session") }
            func snapshot() throws -> [NSObject] {
                try [kVTCompressionPropertyKey_RealTime, kVTCompressionPropertyKey_ExpectedFrameRate,
                     kVTCompressionPropertyKey_AverageBitRate, kVTCompressionPropertyKey_DataRateLimits,
                     kVTCompressionPropertyKey_MaxKeyFrameInterval, kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration].map { key in
                    var value: Unmanaged<CFTypeRef>?
                    guard VTSessionCopyProperty(session, key: key, allocator: nil, valueOut: &value) == noErr,
                          let property = value?.takeRetainedValue() as? NSObject else { throw VideoCheckFailure("Cannot read encoder property") }
                    return property
                }
            }
            let initial = try snapshot()
            for bitrateOnly in [true, false] {
                rejected = bitrateOnly ? kVTCompressionPropertyKey_DataRateLimits : kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration
                failures = 0
                do {
                    if bitrateOnly { try encoder.updateBitrate(megabits: 20) }
                    else { try encoder.updateEncodingParameters(settings: StreamSettings(framesPerSecond: 60, megabits: 20)) }
                    throw VideoCheckFailure("Rejected live update reported success")
                } catch is DeskError {}
                let restored = try snapshot()
                try require(failures > 0 && restored == initial, "Partial live update changed the old encoder settings")
            }
        }

        run("A failed property rollback retires the damaged encoder and reports a fatal output error") {
            var inject = false, failedForward = false, fatalErrors = 0
            let encoder = try VideoEncoder(width: 64, height: 64, settings: StreamSettings(megabits: 8)) { session, key, value in
                if inject && key == kVTCompressionPropertyKey_DataRateLimits { failedForward = true; return kVTParameterErr }
                if failedForward && key == kVTCompressionPropertyKey_AverageBitRate { return kVTParameterErr }
                return VTSessionSetProperty(session, key: key, value: value)
            }
            encoder.onOutput = { if case .failure = $0 { fatalErrors += 1 } }
            inject = true
            do {
                try encoder.updateBitrate(megabits: 20)
                throw VideoCheckFailure("Irrecoverable update reported success")
            } catch is DeskError {}
            guard let pixel = CMSampleBufferGetImageBuffer(try cursorSample(.zero)) else { throw VideoCheckFailure("Missing test pixels") }
            do {
                try encoder.encode(pixel, time: .zero, sequence: 1)
                throw VideoCheckFailure("Damaged encoder accepted another frame")
            } catch is DeskError {}
            try require(failedForward && fatalErrors == 1, "Loss of the old encoder state was not reported")
        }

        run("Updating encoding parameters and forcing recovery IDR in place preserves timeline and decodes") {
            var pixelBuffer: CVPixelBuffer?
            let status = CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &pixelBuffer)
            guard status == kCVReturnSuccess, let pixelBuffer else { throw VideoCheckFailure("Could not create an offline video buffer") }
            final class Outputs: @unchecked Sendable {
                private let lock = NSLock(); private var packets: [VideoPacket] = []; private var errors = 0
                func add(_ result: Result<VideoPacket, Error>) {
                    lock.withLock {
                        if case .success(let packet) = result { packets.append(packet) }
                        else { errors += 1 }
                    }
                }
                func decoded(_ result: Result<CVPixelBuffer, Error>) {
                    lock.withLock {
                        if case .success(let image) = result, CVPixelBufferGetWidth(image) == 64, CVPixelBufferGetHeight(image) == 64 {}
                        else { errors += 1 }
                    }
                }
                var snapshot: ([VideoPacket], Int) { lock.withLock { (packets, errors) } }
            }
            let outputs = Outputs(), done = DispatchSemaphore(value: 0)
            let encoderID = UUID()
            var timeline = VideoPresentationTimeline()
            let encoder = try VideoEncoder(width: 64, height: 64, settings: StreamSettings(framesPerSecond: 30, megabits: 8))
            encoder.onOutput = { outputs.add($0); done.signal() }
            encoder.onDropped = { _ in done.signal() }
            defer { encoder.stop() }
            try require(encoder.realTimeMode == true, "30 fps encoder did not start in real-time mode")
            let capturedAt = CMTime(value: 10, timescale: 60)
            var sequence: UInt32 = 0
            func nextFrame(forceKeyFrame: Bool) throws -> VideoPacket {
                let deadline = DispatchTime.now() + 10
                for _ in 0..<8 {
                    sequence += 1
                    let time = forceKeyFrame ? capturedAt : CMTime(value: 10 + Int64(sequence), timescale: 60)
                    try encoder.encode(pixelBuffer, time: try timeline.next(encoderID: encoderID, time: time),
                                       sequence: sequence, forceKeyFrame: forceKeyFrame)
                    try encoder.completePendingFrames()
                    guard done.wait(timeout: deadline) == .success else { throw VideoCheckFailure("Encoder callback timed out") }
                    let (packets, errors) = outputs.snapshot
                    try require(errors == 0, "Encoder failed during recovery")
                    guard let packet = packets.last, packet.sequence == sequence else { continue }
                    let idr = try MediaFrame.containsIDR(packet.avcc)
                    if forceKeyFrame {
                        try require(idr && packet.hasParameterSets, "Forced recovery did not produce a parameter-set IDR")
                        return packet
                    }
                    if !idr { return packet }
                }
                throw VideoCheckFailure("Expected recovery frame was not produced within eight submissions")
            }
            _ = try nextFrame(forceKeyFrame: true)
            try encoder.updateEncodingParameters(settings: StreamSettings(framesPerSecond: 60, megabits: 20))
            try require(encoder.realTimeMode == false, "In-place 60 fps parameter update kept real-time throttling")
            let recovery = try nextFrame(forceKeyFrame: true)
            _ = try nextFrame(forceKeyFrame: false)
            let decoder = VideoDecoder()
            for packet in outputs.snapshot.0 where packet.sequence >= recovery.sequence {
                decoder.decode(packet) { outputs.decoded($0); done.signal() }
                try require(done.wait(timeout: .now() + 10) == .success, "Post-recovery stream did not decode")
            }
            try require(outputs.snapshot.1 == 0, "Decoded frames after in-place parameter update had errors")
        }

        run("Media recovery reuses a healthy running encoder across in-flight submissions and fences old callbacks") {
            var pixelBuffer: CVPixelBuffer?
            let status = CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &pixelBuffer)
            guard status == kCVReturnSuccess, let pixelBuffer else { throw VideoCheckFailure("Could not create an offline video buffer") }
            var flow = VideoFrameFlow()
            var timing = VideoEncodeTiming()
            var timeline = VideoPresentationTimeline()
            let encoderID = UUID()
            let initial = flow.begin(at: 0, maximumConcurrentEncodes: 2)!
            _ = flow.encoded(initial.sequence, at: 0.001)
            let inFlight = flow.begin(at: 0.002, maximumConcurrentEncodes: 2)!
            _ = timing.begin(encoderID: encoderID, sequence: inFlight.sequence, at: 0.002)
            try require(!flow.encoding.isEmpty, "Expected an in-flight frame before media recovery")
            timing.cancel()
            flow.prepareMediaRecovery()
            flow.requestMediaRecoveryFrame()
            let recovery = flow.begin(at: 0.003, maximumConcurrentEncodes: 2)!
            _ = timing.begin(encoderID: encoderID, sequence: recovery.sequence, at: 0.003)
            try require(timing.complete(encoderID: encoderID, sequence: inFlight.sequence, at: 0.004) == nil,
                        "In-flight pre-recovery frame polluted post-recovery encode timing")
            let encoder = try VideoEncoder(width: 64, height: 64, settings: StreamSettings(framesPerSecond: 60, megabits: 12))
            let done = DispatchSemaphore(value: 0)
            let lock = NSLock()
            var acceptedPackets: [VideoPacket] = []
            encoder.onOutput = { result in
                lock.withLock {
                    if case .success(let packet) = result,
                       flow.complete(.init(sequence: packet.sequence, packet: packet, callbackAt: 0.005, duration: 0.002, diagnostic: nil)) {
                        while let (frame, completed) = flow.takeCompleted(), let output = completed.packet {
                            if flow.encoded(frame.sequence, at: 0.005) { acceptedPackets.append(output) }
                        }
                    }
                }
                done.signal()
            }
            encoder.onDropped = { _ in done.signal() }
            defer { encoder.stop() }
            let capturedAt = CMTime(value: 1, timescale: 60)
            try encoder.encode(pixelBuffer, time: try timeline.next(encoderID: encoderID, time: capturedAt),
                               sequence: inFlight.sequence, forceKeyFrame: true)
            try encoder.encode(pixelBuffer, time: try timeline.next(encoderID: encoderID, time: capturedAt),
                               sequence: recovery.sequence, forceKeyFrame: recovery.forceKeyFrame)
            try encoder.completePendingFrames()
            for _ in 0..<2 {
                guard done.wait(timeout: .now() + 10) == .success else { throw VideoCheckFailure("Encoder callback timed out") }
            }
            let accepted = lock.withLock { acceptedPackets }
            try require(accepted.map(\.sequence) == [recovery.sequence],
                        "Pre-recovery callback leaked past VideoFrameFlow on the reused encoder: \(accepted.map(\.sequence))")
            let isIDR = try MediaFrame.containsIDR(accepted[0].avcc)
            try require(accepted[0].hasParameterSets && isIDR,
                        "Reused encoder recovery frame was not a standalone IDR")
        }

        run("TimeBudgetFrameDropper normalizes standard refresh rates, filters empty dirtyRects, and paces bursts") {
            try require(TimeBudgetFrameDropper.normalizedFramesPerSecond(29) == 30, "29 fps should snap to 30 fps")
            try require(TimeBudgetFrameDropper.normalizedFramesPerSecond(61) == 60, "61 fps should snap to 60 fps")
            try require(TimeBudgetFrameDropper.normalizedFramesPerSecond(118) == 120, "118 fps should snap to 120 fps")
            try require(TimeBudgetFrameDropper.normalizedFramesPerSecond(143) == 144, "143 fps should snap to 144 fps")
            try require(TimeBudgetFrameDropper.normalizedFramesPerSecond(15) == 15, "15 fps should remain 15 fps")
            try require(TimeBudgetFrameDropper.normalizedFramesPerSecond(75) == 75, "75 fps should remain 75 fps")

            try require(TimeBudgetFrameDropper.hasDirtyRegions(nil), "Missing attachments should default to dirty")
            try require(TimeBudgetFrameDropper.hasDirtyRegions([[:]]), "Missing dirtyRects key should default to dirty")
            try require(!TimeBudgetFrameDropper.hasDirtyRegions([[.dirtyRects: [NSDictionary]()]]),
                        "Empty dirtyRects array should be detected as static")
            let zeroRect = CGRect.zero.dictionaryRepresentation as NSDictionary
            try require(!TimeBudgetFrameDropper.hasDirtyRegions([[.dirtyRects: [zeroRect]]]),
                        "Zero-sized dirtyRect should be detected as static")
            let nonEmptyRect = CGRect(x: 10, y: 12, width: 64, height: 32).dictionaryRepresentation as NSDictionary
            try require(TimeBudgetFrameDropper.hasDirtyRegions([[.dirtyRects: [zeroRect, nonEmptyRect]]]),
                        "Non-empty dirtyRect should be detected as changed")

            var dropper = TimeBudgetFrameDropper()
            let first = dropper.shouldSubmit(at: 1.0, framesPerSecond: 60, forceKeyFrame: false, isRefinement: false)
            try require(first.allow && first.retryAfter == nil, "First frame should always be allowed")
            let burst = dropper.shouldSubmit(at: 1.005, framesPerSecond: 60, forceKeyFrame: false, isRefinement: false)
            try require(!burst.allow && (burst.retryAfter ?? 0) > 0.008,
                        "Burst frame arriving after 5ms at 60fps should be held with a retry delay")
            let forced = dropper.shouldSubmit(at: 1.006, framesPerSecond: 60, forceKeyFrame: true, isRefinement: false)
            try require(forced.allow && forced.retryAfter == nil, "Forced keyframe must bypass the time-budget gate")
            let refine = dropper.shouldSubmit(at: 1.008, framesPerSecond: 60, forceKeyFrame: false, isRefinement: true)
            try require(refine.allow && refine.retryAfter == nil && dropper.lastSubmittedAt == 1.006,
                        "Static refinement pass must bypass the time-budget gate without shifting capture submission timestamp")
            let onTime = dropper.shouldSubmit(at: 1.021, framesPerSecond: 60, forceKeyFrame: false, isRefinement: false)
            try require(onTime.allow && onTime.retryAfter == nil,
                        "Frame arriving after the 85% budget interval should be allowed")

            var ptsDropper = TimeBudgetFrameDropper()
            let ptsFirst = ptsDropper.shouldSubmit(at: 2.003, sampleSeconds: 2.000_00, framesPerSecond: 60,
                                                   forceKeyFrame: false, isRefinement: false)
            let ptsJittered = ptsDropper.shouldSubmit(at: 2.016, sampleSeconds: 2.016_67, framesPerSecond: 60,
                                                      forceKeyFrame: false, isRefinement: false)
            try require(ptsFirst.allow && ptsJittered.allow && ptsJittered.retryAfter == nil,
                        "Hardware VSync capture with 16.67 ms PTS delta was falsely held due to queue jitter")
        }

        run("ScreenStreamer 4:4:4 configuration selects BGRA without YCbCr colorMatrix and tracks progressive refinement passes") {
            let cfg420 = ScreenStreamer.configuration(width: 2560, height: 1440, settings: .init(framesPerSecond: 60, megabits: 12),
                                                      chromaSubsampling: .yuv420, colorSpace: .sRGB)
            try require(cfg420.pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                        && cfg420.colorSpaceName == CGColorSpace.sRGB,
                        "4:2:0 sRGB configuration changed pixelFormat or colorSpaceName")

            let cfg444 = ScreenStreamer.configuration(width: 2560, height: 1440, settings: .init(framesPerSecond: 60, megabits: 12),
                                                      chromaSubsampling: .yuv444, colorSpace: .displayP3)
            try require(cfg444.pixelFormat == kCVPixelFormatType_32BGRA
                        && cfg444.colorSpaceName == CGColorSpace.displayP3
                        && !cfg444.capturesAudio,
                        "4:4:4 Display P3 configuration did not use BGRA + displayP3 + default capturesAudio=false")

            let cfgAudio = ScreenStreamer.configuration(width: 1920, height: 1080, settings: .init(framesPerSecond: 60, megabits: 8),
                                                        includesCursor: false, capturesAudio: true)
            try require(cfgAudio.capturesAudio
                        && !cfgAudio.showsCursor
                        && cfgAudio.excludesCurrentProcessAudio
                        && cfgAudio.sampleRate == RemoteAudioControl.sampleRate
                        && cfgAudio.channelCount == RemoteAudioControl.channels,
                        "Audio-enabled cursor-excluded SCStreamConfiguration did not set showsCursor=false and 48 kHz 2ch")

            var refine = StaticFrameRefinement()
            try require(refine.nextPassNumber == nil, "Idle StaticFrameRefinement reported a pass number")
            refine.encoded(bytes: 50_000, keyFrame: true, budgetBytes: 20_000, at: 10.0)
            for expectedPass in 1...4 {
                try require(refine.nextPassNumber == expectedPass, "Expected refinement pass \(expectedPass), got \(String(describing: refine.nextPassNumber))")
                let params = VideoEncoder.refinementParameters(for: StreamSettings(framesPerSecond: 60, megabits: 12), pass: expectedPass)
                try require(params.expectedFPS == 15 && params.megabits == 24 && params.quality > 0.8 && params.quality <= 0.96,
                            "Unexpected refinement boost parameters on pass \(expectedPass): \(params)")
                refine.refined(at: 10.0 + Double(expectedPass))
            }
            try require(refine.nextPassNumber == nil && refine.remaining == 0, "Completed refinement schedule still had passes")
        }

        print("Video pipeline checks: \(passed) passed, \(failed) failed")
        if failed != 0 { exit(1) }
    }
}
