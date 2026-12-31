import Foundation
import Network
import SealedSealSync

/// Starts the sync when something happens outside the vault: at the start of the app, when it becomes active, when the
/// network returns and after a notification from iCloud. The engine itself takes care of local changes and of the regular
/// cycle, which also catches up on a notification that never came.
public final class SyncTriggers: Sendable {
    /// The system gives an app about 30 seconds for a notification.
    static let notificationLimit = 25.0

    private let target: any SyncTarget
    private let sleep: @Sendable (Double) async throws -> Void

    /// `sleep` can be replaced in tests; it must end when its task is cancelled.
    public init(
        target: any SyncTarget,
        sleep: (@Sendable (Double) async throws -> Void)? = nil
    ) {
        self.target = target
        self.sleep = sleep ?? { try await Task.sleep(for: .seconds($0)) }
    }

    /// Runs as long as the sources do. `activations` tells that the app became active, `network` whether there is a
    /// connection.
    public func run(activations: AsyncStream<Void>, network: AsyncStream<Bool>) async {
        let target = target
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await target.synchronize() }
            group.addTask {
                // A cycle that stands must not hold back the next return.
                await withDiscardingTaskGroup { cycles in
                    for await _ in activations {
                        await target.resumeTransfers()
                        cycles.addTask { await target.synchronize() }
                    }
                }
            }
            group.addTask {
                var wasOnline = true
                for await isOnline in network {
                    if isOnline, !wasOnline { await target.networkReturned() }
                    wasOnline = isOnline
                }
            }
        }
    }

    /// Returns whether the cycle ended before the time for the notification did. It goes on in any case.
    public func notificationArrived() async -> Bool {
        let (results, continuation) = AsyncStream<Bool>.makeStream()
        Task { [target] in
            await target.synchronize()
            continuation.yield(true)
        }
        let limit = Task { [sleep] in
            try await sleep(Self.notificationLimit)
            continuation.yield(false)
        }
        defer { limit.cancel() }
        return await results.first { _ in true } ?? false
    }
}

// MARK: - Sources of the system

extension SyncTriggers {
    /// `name` is the notification of the system that the app became active.
    public static func activations(_ name: Notification.Name) -> AsyncStream<Void> {
        // More of them at once need only one cycle.
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let task = Task {
            for await _ in NotificationCenter.default.notifications(named: name) { continuation.yield() }
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }

    public static func network() -> AsyncStream<Bool> {
        let (stream, continuation) = AsyncStream<Bool>.makeStream()
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { continuation.yield($0.status == .satisfied) }
        continuation.onTermination = { _ in monitor.cancel() }
        monitor.start(queue: DispatchQueue(label: "com.sealedseal.network"))
        return stream
    }
}
