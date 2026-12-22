import Foundation

// Both input streams keep one pending event and one deadline. Later arrivals
// cannot postpone that deadline, and a late timer never spends missed slots.
private struct InputPacingBuffer: Sendable {
    static let defaultInterval: TimeInterval = 1.0 / 60
    static let maximumInterval: TimeInterval = 1.0 / 30

    static func interval(forFramesPerSecond fps: Int) -> TimeInterval {
        1.0 / Double(min(120, max(60, fps)))
    }

    private let minimum: TimeInterval
    private(set) var interval = defaultInterval
    var pending: RemoteInput?
    private var lastObservedAt: TimeInterval?
    private var lastSentAt: TimeInterval?
    private var nextDueAt: TimeInterval?

    init(interval: TimeInterval, minimum: TimeInterval) {
        self.minimum = minimum
        setInterval(interval)
    }

    mutating func setInterval(_ value: TimeInterval) {
        guard value.isFinite, value > 0 else { return }
        interval = min(Self.maximumInterval, max(minimum, value))
        if let due = nextDueAt, let lastSentAt {
            nextDueAt = min(due, lastSentAt + interval)
        }
    }

    func validTime(_ now: TimeInterval) -> Bool {
        guard now.isFinite, now >= 0, lastObservedAt.map({ now >= $0 }) ?? true else { return false }
        let next = now + interval
        return next.isFinite && next > now
    }

    func nextDelay(now: TimeInterval) -> TimeInterval? {
        guard pending != nil, validTime(now) else { return nil }
        return max(0, (nextDueAt ?? now) - now)
    }

    mutating func takeDue(now: TimeInterval) -> RemoteInput? {
        guard validTime(now) else { return nil }
        lastObservedAt = now
        guard nextDueAt.map({ now >= $0 }) ?? true else { return nil }
        return emit(at: now)
    }

    private mutating func emit(at now: TimeInterval) -> RemoteInput? {
        guard let pending else { return nil }
        self.pending = nil
        lastSentAt = now
        nextDueAt = now + interval
        return pending
    }

    // Invalid boundary times must also drop pending input, never replay it.
    mutating func flush(now: TimeInterval) -> RemoteInput? {
        guard validTime(now) else { pending = nil; return nil }
        lastObservedAt = now
        return emit(at: now)
    }

    mutating func cancel() {
        pending = nil
        lastObservedAt = nil
        lastSentAt = nil
        nextDueAt = nil
    }

    // A new scroll phase starts immediately, still using the same clock.
    mutating func endPhase(at now: TimeInterval) -> RemoteInput? {
        let previous = pending
        cancel()
        lastObservedAt = now
        return previous
    }
}

// Own this value on one queue and use one monotonic clock for every call. A caller
// schedules takeDue with nextDelay, including after the final mouse event in a burst.
public struct PointerMovePacer: Sendable {
    public static let interval = InputPacingBuffer.defaultInterval
    public static let minimumInterval: TimeInterval = 1.0 / 240
    public static let maximumInterval = InputPacingBuffer.maximumInterval

    public static func interval(forFramesPerSecond framesPerSecond: Int) -> TimeInterval {
        InputPacingBuffer.interval(forFramesPerSecond: framesPerSecond)
    }

    private var buffer: InputPacingBuffer
    public let allowsDrag: Bool
    public var currentInterval: TimeInterval { buffer.interval }
    public var pendingButton: Int? { buffer.pending?.button }

    public init(interval: TimeInterval = Self.interval, allowsDrag: Bool = false) {
        self.allowsDrag = allowsDrag
        buffer = InputPacingBuffer(interval: interval, minimum: Self.minimumInterval)
    }

    public mutating func offer(_ input: RemoteInput, now: TimeInterval) -> RemoteInput? {
        let supported = input.kind == .move || (allowsDrag && input.kind == .drag)
        guard supported, (try? input.validate()) != nil, buffer.validTime(now) else { return nil }
        if let existing = buffer.pending, existing.kind == input.kind,
           existing.relativeMouse == input.relativeMouse,
           (input.kind != .drag || existing.button == input.button) {
            buffer.pending = input.accumulatingPointerDelta(from: existing)
        } else {
            buffer.pending = input
        }
        return buffer.takeDue(now: now)
    }

    public mutating func setInterval(_ value: TimeInterval) { buffer.setInterval(value) }
    public func nextDelay(now: TimeInterval) -> TimeInterval? { buffer.nextDelay(now: now) }
    public mutating func takeDue(now: TimeInterval) -> RemoteInput? { buffer.takeDue(now: now) }
    public mutating func flush(now: TimeInterval) -> RemoteInput? { buffer.flush(now: now) }
    public mutating func cancel() { buffer.cancel() }
}

// Coalesce continuous trackpad/momentum changes while preserving discrete wheel
// ticks, incompatible deltas and phase boundaries in order.
public struct ScrollInputPacer: Sendable {
    public static let interval = InputPacingBuffer.defaultInterval
    public static let minimumInterval: TimeInterval = 1.0 / 120
    public static let maximumInterval = InputPacingBuffer.maximumInterval

    public static func interval(forFramesPerSecond framesPerSecond: Int) -> TimeInterval {
        InputPacingBuffer.interval(forFramesPerSecond: framesPerSecond)
    }

    private var buffer: InputPacingBuffer
    public var currentInterval: TimeInterval { buffer.interval }

    public init(interval: TimeInterval = Self.interval) {
        buffer = InputPacingBuffer(interval: interval, minimum: Self.minimumInterval)
    }

    public mutating func offer(_ input: RemoteInput, now: TimeInterval) -> [RemoteInput] {
        guard input.kind == .scroll, (try? input.validate()) != nil, buffer.validTime(now) else { return [] }
        guard input.isContinuousPhasedScroll else {
            return buffer.endPhase(at: now).map { [$0, input] } ?? [input]
        }
        var emitted: [RemoteInput] = []
        if let existing = buffer.pending, let merged = input.accumulatingScrollDelta(from: existing) {
            buffer.pending = merged
        } else {
            if let existing = buffer.pending { emitted.append(existing) }
            buffer.pending = input
        }
        if let ready = buffer.takeDue(now: now) { emitted.append(ready) }
        return emitted
    }

    public mutating func setInterval(_ value: TimeInterval) { buffer.setInterval(value) }
    public func nextDelay(now: TimeInterval) -> TimeInterval? { buffer.nextDelay(now: now) }
    public mutating func takeDue(now: TimeInterval) -> RemoteInput? { buffer.takeDue(now: now) }
    public mutating func flush(now: TimeInterval) -> RemoteInput? { buffer.flush(now: now) }
    public mutating func cancel() { buffer.cancel() }
}
