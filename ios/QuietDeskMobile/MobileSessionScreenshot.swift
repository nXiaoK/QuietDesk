#if os(iOS)
import ImageIO
import QuietDeskCore
import UniformTypeIdentifiers
import VideoToolbox

struct MobileScreenshotContext: Equatable, Sendable {
    let connection: UInt64
    let epoch: UInt64
    let permission: SessionPermissionSnapshot
    let display: UInt32
    let canvas: UInt32
    let stream: MediaStreamID
    let width: Int
    let height: Int
}

// The renderer frame is retained read-only while PNG encoding runs off the main actor.
struct MobileSessionScreenshot: Identifiable, @unchecked Sendable {
    let id = UUID()
    let context: MobileScreenshotContext
    let frame: CVPixelBuffer

    func pngData() -> Data? {
        var image: CGImage?
        guard VTCreateCGImageFromCVPixelBuffer(frame, options: nil, imageOut: &image) == noErr,
              let image else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    func save(_ png: Data, in folder: URL,
              currentContext: @escaping @MainActor @Sendable () -> MobileScreenshotContext?) async throws -> String {
        try await Task.detached(priority: .userInitiated) {
            let scoped = folder.startAccessingSecurityScopedResource()
            defer { if scoped { folder.stopAccessingSecurityScopedResource() } }

            let filename = "QuietDesk-\(id.uuidString).png"
            let url = folder.appendingPathComponent(filename, isDirectory: false)
            var coordinationError: NSError?
            var result: Result<String, Error>?
            NSFileCoordinator().coordinate(writingItemAt: url, options: [], error: &coordinationError) { destination in
                result = Result {
                    guard DispatchQueue.main.sync(execute: { currentContext() == context }) else {
                        throw DeskError.invalid("会话、画面或截图授权已变化，请重新截取。")
                    }
                    let staged = destination.deletingLastPathComponent()
                        .appendingPathComponent(".quietdesk-screenshot-" + UUID().uuidString)
                    defer { try? FileManager.default.removeItem(at: staged) }
                    try png.write(to: staged, options: .withoutOverwriting)
                    guard DispatchQueue.main.sync(execute: { currentContext() == context }) else {
                        throw DeskError.invalid("会话、画面或截图授权已变化，请重新截取。")
                    }
                    try FileManager.default.moveItem(at: staged, to: destination)
                    return filename
                }
            }
            if let coordinationError { throw coordinationError }
            guard let result else { throw DeskError.invalid("无法访问所选文件夹。") }
            return try result.get()
        }.value
    }
}
#endif
