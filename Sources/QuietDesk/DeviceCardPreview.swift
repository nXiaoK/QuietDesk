import CoreGraphics

@MainActor
struct DeviceCardPreview {
    private let capturedImage: CGImage
    private let isAuthorized: () -> Bool

    init(image: CGImage, isAuthorized: @escaping @MainActor () -> Bool) {
        capturedImage = image
        self.isAuthorized = isAuthorized
    }

    var image: CGImage? { isAuthorized() ? capturedImage : nil }
}
