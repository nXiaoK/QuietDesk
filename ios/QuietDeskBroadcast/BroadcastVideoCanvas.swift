import CoreImage
import QuietDeskCore

/// A fixed-size canvas keeps the decoder stable when the sender rotates. The pool bounds capture-side surfaces.
final class BroadcastVideoCanvas {
    static let side = 720
    static let settings = StreamSettings(longestEdge: 1280, framesPerSecond: 10, megabits: 2)
    static let hello = Hello(name: "iPhone / iPad", width: side, height: side, settings: settings,
                             canControl: false, inputActions: nil, clipboardSync: nil, liveSettings: nil,
                             controlStatusUpdates: nil, extendedVideoSettings: nil, hostPlatform: "ios",
                             capabilityNegotiationV1: true)
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let pool: CVPixelBufferPool
    private let bounds = CGRect(x: 0, y: 0, width: side, height: side)
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
    private let background: CIImage

    init() throws {
        var pool: CVPixelBufferPool?
        let attributes: [String: Any] = [
            kCVPixelBufferWidthKey as String: Self.side,
            kCVPixelBufferHeightKey as String: Self.side,
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        let result = CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
        guard result == kCVReturnSuccess, let pool else { throw DeskError.system("无法准备画面缓冲区", result) }
        self.pool = pool
        background = CIImage(color: .black).cropped(to: bounds)
    }

    func render(_ input: CVPixelBuffer, orientation: Int32) -> CVPixelBuffer? {
        let attributes = [kCVPixelBufferPoolAllocationThresholdKey: 3] as CFDictionary
        var output: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, attributes, &output) == kCVReturnSuccess,
              let output else { return nil }
        let image = CIImage(cvPixelBuffer: input).oriented(forExifOrientation: (1...8).contains(orientation) ? orientation : 1)
        let scale = min(bounds.width / image.extent.width, bounds.height / image.extent.height)
        let scaled = image.transformed(by: .init(scaleX: scale, y: scale))
        let centered = scaled.transformed(by: .init(translationX: bounds.midX - scaled.extent.midX,
                                                    y: bounds.midY - scaled.extent.midY))
        context.render(centered.composited(over: background), to: output, bounds: bounds, colorSpace: colorSpace)
        return output
    }
}
