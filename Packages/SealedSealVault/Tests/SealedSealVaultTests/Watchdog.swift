import Foundation
import Synchronization
import Testing

/// Ends the test process and names the tests still running when one of them takes too long.
///
/// `.timeLimit` alone is not enough: it needs a free thread of the cooperative pool. When tests hold all of them, it never
/// fires, and the whole CI job runs into its own limit without a word about the test. This one has a thread of its own.
struct Watchdog: SuiteTrait, TestTrait, TestScoping {
    private static let running = Mutex<[UUID: String]>([:])

    /// More than `.timeLimit` of the suites, which reports a test that merely waits and lets the others finish.
    var limit = DispatchTimeInterval.seconds(360)

    var isRecursive: Bool { true }

    func provideScope(
        for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void
    ) async throws {
        let id = UUID()
        Self.running.withLock { $0[id] = "\(test.id)" }
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "Watchdog"))
        timer.setEventHandler {
            let names = Self.running.withLock { $0.values.sorted() }
            let message =
                "error: Watchdog: a test takes too long. Still running:\n" + names.joined(separator: "\n") + "\n"
            FileHandle.standardError.write(Data(message.utf8))
            _exit(1)
        }
        timer.schedule(deadline: .now() + limit)
        timer.activate()
        defer {
            timer.cancel()
            Self.running.withLock { $0[id] = nil }
        }
        try await function()
    }
}

extension Trait where Self == Watchdog {
    static var watchdog: Self { Watchdog() }
}
