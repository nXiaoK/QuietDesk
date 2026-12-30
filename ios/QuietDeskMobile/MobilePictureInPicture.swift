#if os(iOS)
import AVKit
import UIKit

/// Shows the remote picture in the system picture-in-picture window while the in-app small
/// window is chosen and the user leaves the app. View only, like the small window itself.
@MainActor
final class MobilePictureInPicture: NSObject, AVPictureInPictureControllerDelegate,
                                    AVPictureInPictureSampleBufferPlaybackDelegate {
    var onActiveChange: ((Bool) -> Void)?
    private(set) var active = false
    private weak var view: MobileSampleBufferUIView?
    private var controller: AVPictureInPictureController?
    private var frames: Timer?

    init(view: MobileSampleBufferUIView) { self.view = view }

    func setAllowed(_ allowed: Bool) {
        guard AVPictureInPictureController.isPictureInPictureSupported(), let view else { return }
        if allowed, controller == nil {
            // The system refuses picture in picture for an app whose audio category is not playback.
            let audio = AVAudioSession.sharedInstance()
            if audio.category != .playback && audio.category != .playAndRecord {
                try? audio.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
            }
            let created = AVPictureInPictureController(contentSource: .init(
                sampleBufferDisplayLayer: view.sampleLayer, playbackDelegate: self))
            created.delegate = self
            created.requiresLinearPlayback = true
            controller = created
        }
        controller?.canStartPictureInPictureAutomaticallyFromInline = allowed
        if !allowed, active { controller?.stopPictureInPicture() }
    }

    func end() {
        setAllowed(false)
        controller = nil
        finish()
    }

    private func finish() {
        frames?.invalidate()
        frames = nil
        guard active else { return }
        active = false
        onActiveChange?(false)
    }

    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        MainActor.assumeIsolated {
            active = true
            // The display link stops with the scene, so frames need their own clock out here.
            frames?.invalidate()
            let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.view?.showNewestFrame() }
            }
            RunLoop.main.add(timer, forMode: .common)
            frames = timer
            onActiveChange?(true)
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        MainActor.assumeIsolated { finish() }
    }

    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController,
                                                failedToStartPictureInPictureWithError error: Error) {
        MainActor.assumeIsolated { finish() }
    }

    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController, setPlaying playing: Bool) {}
    nonisolated func pictureInPictureControllerTimeRangeForPlayback(_ controller: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }
    nonisolated func pictureInPictureControllerIsPlaybackPaused(_ controller: AVPictureInPictureController) -> Bool { false }
    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController,
                                                didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}
    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController, skipByInterval skipInterval: CMTime,
                                                completion completionHandler: @escaping () -> Void) { completionHandler() }
}
#endif
