import Foundation

/// Time the system gives the app after it went to the background, replaceable in tests.
@MainActor
protocol BackgroundTime: AnyObject {
    /// Only an estimate, which may change at any time. Very long until the app really is in the background.
    var remaining: Duration { get }
    /// Asks for the time. `onExpiration` is called when it is about to run out, or at once when there is none, and
    /// must call `end` before it returns.
    func begin(onExpiration: @escaping @MainActor () -> Void)
    /// The app may be suspended from now on. Does nothing without `begin`.
    func end()
}

/// Keeps the app running while an import continues in the background, and stops the import before the time runs out.
///
/// The system ends an app that is suspended with a locked file, or whose time runs out during a coordinated read, and
/// an import holds both. So the time is given back only when every import has let go of its files, also after a lock.
@MainActor
public final class BackgroundImport {
    /// Left for ending the import: the current chunk is finished and everything stored of the file is removed.
    static let reserve = Duration.seconds(5)
    /// The estimate changes, so it is read again this often.
    static let checkInterval = Duration.seconds(1)

    private struct Running {
        let stop: @MainActor () -> Void
        /// Empty while no file is used.
        let filesInUse: DispatchGroup
    }

    private let time: any BackgroundTime
    private let wait: @MainActor (Duration) async -> Void
    private let expirationLimit: DispatchTimeInterval
    private var isInBackground = false
    /// The time of this stay in the background is over.
    private var isExpired = false
    private var isHoldingTime = false
    /// After a lock and a new unlock there may be two for a moment.
    private var running: [UUID: Running] = [:]
    private var watching: Task<Void, Never>?

    /// `expirationLimit` is how long the main thread may wait for the files when the system says that the time is over.
    init(
        time: any BackgroundTime, expirationLimit: DispatchTimeInterval = .seconds(2),
        wait: (@MainActor (Duration) async -> Void)? = nil
    ) {
        self.time = time
        self.expirationLimit = expirationLimit
        self.wait = wait ?? { try? await Task.sleep(for: $0, clock: .continuous) }
    }

    /// `stop` may be called more than once. `filesInUse` must become empty after it without the help of the main thread,
    /// which may be waiting for it. Call `importDidEnd` with the result once no file is used any more.
    func importDidStart(filesInUse: DispatchGroup, stop: @escaping @MainActor () -> Void) -> UUID {
        let id = UUID()
        running[id] = Running(stop: stop, filesInUse: filesInUse)
        if isExpired { stop() }
        update()
        return id
    }

    func importDidEnd(_ id: UUID) {
        running[id] = nil
        update()
    }

    func sceneChanged(to state: SceneState) {
        isInBackground = state == .background
        if !isInBackground { isExpired = false }
        update()
    }

    private func update() {
        let needsTime = isInBackground && !isExpired && !running.isEmpty
        guard needsTime != isHoldingTime else { return }
        isHoldingTime = needsTime
        if needsTime {
            time.begin { [weak self] in self?.expire() }
            // The time may have been refused.
            guard isHoldingTime else { return }
            watching = Task { [weak self] in await self?.stopInTime() }
        } else {
            watching?.cancel()
            watching = nil
            time.end()
        }
    }

    private func stopInTime() async {
        while !Task.isCancelled {
            let left = time.remaining - Self.reserve
            guard left > .zero else { return stopImports() }
            await wait(min(left, Self.checkInterval))
        }
    }

    private func stopImports() {
        // The user may have returned meanwhile.
        guard isHoldingTime else { return }
        for item in running.values { item.stop() }
    }

    /// The app may be suspended as soon as this returns, so it waits for the files here and not in a task. If one is
    /// not free within the limit, there is nothing better left than to give the time back as the system demands.
    private func expire() {
        guard isHoldingTime else { return }
        stopImports()
        let deadline = DispatchTime.now() + expirationLimit
        for item in running.values { _ = item.filesInUse.wait(timeout: deadline) }
        isExpired = true
        update()
    }
}
