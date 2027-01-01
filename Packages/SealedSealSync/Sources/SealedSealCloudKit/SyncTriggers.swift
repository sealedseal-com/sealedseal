import CloudKit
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

    /// Runs as long as the sources do. `activations` tells that the app became active, `network` which
    /// connection there is, `accounts` that the iCloud account may have changed.
    public func run(
        activations: AsyncStream<Void>, network: AsyncStream<NetworkKind>,
        accounts: AsyncStream<Void> = AsyncStream { $0.finish() }
    ) async {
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
                // The requests that wait for the account are repeated, and a cycle checks whose it is.
                for await _ in accounts { await target.networkReturned() }
            }
            group.addTask {
                var last = NetworkKind.wifi
                for await kind in network {
                    await target.networkChanged(to: kind)
                    if kind != .offline, last == .offline { await target.networkReturned() }
                    last = kind
                }
            }
        }
    }

    /// What the system answered to the request for notifications.
    public func registered(_ isRegistered: Bool) async { await target.setRegistered(isRegistered) }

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

    public static func accounts() -> AsyncStream<Void> { activations(.CKAccountChanged) }

    public static func network() -> AsyncStream<NetworkKind> {
        let (stream, continuation) = AsyncStream<NetworkKind>.makeStream()
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { path in
            continuation.yield(
                kind(
                    isOnline: path.status == .satisfied, uses: path.usesInterfaceType,
                    has: path.availableInterfaces.map(\.type)))
        }
        continuation.onTermination = { _ in monitor.cancel() }
        monitor.start(queue: DispatchQueue(label: "com.sealedseal.network"))
        return stream
    }

    /// `has` are the available interfaces. A VPN may use one of its own, and then they tell what is under it.
    static func kind(
        isOnline: Bool, uses: (NWInterface.InterfaceType) -> Bool, has: [NWInterface.InterfaceType]
    ) -> NetworkKind {
        guard isOnline else { return .offline }
        if uses(.wifi) || uses(.wiredEthernet) { return .wifi }
        if uses(.cellular) { return .cellular }
        return has.contains(.cellular) && !has.contains(.wifi) && !has.contains(.wiredEthernet) ? .cellular : .wifi
    }
}
