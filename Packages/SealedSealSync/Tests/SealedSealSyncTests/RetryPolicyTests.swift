import Foundation
import SealedSealSync
import Synchronization
import Testing

/// Fails with the prepared errors one by one, then succeeds. Also writes down the waits.
private final class Script: Sendable {
    private struct State {
        var errors: [any Error]
        var calls = 0
        var waits: [Double] = []
    }

    private let state: Mutex<State>

    init(_ errors: [any Error]) { state = Mutex(State(errors: errors)) }

    var calls: Int { state.withLock { $0.calls } }
    var waits: [Double] { state.withLock { $0.waits } }

    func call() throws -> String {
        let error = state.withLock {
            $0.calls += 1
            return $0.errors.isEmpty ? nil : $0.errors.removeFirst()
        }
        if let error { throw error }
        return "done"
    }

    func wait(_ seconds: Double) { state.withLock { $0.waits.append(seconds) } }
}

struct RetryPolicyTests {
    @Test func waitingGrowsAndRespectsServer() async throws {
        let offline = Script(Array(repeating: CloudError.offline, count: 6))
        let result = try await RetryPolicy(sleep: { offline.wait($0) }).run { try offline.call() }
        #expect(result == "done")
        #expect(offline.waits == [1, 2, 4, 8, 15, 15])

        let busy = Script([
            CloudError.throttled(after: 40), CloudError.throttled(after: nil), CloudError.throttled(after: 1),
        ])
        _ = try await RetryPolicy(sleep: { busy.wait($0) }).run { try busy.call() }
        #expect(busy.waits == [40, 2, 4])
    }

    @Test func waitingForNetworkHasNoLimit() async throws {
        let script = Script(Array(repeating: CloudError.offline, count: 2_000))
        _ = try await RetryPolicy(sleep: { script.wait($0) }).run { try script.call() }
        #expect(script.calls == 2_001)
        #expect(script.waits.last == 15)
    }

    @Test func unclearErrorEndsAfterFiveAttempts() async throws {
        let script = Script(Array(repeating: CloudError.other(code: 1), count: 10))
        await #expect(throws: CloudError.other(code: 1)) {
            try await RetryPolicy(sleep: { script.wait($0) }).run { try script.call() }
        }
        #expect(script.calls == 5)
        #expect(script.waits == [1, 2, 4, 8])
    }

    @Test(arguments: [
        CloudError.storageFull, .tooLarge, .notSignedIn, .tokenExpired, .zoneMissing, .zoneDeletedByUser, .notFound,
        .conflict(CloudRecord(name: "a", sealed: Data([1]))),
    ])
    func errorThatNeedsDecisionIsNotRepeated(_ error: CloudError) async throws {
        let script = Script([error])
        await #expect(throws: error) {
            try await RetryPolicy(sleep: { script.wait($0) }).run { try script.call() }
        }
        #expect(script.calls == 1)
    }

    @Test func otherErrorIsNotRepeated() async throws {
        struct Unrelated: Error {}
        let script = Script([Unrelated()])
        await #expect(throws: Unrelated.self) {
            try await RetryPolicy(sleep: { script.wait($0) }).run { try script.call() }
        }
        #expect(script.calls == 1)
    }

    @Test(.timeLimit(.minutes(1))) func waitingEndsWhenNetworkReturns() async throws {
        let network = NetworkReturn()
        let script = Script(Array(repeating: CloudError.offline, count: 6))
        // The first four waits pass at once, the fifth (15 s) only ends with the signal, then waiting starts from 1 s.
        let policy = RetryPolicy(network: network) { seconds in
            script.wait(seconds)
            guard seconds == 15 else { return }
            network.signal()
            try await Task.sleep(for: .seconds(3600))
        }
        _ = try await policy.run { try script.call() }
        #expect(script.waits == [1, 2, 4, 8, 15, 1])
    }

    @Test(.timeLimit(.minutes(1))) func networkReturningDuringAttemptIsNotMissed() async throws {
        let network = NetworkReturn()
        let script = Script([CloudError.offline])
        let policy = RetryPolicy(network: network) { _ in try await Task.sleep(for: .seconds(3600)) }
        _ = try await policy.run {
            if script.calls == 0 { network.signal() }
            return try script.call()
        }
        #expect(script.calls == 2)
    }

    @Test(.timeLimit(.minutes(1))) func networkReturnDoesNotShortenWaitForServer() async throws {
        let network = NetworkReturn()
        let script = Script([CloudError.throttled(after: 40)])
        let policy = RetryPolicy(network: network) { seconds in
            network.signal()
            // A wait that was given up would be cancelled here.
            try await Task.sleep(for: .milliseconds(50))
            script.wait(seconds)
        }
        _ = try await policy.run { try script.call() }
        #expect(script.waits == [40])
    }

    @Test(.timeLimit(.minutes(1))) func cancellationEndsWaiting() async throws {
        let (waiting, started) = AsyncStream<Void>.makeStream()
        let policy = RetryPolicy { _ in
            started.yield()
            try await Task.sleep(for: .seconds(3600))
        }
        let task = Task { try await policy.run { throw CloudError.offline } }
        for await _ in waiting { break }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
