import Foundation
import Observation

/// Locks after a time without any activity of the user. A playing video is an activity too, and so is the progress of an
/// import or of the preparation of files for another app. The time is a setting of this device.
@MainActor @Observable
public final class AutoLock {
    static let choices = [1, 2, 5, 10, 15, 30, 60]
    static let defaultMinutes = 5
    private static let key = "autoLockMinutes"

    /// One of `choices`.
    public var minutes: Int {
        didSet {
            guard minutes != oldValue else { return }
            defaults.set(minutes, forKey: Self.key)
            // Choosing the time is an activity, and the running wait counts with the old time.
            lastActivity = now()
            startWaiting()
            screen.limit = minute * minutes
        }
    }

    /// Keeps the screen on while the same progress holds off the lock.
    let screen: WorkingScreen

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let minute: Duration
    @ObservationIgnored private let now: () -> ContinuousClock.Instant
    @ObservationIgnored private let onExpire: () -> Void
    @ObservationIgnored private var lastActivity: ContinuousClock.Instant
    @ObservationIgnored private var waiting: Task<Void, Never>?
    @ObservationIgnored private var isVideoRunning = false

    /// `onExpire` is called once; the next activity starts the time again. `keepScreenOn` gets `true` when the system
    /// must not turn the screen off, and `false` when it may again; only iPhone and iPad need it.
    public convenience init(
        defaults: UserDefaults = .standard, keepScreenOn: @escaping (Bool) -> Void = { _ in },
        onExpire: @escaping () -> Void
    ) {
        self.init(
            defaults: defaults, minute: .seconds(60), now: { ContinuousClock.now }, keepScreenOn: keepScreenOn,
            onExpire: onExpire)
    }

    /// The clock must run also while the Mac sleeps, as `ContinuousClock` does.
    init(
        defaults: UserDefaults, minute: Duration, now: @escaping () -> ContinuousClock.Instant,
        keepScreenOn: @escaping (Bool) -> Void = { _ in }, onExpire: @escaping () -> Void
    ) {
        self.defaults = defaults
        self.minute = minute
        self.now = now
        self.onExpire = onExpire
        let stored = defaults.integer(forKey: Self.key)
        let minutes = Self.choices.contains(stored) ? stored : Self.defaultMinutes
        self.minutes = minutes
        screen = WorkingScreen(limit: minute * minutes, now: now, keepOn: keepScreenOn)
        lastActivity = now()
    }

    var isWaiting: Bool { waiting != nil }

    var limit: Duration { minute * minutes }

    /// Cheap enough to be called for every movement of the pointer.
    public func registerActivity() {
        // The time can be over before the wait notices it; then the activity comes too late.
        if waiting != nil, expireIfIdle() { return }
        lastActivity = now()
        if waiting == nil { startWaiting() }
    }

    /// The time does not run while a video really plays, and starts again when it stops.
    func videoChanged(isRunning: Bool) {
        guard isRunning != isVideoRunning else { return }
        if isRunning {
            // Still with the old state: a video that starts too late does not postpone the lock.
            registerActivity()
            isVideoRunning = true
        } else {
            isVideoRunning = false
            // A running wait notices it by itself. In the background there is none, and none may start.
            lastActivity = now()
        }
    }

    /// An import or the preparation of files for another app moved forward or ended, so the time starts again. Progress
    /// that comes too late does not postpone the lock. In the background no wait runs, and none may start.
    /// `running` is the work when it goes on, and then the screen stays on too.
    func workDidProgress(_ running: LongWork?) {
        if waiting != nil {
            guard !expireIfIdle() else { return }
            lastActivity = now()
        }
        // Also in the background, where it changes nothing before the return.
        if let running { screen.workDidProgress(running) }
    }

    /// Stops the time until the next activity. Locks when the time is already over.
    func pause() {
        guard waiting != nil, !expireIfIdle() else { return }
        waiting?.cancel()
        waiting = nil
    }

    /// Returns whether the time is over.
    @discardableResult func expireIfIdle() -> Bool {
        guard remaining <= .zero else { return false }
        waiting?.cancel()
        waiting = nil
        onExpire()
        return true
    }

    private var remaining: Duration {
        isVideoRunning ? minute * minutes : minute * minutes - lastActivity.duration(to: now())
    }

    private func startWaiting() {
        waiting?.cancel()
        waiting = Task { [weak self] in
            #if os(macOS)
            // Otherwise the system may delay the timer of an app that is not visible.
            let activity = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep, reason: "Waiting to lock the vault")
            defer { ProcessInfo.processInfo.endActivity(activity) }
            #endif
            while !Task.isCancelled, let remaining = self?.remaining {
                if remaining <= .zero {
                    self?.expireIfIdle()
                    return
                }
                try? await Task.sleep(for: remaining, clock: .continuous)
            }
        }
    }
}
