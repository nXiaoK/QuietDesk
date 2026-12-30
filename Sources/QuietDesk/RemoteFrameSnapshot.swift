import AppKit
import Darwin
import IOSurface
import VideoToolbox

/// A decoded remote frame handed to a background queue for PNG encoding; the buffer is never written again.
struct RemoteFrameSnapshot: @unchecked Sendable {
    let frame: CVPixelBuffer
    var width: Int { CVPixelBufferGetWidth(frame) }
    var height: Int { CVPixelBufferGetHeight(frame) }

    func image() -> CGImage? {
        var image: CGImage?
        guard VTCreateCGImageFromCVPixelBuffer(frame, options: nil, imageOut: &image) == noErr, let image else { return nil }
        return image
    }

    func previewImage(maxEdge: Int = 640) -> CGImage? {
        guard let image = image() else { return nil }
        let scale = min(1, CGFloat(maxEdge) / CGFloat(max(width, height)))
        if scale == 1 { return image }
        let w = max(1, Int(CGFloat(width) * scale)), h = max(1, Int(CGFloat(height) * scale))
        guard let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return context.makeImage()
    }

    func pngData() -> Data? {
        guard let image = image() else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }

    static func writePNG(_ png: Data, to url: URL, authorize: @MainActor @Sendable () -> Bool) throws {
        guard DispatchQueue.main.sync(execute: authorize) else { throw CocoaError(.userCancelled) }
        let staged = url.deletingLastPathComponent().appendingPathComponent(".quietdesk-screenshot-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: staged) }
        try png.write(to: staged, options: .withoutOverwriting)
        guard DispatchQueue.main.sync(execute: authorize) else {
            throw CocoaError(.userCancelled)
        }
        try staged.withUnsafeFileSystemRepresentation { source in
            try url.withUnsafeFileSystemRepresentation { destination in
                guard let source, let destination else { throw POSIXError(.EINVAL) }
                guard Darwin.rename(source, destination) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
        }
    }
}


struct PresentedScreenshotFrames {
    private var candidates: [(frame: CVPixelBuffer, enqueuedAt: TimeInterval)] = []

    mutating func append(_ frame: CVPixelBuffer, at time: TimeInterval) {
        candidates.append((frame, time))
        if candidates.count > 4 { candidates.removeFirst() }
    }

    mutating func removeAll() { candidates.removeAll() }

    func confirmed(_ presented: CVPixelBuffer?, now: TimeInterval) -> CVPixelBuffer? {
        guard let presented, candidates.contains(where: {
            now - $0.enqueuedAt < 3 && Self.matchesSurface($0.frame, presented)
        }) else { return nil }
        return presented
    }

    static func matchesSurface(_ candidate: CVPixelBuffer, _ presented: CVPixelBuffer) -> Bool {
        if candidate === presented { return true }
        guard let first = CVPixelBufferGetIOSurface(candidate), let second = CVPixelBufferGetIOSurface(presented) else {
            return false
        }
        return IOSurfaceGetID(first.takeUnretainedValue()) == IOSurfaceGetID(second.takeUnretainedValue())
    }
}
