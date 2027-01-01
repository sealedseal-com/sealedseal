#if os(iOS)
import BackgroundTasks

/// The continued processing task of iPhone and iPad. The system shows its texts and progress outside the app, so they
/// never contain a name.
@MainActor
public final class PhoneTransferTask: TransferTask {
    /// Also in `BGTaskSchedulerPermittedIdentifiers`.
    private static let identifier = "com.sealedseal.app.upload"

    private let title: String
    private let subtitle: (TransferProgress) -> String
    private let handedOver: String
    private var isRegistered = false
    /// `nil` until the system starts it.
    private var running: BGContinuedProcessingTask?
    private var progress: TransferProgress?
    private var onExpiration: @MainActor () -> Void = {}

    /// `handedOver` is the last text when the system goes on without the app.
    public init(title: String, handedOver: String, subtitle: @escaping (TransferProgress) -> String) {
        self.title = title
        self.handedOver = handedOver
        self.subtitle = subtitle
    }

    public func start(_ progress: TransferProgress, onExpiration: @escaping @MainActor () -> Void) -> Bool {
        // The system ends an app that registers an identifier twice.
        if !isRegistered {
            // On the main queue.
            let launch: @Sendable (BGTask) -> Void = { [weak self] task in
                nonisolated(unsafe) let task = task
                MainActor.assumeIsolated { self?.run(task) }
            }
            isRegistered = BGTaskScheduler.shared.register(
                forTaskWithIdentifier: Self.identifier, using: .main, launchHandler: launch)
        }
        guard isRegistered else { return false }
        (self.progress, self.onExpiration) = (progress, onExpiration)
        let request = BGContinuedProcessingTaskRequest(
            identifier: Self.identifier, title: title, subtitle: subtitle(progress))
        do {
            try BGTaskScheduler.shared.submit(request)
            return true
        } catch {
            // For example because the user has already left the app. The transfer then goes on when they return.
            self.progress = nil
            return false
        }
    }

    private func run(_ task: BGTask) {
        // Finished before the system started it.
        guard let progress, let task = task as? BGContinuedProcessingTask else {
            return task.setTaskCompleted(success: true)
        }
        running = task
        task.expirationHandler = { [weak self] in Task { @MainActor in self?.onExpiration() } }
        show(progress)
    }

    public func show(_ progress: TransferProgress) {
        self.progress = progress
        guard let running else { return }
        running.progress.totalUnitCount = progress.units.total
        running.progress.completedUnitCount = progress.units.done
        let text = subtitle(progress)
        if text != running.subtitle { running.updateTitle(title, subtitle: text) }
    }

    public func finish(_ result: TransferResult) {
        progress = nil
        if result == .handedOver { running?.updateTitle(title, subtitle: handedOver) }
        running?.setTaskCompleted(success: result != .incomplete)
        running = nil
    }
}
#endif
