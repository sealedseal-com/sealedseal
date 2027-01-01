import Foundation
import Synchronization

/// The permission to read a file in place, separated for the tests.
public struct ScopedAccess: Sendable {
    let start: @Sendable (URL) -> Bool
    let stop: @Sendable (URL) -> Void

    public init(
        start: @escaping @Sendable (URL) -> Bool = { $0.startAccessingSecurityScopedResource() },
        stop: @escaping @Sendable (URL) -> Void = { $0.stopAccessingSecurityScopedResource() }
    ) {
        (self.start, self.stop) = (start, stop)
    }
}

/// Connects the callback of the system, during which the file exists, with a task that reads it.
public final class FileDelivery: Sendable {
    private enum Phase {
        case new
        case waiting(CheckedContinuation<Void, any Error>)
        case reading(Task<Void, any Error>)
        case ended
    }

    private struct State {
        var phase = Phase.new
        var loading: Progress?
        var observation: NSKeyValueObservation?
    }

    private let access: ScopedAccess
    private let body: @Sendable (URL) async throws -> Void
    private let state = Mutex(State())

    public init(access: ScopedAccess = ScopedAccess(), _ body: @escaping @Sendable (URL) async throws -> Void) {
        self.access = access
        self.body = body
    }

    /// Asks for the file with `load` and returns when `body` has ended. `load` gives the answer to `deliver`.
    ///
    /// A cancellation ends the waiting for the file at once. When `body` already runs, it is cancelled and awaited.
    /// `progress` gets the delivered part from 0 to 1, `nil` when it is not known, on any thread.
    public func run(
        progress: @escaping @Sendable (Double?) -> Void, load: (FileDelivery) -> Progress
    ) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard begin(continuation) else { return }
                follow(load(self), progress)
            }
        } onCancel: {
            cancel()
        }
    }

    /// `false` when it was cancelled before.
    private func begin(_ continuation: CheckedContinuation<Void, any Error>) -> Bool {
        let isNew = state.withLock {
            guard case .new = $0.phase else { return false }
            $0.phase = .waiting(continuation)
            return true
        }
        if !isNew { continuation.resume(throwing: CancellationError()) }
        return isNew
    }

    private func follow(_ loading: Progress, _ report: @escaping @Sendable (Double?) -> Void) {
        let observation = loading.observe(\.fractionCompleted, options: .initial) { loading, _ in
            report(loading.isIndeterminate ? nil : loading.fractionCompleted)
        }
        let isWaiting = state.withLock {
            guard case .waiting = $0.phase else { return false }
            ($0.loading, $0.observation) = (loading, observation)
            return true
        }
        // It was delivered or cancelled meanwhile; ending a finished loading changes nothing.
        if !isWaiting { observation.invalidate() }
        if isEnded { loading.cancel() }
    }

    private var isEnded: Bool { state.withLock { if case .ended = $0.phase { true } else { false } } }

    /// Called by the system on its own thread. The file may disappear when this returns, so it waits for the reading.
    /// Without a file it ends with `problem`.
    public func deliver(_ url: URL?, problem: any Error) {
        // Before the task exists, because it may start to read at once.
        let scoped = url.flatMap { access.start($0) ? $0 : nil }
        let started = state.withLock { state -> (CheckedContinuation<Void, any Error>, Task<Void, any Error>?)? in
            // After a cancellation nobody wants the file any more.
            guard case .waiting(let continuation) = state.phase else { return nil }
            state.observation?.invalidate()
            state.observation = nil
            guard let url else {
                state.phase = .ended
                return (continuation, nil)
            }
            let reading = Task { [body] in try await body(url) }
            state.phase = .reading(reading)
            return (continuation, reading)
        }
        guard let (continuation, reading) = started else {
            if let scoped { access.stop(scoped) }
            return
        }
        guard let reading else { return continuation.resume(throwing: problem) }
        let end = DispatchSemaphore(value: 0)
        Task {
            _ = await reading.result
            end.signal()
        }
        end.wait()
        if let scoped { access.stop(scoped) }
        state.withLock { $0.phase = .ended }
        // It has ended, so this does not wait.
        Task { continuation.resume(with: await reading.result) }
    }

    /// Ends the waiting for the file with `problem`. Nothing changes when it has been delivered.
    public func stopWaiting(with problem: any Error) {
        let (continuation, loading) = state.withLock { state in
            guard case .waiting(let continuation) = state.phase else {
                return (CheckedContinuation<Void, any Error>?.none, Progress?.none)
            }
            state.observation?.invalidate()
            state.observation = nil
            state.phase = .ended
            return (continuation, state.loading)
        }
        loading?.cancel()
        continuation?.resume(throwing: problem)
    }

    private func cancel() {
        let (continuation, reading, loading) = state.withLock { state in
            defer {
                state.observation?.invalidate()
                state.observation = nil
            }
            switch state.phase {
            case .new:
                state.phase = .ended
                return (CheckedContinuation<Void, any Error>?.none, Task<Void, any Error>?.none, state.loading)
            case .waiting(let continuation):
                state.phase = .ended
                return (continuation, nil, state.loading)
            case .reading(let reading): return (nil, reading, nil)
            case .ended: return (nil, nil, nil)
            }
        }
        loading?.cancel()
        reading?.cancel()
        continuation?.resume(throwing: CancellationError())
    }
}
