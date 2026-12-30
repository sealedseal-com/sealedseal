import Foundation

/// Time the system gives the app after it went to the background, replaceable in tests.
@MainActor
protocol BackgroundTime: AnyObject {
    /// Only an estimate, which may change at any time. Very long until the app really is in the background.
    var remaining: Duration { get }
    /// Asks for the time. `onExpiration` is called when it is about to run out, or at once when there is none.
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

    private let time: any BackgroundTime
    private let wait: @MainActor (Duration) async -> Void
    private var isInBackground = false
    private var isHoldingTime = false
    /// How to stop each running import. After a lock and a new unlock there may be two for a moment.
    private var running: [UUID: @MainActor () -> Void] = [:]
    private var watching: Task<Void, Never>?

    init(
        time: any BackgroundTime,
        wait: @escaping @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0, clock: .continuous) }
    ) {
        self.time = time
        self.wait = wait
    }

    /// `stop` may be called more than once. Call `importDidEnd` with the result once no file is used any more.
    func importDidStart(stop: @escaping @MainActor () -> Void) -> UUID {
        let id = UUID()
        running[id] = stop
        update()
        return id
    }

    func importDidEnd(_ id: UUID) {
        running[id] = nil
        update()
    }

    func sceneChanged(to state: SceneState) {
        isInBackground = state == .background
        update()
    }

    private func update() {
        let needsTime = isInBackground && !running.isEmpty
        guard needsTime != isHoldingTime else { return }
        isHoldingTime = needsTime
        if needsTime {
            time.begin { [weak self] in self?.stopImports() }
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
        for stop in running.values { stop() }
    }
}
