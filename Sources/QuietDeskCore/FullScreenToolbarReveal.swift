import CoreGraphics
import Foundation

/// Which screen edge the full-screen toolbar docks to. Top and bottom lay out horizontally;
/// leading (left) and trailing (right) automatically lay out vertically.
public enum FullScreenToolbarEdge: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case top
    case bottom
    case leading
    case trailing

    public var isVertical: Bool {
        self == .leading || self == .trailing
    }

    public var isHorizontal: Bool { !isVertical }

    public var title: String {
        switch self {
        case .top: return "顶部"
        case .bottom: return "底部"
        case .leading: return "左侧（竖直）"
        case .trailing: return "右侧（竖直）"
        }
    }
}

/// Pure geometry and edge-snapping calculations for the 4-edge draggable full-screen toolbar.
public enum FullScreenToolbarDockLayout {
    public static let floatingInset: CGFloat = 12
    public static let snapHysteresis: CGFloat = 24
    public static let directEdgeZone: CGFloat = 32

    public static func clampedPosition(_ position: Double) -> Double {
        guard position.isFinite else { return 0.5 }
        return min(1, max(0, position))
    }

    /// Top-left origin of the toolbar inside `container` (top-left coordinate origin, y growing downwards).
    public static func origin(
        edge: FullScreenToolbarEdge,
        position: Double,
        pinned: Bool,
        container: CGSize,
        barSize: CGSize
    ) -> CGPoint {
        guard container.width.isFinite, container.height.isFinite,
              barSize.width.isFinite, barSize.height.isFinite,
              container.width > 0, container.height > 0 else {
            return .zero
        }
        let pos = CGFloat(clampedPosition(position))
        switch edge {
        case .top:
            let travel = max(0, container.width - barSize.width)
            let y: CGFloat = pinned ? 0 : min(FullScreenToolbarReveal.toolbarTop, max(0, container.height - barSize.height))
            return CGPoint(x: pos * travel, y: y)
        case .bottom:
            let travel = max(0, container.width - barSize.width)
            let inset: CGFloat = pinned ? 0 : floatingInset
            let y = max(0, container.height - barSize.height - inset)
            return CGPoint(x: pos * travel, y: y)
        case .leading:
            let travel = max(0, container.height - barSize.height)
            let inset: CGFloat = pinned ? 0 : floatingInset
            let x = min(inset, max(0, container.width - barSize.width))
            return CGPoint(x: x, y: pos * travel)
        case .trailing:
            let travel = max(0, container.height - barSize.height)
            let inset: CGFloat = pinned ? 0 : floatingInset
            let x = max(0, container.width - barSize.width - inset)
            return CGPoint(x: x, y: pos * travel)
        }
    }

    /// Picks the screen edge to snap to for a drag pointer location inside `container`.
    /// Uses mild hysteresis toward `currentEdge` to avoid flickering along 45-degree diagonals
    /// unless the pointer is explicitly within `directEdgeZone` of a closer edge.
    public static func snapEdge(
        for pointer: CGPoint,
        in container: CGSize,
        currentEdge: FullScreenToolbarEdge
    ) -> FullScreenToolbarEdge {
        guard pointer.x.isFinite, pointer.y.isFinite,
              container.width.isFinite, container.height.isFinite,
              container.width > 0, container.height > 0 else {
            return currentEdge
        }
        let x = min(max(pointer.x, 0), container.width)
        let y = min(max(pointer.y, 0), container.height)
        let distances: [(FullScreenToolbarEdge, CGFloat)] = [
            (.top, y),
            (.bottom, container.height - y),
            (.leading, x),
            (.trailing, container.width - x)
        ]
        guard let best = distances.min(by: { $0.1 < $1.1 }) else { return currentEdge }
        if best.0 == currentEdge { return currentEdge }
        let currentDistance = distances.first(where: { $0.0 == currentEdge })?.1 ?? .greatestFiniteMagnitude
        if best.1 <= directEdgeZone || best.1 + snapHysteresis < currentDistance {
            return best.0
        }
        return currentEdge
    }

    /// Computes live `(edge, position)` while dragging the toolbar handle across the container.
    /// Moving along `startEdge` tracks the exact drag delta without jumping; crossing to a new edge
    /// smoothly centers the bar around the pointer along that new edge.
    public static func dragPlacement(
        pointer: CGPoint,
        translation: CGSize,
        in container: CGSize,
        startEdge: FullScreenToolbarEdge,
        startPosition: Double,
        activeEdge: FullScreenToolbarEdge,
        barSizeForTarget: (FullScreenToolbarEdge) -> CGSize
    ) -> (edge: FullScreenToolbarEdge, position: Double) {
        let targetEdge = snapEdge(for: pointer, in: container, currentEdge: activeEdge)
        let barSize = barSizeForTarget(targetEdge)
        guard container.width.isFinite, container.height.isFinite,
              barSize.width.isFinite, barSize.height.isFinite,
              container.width > 0, container.height > 0 else {
            return (targetEdge, clampedPosition(startPosition))
        }
        if targetEdge == startEdge {
            let startPos = CGFloat(clampedPosition(startPosition))
            if targetEdge.isHorizontal {
                let travel = max(0, container.width - barSize.width)
                guard travel > 0 else { return (targetEdge, 0.5) }
                let nextX = startPos * travel + (translation.width.isFinite ? translation.width : 0)
                return (targetEdge, clampedPosition(Double(nextX / travel)))
            } else {
                let travel = max(0, container.height - barSize.height)
                guard travel > 0 else { return (targetEdge, 0.5) }
                let nextY = startPos * travel + (translation.height.isFinite ? translation.height : 0)
                return (targetEdge, clampedPosition(Double(nextY / travel)))
            }
        } else {
            if targetEdge.isHorizontal {
                let travel = max(0, container.width - barSize.width)
                guard travel > 0 else { return (targetEdge, 0.5) }
                let desiredX = (pointer.x.isFinite ? pointer.x : container.width / 2) - barSize.width / 2
                return (targetEdge, clampedPosition(Double(desiredX / travel)))
            } else {
                let travel = max(0, container.height - barSize.height)
                guard travel > 0 else { return (targetEdge, 0.5) }
                let desiredY = (pointer.y.isFinite ? pointer.y : container.height / 2) - barSize.height / 2
                return (targetEdge, clampedPosition(Double(desiredY / travel)))
            }
        }
    }
}

/// In full screen the session toolbar stays out of the remote picture when auto-hide is chosen, until
/// the pointer rests at the docked edge. Works from samples of where the pointer is, so it does not
/// depend on any event being delivered.
public struct FullScreenToolbarReveal: Sendable {
    public enum Zone: Sendable, Equatable {
        /// At the docked edge, or just above the top edge where the menu bar or camera housing is.
        case edge
        /// Around the toolbar, and between it and the docked edge.
        case toolbar
        case elsewhere
    }

    /// How long the pointer rests at the edge before the toolbar comes, so that passing by or reaching for
    /// something at the edge of the remote picture does not bring it.
    public static let dwell: TimeInterval = 0.3
    /// How long the toolbar stays once the pointer has left it.
    public static let linger: TimeInterval = 0.8
    /// Distance of the floating top toolbar from the top edge: below the menu bar and title strip macOS shows there.
    public static let toolbarTop: CGFloat = 56
    public static let toolbarHeight: CGFloat = 36
    public static let verticalToolbarKeepDepth: CGFloat = 96

    static let edgeDepth: CGFloat = 3
    /// How far above the picture still counts: the pointer stops in the menu bar when that is shown.
    static let edgeReach: CGFloat = 48
    static let edgeHalfWidth: CGFloat = 180
    static let keepDepth: CGFloat = toolbarTop + toolbarHeight + 18
    static let keepSideKeepDepth: CGFloat = FullScreenToolbarDockLayout.floatingInset + toolbarHeight + 18
    static let keepHalfWidth: CGFloat = 330
    static let keepSideMargin: CGFloat = 18

    public private(set) var revealed = false
    private var restingSince: TimeInterval?
    private var leftAt: TimeInterval?

    public init() {}

    /// Legacy top-edge helper (`x` and `fromTop` in points from top-left corner).
    public static func zone(x: CGFloat, fromTop: CGFloat, containerWidth: CGFloat, toolbarWidth: CGFloat = 0) -> Zone {
        guard x.isFinite, fromTop.isFinite, containerWidth.isFinite, containerWidth > 0, fromTop >= -edgeReach else { return .elsewhere }
        let offset = abs(x - containerWidth / 2)
        if fromTop <= edgeDepth, offset <= edgeHalfWidth { return .edge }
        let keepHalfWidth = toolbarWidth.isFinite ? max(Self.keepHalfWidth, toolbarWidth / 2 + keepSideMargin) : Self.keepHalfWidth
        if fromTop <= keepDepth, offset <= keepHalfWidth { return .toolbar }
        return .elsewhere
    }

    /// Generalized 4-edge reveal zone check for auto-hide mode on any docked edge.
    public static func zone(
        point: CGPoint,
        containerSize: CGSize,
        edge: FullScreenToolbarEdge,
        toolbarLength: CGFloat = 0,
        position: Double = 0.5
    ) -> Zone {
        guard point.x.isFinite, point.y.isFinite,
              containerSize.width.isFinite, containerSize.height.isFinite,
              containerSize.width > 0, containerSize.height > 0 else {
            return .elsewhere
        }
        let pos = CGFloat(FullScreenToolbarDockLayout.clampedPosition(position))
        let length = toolbarLength.isFinite && toolbarLength > 0 ? toolbarLength : 0
        switch edge {
        case .top:
            guard point.y >= -edgeReach else { return .elsewhere }
            let centerX = length > 0 ? pos * max(0, containerSize.width - length) + length / 2 : containerSize.width / 2
            let offset = abs(point.x - centerX)
            if point.y <= edgeDepth, offset <= edgeHalfWidth { return .edge }
            let keepHalf = max(Self.keepHalfWidth, length / 2 + keepSideMargin)
            return (point.y <= keepDepth && offset <= keepHalf) ? .toolbar : .elsewhere
        case .bottom:
            let fromBottom = containerSize.height - point.y
            guard fromBottom >= -edgeReach else { return .elsewhere }
            let centerX = length > 0 ? pos * max(0, containerSize.width - length) + length / 2 : containerSize.width / 2
            let offset = abs(point.x - centerX)
            if fromBottom <= edgeDepth, offset <= edgeHalfWidth { return .edge }
            let keepHalf = max(Self.keepHalfWidth, length / 2 + keepSideMargin)
            return (fromBottom <= keepSideKeepDepth && offset <= keepHalf) ? .toolbar : .elsewhere
        case .leading:
            guard point.x >= -edgeReach else { return .elsewhere }
            let centerY = length > 0 ? pos * max(0, containerSize.height - length) + length / 2 : containerSize.height / 2
            let offset = abs(point.y - centerY)
            if point.x <= edgeDepth, offset <= edgeHalfWidth { return .edge }
            let keepHalf = max(Self.edgeHalfWidth, length / 2 + keepSideMargin)
            return (point.x <= verticalToolbarKeepDepth && offset <= keepHalf) ? .toolbar : .elsewhere
        case .trailing:
            let fromRight = containerSize.width - point.x
            guard fromRight >= -edgeReach else { return .elsewhere }
            let centerY = length > 0 ? pos * max(0, containerSize.height - length) + length / 2 : containerSize.height / 2
            let offset = abs(point.y - centerY)
            if fromRight <= edgeDepth, offset <= edgeHalfWidth { return .edge }
            let keepHalf = max(Self.edgeHalfWidth, length / 2 + keepSideMargin)
            return (fromRight <= verticalToolbarKeepDepth && offset <= keepHalf) ? .toolbar : .elsewhere
        }
    }

    /// One sample of the pointer; returns whether `revealed` changed. A pressed button never brings the
    /// toolbar: something is being dragged to the edge.
    @discardableResult
    public mutating func sample(_ zone: Zone, buttonPressed: Bool, now: TimeInterval) -> Bool {
        guard now.isFinite else { return false }
        if revealed {
            guard zone == .elsewhere else { leftAt = nil; return false }
            guard let leftAt else { self.leftAt = now; return false }
            return now - leftAt >= Self.linger ? hide() : false
        }
        guard zone == .edge, !buttonPressed else { restingSince = nil; return false }
        guard let restingSince else { self.restingSince = now; return false }
        guard now - restingSince >= Self.dwell else { return false }
        revealed = true; self.restingSince = nil
        return true
    }

    /// Full screen ended or the toolbar was turned off; returns whether `revealed` changed.
    @discardableResult
    public mutating func hide() -> Bool {
        let changed = revealed
        revealed = false; restingSince = nil; leftAt = nil
        return changed
    }
}
