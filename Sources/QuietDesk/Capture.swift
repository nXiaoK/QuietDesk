import AppKit
import CoreImage
import Darwin
import ScreenCaptureKit
import QuietDeskCore

// Encoder and acknowledgement state share one queue with the capture pump.
struct VideoFrameFlow {
    static func maximumOutstandingFrames(for settings: StreamSettings, receiverLimit: Int?) -> Int {
        guard let receiverLimit else { return MediaBufferLimits.legacyFrameWindow }
        if receiverLimit > MediaBufferLimits.receiveFrameWindow {
            return min(MediaBufferLimits.maximumDynamicFrameWindow, receiverLimit)
        }
        return min(receiverLimit, settings.framesPerSecond >= 60 ? MediaBufferLimits.receiveFrameWindow : 4)
    }
    struct Encoding {
        let sequence: UInt32
        let startedAt: TimeInterval
        let forceKeyFrame: Bool
        let recoveringDrops: Bool
        let isRefinement: Bool
        var referenceResult: ((UInt32?) -> Void)?
        var canRetryReference = false
    }
    struct Completion {
        let sequence: UInt32
        let packet: VideoPacket?
        let callbackAt: TimeInterval
        let duration: TimeInterval?
        let diagnostic: PerformanceDiagnostics.Token?
        var encodingDiagnostic: PerformanceDiagnostics.Token? = nil
    }
    private(set) var sequence: UInt32
    private(set) var encoding: [Encoding] = []
    private var completed: [UInt32: Completion] = [:]
    private(set) var waiting: [UInt32: TimeInterval] = [:]
    private var requiredKeyFrame = true
    private var recoveringDrops = false
    var forceKeyFrame: Bool { requiredKeyFrame || recoveringDrops }
    private(set) var encodingFailed = false
    private var consecutiveDrops = 0
    private var firstDropAt: TimeInterval = 0
    private var lastOutputAt: TimeInterval?
    private var lastRepairAt: TimeInterval?
    private(set) var mediaHold = false
    private(set) var mediaRecoveryFrameEncoded = false
    private(set) var firstFrameConfirmed = false
    private(set) var retryingOversizedRelayIDR = false
    private var mediaRecoveryRequested = false
    private var mediaRecoveryIssued = false
    // A new media transaction fences the old encoder callbacks every few seconds.
    // Count time waiting for actual output across retries, excluding preparation and commit.
    private var recoveryOutputRequestedAt: TimeInterval?
    private var previousRecoveryWait: TimeInterval = 0

    // A dropped recovery IDR restores the original permit. When the screen
    // goes idle there may be no new capture to consume it. Never produce a
    // prediction, or another IDR after success, while awaiting commit.
    var allowsLastCaptureRetry: Bool {
        !mediaHold || (mediaRecoveryRequested && requiredKeyFrame)
    }

    init(sequence: UInt32 = 0) { self.sequence = sequence }

    var isIdle: Bool { encoding.isEmpty && waiting.isEmpty }
    var outstanding: Int { encoding.count + waiting.count }
    var allowsDrainedPrediction: Bool {
        isIdle && lastOutputAt != nil && !mediaHold && !requiredKeyFrame && !encodingFailed
    }

    func isWaitingForReceiverCredit(maximumConcurrentEncodes: Int, maximumOutstandingFrames: Int) -> Bool {
        !mediaHold && !encodingFailed && !waiting.isEmpty
            && encoding.count < maximumConcurrentEncodes && outstanding >= maximumOutstandingFrames
    }

    mutating func begin(at now: TimeInterval, maximumConcurrentEncodes: Int = 1,
                        maximumOutstandingFrames: Int = MediaBufferLimits.legacyFrameWindow,
                        isRefinement: Bool = false, deferDropRecovery: Bool = false) -> Encoding? {
        // Encoding and completed-but-not-yet-delivered output share the bounded credit window.
        // A forced IDR is serialized so its drop cannot leave an already-submitted P frame behind it.
        guard !encodingFailed, encoding.count < min(2, max(1, maximumConcurrentEncodes)),
              outstanding < maximumOutstandingFrames,
              !encoding.contains(where: { $0.forceKeyFrame || $0.canRetryReference }), !forceKeyFrame || encoding.isEmpty,
              !isRefinement || encoding.isEmpty,
              !mediaHold || mediaRecoveryRequested else { return nil }
        repeat { sequence &+= 1 } while waiting[sequence] != nil || encoding.contains(where: { $0.sequence == sequence })
        let automatic = recoveringDrops && !requiredKeyFrame && !deferDropRecovery
        let frame = Encoding(sequence: sequence, startedAt: now, forceKeyFrame: requiredKeyFrame || automatic,
                             recoveringDrops: automatic, isRefinement: isRefinement)
        encoding.append(frame)
        if frame.recoveringDrops { lastRepairAt = now }
        requiredKeyFrame = false
        recoveringDrops = false
        if mediaHold { mediaRecoveryRequested = false }
        return frame
    }

    // A submission is not yet a refresh. VT may drop it locally, in which
    // case the media queue must not wait for a packet that will never exist.
    // The result is enqueued before onFrame, on that same serial queue.
    mutating func awaitReferenceOutput(_ result: @escaping (UInt32?) -> Void, retryOnDrop: Bool = false) {
        guard encoding.count == 1, !encoding[0].forceKeyFrame, encoding[0].referenceResult == nil else {
            result(nil)
            return
        }
        encoding[0].referenceResult = result
        encoding[0].canRetryReference = retryOnDrop
        // Let the media coordinator own this repair, including its IDR fallback.
        lastRepairAt = encoding[0].startedAt
    }

    // A locally dropped refresh still owns its reservation during a single
    // short wait. Cancellation resolves the original callback as usual. A
    // stale timer cannot consume a later refresh or report a second result.
    mutating func takeReferenceRetry(_ number: UInt32) -> ((UInt32?) -> Void)? {
        guard encoding.count == 1, encoding[0].sequence == number,
              encoding[0].canRetryReference, let result = encoding[0].referenceResult else { return nil }
        encoding[0].referenceResult = nil
        _ = dropped(number)
        return result
    }

    // Callback processing may reach the capture queue out of order. At most two results are retained,
    // and their reservations remain occupied until the head is delivered or dropped.
    mutating func complete(_ result: Completion) -> Bool {
        guard !encodingFailed, encoding.contains(where: { $0.sequence == result.sequence }), completed[result.sequence] == nil else { return false }
        completed[result.sequence] = result
        return true
    }

    mutating func takeCompleted() -> (Encoding, Completion)? {
        guard let first = encoding.first, let result = completed.removeValue(forKey: first.sequence) else { return nil }
        return (first, result)
    }

    mutating func encoded(_ number: UInt32, at now: TimeInterval) -> Bool {
        guard let frame = encoding.first, frame.sequence == number else { return false }
        encoding.removeFirst(); completed.removeValue(forKey: number)
        lastOutputAt = now
        if frame.forceKeyFrame { lastRepairAt = now }
        // A second reservation may already have produced a good prediction.
        // It can cancel a speculative repair, never an explicit keyframe.
        recoveringDrops = false
        consecutiveDrops = 0
        waiting[number] = now
        if mediaHold {
            mediaRecoveryFrameEncoded = true
            resetRecoveryWait()
        }
        frame.referenceResult?(number)
        return true
    }

    mutating func dropped(_ number: UInt32, lowRateMotion: Bool = false,
                          oneMbpsScreen: Bool = false) -> Bool {
        guard let frame = encoding.first, frame.sequence == number else { return false }
        encoding.removeFirst(); completed.removeValue(forKey: number)
        // An optional still pass cannot start a loss streak when all earlier
        // output has drained. Preserve actual capture losses and all recovery.
        if oneMbpsScreen, frame.isRefinement, !frame.forceKeyFrame, consecutiveDrops == 0,
           lastOutputAt != nil, waiting.isEmpty, !mediaHold, frame.referenceResult == nil { return true }
        if consecutiveDrops == 0 { firstDropAt = frame.startedAt }
        consecutiveDrops = min(consecutiveDrops + 1, 3)
        // A VT rate-control drop creates no missing reference at the viewer.
        // Give predictions a chance to resume. Repeated large IDRs otherwise
        // consume the entire one-second rate window and cause more drops.
        if frame.forceKeyFrame {
            if !frame.recoveringDrops { requiredKeyFrame = true }
        } else if consecutiveDrops >= 3,
                  // Time waiting for sender credit was not an encoding outage.
                  // Give motion a short run of submissions after a long drain.
                  !oneMbpsScreen || !lowRateMotion || frame.startedAt - firstDropAt >= 0.20,
                  lastOutputAt.map({ frame.startedAt - $0 >= (lowRateMotion ? 0.50 : 0.20) }) ?? true,
                  lastRepairAt.map({ frame.startedAt - $0 >= 1 }) ?? true {
            recoveringDrops = true
        }
        if mediaHold { mediaRecoveryRequested = true }
        frame.referenceResult?(nil)
        return true
    }

    mutating func acknowledge(_ number: UInt32, legacyViewer: Bool = false) -> Bool {
        guard waiting.removeValue(forKey: number) != nil else { return false }
        // MediaSession also returns credits for packets it never sent. Only a
        // matching legacy viewer ACK or a committed media stream proves delivery.
        if legacyViewer && !mediaHold { firstFrameConfirmed = true }
        return true
    }

    mutating func requestKeyFrame() { requiredKeyFrame = true }
    mutating func resetRecoveryWait() {
        recoveryOutputRequestedAt = nil
        previousRecoveryWait = 0
    }

    mutating func cancelEncoding() {
        resetRecoveryWait()
        for frame in encoding { frame.referenceResult?(nil) }
        encoding.removeAll()
        completed.removeAll()
    }
    mutating func failEncoding() { cancelEncoding(); encodingFailed = true }

    mutating func prepareMediaRecovery(at now: TimeInterval = SessionClock.now) {
        let elapsed = previousRecoveryWait + (recoveryOutputRequestedAt.map { max(0, now - $0) } ?? 0)
        suspendMediaFrames()
        encodingFailed = false
        previousRecoveryWait = elapsed
    }

    // Suspending a stream stops an in-flight recovery without waiting for a frame
    // boundary. Discard its permits and callbacks, but keep any encoder failure
    // until a new recovery has actually replaced the broken encoder.
    mutating func suspendMediaFrames() {
        cancelEncoding()
        retryingOversizedRelayIDR = false
        waiting.removeAll()
        requiredKeyFrame = true
        recoveringDrops = false
        lastOutputAt = nil
        lastRepairAt = nil
        consecutiveDrops = 0
        mediaHold = true
        mediaRecoveryRequested = false
        mediaRecoveryIssued = false
        mediaRecoveryFrameEncoded = false
    }

    mutating func requestMediaRecoveryFrame(at now: TimeInterval = SessionClock.now) {
        guard mediaHold, !mediaRecoveryIssued else { return }
        mediaRecoveryIssued = true
        mediaRecoveryRequested = true
        recoveryOutputRequestedAt = now
    }

    // An eight-second transaction also has to carry headers, parity and
    // feedback. Retry at most once, before handing the IDR to the sender.
    mutating func retryOversizedRelayIDR(_ number: UInt32, bytes: Int, settings: StreamSettings) -> Bool {
        guard mediaHold, !retryingOversizedRelayIDR, encoding.first?.forceKeyFrame == true,
              let kbps = settings.relayVideoKbpsV1, (1...999).contains(kbps),
              bytes > kbps * 125 * 7, dropped(number) else { return false }
        retryingOversizedRelayIDR = true
        return true
    }

    @discardableResult
    mutating func resumeMediaFrames() -> Bool {
        guard mediaHold, mediaRecoveryFrameEncoded else { return false }
        firstFrameConfirmed = true
        mediaHold = false
        retryingOversizedRelayIDR = false
        mediaRecoveryRequested = false
        mediaRecoveryIssued = false
        return true
    }

    func stalled(at now: TimeInterval) -> String? {
        guard !encodingFailed else { return nil }
        if let started = recoveryOutputRequestedAt, previousRecoveryWait + (now - started) > 90 {
            return "视频恢复累计超过 90 秒未产生关键帧"
        }
        if let oldest = encoding.first?.startedAt, now - oldest > 90 { return "视频编码超过 90 秒无输出" }
        if let oldest = waiting.values.min(), now - oldest > 90 { return "视频解码确认超过 90 秒未返回" }
        return nil
    }
}

// The last capture may be the only copy of the final page position. A normal
// encoder drop consumes it without producing a packet (and therefore no ACK).
// Keep only a deadline, never a second capture buffer or a queue of old frames.
struct LastCaptureRetry {
    private static let delays: [TimeInterval] = [0.07, 0.14, 0.25, 0.45]
    // A full-chroma rate window can drop the last change even after the
    // network queue drains. Fit two more opportunities into the same second.
    private static let fullChromaDelays: [TimeInterval] = [0.05, 0.075, 0.10, 0.14, 0.18, 0.40]
    // If the sender has drained by the second retry, divide the next
    // 240 ms evenly. Keep the existing 365, 545 and 945 ms slots.
    private static let drainedChromaDelays: [TimeInterval] = [0.05, 0.075, 0.06, 0.06, 0.06, 0.06, 0.18, 0.40]
    // A local drop leaves the reference chain intact. At 1 Mbps a single
    // prediction can spend most of a 250 ms interval on the wire. Split the
    // last wait and keep the same 230 ms prediction and 680 ms fallback.
    private static let predictionDelays: [TimeInterval] = [0.04, 0.07, 0.12, 0.45]
    private static let oneMbpsDelays: [TimeInterval] = [0.04, 0.07, 0.06, 0.06, 0.45]
    private(set) var dueAt: TimeInterval?
    private(set) var attempts = 0
    private var predictionSlots = 0
    private var splitPredictionWait = false
    private(set) var fullChroma = false
    private var drainedChroma = false

    var preferPrediction: Bool { attempts < predictionSlots }

    // A short pause can trigger a retry before the next scroll input.
    // Keep the live prediction grace while another cheap retry remains.
    // After the last one, allow the normal IDR fallback for a still page.
    var allowsMotionGrace: Bool { attempts == 0 || preferPrediction }

    // A rate-controlled drop leaves the remote reference intact. At 2–4 Mbps
    // a full-chroma IDR can use the next 200 ms of bandwidth on its own.
    // Give only fresh predictions the existing live motion grace. Retained
    // frames and explicit recovery keep their own deadlines.
    func allowsFullChromaGrace(for frame: VideoFrameFlow.Encoding, settings: StreamSettings,
                               pixels: Int, codec: VideoCodec?, chroma: VideoChromaSubsampling?, hdr: Bool) -> Bool {
        attempts == 0 && !frame.isRefinement && !frame.forceKeyFrame && frame.referenceResult == nil
            && (2...4).contains(settings.megabits) && settings.framesPerSecond >= 30 && pixels >= 1920 * 1080
            && codec == .hevc && chroma == .yuv444 && !hdr
    }

    mutating func schedule(at now: TimeInterval, isRefinement: Bool, hasNewerFrame: Bool,
                           predictionMbps: Int? = nil, fullChromaMotion: Bool = false,
                           drainedPrediction: Bool = false) -> Bool {
        guard now.isFinite, !isRefinement, !hasNewerFrame, dueAt == nil else { return false }
        if attempts == 0 { fullChroma = fullChromaMotion }
        if fullChroma && attempts == 2 { drainedChroma = drainedPrediction }
        let delays: [TimeInterval]
        // A live rate change must not split the same wait twice or skip
        // its second half. Priority still follows the current frame.
        if attempts == 2 { splitPredictionWait = predictionMbps == 1 }
        if splitPredictionWait {
            delays = Self.oneMbpsDelays
        } else if predictionMbps != nil {
            delays = Self.predictionDelays
        } else if fullChroma {
            delays = drainedChroma ? Self.drainedChromaDelays : Self.fullChromaDelays
        } else {
            delays = Self.delays
        }
        guard attempts < delays.count else { return false }
        predictionSlots = predictionMbps == nil ? 0 : delays.count - 1
        dueAt = now + delays[attempts]
        return true
    }

    func canUseDrainedBudget(flow: VideoFrameFlow) -> Bool {
        guard fullChroma, dueAt != nil, attempts >= 1, flow.isIdle, !flow.mediaHold else { return false }
        // Only defer an automatic replacement for this exact retained frame.
        // An explicit IDR and both late attempts keep their normal priority.
        return !flow.forceKeyFrame || (drainedChroma && attempts < Self.drainedChromaDelays.count - 2
                                      && flow.allowsDrainedPrediction)
    }

    mutating func submitted() {
        guard dueAt != nil else { return }
        dueAt = nil
        attempts += 1
    }
}

// ScreenCaptureKit sends nothing more once the screen stops changing, so its last frame keeps the quality rate
// control could give it: a keyframe or a frame in motion is often soft. Re-encoding that unchanged picture a few
// times lets the encoder sharpen it; every new frame postpones the next pass until the screen is still again.
struct StaticFrameRefinement {
    static let delays: [TimeInterval] = [0.25, 0.25, 0.5, 1]
    static func frameBudgetBytes(for settings: StreamSettings) -> Int {
        settings.videoKbps * 125 / max(1, min(settings.framesPerSecond, 60))
    }

    private(set) var remaining = 0
    private(set) var dueAt: TimeInterval?
    private var scrollDistance = 0
    private var deferredForScroll = false
    private var followsPrediction = false
    private var previousMSE: Double?
    private var extraPasses = 0
    private static let targetMSE = 255.0 * 255.0 / pow(10.0, 45.0 / 10)
    private static let minimumGain = pow(10.0, 0.3 / 10)

    /// A captured frame left the encoder. A keyframe, or one using at least half the per-frame budget, earns a
    /// full set of passes; a small change keeps the passes left and only waits for stillness again.
    mutating func encoded(bytes: Int, keyFrame: Bool, budgetBytes: Int, at now: TimeInterval,
                          scrollDisplacement: Int? = nil, height: Int = 0) {
        // A keyframe already has its own startup budget. Only extend refinement
        // after motion prediction, where tighter pacing can leave detail behind.
        followsPrediction = !keyFrame
        previousMSE = nil
        extraPasses = 0
        // Once a full viewport has scrolled through, the newly exposed text
        // is already sharp. Re-encoding a stale HEVC reference would blur it.
        if let scrollDisplacement, height > 0 {
            if abs(scrollDistance) < height { scrollDistance += scrollDisplacement }
            if abs(scrollDistance) >= height { remaining = 0; dueAt = nil; return }
        } else {
            scrollDistance = 0
        }
        if keyFrame || bytes >= max(1, budgetBytes / 2) { remaining = Self.delays.count }
        schedule(at: now)
    }

    // A scroll can spend less than half the usual budget even on its last
    // frame. Let the normal stillness timer sharpen the retained picture.
    mutating func noteScroll() { remaining = Self.delays.count }

    // A zero-delta gesture start can precede the first changed image by an input
    // retransmission. Give it one opportunity to displace this optional pass.
    mutating func deferForScroll(at now: TimeInterval) -> Bool {
        guard now.isFinite, !deferredForScroll, let dueAt, dueAt < now + 0.18 else { return false }
        deferredForScroll = true
        self.dueAt = now + 0.18
        return true
    }

    /// A pass left the encoder.
    mutating func refined(at now: TimeInterval, lumaMSE: Double? = nil) {
        // Keep the regular pass budget while a soft picture is still improving.
        // Charge the extra attempt when scheduled, even if VT drops it.
        if followsPrediction, let mse = lumaMSE, remaining > 0 {
            let improving = previousMSE.map { $0 >= mse * Self.minimumGain } ?? true
            previousMSE = mse
            if mse > Self.targetMSE, improving, extraPasses < 6, now.isFinite {
                extraPasses += 1
                deferredForScroll = false
                dueAt = now + Self.delays[0]
                return
            }
        }
        remaining = max(0, remaining - 1)
        schedule(at: now)
    }

    /// A dropped capture still has a retained picture to refine; only a dropped pass uses an attempt.
    mutating func dropped(isRefinement: Bool, at now: TimeInterval) {
        if isRefinement { remaining = max(0, remaining - 1) }
        schedule(at: now)
    }

    func isDue(at now: TimeInterval) -> Bool { dueAt.map { now + 0.001 >= $0 } ?? false }

    /// 1-based pass index (1...delays.count) for the next scheduled static refinement pass.
    var nextPassNumber: Int? { remaining > 0 ? (Self.delays.count - remaining + 1) : nil }

    /// A pass was handed to the encoder, or a new capture replaced the picture; its output schedules the next.
    mutating func wait() { dueAt = nil }

    mutating func cancel() { self = Self() }

    private mutating func schedule(at now: TimeInterval) {
        deferredForScroll = false
        dueAt = remaining > 0 && now.isFinite ? now + Self.delays[Self.delays.count - remaining] : nil
    }
}

struct TimeBudgetFrameDropper {
    static let standardFrameRates = [30, 60, 90, 120, 144, 240]
    private(set) var lastSubmittedAt: TimeInterval?
    private(set) var lastSubmittedSampleSeconds: TimeInterval?

    static func normalizedFramesPerSecond(_ fps: Int) -> Int {
        let clamped = max(1, fps)
        if let standard = standardFrameRates.first(where: { abs($0 - clamped) <= 2 }) {
            return standard
        }
        return clamped
    }

    static func minimumInterval(framesPerSecond: Int) -> TimeInterval {
        (1.0 / Double(normalizedFramesPerSecond(framesPerSecond))) * 0.85
    }

    static func hasDirtyRegions(_ attachments: [[SCStreamFrameInfo: Any]]?) -> Bool {
        guard let rawRects = attachments?.first?[.dirtyRects] else { return true }
        guard let rects = rawRects as? [NSDictionary] else { return true }
        return rects.contains { dictionary in
            guard let rect = CGRect(dictionaryRepresentation: dictionary as CFDictionary) else { return false }
            return !rect.isEmpty && rect.width > 0 && rect.height > 0
        }
    }

    func retryDelay(at now: TimeInterval, sampleSeconds: TimeInterval? = nil,
                    framesPerSecond: Int, forceKeyFrame: Bool, isRefinement: Bool) -> TimeInterval? {
        guard now.isFinite, !forceKeyFrame, !isRefinement,
              let last = lastSubmittedAt, now >= last else { return nil }
        let interval = Self.minimumInterval(framesPerSecond: framesPerSecond)
        let elapsed = now - last
        guard elapsed + 0.000_5 < interval else { return nil }
        if let sampleSeconds, sampleSeconds.isFinite,
           let lastSample = lastSubmittedSampleSeconds, sampleSeconds > lastSample,
           sampleSeconds - lastSample + 0.000_5 >= interval, elapsed >= interval * 0.5 {
            return nil
        }
        return max(0.001, interval - elapsed)
    }

    mutating func recordSubmission(at now: TimeInterval, sampleSeconds: TimeInterval? = nil, isRefinement: Bool) {
        if !isRefinement, now.isFinite {
            lastSubmittedAt = now
            lastSubmittedSampleSeconds = sampleSeconds?.isFinite == true ? sampleSeconds : nil
        }
    }

    mutating func shouldSubmit(at now: TimeInterval, sampleSeconds: TimeInterval? = nil,
                               framesPerSecond: Int, forceKeyFrame: Bool,
                               isRefinement: Bool) -> (allow: Bool, retryAfter: TimeInterval?) {
        if let delay = retryDelay(at: now, sampleSeconds: sampleSeconds, framesPerSecond: framesPerSecond,
                                  forceKeyFrame: forceKeyFrame, isRefinement: isRefinement) {
            return (false, delay)
        }
        recordSubmission(at: now, sampleSeconds: sampleSeconds, isRefinement: isRefinement)
        return (true, nil)
    }

    mutating func reset() {
        lastSubmittedAt = nil
        lastSubmittedSampleSeconds = nil
    }
}

struct VideoEncodeTiming {
    private var encoderID: UUID?
    private var started: [UInt32: TimeInterval] = [:]
    private var lastCompletedAt: TimeInterval?

    @discardableResult
    mutating func begin(encoderID: UUID, sequence: UInt32, at now: TimeInterval) -> Bool {
        guard now.isFinite else { return false }
        if self.encoderID != encoderID {
            self.encoderID = encoderID; started.removeAll(); lastCompletedAt = nil
        }
        guard started.count < 2, started[sequence] == nil else { return false }
        started[sequence] = now
        return true
    }

    mutating func complete(encoderID: UUID, sequence: UInt32, at now: TimeInterval) -> TimeInterval? {
        guard self.encoderID == encoderID, let beganAt = started.removeValue(forKey: sequence) else { return nil }
        let duration = now - beganAt
        return duration.isFinite && duration >= 0 ? duration : nil
    }

    // Called in submission order. The diagnostic latency includes the encoder's queue; adaptation
    // needs its sustained output time, excluding time already accounted for by the previous frame.
    mutating func serviceDuration(encoderID: UUID, latency: TimeInterval, completedAt: TimeInterval) -> TimeInterval? {
        guard self.encoderID == encoderID, latency.isFinite, latency >= 0, completedAt.isFinite else { return nil }
        let duration = min(latency, max(0, completedAt - (lastCompletedAt ?? (completedAt - latency))))
        lastCompletedAt = max(lastCompletedAt ?? completedAt, completedAt)
        return duration
    }

    mutating func cancel(encoderID: UUID? = nil) {
        if encoderID == nil || self.encoderID == encoderID {
            self.encoderID = nil; started.removeAll(); lastCompletedAt = nil
        }
    }
}

// SCK timestamps and retained-frame replays share one encoder timeline. A late capture after a replay
// may be older than the last submission; advancing only that timestamp preserves VT's strict ordering.
struct VideoPresentationTimeline {
    private var encoderID: UUID?
    private var lastSubmitted: CMTime?

    mutating func next(encoderID: UUID, time: CMTime) throws -> CMTime {
        guard time.isNumeric else { throw DeskError.invalid("视频帧时间戳无效") }
        if self.encoderID != encoderID { self.encoderID = encoderID; lastSubmitted = nil }
        var next = time
        if let lastSubmitted, CMTimeCompare(next, lastSubmitted) <= 0 {
            next = CMTimeAdd(lastSubmitted, CMTime(value: 1, timescale: 1_000_000))
            guard next.isNumeric, CMTimeCompare(next, lastSubmitted) > 0 else { throw DeskError.invalid("视频帧时间戳无法递增") }
        }
        lastSubmitted = next
        return next
    }
}

// displayTime is in mach absolute ticks; PTS is compared only with other SCK sample timestamps.
struct CursorCaptureGate {
    private(set) var included: Bool
    private(set) var needsFreshFrame = false
    private(set) var requestID: UUID?
    private(set) var configurationApplied = false
    private var presentationWatermark: CMTime?
    private var minimumPresentationTime: CMTime?
    private var minimumDisplayTime: UInt64?
    private var expectedDimensions: (Int, Int)?

    init(included: Bool = true) {
        self.included = included
    }

    @discardableResult
    mutating func request(included: Bool, id: UUID = UUID()) -> UUID {
        self.included = included
        needsFreshFrame = true
        requestID = id
        configurationApplied = false
        minimumPresentationTime = nil
        minimumDisplayTime = nil
        expectedDimensions = nil
        return id
    }

    mutating func arm(id: UUID, afterDisplayTime: UInt64, width: Int, height: Int) -> Bool {
        guard requestID == id, needsFreshFrame, width > 0, height > 0 else { return false }
        configurationApplied = true
        minimumPresentationTime = presentationWatermark
        minimumDisplayTime = afterDisplayTime
        expectedDimensions = (width, height)
        return true
    }

    mutating func observe(_ sample: CMSampleBuffer, displayTime: UInt64?) -> (retain: Bool, completed: UUID?) {
        let time = CMSampleBufferGetPresentationTimeStamp(sample)
        if time.isNumeric, presentationWatermark.map({ CMTimeCompare(time, $0) > 0 }) ?? true {
            presentationWatermark = time
        }
        guard needsFreshFrame else { return (true, nil) }
        guard let id = requestID, configurationApplied, time.isNumeric,
              minimumPresentationTime.map({ CMTimeCompare(time, $0) > 0 }) ?? true,
              let minimumDisplayTime, let displayTime, displayTime > minimumDisplayTime,
              let expectedDimensions, let image = CMSampleBufferGetImageBuffer(sample),
              CVPixelBufferGetWidth(image) == expectedDimensions.0,
              CVPixelBufferGetHeight(image) == expectedDimensions.1 else { return (false, nil) }
        needsFreshFrame = false
        requestID = nil
        configurationApplied = false
        return (true, id)
    }

    mutating func completeStaticSample(id: UUID, image: CVPixelBuffer, capturedAfterDisplayTime: UInt64,
                                       sampleTime: CMTime? = nil) -> CMTime? {
        guard requestID == id, needsFreshFrame, configurationApplied,
              let minimumDisplayTime, capturedAfterDisplayTime > minimumDisplayTime,
              let expectedDimensions,
              CVPixelBufferGetWidth(image) == expectedDimensions.0,
              CVPixelBufferGetHeight(image) == expectedDimensions.1 else { return nil }
        let resolvedTime: CMTime
        if let sampleTime, sampleTime.isNumeric,
           minimumPresentationTime.map({ CMTimeCompare(sampleTime, $0) > 0 }) ?? true {
            resolvedTime = sampleTime
        } else if let watermark = minimumPresentationTime ?? presentationWatermark {
            resolvedTime = CMTimeAdd(watermark, CMTime(value: 1, timescale: 1_000_000))
        } else {
            resolvedTime = CMTime(value: 1, timescale: 1_000_000)
        }
        guard resolvedTime.isNumeric else { return nil }
        if presentationWatermark.map({ CMTimeCompare(resolvedTime, $0) > 0 }) ?? true {
            presentationWatermark = resolvedTime
        }
        needsFreshFrame = false
        requestID = nil
        configurationApplied = false
        return resolvedTime
    }

    @discardableResult
    mutating func cancel(id: UUID) -> Bool {
        guard requestID == id else { return false }
        requestID = nil
        configurationApplied = false
        return true
    }
}

// Capture state is confined to queue; callbacks are installed before start.
/// The capture configuration is shared only while its filter and buffer format agree.
final class HostCapturePool: @unchecked Sendable {
    struct Format: Equatable {
        let display: CGDirectDisplayID
        let width: Int
        let height: Int
        let fps: Int
        let cursor: Bool
        let chroma: VideoChromaSubsampling
        let color: VideoColorSpace
        let main10PQ: Bool
    }

    final class Source: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
        fileprivate var format: Format?
        fileprivate var listeners: [ObjectIdentifier: Delivery] = [:]
        fileprivate var lastSample: CMSampleBuffer?
        fileprivate var startup: Task<Void, Error>?
        private let lock: NSLock
        private let captureQueue = DispatchQueue(label: "quietdesk.shared-screen", qos: .userInteractive)
        private(set) var stream: SCStream!
        private(set) var lifecycle: CaptureLifecycle!

        init(format: Format?, filter: SCContentFilter, configuration: SCStreamConfiguration, lock: NSLock) throws {
            self.format = format
            self.lock = lock
            super.init()
            stream = SCStream(filter: filter, configuration: configuration, delegate: self)
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
            lifecycle = CaptureLifecycle(stream: stream)
        }

        func stream(_ stream: SCStream, didStopWithError error: Error) {
            let outputs = lock.withLock {
                format = nil
                return listeners.values.compactMap(\.output)
            }
            for output in outputs { output.stream(stream, didStopWithError: error) }
        }

        func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
            guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                    as? [[SCStreamFrameInfo: Any]],
                  attachments.first?[.status] as? Int == SCFrameStatus.complete.rawValue else { return }
            lock.withLock {
                guard !listeners.isEmpty else { return }
                lastSample = sample
                for delivery in listeners.values { delivery.offer(sample, from: stream) }
            }
        }
    }

    fileprivate final class Delivery: @unchecked Sendable {
        weak var output: ScreenStreamer?
        private let lock = NSLock()
        private var newest: CMSampleBuffer?

        init(_ output: ScreenStreamer) { self.output = output }

        func offer(_ sample: CMSampleBuffer, from stream: SCStream) {
            guard let output else { return }
            let schedule = lock.withLock {
                let idle = newest == nil
                newest = sample
                return idle
            }
            guard schedule else { return }
            output.queue.async { [weak self, weak output] in
                guard let self, let output else { return }
                let sample = self.lock.withLock {
                    defer { self.newest = nil }
                    return self.newest
                }
                if let sample { output.stream(stream, didOutputSampleBuffer: sample, of: .screen) }
            }
        }
    }

    private let lock = NSLock()
    private var sources: [Source] = []

    func attach(_ output: ScreenStreamer, format: Format?, filter: SCContentFilter,
                configuration: SCStreamConfiguration) throws -> Source {
        try lock.withLock {
            let source: Source
            if let format, let existing = sources.first(where: { $0.format == format }) {
                source = existing
            } else {
                source = try Source(format: format, filter: filter, configuration: configuration, lock: lock)
                sources.append(source)
            }
            source.listeners[ObjectIdentifier(output)] = Delivery(output)
            return source
        }
    }

    func start(_ source: Source, output: ScreenStreamer) async throws {
        let task = try lock.withLock {
            guard let delivery = source.listeners[ObjectIdentifier(output)] else { throw CancellationError() }
            if let sample = source.lastSample { delivery.offer(sample, from: source.stream) }
            if let startup = source.startup { return startup }
            let lifecycle = source.lifecycle!
            let startup = Task { try await lifecycle.start() }
            source.startup = startup
            return startup
        }
        try await task.value
    }

    func requireExclusive(_ source: Source) throws {
        try lock.withLock {
            guard source.listeners.count == 1 else {
                throw DeskError.invalid("同屏观看期间无法更改共享采集配置")
            }
            source.format = nil
            source.lastSample = nil
        }
    }

    func detach(_ output: ScreenStreamer, from source: Source) -> CaptureLifecycle? {
        lock.withLock {
            source.listeners.removeValue(forKey: ObjectIdentifier(output))
            guard source.listeners.isEmpty else { return nil }
            sources.removeAll { $0 === source }
            source.lastSample = nil
            return source.lifecycle
        }
    }
}

// Software VideoToolbox can wait for more input until explicitly drained. Keep
// exactly one submission off the capture queue, including any final flush on stop.
// State and completion are confined to the capture queue; only work runs elsewhere.
final class SoftwareScreenEncoding {
    private let worker = DispatchQueue(label: "quietdesk.capture.software", qos: .userInitiated)
    private var started: TimeInterval?
    var busy: Bool { started != nil }
    func stalled(at now: TimeInterval) -> Bool { started.map { now - $0 >= 5 } ?? false }

    func submit(at now: TimeInterval, returningTo capture: DispatchQueue,
                encode: @escaping () throws -> Void, completion: @escaping (Result<Void, Error>) -> Void) {
        precondition(!busy)
        started = now
        worker.async {
            let result = Result { try encode() }
            capture.async {
                self.started = nil
                completion(result)
            }
        }
    }

    func retire(_ encoder: VideoEncoder) {
        worker.async { encoder.stop() }
    }
}

final class ScreenStreamer: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    enum InitialFrame {
        case desktop, hdr, window

        // ScreenCaptureKit may finish startCapture without delivering a usable image.
        // Bound desktop startup within one media transaction. HDR has its own SDR fallback.
        func check(received: Bool, elapsed: TimeInterval) throws -> Bool {
            if received { return true }
            switch self {
            case .desktop where elapsed >= 5: throw DeskError.invalid("屏幕采集启动后 5 秒内未收到有效画面")
            case .hdr where elapsed >= 2: throw DeskError.invalid("HDR 采集格式未就绪")
            case .window where elapsed >= 10: throw DeskError.invalid("所选窗口未提供可共享的画面")
            default: return false
            }
        }
    }

    enum CursorConfigurationError: LocalizedError {
        case configurationTimeout, freshFrameTimeout, rollbackFailed(String)
        var errorDescription: String? {
            switch self {
            case .configurationTimeout: return "光标采集配置超过 2 秒未确认，需要重建共享"
            case .freshFrameTimeout: return "光标采集配置后超过 2 秒未收到可确认的新画面"
            case .rollbackFailed(let detail): return "光标采集无法恢复原配置及新画面，需要重建共享：\(detail)"
            }
        }
    }
    // SCStreamConfiguration.backgroundColor is unretained.
    private static let applicationBackground = CGColor(gray: 0.09, alpha: 1)

    enum ApplicationFraming: Equatable {
        case window
        case application(CGRect)
    }

    struct CapturePlan {
        fileprivate let filter: SCContentFilter
        fileprivate let displayID: CGDirectDisplayID?
        let sourceWidth: Int
        let sourceHeight: Int
        fileprivate let settings: StreamSettings
        fileprivate let viewport: VideoViewport?
        let width: Int
        let height: Int
        let colorSpace: VideoColorSpace
        fileprivate var applicationFraming: ApplicationFraming?
        fileprivate var exclusions: Set<CGWindowID> = []
    }

    let queue = DispatchQueue(label: "quietdesk.capture", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "quietdesk.audio-capture", qos: .userInteractive)
    private let audioCallbackLock = NSLock()
    private var _onAudioSample: (@Sendable (CMSampleBuffer) -> Void)?
    private var audioDeliveryStream: ObjectIdentifier?
    var onAudioSample: (@Sendable (CMSampleBuffer) -> Void)? {
        get { audioCallbackLock.withLock { _onAudioSample } }
        set { audioCallbackLock.withLock { _onAudioSample = newValue } }
    }
    var onFrame: ((VideoPacket) -> Void)?
    var onEncodeDuration: ((TimeInterval) -> Void)?
    var onFrameCreditWait: (() -> Void)?
    private var lastCreditWaitReport: TimeInterval = 0
    var onError: ((String) -> Void)?
    var onDiagnosticError: ((Error) -> Void)?
    var onUserStop: (() -> Void)?
    private var stream: SCStream?
    private var lifecycle: CaptureLifecycle?
    private let sharedCapture: HostCapturePool?
    private var sharedSource: HostCapturePool.Source?
    private var encoder: VideoEncoder?
    private var softwareEncoding = SoftwareScreenEncoding()
    private var encoderID = UUID()
    private var displayID: CGDirectDisplayID?
    private var windowCaptureSignalAt: TimeInterval?
    private var applicationFraming: ApplicationFraming?
    private var currentSettings = StreamSettings()
    private var videoSendBacklogLimited = false
    private var outputWidth = 0
    private var outputHeight = 0
    private var sourceWidth = 0
    private var sourceHeight = 0
    private var latest: (CVPixelBuffer, CMTime, PerformanceDiagnostics.Token?)?
    private var lastCaptureRetry = LastCaptureRetry()
    private var lastCapture: (CVPixelBuffer, CMTime, PerformanceDiagnostics.Token?)? {
        didSet { lastCaptureRetry = LastCaptureRetry() }
    }
    private var frameFlow = VideoFrameFlow()
    private var receiverFrameWindow: Int?
    private var refinement = StaticFrameRefinement()
    private var previousScreenFrame: (bytes: Int, sequence: UInt32)?
    private var scrollPatchesNegotiated = false
    private var referencesNegotiated = false
    private var recordingRequested = false
    private var refinementTimer: DispatchSourceTimer?
    private var frameDropper = TimeBudgetFrameDropper()
    private var framePacingTimer: DispatchSourceTimer?
    private var lastCaptureAt: TimeInterval = 0
    // `latest` holds a refinement pass rather than a capture; submitted frames retain that identity.
    private var latestIsRefinement = false
    private var latestRefinementPass: Int?
    private var captureColorSpace: VideoColorSpace = .sRGB
    private var lastCaptureDiagnostics: PerformanceDiagnostics.Token?
    private let diagnostics: PerformanceDiagnostics?
    private let encodingTimingLock = NSLock()
    private var encodingStarted: [UInt32: (id: UUID, token: PerformanceDiagnostics.Token)] = [:]
    private var encodeTiming = VideoEncodeTiming()
    private var presentationTimeline = VideoPresentationTimeline()
    private var acknowledgements: [UInt32: PerformanceDiagnostics.Token] = [:]
    private var encoderHardwareChecked = false
    private var encoderHardware: Bool?
    private var running = false
    private var captureStarted = false
    private var activeFilter: SCContentFilter?
    private var excludedWindowIDs = Set<CGWindowID>()
    private var reconfiguring = false
    private var sessionPaused = false
    private var reversePlaybackGate = ReversePlaybackCaptureGate()
    private var capturesAudio = false
    private var audioOutputAttached = false
    private var cursorGate = CursorCaptureGate()
    private var appliedCursorIncluded: Bool? = true
    private var lastConfirmedCursorIncluded = true
    private var cursorOperationID: UUID?
    private var cancelledCursorOperationID: UUID?
    private var cancelledCursorRequestID: UUID?
    private var cursorRollingBack = false
    private var cursorFrameWaiter: (id: UUID, continuation: CheckedContinuation<Void, Error>)?
    private var cursorFrameTimeout: DispatchSourceTimer?
    private let queueIdentity = DispatchSpecificKey<Bool>()
    private var idleWaiter: (UUID, CheckedContinuation<Void, Error>)?
    private var watchdog: DispatchSourceTimer?
    private var qualityProbeUntil: TimeInterval?
    private var qualityProbeTimer: DispatchSourceTimer?
    private var qualityProbeTicks: UInt64 = 0
    private let encoderCleanupQueue = DispatchQueue(label: "quietdesk.capture.encoder-cleanup", qos: .userInitiated)

    private var displayChangeTime: UInt64?
    private let allowsStaticRefinement: Bool

    /// Sample the already-authorized stream on demand. Never request a second
    /// display capture or run thumbnail encoding on the interactive media queue.
    private struct PreviewFrame: @unchecked Sendable {
        let buffer: CVPixelBuffer
        let encoder: UUID
    }

    func annotationImage(width: Int, height: Int, context: CIContext) async -> CGImage? {
        let frame: PreviewFrame? = await withCheckedContinuation { continuation in
            queue.async { [self] in
                guard running, captureStarted, !sessionPaused, !reconfiguring, !cursorGate.needsFreshFrame,
                      !reversePlaybackGate.isSuppressed, width == outputWidth, height == outputHeight,
                      let pixel = lastCapture?.0, CVPixelBufferGetWidth(pixel) == width, CVPixelBufferGetHeight(pixel) == height else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: PreviewFrame(buffer: pixel, encoder: encoderID))
            }
        }
        guard let frame, !Task.isCancelled, let image = Self.annotationImage(frame.buffer, context: context) else { return nil }
        let current: Bool = await withCheckedContinuation { continuation in
            queue.async { [self] in
                continuation.resume(returning: running && captureStarted && !sessionPaused && !reconfiguring &&
                    !cursorGate.needsFreshFrame && !reversePlaybackGate.isSuppressed && encoderID == frame.encoder)
            }
        }
        return current ? image : nil
    }

    static func annotationImage(_ buffer: CVPixelBuffer, context: CIContext) -> CGImage? {
        let source = CIImage(cvPixelBuffer: buffer)
        let edge = max(source.extent.width, source.extent.height)
        guard edge.isFinite, edge > 0 else { return nil }
        let scale = min(1, 480 / edge)
        let image = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        return context.createCGImage(image, from: image.extent.integral)
    }

    init(diagnostics: PerformanceDiagnostics? = nil, sharedCapture: HostCapturePool? = nil,
         allowsStaticRefinement: Bool = true) {
        self.allowsStaticRefinement = allowsStaticRefinement
        self.diagnostics = diagnostics
        self.sharedCapture = sharedCapture
        super.init()
        queue.setSpecific(key: queueIdentity, value: true)
    }

    var currentCursorIncluded: Bool? { cursorState().actual }
    var targetCursorIncluded: Bool? { cursorState().target }

    /// The codec of the running encoder; HEVC can fall back to H.264 when the encoder rejects it.
    var videoCodec: VideoCodec {
        let read = { [self] in encoder?.codec ?? .h264 }
        return DispatchQueue.getSpecific(key: queueIdentity) == true ? read() : queue.sync(execute: read)
    }

    var videoChromaSubsampling: VideoChromaSubsampling {
        let read = { [self] in encoder?.chromaSubsampling ?? .yuv420 }
        return DispatchQueue.getSpecific(key: queueIdentity) == true ? read() : queue.sync(execute: read)
    }

    var videoColorSpace: VideoColorSpace {
        let read = { [self] in encoder?.colorSpace ?? captureColorSpace }
        return DispatchQueue.getSpecific(key: queueIdentity) == true ? read() : queue.sync(execute: read)
    }

    var allowsMain10PQ: Bool { Self.supportsMain10PQ }
    private static let supportsMain10PQ: Bool = {
        #if arch(arm64)
        if #available(macOS 15, *) {
            let capture = SCStreamConfiguration(preset: .captureHDRStreamCanonicalDisplay)
            return capture.pixelFormat == kCVPixelFormatType_444YpCbCr10BiPlanarFullRange
                && capture.colorSpaceName == CGColorSpace.displayP3_PQ
                && capture.colorMatrix == CGDisplayStream.yCbCrMatrix_ITU_R_709_2
                && VideoEncoder.hardwareMain10PQAvailable
        }
        #endif
        return false
    }()

    var sendsMain10PQ: Bool {
        queue.sync { encoder?.main10PQ == true }
    }

    var canPauseForReversePlayback: Bool {
        queue.sync { running && captureStarted && frameFlow.firstFrameConfirmed }
    }

    var currentDisplayID: CGDirectDisplayID? {
        let read = { [self] in displayID }
        return DispatchQueue.getSpecific(key: queueIdentity) == true ? read() : queue.sync(execute: read)
    }

    var currentExcludedWindowIDs: Set<CGWindowID> {
        let read = { [self] in excludedWindowIDs }
        return DispatchQueue.getSpecific(key: queueIdentity) == true ? read() : queue.sync(execute: read)
    }

    var isAudioCaptureEnabled: Bool {
        let read = { [self] in capturesAudio && audioOutputAttached }
        return DispatchQueue.getSpecific(key: queueIdentity) == true ? read() : queue.sync(execute: read)
    }

    private func syncAudioDeliveryState() {
        let active = running && captureStarted && !sessionPaused && capturesAudio && audioOutputAttached
        let identity = active ? stream.map(ObjectIdentifier.init) : nil
        audioCallbackLock.withLock { audioDeliveryStream = identity }
    }

    private func cursorState() -> (actual: Bool?, target: Bool?) {
        let read = { [self] in
            (actual: running && captureStarted ? appliedCursorIncluded : nil, target: running ? cursorGate.included : nil)
        }
        return DispatchQueue.getSpecific(key: queueIdentity) == true ? read() : queue.sync(execute: read)
    }

    static func displaySnapshot(_ id: CGDirectDisplayID) -> DisplaySnapshot {
        let mode = CGDisplayCopyDisplayMode(id)
        let rotated = Int((CGDisplayRotation(id) / 90).rounded()) % 2 != 0
        let width = rotated ? mode?.pixelHeight : mode?.pixelWidth
        let height = rotated ? mode?.pixelWidth : mode?.pixelHeight
        return DisplaySnapshot(id: id, pixelWidth: width ?? CGDisplayPixelsWide(id),
                               pixelHeight: height ?? CGDisplayPixelsHigh(id), bounds: CGDisplayBounds(id), modeID: mode?.ioDisplayModeID)
    }

    static func displayColorSpace(_ id: CGDirectDisplayID) -> VideoColorSpace {
        CGDisplayCopyColorSpace(id).isWideGamutRGB ? .displayP3 : .sRGB
    }

    static func prepareCapture(display: SCDisplay, settings: StreamSettings, viewport: VideoViewport? = nil,
                               excludingWindows: [SCWindow] = []) -> CapturePlan {
        let filter = SCContentFilter(display: display, excludingWindows: excludingWindows)
        let source = sourceDimensions(filter: filter, displayID: display.displayID)
        let (width, height) = settings.dimensions(width: source.width, height: source.height, viewport: viewport)
        return CapturePlan(filter: filter, displayID: display.displayID, sourceWidth: source.width,
                           sourceHeight: source.height, settings: settings, viewport: viewport, width: width, height: height,
                           colorSpace: displayColorSpace(display.displayID), exclusions: Set(excludingWindows.map(\.windowID)))
    }

    @available(macOS 14.2, *)
    static func prepareSelectedWindow(filter: SCContentFilter, settings: StreamSettings) throws -> CapturePlan {
        guard filter.style == .window else { throw DeskError.invalid("只能共享一个窗口") }
        if #available(macOS 15.2, *), filter.includedWindows.count != 1 {
            throw DeskError.invalid("找不到可共享的单个窗口")
        }
        let size = filter.contentRect.size
        let scale = CGFloat(filter.pointPixelScale)
        let width = size.width * scale, height = size.height * scale
        guard (1...65535).contains(width), (1...65535).contains(height) else {
            throw DeskError.invalid("所选窗口无法采集")
        }
        let (outputWidth, outputHeight) = settings.dimensions(width: Int(width), height: Int(height))
        return CapturePlan(filter: filter, displayID: nil, sourceWidth: Int(width), sourceHeight: Int(height),
                           settings: settings, viewport: nil, width: outputWidth, height: outputHeight, colorSpace: .sRGB)
    }

    /// A scoped capture owns a separate SCStream. A desktop source in the pool can never supply its frames.
    @available(macOS 14.2, *)
    static func prepareApplication(window: SCWindow, display: SCDisplay, crop: CGRect?,
                                   settings: StreamSettings, viewport: VideoViewport?) throws -> CapturePlan {
        let filter: SCContentFilter
        if let crop {
            guard let owner = window.owningApplication, !crop.isEmpty,
                  CGRect(origin: .zero, size: display.frame.size).contains(crop) else {
                throw DeskError.invalid("应用窗口范围不可用")
            }
            filter = SCContentFilter(display: display, including: [owner], exceptingWindows: [])
            filter.includeMenuBar = false
        } else {
            filter = SCContentFilter(desktopIndependentWindow: window)
        }
        let rect = crop ?? filter.contentRect
        let scale = CGFloat(filter.pointPixelScale)
        let w = rect.width * scale, h = rect.height * scale
        guard (2...65535).contains(w), (2...65535).contains(h) else {
            throw DeskError.invalid("应用窗口尺寸不可用")
        }
        let (width, height) = settings.dimensions(width: Int(w), height: Int(h), viewport: viewport)
        return CapturePlan(filter: filter, displayID: nil, sourceWidth: Int(w), sourceHeight: Int(h), settings: settings,
                           viewport: viewport, width: width, height: height, colorSpace: .sRGB,
                           applicationFraming: crop.map(ApplicationFraming.application) ?? .window)
    }

    private static func sourceDimensions(filter: SCContentFilter, displayID: CGDirectDisplayID) -> (width: Int, height: Int) {
        let fallback = displaySnapshot(displayID)
        // SCK reports the desktop rectangle in points, including on Retina displays.
        return DisplaySnapshot.capturePixelDimensions(contentSize: filter.contentRect.size,
            pointPixelScale: CGFloat(filter.pointPixelScale), fallbackWidth: fallback.pixelWidth,
            fallbackHeight: fallback.pixelHeight)
    }

    static func configuration(width: Int, height: Int, settings: StreamSettings, includesCursor: Bool = true,
                              chromaSubsampling: VideoChromaSubsampling = .yuv420,
                              colorSpace: VideoColorSpace = .sRGB,
                              capturesAudio: Bool = false, main10PQ: Bool = false,
                              framing: ApplicationFraming? = nil) -> SCStreamConfiguration {
        let configuration: SCStreamConfiguration
        if #available(macOS 15, *), main10PQ {
            configuration = SCStreamConfiguration(preset: .captureHDRStreamCanonicalDisplay)
        } else {
            configuration = SCStreamConfiguration()
        }
        configuration.width = width
        configuration.height = height
        configuration.captureResolution = .best
        switch framing {
        case .application(let crop):
            configuration.sourceRect = crop
            configuration.backgroundColor = applicationBackground
            if #available(macOS 14.2, *) { configuration.includeChildWindows = true }
        case .window:
            configuration.ignoreGlobalClipSingleWindow = true
            configuration.ignoreShadowsSingleWindow = true
            configuration.scalesToFit = true
            // Menus, suggestion lists and other pop-ups are separate windows of the selected one.
            if #available(macOS 14.2, *) { configuration.includeChildWindows = true }
        case nil: break
        }
        let targetFPS = TimeBudgetFrameDropper.normalizedFramesPerSecond(settings.framesPerSecond)
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: Int32(targetFPS))
        // Two retained encoder inputs plus the newest capture still leave producer buffers available.
        configuration.queueDepth = settings.framesPerSecond >= 60 ? 5 : 3
        configuration.showsCursor = includesCursor
        configuration.capturesAudio = capturesAudio
        if capturesAudio {
            configuration.excludesCurrentProcessAudio = true
            configuration.sampleRate = RemoteAudioControl.sampleRate
            configuration.channelCount = RemoteAudioControl.channels
        }
        if main10PQ { return configuration }
        configuration.colorSpaceName = colorSpace == .displayP3 ? CGColorSpace.displayP3 : CGColorSpace.sRGB
        if chromaSubsampling == .yuv444 {
            configuration.pixelFormat = kCVPixelFormatType_32BGRA
        } else {
            configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            configuration.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        }
        return configuration
    }

    private func makeEncoder(width: Int, height: Int, settings: StreamSettings, codec: VideoCodec = .h264,
                             chromaSubsampling: VideoChromaSubsampling = .yuv420,
                             colorSpace: VideoColorSpace = .sRGB, id: UUID, main10PQ: Bool = false) throws -> VideoEncoder {
        // A size or mode the hardware HEVC / 4:4:4 encoder rejects gracefully steps down to 4:2:0 or H.264.
        let encoder: VideoEncoder
        if main10PQ, codec == .hevc, chromaSubsampling == .yuv420,
           let hdr = try? VideoEncoder.screen(width: width, height: height, settings: settings, codec: .hevc, main10PQ: true) {
            encoder = hdr
        } else if codec == .hevc, chromaSubsampling == .yuv444,
           let hevc444 = try? VideoEncoder.screen(width: width, height: height, settings: settings, codec: .hevc,
                                           chromaSubsampling: .yuv444, colorSpace: colorSpace) {
            encoder = hevc444
        } else if codec == .hevc,
                  let hevc = try? VideoEncoder.screen(width: width, height: height, settings: settings, codec: .hevc,
                                               chromaSubsampling: .yuv420, colorSpace: colorSpace) {
            encoder = hevc
        } else {
            encoder = try VideoEncoder.screenH264(width: width, height: height, settings: settings, colorSpace: colorSpace)
        }
        encoder.onOutput = { [weak self] result in
            guard let self else { return }
            let callbackAt = SessionClock.now
            let observation = self.encodingTimingLock.withLock { () -> (duration: TimeInterval?, diagnostic: PerformanceDiagnostics.Token?) in
                switch result {
                case .success(let packet):
                    let duration = self.encodeTiming.complete(encoderID: id, sequence: packet.sequence, at: callbackAt)
                    guard self.encodingStarted[packet.sequence]?.id == id else { return (duration, nil) }
                    return (duration, self.encodingStarted.removeValue(forKey: packet.sequence)?.token)
                case .failure:
                    self.encodeTiming.cancel(encoderID: id)
                    self.encodingStarted = self.encodingStarted.filter { $0.value.id != id }
                    return (nil, nil)
                }
            }
            if case .success(let packet) = result {
                self.diagnostics?.record(.encode, since: observation.diagnostic, kind: .video, identifier: UInt64(packet.sequence))
            }
            let encodedAt = self.diagnostics?.start()
            self.queue.async {
                guard self.running, self.encoderID == id, !self.frameFlow.encodingFailed else { return }
                switch result {
                case .success(let packet):
                    guard self.frameFlow.complete(.init(sequence: packet.sequence, packet: packet, callbackAt: callbackAt,
                        duration: observation.duration, diagnostic: encodedAt, encodingDiagnostic: observation.diagnostic)) else { return }
                    self.completeEncodedFrames()
                case .failure(let error):
                    self.diagnostics?.record(.encodeCallbackQueue, since: encodedAt, kind: .video)
                    self.failEncoding(error)
                }
            }
        }
        encoder.onDropped = { [weak self] number in
            guard let self else { return }
            let callbackAt = SessionClock.now
            let observation = self.encodingTimingLock.withLock { () -> (duration: TimeInterval?, diagnostic: PerformanceDiagnostics.Token?) in
                let duration = self.encodeTiming.complete(encoderID: id, sequence: number, at: callbackAt)
                guard self.encodingStarted[number]?.id == id else { return (duration, nil) }
                return (duration, self.encodingStarted.removeValue(forKey: number)?.token)
            }
            self.diagnostics?.record(.encode, since: observation.diagnostic, kind: .video, identifier: UInt64(number))
            let droppedAt = self.diagnostics?.start()
            self.queue.async {
                guard self.running, self.encoderID == id,
                      self.frameFlow.complete(.init(sequence: number, packet: nil, callbackAt: callbackAt,
                        duration: observation.duration, diagnostic: droppedAt, encodingDiagnostic: observation.diagnostic)) else { return }
                self.completeEncodedFrames()
            }
        }
        return encoder
    }

    private func completeEncodedFrames() {
        // An output callback can precede VTCompressionSessionCompleteFrames returning.
        guard !softwareEncoding.busy else { return }
        while let (frame, result) = frameFlow.takeCompleted() {
            if let latency = result.duration,
               let duration = encodingTimingLock.withLock({
                   encodeTiming.serviceDuration(encoderID: encoderID, latency: latency, completedAt: result.callbackAt)
               }) {
                onEncodeDuration?(duration)
            }
            diagnostics?.record(.encodeCallbackQueue, since: result.diagnostic, kind: .video, identifier: UInt64(frame.sequence))
            if let packet = result.packet {
                if frameFlow.mediaHold {
                    guard packet.hasParameterSets,
                          (try? MediaFrame.containsIDR(packet.avcc, codec: packet.codec)) == true else {
                        failEncoding(DeskError.invalid("媒体恢复未产生独立 IDR 帧"))
                        return
                    }
                    if currentSettings.relayVideoKbpsV1 != nil, !reconfiguring, !sessionPaused,
                       !recordingRequested, encoder?.main10PQ == false, let lastCapture {
                        // A rejected picture still consumes VT's rate window.
                        // Retry on a fresh encoder, retaining the original
                        // permit and packet if the exact format is unavailable.
                        var retry = frameFlow
                        if retry.retryOversizedRelayIDR(frame.sequence, bytes: packet.payloadBytes, settings: currentSettings),
                           replaceRecoveryEncoder(requireSameFormat: true) {
                            frameFlow = retry
                            latest = lastCapture
                            frameDropper.reset()
                            continue
                        }
                    }
                }
                guard frameFlow.encoded(frame.sequence, at: SessionClock.now) else { return }
                if lastCaptureRetry.attempts > 0 { refinement.noteScroll() }
                lastCaptureRetry = LastCaptureRetry()
                if let encodedAt = result.diagnostic { acknowledgements[packet.sequence] = encodedAt }
                diagnostics?.recordValue(.encodedBytes, packet.payloadBytes, kind: .video, identifier: UInt64(packet.sequence))
                if !packet.sps.isEmpty { diagnostics?.recordValue(.keyframeBytes, packet.avcc.count, kind: .video, identifier: UInt64(packet.sequence)) }
                onFrame?(packet)
                scheduleRefinement(after: packet, isRefinement: frame.isRefinement)
            } else {
                // Last-capture retries have their own finite prediction budget.
                let canRetry = canRetryLastCapture
                let lowRateScreen = canRetry && prefersLastPrediction
                let lowRateMotion = (lowRateScreen && !frame.isRefinement && lastCaptureRetry.allowsMotionGrace)
                    || (canRetry && lastCaptureRetry.allowsFullChromaGrace(
                        for: frame, settings: currentSettings, pixels: outputWidth * outputHeight,
                        codec: encoder?.codec, chroma: encoder?.chromaSubsampling, hdr: encoder?.main10PQ != false))
                if let token = result.encodingDiagnostic {
                    diagnostics?.recordValue(.encoderDropped, 1, kind: .video, identifier: UInt64(frame.sequence), token: token)
                }
                if frame.canRetryReference, !frameFlow.forceKeyFrame, !frameFlow.mediaHold,
                   canRetryLastCapture, SessionClock.now - frame.startedAt < 0.10 {
                    // A second attempt belongs to the same media request. Do
                    // not renew its deadline or turn an ordinary drop into an IDR.
                    let sequence = frame.sequence, startedAt = frame.startedAt
                    queue.asyncAfter(deadline: .now() + .milliseconds(40)) { [weak self] in
                        guard let self, let result = self.frameFlow.takeReferenceRetry(sequence) else { return }
                        if self.canRetryLastCapture, SessionClock.now - startedAt < 0.16 {
                            self.submitReferenceRefresh(result, retryOnDrop: false)
                        } else {
                            result(nil)
                        }
                        self.completeFrameBoundary()
                    }
                    continue
                }
                guard frameFlow.dropped(frame.sequence, lowRateMotion: lowRateMotion,
                                        oneMbpsScreen: lowRateScreen && currentSettings.megabits == 1) else { return }
                let now = SessionClock.now
                if canRetryLastCapture, lastCapture != nil,
                   lastCaptureRetry.schedule(at: now, isRefinement: frame.isRefinement,
                                             hasNewerFrame: latest != nil || !frameFlow.encoding.isEmpty,
                                             predictionMbps: !frame.forceKeyFrame && prefersLastPrediction
                                                 ? currentSettings.megabits : nil,
                                             fullChromaMotion: !frame.forceKeyFrame && encoder?.chromaSubsampling == .yuv444
                                                 && currentSettings.framesPerSecond >= 30 && !frameFlow.mediaHold,
                                             drainedPrediction: !frame.forceKeyFrame && frameFlow.allowsDrainedPrediction
                                                 && encoder?.codec == .hevc && encoder?.main10PQ == false) {
                    // completeFrameBoundary calls pump, which shares the normal
                    // pacing timer and receiver credit window with live captures.
                    refinement.wait()
                } else {
                    refinement.dropped(isRefinement: frame.isRefinement, at: now)
                    armRefinementTimer()
                }
            }
        }
        completeFrameBoundary()
    }

    private func failEncoding(_ error: Error) {
        guard !frameFlow.encodingFailed else { return }
        frameFlow.failEncoding()
        encodingTimingLock.withLock { encodingStarted.removeAll(); encodeTiming.cancel() }
        cancelRefinement()
        if let waiter = idleWaiter {
            idleWaiter = nil
            waiter.1.resume(throwing: error)
        }
        reportError(error)
    }

    private func reportError(_ error: Error, message: String? = nil) {
        onDiagnosticError?(error)
        onError?(message ?? error.localizedDescription)
    }

    func start(_ capture: CapturePlan, codec: VideoCodec = .h264,
               chromaSubsampling: VideoChromaSubsampling = .yuv420,
               capturesAudio: Bool = false,
               includesCursor: Bool = true, main10PQ: Bool = false) async throws {
        let wantsHDR = capture.displayID != nil && main10PQ && allowsMain10PQ
        let capturesAudio = (capture.displayID != nil || capture.applicationFraming != nil) && capturesAudio
        do {
            try await startCapture(capture, codec: codec, chromaSubsampling: chromaSubsampling,
                                   capturesAudio: capturesAudio, includesCursor: includesCursor, main10PQ: wantsHDR)
        } catch where wantsHDR && !(error is CancellationError) {
            try Task.checkCancellation()
            try await startCapture(capture, codec: codec, chromaSubsampling: chromaSubsampling,
                                   capturesAudio: capturesAudio, includesCursor: includesCursor, main10PQ: false)
        }
    }

    private func startCapture(_ capture: CapturePlan, codec: VideoCodec, chromaSubsampling: VideoChromaSubsampling,
                              capturesAudio: Bool, includesCursor: Bool, main10PQ: Bool) async throws {
        try Task.checkCancellation()
        let width = capture.width, height = capture.height, settings = capture.settings
        let id = UUID()
        let encoder = try makeEncoder(width: width, height: height, settings: settings, codec: codec,
                                      chromaSubsampling: chromaSubsampling, colorSpace: capture.colorSpace, id: id, main10PQ: main10PQ)
        let configuration = Self.configuration(width: width, height: height, settings: settings,
            includesCursor: includesCursor, chromaSubsampling: encoder.chromaSubsampling,
            colorSpace: capture.colorSpace, capturesAudio: capturesAudio, main10PQ: encoder.main10PQ,
            framing: capture.applicationFraming)
        let source: HostCapturePool.Source?
        let stream: SCStream
        let lifecycle: CaptureLifecycle
        if let displayID = capture.displayID, let sharedCapture {
            configuration.queueDepth = max(configuration.queueDepth, 6)
            let format = HostCapturePool.Format(display: displayID, width: width, height: height,
                fps: settings.framesPerSecond, cursor: includesCursor, chroma: encoder.chromaSubsampling,
                color: capture.colorSpace, main10PQ: encoder.main10PQ)
            let attached = try sharedCapture.attach(self, format: capturesAudio || !capture.exclusions.isEmpty ? nil : format,
                                                    filter: capture.filter, configuration: configuration)
            source = attached
            stream = attached.stream
            lifecycle = attached.lifecycle
        } else {
            source = nil
            if capture.displayID == nil, capture.applicationFraming == nil {
                configuration.ignoreGlobalClipSingleWindow = true
                if #available(macOS 14.2, *) { configuration.includeChildWindows = false }
            }
            stream = SCStream(filter: capture.filter, configuration: configuration, delegate: self)
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            lifecycle = CaptureLifecycle(stream: stream)
        }
        do {
            if capturesAudio { try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue) }
        } catch {
            if let source { await sharedCapture?.detach(self, from: source)?.stop() }
            throw error
        }
        queue.sync {
            self.encoder = encoder
            self.captureColorSpace = capture.colorSpace
            encoderHardwareChecked = false
            encoderHardware = nil
            encoderID = id
            frameFlow = VideoFrameFlow(sequence: frameFlow.sequence)
            frameDropper.reset()
            presentationTimeline = VideoPresentationTimeline()
            encodingTimingLock.withLock { encodingStarted.removeAll(); encodeTiming.cancel() }
            lastCaptureDiagnostics = nil
            self.stream = stream
            self.lifecycle = lifecycle
            self.sharedSource = source
            activeFilter = capture.filter
            excludedWindowIDs = capture.exclusions
            applicationFraming = capture.applicationFraming
            displayID = capture.displayID
            windowCaptureSignalAt = capture.displayID == nil ? SessionClock.now : nil
            outputWidth = width
            outputHeight = height
            sourceWidth = capture.sourceWidth
            sourceHeight = capture.sourceHeight
            currentSettings = settings
            self.capturesAudio = capturesAudio
            self.audioOutputAttached = capturesAudio
            cursorGate = CursorCaptureGate(included: includesCursor)
            appliedCursorIncluded = includesCursor
            lastConfirmedCursorIncluded = includesCursor
            running = true
            syncAudioDeliveryState()
            let watchdog = DispatchSource.makeTimerSource(queue: queue)
            watchdog.schedule(deadline: .now() + 2, repeating: 2)
            watchdog.setEventHandler { [weak self] in
                guard let self, self.running else { return }
                let now = SessionClock.now
                if self.softwareEncoding.stalled(at: now) {
                    self.failEncoding(DeskError.invalid("屏幕软件编码超过 5 秒无响应"))
                } else if let seen = self.windowCaptureSignalAt, now - seen >= 10 {
                    self.endSelectedWindow("所选窗口已停止提供画面")
                } else if let message = self.frameFlow.stalled(at: now) {
                    self.reportError(DeskError.invalid(message))
                }
            }
            self.watchdog = watchdog
            watchdog.resume()
        }
        do {
            if let source, let sharedCapture { try await sharedCapture.start(source, output: self) }
            else { try await lifecycle.start() }
            let initial: InitialFrame = capture.displayID == nil ? .window : (encoder.main10PQ ? .hdr : .desktop)
            let startedAt = SessionClock.now
            while true {
                try Task.checkCancellation()
                let ready = try queue.sync { () throws -> Bool in
                    guard self.stream === stream, running else { throw CancellationError() }
                    // Reverse playback deliberately suppresses forward capture until its window closes.
                    if initial != .desktop || !reversePlaybackGate.isSuppressed {
                        guard try initial.check(received: lastCapture != nil, elapsed: SessionClock.now - startedAt) else { return false }
                    }
                    captureStarted = true
                    syncAudioDeliveryState()
                    pump()
                    return true
                }
                if ready { break }
                try await Task.sleep(for: .milliseconds(25))
            }
        } catch { await stop(); throw error }
    }

    // The media coordinator suspends delivery first and resumes this reconfiguration before requesting a new IDR.
    // While paused only the target changes; currentCursorIncluded remains the last verified capture mode.
    func setCursorIncluded(_ included: Bool) async throws {
        try Task.checkCancellation()
        let operation = UUID()
        let snapshot = try queue.sync { () throws -> (stream: SCStream, previous: Bool, paused: Bool)? in
            guard running, captureStarted, let stream else { throw DeskError.invalid("屏幕采集尚未就绪") }
            guard cursorOperationID == nil, !reconfiguring, cursorFrameWaiter == nil else {
                throw DeskError.invalid("正在调整采集配置，请稍后重试光标切换")
            }
            guard included != cursorGate.included || cursorGate.needsFreshFrame else { return nil }
            if let sharedSource { try sharedCapture?.requireExclusive(sharedSource) }
            cursorOperationID = operation
            cancelledCursorOperationID = nil
            cursorGate.request(included: included)
            latest = nil
            lastCapture = nil
            return (stream, appliedCursorIncluded ?? lastConfirmedCursorIncluded, sessionPaused)
        }
        guard let snapshot else { return }
        defer {
            queue.sync {
                if cursorOperationID == operation { cursorOperationID = nil; cancelledCursorOperationID = nil }
            }
        }
        if snapshot.paused { return }
        do {
            try await withTaskCancellationHandler {
                try Task.checkCancellation()
                try await pauseAtFrameBoundary(cursorOperation: operation)
                try await applyCursorConfiguration(included, stream: snapshot.stream, operation: operation)
                try Task.checkCancellation()
                try queue.sync {
                    if cancelledCursorOperationID == operation { throw CancellationError() }
                }
            } onCancel: { [weak self] in
                self?.queue.async { [weak self] in self?.cancelCursorOperation(operation) }
            }
        } catch {
            let original = error
            guard queue.sync(execute: { running && stream === snapshot.stream }) else { throw CancellationError() }
            if case CursorConfigurationError.configurationTimeout = original {
                queue.sync { reconfiguring = false }
                throw original
            }
            do { try await restoreCursorConfiguration(snapshot.previous, stream: snapshot.stream) }
            catch {
                queue.sync { if stream === snapshot.stream { reconfiguring = false } }
                throw error
            }
            queue.sync { if stream === snapshot.stream { reconfiguring = false } }
            throw original
        }
        // Keep reconfiguring true until the coordinator sends its result and calls resumeAfterReconfiguration.
    }

    private func applyCursorConfiguration(_ included: Bool, stream expectedStream: SCStream,
                                          operation: UUID? = nil, ignoringCancellation: Bool = false) async throws {
        let request = UUID()
        let expectedStreamID = ObjectIdentifier(expectedStream)
        try await withTaskCancellationHandler {
            let alreadyCancelled = Task.isCancelled
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                queue.async { [self] in
                    guard running, let activeStream = stream, ObjectIdentifier(activeStream) == expectedStreamID else {
                        continuation.resume(throwing: CancellationError()); return
                    }
                    guard cursorFrameWaiter == nil else {
                        continuation.resume(throwing: DeskError.invalid("另一个光标采集更新尚未完成")); return
                    }
                    if !ignoringCancellation,
                       alreadyCancelled || cancelledCursorRequestID == request || operation.map({ cancelledCursorOperationID == $0 }) == true {
                        continuation.resume(throwing: CancellationError()); return
                    }
                    cursorGate.request(included: included, id: request)
                    appliedCursorIncluded = nil
                    latest = nil
                    lastCapture = nil
                    cursorFrameWaiter = (request, continuation)
                    let timer = DispatchSource.makeTimerSource(queue: queue)
                    timer.schedule(deadline: .now() + 2)
                    timer.setEventHandler { [weak self] in
                        guard let self, self.cursorFrameWaiter?.id == request else { return }
                        let error: CursorConfigurationError = self.cursorGate.configurationApplied ? .freshFrameTimeout : .configurationTimeout
                        self.finishCursorFrameWaiter(request, result: .failure(error))
                    }
                    cursorFrameTimeout = timer
                    timer.resume()
                    let width = outputWidth, height = outputHeight
                    let currentChroma = encoder?.chromaSubsampling ?? .yuv420
                    let currentColorSpace = captureColorSpace
                    let updatedConfiguration = Self.configuration(width: width, height: height,
                                                                  settings: currentSettings, includesCursor: included,
                                                                  chromaSubsampling: currentChroma,
                                                                  colorSpace: currentColorSpace,
                                                                  capturesAudio: capturesAudio, main10PQ: encoder?.main10PQ == true,
                                                                  framing: applicationFraming)
                    activeStream.updateConfiguration(updatedConfiguration, completionHandler: { [weak self] error in
                            self?.queue.async { [weak self] in
                                guard let self, self.running, self.stream.map(ObjectIdentifier.init) == expectedStreamID,
                                      self.cursorFrameWaiter?.id == request else { return }
                                if let error { self.finishCursorFrameWaiter(request, result: .failure(error)); return }
                                // This queue barrier drains already delivered samples. displayTime uses the documented mach clock.
                                guard self.cursorGate.arm(id: request, afterDisplayTime: mach_absolute_time(), width: width, height: height) else {
                                    self.finishCursorFrameWaiter(request, result: .failure(CancellationError())); return
                                }
                                if !ignoringCancellation, self.cancelledCursorRequestID == request
                                    || operation.map({ self.cancelledCursorOperationID == $0 }) == true {
                                    self.finishCursorFrameWaiter(request, result: .failure(CancellationError()))
                                    return
                                }
                                self.scheduleStaticCursorFrameFallback(request: request, expectedStreamID: expectedStreamID,
                                                                       includesCursor: included)
                            }
                        })
                }
            }
        } onCancel: { [weak self] in
            guard !ignoringCancellation else { return }
            self?.queue.async { [weak self] in self?.cancelCursorRequest(request) }
        }
    }

    private func scheduleStaticCursorFrameFallback(request: UUID, expectedStreamID: ObjectIdentifier,
                                                   includesCursor: Bool) {
        queue.asyncAfter(deadline: .now() + .milliseconds(80)) { [weak self] in
            guard let self, self.running, let activeStream = self.stream,
                  ObjectIdentifier(activeStream) == expectedStreamID,
                  self.cursorFrameWaiter?.id == request, self.cursorGate.configurationApplied,
                  let filter = self.activeFilter else { return }
            activeStream.updateContentFilter(filter, completionHandler: nil)
            self.queue.asyncAfter(deadline: .now() + .milliseconds(120)) { [weak self] in
                guard let self, self.running, self.stream.map(ObjectIdentifier.init) == expectedStreamID,
                      self.cursorFrameWaiter?.id == request, self.cursorGate.configurationApplied,
                      let currentFilter = self.activeFilter else { return }
                let capturedAfter = mach_absolute_time()
                let configuration = Self.configuration(width: self.outputWidth, height: self.outputHeight,
                    settings: self.currentSettings, includesCursor: includesCursor,
                    chromaSubsampling: self.encoder?.chromaSubsampling ?? .yuv420,
                    colorSpace: self.captureColorSpace, capturesAudio: false, main10PQ: self.encoder?.main10PQ == true,
                    framing: self.applicationFraming)
                SCScreenshotManager.captureSampleBuffer(contentFilter: currentFilter, configuration: configuration) { [weak self] sample, _ in
                    struct StaticScreenshotSample: @unchecked Sendable {
                        let image: CVPixelBuffer
                        let sampleTime: CMTime
                    }
                    guard let sample, CMSampleBufferIsValid(sample),
                          let image = CMSampleBufferGetImageBuffer(sample) else { return }
                    let captured = StaticScreenshotSample(image: image, sampleTime: CMSampleBufferGetPresentationTimeStamp(sample))
                    self?.queue.async { [weak self] in
                        guard let self, self.running, self.stream.map(ObjectIdentifier.init) == expectedStreamID,
                              self.cursorFrameWaiter?.id == request else { return }
                        guard self.acceptsCaptureFormat(captured.image),
                              let resolvedTime = self.cursorGate.completeStaticSample(id: request, image: captured.image,
                            capturedAfterDisplayTime: capturedAfter, sampleTime: captured.sampleTime) else { return }
                        self.latest = (captured.image, resolvedTime, self.diagnostics?.start())
                        self.lastCapture = self.latest
                        self.lastCaptureAt = SessionClock.now
                        self.latestIsRefinement = false
                        self.refinement.wait()
                        self.appliedCursorIncluded = self.cursorGate.included
                        self.lastConfirmedCursorIncluded = self.cursorGate.included
                        self.finishCursorFrameWaiter(request, result: .success(()))
                        self.pump()
                    }
                }
            }
        }
    }

    private func restoreCursorConfiguration(_ included: Bool, stream: SCStream) async throws {
        queue.sync { cursorRollingBack = true }
        defer { queue.sync { if self.stream === stream { cursorRollingBack = false } } }
        do { try await applyCursorConfiguration(included, stream: stream, ignoringCancellation: true) }
        catch {
            guard queue.sync(execute: { running && self.stream === stream }) else { throw CancellationError() }
            throw CursorConfigurationError.rollbackFailed(error.localizedDescription)
        }
    }

    private func cancelCursorOperation(_ operation: UUID) {
        guard cursorOperationID == operation else { return }
        cancelledCursorOperationID = operation
        guard !cursorRollingBack else { return }
        if let waiter = cursorFrameWaiter { cancelCursorRequest(waiter.id) }
        if let waiter = idleWaiter {
            idleWaiter = nil
            reconfiguring = false
            waiter.1.resume(throwing: CancellationError())
        }
    }

    private func cancelCursorRequest(_ request: UUID) {
        cancelledCursorRequestID = request
        // Let an in-flight SCK update settle before rollback. If it never returns, its bounded timer forces reconnect.
        if cursorFrameWaiter?.id == request, cursorGate.configurationApplied {
            finishCursorFrameWaiter(request, result: .failure(CancellationError()))
        }
    }

    private func finishCursorFrameWaiter(_ request: UUID, result: Result<Void, Error>) {
        guard let waiter = cursorFrameWaiter, waiter.id == request else { return }
        cursorFrameWaiter = nil
        cursorFrameTimeout?.cancel()
        cursorFrameTimeout = nil
        if case .failure = result { cursorGate.cancel(id: request) }
        waiter.continuation.resume(with: result)
    }

    func setVideoSendBacklogLimited(_ limited: Bool) {
        queue.async { [weak self] in
            guard let self, self.running else { return }
            self.videoSendBacklogLimited = limited
            if limited { self.cancelRefinement(keepLastCaptureRetry: true) }
            if !self.softwareEncoding.busy { try? self.encoder?.setVideoSendBacklogLimited(limited) }
            if !limited { self.armRefinementTimer() }
        }
    }

    struct CaptureFrameRateChange {
        let previous: SCStreamConfiguration
        let requested: SCStreamConfiguration

        func apply(updateCapture: (SCStreamConfiguration, @escaping @Sendable (Error?) -> Void) -> Void,
                   commit: () throws -> Void, rollbackFailed: (Error) -> Void) async throws {
            func install(_ configuration: SCStreamConfiguration) async throws {
                // A cancelled caller must observe the system update before it can restore the prior interval.
                try await withCheckedThrowingContinuation { (reply: CheckedContinuation<Void, Error>) in
                    updateCapture(configuration) { error in
                        if let error { reply.resume(throwing: error) } else { reply.resume() }
                    }
                }
            }
            try Task.checkCancellation()
            try await install(requested)
            do {
                try Task.checkCancellation()
                try commit()
            } catch {
                do { try await install(previous) }
                catch let rollbackError { rollbackFailed(rollbackError); throw rollbackError }
                throw error
            }
        }
    }

    func matchesOutputDimensions(_ settings: StreamSettings, viewport: VideoViewport?) -> Bool {
        queue.sync {
            guard running, captureStarted, !reconfiguring, !frameFlow.encodingFailed,
                  cursorOperationID == nil, cursorFrameWaiter == nil else { return false }
            let (width, height) = settings.dimensions(width: sourceWidth, height: sourceHeight, viewport: viewport)
            return width == outputWidth && height == outputHeight
        }
    }

    // Same-size, same-codec, same-chroma changes (bitrate and/or frame rate) update the running encoder and
    // capture interval in place without draining in-flight frames or restarting the media epoch.
    func updateEncodingParameters(_ settings: StreamSettings, viewport: VideoViewport? = nil, codec: VideoCodec? = nil,
                                  chromaSubsampling: VideoChromaSubsampling? = nil) async throws -> VideoStreamState {
        try settings.validateControlValues()
        let (state, pending) = try queue.sync { () throws -> (VideoStreamState, (SCStream, VideoEncoder, CaptureFrameRateChange)?) in
            guard running, captureStarted, let stream, let encoder, !reconfiguring, !frameFlow.encodingFailed, !softwareEncoding.busy,
                  cursorOperationID == nil, cursorFrameWaiter == nil else {
                throw DeskError.invalid("画质正在调整，请稍后再试")
            }
            let targetCodec = codec ?? encoder.codec
            let targetChroma: VideoChromaSubsampling = targetCodec == .hevc
                ? (chromaSubsampling ?? encoder.chromaSubsampling)
                : .yuv420
            let (width, height) = settings.dimensions(width: sourceWidth, height: sourceHeight, viewport: viewport)
            guard targetCodec == encoder.codec, targetChroma == encoder.chromaSubsampling,
                  width == outputWidth, height == outputHeight else {
                throw DeskError.invalid("画质尺寸或编码格式变化需要重新配置")
            }
            let state = VideoStreamState(settings: settings, width: width, height: height)
            if settings.framesPerSecond != currentSettings.framesPerSecond {
                if let sharedSource { try sharedCapture?.requireExclusive(sharedSource) }
                func configuration(for value: StreamSettings) -> SCStreamConfiguration {
                    Self.configuration(width: width, height: height, settings: value, includesCursor: cursorGate.included,
                        chromaSubsampling: encoder.chromaSubsampling, colorSpace: captureColorSpace, capturesAudio: capturesAudio, main10PQ: encoder.main10PQ, framing: applicationFraming)
                }
                let change = CaptureFrameRateChange(previous: configuration(for: currentSettings), requested: configuration(for: settings))
                return (state, (stream, encoder, change))
            }
            if settings.videoKbps != currentSettings.videoKbps {
                try encoder.updateBitrate(megabits: settings.megabits, relayVideoKbpsV1: settings.relayVideoKbpsV1)
            }
            currentSettings = settings
            return (state, nil)
        }
        if let (activeStream, activeEncoder, change) = pending {
            try await change.apply(updateCapture: { activeStream.updateConfiguration($0, completionHandler: $1) }, commit: {
                try self.queue.sync {
                    guard self.running, self.stream === activeStream, self.encoder === activeEncoder,
                          !self.frameFlow.encodingFailed, !self.softwareEncoding.busy else { throw CancellationError() }
                    try activeEncoder.updateEncodingParameters(settings: settings)
                    self.currentSettings = settings
                    self.pump()
                }
            }, rollbackFailed: { error in
                self.queue.sync {
                    guard self.running, self.stream === activeStream else { return }
                    self.reportError(error, message: "采集帧率调整失败且无法恢复原配置：\(error.localizedDescription)")
                }
            })
        }
        return state
    }

    /// `codec` and `chromaSubsampling` nil keep the running encoder's values.
    func reconfigure(_ settings: StreamSettings, viewport: VideoViewport? = nil, codec: VideoCodec? = nil,
                     chromaSubsampling: VideoChromaSubsampling? = nil, main10PQ: Bool? = nil) async throws -> VideoStreamState {
        try settings.validateControlValues()
        let snapshot = try queue.sync { () throws -> (SCStream, Int, Int, Int, Int, StreamSettings, Bool, VideoCodec, VideoChromaSubsampling, VideoColorSpace, SCContentFilter?, Bool, Bool, main10PQ: Bool, framing: ApplicationFraming?) in
            guard running, captureStarted, let stream, displayID != nil || applicationFraming != nil else { throw DeskError.invalid("屏幕采集尚未就绪，请稍后调整") }
            if let operation = cursorOperationID { cancelCursorOperation(operation); throw DeskError.invalid("光标采集正在更新，请稍后调整画质") }
            if let waiter = cursorFrameWaiter {
                cancelCursorRequest(waiter.id)
                throw DeskError.invalid("正在等待光标采集的新画面")
            }
            if let sharedSource { try sharedCapture?.requireExclusive(sharedSource) }
            return (stream, sourceWidth, sourceHeight, outputWidth, outputHeight, currentSettings, cursorGate.included,
                    encoder?.codec ?? .h264, encoder?.chromaSubsampling ?? .yuv420, captureColorSpace, activeFilter,
                    encoder != nil && !frameFlow.encodingFailed, capturesAudio, encoder?.main10PQ == true, applicationFraming)
        }
        let (width, height) = settings.dimensions(width: snapshot.1, height: snapshot.2, viewport: viewport)
        let targetCodec = codec ?? snapshot.7
        let requestedChroma: VideoChromaSubsampling = targetCodec == .hevc ? (chromaSubsampling ?? snapshot.8) : .yuv420
        let requestedHDR = snapshot.framing == nil && (main10PQ ?? snapshot.main10PQ) && allowsMain10PQ && targetCodec == .hevc && requestedChroma == .yuv420
        let canUpdateInPlace = requestedHDR == snapshot.main10PQ && snapshot.11 && width == snapshot.3 && height == snapshot.4
            && targetCodec == snapshot.7 && requestedChroma == snapshot.8
        let id = UUID()
        let replacement = canUpdateInPlace ? nil : try makeEncoder(width: width, height: height, settings: settings,
                                                                   codec: targetCodec, chromaSubsampling: requestedChroma,
                                                                   colorSpace: snapshot.9, id: id, main10PQ: requestedHDR)
        let effectiveChroma = replacement?.chromaSubsampling ?? snapshot.8
        let effectiveHDR = replacement?.main10PQ ?? snapshot.main10PQ
        let nextConfiguration = Self.configuration(width: width, height: height, settings: settings,
                                                   includesCursor: snapshot.6, chromaSubsampling: effectiveChroma,
                                                   colorSpace: snapshot.9, capturesAudio: snapshot.12, main10PQ: effectiveHDR, framing: snapshot.framing)
        let screenshotConfiguration = Self.configuration(width: width, height: height, settings: settings,
                                                         includesCursor: snapshot.6, chromaSubsampling: effectiveChroma,
                                                         colorSpace: snapshot.9, capturesAudio: false, main10PQ: effectiveHDR, framing: snapshot.framing)
        do { try await pauseAtFrameBoundary() }
        catch { replacement?.stop(); throw error }
        do {
            try Task.checkCancellation()
            try await snapshot.0.updateConfiguration(nextConfiguration)
            try Task.checkCancellation()
            var freshStaticSample: (CVPixelBuffer, CMTime)?
            if effectiveHDR != snapshot.main10PQ || effectiveChroma != snapshot.8 || width != snapshot.3 || height != snapshot.4,
               let filter = snapshot.10, !queue.sync(execute: { cursorGate.needsFreshFrame }),
               let sample = try? await SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: screenshotConfiguration),
               CMSampleBufferIsValid(sample), let image = CMSampleBufferGetImageBuffer(sample) {
                freshStaticSample = (image, CMSampleBufferGetPresentationTimeStamp(sample))
            }
            try Task.checkCancellation()
            try queue.sync {
                guard running, stream === snapshot.0 else { throw CancellationError() }
                if canUpdateInPlace, frameFlow.encoding.isEmpty, !frameFlow.encodingFailed,
                   let existing = encoder, (try? existing.updateEncodingParameters(settings: settings)) != nil {
                    encodingTimingLock.withLock { encodingStarted.removeAll(); encodeTiming.cancel() }
                } else {
                    let nextEncoder = try replacement ?? makeEncoder(width: width, height: height, settings: settings,
                                                                     codec: targetCodec, chromaSubsampling: requestedChroma,
                                                                     colorSpace: snapshot.9, id: id, main10PQ: requestedHDR)
                    let old = encoder
                    encoderID = id
                    encoder = nextEncoder
                    encodingTimingLock.withLock { encodingStarted.removeAll(); encodeTiming.cancel() }
                    encoderHardwareChecked = false
                    encoderHardware = nil
                    presentationTimeline = VideoPresentationTimeline()
                    old?.stop()
                }
                lastCaptureDiagnostics = nil
                outputWidth = width
                outputHeight = height
                currentSettings = settings
                let wasMediaHeld = frameFlow.mediaHold
                frameFlow = VideoFrameFlow(sequence: frameFlow.sequence)
                // The media coordinator suspended this configuration before draining capture. Its
                // replacement must still wait for a new recovery IDR and the coordinator's commit.
                if wasMediaHeld { frameFlow.prepareMediaRecovery() }
                frameDropper.reset()
                cancelRefinement()
                if cursorGate.needsFreshFrame {
                    latest = nil
                    lastCapture = nil
                    appliedCursorIncluded = nil
                } else if let freshStaticSample {
                    latest = (freshStaticSample.0, freshStaticSample.1, nil)
                    lastCapture = latest
                    lastCaptureAt = SessionClock.now
                } else {
                    latest = lastCapture
                    // Replaying a retained frame is intentional, not capture-queue congestion.
                    latest?.2 = nil
                }
                discardMismatchedFrame()
            }
            // The caller sends the settings result before resuming the new encoder.
            return VideoStreamState(settings: settings, width: width, height: height)
        } catch {
            replacement?.stop()
            if queue.sync(execute: { running && stream === snapshot.0 }) {
                do {
                    try await snapshot.0.updateConfiguration(Self.configuration(width: snapshot.3, height: snapshot.4,
                        settings: snapshot.5, includesCursor: snapshot.6,
                        chromaSubsampling: snapshot.8, colorSpace: snapshot.9, capturesAudio: snapshot.12, main10PQ: snapshot.main10PQ, framing: snapshot.framing))
                    queue.sync {
                        guard running, stream === snapshot.0 else { return }
                        frameFlow.requestKeyFrame()
                        discardMismatchedFrame()
                        reconfiguring = false
                        pump()
                    }
                } catch let rollbackError {
                    queue.async { [weak self] in
                        self?.reportError(rollbackError, message: "画质调整失败且无法恢复原配置：\(rollbackError.localizedDescription)")
                    }
                }
            }
            throw error
        }
    }

    /// Hot-switches the active `SCStream` to another display or updated display mode/resolution in place.
    func switchCapture(_ capture: CapturePlan, excludedWindows: Set<CGWindowID>? = nil) async throws -> VideoStreamState {
        let snapshot = try queue.sync { () throws -> (SCStream, StreamSettings, Bool, VideoCodec, VideoChromaSubsampling, CGDirectDisplayID?, SCContentFilter?, Int, Int, Int, Int, VideoColorSpace, Set<CGWindowID>, Bool, Bool, main10PQ: Bool) in
            guard running, captureStarted, let stream else {
                throw DeskError.invalid("屏幕采集尚未就绪，请稍后切换显示器")
            }
            guard windowCaptureSignalAt == nil, capture.displayID != nil else {
                throw DeskError.invalid("单窗口共享期间无法切换采集来源")
            }
            if let operation = cursorOperationID {
                cancelCursorOperation(operation)
                throw DeskError.invalid("光标采集正在更新，请稍后切换显示器")
            }
            if let waiter = cursorFrameWaiter {
                cancelCursorRequest(waiter.id)
                throw DeskError.invalid("正在等待光标采集的新画面")
            }
            if let sharedSource { try sharedCapture?.requireExclusive(sharedSource) }
            return (stream, currentSettings, cursorGate.included, encoder?.codec ?? .h264,
                    encoder?.chromaSubsampling ?? .yuv420, displayID, activeFilter,
                    sourceWidth, sourceHeight, outputWidth, outputHeight, captureColorSpace,
                    excludedWindowIDs, encoder != nil && !frameFlow.encodingFailed, capturesAudio, encoder?.main10PQ == true)
        }
        let settings = snapshot.1
        let (width, height) = settings.dimensions(width: capture.sourceWidth, height: capture.sourceHeight,
                                                  viewport: capture.viewport)
        let targetCodec = snapshot.3
        let requestedChroma: VideoChromaSubsampling = targetCodec == .hevc ? snapshot.4 : .yuv420
        let canReuseEncoder = snapshot.13 && width == snapshot.9 && height == snapshot.10 && capture.colorSpace == snapshot.11
        let id = UUID()
        let replacement = canReuseEncoder ? nil : try makeEncoder(width: width, height: height, settings: settings,
                                                                  codec: targetCodec, chromaSubsampling: requestedChroma,
                                                                  colorSpace: capture.colorSpace, id: id, main10PQ: snapshot.main10PQ)
        let effectiveChroma = replacement?.chromaSubsampling ?? snapshot.4
        let effectiveHDR = replacement?.main10PQ ?? snapshot.main10PQ
        let nextConfiguration = Self.configuration(width: width, height: height, settings: settings,
                                                   includesCursor: snapshot.2, chromaSubsampling: effectiveChroma,
                                                   colorSpace: capture.colorSpace, capturesAudio: snapshot.14, main10PQ: effectiveHDR)
        let screenshotConfiguration = Self.configuration(width: width, height: height, settings: settings,
                                                         includesCursor: snapshot.2, chromaSubsampling: effectiveChroma,
                                                         colorSpace: capture.colorSpace, capturesAudio: false, main10PQ: effectiveHDR)
        do { try await pauseAtFrameBoundary() }
        catch { replacement?.stop(); throw error }
        do {
            try Task.checkCancellation()
            try await snapshot.0.updateContentFilter(capture.filter)
            try await snapshot.0.updateConfiguration(nextConfiguration)
            let changedAt = mach_absolute_time()
            try Task.checkCancellation()
            var freshStaticSample: (CVPixelBuffer, CMTime)?
            if !queue.sync(execute: { cursorGate.needsFreshFrame }) {
                let sample: CMSampleBuffer? = try await CallbackOperation.run { finish in
                    SCScreenshotManager.captureSampleBuffer(contentFilter: capture.filter,
                                                            configuration: screenshotConfiguration) { sample, _ in
                        finish(.success(sample))
                    }
                }
                if let sample, CMSampleBufferIsValid(sample), let image = CMSampleBufferGetImageBuffer(sample) {
                    freshStaticSample = (image, CMSampleBufferGetPresentationTimeStamp(sample))
                }
            }
            try Task.checkCancellation()
            try queue.sync {
                guard running, stream === snapshot.0 else { throw CancellationError() }
                if !canReuseEncoder || encoder == nil || frameFlow.encodingFailed {
                    let nextEncoder = try replacement ?? makeEncoder(width: width, height: height, settings: settings,
                                                                     codec: targetCodec, chromaSubsampling: requestedChroma,
                                                                     colorSpace: capture.colorSpace, id: id, main10PQ: snapshot.main10PQ)
                    let old = encoder
                    encoderID = id
                    encoder = nextEncoder
                    encoderHardwareChecked = false
                    encoderHardware = nil
                    presentationTimeline = VideoPresentationTimeline()
                    old?.stop()
                }
                encodingTimingLock.withLock { encodingStarted.removeAll(); encodeTiming.cancel() }
                lastCaptureDiagnostics = nil
                displayID = capture.displayID
                displayChangeTime = effectiveHDR || snapshot.main10PQ ? changedAt : nil
                activeFilter = capture.filter
                if let excludedWindows { excludedWindowIDs = excludedWindows }
                sourceWidth = capture.sourceWidth
                sourceHeight = capture.sourceHeight
                captureColorSpace = capture.colorSpace
                outputWidth = width
                outputHeight = height
                let wasMediaHeld = frameFlow.mediaHold
                frameFlow = VideoFrameFlow(sequence: frameFlow.sequence)
                if wasMediaHeld { frameFlow.prepareMediaRecovery() }
                frameDropper.reset()
                cancelRefinement()
                if cursorGate.needsFreshFrame {
                    latest = nil
                    lastCapture = nil
                    appliedCursorIncluded = nil
                } else if let freshStaticSample {
                    latest = (freshStaticSample.0, freshStaticSample.1, nil)
                    lastCapture = latest
                    lastCaptureAt = SessionClock.now
                } else {
                    latest = nil
                    lastCapture = nil
                }
                discardMismatchedFrame()
            }
            return VideoStreamState(settings: settings, width: width, height: height)
        } catch {
            replacement?.stop()
            if queue.sync(execute: { running && stream === snapshot.0 }) {
                do {
                    if let oldFilter = snapshot.6 { try await snapshot.0.updateContentFilter(oldFilter) }
                    try await snapshot.0.updateConfiguration(Self.configuration(width: snapshot.9, height: snapshot.10,
                        settings: snapshot.1, includesCursor: snapshot.2,
                        chromaSubsampling: snapshot.4, colorSpace: snapshot.11, capturesAudio: snapshot.14, main10PQ: snapshot.main10PQ))
                    queue.sync {
                        guard running, stream === snapshot.0 else { return }
                        frameFlow.requestKeyFrame()
                        discardMismatchedFrame()
                        reconfiguring = false
                        pump()
                    }
                } catch let rollbackError {
                    queue.async { [weak self] in
                        self?.reportError(rollbackError, message: "显示器切换失败且无法恢复原配置：\(rollbackError.localizedDescription)")
                    }
                }
            }
            throw error
        }
    }

    // A private playback window is shown only after every forward capture stops
    // accepting samples. Upon dismissal, discard captures queued by the compositor.
    func setLocalPresentationVisible(_ visible: Bool) {
        queue.sync {
            reversePlaybackGate.setPlaybackVisible(visible, at: mach_absolute_time())
            latest = nil
            lastCapture = nil
            cancelRefinement()
            frameFlow.cancelEncoding()
            frameFlow.requestKeyFrame()
            completeFrameBoundary()
        }
    }

    func setSessionPaused(_ paused: Bool) async throws -> Bool {
        let snapshot = try queue.sync { () throws -> (SCStream, Bool, Bool) in
            guard running, captureStarted, let stream else { throw DeskError.invalid("屏幕采集尚未就绪") }
            if let operation = cursorOperationID { cancelCursorOperation(operation); throw DeskError.invalid("光标采集正在更新，请稍后暂停或恢复") }
            if let waiter = cursorFrameWaiter {
                cancelCursorRequest(waiter.id)
                throw DeskError.invalid("正在等待光标采集的新画面")
            }
            return (stream, sessionPaused, appliedCursorIncluded ?? lastConfirmedCursorIncluded)
        }
        let current = snapshot.0
        try await pauseAtFrameBoundary()
        do {
            try Task.checkCancellation()
            let pendingCursor = try queue.sync { () throws -> Bool? in
                guard running, stream === current else { throw CancellationError() }
                sessionPaused = paused
                syncAudioDeliveryState()
                if paused {
                    frameFlow.resetRecoveryWait()
                    reconfiguring = false
                    cancelRefinement()
                } else {
                    frameFlow.requestKeyFrame()
                    if cursorGate.needsFreshFrame { return cursorGate.included }
                    latest = lastCapture
                    latest?.2 = nil
                    discardMismatchedFrame()
                }
                return nil
            }
            if let pendingCursor {
                do { try await applyCursorConfiguration(pendingCursor, stream: current) }
                catch {
                    if case CursorConfigurationError.configurationTimeout = error { throw error }
                    try await restoreCursorConfiguration(snapshot.2, stream: current)
                    throw error
                }
            }
            // The caller sends the resume result before releasing the new keyframe.
            return paused
        } catch {
            queue.sync {
                guard running, stream === current else { return }
                sessionPaused = snapshot.1
                syncAudioDeliveryState()
                reconfiguring = false
                pump()
            }
            throw error
        }
    }

    func setAudioCaptureEnabled(_ enabled: Bool) async throws {
        try Task.checkCancellation()
        let prepared = try queue.sync { () throws -> (stream: SCStream, config: SCStreamConfiguration, newlyAttached: Bool)? in
            guard running, captureStarted, let stream else {
                throw DeskError.invalid("屏幕采集尚未就绪")
            }
            guard !reconfiguring, cursorOperationID == nil, cursorFrameWaiter == nil else {
                throw DeskError.invalid("正在调整画面采集配置，请稍后重试远端声音")
            }
            if capturesAudio == enabled && audioOutputAttached == enabled {
                return nil
            }
            if let sharedSource { try sharedCapture?.requireExclusive(sharedSource) }
            var newlyAttached = false
            if enabled && !audioOutputAttached {
                try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
                audioOutputAttached = true
                newlyAttached = true
            }
            if !enabled {
                capturesAudio = false
                syncAudioDeliveryState()
            }
            let nextConfig = Self.configuration(
                width: outputWidth,
                height: outputHeight,
                settings: currentSettings,
                includesCursor: cursorGate.included,
                chromaSubsampling: encoder?.chromaSubsampling ?? .yuv420,
                colorSpace: captureColorSpace,
                capturesAudio: enabled, main10PQ: encoder?.main10PQ == true, framing: applicationFraming
            )
            return (stream, nextConfig, newlyAttached)
        }
        guard let prepared else { return }
        do {
            try await prepared.stream.updateConfiguration(prepared.config)
            try queue.sync {
                guard running, stream === prepared.stream else { throw CancellationError() }
                capturesAudio = enabled
                if !enabled, audioOutputAttached {
                    try? prepared.stream.removeStreamOutput(self, type: .audio)
                    audioOutputAttached = false
                }
                syncAudioDeliveryState()
            }
        } catch {
            queue.sync {
                guard running, stream === prepared.stream else { return }
                if enabled {
                    capturesAudio = false
                    if prepared.newlyAttached, audioOutputAttached {
                        try? prepared.stream.removeStreamOutput(self, type: .audio)
                        audioOutputAttached = false
                    }
                }
                syncAudioDeliveryState()
            }
            throw error
        }
    }

    /// Leaves exactly these windows (the privacy curtain) out of the capture; every other window,
    /// QuietDesk's own included, stays visible to the viewer. An empty list captures everything.
    func setExcludedWindows(_ windowIDs: [CGWindowID]) async throws {
        let wanted = Set(windowIDs)
        // The inclusion filter already omits our curtain. Retain the IDs for an explicit desktop return.
        if queue.sync(execute: {
            guard running, applicationFraming != nil else { return false }
            excludedWindowIDs = wanted
            return true
        }) { return }
        // A cursor change in progress finishes first; cancelling it would force a rollback that
        // needs yet another fresh frame, which a still screen may never deliver.
        var snapshot: (SCStream, CGDirectDisplayID)?
        for attempt in 0..<100 {
            let busy = try queue.sync { () throws -> Bool in
                guard running, let stream, let displayID else { throw DeskError.invalid("屏幕采集尚未就绪") }
                if cursorOperationID != nil || cursorFrameWaiter != nil { return true }
                if excludedWindowIDs != wanted {
                    if let sharedSource { try sharedCapture?.requireExclusive(sharedSource) }
                    snapshot = (stream, displayID)
                }
                return false
            }
            guard busy else { break }
            guard attempt < 99 else { throw DeskError.invalid("光标采集正在更新，请稍后调整防窥") }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard let snapshot else { return }
        var display: SCDisplay?
        var excluded: [SCWindow] = []
        // A window ordered in a moment ago can take a few frames to show up in shareable content.
        for attempt in 0..<20 {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            display = content.displays.first(where: { $0.displayID == snapshot.1 })
            excluded = content.windows.filter { wanted.contains($0.windowID) }
            if excluded.count == wanted.count { break }
            guard attempt < 19 else { throw DeskError.invalid("无法从采集中排除防窥遮罩，防窥未开启") }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard let display else { throw DeskError.invalid("共享的显示器已变化，请等待重新连接") }
        let filter = SCContentFilter(display: display, excludingWindows: excluded)
        try Task.checkCancellation()
        try await snapshot.0.updateContentFilter(filter)
        try Task.checkCancellation()
        try queue.sync {
            guard running, stream === snapshot.0 else { throw CancellationError() }
            activeFilter = filter
            excludedWindowIDs = wanted
            frameFlow.requestKeyFrame()
        }
    }

    private func pauseAtFrameBoundary(cursorOperation: UUID? = nil) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                if let cursorOperation,
                   cursorOperationID != cursorOperation || cancelledCursorOperationID == cursorOperation {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                guard running, captureStarted, !reconfiguring else {
                    continuation.resume(throwing: DeskError.invalid("共享未就绪或正在调整画质"))
                    return
                }
                reconfiguring = true
                lastCaptureDiagnostics = nil
                if frameFlow.isIdle && !softwareEncoding.busy { continuation.resume(); return }
                let token = UUID()
                idleWaiter = (token, continuation)
                queue.asyncAfter(deadline: .now() + 8) { [weak self] in
                    guard let self, let waiter = self.idleWaiter, waiter.0 == token else { return }
                    self.idleWaiter = nil
                    self.reconfiguring = false
                    waiter.1.resume(throwing: DeskError.invalid("仍有视频帧未确认，请稍后重试调整"))
                    self.pump()
                }
            }
        }
    }

    func resumeAfterReconfiguration() {
        queue.async { [weak self] in
            guard let self, self.running else { return }
            self.reconfiguring = false
            self.pump()
        }
    }

    private func replaceRecoveryEncoder(requireSameFormat: Bool) -> Bool {
        guard !softwareEncoding.busy else { return false }
        let id = UUID()
        let old = encoder
        let replacement: VideoEncoder
        do {
            replacement = try makeEncoder(width: outputWidth, height: outputHeight, settings: currentSettings,
                                          codec: old?.codec ?? .h264, chromaSubsampling: old?.chromaSubsampling ?? .yuv420,
                                          colorSpace: captureColorSpace, id: id, main10PQ: old?.main10PQ == true)
        } catch {
            onDiagnosticError?(error)
            return false
        }
        guard replacement.main10PQ == (old?.main10PQ == true),
              !requireSameFormat || (replacement.codec == old?.codec && replacement.chromaSubsampling == old?.chromaSubsampling) else {
            replacement.stop()
            return false
        }
        encoderID = id
        encoder = replacement
        encoderHardwareChecked = false
        encoderHardware = nil
        encodingTimingLock.withLock { encodingStarted.removeAll(); encodeTiming.cancel() }
        presentationTimeline = VideoPresentationTimeline()
        // Completing an old encoder must not block the new epoch or wait for a lost decoder ACK.
        encoderCleanupQueue.async { old?.stop() }
        return true
    }

    // Reuse the running encoder on a normal recovery. VideoFrameFlow fences
    // any earlier in-flight callbacks on the capture queue.
    func prepareMediaRecovery(completion: @escaping (Bool) -> Void) {
        queue.async { [weak self] in
            guard let self, self.running, self.captureStarted, !self.reconfiguring, !self.sessionPaused else {
                completion(false)
                return
            }
            if !self.frameFlow.encodingFailed, self.encoder != nil {
                self.encodingTimingLock.withLock { self.encodingStarted.removeAll(); self.encodeTiming.cancel() }
            } else if !self.replaceRecoveryEncoder(requireSameFormat: false) {
                completion(false)
                return
            }
            self.lastCaptureDiagnostics = nil
            self.acknowledgements.removeAll()
            self.frameFlow.prepareMediaRecovery()
            self.frameDropper.reset()
            self.cancelRefinement()
            self.latest = self.lastCapture
            self.latest?.2 = nil
            self.discardMismatchedFrame()
            completion(true)
        }
    }

    func produceMediaRecoveryFrame() {
        queue.async { [weak self] in
            guard let self, self.running, !self.reconfiguring, !self.sessionPaused,
                  !self.reversePlaybackGate.isSuppressed, self.frameFlow.mediaHold else { return }
            if self.latest == nil {
                self.latest = self.lastCapture
                self.latest?.2 = nil
            }
            self.frameFlow.requestMediaRecoveryFrame()
            self.pump()
        }
    }

    func enableReferenceRefresh() {
        queue.async { [weak self] in self?.referencesNegotiated = true }
    }

    func confirmDecodedReference(_ sequence: UInt32) {
        queue.async { [weak self] in
            guard let self, self.frameFlow.waiting[sequence] != nil else { return }
            self.encoder?.confirmDecodedReference(sequence)
        }
    }

    func refreshFromReference(_ submitted: @escaping (UInt32?) -> Void) {
        queue.async { [weak self] in
            guard let self else { submitted(nil); return }
            self.submitReferenceRefresh(submitted, retryOnDrop: self.currentSettings.megabits == 2 && self.prefersLastPrediction)
        }
    }

    private func submitReferenceRefresh(_ submitted: @escaping (UInt32?) -> Void, retryOnDrop: Bool) {
        guard running, captureStarted, !sessionPaused, !reconfiguring, !softwareEncoding.busy,
              !frameFlow.mediaHold, !frameFlow.forceKeyFrame, !frameFlow.encodingFailed,
              !recordingRequested, referencesNegotiated, encoder?.canRefreshReference == true,
              lastCapture != nil else { submitted(nil); return }
        // Fence stale encoder callbacks without holding the capture pump
        // or replacing the current encoder, decoder or presentation clock.
        frameFlow.cancelEncoding()
        encodingTimingLock.withLock { encodingStarted.removeAll(); encodeTiming.cancel() }
        frameDropper.reset()
        cancelRefinement()
        if latest == nil { latest = lastCapture; latest?.2 = nil }
        pump(refreshReference: true)
        frameFlow.awaitReferenceOutput(submitted, retryOnDrop: retryOnDrop)
    }

    func enableScrollPatches() {
        queue.async { [weak self] in self?.scrollPatchesNegotiated = true }
    }

    /// Movies consume the native bitstream. Stop making patches as soon as a
    /// recording request arrives, before consent and the recording IDR.
    func setRecordingRequested(_ requested: Bool) {
        queue.async { [weak self] in self?.recordingRequested = requested }
    }

    /// A viewer that starts recording mid-session needs parameter sets; continuous motion never emits them unasked.
    func requestKeyFrame() {
        queue.async { [weak self] in
            guard let self, self.running, !self.reconfiguring, !self.sessionPaused else { return }
            if self.latest == nil {
                self.latest = self.lastCapture
                self.latest?.2 = nil
            }
            self.frameFlow.requestKeyFrame()
            self.pump()
        }
    }

    func resumeMediaFrames() {
        queue.async { [weak self] in
            guard let self, self.running, !self.reconfiguring, !self.sessionPaused,
                  self.frameFlow.resumeMediaFrames() else { return }
            // A pass that fell due during the hold runs now that frames may flow again.
            self.armRefinementTimer()
            self.pump()
        }
    }

    func setReceiverFrameWindow(_ limit: Int?) {
        queue.async { [self] in
            receiverFrameWindow = limit
            pump()
        }
    }

    func acknowledge(_ number: UInt32) {
        acknowledge(number, legacyViewer: false)
    }

    func acknowledge(_ number: UInt32, legacyViewer: Bool) {
        queue.async { [weak self] in
            guard let self, self.frameFlow.acknowledge(number, legacyViewer: legacyViewer) else { return }
            self.diagnostics?.record(.videoAck, since: self.acknowledgements.removeValue(forKey: number),
                                     kind: .video, identifier: UInt64(number))
            self.diagnostics?.recordValue(.videoOutstanding, self.frameFlow.outstanding)
            self.completeFrameBoundary()
        }
    }

    private func completeFrameBoundary() {
        if frameFlow.isIdle, !softwareEncoding.busy, let waiter = idleWaiter {
            idleWaiter = nil
            waiter.1.resume()
        }
        pump()
    }

    func stop() async {
        let old: CaptureLifecycle? = queue.sync {
            running = false
            captureStarted = false
            reconfiguring = false
            latest = nil
            lastCapture = nil
            lastCaptureDiagnostics = nil
            cancelRefinement()
            refinementTimer?.cancel()
            refinementTimer = nil
            frameDropper.reset()
            framePacingTimer?.cancel()
            framePacingTimer = nil
            stopQualityProbeOnQueue()
            if let waiter = cursorFrameWaiter { finishCursorFrameWaiter(waiter.id, result: .failure(CancellationError())) }
            cursorGate = CursorCaptureGate()
            appliedCursorIncluded = nil
            lastConfirmedCursorIncluded = true
            cursorOperationID = nil
            cancelledCursorOperationID = nil
            cancelledCursorRequestID = nil
            cursorRollingBack = false
            encodingTimingLock.withLock { encodingStarted.removeAll(); encodeTiming.cancel() }
            acknowledgements.removeAll()
            frameFlow.cancelEncoding()
            frameFlow = VideoFrameFlow(sequence: frameFlow.sequence)
            frameDropper.reset()
            presentationTimeline = VideoPresentationTimeline()
            if let waiter = idleWaiter { idleWaiter = nil; waiter.1.resume(throwing: CancellationError()) }
            watchdog?.cancel()
            watchdog = nil
            if let encoder, encoder.requiresScreenFrameDrain {
                softwareEncoding.retire(encoder)
                softwareEncoding = SoftwareScreenEncoding()
            } else { encoder?.stop() }
            encoder = nil
            var old = lifecycle
            if let stream {
                if audioOutputAttached { try? stream.removeStreamOutput(self, type: .audio) }
                if let sharedSource, let sharedCapture {
                    old = sharedCapture.detach(self, from: sharedSource)
                } else {
                    try? stream.removeStreamOutput(self, type: .screen)
                }
            }
            sharedSource = nil
            capturesAudio = false
            audioOutputAttached = false
            syncAudioDeliveryState()
            activeFilter = nil
            windowCaptureSignalAt = nil
            applicationFraming = nil
            displayChangeTime = nil
            stream = nil
            lifecycle = nil
            return old
        }
        await old?.stop()
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        queue.async { [weak self] in
            guard let self, self.running, self.stream === stream else { return }
            if self.windowCaptureSignalAt != nil {
                self.endSelectedWindow("窗口共享已停止：\(error.localizedDescription)")
                return
            }
            if let waiter = self.cursorFrameWaiter { self.finishCursorFrameWaiter(waiter.id, result: .failure(error)) }
            if (error as NSError).domain == SCStreamErrorDomain,
               (error as NSError).code == SCStreamError.Code.userStopped.rawValue {
                self.onUserStop?()
                return
            }
            self.reportError(error, message: "屏幕采集停止：\(error.localizedDescription)")
        }
    }

    func streamDidBecomeInactive(_ stream: SCStream) {
        endSelectedWindow(stream, reason: "所选窗口已关闭")
    }

    func outputVideoEffectDidStart(for stream: SCStream) {
        endSelectedWindow(stream, reason: "所选窗口的共享画面启用了视频效果")
    }

    private func endSelectedWindow(_ stream: SCStream, reason: String) {
        queue.async { [weak self] in
            guard let self, self.stream === stream else { return }
            self.endSelectedWindow(reason)
        }
    }

    /// Some macOS versions attach CGRect.null to every normal frame. Reject a real
    /// presenter overlay or an unknown value, but allow a missing or explicitly empty rect.
    static func hasPresenterOverlay(_ value: Any?) -> Bool {
        guard let value else { return false }
        let rect: CGRect
        if let raw = value as? [String: Any], let decoded = CGRect(dictionaryRepresentation: raw as CFDictionary) {
            rect = decoded
        } else if let decoded = value as? CGRect {
            rect = decoded
        } else { return true }
        return !(rect.size == .zero && (rect.isNull || (rect.origin.x.isFinite && rect.origin.y.isFinite)))
    }

    private func endSelectedWindow(_ reason: String) {
        guard running, windowCaptureSignalAt != nil else { return }
        running = false
        reportError(DeskError.invalid(reason))
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        if type == .audio {
            guard CMSampleBufferIsValid(sampleBuffer), CMSampleBufferDataIsReady(sampleBuffer) else { return }
            let handler = audioCallbackLock.withLock { audioDeliveryStream == ObjectIdentifier(stream) ? _onAudioSample : nil }
            handler?(sampleBuffer)
            return
        }
        guard type == .screen else { return }
        guard running, self.stream === stream, CMSampleBufferIsValid(sampleBuffer),
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let info = attachments.first,
              let status = info[.status] as? Int else { return }
        if windowCaptureSignalAt != nil {
            if #available(macOS 14.2, *), Self.hasPresenterOverlay(info[.presenterOverlayContentRect]) {
                endSelectedWindow("所选窗口的共享画面启用了视频效果")
                return
            }
            switch SCFrameStatus(rawValue: status) {
            case .complete, .idle, .started: windowCaptureSignalAt = SessionClock.now
            default:
                endSelectedWindow("所选窗口已不可共享")
                return
            }
        }
        guard status == SCFrameStatus.complete.rawValue,
              let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        if !reconfiguring, (CVPixelBufferGetWidth(buffer) != outputWidth || CVPixelBufferGetHeight(buffer) != outputHeight) { return }
        guard reconfiguring || acceptsCaptureFormat(buffer) else { return }
        let displayTime = attachments.first?[.displayTime] as? UInt64
        guard reversePlaybackGate.permitsFrame(displayTime: displayTime) else { return }
        if let displayChangeTime {
            guard let displayTime, displayTime >= displayChangeTime else { return }
            self.displayChangeTime = nil
        }
        let cursorFrame = cursorGate.observe(sampleBuffer, displayTime: displayTime)
        guard cursorFrame.retain else { return }
        if cursorFrame.completed == nil, !cursorGate.needsFreshFrame, lastCapture != nil,
           !frameFlow.forceKeyFrame, !frameFlow.mediaHold,
           !TimeBudgetFrameDropper.hasDirtyRegions(attachments) {
            return
        }
        if captureStarted, !sessionPaused, !reconfiguring, diagnostics?.isEnabled == true {
            diagnostics?.record(.captureInterval, since: lastCaptureDiagnostics, kind: .video)
            lastCaptureDiagnostics = diagnostics?.start()
        } else { lastCaptureDiagnostics = nil }
        if latest != nil, !latestIsRefinement, !sessionPaused, !reconfiguring { diagnostics?.recordValue(.captureReplaced, 1) }
        // SCK presentation time is not in the SessionClock domain.
        latest = (buffer, CMSampleBufferGetPresentationTimeStamp(sampleBuffer), diagnostics?.start())
        lastCapture = latest
        lastCaptureAt = SessionClock.now
        latestIsRefinement = false
        latestRefinementPass = nil
        refinement.wait()
        if let request = cursorFrame.completed {
            appliedCursorIncluded = cursorGate.included
            lastConfirmedCursorIncluded = cursorGate.included
            finishCursorFrameWaiter(request, result: .success(()))
        }
        pump()
    }

    // Runs on the capture queue once a frame's output was handed on.
    private func scheduleRefinement(after packet: VideoPacket, isRefinement: Bool) {
        let now = SessionClock.now
        previousScreenFrame = isRefinement || packet.hasParameterSets ? nil : (packet.payloadBytes, packet.sequence)
        if isRefinement {
            refinement.refined(at: now, lumaMSE: packet.lumaMSE)
        } else {
            let budget = StaticFrameRefinement.frameBudgetBytes(for: currentSettings)
            refinement.encoded(bytes: packet.payloadBytes, keyFrame: !packet.sps.isEmpty, budgetBytes: budget, at: now,
                               scrollDisplacement: packet.isScrollPatch ? packet.scrollDisplacement : nil, height: outputHeight)
        }
        armRefinementTimer()
    }

    func noteScrollBegan() {
        queue.async { [weak self] in
            guard let self, self.running, self.captureStarted, !self.reconfiguring, !self.sessionPaused,
                  self.allowsStaticRefinement, !self.frameFlow.mediaHold, !self.recordingRequested,
                  self.qualityProbeUntil == nil, self.refinement.deferForScroll(at: SessionClock.now) else { return }
            self.armRefinementTimer()
        }
    }

    private func armRefinementTimer() {
        guard allowsStaticRefinement, !videoSendBacklogLimited, let dueAt = refinement.dueAt else { return }
        let timer: DispatchSourceTimer
        if let refinementTimer { timer = refinementTimer }
        else {
            timer = DispatchSource.makeTimerSource(queue: queue)
            timer.setEventHandler { [weak self] in self?.refineIfDue() }
            refinementTimer = timer
            timer.resume()
        }
        timer.schedule(deadline: .now() + max(0, dueAt - SessionClock.now), leeway: .milliseconds(20))
    }

    // Replays the last capture only while nothing newer waits, and never across a pause, a reconfiguration,
    // a cursor change awaiting its fresh frame or a media recovery hold. Its time advances by the real wait.
    private func refineIfDue() {
        let now = SessionClock.now
        guard running, captureStarted, !reconfiguring, !sessionPaused, !cursorGate.needsFreshFrame,
              !videoSendBacklogLimited,
              !frameFlow.mediaHold, !frameFlow.encodingFailed,
              refinement.isDue(at: now), latest == nil, let last = lastCapture,
              CVPixelBufferGetWidth(last.0) == outputWidth, CVPixelBufferGetHeight(last.0) == outputHeight else { return }
        let passNumber = refinement.nextPassNumber
        refinement.wait()
        latest = (last.0, CMTimeAdd(last.1, CMTime(seconds: max(0, now - lastCaptureAt), preferredTimescale: 1_000_000)), nil)
        latestIsRefinement = true
        latestRefinementPass = passNumber
        pump()
    }

    private var prefersLastPrediction: Bool {
        currentSettings.megabits <= 6 && currentSettings.framesPerSecond >= 30
            && outputWidth * outputHeight >= 1920 * 1080 && encoder?.codec == .hevc
            && encoder?.chromaSubsampling == .yuv420 && encoder?.main10PQ == false
    }

    private var canRetryLastCapture: Bool {
        running && captureStarted && allowsStaticRefinement && !reconfiguring && !sessionPaused
            && !cursorGate.needsFreshFrame && !reversePlaybackGate.isSuppressed && frameFlow.allowsLastCaptureRetry
            && !recordingRequested && qualityProbeUntil == nil
    }

    private func cancelRefinement(keepLastCaptureRetry: Bool = false) {
        if !keepLastCaptureRetry { lastCaptureRetry = LastCaptureRetry() }
        previousScreenFrame = nil
        refinement.cancel()
        if latestIsRefinement { latest = nil; latestIsRefinement = false; latestRefinementPass = nil }
    }

    /// Enables or stops bounded test-frame generation on a static screen during a manual route benchmark.
    func setQualityProbe(enabled: Bool, durationSeconds: Int) {
        queue.async { [weak self] in
            guard let self else { return }
            guard enabled, durationSeconds > 0 else {
                self.stopQualityProbeOnQueue()
                return
            }
            let clamped = Double(min(QualityProbeControl.maximumDurationSeconds,
                                     max(QualityProbeControl.minimumDurationSeconds, durationSeconds)))
            self.qualityProbeUntil = SessionClock.now + clamped
            self.qualityProbeTicks = 0
            let timer: DispatchSourceTimer
            if let existing = self.qualityProbeTimer {
                timer = existing
            } else {
                timer = DispatchSource.makeTimerSource(queue: self.queue)
                timer.setEventHandler { [weak self] in self?.tickQualityProbeOnQueue() }
                self.qualityProbeTimer = timer
                timer.resume()
            }
            timer.schedule(deadline: .now() + .milliseconds(33), repeating: .milliseconds(33), leeway: .milliseconds(5))
        }
    }

    private func stopQualityProbeOnQueue() {
        qualityProbeUntil = nil
        qualityProbeTicks = 0
        qualityProbeTimer?.cancel()
        qualityProbeTimer = nil
    }

    private func tickQualityProbeOnQueue() {
        let now = SessionClock.now
        guard let until = qualityProbeUntil, now < until else {
            stopQualityProbeOnQueue()
            return
        }
        guard running, captureStarted, !reconfiguring, !sessionPaused, !cursorGate.needsFreshFrame,
              !frameFlow.mediaHold, !frameFlow.encodingFailed else { return }
        let targetFPS = max(10, min(30, currentSettings.framesPerSecond))
        let minIdle = 0.85 / Double(targetFPS)
        guard latest == nil, now - lastCaptureAt >= minIdle, let last = lastCapture,
              CVPixelBufferGetWidth(last.0) == outputWidth, CVPixelBufferGetHeight(last.0) == outputHeight else { return }
        qualityProbeTicks += 1
        // Emit a full keyframe once per ~1s and high-quality refinement slices between them so even a motionless
        // remote desktop exercises real multi-fragment UDP video bitrate, pacing, and packet-loss detection.
        if qualityProbeTicks % UInt64(targetFPS) == 0 {
            frameFlow.requestKeyFrame()
            latestIsRefinement = false
            latestRefinementPass = nil
        } else if qualityProbeTicks % 8 == 0 {
            latestIsRefinement = true
            latestRefinementPass = 4
        } else {
            latestIsRefinement = false
            latestRefinementPass = nil
        }
        latest = (last.0, CMTimeAdd(last.1, CMTime(seconds: max(0.001, now - lastCaptureAt), preferredTimescale: 1_000_000)), nil)
        pump()
    }

    private func acceptsCaptureFormat(_ image: CVPixelBuffer) -> Bool {
        if encoder?.main10PQ == true { return VideoColorProfile.isPQCapture(image) }
        return CVPixelBufferGetPixelFormatType(image) != kCVPixelFormatType_444YpCbCr10BiPlanarFullRange
    }

    private func discardMismatchedFrame() {
        if let latest, CVPixelBufferGetWidth(latest.0) != outputWidth
            || CVPixelBufferGetHeight(latest.0) != outputHeight || !acceptsCaptureFormat(latest.0) {
            self.latest = nil
            lastCapture = nil
        }
    }

    private func armFramePacingTimer(after delay: TimeInterval) {
        let timer: DispatchSourceTimer
        if let framePacingTimer { timer = framePacingTimer }
        else {
            timer = DispatchSource.makeTimerSource(queue: queue)
            timer.setEventHandler { [weak self] in self?.pump() }
            framePacingTimer = timer
            timer.resume()
        }
        timer.schedule(deadline: .now() + max(0.001, delay), leeway: .milliseconds(1))
    }

    private func pump(refreshReference: Bool = false) {
        guard running, captureStarted, !reconfiguring, !sessionPaused, !reversePlaybackGate.isSuppressed,
              !cursorGate.needsFreshFrame, !frameFlow.encodingFailed, !softwareEncoding.busy else { return }
        discardMismatchedFrame()
        let now = SessionClock.now
        var candidate = latest
        if candidate == nil, let due = lastCaptureRetry.dueAt {
            guard canRetryLastCapture, let last = lastCapture, acceptsCaptureFormat(last.0),
                  CVPixelBufferGetWidth(last.0) == outputWidth, CVPixelBufferGetHeight(last.0) == outputHeight else {
                lastCaptureRetry = LastCaptureRetry()
                return
            }
            if now < due { armFramePacingTimer(after: due - now); return }
            // As with a still pass, advance encoder time by the actual wait.
            // Keep the capture itself unchanged so newer frames always win.
            let age = CMTime(seconds: max(0, now - lastCaptureAt), preferredTimescale: 1_000_000)
            candidate = (last.0, CMTimeAdd(last.1, age), nil)
        }
        let retryingLastCapture = latest == nil
        let retryPrediction = retryingLastCapture && lastCaptureRetry.preferPrediction
        let drainedRetry = retryingLastCapture && lastCaptureRetry.canUseDrainedBudget(flow: frameFlow)
        guard let latest = candidate else {
            // A one-shot timer may have fired during a configuration that was cancelled or rolled back.
            armRefinementTimer()
            return
        }
        let sampleSeconds = !retryingLastCapture && latest.1.isNumeric ? latest.1.seconds : nil
        if let delay = frameDropper.retryDelay(at: now, sampleSeconds: sampleSeconds,
                                               framesPerSecond: currentSettings.framesPerSecond,
                                               forceKeyFrame: frameFlow.forceKeyFrame || frameFlow.mediaHold,
                                               isRefinement: latestIsRefinement) {
            armFramePacingTimer(after: delay)
            return
        }
        guard let encoder else { return }
        let encodes = currentSettings.framesPerSecond >= 60 && !encoder.needsScrollReference ? 2 : 1
        let credits = VideoFrameFlow.maximumOutstandingFrames(for: currentSettings, receiverLimit: receiverFrameWindow)
        guard let frame = frameFlow.begin(at: now, maximumConcurrentEncodes: encodes, maximumOutstandingFrames: credits,
                                          isRefinement: latestIsRefinement, deferDropRecovery: retryPrediction || drainedRetry) else {
            if !latestIsRefinement, now - lastCreditWaitReport >= 0.2,
               frameFlow.isWaitingForReceiverCredit(maximumConcurrentEncodes: encodes, maximumOutstandingFrames: credits) {
                lastCreditWaitReport = now
                onFrameCreditWait?()
            }
            return
        }
        if retryingLastCapture { lastCaptureRetry.submitted() }
        frameDropper.recordSubmission(at: now, sampleSeconds: sampleSeconds, isRefinement: latestIsRefinement)
        let submittedRefinementPass = latestIsRefinement ? latestRefinementPass : nil
        self.latest = nil
        latestIsRefinement = false
        latestRefinementPass = nil
        let presentationTime: CMTime
        do { presentationTime = try presentationTimeline.next(encoderID: encoderID, time: latest.1) }
        catch { failEncoding(error); return }
        if diagnostics?.isEnabled == true {
            if !encoderHardwareChecked {
                encoderHardware = encoder.hardwareAccelerationStatus
                encoderHardwareChecked = true
            }
            if let encoderHardware { diagnostics?.recordValue(.encoderHardware, encoderHardware ? 1 : 0) }
        }
        diagnostics?.record(.captureAge, since: latest.2, kind: .video, identifier: UInt64(frame.sequence))
        diagnostics?.recordValue(.videoOutstanding, frameFlow.outstanding)
        let timing = diagnostics?.start()
        let submittedAt = SessionClock.now
        encodingTimingLock.withLock {
            if let timing { encodingStarted[frame.sequence] = (encoderID, timing) }
            encodeTiming.begin(encoderID: encoderID, sequence: frame.sequence, at: submittedAt)
        }
        let submitTiming = diagnostics?.start()
        do {
            let frameBuffer = latest.0
            let previous = allowsStaticRefinement && qualityProbeUntil == nil && !retryingLastCapture ? previousScreenFrame : nil
            let adaptiveScreen = allowsStaticRefinement && !recordingRequested && qualityProbeUntil == nil
            if referencesNegotiated && frame.forceKeyFrame { encoder.enableLongTermReferences() }
            let scrollReference = scrollPatchesNegotiated && !recordingRequested ? previous?.sequence : nil
            let recoveryFrame = currentSettings.relayVideoKbpsV1 == nil
                ? adaptiveScreen && (frame.recoveringDrops || (frameFlow.mediaHold && frame.sequence > 1))
                : frameFlow.retryingOversizedRelayIDR
            func submit() throws {
                try encoder.encode(frameBuffer, time: presentationTime, sequence: frame.sequence,
                                   forceKeyFrame: frame.forceKeyFrame,
                                   refinementPass: frame.isRefinement ? (submittedRefinementPass ?? 1) : nil,
                                   previousScreenFrameBytes: previous?.bytes, scrollReferenceSequence: scrollReference,
                                   refreshReference: refreshReference, recoveryFrame: recoveryFrame,
                                   paceScreenMotion: adaptiveScreen && (!retryingLastCapture || retryPrediction),
                                   drainedScreenRetry: adaptiveScreen && drainedRetry)
            }
            if encoder.requiresScreenFrameDrain {
                softwareEncoding.submit(at: submittedAt, returningTo: queue, encode: submit) { [weak self] result in
                    guard let self, self.running, self.encoder === encoder else { return }
                    self.diagnostics?.record(.encodeSubmit, since: submitTiming, kind: .video, identifier: UInt64(frame.sequence))
                    if case .failure(let error) = result {
                        self.failEncoding(error)
                        return
                    }
                    try? encoder.setVideoSendBacklogLimited(self.videoSendBacklogLimited)
                    self.completeEncodedFrames()
                }
                return
            }
            try submit()
            if encoder.scrollBitrateLimit != nil { refinement.noteScroll() }
            diagnostics?.record(.encodeSubmit, since: submitTiming, kind: .video, identifier: UInt64(frame.sequence))
        } catch {
            diagnostics?.record(.encodeSubmit, since: submitTiming, kind: .video, identifier: UInt64(frame.sequence))
            if refreshReference {
                frameFlow.cancelEncoding()
                encodingTimingLock.withLock { encodingStarted.removeAll(); encodeTiming.cancel() }
            } else { failEncoding(error) }
        }
    }

    deinit { watchdog?.cancel(); refinementTimer?.cancel(); framePacingTimer?.cancel() }
}

final class HostImmediateInputQueue: @unchecked Sendable {
    struct Item: Sendable {
        let input: RemoteInput
        let fromDatagram: Bool
        let permission: SessionPermissionTicket?
    }

    private let lock = NSLock()
    private var pending: [Item] = []
    private var backpressureResumes: [() -> Void] = []
    private var flushScheduled = false
    private var lastScroll: (item: Item, at: TimeInterval)?
    private var scrollTimer: UUID?
    let capacity: Int

    init(capacity: Int = 256) {
        self.capacity = max(1, capacity)
    }

    func enqueue(_ input: RemoteInput, permission: SessionPermissionTicket? = nil, resume: @escaping () -> Void) -> Bool {
        let item = Item(input: input, fromDatagram: false, permission: permission)
        let result = lock.withLock { () -> (resumeNow: Bool, scheduleFlush: Bool) in
            if let last = pending.last, let coalesced = Self.coalesce(previous: last, next: item) {
                pending[pending.count - 1] = Item(input: coalesced, fromDatagram: false, permission: permission)
            } else {
                pending.append(item)
            }
            let resumeNow = pending.count < capacity && backpressureResumes.isEmpty
            if !resumeNow {
                backpressureResumes.append(resume)
            }
            return (resumeNow, needsFlushLocked())
        }
        if result.resumeNow { resume() }
        return result.scheduleFlush
    }

    func enqueueDatagram(_ input: RemoteInput, permission: SessionPermissionTicket? = nil) -> Bool {
        let item = Item(input: input, fromDatagram: true, permission: permission)
        return lock.withLock { () -> Bool in
            if let last = pending.last, let coalesced = Self.coalesce(previous: last, next: item) {
                pending[pending.count - 1] = Item(input: coalesced, fromDatagram: true, permission: permission)
            } else if pending.count < capacity {
                pending.append(item)
            } else {
                return false
            }
            return needsFlushLocked()
        }
    }

    private func needsFlushLocked() -> Bool {
        // A phase boundary, click or incompatible permission must preempt the timer.
        if scrollTimer != nil, pending.count > 1 {
            scrollTimer = nil
            return true
        }
        defer { flushScheduled = true }
        return !flushScheduled
    }

    // Most events have already been paced by the viewer. Hold only a burst
    // that arrived within one 120 Hz interval of the previous changed event.
    func deferScrollFlush(at now: TimeInterval) -> (delay: TimeInterval, token: UUID)? {
        lock.withLock {
            guard scrollTimer == nil, pending.count == 1, let item = pending.first,
                  item.input.isContinuousPhasedScroll, let lastScroll, now >= lastScroll.at,
                  Self.coalesce(previous: lastScroll.item, next: item) != nil else { return nil }
            let delay = lastScroll.at + 1.0 / 120 - now
            guard delay > 0 else { return nil }
            let token = UUID()
            scrollTimer = token
            return (delay, token)
        }
    }

    func scheduleFlush(on queue: DispatchQueue, flush: @escaping @Sendable () -> Void) {
        guard let timer = deferScrollFlush(at: SessionClock.now) else { queue.async(execute: flush); return }
        queue.asyncAfter(deadline: .now() + timer.delay) { [weak self] in
            guard let self, self.lock.withLock({ self.scrollTimer == timer.token }) else { return }
            flush()
        }
    }

    func drainItems(at now: TimeInterval = SessionClock.now) -> (items: [Item], resumes: [() -> Void]) {
        lock.withLock {
            flushScheduled = false
            scrollTimer = nil
            if let last = pending.last { lastScroll = last.input.isContinuousPhasedScroll ? (last, now) : nil }
            let items = pending
            let resumes = backpressureResumes
            pending.removeAll(keepingCapacity: true)
            backpressureResumes.removeAll()
            return (items, resumes)
        }
    }

    func drain() -> (inputs: [RemoteInput], resumes: [() -> Void]) {
        let drained = drainItems()
        return (drained.items.map(\.input), drained.resumes)
    }

    private static func coalesce(previous: Item, next: Item) -> RemoteInput? {
        guard previous.fromDatagram == next.fromDatagram, previous.permission == next.permission,
              previous.input.applicationEpoch == next.input.applicationEpoch,
              previous.input.flags == next.input.flags,
              previous.input.independentCapsLock == next.input.independentCapsLock,
              previous.input.relativeMouse == next.input.relativeMouse else { return nil }
        if let prevSeq = previous.input.pointerSequence, let nextSeq = next.input.pointerSequence, nextSeq <= prevSeq {
            return nil
        }
        switch (previous.input.kind, next.input.kind) {
        case (.move, .move):
            return next.input.accumulatingPointerDelta(from: previous.input)
        case (.drag, .drag) where previous.input.button == next.input.button:
            return next.input.accumulatingPointerDelta(from: previous.input)
        case (.scroll, .scroll):
            return next.input.accumulatingScrollDelta(from: previous.input)
        default:
            return nil
        }
    }
}

@MainActor
final class InputInjector: @unchecked Sendable {
    nonisolated private static let modifierDeviceBits: [UInt16: UInt64] = [
        59: 0x01, 56: 0x02, 60: 0x04, 55: 0x08,
        54: 0x10, 58: 0x20, 61: 0x40, 62: 0x2000
    ]

    /// Process-directed events bypass the Window Server's normal mouse routing. The
    /// hit-tested Window Server ID and local coordinates are required for AppKit dispatch.
    struct PointerTarget: Sendable, Equatable {
        let id: CGWindowID
        let bounds: CGRect

        func eventLocation(_ global: CGPoint, primaryHeight: CGFloat) -> CGPoint {
            // A foreign window does not exist in this process's NSApp. Its NSEvent
            // bridge flips Y about the primary screen, so supply a window-local Quartz point.
            CGPoint(x: global.x - bounds.minX, y: primaryHeight - (global.y - bounds.minY))
        }
    }

    private final class Engine: @unchecked Sendable {
        private var bounds: CGRect
        let inputSources: InputSources
        private let lock = NSRecursiveLock()
        private var heldKeys = Set<UInt16>()
        private var heldButtons = Set<Int>()
        private var highestPointerSequence: UInt64 = 0
        private var lastPoint = CGPoint.zero
        private var hasKnownPoint = false
        private var relativePointerSpansDisplays = false
        private var pointerRemainderX: Double = 0
        private var pointerRemainderY: Double = 0
        private var inputFlags: CGEventFlags = []
        private var scroll = ScrollAccumulator()
        private var lineScroll = ScrollAccumulator()
        // Gesture and momentum phases already given to apps and not yet ended.
        private var openScrollPhase: RemoteInput.ScrollPhase?
        private var momentumOpen = false
        private var openMagnifyPhase: RemoteInput.ScrollPhase?
        private var openRotatePhase: RemoteInput.ScrollPhase?
        private static let gestureEventType = CGEventType(rawValue: 29)!
        private static let gestureHIDTypeField = CGEventField(rawValue: 110)!
        private static let gestureValueField = CGEventField(rawValue: 113)!
        private static let gesturePhaseField = CGEventField(rawValue: 132)!
        private static let hidTypeRotate: Int64 = 5
        private static let hidTypeMagnify: Int64 = 8
        private static let hidTypeSmartMagnify: Int64 = 22
        // At the login window an HID-state source blocks forever; events there go through loginWindowPost.
        private let source = InputInjector.loginWindowPost == nil ? CGEventSource(stateID: .hidSystemState) : nil
        private var remoteCapsLock: Bool?
        private let isTrusted: () -> Bool
        private let deliverEvent: (CGEvent) -> Void
        private var pointerTarget: PointerTarget?
        private let capsLockState: () -> Bool
        private let pointerLocation: () -> CGPoint?

        init(bounds: CGRect, isTrusted: @escaping () -> Bool, postEvent: @escaping (CGEvent) -> Void,
             inputSources: InputSources, capsLockState: @escaping () -> Bool, pointerLocation: @escaping () -> CGPoint?) {
            self.bounds = bounds
            self.isTrusted = isTrusted
            self.deliverEvent = postEvent
            self.inputSources = inputSources
            self.capsLockState = capsLockState
            self.pointerLocation = pointerLocation
        }

        private func postEvent(_ original: CGEvent) {
            guard let target = pointerTarget, ![.keyDown, .keyUp, .flagsChanged].contains(original.type) else {
                deliverEvent(original)
                return
            }
            let wheel = original.type == .scrollWheel
            let gesture = original.type == Self.gestureEventType
            let type: NSEvent.EventType
            if wheel || gesture { type = .mouseMoved }
            else if let mouse = NSEvent.EventType(rawValue: UInt(original.type.rawValue)),
                    [.leftMouseDown, .leftMouseUp, .leftMouseDragged, .mouseMoved, .rightMouseDown, .rightMouseUp,
                     .rightMouseDragged, .otherMouseDown, .otherMouseUp, .otherMouseDragged].contains(mouse) { type = mouse }
            else { return }

            let point = target.eventLocation(original.location, primaryHeight: CGDisplayBounds(CGMainDisplayID()).height)
            let flags = NSEvent.ModifierFlags(rawValue: UInt(original.flags.rawValue))
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: Int(target.id), context: nil,
                eventNumber: Int(original.getIntegerValueField(.mouseEventNumber)),
                clickCount: wheel || gesture ? 0 : Int(original.getIntegerValueField(.mouseEventClickState)),
                pressure: Float(original.getDoubleValueField(.mouseEventPressure)))?.cgEvent else { return }
            // Setting location after bridging would erase the event's window-relative point.
            event.type = original.type
            event.flags = original.flags
            event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(target.id))
            event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(target.id))
            if wheel {
                for field: CGEventField in [.scrollWheelEventIsContinuous, .scrollWheelEventDeltaAxis1, .scrollWheelEventDeltaAxis2,
                                            .scrollWheelEventPointDeltaAxis1, .scrollWheelEventPointDeltaAxis2,
                                            .scrollWheelEventScrollPhase, .scrollWheelEventMomentumPhase] {
                    event.setIntegerValueField(field, value: original.getIntegerValueField(field))
                }
                for field: CGEventField in [.scrollWheelEventFixedPtDeltaAxis1, .scrollWheelEventFixedPtDeltaAxis2] {
                    event.setDoubleValueField(field, value: original.getDoubleValueField(field))
                }
            } else if gesture {
                for field in [Self.gestureHIDTypeField, Self.gesturePhaseField] {
                    event.setIntegerValueField(field, value: original.getIntegerValueField(field))
                }
                event.setDoubleValueField(Self.gestureValueField, value: original.getDoubleValueField(Self.gestureValueField))
            } else {
                for field: CGEventField in [.mouseEventButtonNumber, .mouseEventDeltaX, .mouseEventDeltaY] {
                    event.setIntegerValueField(field, value: original.getIntegerValueField(field))
                }
            }
            deliverEvent(event)
        }

        func currentBounds() -> CGRect {
            lock.withLock { bounds }
        }

        func setRelativePointerSpansDisplays(_ spans: Bool) {
            lock.withLock { relativePointerSpansDisplays = spans }
        }

        /// A relative move stays on the shared display, or anywhere on the desktop while the controller steers without a picture.
        private func clampRelative(_ point: CGPoint, from base: CGPoint) -> CGPoint {
            guard relativePointerSpansDisplays else { return clampToBounds(point) }
            var count: UInt32 = 0
            var displays = [CGDirectDisplayID](repeating: 0, count: 16)
            guard CGGetActiveDisplayList(16, &displays, &count) == .success, count > 0 else { return clampToBounds(point) }
            let frames = displays.prefix(Int(count)).map { CGDisplayBounds($0) }
            if frames.contains(where: { $0.contains(point) }) { return point }
            guard let frame = frames.first(where: { $0.contains(base) }) else { return clampToBounds(point) }
            return CGPoint(x: min(frame.maxX - 1, max(frame.minX, point.x)), y: min(frame.maxY - 1, max(frame.minY, point.y)))
        }

        func updateBounds(_ next: CGRect) {
            lock.withLock {
                guard bounds != next else { return }
                releaseAllUnlocked()
                bounds = next
                hasKnownPoint = false
                pointerRemainderX = 0
                pointerRemainderY = 0
            }
        }

        func checkTrustedOrRelease() -> Bool {
            lock.withLock {
                guard isTrusted() else { releaseAllUnlocked(); return false }
                return true
            }
        }

        func prepareSwitchInputSource(_ input: RemoteInput) -> Bool {
            lock.withLock {
                if input.independentCapsLock == true || input.kind == .switchInputSource || input.kind == .toggleCapsLock {
                    if remoteCapsLock == nil { remoteCapsLock = capsLockState() }
                }
                return !inputSources.requiresKeyboardRefocus && remoteCapsLock != true
            }
        }

        func currentCapsLocked() -> Bool {
            lock.withLock { remoteCapsLock == true }
        }

        func receiveImmediate(_ input: RemoteInput, validated: Bool = false, fromDatagram: Bool = false,
                              target: PointerTarget? = nil) throws -> InputFeedback? {
            try lock.withLock {
                if !validated { try input.validate() }
                guard isTrusted() else { releaseAllUnlocked(); return nil }
                if let text = input.applicationText {
                    // This is one completed IME commit, not a held physical key. Keep it on the
                    // ordered input queue so a following Return or click cannot overtake it.
                    guard target != nil, !fromDatagram, !inputSources.requiresKeyboardRefocus,
                          let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                          let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else { return nil }
                    let units = Array(text.utf16)
                    for event in [down, up] {
                        event.flags = []
                        event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                        postEvent(event)
                    }
                    return nil
                }
                if fromDatagram, input.kind == .drag, !heldButtons.contains(input.button) {
                    return nil
                }
                if let pointerSequence = input.pointerSequence {
                    if input.kind == .move || input.kind == .drag {
                        guard pointerSequence > highestPointerSequence else { return nil }
                        highestPointerSequence = pointerSequence
                    } else if pointerSequence > highestPointerSequence {
                        highestPointerSequence = pointerSequence
                    }
                }
                if let target, pointerTarget != target, ![.keyDown, .keyUp, .flags, .toggleCapsLock].contains(input.kind) {
                    // AppKit keeps a drag on the window that took the press, even over a pop-up.
                    let continuesDrag = pointerTarget.map { $0.id != target.id } == true && !heldButtons.isEmpty
                        && (input.kind == .drag || input.kind == .up)
                    if !continuesDrag {
                        if pointerTarget != nil {
                            endScrollPhasesUnlocked()
                            endTrackpadGesturesUnlocked()
                            if !heldButtons.isEmpty {
                                releaseAllUnlocked()
                                if input.kind == .up || input.kind == .drag { return nil }
                            }
                        }
                        pointerTarget = target
                    }
                }
                if input.independentCapsLock == true || input.kind == .switchInputSource || input.kind == .toggleCapsLock {
                    if remoteCapsLock == nil { remoteCapsLock = capsLockState() }
                }
                if input.kind == .switchInputSource || input.kind == .toggleCapsLock {
                    guard !inputSources.requiresKeyboardRefocus else {
                        return InputFeedback(message: "请点击远端输入位置后继续", capsLocked: remoteCapsLock == true)
                    }
                    if input.kind == .toggleCapsLock || remoteCapsLock == true {
                        remoteCapsLock = !(remoteCapsLock ?? false)
                        let event = CGEvent(keyboardEventSource: source, virtualKey: 57, keyDown: remoteCapsLock == true)
                        event?.type = .flagsChanged
                        var modifiers = CGEventSource.flagsState(.combinedSessionState)
                        modifiers.remove(.maskAlphaShift)
                        if remoteCapsLock == true { modifiers.insert(.maskAlphaShift) }
                        event?.flags = modifiers
                        if let event { inputFlags = modifiers; postEvent(event) }
                        return InputFeedback(message: remoteCapsLock == true ? "远端大写锁定已开启" : "远端大写锁定已关闭",
                                             capsLocked: remoteCapsLock == true)
                    }
                    return nil
                }
                let absolutePoint = CGPoint(x: bounds.minX + input.x * max(0, bounds.width - 1),
                                            y: bounds.minY + input.y * max(0, bounds.height - 1))
                let point: CGPoint
                if input.relativeMouse == true {
                    let basePoint: CGPoint
                    if hasKnownPoint {
                        basePoint = clampRelative(lastPoint, from: lastPoint)
                    } else if let current = pointerLocation() {
                        basePoint = clampRelative(current, from: current)
                    } else {
                        basePoint = absolutePoint
                    }
                    if input.kind == .move || input.kind == .drag {
                        point = clampRelative(CGPoint(x: basePoint.x + (input.pointerDeltaX ?? 0),
                                                      y: basePoint.y + (input.pointerDeltaY ?? 0)), from: basePoint)
                    } else {
                        point = basePoint
                    }
                } else {
                    point = absolutePoint
                }
                let mask: CGEventFlags = [.maskAlphaShift, .maskShift, .maskControl, .maskAlternate,
                                          .maskCommand, .maskSecondaryFn, .maskNumericPad]
                var flags = CGEventFlags(rawValue: input.flags).intersection(mask)
                if input.independentCapsLock == true {
                    flags.remove(.maskAlphaShift)
                    if remoteCapsLock == true { flags.insert(.maskAlphaShift) }
                }
                var event: CGEvent?
                let button = CGMouseButton(rawValue: UInt32(input.button)) ?? .left
                switch input.kind {
                case .keyDown, .keyUp, .flags:
                    guard !inputSources.requiresKeyboardRefocus else { return nil }
                    if input.kind == .flags {
                        // Modifier keys arrive as flagsChanged, not ordinary keyDown/keyUp.
                        let modifier: CGEventFlags
                        switch input.keyCode {
                        case 54, 55: modifier = .maskCommand
                        case 56, 60: modifier = .maskShift
                        case 58, 61: modifier = .maskAlternate
                        case 59, 62: modifier = .maskControl
                        case 57: modifier = .maskAlphaShift
                        case 63: modifier = .maskSecondaryFn
                        default: return nil
                        }
                        let down: Bool
                        if input.flags & 0x207F != 0, let bit = InputInjector.modifierDeviceBits[input.keyCode] {
                            down = input.flags & bit != 0
                        } else { down = flags.contains(modifier) }
                        event = CGEvent(keyboardEventSource: source, virtualKey: input.keyCode, keyDown: down)
                        event?.type = .flagsChanged
                        if down { heldKeys.insert(input.keyCode) } else { heldKeys.remove(input.keyCode) }
                    } else {
                        let down = input.kind == .keyDown
                        event = CGEvent(keyboardEventSource: source, virtualKey: input.keyCode, keyDown: down)
                        event?.setIntegerValueField(.keyboardEventAutorepeat, value: input.isRepeat ? 1 : 0)
                        if down { heldKeys.insert(input.keyCode) } else { heldKeys.remove(input.keyCode) }
                    }
                case .scroll:
                    // A wheel or an older viewer sends no phases; finish any gesture an interrupted stream left open.
                    if input.scrollPhase == nil && input.momentumPhase == nil { endScrollPhasesUnlocked() }
                    let wheels = try scrollEventsUnlocked(input)
                    guard let wheel = wheels.last else { return nil }
                    try movePointerForTargetEventUnlocked(point: point, flags: flags, errorMessage: "无法建立远端滚动事件")
                    for earlier in wheels.dropLast() {
                        earlier.location = point
                        earlier.flags = flags
                        postEvent(earlier)
                    }
                    lastPoint = point
                    hasKnownPoint = true
                    pointerRemainderX = 0
                    pointerRemainderY = 0
                    event = wheel
                    event?.location = point
                case .magnify, .rotate, .smartMagnify:
                    let gestures = try trackpadGestureEventsUnlocked(input)
                    guard let lastGesture = gestures.last else { return nil }
                    try movePointerForTargetEventUnlocked(point: point, flags: flags, errorMessage: "无法建立远端触控板手势事件")
                    for earlier in gestures.dropLast() {
                        earlier.location = point
                        earlier.flags = flags
                        postEvent(earlier)
                    }
                    lastPoint = point
                    hasKnownPoint = true
                    pointerRemainderX = 0
                    pointerRemainderY = 0
                    event = lastGesture
                    event?.location = point
                case .move, .drag, .down, .up:
                    let type: CGEventType
                    switch input.kind {
                    case .down:
                        inputSources.requiresKeyboardRefocus = false
                        heldButtons.insert(input.button)
                        pointerRemainderX = 0
                        pointerRemainderY = 0
                        type = input.button == 0 ? .leftMouseDown : input.button == 1 ? .rightMouseDown : .otherMouseDown
                    case .up:
                        heldButtons.remove(input.button)
                        pointerRemainderX = 0
                        pointerRemainderY = 0
                        type = input.button == 0 ? .leftMouseUp : input.button == 1 ? .rightMouseUp : .otherMouseUp
                    case .drag:
                        type = input.button == 0 ? .leftMouseDragged : input.button == 1 ? .rightMouseDragged : .otherMouseDragged
                    default: type = .mouseMoved
                    }
                    event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button)
                    if input.kind != .move {
                        event?.setIntegerValueField(.mouseEventButtonNumber, value: Int64(input.button))
                    }
                    if input.kind == .move || input.kind == .drag {
                        let rawDX = input.pointerDeltaX ?? (hasKnownPoint ? Double(point.x - lastPoint.x) : 0)
                        let rawDY = input.pointerDeltaY ?? (hasKnownPoint ? Double(point.y - lastPoint.y) : 0)
                        let totalDX = pointerRemainderX + rawDX
                        let totalDY = pointerRemainderY + rawDY
                        let intDX = totalDX.rounded(.towardZero)
                        let intDY = totalDY.rounded(.towardZero)
                        pointerRemainderX = totalDX - intDX
                        pointerRemainderY = totalDY - intDY
                        event?.setIntegerValueField(.mouseEventDeltaX, value: Int64(intDX))
                        event?.setIntegerValueField(.mouseEventDeltaY, value: Int64(intDY))
                    }
                    event?.setIntegerValueField(.mouseEventClickState, value: Int64(input.clicks))
                    lastPoint = point
                    hasKnownPoint = true
                case .switchInputSource, .toggleCapsLock: return nil
                }
                event?.flags = flags
                if let event { inputFlags = flags; postEvent(event) }
                return nil
            }
        }

        private func scrollEventsUnlocked(_ input: RemoteInput) throws -> [CGEvent] {
            if let lineX = input.lineDeltaX, let lineY = input.lineDeltaY {
                guard lineX != 0 || lineY != 0 else { return [] }
                let pixels = try scroll.accumulate(deltaX: input.deltaX, deltaY: input.deltaY)
                let lines = try lineScroll.accumulate(deltaX: lineX, deltaY: lineY)
                let wheel = try wheelEvent(units: .line, x: lines?.x ?? 0, y: lines?.y ?? 0)
                wheel.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: lineY)
                wheel.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: lineX)
                wheel.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(pixels?.y ?? 0))
                wheel.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: Int64(pixels?.x ?? 0))
                return [wheel]
            }
            let pixels = try scroll.accumulate(deltaX: input.deltaX, deltaY: input.deltaY)
            guard input.scrollPhase != nil || input.momentumPhase != nil else {
                guard let pixels else { return [] }
                return [try wheelEvent(units: .pixel, x: pixels.x, y: pixels.y)]
            }
            func wheel(_ phase: RemoteInput.ScrollPhase?, _ momentum: RemoteInput.MomentumPhase?,
                       moving: Bool = true) throws -> CGEvent {
                let event = try wheelEvent(units: .pixel, x: moving ? pixels?.x ?? 0 : 0, y: moving ? pixels?.y ?? 0 : 0)
                event.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase?.rawValue ?? 0))
                event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(momentum?.rawValue ?? 0))
                return event
            }
            var events: [CGEvent] = []
            if let phase = input.scrollPhase {
                if momentumOpen {
                    momentumOpen = false
                    events.append(try wheel(nil, .ended, moving: false))
                }
                switch phase {
                case .mayBegin, .began:
                    if let open = openScrollPhase, open != .mayBegin { events.append(try wheel(.ended, nil, moving: false)) }
                    openScrollPhase = phase
                    events.append(try wheel(phase, nil))
                case .changed:
                    if openScrollPhase == nil || openScrollPhase == .mayBegin { events.append(try wheel(.began, nil, moving: false)) }
                    openScrollPhase = .changed
                    if pixels != nil { events.append(try wheel(.changed, nil)) }
                case .ended, .cancelled:
                    guard openScrollPhase != nil else { return events }
                    openScrollPhase = nil
                    events.append(try wheel(phase, nil))
                    scroll.reset()
                }
                return events
            }
            guard let momentum = input.momentumPhase else { return [] }
            if let open = openScrollPhase {
                openScrollPhase = nil
                events.append(try wheel(open == .mayBegin ? .cancelled : .ended, nil, moving: false))
            }
            switch momentum {
            case .began:
                if momentumOpen { events.append(try wheel(nil, .ended, moving: false)) }
                momentumOpen = true
                events.append(try wheel(nil, .began))
            case .changed:
                if !momentumOpen { events.append(try wheel(nil, .began, moving: false)) }
                momentumOpen = true
                if pixels != nil { events.append(try wheel(nil, .changed)) }
            case .ended:
                guard momentumOpen else { return events }
                momentumOpen = false
                events.append(try wheel(nil, .ended))
                scroll.reset()
            }
            return events
        }

        private func wheelEvent(units: CGScrollEventUnit, x: Int32, y: Int32) throws -> CGEvent {
            guard let event = CGEvent(scrollWheelEvent2Source: source, units: units, wheelCount: 2,
                                      wheel1: y, wheel2: x, wheel3: 0) else {
                throw DeskError.invalid("无法建立远端滚动事件")
            }
            return event
        }

        private func clampToBounds(_ point: CGPoint) -> CGPoint {
            let maxX = bounds.minX + max(0, bounds.width - 1)
            let maxY = bounds.minY + max(0, bounds.height - 1)
            return CGPoint(x: min(maxX, max(bounds.minX, point.x)),
                           y: min(maxY, max(bounds.minY, point.y)))
        }

        private func movePointerForTargetEventUnlocked(point: CGPoint, flags: CGEventFlags, errorMessage: String) throws {
            let current = pointerLocation()
            if current.map({ abs($0.x - point.x) >= 0.5 || abs($0.y - point.y) >= 0.5 }) ?? true {
                let heldButton = heldButtons.min()
                let moveType: CGEventType = heldButton == nil ? .mouseMoved
                    : heldButton == 0 ? .leftMouseDragged : heldButton == 1 ? .rightMouseDragged : .otherMouseDragged
                let moveButton = CGMouseButton(rawValue: UInt32(heldButton ?? 0)) ?? .left
                guard let move = CGEvent(mouseEventSource: source, mouseType: moveType, mouseCursorPosition: point,
                                         mouseButton: moveButton) else {
                    throw DeskError.invalid(errorMessage)
                }
                if let heldButton {
                    move.setIntegerValueField(.mouseEventButtonNumber, value: Int64(heldButton))
                }
                move.flags = flags
                postEvent(move)
            }
        }

        private func makeGestureEvent(hidType: Int64, value: Double?, phase: RemoteInput.ScrollPhase?) throws -> CGEvent {
            guard let event = CGEvent(source: source) else {
                throw DeskError.invalid("无法建立远端触控板手势事件")
            }
            event.type = Self.gestureEventType
            event.setIntegerValueField(Self.gestureHIDTypeField, value: hidType)
            if let value {
                event.setDoubleValueField(Self.gestureValueField, value: value)
            }
            event.setIntegerValueField(Self.gesturePhaseField, value: Int64(phase?.rawValue ?? 0))
            return event
        }

        private func trackpadGestureEventsUnlocked(_ input: RemoteInput) throws -> [CGEvent] {
            switch input.kind {
            case .smartMagnify:
                return [try makeGestureEvent(hidType: Self.hidTypeSmartMagnify, value: nil, phase: input.gesturePhase)]
            case .magnify:
                let mag = input.magnification ?? 0
                return try phasedGestureEventsUnlocked(
                    hidType: Self.hidTypeMagnify,
                    value: mag,
                    phase: input.gesturePhase,
                    openState: &openMagnifyPhase
                )
            case .rotate:
                let rot = input.rotation ?? 0
                return try phasedGestureEventsUnlocked(
                    hidType: Self.hidTypeRotate,
                    value: rot,
                    phase: input.gesturePhase,
                    openState: &openRotatePhase
                )
            default:
                return []
            }
        }

        private func phasedGestureEventsUnlocked(
            hidType: Int64,
            value: Double,
            phase: RemoteInput.ScrollPhase?,
            openState: inout RemoteInput.ScrollPhase?
        ) throws -> [CGEvent] {
            guard let phase else {
                guard value != 0 else { return [] }
                return [try makeGestureEvent(hidType: hidType, value: value, phase: nil)]
            }
            var events: [CGEvent] = []
            switch phase {
            case .mayBegin, .began:
                if let open = openState, open != .mayBegin {
                    events.append(try makeGestureEvent(hidType: hidType, value: 0, phase: .ended))
                }
                openState = phase
                events.append(try makeGestureEvent(hidType: hidType, value: value, phase: phase))
            case .changed:
                if openState == nil || openState == .mayBegin {
                    events.append(try makeGestureEvent(hidType: hidType, value: 0, phase: .began))
                }
                openState = .changed
                events.append(try makeGestureEvent(hidType: hidType, value: value, phase: .changed))
            case .ended, .cancelled:
                guard openState != nil else { return events }
                openState = nil
                events.append(try makeGestureEvent(hidType: hidType, value: value, phase: phase))
            }
            return events
        }

        private func endTrackpadGesturesUnlocked() {
            var endings: [(Int64, RemoteInput.ScrollPhase)] = []
            if let open = openMagnifyPhase {
                endings.append((Self.hidTypeMagnify, open == .mayBegin ? .cancelled : .ended))
            }
            if let open = openRotatePhase {
                endings.append((Self.hidTypeRotate, open == .mayBegin ? .cancelled : .ended))
            }
            openMagnifyPhase = nil
            openRotatePhase = nil
            for (hidType, phase) in endings {
                guard let event = try? makeGestureEvent(hidType: hidType, value: 0, phase: phase) else { continue }
                event.location = lastPoint
                event.flags = inputFlags
                postEvent(event)
            }
        }

        private func endScrollPhasesUnlocked() {
            var endings: [(RemoteInput.ScrollPhase?, RemoteInput.MomentumPhase?)] = []
            if let open = openScrollPhase { endings.append((open == .mayBegin ? .cancelled : .ended, nil)) }
            if momentumOpen { endings.append((nil, .ended)) }
            openScrollPhase = nil
            momentumOpen = false
            guard !endings.isEmpty else { return }
            scroll.reset()
            for (phase, momentum) in endings {
                guard let event = try? wheelEvent(units: .pixel, x: 0, y: 0) else { continue }
                event.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase?.rawValue ?? 0))
                event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(momentum?.rawValue ?? 0))
                event.location = lastPoint
                event.flags = inputFlags
                postEvent(event)
            }
        }

        func releaseAll() {
            lock.withLock { releaseAllUnlocked() }
        }

        private func releaseAllUnlocked() {
            endScrollPhasesUnlocked()
            endTrackpadGesturesUnlocked()
            inputSources.cancel()
            scroll.reset()
            lineScroll.reset()
            for key in heldKeys {
                let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false)
                if [54, 55, 56, 57, 58, 59, 60, 61, 62, 63].contains(key) { event?.type = .flagsChanged }
                event?.flags = remoteCapsLock == true ? [.maskAlphaShift] : []
                if let event { postEvent(event) }
            }
            for button in heldButtons {
                let type: CGEventType = button == 0 ? .leftMouseUp : button == 1 ? .rightMouseUp : .otherMouseUp
                let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: lastPoint,
                                    mouseButton: CGMouseButton(rawValue: UInt32(button)) ?? .left)
                event?.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button))
                event?.flags = remoteCapsLock == true ? [.maskAlphaShift] : []
                if let event { postEvent(event) }
            }
            heldKeys.removeAll()
            heldButtons.removeAll()
            pointerRemainderX = 0
            pointerRemainderY = 0
            hasKnownPoint = false
            inputFlags = remoteCapsLock == true ? [.maskAlphaShift] : []
        }
    }

    nonisolated var bounds: CGRect { engine.currentBounds() }
    nonisolated let supportsConcurrentQueue: Bool
    private let engine: Engine

    /// Set once at launch by the login-window host, before any injector exists.
    nonisolated(unsafe) static var loginWindowPost: (@Sendable (CGEvent) -> Void)?

    convenience init(displayID: CGDirectDisplayID) {
        if let post = Self.loginWindowPost {
            self.init(concurrentBounds: CGDisplayBounds(displayID), postEvent: post)
        } else {
            self.init(concurrentBounds: CGDisplayBounds(displayID))
        }
    }

    nonisolated init(concurrentBounds bounds: CGRect,
                     isTrusted: @escaping @Sendable () -> Bool = { AXIsProcessTrusted() },
                     postEvent: @escaping @Sendable (CGEvent) -> Void = { $0.post(tap: .cghidEventTap) },
                     inputSources: InputSources? = nil,
                     capsLockState: @escaping @Sendable () -> Bool = { CGEventSource.flagsState(.combinedSessionState).contains(.maskAlphaShift) },
                     pointerLocation: @escaping @Sendable () -> CGPoint? = { CGEvent(source: nil)?.location }) {
        self.supportsConcurrentQueue = true
        self.engine = Engine(bounds: bounds, isTrusted: isTrusted, postEvent: postEvent,
                             inputSources: inputSources ?? InputSources(),
                             capsLockState: capsLockState, pointerLocation: pointerLocation)
    }

    init(bounds: CGRect, isTrusted: @escaping () -> Bool = { AXIsProcessTrusted() },
         postEvent: @escaping (CGEvent) -> Void = { $0.post(tap: .cghidEventTap) },
         inputSources: InputSources? = nil,
         capsLockState: @escaping () -> Bool = { CGEventSource.flagsState(.combinedSessionState).contains(.maskAlphaShift) },
         pointerLocation: @escaping () -> CGPoint? = { CGEvent(source: nil)?.location }) {
        self.supportsConcurrentQueue = false
        self.engine = Engine(bounds: bounds, isTrusted: isTrusted, postEvent: postEvent,
                             inputSources: inputSources ?? InputSources(),
                             capsLockState: capsLockState, pointerLocation: pointerLocation)
    }

    nonisolated func updateBounds(_ next: CGRect) {
        engine.updateBounds(next)
    }

    nonisolated func setRelativePointerSpansDisplays(_ spans: Bool) {
        engine.setRelativePointerSpansDisplays(spans)
    }

    func receive(_ input: RemoteInput, validated: Bool = false,
                 whileFocused: () -> Bool = { true }) async throws -> InputFeedback? {
        if !validated { try input.validate() }
        guard engine.checkTrustedOrRelease() else { return nil }
        if input.kind == .switchInputSource && !whileFocused() {
            return InputFeedback(message: "远端输入焦点已改变", capsLocked: engine.currentCapsLocked())
        }
        if input.kind == .switchInputSource, engine.prepareSwitchInputSource(input) {
            do {
                let selected = try await engine.inputSources.toggle(whileFocused: whileFocused)
                guard engine.checkTrustedOrRelease() else { return nil }
                return InputFeedback(message: "远端输入源已确认：\(selected)", capsLocked: false)
            } catch is CancellationError {
                return nil
            } catch {
                if engine.inputSources.requiresKeyboardRefocus {
                    engine.releaseAll()
                    return InputFeedback(message: "\(error.localizedDescription)，请点击远端输入位置后继续",
                                         capsLocked: engine.currentCapsLocked())
                }
                return InputFeedback(message: error.localizedDescription, capsLocked: engine.currentCapsLocked())
            }
        }
        return try engine.receiveImmediate(input, validated: true)
    }

    func receiveImmediate(_ input: RemoteInput, validated: Bool = false, fromDatagram: Bool = false) throws -> InputFeedback? {
        try engine.receiveImmediate(input, validated: validated, fromDatagram: fromDatagram)
    }

    nonisolated func receiveImmediateOnInputQueue(_ input: RemoteInput, validated: Bool = false, fromDatagram: Bool = false,
                                                  target: PointerTarget? = nil) throws -> InputFeedback? {
        precondition(supportsConcurrentQueue)
        return try engine.receiveImmediate(input, validated: validated, fromDatagram: fromDatagram, target: target)
    }

    func releaseAll() {
        engine.releaseAll()
    }

    nonisolated func releaseAllOnInputQueue() {
        precondition(supportsConcurrentQueue)
        engine.releaseAll()
    }
}
