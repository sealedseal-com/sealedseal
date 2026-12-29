import Foundation

#if os(iOS)
import BackgroundTasks
import UIKit
#endif

/// Tells the system that a transfer is running: keeps the device awake and on iPhone and iPad optionally asks
/// for a continued processing task, so that the transfer goes on in the background.
@MainActor
final class SystemActivity {
    #if os(iOS)
    private var task: BGContinuedProcessingTask?
    private var identifier: String?

    /// Must be called as a result of a tap, the system requires it for continued processing.
    func begin(inBackground: Bool, log: (String) -> Void, onExpire: @escaping @MainActor () -> Void) {
        UIApplication.shared.isIdleTimerDisabled = true
        guard inBackground, let bundle = Bundle.main.bundleIdentifier else { return }
        let identifier = "\(bundle).transfer.\(UUID().uuidString)"
        self.identifier = identifier
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { task in
            nonisolated(unsafe) let task = task
            MainActor.assumeIsolated { self.launched(task, identifier: identifier, onExpire: onExpire) }
        }
        guard registered else {
            log("background task: registration refused")
            return
        }
        let request = BGContinuedProcessingTaskRequest(
            identifier: identifier,
            title: String(localized: "Cloud Spike"),
            subtitle: String(localized: "Transferring made-up data")
        )
        // Fail right away instead of waiting in a queue, so that the log says whether the task runs.
        request.strategy = .fail
        do {
            try BGTaskScheduler.shared.submit(request)
            log("background task: submitted")
        } catch {
            log("background task: refused, \(error.localizedDescription)")
        }
    }

    private func launched(_ task: BGTask, identifier: String, onExpire: @escaping @MainActor () -> Void) {
        guard identifier == self.identifier, let task = task as? BGContinuedProcessingTask else {
            // The transfer ended before the system launched the task.
            task.setTaskCompleted(success: true)
            return
        }
        self.task = task
        task.expirationHandler = {
            Task { @MainActor in
                if self.identifier == identifier { onExpire() }
            }
        }
    }

    func update(done: Int, total: Int) {
        task?.progress.totalUnitCount = Int64(total)
        task?.progress.completedUnitCount = Int64(done)
    }

    func end(success: Bool) {
        UIApplication.shared.isIdleTimerDisabled = false
        task?.setTaskCompleted(success: success)
        task = nil
        identifier = nil
    }
    #else
    private var activity: (any NSObjectProtocol)?

    func begin(inBackground: Bool, log: (String) -> Void, onExpire: @escaping @MainActor () -> Void) {
        activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Transfer of the spike")
    }

    func update(done: Int, total: Int) {}

    func end(success: Bool) {
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
    }
    #endif
}
