import CoreImage
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

public struct SessionCameraControl: Codable {
    public enum Action: String, Codable { case started, ready, stopped, failed }
    public let action: Action
    public let id: UUID

    public init(_ action: Action, _ id: UUID) {
        self.action = action
        self.id = id
    }

    public func message() throws -> Message { try Wire.json(.cameraControl, self) }

    public static func decode(_ message: Message) throws -> Self {
        guard message.payload.count <= 256 else { throw DeskError.invalid("摄像头控制消息过大") }
        return try Wire.readJSON(Self.self, message.payload)
    }
}

public enum SessionCameraFrame {
    public static let maximumJPEGBytes = 96 * 1024

    public static func encode(_ image: CIImage, using context: CIContext) -> Data? {
        let scale = min(1, 640 / max(image.extent.width, image.extent.height))
        let scaled = image.transformed(by: .init(scaleX: scale, y: scale))
        guard let jpeg = context.jpegRepresentation(of: scaled, colorSpace: CGColorSpaceCreateDeviceRGB(),
                                                        options: [.init(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.55]),
              jpeg.count <= maximumJPEGBytes else { return nil }
        return jpeg
    }

    public static func message(_ jpeg: Data, id: UUID) -> Message {
        var bytes = withUnsafeBytes(of: id.uuid) { Data($0) }
        bytes.append(jpeg)
        return Message(.cameraJPEG, bytes)
    }

    public static func image(_ payload: Data, id: UUID) -> CGImage? {
        guard payload.count > 16, payload.count <= 16 + maximumJPEGBytes,
              payload.prefix(16).withUnsafeBytes({ UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }) == id,
              let source = CGImageSourceCreateWithData(Data(payload.dropFirst(16)) as CFData, nil),
              CGImageSourceGetType(source) as String? == UTType.jpeg.identifier,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, (1...640).contains(width),
              let height = properties[kCGImagePropertyPixelHeight] as? Int, (1...640).contains(height) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
}

public enum CameraAssistance {
    public static let capabilities: Set<SessionCapability> = [.localCamera, .annotation, .talkToHost, .talkToViewer]
    public static let permissions: SessionPermission = [.view, .annotate, .talkToHost, .talkToViewer]
    public static let codePrefix = "quietdesk-assist:"

    public static func mark(at point: CGPoint, in size: CGSize) -> CollaborationPoint? {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0, (0...size.width).contains(point.x),
              (0...size.height).contains(point.y) else { return nil }
        return .init(id: 0, x: UInt16((point.x / size.width * 10_000).rounded()),
                     y: UInt16((point.y / size.height * 10_000).rounded()))
    }

    public static func scannedCode(_ text: String) -> String? {
        guard text.hasPrefix(codePrefix) else { return nil }
        let code = text.dropFirst(codePrefix.count)
        let alphabet = "23456789ABCDEFGHJKLMNPQRSTUVWXYZ".utf8
        guard code.utf8.count == 16, code.utf8.allSatisfy(alphabet.contains) else { return nil }
        return String(code)
    }
}
