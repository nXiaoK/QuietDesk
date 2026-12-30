import CoreGraphics
import Foundation

/// User-adjustable speed of relative mouse movement, shared by 3D view lock and input-only control.
public enum RelativeMouseSensitivity {
    public static let defaultsKey = "relativeMouseSensitivity"
    public static let range: ClosedRange<Double> = 0.1...2

    public static func clamped(_ value: Double) -> Double {
        guard value.isFinite else { return 1 }
        return min(range.upperBound, max(range.lowerBound, value))
    }

    public static func stored(in defaults: UserDefaults = .standard) -> Double {
        (defaults.object(forKey: defaultsKey) as? Double).map(clamped) ?? 1
    }

    /// The factor applied to a local mouse delta. `picture` is the remote picture size divided by its
    /// size in the local window. Absolute pointing always follows the picture; a captured mouse applies
    /// the sensitivity, and ignores the picture when nothing is displayed locally.
    public static func scale(captured: Bool, ignoresPictureScale: Bool, sensitivity: Double, picture: CGSize) -> CGSize {
        guard captured else { return picture }
        let factor = clamped(sensitivity)
        if ignoresPictureScale { return CGSize(width: factor, height: factor) }
        return CGSize(width: picture.width * factor, height: picture.height * factor)
    }
}
