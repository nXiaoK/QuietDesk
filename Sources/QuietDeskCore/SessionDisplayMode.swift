import Foundation

/// Dimensions describe the native mode before display rotation. A nil refresh is unknown.
public struct SessionDisplayMode: Equatable, Codable, Sendable {
    public let id: Int32
    public let width: Int
    public let height: Int
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let refreshMilliHz: Int?

    public init(id: Int32, width: Int, height: Int, pixelWidth: Int, pixelHeight: Int, refreshMilliHz: Int?) {
        self.id = id
        self.width = width
        self.height = height
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.refreshMilliHz = refreshMilliHz
    }

    public var isHiDPI: Bool { pixelWidth > width && pixelHeight > height }
    public var longestEdge: Int { max(pixelWidth, pixelHeight) }

    public static func match(_ modes: [Self], current: Self, edge: Int, fps: Int, fixedLayout: Bool) -> Self? {
        let targetHz = fps * 1000
        let targetEdge = max(edge, 2)
        let aspect = Double(current.width) / Double(current.height)
        let candidates = modes.filter { mode in
            mode.isHiDPI == current.isHiDPI
                && abs(Double(mode.width) / Double(mode.height) / aspect - 1) < 0.01
                && mode.longestEdge >= targetEdge
                && (!fixedLayout || (mode.width == current.width && mode.height == current.height))
                && (mode.refreshMilliHz.map { $0 >= targetHz - 500 } ?? (current.refreshMilliHz == nil))
        }
        return candidates.min {
            (max(0, $0.longestEdge - targetEdge), $0 == current ? 0 : 1, -($0.refreshMilliHz ?? 0), $0.id)
                < (max(0, $1.longestEdge - targetEdge), $1 == current ? 0 : 1, -($1.refreshMilliHz ?? 0), $1.id)
        }
    }
}

/// The caller serializes all operations on the host actor. There is one writer for the desktop.
public struct SessionDisplayLease<State: Equatable> {
    private struct Record {
        let owner: UUID
        let original: State
        let applied: State
        let deadline: TimeInterval
    }

    public enum Outcome: Equatable {
        case applied, restored, unchanged, busy, unavailable, changedLocally, failed
    }

    private var record: Record?
    public init() {}
    public var owner: UUID? { record?.owner }
    public var deadline: TimeInterval? { record?.deadline }

    public mutating func apply(owner: UUID, original: State, target: State, deadline: TimeInterval,
                               read: () -> State?, write: (State) -> Bool) -> Outcome {
        guard record == nil else { return .busy }
        guard let current = read() else { return .unavailable }
        guard current == original else { return .changedLocally }
        guard original != target else { return .unchanged }
        record = Record(owner: owner, original: original, applied: target, deadline: deadline)
        let succeeded = write(target)
        if read() == target {
            if succeeded { return .applied }
            _ = release(owner: owner, read: read, write: write)
            return .failed
        }
        record = nil
        return .failed
    }

    /// Relinquish ownership on detach or any observed topology or mode change, even if it later reappears.
    public mutating func observe(_ state: State?) {
        if let record, state != record.applied { self.record = nil }
    }

    public mutating func release(owner: UUID, read: () -> State?, write: (State) -> Bool) -> Outcome {
        guard let record, record.owner == owner else { return .unchanged }
        guard read() == record.applied else {
            self.record = nil
            return .changedLocally
        }
        let succeeded = write(record.original)
        let current = read()
        if current != record.applied { self.record = nil }
        return succeeded && current == record.original ? .restored : .failed
    }
}


/// Evidence left by an interrupted app-only transaction. Quartz owns reversion on exit.
public struct InterruptedDisplayMode<State: Codable & Equatable>: Codable {
    public enum Status: Equatable {
        case original, targetStillActive, changed, unavailable
    }

    public let original: State
    public let target: State

    public init(original: State, target: State) {
        self.original = original
        self.target = target
    }

    public func status(read: () -> State?) -> Status {
        guard let current = read() else { return .unavailable }
        if current == original { return .original }
        if current == target { return .targetStillActive }
        return .changed
    }
}
