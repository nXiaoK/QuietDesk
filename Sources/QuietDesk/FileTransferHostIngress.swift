import Foundation
import QuietDeskCore

/// The listener accepts on a peer queue, while policy changes come from the main actor.
final class FileTransferHostIngress: @unchecked Sendable {
    private let lock = NSLock()
    private var current: FileTransferHost?

    var host: FileTransferHost? { lock.withLock { current } }

    static func permits(enabled: Bool, desktopSharing: Bool, standalone: Bool) -> Bool {
        enabled && (desktopSharing || standalone)
    }

    func replace(with host: FileTransferHost?) {
        let previous = lock.withLock {
            let previous = current
            current = host
            return previous
        }
        previous?.stop()
    }
}
