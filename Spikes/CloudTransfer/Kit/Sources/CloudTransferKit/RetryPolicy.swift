import Foundation
import Synchronization

/// How often something had to be repeated, by the reason.
public struct RetryCount: Codable, Equatable, Sendable {
    public internal(set) var network = 0
    public internal(set) var throttled = 0
    public internal(set) var other = 0

    var text: String { "\(network)/\(throttled)/\(other)" }
}

/// Counts retries of operations that run at the same time.
final class RetryCounter: Sendable {
    private let count: Mutex<RetryCount>
    var value: RetryCount { count.withLock { $0 } }

    init(_ start: RetryCount = RetryCount()) { count = Mutex(start) }

    func add(_ error: StoreError) {
        count.withLock {
            switch error {
            case .network: $0.network += 1
            case .throttled: $0.throttled += 1
            default: $0.other += 1
            }
        }
    }
}

public struct RetryPolicy: Sendable {
    /// Applies to `temporary` and `damaged`. Waiting for the network or for a throttled server is not limited.
    public var maxAttempts = 5
    public var firstDelay: TimeInterval = 1
    /// Short, so that a transfer continues soon after the connection returns. The server may ask for more.
    public var maxDelay: TimeInterval = 15
    public var sleep: @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }

    public init() {}

    func run<Value: Sendable>(
        onRetry: @Sendable (StoreError, TimeInterval) -> Void,
        _ operation: @Sendable () async throws -> Value
    ) async throws -> Value {
        var failures = 0
        var countedFailures = 0
        while true {
            try Task.checkCancellation()
            do {
                return try await operation()
            } catch let error as StoreError {
                var delay = min(maxDelay, firstDelay * pow(2, Double(failures)))
                switch error {
                case .network: break
                case .throttled(let after, _): delay = max(delay, after ?? 0)
                case .temporary, .damaged:
                    countedFailures += 1
                    if countedFailures >= maxAttempts { throw error }
                case .storageFull, .missing, .permanent: throw error
                }
                failures += 1
                onRetry(error, delay)
                try await sleep(delay)
            }
        }
    }
}
