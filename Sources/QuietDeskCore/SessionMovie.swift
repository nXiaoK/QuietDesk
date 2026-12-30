import AVFoundation
import Foundation

@MainActor
final class SessionMovie {
    private static let mediaTimescale: CMTimeScale = 60_000
    let url: URL
    private let writingURL: URL
    let codec: VideoCodec
    let startedAt: TimeInterval
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let format: CMFormatDescription
    private let samples: VideoSamples
    private var lastPTS = CMTime.invalid
    private var lastSampleTime: TimeInterval?
    private var lastFrame: UInt64?
    private var needsKeyframe = true

    init(directory: URL, packet: VideoPacket, at time: TimeInterval) throws {
        startedAt = time
        codec = packet.codec
        let samples = VideoSamples()
        self.samples = samples
        let sample = try samples.sample(for: packet)
        guard let format = CMSampleBufferGetFormatDescription(sample) else {
            throw DeskError.invalid("录制帧没有视频格式")
        }
        self.format = format
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        url = directory.appendingPathComponent("QuietDesk-\(UUID().uuidString).mov")
        writingURL = directory.appendingPathComponent(".\(url.lastPathComponent)")
        writer = try AVAssetWriter(outputURL: writingURL, fileType: .mov)
        input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: format)
        input.expectsMediaDataInRealTime = true
        input.mediaTimeScale = Self.mediaTimescale
        guard writer.canAdd(input) else { throw DeskError.invalid("设备无法封装当前视频格式") }
        writer.add(input)
        guard writer.startWriting() else {
            try? FileManager.default.removeItem(at: writingURL)
            throw writer.error ?? DeskError.invalid("无法创建录制文件")
        }
        writer.startSession(atSourceTime: .zero)
    }

    enum AppendResult { case written, skipped, newFormat }

    func append(_ packet: VideoPacket, frameID: UInt64?, at time: TimeInterval) throws -> AppendResult {
        guard writer.status == .writing else {
            throw writer.error ?? DeskError.invalid("录制写入已停止")
        }
        if let frameID, let lastFrame {
            guard frameID > lastFrame else { return .skipped }
            if frameID - lastFrame > 1 { needsKeyframe = true }
        }
        lastFrame = frameID
        if codec != packet.codec { return .newFormat }
        guard !needsKeyframe || packet.hasParameterSets else { return .skipped }
        guard input.isReadyForMoreMediaData else {
            needsKeyframe = true
            return .skipped
        }

        let sample = try samples.sample(for: packet)
        guard let currentFormat = CMSampleBufferGetFormatDescription(sample),
              CMFormatDescriptionEqual(format, otherFormatDescription: currentFormat) else { return .newFormat }
        var pts = CMTime(seconds: max(0, time - startedAt), preferredTimescale: Self.mediaTimescale)
        if lastPTS.isValid, pts <= lastPTS {
            // A burst released after a repair may produce several consecutive
            // frames within a single movie tick. Never mask a real time reversal.
            guard frameID != nil, let lastSampleTime, time >= lastSampleTime else {
                needsKeyframe = true
                return .skipped
            }
            pts = CMTimeAdd(lastPTS, CMTime(value: 1, timescale: Self.mediaTimescale))
        }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var timedSample: CMSampleBuffer?
        let status = CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: sample,
                                                          sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                                          sampleBufferOut: &timedSample)
        guard status == noErr, let timedSample else { throw DeskError.system("无法设置录制帧时间", status) }
        guard input.append(timedSample) else { throw writer.error ?? DeskError.invalid("无法写入视频帧") }
        lastPTS = pts
        lastSampleTime = time
        needsKeyframe = false
        return .written
    }

    func finish() async throws -> URL? {
        guard writer.status == .writing, lastPTS.isValid else {
            let failure = writer.error
            if writer.status == .writing { writer.cancelWriting() }
            try? FileManager.default.removeItem(at: writingURL)
            if let failure { throw failure }
            return nil
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else {
            try? FileManager.default.removeItem(at: writingURL)
            throw writer.error ?? DeskError.invalid("无法完成录制文件")
        }
        do {
            try FileManager.default.moveItem(at: writingURL, to: url)
            return url
        } catch {
            try? FileManager.default.removeItem(at: writingURL)
            throw error
        }
    }
}
