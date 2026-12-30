import Compression
import CoreVideo
import Foundation

/// A predictive frame in a negotiated MediaFrame only. The immediately preceding
/// sequence in the same stream is its sole reference. No byte offsets travel on
/// the wire. Each run covers at most 256 visible bytes of one NV12 scanline.
struct ScreenScrollPatch: Sendable {
    // An impossible VideoPacket parameter-set length, followed by the patch version.
    private static let marker: UInt32 = 0xffff_5301
    private static let run = 256
    private static let maximumRawBytes = 1_310_720
    static let maximumBytes = 65_536
    private static let headerBytes = 18
    private let width: Int
    private let height: Int
    let shift: Int
    private let rawBytes: Int
    private let compressed: Data

    var byteCount: Int { Self.headerBytes + compressed.count }
    private var tagCount: Int { ((width + Self.run - 1) / Self.run) * (height + height / 2) }

    func encode(sequence: UInt32) -> Data {
        var data = Data(capacity: byteCount)
        data.put(sequence)
        data.put(Self.marker)
        data.put(UInt16(width))
        data.put(UInt16(height))
        data.put(Int16(shift))
        data.put(UInt32(rawBytes))
        data.append(compressed)
        return data
    }

    static func decodeMedia(_ data: Data) throws -> VideoPacket {
        var reader = ByteReader(data)
        let sequence: UInt32 = try reader.take()
        let marker: UInt32 = try reader.take()
        guard marker == Self.marker else { return try VideoPacket.decode(data) }
        let w: UInt16 = try reader.take(), h: UInt16 = try reader.take()
        let dy: UInt16 = try reader.take(), raw: UInt32 = try reader.take()
        guard data.count <= maximumBytes, reader.remaining > 0 else { throw invalid }
        let patch = Self(width: Int(w), height: Int(h), shift: Int(Int16(bitPattern: dy)),
                         rawBytes: Int(raw), compressed: try reader.bytes(reader.remaining))
        guard patch.validGeometry, (patch.tagCount...maximumRawBytes).contains(patch.rawBytes) else { throw invalid }
        return VideoPacket(sequence: sequence, scrollPatch: patch)
    }

    private static var invalid: DeskError { .invalid("滚动画面数据或参考帧无效") }

    private var validGeometry: Bool {
        (256...4096).contains(width) && (256...4096).contains(height) && width * height <= 9_000_000
            && width.isMultiple(of: 2) && height.isMultiple(of: 2) && (-192...192).contains(shift)
    }

    private func matches(_ image: CVPixelBuffer) -> Bool {
        CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            && CVPixelBufferGetWidth(image) == width && CVPixelBufferGetHeight(image) == height
            && CVPixelBufferGetPlaneCount(image) == 2
            && CVPixelBufferGetHeightOfPlane(image, 0) == height && CVPixelBufferGetHeightOfPlane(image, 1) == height / 2
            && CVPixelBufferGetBytesPerRowOfPlane(image, 0) >= width && CVPixelBufferGetBytesPerRowOfPlane(image, 1) >= width
    }

    // A fixed sidebar can end inside a run. Store the split point if the
    // stationary prefix and translated suffix (or the reverse) cover it.
    private static func split(_ input: UnsafeRawPointer, _ first: UnsafeRawPointer,
                              _ second: UnsafeRawPointer, _ count: Int) -> UInt8? {
        guard input.load(as: UInt8.self) == first.load(as: UInt8.self),
              input.load(fromByteOffset: count - 1, as: UInt8.self) == second.load(fromByteOffset: count - 1, as: UInt8.self)
        else { return nil }
        var i = 1
        while i < count, input.load(fromByteOffset: i, as: UInt8.self) == first.load(fromByteOffset: i, as: UInt8.self) { i += 1 }
        guard i < count, memcmp(input + i, second + i, count - i) == 0 else { return nil }
        return UInt8(i)
    }

    /// 0 = unchanged, 1 = translated, 2 = literal, 3/4 = split. A sampled scroll is only a
    /// hint: check every byte, including chroma, sidebars, overlays and odd shifts.
    static func make(previous: CVPixelBuffer, current: CVPixelBuffer, shift: Int, budget: Int,
                     preserveLuma: Bool = true) -> Self? {
        let width = CVPixelBufferGetWidth(current), height = CVPixelBufferGetHeight(current)
        let shape = Self(width: width, height: height, shift: shift, rawBytes: 0, compressed: Data())
        guard previous !== current, budget > headerBytes, shape.validGeometry,
              shape.matches(previous), shape.matches(current),
              CVPixelBufferLockBaseAddress(previous, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(previous, .readOnly) }
        guard CVPixelBufferLockBaseAddress(current, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(current, .readOnly) }
        var raw = [UInt8](repeating: 0, count: maximumRawBytes)
        var tag = 0, end = shape.tagCount
        for plane in 0...1 {
            guard let old = CVPixelBufferGetBaseAddressOfPlane(previous, plane),
                  let new = CVPixelBufferGetBaseAddressOfPlane(current, plane) else { return nil }
            let srcPitch = CVPixelBufferGetBytesPerRowOfPlane(previous, plane)
            let dstPitch = CVPixelBufferGetBytesPerRowOfPlane(current, plane)
            let rows = height >> plane, dy = shift / (1 << plane)
            for y in 0..<rows {
                let moved = y + dy
                for x in stride(from: 0, to: width, by: run) {
                    let n = min(run, width - x)
                    let input = new + y * dstPitch + x
                    defer { tag += 1 }
                    let fixed = old + y * srcPitch + x
                    if moved >= 0, moved < rows, memcmp(input, old + moved * srcPitch + x, n) == 0 {
                        raw[tag] = 1
                    } else if memcmp(input, fixed, n) != 0 {
                        guard end + n <= maximumRawBytes else { return nil }
                        if moved != y, moved >= 0, moved < rows {
                            let translated = old + moved * srcPitch + x
                            if let cut = split(input, fixed, translated, n) {
                                raw[tag] = 3
                                raw[end] = cut
                                end += 1
                                continue
                            }
                            if let cut = split(input, translated, fixed, n) {
                                raw[tag] = 4
                                raw[end] = cut
                                end += 1
                                continue
                            }
                        }
                        raw[tag] = 2
                        let bytes = input.assumingMemoryBound(to: UInt8.self)
                        for i in 0..<n {
                            let v = bytes[i]
                            // Keep flat fills and chroma exact. Bound the error on
                            // new moving luma edges to eight levels, once at most.
                            if !preserveLuma, plane == 0, v > 16, v < 235, i > 0, i + 1 < n,
                               bytes[i - 1] != v || bytes[i + 1] != v {
                                raw[end + i] = v >= 230 ? 235 : (v + 8) & 0xf0
                            } else {
                                raw[end + i] = v
                            }
                        }
                        end += n
                    }
                }
            }
        }
        let capacity = min(budget, maximumBytes) - headerBytes
        var compressed = Data(count: capacity)
        let size = compressed.withUnsafeMutableBytes { output in
            compression_encode_buffer(output.bindMemory(to: UInt8.self).baseAddress!, capacity,
                                      raw, end, nil, COMPRESSION_LZFSE)
        }
        guard size > 0 else { return nil }
        compressed.count = size
        return Self(width: width, height: height, shift: shift, rawBytes: end, compressed: compressed)
    }

    func apply(to previous: CVPixelBuffer, pool: inout CVPixelBufferPool?) throws -> CVPixelBuffer {
        guard matches(previous) else { throw Self.invalid }
        var raw = [UInt8](repeating: 0, count: rawBytes + 1)
        let size = compressed.withUnsafeBytes { bytes in
            compression_decode_buffer(&raw, rawBytes + 1, bytes.bindMemory(to: UInt8.self).baseAddress!,
                                      compressed.count, nil, COMPRESSION_LZFSE)
        }
        guard size == rawBytes else { throw Self.invalid }
        if pool == nil {
            guard CVPixelBufferPoolCreate(nil, nil, [
                kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferIOSurfacePropertiesKey: [:]
            ] as CFDictionary, &pool) == kCVReturnSuccess else { throw Self.invalid }
        }
        var result: CVPixelBuffer?
        let limit = [kCVPixelBufferPoolAllocationThresholdKey: 8] as CFDictionary
        guard let pool, CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, limit, &result) == kCVReturnSuccess,
              let result, matches(result), CVPixelBufferLockBaseAddress(previous, .readOnly) == kCVReturnSuccess else {
            throw Self.invalid
        }
        defer { CVPixelBufferUnlockBaseAddress(previous, .readOnly) }
        guard CVPixelBufferLockBaseAddress(result, []) == kCVReturnSuccess else { throw Self.invalid }
        defer { CVPixelBufferUnlockBaseAddress(result, []) }
        try raw.withUnsafeBytes { bytes in
            var tag = 0, next = tagCount
            for plane in 0...1 {
                guard let old = CVPixelBufferGetBaseAddressOfPlane(previous, plane),
                      let new = CVPixelBufferGetBaseAddressOfPlane(result, plane) else { throw Self.invalid }
                let srcPitch = CVPixelBufferGetBytesPerRowOfPlane(previous, plane)
                let dstPitch = CVPixelBufferGetBytesPerRowOfPlane(result, plane)
                let rows = height >> plane, dy = shift / (1 << plane)
                for y in 0..<rows {
                    for x in stride(from: 0, to: width, by: Self.run) {
                        let n = min(Self.run, width - x)
                        let out = new + y * dstPitch + x
                        switch bytes[tag] {
                        case 0, 1:
                            let source = bytes[tag] == 0 ? y : y + dy
                            guard source >= 0, source < rows else { throw Self.invalid }
                            memcpy(out, old + source * srcPitch + x, n)
                        case 2:
                            guard next + n <= rawBytes else { throw Self.invalid }
                            memcpy(out, bytes.baseAddress! + next, n)
                            next += n
                        case 3, 4:
                            let moved = y + dy
                            guard next < rawBytes, moved >= 0, moved < rows else { throw Self.invalid }
                            let cut = Int(bytes[next])
                            guard cut > 0, cut < n else { throw Self.invalid }
                            let first = bytes[tag] == 3 ? y : moved
                            let second = bytes[tag] == 3 ? moved : y
                            memcpy(out, old + first * srcPitch + x, cut)
                            memcpy(out + cut, old + second * srcPitch + x + cut, n - cut)
                            next += 1
                        default: throw Self.invalid
                        }
                        tag += 1
                    }
                }
            }
            guard next == rawBytes else { throw Self.invalid }
        }
        CVBufferPropagateAttachments(previous, result)
        return result
    }
}

/// Capture queue only. Retain one submitted image during a detected scroll,
/// never across an IDR, a settings change, a pause in sampling or a failed match.
struct ScreenScrollPatchEncoder {
    private var previous: (image: CVPixelBuffer, sequence: UInt32)?
    private var misses = 0
    private var exhausted = false
    private var credit = 0
    private var lastFastPatch: Double?
    var needsReference: Bool { previous != nil }

    func canContinue(at time: Double) -> Bool {
        guard let lastFastPatch, !exhausted, previous != nil else { return false }
        return time > lastFastPatch && time - lastFastPatch <= 0.35
    }

    mutating func submit(_ image: CVPixelBuffer, sequence: UInt32, completed: UInt32,
                         shift: Int, frameBudget: Int, fastTime: Double? = nil) -> ScreenScrollPatch? {
        guard !exhausted else { return nil }
        let base = previous
        previous = (image, sequence)
        if base == nil { credit = frameBudget / 2 }
        guard let base, completed == base.sequence, completed &+ 1 == sequence else { return nil }
        // Save headroom for the eventual full picture. Allow an occasional
        // dense line, but stop trying for this gesture if the savings disappear.
        let allowance = frameBudget * 9 / 10
        let available = allowance + credit
        guard let patch = ScreenScrollPatch.make(previous: base.image, current: image,
                                                shift: shift, budget: available,
                                                preserveLuma: fastTime == nil || frameBudget >= 31_250) else {
            misses += 1
            if misses >= 2 {
                previous = nil
                exhausted = true
            }
            return nil
        }
        misses = 0
        credit = min(frameBudget, available - patch.byteCount)
        if let fastTime { lastFastPatch = fastTime }
        return patch
    }
}
