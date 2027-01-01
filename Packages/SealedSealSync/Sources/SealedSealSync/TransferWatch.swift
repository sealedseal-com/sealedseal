import Foundation
import SealedSealCore
import SealedSealStorage
import Synchronization

/// Gives up requests that would otherwise be waited for forever, for example because the app was suspended meanwhile.
///
/// The time is counted in short steps, so a suspension of the app counts as one step at most and not as hours without
/// progress.
struct Watchdog: Sendable {
    static let step = 5.0
    private enum Event<Value: Sendable>: Sendable {
        case answer(Result<Value, any Error>)
        case stuck, end
    }

    let sleep: @Sendable (Double) async throws -> Void

    /// Asks `isStuck` after each step. An operation that is stuck is cancelled and `CloudError.stalled` thrown, unless its
    /// answer came after all.
    func run<Value: Sendable>(
        _ operation: @escaping @Sendable () async throws -> Value, isStuck: @escaping @Sendable () -> Bool
    ) async throws -> Value {
        // Handed over as the result of the child task and not through a shared variable, which the compiler of Xcode 26.6
        // does not let a child task capture.
        let (answer, wasStuck) = await withTaskGroup(of: Event<Value>.self) { group in
            group.addTask {
                do { return .answer(.success(try await operation())) } catch { return .answer(.failure(error)) }
            }
            group.addTask { [sleep] in
                while (try? await sleep(Self.step)) != nil, !Task.isCancelled { if isStuck() { return .stuck } }
                return .end
            }
            var answer = Result<Value, any Error>.failure(CancellationError())
            var wasStuck = false
            for await event in group {
                switch event {
                case .answer(let result): answer = result
                case .stuck: wasStuck = true
                case .end: break
                }
                group.cancelAll()
            }
            return (answer, wasStuck)
        }
        do { return try answer.get() } catch is CancellationError where wasStuck {
            try Task.checkCancellation()
            throw CloudError.stalled
        }
    }

    /// The same for an operation without progress, which has this many seconds.
    func run<Value: Sendable>(
        _ operation: @escaping @Sendable () async throws -> Value, limit: @escaping @Sendable () -> Double
    ) async throws -> Value {
        let waited = Mutex(0.0)
        return try await run(operation) {
            waited.withLock {
                $0 += Watchdog.step
                return $0 >= limit()
            }
        }
    }
}

/// How long a request may stand. Doubles whenever that was not enough, so that a line too slow for the first limit gets
/// through in the end.
final class Patience: Sendable {
    private static let maximum = 3600.0
    private let seconds: Mutex<Double>

    init(_ seconds: Double) { self.seconds = Mutex(seconds) }

    var limit: Double { seconds.withLock { $0 } }
    func grow() { seconds.withLock { $0 = min($0 * 2, max($0, Self.maximum)) } }
}

/// Whether one attempt to transfer a chunk still moves.
private final class ChunkWatch: Sendable {
    private struct State {
        var best = 0.0
        var hasMoved = false
        /// Seconds without progress of this chunk, and of all chunks in the same direction.
        var idle = 0.0
        var quiet = 0.0
        var moves: Int
        var returns: Int
        var hasReturned = false
    }

    private let direction: TransferDirection
    private let id: FileID
    private let publisher: StatePublisher
    private let now: @Sendable () -> Date
    private let state: Mutex<State>

    init(
        _ direction: TransferDirection, _ id: FileID, _ publisher: StatePublisher, now: @escaping @Sendable () -> Date
    ) {
        (self.direction, self.id, self.publisher, self.now) = (direction, id, publisher, now)
        state = Mutex(State(moves: publisher.moves(direction), returns: publisher.returns))
    }

    func progress(_ part: Double) {
        let isNew = state.withLock {
            guard part > $0.best else { return false }
            ($0.best, $0.hasMoved) = (part, true)
            return true
        }
        if isNew { moved() }
    }

    func moved() { publisher.moved(direction, id, at: now()) }

    /// To be called after each step. While other chunks move, this one may only be waiting for its turn, so it gets five
    /// times longer. After a return to the app nothing waits longer than until the user would notice.
    func isStuck(limit: Double) -> Bool {
        let (moves, returns) = (publisher.moves(direction), publisher.returns)
        let (idle, quiet, hasReturned) = state.withLock {
            if $0.returns != returns { ($0.returns, $0.hasReturned, $0.idle, $0.quiet) = (returns, true, 0, 0) }
            $0.idle = $0.hasMoved ? 0 : $0.idle + Watchdog.step
            $0.quiet = $0.moves != moves ? 0 : $0.quiet + Watchdog.step
            ($0.hasMoved, $0.moves) = (false, moves)
            return ($0.idle, $0.quiet, $0.hasReturned)
        }
        publisher.checkMotion(direction, quiet: quiet, at: now())
        let limit = hasReturned ? min(limit, StatePublisher.motionLimit) : limit
        return quiet >= limit || idle >= 5 * limit
    }
}

extension SyncEngine {
    /// Repeats the request while waiting can help, and shows why it waits. One without an answer is given up.
    func request<Value: Sendable>(_ operation: @escaping @Sendable () async throws -> Value) async throws -> Value {
        var limit = configuration.answerLimit
        if SyncLane.hasCatalog { limit = min(limit, configuration.catalogAnswerLimit) }
        let (watchdog, patience) = (Watchdog(sleep: sleep), Patience(limit))
        return try await repeated(patience) {
            try await watchdog.run(operation, limit: { patience.limit })
        }
    }

    /// The same for a chunk of the file, which may take any time while it moves. `operation` gets where to report the
    /// finished part. `onStall` is called when an attempt was given up.
    func transfer<Value: Sendable>(
        _ direction: TransferDirection, of id: FileID, onStall: @Sendable () async -> Void = {},
        _ operation: @escaping @Sendable (@escaping @Sendable (Double) -> Void) async throws -> Value
    ) async throws -> Value {
        let (watchdog, patience) = (Watchdog(sleep: sleep), Patience(configuration.stallLimit))
        let (publisher, now) = (publisher, now)
        return try await repeated(patience) {
            let watch = ChunkWatch(direction, id, publisher, now: now)
            publisher.chunkBegins(direction, id)
            defer { publisher.chunkEnds(direction, id) }
            do {
                let value = try await watchdog.run {
                    try await operation { watch.progress($0) }
                } isStuck: {
                    watch.isStuck(limit: patience.limit)
                }
                watch.moved()
                return value
            } catch CloudError.stalled {
                await onStall()
                throw CloudError.stalled
            }
        }
    }

    func repeated<Value: Sendable>(
        _ patience: Patience, _ attempt: @Sendable () async throws -> Value
    ) async throws -> Value {
        let (publisher, now, key) = (publisher, now, UUID())
        let waited = Mutex(0.0)
        let isUnavailable = Mutex(false)
        defer { publisher.endWaiting(key) }
        return try await retry.run(
            onWait: { error, delay in
                if error == .stalled { patience.grow() }
                if error == .accountUnavailable { isUnavailable.withLock { $0 = true } }
                let seconds = waited.withLock {
                    $0 += delay
                    return $0
                }
                publisher.setWaiting(key, because: error, for: seconds, until: now().addingTimeInterval(delay))
            },
            {
                publisher.waitEnded(key)
                // Until the account is ready nothing else may be asked.
                if isUnavailable.withLock({ $0 }), try await self.isAccountLost() { throw CloudError.notSignedIn }
                isUnavailable.withLock { $0 = false }
                do { return try await attempt() } catch CloudError.notSignedIn {
                    // One refused request does not mean that the account is gone.
                    if try await self.isAccountLost() { throw CloudError.notSignedIn }
                    throw CloudError.accountUnavailable
                }
            })
    }

    /// Nobody is signed in, or somebody else is. Throws when it cannot be found out now.
    private func isAccountLost() async throws -> Bool {
        let (cloud, limit) = (cloud, configuration.catalogAnswerLimit)
        do {
            let account = try await Watchdog(sleep: sleep).run({ try await cloud.accountID() }, limit: { limit })
            guard let known = try await store.account() else { return false }
            return account != known
        } catch CloudError.notSignedIn {
            return true
        }
    }
}
