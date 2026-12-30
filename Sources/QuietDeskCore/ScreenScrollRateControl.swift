import CoreVideo
import Foundation

/// Only the desktop capture pump opts in. Look for the same vertical translation
/// at separate locations, so a caret, a page change or a wheel event alone cannot
/// lower the bitrate. Keep two small sets of samples, never a capture surface.
struct ScreenScrollRateControl {
    private static let columns = 9
    private static let radius = 192
    private static let span = 96
    // Both sampled frames can dither one row in eight by one luma unit.
    // Their affected rows need not coincide after a vertical translation.
    private static let maximumDither = 2 * (span / 8)
    private static let rows = 2 * radius + span
    private var previous: [UInt8] = []
    private var current: [UInt8] = []
    private var lastTime: Double?
    private var direction = 0
    private var matchingFrames = 0
    private var sampledSeconds = 0.0
    private var sampledBytes = 0.0
    private var active = false
    private var peakShift = 0
    private var hasStillSample = false
    private var onset: Double?
    private(set) var patchHint: (shift: Int, frameBudget: Int)?

    mutating func reset() {
        lastTime = nil
        direction = 0
        matchingFrames = 0
        sampledSeconds = 0
        sampledBytes = 0
        active = false
        peakShift = 0
        hasStillSample = false
        onset = nil
        patchHint = nil
    }

    // Keep only the strips of the last refinement. Its size and duration are
    // deliberately excluded from the cost of the gesture that follows it.
    mutating func prime(_ image: CVPixelBuffer, at time: Double, fps: Int, still: Bool) {
        let compare = hasStillSample && !still
        reset()
        let width = CVPixelBufferGetWidth(image), height = CVPixelBufferGetHeight(image)
        guard time.isFinite, fps >= 30, height >= Self.rows * 2, width * height >= 1920 * 1080,
              sample(image, format: CVPixelBufferGetPixelFormatType(image), width: width, height: height) else { return }
        if compare {
            let shift = translation()
            if abs(shift) >= max(8, Int(Double(height) * 0.45 / Double(fps))) {
                direction = shift.signum()
                peakShift = abs(shift)
                matchingFrames = 1
            }
        }
        swap(&previous, &current)
        hasStillSample = still
        if !still {
            lastTime = time
            onset = time
        }
    }

    mutating func limit(for image: CVPixelBuffer, at time: Double, settings: StreamSettings,
                        codec: VideoCodec, previousFrameBytes: Int, continuingPatches: Bool = false) -> Int? {
        let width = CVPixelBufferGetWidth(image), height = CVPixelBufferGetHeight(image)
        let fps = settings.framesPerSecond
        guard time.isFinite, fps >= 30, height >= Self.rows * 2, width * height >= 1920 * 1080 else {
            reset()
            return nil
        }
        let format = CVPixelBufferGetPixelFormatType(image)
        // Reserve more bits for H.264 and full chroma. Sustained scrolling
        // keeps at least half the selected rate and the readable bits/pixel floor.
        let factor = codec == .hevc && format != kCVPixelFormatType_32BGRA ? 1.0 : 1.5
        let floor = Double(width * height) * Double(fps) * MediaQualityPolicy.minimumBitsPerPixel * factor / 1_000_000
        let target = max((settings.megabits + 1) / 2, Int(ceil(floor)))
        guard target < settings.megabits, active || continuingPatches || previousFrameBytes >= 4_096,
              sample(image, format: format, width: width, height: height) else {
            reset()
            return nil
        }
        defer {
            swap(&previous, &current)
            lastTime = time
        }
        let maximumGap = active ? max(0.05, 2.2 / Double(fps)) : 0.05
        guard let lastTime, time > lastTime, time - lastTime <= maximumGap else {
            reset()
            return nil
        }
        let shift = translation()
        let frameBudget = target * 125_000 / fps
        // At 4K60 this is 16 pixels per frame. Slow reading keeps full detail.
        let elapsed = time - lastTime
        let threshold = max(8, Int(Double(height) * elapsed * 0.45))
        guard abs(shift) >= threshold else {
            reset()
            // Preserve the last few small movements at full precision. A
            // stand-alone slow scroll never enters this path.
            if continuingPatches { patchHint = (shift, frameBudget) }
            return nil
        }
        if direction != 0 && direction != shift.signum() { reset() }
        direction = shift.signum()
        peakShift = max(peakShift, abs(shift))
        // A reversal during an established run still has a verified base.
        if continuingPatches { active = true }
        if !active {
            // Two consecutive translations give independent motion and cost evidence
            // within 67 ms at 30 fps. Never count a single jump or a reversal twice.
            matchingFrames += 1
            sampledSeconds += elapsed
            sampledBytes += Double(previousFrameBytes)
            guard matchingFrames >= 2 else { return nil }
            matchingFrames = 0
            let mbps = sampledBytes / (125_000 * sampledSeconds)
            active = mbps >= max(floor * 1.2, Double(target) / 2)
            sampledSeconds = 0
            sampledBytes = 0
        }
        // Check the entire gesture, not just a momentarily inexpensive line.
        // The text fixture costs roughly one compressed byte per 11 new
        // pixels. Leave faster motion to HEVC; real patches still have to fit.
        patchHint = active && peakShift * width <= 11 * frameBudget ? (shift, frameBudget) : nil
        // A just-refined screen can have a large unused encoder budget. Spend
        // at most 200 ms near the readability floor on verified fast motion.
        if active, let onset, time - onset < 0.2 {
            return max((settings.megabits + 5) / 6, Int(ceil(floor)))
        }
        return active ? target : nil
    }

    private mutating func sample(_ image: CVPixelBuffer, format: OSType, width: Int, height: Int) -> Bool {
        let bgra = format == kCVPixelFormatType_32BGRA
        guard bgra || format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
              CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        guard let base = bgra ? CVPixelBufferGetBaseAddress(image) : CVPixelBufferGetBaseAddressOfPlane(image, 0) else {
            return false
        }
        let pitch = bgra ? CVPixelBufferGetBytesPerRow(image) : CVPixelBufferGetBytesPerRowOfPlane(image, 0)
        if current.isEmpty { current = [UInt8](repeating: 0, count: Self.columns * Self.rows) }
        let pixels = base.assumingMemoryBound(to: UInt8.self)
        for column in 0..<Self.columns {
            let x = (column + 1) * width / (Self.columns + 1)
            let y = (1 + column % 3) * height / 4 - Self.rows / 2
            let start = y * pitch + (bgra ? 4 * x + 1 : x)
            for row in 0..<Self.rows {
                current[column * Self.rows + row] = pixels[start + row * pitch]
            }
        }
        return true
    }

    private func translation() -> Int {
        previous.withUnsafeBufferPointer { old in
            current.withUnsafeBufferPointer { new in
                var votes = [Int](repeating: 0, count: 2 * Self.radius + 1)
                for column in 0..<Self.columns {
                    let start = column * Self.rows
                    let strip = new.baseAddress! + start + Self.radius
                    let reference = old.baseAddress! + start
                    // Ignore flat backgrounds and ambiguous repeating patterns.
                    var changed = 0
                    for row in 0..<Self.span where abs(Int(strip[row]) - Int(reference[Self.radius + row])) > 24 {
                        changed += 1
                    }
                    guard changed >= 6 else { continue }
                    var match: Int?
                    for offset in 0...(2 * Self.radius) where memcmp(strip, reference + offset, Self.span) == 0 {
                        if match != nil { match = nil; break }
                        match = offset
                    }
                    if match == nil {
                        var fuzzyMatch: Int?
                        candidates: for offset in 0...(2 * Self.radius) {
                            let candidate = reference + offset
                            var sum = 0
                            for row in 0..<Self.span {
                                let diff = abs(Int(strip[row]) - Int(candidate[row]))
                                if diff > 2 { continue candidates }
                                sum += diff
                                if sum > Self.maximumDither { continue candidates }
                            }
                            if fuzzyMatch != nil { fuzzyMatch = nil; break }
                            fuzzyMatch = offset
                        }
                        match = fuzzyMatch
                    }
                    guard let match else { continue }
                    votes[match] += 1
                    if votes[match] >= 3 { return match - Self.radius }
                }
                return 0
            }
        }
    }
}
