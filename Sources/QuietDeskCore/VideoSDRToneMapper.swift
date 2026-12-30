import CoreImage
import CoreImage.CIFilterBuiltins
import CoreMedia
import CoreVideo

/// Maps decoded PQ frames for a display whose current headroom is limited to SDR.
public final class VideoSDRToneMapper {
    private lazy var context = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private let preserveDesktopWhite: Bool
    private var pool: CVPixelBufferPool?
    private var size: CGSize = .zero

    public init(preserveDesktopWhite: Bool = false) {
        self.preserveDesktopWhite = preserveDesktopWhite
    }

    // In extended linear sRGB, Core Image maps 203-nit PQ reference white to 1.
    // Preserve the desktop's shadows and midtones, then fit highlights up to
    // the PQ peak into a short shoulder. Build the RGB table once for all frames.
    private static let peak = 10_000.0 / 203
    private static let desktopCurve: Data = {
        let knee = 0.9
        let rate = 82.0 // Near-unit slope at the join with the linear segment.
        let scale = (1 - knee) / log1p((peak - knee) * rate)
        var values = [Float]()
        values.reserveCapacity(4096 * 3)
        for index in 0..<4096 {
            let x = Double(index) * peak / 4095
            let y = x <= knee ? x : knee + scale * log1p((x - knee) * rate)
            for _ in 0..<3 { values.append(Float(y)) }
        }
        return values.withUnsafeBytes { Data($0) }
    }()

    func image(for source: CVPixelBuffer) -> CVPixelBuffer? {
        let width = CVPixelBufferGetWidth(source)
        let height = CVPixelBufferGetHeight(source)
        let dimensions = CGSize(width: width, height: height)
        if pool == nil || size != dimensions {
            pool = nil
            guard CVPixelBufferPoolCreate(nil, nil, [
                kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferIOSurfacePropertiesKey: [:]
            ] as CFDictionary, &pool) == kCVReturnSuccess else { return nil }
            size = dimensions
        }
        var buffer: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess,
              let buffer else { return nil }
        let image: CIImage
        if preserveDesktopWhite {
            let curve = CIFilter.colorCurves()
            curve.inputImage = CIImage(cvPixelBuffer: source)
            curve.curvesData = Self.desktopCurve
            curve.curvesDomain = CIVector(x: 0, y: Self.peak)
            curve.colorSpace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)
            guard let mapped = curve.outputImage else { return nil }
            image = mapped
        } else if #available(macOS 15, iOS 18, *) {
            let toneMap = CIFilter.toneMapHeadroom()
            toneMap.inputImage = CIImage(cvPixelBuffer: source)
            // PQ can describe up to 10,000 nits. Reserve a shoulder for the full encoded range.
            toneMap.sourceHeadroom = 100
            toneMap.targetHeadroom = 1
            guard let mapped = toneMap.outputImage else { return nil }
            image = mapped
        } else {
            image = CIImage(cvPixelBuffer: source, options: [.toneMapHDRtoSDR: true])
        }
        context.render(image, to: buffer, bounds: image.extent, colorSpace: colorSpace)
        CVBufferSetAttachment(buffer, kCVImageBufferCGColorSpaceKey, colorSpace, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
        return buffer
    }

    public func sample(for source: CMSampleBuffer) -> CMSampleBuffer? {
        guard let input = CMSampleBufferGetImageBuffer(source), let output = image(for: input) else { return nil }
        var description: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: output,
            formatDescriptionOut: &description) == noErr, let description else { return nil }
        var timing = CMSampleTimingInfo(duration: CMSampleBufferGetDuration(source),
            presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(source),
            decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: output,
            formatDescription: description, sampleTiming: &timing, sampleBufferOut: &sample) == noErr,
            let sample, let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true)
        else { return nil }
        let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
        CFDictionarySetValue(dictionary,
            Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
            Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        return sample
    }
}
