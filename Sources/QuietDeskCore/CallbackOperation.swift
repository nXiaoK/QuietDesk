import Foundation

/// Adapts a callback API that does not itself support Swift task cancellation.
/// Cancelling stops the await, not the underlying operation; its late result is discarded.
public enum CallbackOperation {
    public static func run<Value>(_ start: (@escaping @Sendable (Result<Value, Error>) -> Void) -> Void) async throws -> Value {
        let operation = Pending<Value>()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard operation.install(continuation) else { return }
                start { [weak operation] result in operation?.finish(result) }
            }
        } onCancel: {
            operation.finish(.failure(CancellationError()))
        }
        return try operation.value()
    }

    private final class Pending<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Never>?
        private var outcome: Result<Value, Error>?

        func install(_ continuation: CheckedContinuation<Void, Never>) -> Bool {
            let accepted = lock.withLock {
                guard outcome == nil else { return false }
                self.continuation = continuation
                return true
            }
            if !accepted { continuation.resume() }
            return accepted
        }

        func finish(_ result: Result<Value, Error>) {
            let pending = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                guard outcome == nil else { return nil }
                outcome = result
                defer { continuation = nil }
                return continuation
            }
            pending?.resume()
        }

        func value() throws -> Value {
            guard let result = lock.withLock({ outcome }) else { throw CancellationError() }
            return try result.get()
        }
    }
}
