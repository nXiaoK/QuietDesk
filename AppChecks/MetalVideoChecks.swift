import CoreVideo
import Foundation
import Metal

private struct CheckError: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

private func require(_ pass: Bool, _ message: String) throws {
    if !pass { throw CheckError(message) }
}

private func pixel(_ width: Int, _ height: Int, full: Bool, rec709: Bool) throws -> CVPixelBuffer {
    var image: CVPixelBuffer?
    let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary
    let type = full ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    guard CVPixelBufferCreate(nil, width, height, type, attributes, &image) == kCVReturnSuccess, let image,
          CVPixelBufferLockBaseAddress(image, []) == kCVReturnSuccess else { throw CheckError("No test buffer") }
    defer { CVPixelBufferUnlockBaseAddress(image, []) }
    guard let luma = CVPixelBufferGetBaseAddressOfPlane(image, 0),
          let chroma = CVPixelBufferGetBaseAddressOfPlane(image, 1) else { throw CheckError("No planes") }
    let yStride = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
    let uvStride = CVPixelBufferGetBytesPerRowOfPlane(image, 1)
    memset(luma, full ? 0 : 16, yStride * height / 2)
    memset(luma + yStride * height / 2, full ? 255 : 235, yStride * height / 2)
    memset(chroma, 128, uvStride * height / 2)
    for row in 0 ..< height / 2 {
        memset(luma + yStride * row + width / 2, 104, width / 2)
    }
    for row in 0 ..< height / 4 {
        for x in stride(from: width / 2, to: width, by: 2) {
            chroma.storeBytes(of: UInt8(91), toByteOffset: row * uvStride + x, as: UInt8.self)
            chroma.storeBytes(of: UInt8(206), toByteOffset: row * uvStride + x + 1, as: UInt8.self)
        }
    }
    CVBufferSetAttachment(image, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
    CVBufferSetAttachment(image, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
    CVBufferSetAttachment(image, kCVImageBufferYCbCrMatrixKey,
                          rec709 ? kCVImageBufferYCbCrMatrix_ITU_R_709_2 : kCVImageBufferYCbCrMatrix_ITU_R_601_4, .shouldPropagate)
    return image
}

@main
private enum MetalVideoChecks {
    static func main() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let pipeline = MetalVideoPipeline(device: device) else {
            throw CheckError("Unable to initialize the actual Metal video pipeline")
        }
        func render(_ width: Int, _ height: Int, full: Bool, rec709: Bool, count: Int) throws {
            let image = try pixel(width, height, full: full, rec709: rec709)
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
            descriptor.usage = .renderTarget
            descriptor.storageMode = .shared
            guard let target = device.makeTexture(descriptor: descriptor), let format = MetalVideoFormat(image) else {
                throw CheckError("Unsupported synthetic SDR buffer")
            }
            var timings: [Double] = []
            for i in 0 ..< count + 3 {
                try autoreleasepool {
                    guard let command = pipeline.encode(image, format: format, to: target) else {
                        throw CheckError("Could not submit IOSurface planes")
                    }
                    command.commit()
                    command.waitUntilCompleted()
                    try require(command.status == .completed, "GPU conversion failed")
                    if i >= 3, command.gpuEndTime > command.gpuStartTime {
                        timings.append((command.gpuEndTime - command.gpuStartTime) * 1000)
                    }
                }
            }
            func verify(_ x: Int, _ y: Int, _ bgra: [Double]) throws {
                var bytes = [UInt8](repeating: 0, count: 4)
                target.getBytes(&bytes, bytesPerRow: 4, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
                try require(zip(bytes, bgra).allSatisfy { abs(Double($0) - $1) < 2 }, "Incorrect BGRA at \(x),\(y) \(bytes) vs \(bgra)")
            }
            try verify(4, 4, [0, 0, 0, 255])
            try verify(4, height - 4, [255, 255, 255, 255])
            // Independent reference from Kr/Kb and range. Top right has
            // non-neutral chroma so a 601/709 swap changes several channels.
            let y = full ? 104.0 : 88.0 * 255 / 219
            let cb = -37.0 * (full ? 1.0 : 255.0 / 224)
            let cr = 78.0 * (full ? 1.0 : 255.0 / 224)
            let kr = rec709 ? 0.2126 : 0.299, kb = rec709 ? 0.0722 : 0.114
            let red = y + 2 * (1 - kr) * cr, blue = y + 2 * (1 - kb) * cb
            let green = (y - kr * red - kb * blue) / (1 - kr - kb)
            try verify(width - 4, 4, [blue, green, red, 255].map { min(255, max(0, $0)) })
            print("PASS Metal \(width)x\(height) \(rec709 ? 709 : 601) \(full ? "full" : "limited") color, range and orientation")
            if !timings.isEmpty && count >= 10 {
                timings.sort()
                print(String(format: "GPU %dx%d n=%d P50=%.3fms P95=%.3fms", width, height, timings.count,
                             timings[timings.count / 2], timings[Int(Double(timings.count - 1) * 0.95)]))
            }
        }
        for full in [true, false] {
            for rec709 in [false, true] { try render(96, 64, full: full, rec709: rec709, count: 1) }
        }
        let sample = try pixel(64, 64, full: false, rec709: true)
        CVBufferSetAttachment(sample, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_P3_D65, .shouldPropagate)
        try require(MetalVideoFormat(sample) == nil, "P3 was interpreted as SDR 709")
        CVBufferSetAttachment(sample, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(sample, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, .shouldPropagate)
        try require(MetalVideoFormat(sample) == nil, "PQ was interpreted as SDR")
        CVBufferSetAttachment(sample, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
        CVBufferRemoveAttachment(sample, kCVImageBufferYCbCrMatrixKey)
        try require(MetalVideoFormat(sample) == nil, "Unknown YUV matrix accepted")
        print("PASS P3, PQ and ambiguous color fall back to the system renderer")
        try render(1920, 1080, full: false, rec709: true, count: 48)
        try render(3840, 2160, full: false, rec709: true, count: 48)
    }
}
