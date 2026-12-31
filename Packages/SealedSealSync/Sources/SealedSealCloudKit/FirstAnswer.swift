import Synchronization

/// The first answer to a request of CloudKit. Nothing promises that a cancelled operation, or one that was running while
/// the app was suspended, still calls its blocks, and whoever waits for it without an end would block the sync until the
/// app is started again.
final class FirstAnswer<Value: Sendable>: Sendable {
    typealias Finish = @Sendable (Result<Value, any Error>) -> Void

    private struct State {
        var continuation: CheckedContinuation<Value, any Error>?
        var cancel: (@Sendable () -> Void)?
        var isCancelled = false
        var hasEnded = false
    }

    private let state = Mutex(State())
    private let discard: @Sendable (Value) -> Void

    private init(discard: @escaping @Sendable (Value) -> Void) { self.discard = discard }

    /// `start` begins the request and returns what cancels it. A cancelled request gets `grace` to answer; the server may
    /// have done its work already. `discard` gets a value that came too late.
    static func wait(
        grace: Duration = .seconds(10), discard: @escaping @Sendable (Value) -> Void = { _ in },
        _ start: (@escaping Finish) -> @Sendable () -> Void
    ) async throws -> Value {
        let answer = FirstAnswer(discard: discard)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let isCancelled = answer.state.withLock {
                    if !$0.isCancelled { $0.continuation = continuation }
                    return $0.isCancelled
                }
                if isCancelled { return continuation.resume(throwing: CancellationError()) }
                let cancel = start { answer.finish($0) }
                let isLate = answer.state.withLock {
                    $0.cancel = cancel
                    return $0.isCancelled
                }
                if isLate { cancel() }
            }
        } onCancel: {
            let cancel = answer.state.withLock {
                $0.isCancelled = true
                return $0.cancel
            }
            cancel?()
            Task {
                try? await Task.sleep(for: grace)
                answer.finish(.failure(CancellationError()))
            }
        }
    }

    private func finish(_ result: Result<Value, any Error>) {
        let (continuation, isLate) = state.withLock { state in
            defer { (state.continuation, state.cancel, state.hasEnded) = (nil, nil, true) }
            return (state.continuation, state.hasEnded)
        }
        if let continuation {
            continuation.resume(with: result)
        } else if isLate, case .success(let value) = result {
            discard(value)
        }
    }
}
