import AVFoundation
import Foundation
import VideoToolbox
@testable import QuietDeskCore

private struct SampleCheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

private func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    guard try condition() else { throw SampleCheckFailure(message) }
}

private func bytes(in block: CMBlockBuffer) throws -> [UInt8] {
    var bytes = [UInt8](repeating: 0, count: CMBlockBufferGetDataLength(block))
    let status = bytes.withUnsafeMutableBytes {
        CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!)
    }
    try require(status == noErr, "Reading retained bytes failed: \(status)")
    return bytes
}

private final class ResultBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func set(_ value: Value) { lock.withLock { self.value = value } }
    func get() -> Value { lock.withLock { value } }
}

private func encodedPackets(framesPerSecond: Int = 15, codec: VideoCodec = .h264, count: UInt32 = 2) throws -> [VideoPacket] {
    var buffer: CVPixelBuffer?
    let status = CVPixelBufferCreate(nil, 320, 180, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
    guard status == kCVReturnSuccess, let buffer else { throw SampleCheckFailure("Creating synthetic pixels failed: \(status)") }
    CVPixelBufferLockBaseAddress(buffer, [])
    for plane in 0..<CVPixelBufferGetPlaneCount(buffer) {
        if let address = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) {
            memset(address, plane == 0 ? 64 : 128,
                   CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) * CVPixelBufferGetHeightOfPlane(buffer, plane))
        }
    }
    CVPixelBufferUnlockBaseAddress(buffer, [])
    let encoder = try VideoEncoder(width: 320, height: 180, settings: .init(framesPerSecond: framesPerSecond), codec: codec)
    try require(encoder.codec == codec, "The encoder reported another codec")
    defer { encoder.stop() }
    let ready = DispatchSemaphore(value: 0)
    let result = ResultBox<Result<VideoPacket, Error>?>(nil)
    encoder.onOutput = { result.set($0); ready.signal() }
    encoder.onDropped = { _ in
        result.set(.failure(SampleCheckFailure("Synthetic frame was dropped")))
        ready.signal()
    }
    var packets: [VideoPacket] = []
    for sequence in UInt32(1)...count {
        try encoder.encode(buffer, time: CMTime(value: Int64(sequence), timescale: Int32(framesPerSecond)),
                           sequence: sequence, forceKeyFrame: sequence == 1)
        try encoder.completePendingFrames()
        try require(ready.wait(timeout: .now() + 10) == .success, "Synthetic encoder did not finish")
        guard let output = result.get() else { throw SampleCheckFailure("No synthetic output") }
        packets.append(try VideoPacket.decode(output.get().encode()))
    }
    return packets
}

private func main10ColorChart() throws -> CVPixelBuffer {
    var made: CVPixelBuffer?
    let status = CVPixelBufferCreate(nil, 256, 128, VideoColorProfile.capturePixelFormat,
        [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &made)
    guard status == noErr, let image = made else { throw SampleCheckFailure("Could not allocate HDR chart") }
    for (_, _, key, value) in VideoColorProfile.formatTags {
        CVBufferSetAttachment(image, key, value, .shouldPropagate)
    }
    CVPixelBufferLockBaseAddress(image, [])
    defer { CVPixelBufferUnlockBaseAddress(image, []) }
    let luma = CVPixelBufferGetBaseAddressOfPlane(image, 0)!.assumingMemoryBound(to: UInt16.self)
    let chroma = CVPixelBufferGetBaseAddressOfPlane(image, 1)!.assumingMemoryBound(to: UInt16.self)
    let lumaStride = CVPixelBufferGetBytesPerRowOfPlane(image, 0) / 2
    let chromaStride = CVPixelBufferGetBytesPerRowOfPlane(image, 1) / 2
    let ramp: [UInt16] = [16, 256, 510, 700, 900, 990]
    // Full-range PQ codes for 0, 18, 100, 203, 400 and 1,000 nits.
    let desktop: [UInt16] = [0, 356, 520, 594, 668, 769]
    for y in 0..<128 {
        let levels = (32..<52).contains(y) ? desktop : ramp
        for x in 0..<256 {
            let text = y >= 92 && (12..<72).contains(x)
            // Draw an E in a subtitle band with sharp edges.
            let stroke = text && (x < 20 || (y - 92) % 12 < 4)
            let skinPatch = y >= 56 && y < 84 && x >= 128
            luma[y * lumaStride + x] = (text ? (stroke ? 700 : 32) : levels[min(x / 42, 5)]) << 6
            chroma[y * chromaStride + 2 * x] = (skinPatch ? 445 : 512) << 6
            chroma[y * chromaStride + 2 * x + 1] = (skinPatch ? 610 : 512) << 6
        }
    }
    return image
}

private func checkMobileDesktopWhite(_ decoded: CVPixelBuffer) throws {
    guard let sdr = VideoSDRToneMapper(preserveDesktopWhite: true).image(for: decoded) else {
        throw SampleCheckFailure("Could not tone-map mobile PQ desktop")
    }
    CVPixelBufferLockBaseAddress(sdr, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(sdr, .readOnly) }
    let bgra = CVPixelBufferGetBaseAddress(sdr)!.assumingMemoryBound(to: UInt8.self)
    let stride = CVPixelBufferGetBytesPerRow(sdr)
    func rgb(_ x: Int, _ y: Int) -> [Int] {
        [2, 1, 0].map { Int(bgra[y * stride + x * 4 + $0]) }
    }
    let patches = [20, 62, 104, 146, 188, 230].map { rgb($0, 42) }
    let levels = patches.map { $0[1] }
    let peak = rgb(230, 20)[1]
    let warm = rgb(145, 70)
    print("  Mobile PQ desktop SDR levels: \(levels), peak: \(peak), warm RGB: \(warm)")
    try require(levels[0] < 8 && (74...94).contains(levels[1]) && (176...196).contains(levels[2]) &&
                (240...251).contains(levels[3]), "Desktop gray or white level changed: \(levels)")
    try require(zip(levels, levels.dropFirst()).allSatisfy { $0 < $1 } && levels[5] < peak,
                "Mobile highlights clipped: \(levels), \(peak)")
    try require(patches.allSatisfy { $0.max()! - $0.min()! <= 4 } && warm[0] > warm[2] + 15 &&
                rgb(16, 99)[1] > rgb(29, 99)[1] + 150, "Mobile color balance or text contrast changed")
}

private func decode(_ packet: VideoPacket, using decoder: VideoDecoder) throws -> CVPixelBuffer {
    let ready = DispatchSemaphore(value: 0)
    let output = ResultBox<Result<CVPixelBuffer, Error>?>(nil)
    decoder.decode(packet) { output.set($0); ready.signal() }
    try require(ready.wait(timeout: .now() + 5) == .success, "Decoder did not complete")
    guard let result = output.get() else { throw SampleCheckFailure("No decoded image") }
    return try result.get()
}

@main
private struct VideoSampleChecks {
    @MainActor
    private static func checkRecordingBurst() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let packets = try encodedPackets(framesPerSecond: 60, count: 5)
        let movie = try SessionMovie(directory: directory, packet: packets[0], at: 1)
        for i in 0..<3 {
            try require(try movie.append(packets[i], frameID: UInt64(i + 1), at: 1) == .written,
                        "Frames delivered in a single movie tick lost their dependency chain")
        }
        try require(try movie.append(packets[2], frameID: 3, at: 1.01) == .skipped,
                    "A duplicate was recorded with a new timestamp")
        try require(try movie.append(packets[3], frameID: 4, at: 0.99) == .skipped,
                    "A true time reversal was recorded")
        try require(try movie.append(packets[4], frameID: 5, at: 1.02) == .skipped,
                    "Recording resumed without a new keyframe")
        try require(try movie.append(packets[0], frameID: 6, at: 1.03) == .written,
                    "A fresh keyframe did not recover recording")
        try require(try movie.append(packets[2], frameID: 8, at: 1.04) == .skipped,
                    "A missing frame did not break the recording chain")
        guard let url = try await movie.finish() else { throw SampleCheckFailure("No recording") }
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw SampleCheckFailure("No video track")
        }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        reader.add(output)
        try require(reader.startReading(), "Recording could not be opened")
        var timestamps = [CMTime]()
        while let sample = output.copyNextSampleBuffer() {
            try require(sample.imageBuffer != nil, "Recording returned an undecodable frame")
            timestamps.append(sample.presentationTimeStamp)
        }
        try require(reader.status == .completed && timestamps.count == 4 &&
                    zip(timestamps, timestamps.dropFirst()).allSatisfy { $0 < $1 },
                    "Recording lost samples or time order: \(timestamps)")
    }

    static func main() async {
        var passed = 0, failed = 0
        func run(_ name: String, _ body: () throws -> Void) {
            do { try body(); passed += 1; print("PASS \(name)") }
            catch { failed += 1; print("FAIL \(name): \(error)") }
        }

        run("Mobile late decodes acknowledge their reference without replacing newer pixels or accepting an old connection") {
            let mailbox = LatestMobileFrameMailbox()
            let session = UUID()
            let stream = MediaStreamID(sessionID: session, transportEpoch: 2, codecEpoch: 2)
            let token = mailbox.activeConnectionToken
            let older = try main10ColorChart(), newest = try main10ColorChart()
            for id: UInt64 in [1, 4, 3, 2] {
                let result = mailbox.offerDecoded(id == 4 ? newest : older, stream: stream, connectionToken: token, frameID: id)
                try require(result.decodedSuccessfully && result == (id == 1 || id == 4 ? .enqueued : .superseded),
                            "Mobile decode acknowledgement followed presentation order")
            }
            let shown = mailbox.takeLatest()
            try require(shown?.generation == 2 && shown.map { CMSampleBufferGetImageBuffer($0.sample) === newest } == true,
                        "A late decode displaced later pixels")
            for retired in [MediaStreamID(sessionID: session, transportEpoch: 1, codecEpoch: 3),
                            MediaStreamID(sessionID: session, transportEpoch: 2, codecEpoch: 1),
                            MediaStreamID(sessionID: UUID(), transportEpoch: 3, codecEpoch: 3)] {
                try require(!mailbox.offerDecoded(older, stream: retired, connectionToken: token, frameID: 5).decodedSuccessfully,
                            "An unrelated stream was acknowledged")
            }
            mailbox.retireConnection()
            try require(!mailbox.offerDecoded(older, stream: stream, connectionToken: token, frameID: 5).decodedSuccessfully
                        && mailbox.takeLatest() == nil, "Retired connection published a frame")
        }

        run("Main10 PQ chart keeps 10-bit samples and color through wire decode, tone maps to SDR and switches cleanly") {
            #if arch(arm64)
            try require(VideoEncoder.hardwareMain10PQAvailable && VideoDecoder.hardwareMain10PQAvailable,
                        "Hardware Main10 probes failed")
            let chart = try main10ColorChart()
            let encoder = try VideoEncoder.screen(width: 256, height: 128, settings: .init(), codec: .hevc, main10PQ: true)
            let encoded = ResultBox<Result<VideoPacket, Error>?>(nil)
            encoder.onOutput = { encoded.set($0) }
            try encoder.encode(chart, time: .zero, sequence: 1, forceKeyFrame: true)
            encoder.stop()
            guard let keyframe = try encoded.get()?.get() else { throw SampleCheckFailure("No HDR IDR") }
            let packet = try VideoPacket.decode(keyframe.encode())
            let format = CMSampleBufferGetFormatDescription(try VideoSamples().sample(for: packet))!
            try require(VideoColorProfile.matchesFormat(format), "Incorrect Main10 metadata on wire")
            let decoder = VideoDecoder()
            defer { decoder.stop() }
            let decoded = try decode(packet, using: decoder)
            try require(VideoColorProfile.isPQDecoded(decoded), "Decoder lost HDR output format")
            CVPixelBufferLockBaseAddress(decoded, .readOnly)
            let samples = CVPixelBufferGetBaseAddressOfPlane(decoded, 0)!.assumingMemoryBound(to: UInt16.self)
            let step = CVPixelBufferGetBytesPerRowOfPlane(decoded, 0) / 2
            let actual = [20, 62, 104, 146, 188, 230].map { Int(samples[20 * step + $0] >> 6) }
            CVPixelBufferUnlockBaseAddress(decoded, .readOnly)
            try require(zip(actual, [16, 256, 510, 700, 900, 990]).allSatisfy { abs($0 - $1) < 30 },
                        "Incorrect 10-bit ramp: \(actual)")

            guard let sdr = VideoSDRToneMapper().image(for: decoded) else {
                throw SampleCheckFailure("Could not tone-map chart")
            }
            CVPixelBufferLockBaseAddress(sdr, .readOnly)
            let bgra = CVPixelBufferGetBaseAddress(sdr)!.assumingMemoryBound(to: UInt8.self)
            let row = CVPixelBufferGetBytesPerRow(sdr)
            func rgb(_ x: Int, _ y: Int) -> [Int] {
                let offset = y * row + x * 4
                return [2, 1, 0].map { Int(bgra[offset + $0]) }
            }
            let sdrRamp = [20, 62, 104, 146, 188, 230].map { rgb($0, 20)[0] }
            let skin = rgb(145, 70)
            let text = rgb(16, 99)[0], shadow = rgb(29, 99)[0]
            CVPixelBufferUnlockBaseAddress(sdr, .readOnly)
            print("  Main10 luma: \(actual), SDR luma: \(sdrRamp), skin RGB: \(skin), text/background: \(text)/\(shadow)")
            try require(sdrRamp[0] < 12 && zip(sdrRamp, sdrRamp.dropFirst()).allSatisfy { $0 < $1 } && sdrRamp[5] > 220,
                        "SDR tone mapping lost shadow, midtone or white levels: \(sdrRamp)")
            try require(skin[0] > skin[2] + 15 && text > shadow + 80,
                        "SDR lost warm patch or subtitle contrast")
            try checkMobileDesktopWhite(decoded)
            let damaged = VideoPacket(sequence: 2, codec: .hevc, vps: packet.vps, sps: packet.sps,
                                      pps: packet.pps, avcc: Data([0, 0, 0, 1, 0]))
            do {
                _ = try decode(damaged, using: decoder)
                throw SampleCheckFailure("Damaged HDR sample unexpectedly decoded")
            } catch is VideoHDRDecodeError {
                // The viewer can request SDR even if the first HDR sample cannot be decoded.
            }
            let legacy = try encodedPackets(codec: .hevc, count: 1)[0]
            let fallback = try decode(legacy, using: decoder)
            try require(!VideoColorProfile.isPQDecoded(fallback), "SDR HEVC retained old HDR tags")
            let h264 = try encodedPackets(count: 1)[0]
            try require(!VideoColorProfile.isPQDecoded(try decode(h264, using: decoder)), "H.264 retained old HDR tags")
            #endif
        }

        run("HDR capability fields are optional and an opted-in viewer can request SDR with unchanged quality") {
            let state = VideoStreamState(settings: .init(), width: 1280, height: 720)
            var tuning = try VideoTuningSession(applied: state)
            tuning.chooseCodec(.hevc)
            tuning.acceptMain10PQ(true)
            let hdr = tuning.nextRequest()!
            let roundtrip = try Wire.readJSON(StreamSettingsRequest.self, Wire.json(.streamSettingsRequest, hdr).payload)
            try require(roundtrip.main10DecodeColorV1 == .main10PQ, "Decoder capability was lost")
            tuning.acceptMain10PQ(false)
            _ = try tuning.receive(.init(id: hdr.id, state: state, codec: .hevc))
            guard let sdr = tuning.nextRequest() else { throw SampleCheckFailure("SDR retry was lost") }
            let legacy = try Wire.readJSON(StreamSettingsRequest.self, Wire.json(.streamSettingsRequest, sdr).payload)
            try require(legacy.main10DecodeColorV1 == nil && legacy.codec == .hevc && legacy.settings == hdr.settings,
                        "SDR fallback changed the requested codec or quality")
        }

        run("A sized AV1 keyframe crosses the media envelope and opens a 128x128 VideoToolbox format") {
            let packet = AV1Video.probePacket
            let stream = MediaStreamID(sessionID: UUID(), transportEpoch: 2, codecEpoch: 3)
            let header = MediaFrameHeader(stream: stream, frameID: 1, isIDR: true)
            let frame = try MediaFrame.decode(MediaFrame(header: header, packet: packet).encode())
            let sample = try VideoSamples().sample(for: frame.packet)
            let format = CMSampleBufferGetFormatDescription(sample)!
            let size = CMVideoFormatDescriptionGetDimensions(format)
            try require(frame.header == header && frame.packet.codec == .av1 && size.width == 128 && size.height == 128,
                        "AV1 sequence header did not survive the media frame")
            guard VideoDecoder.hardwareAV1Available else { return }
            let decoder = VideoDecoder()
            defer { decoder.stop() }
            let ready = DispatchSemaphore(value: 0)
            let decoded = ResultBox(false)
            decoder.decode(frame.packet) { result in
                if case .success(let image) = result {
                    decoded.set(CVPixelBufferGetWidth(image) == 128 && CVPixelBufferGetHeight(image) == 128)
                }
                ready.signal()
            }
            try require(ready.wait(timeout: .now() + 5) == .success && decoded.get(), "Probed AV1 pipeline failed to open")
        }

        run("Higher-rate VideoToolbox configurations encode and decode synthetic frames") {
            for rate in [75, 90, 120, 144, 165, 240] {
                let packets = try encodedPackets(framesPerSecond: rate)
                let decoder = VideoDecoder()
                defer { decoder.stop() }
                for packet in packets {
                    let ready = DispatchSemaphore(value: 0)
                    let decoded = ResultBox(false)
                    decoder.decode(packet) { result in
                        if case .success(let frame) = result {
                            decoded.set(CVPixelBufferGetWidth(frame) == 320 && CVPixelBufferGetHeight(frame) == 180)
                        }
                        ready.signal()
                    }
                    try require(ready.wait(timeout: .now() + 10) == .success && decoded.get(),
                                "Synthetic encode/decode failed at \(rate) fps")
                }
                try require(decoder.realTimeMode == true, "VideoDecoder did not enable VideoToolbox RealTime decompression")
            }
        }

        run("Hardware HEVC encodes keyframes with VPS/SPS/PPS that cross the wire and media checks, then decode") {
            #if arch(arm64)
            try require(VideoEncoder.hardwareHEVCAvailable, "Apple silicon reported no hardware HEVC encoder")
            #else
            try require(!VideoEncoder.hardwareHEVCAvailable, "An Intel Mac offered HEVC to viewers")
            #endif
            guard VideoEncoder.hardwareHEVCAvailable else { return }
            let packets = try encodedPackets(framesPerSecond: 90, codec: .hevc, count: 4)
            try require(packets.allSatisfy { $0.codec == .hevc }, "An HEVC packet lost its codec on the wire")
            try require(packets[0].hasParameterSets && packets[0].vps.first.map { ($0 >> 1) & 0x3F } == 32
                        && packets[0].sps.first.map { ($0 >> 1) & 0x3F } == 33 && packets[0].pps.first.map { ($0 >> 1) & 0x3F } == 34,
                        "The HEVC keyframe lacked VPS, SPS or PPS")
            try require(packets.dropFirst().allSatisfy { $0.vps.isEmpty && $0.sps.isEmpty && $0.pps.isEmpty },
                        "An HEVC predicted frame carried parameter sets")
            let stream = MediaStreamID(sessionID: UUID(), transportEpoch: 1, codecEpoch: 1)
            for (index, packet) in packets.enumerated() {
                let frame = try MediaFrame(header: MediaFrameHeader(stream: stream, frameID: UInt64(index + 1), isIDR: index == 0), packet: packet)
                try require(try MediaFrame.decode(frame.encode()).packet.avcc == packet.avcc, "An HEVC media frame did not round trip")
                var rejected = false
                do { _ = try MediaFrame(header: MediaFrameHeader(stream: stream, frameID: 9, isIDR: index != 0), packet: packet) }
                catch { rejected = true }
                try require(rejected, "A forged HEVC keyframe flag was accepted")
            }
            let decoder = VideoDecoder()
            defer { decoder.stop() }
            for packet in packets {
                let ready = DispatchSemaphore(value: 0)
                let decoded = ResultBox(false)
                decoder.decode(packet) { result in
                    if case .success(let frame) = result {
                        decoded.set(CVPixelBufferGetWidth(frame) == 320 && CVPixelBufferGetHeight(frame) == 180)
                    }
                    ready.signal()
                }
                try require(ready.wait(timeout: .now() + 10) == .success && decoded.get(), "A hardware HEVC frame failed to decode")
            }
        }

        run("One decoder follows H.264 to HEVC and back at keyframes and rejects a codec change without one") {
            guard VideoEncoder.hardwareHEVCAvailable else { return }
            let h264 = try encodedPackets(), hevc = try encodedPackets(codec: .hevc)
            let decoder = VideoDecoder()
            defer { decoder.stop() }
            func decodes(_ packet: VideoPacket) throws -> Bool {
                let ready = DispatchSemaphore(value: 0)
                let decoded = ResultBox(false)
                decoder.decode(packet) { result in
                    if case .success = result { decoded.set(true) }
                    ready.signal()
                }
                try require(ready.wait(timeout: .now() + 10) == .success, "The decoder did not answer")
                return decoded.get()
            }
            for packet in h264 + hevc + h264 { try require(try decodes(packet), "A frame failed after a codec switch at a keyframe") }
            try require(try !decodes(hevc[1]), "An HEVC predicted frame decoded against an H.264 keyframe")
            try require(try decodes(h264[1]), "A rejected frame broke the running H.264 stream")
        }

        run("Encoders at 60 fps and above leave VideoToolbox real-time throttling off; lower rates keep it") {
            for codec in VideoEncoder.hardwareHEVCAvailable ? [VideoCodec.h264, .hevc] : [.h264] {
                for rate in [10, 15, 30, 60, 90, 120, 240] {
                    let encoder = try VideoEncoder(width: 320, height: 180, settings: .init(framesPerSecond: rate), codec: codec)
                    defer { encoder.stop() }
                    try require(encoder.realTimeMode == (rate < 60), "\(codec) at \(rate) fps used real-time mode \(String(describing: encoder.realTimeMode))")
                }
            }
        }

        run("CoreMedia directly references immutable storage and releases its owner with the block") {
            var block: CMBlockBuffer?
            weak var observed: NSData?
            try autoreleasepool {
                var source: NSData? = NSData(data: Data(repeating: 0x7b, count: 4096))
                observed = source
                block = try VideoSamples.block(for: source!)
                var pointer: UnsafeMutablePointer<Int8>?
                let status = CMBlockBufferGetDataPointer(block!, atOffset: 0, lengthAtOffsetOut: nil,
                    totalLengthOut: nil, dataPointerOut: &pointer)
                try require(status == noErr && UnsafeRawPointer(pointer) == source!.bytes,
                            "CoreMedia copied the immutable storage again")
                source = nil
            }
            try require(observed != nil, "The block lost its backing object")
            try require(try bytes(in: block!) == [UInt8](repeating: 0x7b, count: 4096), "Retained backing bytes changed")
            block = nil
            try require(observed == nil, "The custom free callback leaked its backing object")
        }

        run("Small, large and sliced Data remain stable after their source changes and leaves scope") {
            for count in [1, 6, 15, 16, 4096, 262144] {
                let expected = (0..<count).map { UInt8(truncatingIfNeeded: $0) }
                let block: CMBlockBuffer = try autoreleasepool {
                    var source = Data(repeating: 0xff, count: 9)
                    source.append(contentsOf: expected)
                    var slice = source.dropFirst(9)
                    let block = try VideoSamples.block(for: slice as NSData)
                    source.resetBytes(in: source.startIndex..<source.endIndex)
                    slice.resetBytes(in: slice.startIndex..<slice.endIndex)
                    return block
                }
                try require(try bytes(in: block) == expected, "Source mutation changed a \(count)-byte block")
            }
        }

        run("Mutable NSData is snapshotted before its bytes are exposed to CoreMedia") {
            let expected: [UInt8] = [0, 0, 0, 2, 0x65, 0x88]
            let block: CMBlockBuffer = try autoreleasepool {
                let source = NSMutableData(data: Data(expected))
                let block = try VideoSamples.block(for: source)
                source.resetBytes(in: NSRange(location: 0, length: source.length))
                return block
            }
            try require(try bytes(in: block) == expected, "Mutable NSData changed compressed bytes after submission")
        }

        run("Failed CoreMedia allocation and empty input release their storage without a leak") {
            weak var observed: NSData?
            try autoreleasepool {
                var source: NSData? = NSData(data: Data(repeating: 0xa5, count: 4096))
                observed = source
                var rejected = false
                do { _ = try VideoSamples.block(for: source!, allocator: kCFAllocatorNull) }
                catch { rejected = true }
                try require(rejected, "A null structure allocator unexpectedly succeeded")
                source = nil
            }
            try require(observed == nil, "A failed allocation leaked its retained input")
            var rejected = false
            do { _ = try VideoSamples.block(for: NSData()) }
            catch { rejected = true }
            try require(rejected, "Empty video bytes were accepted")
        }

        run("Retained samples preserve H.264 parameters, keyframe flags and decode after packets are released") {
            let samples = VideoSamples()
            var packets = try encodedPackets()
            let expected = packets.map { [UInt8]($0.avcc) }
            let retained = try packets.map { try samples.sample(for: $0) }
            packets.removeAll()
            var decoder: VTDecompressionSession?
            defer { if let decoder { VTDecompressionSessionInvalidate(decoder) } }
            for (index, sample) in retained.enumerated() {
                guard let block = CMSampleBufferGetDataBuffer(sample),
                      let format = CMSampleBufferGetFormatDescription(sample) else {
                    throw SampleCheckFailure("A retained sample lost its data or format")
                }
                try require(try bytes(in: block) == expected[index], "A sample changed after its source packet was released")
                let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
                try require(attachments?.first?[kCMSampleAttachmentKey_DisplayImmediately] as? Bool == true,
                            "Immediate-display flag changed")
                try require((attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool == true) == (index > 0),
                            "Keyframe/predicted-frame flag changed")
                if decoder == nil {
                    let status = VTDecompressionSessionCreate(allocator: nil, formatDescription: format,
                        decoderSpecification: nil, imageBufferAttributes: nil, outputCallback: nil,
                        decompressionSessionOut: &decoder)
                    try require(status == noErr, "Creating a decoder failed: \(status)")
                }
                let ready = DispatchSemaphore(value: 0)
                let result = ResultBox<Bool>(false)
                let status = VTDecompressionSessionDecodeFrame(decoder!, sampleBuffer: sample,
                    flags: [], infoFlagsOut: nil) { status, _, image, _, _ in
                        result.set(status == noErr && image.map { CVPixelBufferGetWidth($0) == 320 && CVPixelBufferGetHeight($0) == 180 } == true)
                        ready.signal()
                    }
                try require(status == noErr && ready.wait(timeout: .now() + 10) == .success && result.get(),
                            "A retained sample failed to decode with its original dimensions")
            }
        }

        run("Mailbox timing follows only the latest accepted frame and cannot cross diagnostic epochs") {
            var time: TimeInterval = 10
            let diagnostics = PerformanceDiagnostics(enabled: true, clock: { time })
            let mailbox = LatestFrameMailbox(diagnostics: diagnostics)
            var image: CVPixelBuffer?
            let status = CVPixelBufferCreate(nil, 32, 32, kCVPixelFormatType_32BGRA, nil, &image)
            guard status == kCVReturnSuccess, let image else { throw SampleCheckFailure("Creating mailbox pixels failed") }
            try require(mailbox.offer(image, sequence: UInt32.max), "The initial frame was not scheduled")
            time = 10.1
            try require(!mailbox.offer(image, sequence: 0), "A replacement scheduled a second display callback")
            try require(!mailbox.offer(image, sequence: UInt32.max), "A stale decode replaced the current frame")
            time = 10.25
            let newest = mailbox.takeWithTiming()
            try require(newest?.sequence == 0 && newest?.decodedAt?.startedAt == 10.1,
                        "Frame timing did not follow the accepted sequence through wraparound")
            diagnostics.record(.decodeToDisplay, since: newest?.decodedAt)
            let repeated = mailbox.takeWithTiming()
            try require(repeated?.frame === image && repeated?.decodedAt == nil,
                        "A layout replay lost the retained image or reused its timing")
            let first = diagnostics.drain()
            try require(first.first(where: { $0.metric == .displayReplaced })?.count == 1,
                        "A stale frame was counted as a pending display replacement")
            try require(first.first(where: { $0.metric == .decodeToDisplay })?.maximum == 150_000,
                        "Display timing included the replaced frame's wait")
            _ = mailbox.offer(image, sequence: 1)
            diagnostics.setEnabled(false)
            diagnostics.setEnabled(true)
            diagnostics.record(.decodeToDisplay, since: mailbox.takeWithTiming()?.decodedAt)
            try require(diagnostics.drain().isEmpty, "A previous diagnostic epoch leaked into the new window")
            _ = mailbox.offer(image, sequence: 2)
            mailbox.stopDiagnostics()
            _ = mailbox.offer(image, sequence: 3)
            let stopped = mailbox.takeWithTiming()
            try require(stopped?.sequence == 3 && stopped?.decodedAt == nil && diagnostics.drain().isEmpty,
                        "Stopping diagnostics changed latest-frame behavior or retained timing from late callbacks")
            _ = mailbox.offer(image)
            try require(mailbox.takeWithTiming()?.sequence == nil && !mailbox.offer(image, sequence: 2),
                        "An unnumbered frame inherited stale metadata or erased the sequence watermark")
        }

        run("Decode diagnostics can be enabled after session creation and stay quiet while disabled") {
            let packets = try encodedPackets()
            let diagnostics = PerformanceDiagnostics()
            let decoder = VideoDecoder(diagnostics: diagnostics)
            defer { decoder.stop() }
            for (index, packet) in packets.enumerated() {
                if index == 1 { diagnostics.setEnabled(true) }
                let ready = DispatchSemaphore(value: 0)
                let result = ResultBox<Bool>(false)
                decoder.decode(packet) {
                    if case .success = $0 { result.set(true) }
                    ready.signal()
                }
                try require(ready.wait(timeout: .now() + 10) == .success && result.get(),
                            "The instrumented synthetic frame did not decode")
                let summaries = diagnostics.drain()
                if index == 0 {
                    try require(summaries.isEmpty, "Disabled decode diagnostics emitted samples")
                } else {
                    try require(summaries.first(where: { $0.metric == .decodeQueue })?.count == 1,
                                "Enabling diagnostics missed decode queue timing")
                    try require(summaries.first(where: { $0.metric == .decodePrepare })?.count == 1,
                                "Enabling diagnostics missed sample and session preparation timing")
                    try require(summaries.first(where: { $0.metric == .decode })?.count == 1,
                                "Enabling diagnostics missed decoder completion timing")
                    if let hardware = summaries.first(where: { $0.metric == .decoderHardware }) {
                        try require(hardware.minimum >= 0 && hardware.maximum <= 1, "Hardware status was not boolean")
                    }
                }
            }
        }

        run("Rejected samples retain preparation timing and release their diagnostic slots") {
            let diagnostics = PerformanceDiagnostics(enabled: true)
            let decoder = VideoDecoder(diagnostics: diagnostics)
            defer { decoder.stop() }
            for sequence in UInt32(1)...5 {
                let ready = DispatchSemaphore(value: 0)
                let rejected = ResultBox<Bool>(false)
                decoder.decode(VideoPacket(sequence: sequence, sps: Data(), pps: Data(), avcc: Data([1]))) {
                    if case .failure = $0 { rejected.set(true) }
                    ready.signal()
                }
                try require(ready.wait(timeout: .now() + 10) == .success && rejected.get(),
                            "The invalid synthetic sample did not fail")
            }
            let summaries = diagnostics.drain()
            try require(summaries.first(where: { $0.metric == .decodeQueue })?.count == 5,
                        "Preparation failure consumed a diagnostic tracking slot permanently")
            try require(summaries.first(where: { $0.metric == .decodePrepare })?.count == 5,
                        "Failed sample preparation was omitted from diagnostics")
            try require(!summaries.contains(where: { $0.metric == .decode }),
                        "A sample rejected before submission reported decoder work")
        }

        run("Hardware HEVC Main 4:4:4 encodes BGRA pixels with P3/sRGB VUI tags, crosses wire, and decodes to 444v") {
            #if arch(arm64)
            try require(VideoEncoder.hardwareHEVC444Available && VideoDecoder.hardwareHEVC444Available,
                        "Apple silicon did not report hardware HEVC Main 4:4:4 encode and decode")
            #else
            try require(!VideoEncoder.hardwareHEVC444Available && !VideoDecoder.hardwareHEVC444Available,
                        "An Intel Mac unexpectedly advertised hardware HEVC 4:4:4")
            #endif
            guard VideoEncoder.hardwareHEVC444Available, VideoDecoder.hardwareHEVC444Available else { return }

            var rejectedH264444 = false
            do {
                _ = try VideoEncoder(width: 320, height: 180, settings: .init(), codec: .h264, chromaSubsampling: .yuv444)
            } catch { rejectedH264444 = true }
            try require(rejectedH264444, "H.264 accepted 4:4:4 chroma subsampling")

            var bgra: CVPixelBuffer?
            let created = CVPixelBufferCreate(nil, 320, 180, kCVPixelFormatType_32BGRA,
                                              [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &bgra)
            guard created == kCVReturnSuccess, let bgra else {
                throw SampleCheckFailure("Creating synthetic BGRA pixels failed: \(created)")
            }
            CVPixelBufferLockBaseAddress(bgra, [])
            if let base = CVPixelBufferGetBaseAddress(bgra) {
                let stride = CVPixelBufferGetBytesPerRow(bgra)
                for y in 0..<180 {
                    let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self)
                    for x in 0..<320 {
                        let o = x * 4
                        let accent = (x + y) % 5 == 0
                        row[o + 0] = accent ? 245 : 30
                        row[o + 1] = accent ? 65 : 28
                        row[o + 2] = accent ? 235 : 26
                        row[o + 3] = 255
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(bgra, [])

            for space in [VideoColorSpace.sRGB, .displayP3] {
                var nativeSession: VTCompressionSession?
                let settings = StreamSettings(longestEdge: 1920, framesPerSecond: 60, megabits: 12)
                let encoder = try VideoEncoder(
                    width: 320,
                    height: 180,
                    settings: settings,
                    codec: .hevc,
                    chromaSubsampling: .yuv444,
                    colorSpace: space,
                    writeProperty: { session, key, value in
                        nativeSession = session
                        return VTSessionSetProperty(session, key: key, value: value)
                    }
                )
                defer { encoder.stop() }
                guard let nativeSession else { throw SampleCheckFailure("Missing native HEVC session") }
                func number(_ key: CFString) -> NSNumber? {
                    var value: Unmanaged<CFTypeRef>?
                    guard VTSessionCopyProperty(nativeSession, key: key, allocator: nil, valueOut: &value) == noErr else { return nil }
                    return value?.takeRetainedValue() as? NSNumber
                }
                // Exercise a writable motion quality on one session and the hardware default on the other.
                let explicitQuality = space == .sRGB && VTSessionSetProperty(nativeSession,
                    key: kVTCompressionPropertyKey_Quality, value: NSNumber(value: 0.5)) == noErr
                let motionQuality = number(kVTCompressionPropertyKey_Quality)
                try require(encoder.usesHardware && encoder.chromaSubsampling == .yuv444 && encoder.colorSpace == space,
                            "HEVC 4:4:4 encoder did not run in hardware or lost metadata")

                let ready = DispatchSemaphore(value: 0)
                let box = ResultBox<Result<VideoPacket, Error>?>(nil)
                encoder.onOutput = { box.set($0); ready.signal() }
                encoder.onDropped = { _ in box.set(.failure(SampleCheckFailure("Synthetic 4:4:4 frame dropped"))); ready.signal() }

                // Frame 1: IDR, Frame 2: static refinement pass 2, Frame 3: normal motion frame restoring rate control.
                for (seq, refine): (UInt32, Int?) in [(1, nil), (2, 2), (3, nil)] {
                    try encoder.encode(bgra, time: CMTime(value: Int64(seq), timescale: 60),
                                       sequence: seq, forceKeyFrame: seq == 1, refinementPass: refine)
                    try require(ready.wait(timeout: .now() + 10) == .success, "HEVC 4:4:4 encode timed out")
                    guard let packet = try box.get()?.get() else { throw SampleCheckFailure("Missing HEVC 4:4:4 packet") }
                    let wirePacket = try VideoPacket.decode(packet.encode())
                    if let refine {
                        let boost = VideoEncoder.refinementParameters(for: settings, pass: refine)
                        try require(number(kVTCompressionPropertyKey_AverageBitRate)?.intValue == boost.megabits * 1_000_000
                                    && (!explicitQuality || (number(kVTCompressionPropertyKey_Quality)?.doubleValue ?? 0) > 0.5),
                                    "Static refinement did not apply its bitrate or supported quality boost")
                    } else if seq == 3 {
                        try require(number(kVTCompressionPropertyKey_ExpectedFrameRate)?.intValue == settings.framesPerSecond
                                    && number(kVTCompressionPropertyKey_Quality) == motionQuality,
                                    "Motion after refinement retained static frame properties")
                    }
                    if seq == 1 {
                        let samples = VideoSamples()
                        let sample = try samples.sample(for: wirePacket)
                        guard let format = CMSampleBufferGetFormatDescription(sample),
                              let extensions = CMFormatDescriptionGetExtensions(format) as? [CFString: Any] else {
                            throw SampleCheckFailure("Decoded HEVC 4:4:4 sample lacked format extensions")
                        }
                        let primaries = extensions[kCMFormatDescriptionExtension_ColorPrimaries] as? String
                        let expectedPrimaries = (space == .displayP3
                            ? kCMFormatDescriptionColorPrimaries_P3_D65
                            : kCMFormatDescriptionColorPrimaries_ITU_R_709_2) as String
                        try require(primaries == expectedPrimaries,
                                    "VUI color primaries mismatch for \(space): got \(String(describing: primaries))")
                    }
                }
            }

            // Verify a single VideoDecoder transitions cleanly from HEVC 4:2:0 to HEVC 4:4:4 (`444v`) and back.
            let packets420 = try encodedPackets(framesPerSecond: 60, codec: .hevc, count: 2)
            // Test the production screen factory as well as the generic encoder:
            // accepting the requested profile need not mean the output matches.
            let encoder444 = try VideoEncoder.screen(width: 320, height: 180, settings: .init(framesPerSecond: 60, megabits: 12),
                                                     codec: .hevc, chromaSubsampling: .yuv444, colorSpace: .displayP3)
            defer { encoder444.stop() }
            _ = encoder444.enableLongTermReferences()
            let ready444 = DispatchSemaphore(value: 0)
            let out444 = ResultBox<Result<VideoPacket, Error>?>(nil)
            encoder444.onOutput = { out444.set($0); ready444.signal() }
            var packets444: [VideoPacket] = []
            for seq in UInt32(1)...2 {
                try encoder444.encode(bgra, time: CMTime(value: Int64(seq), timescale: 60), sequence: seq, forceKeyFrame: seq == 1)
                try require(ready444.wait(timeout: .now() + 10) == .success, "4:4:4 encode timed out")
                packets444.append(try VideoPacket.decode(out444.get()!.get().encode()))
            }

            let decoder = VideoDecoder()
            defer { decoder.stop() }
            var formats: [OSType] = []
            for packet in packets420 + packets444 + packets420 {
                let done = DispatchSemaphore(value: 0)
                let pixelType = ResultBox<OSType?>(nil)
                decoder.decode(packet) { result in
                    if case .success(let image) = result {
                        pixelType.set(CVPixelBufferGetPixelFormatType(image))
                    }
                    done.signal()
                }
                try require(done.wait(timeout: .now() + 10) == .success, "Decoder timed out")
                guard let ostype = pixelType.get() else { throw SampleCheckFailure("Frame failed during 4:2:0 <-> 4:4:4 switch") }
                formats.append(ostype)
            }
            try require(formats[2] == kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange
                        && formats[3] == kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange,
                        "HEVC 4:4:4 packets did not decode to 444v: \(formats)")
        }

        let recording = "Recording preserves coalesced frame timestamps but rejects duplicates, gaps and time reversals"
        do { try await checkRecordingBurst(); passed += 1; print("PASS \(recording)") }
        catch { failed += 1; print("FAIL \(recording): \(error)") }
        print("Video sample checks: \(passed) passed, \(failed) failed")
        if failed != 0 { exit(1) }
    }
}
