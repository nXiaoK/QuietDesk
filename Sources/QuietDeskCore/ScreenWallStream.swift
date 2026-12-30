import CryptoKit
import Foundation

public enum ScreenWallStream {
    public static let maximumDevices = 16
    public static let maximumPacketBytes = 64 * 1024
    public static let settings = StreamSettings(longestEdge: 480, framesPerSecond: 2, megabits: 1)

    public static let pacing = VideoSendPacing(bytesPerSecond: Double(settings.megabits) * 125_000)

    static func key(_ credential: PairingKey) -> PairingKey {
        let bytes = HMAC<SHA256>.authenticationCode(for: Data("quietdesk-screen-wall/1".utf8),
                                                    using: SymmetricKey(data: credential.data))
        return PairingKey(data: Data(bytes), approvedConnectionID: credential.approvedConnectionID, scope: .desktop)
    }
}
