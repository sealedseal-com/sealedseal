import SealedSealSync

/// Tells the sync whether the user can see the app. While they can, changes of other devices are looked for every few
/// seconds; when they leave, the changes made here are sent first.
@MainActor
public final class Visibility {
    private let changes = AsyncStream<(isVisible: Bool, end: @MainActor () -> Void)>.makeStream()
    private var last: Bool?

    public init(target: any SyncTarget) {
        let changes = changes.stream
        Task {
            for await (isVisible, end) in changes {
                await target.setVisible(isVisible)
                // Not awaited here: a request that stands must not hold back the return of the user.
                Task {
                    if !isVisible { await target.sendChanges() }
                    end()
                }
            }
        }
    }

    /// `end` is called when nothing more has to be sent.
    public func change(to isVisible: Bool, end: @escaping @MainActor () -> Void = {}) {
        guard isVisible != last else { return end() }
        last = isVisible
        changes.continuation.yield((isVisible, end))
    }
}

#if os(iOS)
import UIKit

extension Visibility {
    /// Until the app ends. To be called once.
    public func followApp() {
        observe(UIApplication.didBecomeActiveNotification) { $0.change(to: true) }
        observe(UIApplication.didEnterBackgroundNotification) { $0.leave() }
    }

    private func observe(_ name: Notification.Name, _ action: @escaping @MainActor (Visibility) -> Void) {
        NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [self] _ in
            MainActor.assumeIsolated { action(self) }
        }
    }

    /// The system would suspend the app within seconds.
    private func leave() {
        var id = UIBackgroundTaskIdentifier.invalid
        let end: @MainActor () -> Void = {
            guard id != .invalid else { return }
            UIApplication.shared.endBackgroundTask(id)
            id = .invalid
        }
        id = UIApplication.shared.beginBackgroundTask(withName: "Sending changes") { MainActor.assumeIsolated(end) }
        change(to: false, end: end)
    }
}
#elseif os(macOS)
import AppKit

extension Visibility {
    /// Until the app ends. To be called once. A window on another screen or next to another app counts too.
    public func followApp() {
        let name = NSApplication.didChangeOcclusionStateNotification
        NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [self] _ in
            MainActor.assumeIsolated { change(to: NSApplication.shared.occlusionState.contains(.visible)) }
        }
    }
}
#endif
