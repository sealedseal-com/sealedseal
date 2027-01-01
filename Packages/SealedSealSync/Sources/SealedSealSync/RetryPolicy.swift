import Foundation
import Synchronization

/// Repeats a request to iCloud while waiting can help. Everything that needs a decision is thrown at once.
public struct RetryPolicy: Sendable {
    /// For errors with an unclear reason. Waiting for the network, for a busy server or for a request
    /// that stood still has no limit.
    public var maxAttempts = 5
    /// Doubles after each failure up to `maxDelay`, in seconds.
    public var firstDelay = 1.0
    /// Short, so that a transfer continues soon after the connection returns. The server may ask for more.
    public var maxDelay = 15.0
    private let network: NetworkReturn
    private let sleep: @Sendable (Double) async throws -> Void

    /// `sleep` can be replaced in tests; it must end when its task is cancelled.
    public init(
        network: NetworkReturn = NetworkReturn(),
        sleep: (@Sendable (Double) async throws -> Void)? = nil
    ) {
        self.network = network
        self.sleep = sleep ?? { try await Task.sleep(for: .seconds($0)) }
    }

    /// Ends all waits for the network, because the user needs it now.
    func tryNow() { network.signal() }

    /// `onWait` gets the reason and the length of each wait, so that the state can be shown.
    public func run<Value: Sendable>(
        onWait: @Sendable (CloudError, Double) -> Void = { _, _ in },
        _ operation: @Sendable () async throws -> Value
    ) async throws -> Value {
        var failures = 0
        var unclearFailures = 0
        while true {
            try Task.checkCancellation()
            let returnsBefore = network.count
            do {
                return try await operation()
            } catch let error as CloudError {
                var delay = min(maxDelay, firstDelay * pow(2, Double(failures)))
                failures += 1
                switch error {
                case .offline, .stalled, .accountUnavailable:
                    onWait(error, delay)
                    // From the first delay again: the network was back, so this is a new failure.
                    if try await waitForNetwork(atMost: delay, returnsBefore: returnsBefore) { failures = 0 }
                    continue
                case .throttled(let after):
                    delay = max(delay, after ?? 0)
                case .other:
                    unclearFailures += 1
                    if unclearFailures >= maxAttempts { throw error }
                case .storageFull, .tooLarge, .notSignedIn, .tokenExpired, .zoneMissing, .zoneDeletedByUser, .conflict,
                    .notFound:
                    throw error
                }
                onWait(error, delay)
                try await sleep(delay)
            }
        }
    }

    /// Returns whether the network returned, also when it did so before the wait began.
    private func waitForNetwork(atMost delay: Double, returnsBefore: Int) async throws -> Bool {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await sleep(delay) }
            group.addTask { await network.wait(whileCountIs: returnsBefore) }
            try await group.next()
            group.cancelAll()
        }
        return network.count != returnsBefore
    }
}

/// Tells the waiting requests that the device is online again.
public final class NetworkReturn: Sendable {
    private struct State {
        var count = 0
        var waiting: [UUID: AsyncStream<Void>.Continuation] = [:]
    }

    private let state = Mutex(State())

    public init() {}

    /// Ends all waits for the network.
    public func signal() {
        let waiting = state.withLock { state in
            state.count += 1
            let waiting = Array(state.waiting.values)
            state.waiting = [:]
            return waiting
        }
        for continuation in waiting { continuation.finish() }
    }

    /// How many times the network returned.
    var count: Int { state.withLock { $0.count } }

    /// Ends with the next signal or when the task is cancelled; at once if the count has already changed.
    func wait(whileCountIs count: Int) async {
        let id = UUID()
        let (signals, continuation) = AsyncStream<Void>.makeStream()
        let isWaiting = state.withLock {
            guard $0.count == count else { return false }
            $0.waiting[id] = continuation
            return true
        }
        guard isWaiting else { return }
        for await _ in signals {}
        state.withLock { $0.waiting[id] = nil }
    }
}
