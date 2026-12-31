import CoreMedia
import CoreVideo
import Foundation
@testable import QuietDeskCore

struct LabFailure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

func require(_ success: Bool, _ problem: String) throws {
    if !success { throw LabFailure(problem) }
}

final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func read() -> Value { lock.withLock { value } }
    @discardableResult func update<T>(_ body: (inout Value) -> T) -> T { lock.withLock { body(&value) } }
}

func wait(_ semaphore: DispatchSemaphore, _ operation: String, seconds: Double = 8) throws {
    try require(semaphore.wait(timeout: .now() + seconds) == .success, "Timeout during \(operation)")
}

struct AccessUnit {
    let source: VideoPacket
    let annexB: Data
    let avc: Data

    init(_ packet: VideoPacket) throws {
        source = packet
        var units = [packet.sps, packet.pps].filter { !$0.isEmpty }
        var offset = packet.avcc.startIndex
        while offset < packet.avcc.endIndex {
            try require(packet.avcc.endIndex - offset >= 4, "Missing NAL size")
            let n = packet.avcc[offset..<(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }
            offset += 4
            try require(n > 0 && n <= packet.avcc.endIndex - offset, "Invalid NAL size")
            units.append(packet.avcc.subdata(in: offset..<(offset + n)))
            offset += n
        }
        var stream = Data(), avcc = Data()
        for nal in units {
            stream.append(contentsOf: [0, 0, 0, 1])
            stream.append(nal)
            avcc.put(UInt32(nal.count))
            avcc.append(nal)
        }
        annexB = stream
        avc = avcc
    }

    func packet(_ sequence: UInt32, received: Data? = nil) throws -> VideoPacket {
        if let received { try require(received == avc, "WebRTC changed H.264 access-unit bytes") }
        return VideoPacket(sequence: sequence, sps: source.sps, pps: source.pps,
                           avcc: received.map { Data($0.suffix(source.avcc.count)) } ?? source.avcc)
    }
}

enum FixtureVideo {
    static let settings = StreamSettings(longestEdge: 1280, framesPerSecond: 30, megabits: 6)
    static let width = 640, height = 360

    // One repeatable GOP. No desktop, microphone or camera input.
    static func make() throws -> [AccessUnit] {
        let encoder = try VideoEncoder(width: width, height: height, settings: settings, codec: .h264, h264Baseline: true)
        defer { encoder.stop() }
        let signal = DispatchSemaphore(value: 0)
        let result = Locked<Result<VideoPacket, Error>?>(nil)
        encoder.onOutput = { output in result.update { $0 = output }; signal.signal() }
        encoder.onDropped = { _ in result.update { $0 = nil }; signal.signal() }
        var clip: [AccessUnit] = []
        for number in 1...30 {
            var image: CVPixelBuffer?
            let status = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &image)
            guard status == kCVReturnSuccess, let image,
                  CVPixelBufferLockBaseAddress(image, []) == kCVReturnSuccess else { throw LabFailure("Could not allocate synthetic frame") }
            for plane in 0...1 {
                guard let ptr = CVPixelBufferGetBaseAddressOfPlane(image, plane) else { throw LabFailure("Plane missing") }
                let stride = CVPixelBufferGetBytesPerRowOfPlane(image, plane)
                for y in 0..<CVPixelBufferGetHeightOfPlane(image, plane) {
                    let row = ptr.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self)
                    if plane == 1 {
                        memset(row, 128, stride)
                    } else {
                        for x in 0..<width {
                            let scroll = (y + number * 5) % 36
                            row[x] = scroll < 4 ? 230 : UInt8(32 + ((x / 6) * 13 + (scroll / 2) * 29 + number * 3) % 172)
                        }
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(image, [])
            try encoder.encode(image, time: CMTime(value: CMTimeValue(number), timescale: 30),
                               sequence: UInt32(number), forceKeyFrame: number == 1)
            try encoder.completePendingFrames()
            try wait(signal, "encoding")
            guard let packet = result.read() else { throw LabFailure("Encoder dropped synthetic frame") }
            clip.append(try AccessUnit(packet.get()))
        }
        try require(!clip[0].source.sps.isEmpty && !clip[0].source.pps.isEmpty, "First sample has no parameter sets")
        return clip
    }

    static func verify(_ result: Result<CVPixelBuffer, Error>) -> Bool {
        guard case .success(let image) = result else { return false }
        return CVPixelBufferGetWidth(image) == width && CVPixelBufferGetHeight(image) == height
    }

    static func decode(_ packet: VideoPacket, decoder: VideoDecoder) throws {
        let done = DispatchSemaphore(value: 0), decoded = Locked(false)
        decoder.decode(packet) { result in decoded.update { $0 = verify(result) }; done.signal() }
        try wait(done, "decoding", seconds: 2)
        try require(decoded.read(), "H.264 decode failed")
    }
}

struct Samples {
    var delays: [Double] = []
    var gaps: [Double] = []
    var completed = 0.0
    var bytes = 0
    var first = 0.0
    var started = 0.0
    mutating func add(_ delay: Double, size: Int) {
        let now = SessionClock.uptime
        if completed > 0 { gaps.append((now - completed) * 1000) } else { started = now }
        completed = now
        delays.append(delay)
        bytes += size
    }

    func report(_ path: String, round: Int, seconds: Int, ingress: UInt64 = 0, egress: UInt64 = 0) throws {
        let sorted = delays.sorted()
        try require(sorted.count == seconds * 30 + 2 && completed - started >= Double(seconds),
                    "Decoded stream did not cover the requested interval")
        func rank(_ pct: Double) -> Double { sorted[Int(ceil(Double(sorted.count) * pct)) - 1] }
        print(String(format: "PATH %@ round=%d frames=%d bytes=%d firstDecoded=%.2fms p50=%.3fms p95=%.3fms maxGap=%.2fms stalls200ms=%d span=%.3fs turnIn=%llu turnOut=%llu",
            path, round, delays.count, bytes, first, rank(0.50), rank(0.95), gaps.max() ?? 0,
            gaps.filter { $0 >= 200 }.count, completed - started, ingress, egress))
    }
}
