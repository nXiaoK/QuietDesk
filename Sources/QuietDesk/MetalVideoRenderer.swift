import AppKit
import CoreVideo
import Metal

/// Only tagged, planar SDR frames with an unambiguous mapping are eligible.
/// AVFoundation still owns PQ, wide gamut, unusual apertures and 4:4:4.
struct MetalVideoFormat: Equatable {
    let width: Int
    let height: Int
    let fullRange: Bool
    let rec709: Bool
    let sRGB: Bool

    init?(_ image: CVPixelBuffer) {
        switch CVPixelBufferGetPixelFormatType(image) {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange: fullRange = false
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange: fullRange = true
        default: return nil
        }
        width = CVPixelBufferGetWidth(image)
        height = CVPixelBufferGetHeight(image)
        guard width > 0, height > 0, width.isMultiple(of: 2), height.isMultiple(of: 2),
              CVPixelBufferGetPlaneCount(image) == 2, CVPixelBufferGetIOSurface(image) != nil,
              CVPixelBufferGetWidthOfPlane(image, 0) == width, CVPixelBufferGetHeightOfPlane(image, 0) == height,
              CVPixelBufferGetWidthOfPlane(image, 1) == width / 2, CVPixelBufferGetHeightOfPlane(image, 1) == height / 2,
              let matrix = CVBufferCopyAttachment(image, kCVImageBufferYCbCrMatrixKey, nil),
              let primaries = CVBufferCopyAttachment(image, kCVImageBufferColorPrimariesKey, nil),
              CFEqual(primaries, kCVImageBufferColorPrimaries_ITU_R_709_2),
              let transfer = CVBufferCopyAttachment(image, kCVImageBufferTransferFunctionKey, nil)
        else { return nil }
        rec709 = CFEqual(matrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        sRGB = CFEqual(transfer, kCVImageBufferTransferFunction_sRGB)
        guard rec709 || CFEqual(matrix, kCVImageBufferYCbCrMatrix_ITU_R_601_4),
              sRGB || CFEqual(transfer, kCVImageBufferTransferFunction_ITU_R_709_2) else { return nil }
        if let aperture = CVBufferCopyAttachment(image, kCVImageBufferCleanApertureKey, nil) as? [CFString: NSNumber] {
            guard aperture[kCVImageBufferCleanApertureWidthKey]?.intValue == width,
                  aperture[kCVImageBufferCleanApertureHeightKey]?.intValue == height,
                  aperture[kCVImageBufferCleanApertureHorizontalOffsetKey]?.doubleValue ?? 0 == 0,
                  aperture[kCVImageBufferCleanApertureVerticalOffsetKey]?.doubleValue ?? 0 == 0 else { return nil }
        }
        if let aspect = CVBufferCopyAttachment(image, kCVImageBufferPixelAspectRatioKey, nil) as? [CFString: NSNumber] {
            guard let h = aspect[kCVImageBufferPixelAspectRatioHorizontalSpacingKey],
                  h == aspect[kCVImageBufferPixelAspectRatioVerticalSpacingKey] else { return nil }
        }
    }

    var colorSpace: CGColorSpace? { CGColorSpace(name: sRGB ? CGColorSpace.sRGB : CGColorSpace.itur_709) }

    // Output remains gamma-encoded. The surface's color space tells the
    // compositor how to map those values to the actual display.
    var coefficients: SIMD4<Float> {
        SIMD4(fullRange ? 0 : 16 / 255, fullRange ? 1 : 255 / 219,
              fullRange ? 1 : 255 / 224, rec709 ? 1 : 0)
    }
}

/// The image and both Core Video wrappers must outlive GPU work, including
/// after a display switch removes the corresponding layer.
private final class MetalVideoPlanes: @unchecked Sendable {
    let image: CVPixelBuffer
    let y: CVMetalTexture
    let uv: CVMetalTexture

    init?(_ image: CVPixelBuffer, cache: CVMetalTextureCache) {
        func plane(_ index: Int, _ format: MTLPixelFormat) -> CVMetalTexture? {
            var ref: CVMetalTexture?
            let status = CVMetalTextureCacheCreateTextureFromImage(nil, cache, image, nil, format,
                CVPixelBufferGetWidthOfPlane(image, index), CVPixelBufferGetHeightOfPlane(image, index), index, &ref)
            return status == kCVReturnSuccess ? ref : nil
        }
        guard let y = plane(0, .r8Unorm), let uv = plane(1, .rg8Unorm) else { return nil }
        self.image = image
        self.y = y
        self.uv = uv
    }
}

/// Owned by one serial render queue. Conversion samples the decoder's
/// IOSurface directly into the target without a CPU RGB staging buffer.
final class MetalVideoPipeline {
    private let cache: CVMetalTextureCache
    private let commands: MTLCommandQueue
    private let state: MTLRenderPipelineState

    init?(device: MTLDevice) {
        var textureCache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(nil, nil, device, nil, &textureCache) == kCVReturnSuccess,
              let textureCache, let commands = device.makeCommandQueue(),
              let library = try? device.makeLibrary(source: Self.shader, options: nil) else { return nil }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "desktopVertex")
        descriptor.fragmentFunction = library.makeFunction(name: "desktopPixel")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        guard let state = try? device.makeRenderPipelineState(descriptor: descriptor) else { return nil }
        self.cache = textureCache
        self.commands = commands
        self.state = state
    }

    func encode(_ image: CVPixelBuffer, format: MetalVideoFormat, to target: MTLTexture) -> MTLCommandBuffer? {
        guard target.width == format.width, target.height == format.height, target.pixelFormat == .bgra8Unorm,
              let planes = MetalVideoPlanes(image, cache: cache), let y = CVMetalTextureGetTexture(planes.y),
              let uv = CVMetalTextureGetTexture(planes.uv), let command = commands.makeCommandBuffer() else { return nil }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        encoder.setRenderPipelineState(state)
        encoder.setFragmentTexture(y, index: 0)
        encoder.setFragmentTexture(uv, index: 1)
        var coefficients = format.coefficients
        encoder.setFragmentBytes(&coefficients, length: MemoryLayout.size(ofValue: coefficients), index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        command.addCompletedHandler { [planes] _ in withExtendedLifetime(planes) {} }
        return command
    }

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    struct Vertex { float4 position [[position]]; float2 uv; };
    vertex Vertex desktopVertex(uint i [[vertex_id]]) {
        float2 uv = float2((i << 1) & 2, i & 2);
        return {float4(2.0 * uv.x - 1.0, 1.0 - 2.0 * uv.y, 0.0, 1.0), uv};
    }
    fragment float4 desktopPixel(Vertex v [[stage_in]], texture2d<float> yPlane [[texture(0)]],
                                 texture2d<float> uvPlane [[texture(1)]], constant float4& c [[buffer(0)]]) {
        constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
        float y = (yPlane.sample(s, v.uv).r - c.x) * c.y;
        float2 uv = (uvPlane.sample(s, v.uv).rg - 128.0/255.0) * c.z;
        float3 delta709 = float3(1.5748 * uv.y, -0.187324 * uv.x - 0.468124 * uv.y, 1.8556 * uv.x);
        float3 delta601 = float3(1.402 * uv.y, -0.344136 * uv.x - 0.714136 * uv.y, 1.772 * uv.x);
        return float4(saturate(y + mix(delta601, delta709, c.w)), 1.0);
    }
    """
}

/// The decoder and the worker relinquish all writes before handing an
/// image to the next queue. Only the worker owns the pool and caches.
private struct VideoSurface: @unchecked Sendable { let image: CVPixelBuffer }

/// Rendering into an IOSurface lets AVFoundation confirm the actual surface
/// used for screenshots and annotation. The desktop never maps RGB on CPU.
private final class MetalVideoWorker: @unchecked Sendable {
    private let queue = DispatchQueue(label: "QuietDesk.metal.viewer", qos: .userInteractive)
    private let device: MTLDevice
    private lazy var pipeline = MetalVideoPipeline(device: device)
    private let limit: Int
    private var pool: CVPixelBufferPool?
    private var layout: MetalVideoFormat?
    private var cache: CVMetalTextureCache?

    init(device: MTLDevice, limit: Int) {
        self.device = device
        self.limit = limit
    }

    private func output(_ format: MetalVideoFormat) -> CVPixelBuffer? {
        if layout != format {
            let attributes = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey: format.width,
                kCVPixelBufferHeightKey: format.height,
                kCVPixelBufferIOSurfacePropertiesKey: [:],
                kCVPixelBufferMetalCompatibilityKey: true
            ] as CFDictionary
            var newPool: CVPixelBufferPool?
            guard CVPixelBufferPoolCreate(nil, nil, attributes, &newPool) == kCVReturnSuccess else { return nil }
            pool = newPool
            layout = format
            if let cache { CVMetalTextureCacheFlush(cache, 0) }
        }
        let budget = [kCVPixelBufferPoolAllocationThresholdKey: limit] as CFDictionary
        var image: CVPixelBuffer?
        guard let pool, let space = format.colorSpace,
              CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, budget, &image) == kCVReturnSuccess,
              let image else { return nil }
        CVBufferSetAttachment(image, kCVImageBufferCGColorSpaceKey, space, .shouldPropagate)
        CVBufferSetAttachment(image, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(image, kCVImageBufferTransferFunctionKey,
                              format.sRGB ? kCVImageBufferTransferFunction_sRGB : kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        return image
    }

    private func render(_ frame: CVPixelBuffer, format: MetalVideoFormat) -> CVPixelBuffer? {
        if cache == nil {
            guard CVMetalTextureCacheCreate(nil, nil, device, nil, &cache) == kCVReturnSuccess else { return nil }
        }
        var view: CVMetalTexture?
        let attributes = [kCVMetalTextureUsage: MTLTextureUsage.renderTarget.rawValue] as CFDictionary
        guard let pipeline, let cache, let image = output(format),
              CVMetalTextureCacheCreateTextureFromImage(nil, cache, image, attributes, .bgra8Unorm, format.width,
                                                       format.height, 0, &view) == kCVReturnSuccess,
              let view, let target = CVMetalTextureGetTexture(view),
              let command = pipeline.encode(frame, format: format, to: target) else { return nil }
        // Keep both the output texture and its buffer alive until GPU writes
        // finish. Only this render queue waits. The mailbox keeps coalescing.
        return withExtendedLifetime(view) {
            command.commit()
            command.waitUntilCompleted()
            return command.status == .completed ? image : nil
        }
    }

    func convert(_ image: CVPixelBuffer, format: MetalVideoFormat, completed: @escaping @Sendable (VideoSurface?) -> Void) {
        let input = VideoSurface(image: image)
        queue.async { [self] in
            autoreleasepool { completed(render(input.image, format: format).map(VideoSurface.init)) }
        }
    }
}

@MainActor
final class MetalVideoRenderer {
    private let worker: MetalVideoWorker
    private var pending: UUID?
    var busy: Bool { pending != nil }

    init?(maximumBuffers: Int = 8) {
        guard let device = MTLCreateSystemDefaultDevice() else { return nil }
        worker = MetalVideoWorker(device: device, limit: maximumBuffers)
    }

    func retire() { pending = nil }

    func convert(_ image: CVPixelBuffer, format: MetalVideoFormat, completion: @escaping @MainActor (CVPixelBuffer?) -> Void) {
        guard !busy else { return }
        let ticket = UUID()
        pending = ticket
        worker.convert(image, format: format) { [weak self] output in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.pending == ticket else { return }
                self.pending = nil
                completion(output?.image)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, self.pending == ticket else { return }
            self.pending = nil
            completion(nil)
        }
    }
}
