import os
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

public enum SessionDecodedColor: Equatable, Sendable {
    case sdr
    case pq
    case toneMappedPQ
}

/// Optional negotiation tuple. The elementary stream carries the actual color description in its SPS.
public struct VideoColorProfile: Codable, Equatable, Sendable {
    public let primaries: String
    public let transfer: String
    public let matrix: String
    public let range: String
    public let bitDepth: Int

    public static let main10PQ = Self(primaries: "p3-d65", transfer: "pq", matrix: "bt709",
                                     range: "full", bitDepth: 10)

    static let capturePixelFormat = kCVPixelFormatType_444YpCbCr10BiPlanarFullRange
    static let decodePixelFormat = kCVPixelFormatType_420YpCbCr10BiPlanarFullRange

    static let formatTags: [(CFString, CFString, CFString, CFString)] = [
        (kVTCompressionPropertyKey_ColorPrimaries, kCMFormatDescriptionExtension_ColorPrimaries, kCVImageBufferColorPrimariesKey,
         kCMFormatDescriptionColorPrimaries_P3_D65),
        (kVTCompressionPropertyKey_TransferFunction, kCMFormatDescriptionExtension_TransferFunction, kCVImageBufferTransferFunctionKey,
         kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ),
        (kVTCompressionPropertyKey_YCbCrMatrix, kCMFormatDescriptionExtension_YCbCrMatrix, kCVImageBufferYCbCrMatrixKey,
         kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2)
    ]

    public static func isPQCapture(_ buffer: CVPixelBuffer) -> Bool {
        CVPixelBufferGetPixelFormatType(buffer) == capturePixelFormat && matchesTags(buffer)
    }

    public static func isPQDecoded(_ buffer: CVPixelBuffer) -> Bool {
        CVPixelBufferGetPixelFormatType(buffer) == decodePixelFormat && matchesTags(buffer)
    }

    private static func matchesTags(_ buffer: CVPixelBuffer) -> Bool {
        formatTags.allSatisfy { _, _, key, expected in
            guard let value = CVBufferCopyAttachment(buffer, key, nil) else { return false }
            return CFEqual(value, expected)
        }
    }

    static func matchesFormat(_ format: CMFormatDescription) -> Bool {
        CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_FullRangeVideo) as? Bool == true
            && CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_BitsPerComponent) as? Int == 10
            && formatTags.allSatisfy { _, key, _, expected in
                guard let value = CMFormatDescriptionGetExtension(format, extensionKey: key) else { return false }
                return CFEqual(value, expected)
            }
    }

    static func hasPQTransfer(_ format: CMFormatDescription) -> Bool {
        guard let value = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_TransferFunction)
        else { return false }
        return CFEqual(value, kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ)
    }
}

extension VideoEncoder {
    /// Probe the shipped capture pixel layout through the actual hardware encoder and wire format.
    public static let hardwareMain10PQAvailable: Bool = (try? main10PQProbe()) != nil

    static func main10PQProbe() throws -> VideoPacket {
        var image: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, 64, 64, VideoColorProfile.capturePixelFormat,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &image)
        guard status == noErr, let image else { throw DeskError.system("创建 HDR 探测帧失败", status) }
        for (_, _, key, value) in VideoColorProfile.formatTags {
            CVBufferSetAttachment(image, key, value, .shouldPropagate)
        }
        CVPixelBufferLockBaseAddress(image, [])
        for plane in 0..<2 {
            let address = CVPixelBufferGetBaseAddressOfPlane(image, plane)!
            memset(address, plane == 0 ? 0x20 : 0x80,
                   CVPixelBufferGetBytesPerRowOfPlane(image, plane) * CVPixelBufferGetHeightOfPlane(image, plane))
        }
        CVPixelBufferUnlockBaseAddress(image, [])
        let encoder = try VideoEncoder(width: 64, height: 64, settings: .init(), codec: .hevc, main10PQ: true)
        let output = OSAllocatedUnfairLock(initialState: Optional<Result<VideoPacket, Error>>.none)
        encoder.onOutput = { result in output.withLock { $0 = result } }
        try encoder.encode(image, time: .zero, sequence: 1, forceKeyFrame: true)
        encoder.stop()
        guard let packet = try output.withLock({ $0 })?.get(),
              let format = CMSampleBufferGetFormatDescription(try VideoSamples().sample(for: packet)),
              VideoColorProfile.matchesFormat(format) else {
            throw DeskError.invalid("HEVC Main10 HDR 编码未保留色彩格式")
        }
        return packet
    }
}

extension VideoDecoder {
    // Independent 64×64 Main10 IDR fixture with P3-D65 / PQ / BT.709 matrix / full range.
    static let main10PQProbePacket = VideoPacket(sequence: 1, codec: .hevc,
        vps: Data(base64Encoded: "QAEMAf//AiAAAAMAsAAAAwAAAwA/FwJA")!,
        sps: Data(base64Encoded: "QgEBAiAAAAMAsAAAAwAAAwA/oBQgQcGO2IF7kWRS/8ufxP6m4YIAIBA=")!,
        pps: Data(base64Encoded: "RAHAcuNBTJA=")!,
        avcc: Data(base64Encoded: "AAAAO04BBTJHVkrcXExDP5TvxRE80UOoAQAAAwAEAwAAAwABAgAtxsALAAADAAADAAG1ngwDiSQBDf////+AAAAANSgBrwao0MCVrP9J/8S2H969/oacAX6xLUz/L7+/x7/zYX//+Le3af9Abd5nXAP8WKQS6pfv")!)

    public static let hardwareMain10PQAvailable: Bool = {
        guard hardwareHEVCAvailable,
              let sample = try? VideoSamples().sample(for: main10PQProbePacket),
              let format = CMSampleBufferGetFormatDescription(sample),
              VideoColorProfile.matchesFormat(format) else { return false }
        return decodesProbe(sample, format: format, outputAttributes: main10OutputAttributes) { VideoColorProfile.isPQDecoded($0) }
    }()

    static var main10OutputAttributes: CFDictionary {
        [kCVPixelBufferIOSurfacePropertiesKey: [:],
         kCVPixelBufferPixelFormatTypeKey: VideoColorProfile.decodePixelFormat] as CFDictionary
    }

}
