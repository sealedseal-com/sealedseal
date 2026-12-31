#if os(iOS)
import BackgroundTasks
import Dispatch

/// A refresh, which is short but comes more often, and a processing task, which has minutes, usually on a charger.
@MainActor
public final class PhoneWakeRequests: WakeRequests {
    // Also in `BGTaskSchedulerPermittedIdentifiers`.
    private nonisolated static let refresh = "com.sealedseal.app.refresh"
    private nonisolated static let processing = "com.sealedseal.app.finish"
    /// Seconds. Sooner there is hardly anything new.
    private nonisolated static let refreshDelay = 900.0

    /// The system asks not to submit on the main thread, and a cancellation must not overtake a submission.
    private let queue = DispatchQueue(label: "com.sealedseal.wakes")

    public init() {}

    /// To be called once, before the app finishes launching: the system ends an app that does it twice.
    public func register(_ wakes: UploadWakes) {
        for identifier in [Self.refresh, Self.processing] {
            // On the main queue.
            let launch: @Sendable (BGTask) -> Void = { task in
                nonisolated(unsafe) let task = task
                MainActor.assumeIsolated {
                    let expire = wakes.wake { task.setTaskCompleted(success: $0) }
                    task.expirationHandler = { Task { @MainActor in expire() } }
                }
            }
            BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main, launchHandler: launch)
        }
    }

    /// Without the permission to refresh in the background the upload is finished at the next opening.
    public func submit() {
        queue.async {
            let refresh = BGAppRefreshTaskRequest(identifier: Self.refresh)
            refresh.earliestBeginDate = Date(timeIntervalSinceNow: Self.refreshDelay)
            try? BGTaskScheduler.shared.submit(refresh)
            let processing = BGProcessingTaskRequest(identifier: Self.processing)
            processing.requiresNetworkConnectivity = true
            try? BGTaskScheduler.shared.submit(processing)
        }
    }

    public func cancel() {
        queue.async {
            for identifier in [Self.refresh, Self.processing] {
                BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
            }
        }
    }
}
#endif
