import Foundation
import Observation

/// What the system says about the window of the app on iPhone and iPad. On the Mac `MacLockMonitor` finds it out, and
/// there is no `inactive`.
public enum SceneState: Sendable {
    case active
    /// Visible but not in use: in the app switcher, under the Control Center or a phone call.
    case inactive
    case background
}

/// Covers the content whenever the window is not active and locks after a time in the background. The time is a setting
/// of this device; by default there is none and the vault locks at once. On iPhone and iPad it replaces in the background
/// the time of `AutoLock`, which starts again when the user returns. On the Mac both run, and running work holds off
/// this one; see `BackgroundHold`.
@MainActor @Observable
public final class BackgroundLock {
    static let choices = [0, 1, 2, 5]
    private static let longest = 5
    private static let key = "backgroundLockMinutes"

    /// One of `choices`.
    public var minutes: Int {
        didSet { if minutes != oldValue { defaults.set(minutes, forKey: Self.key) } }
    }

    @ObservationIgnored private let model: AppModel
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let minute: Duration
    @ObservationIgnored let now: () -> ContinuousClock.Instant
    /// When the app went to the background with an open vault; `nil` once it is active again or locked.
    @ObservationIgnored private var leftAt: ContinuousClock.Instant?
    @ObservationIgnored private var waiting: Task<Void, Never>?
    /// Only on the Mac.
    @ObservationIgnored private let hold: BackgroundHold?

    public convenience init(model: AppModel, defaults: UserDefaults = .standard) {
        self.init(model: model, defaults: defaults, minute: .seconds(60), now: { ContinuousClock.now })
    }

    #if os(macOS)
    /// For the Mac, where running work holds off the lock, at most for the time of `autoLock`.
    public convenience init(model: AppModel, autoLock: AutoLock, defaults: UserDefaults = .standard) {
        self.init(
            model: model, defaults: defaults, minute: .seconds(60), now: { ContinuousClock.now }, holdLimit: autoLock)
    }
    #endif

    /// The clock must run also while the device sleeps and must not follow the system time, which the user can change.
    /// `ContinuousClock` does both.
    /// With `holdLimit` running work holds off the lock.
    init(
        model: AppModel, defaults: UserDefaults, minute: Duration, now: @escaping () -> ContinuousClock.Instant,
        holdLimit: AutoLock? = nil
    ) {
        self.model = model
        self.defaults = defaults
        self.minute = minute
        self.now = now
        // Zero, the default, also when nothing is stored. Older versions offered longer times.
        let stored = min(defaults.integer(forKey: Self.key), Self.longest)
        minutes = Self.choices.contains(stored) ? stored : 0
        hold = holdLimit.map { autoLock in BackgroundHold(now: now) { autoLock.limit } }
        guard let hold else { return }
        model.backgroundHold = hold
        hold.lockIfOver = { [weak self] in self?.lockIfOver() != nil }
        // In a task, because the work that has just ended first stores its result.
        hold.onShorterTime = { [weak self] in
            if let self, leftAt != nil { _ = startWaiting() }
        }
    }

    /// The returned task ends when the keys are wiped, or when a wait for that is over because the user came back.
    /// `nil` when nothing is locked.
    @discardableResult
    public func sceneChanged(to state: SceneState) -> Task<Void, Never>? {
        switch state {
        case .background:
            model.isCovered = true
            if let hold { hold.appDidLeave() } else { model.autoLock?.pause() }
            if leftAt == nil { leftAt = now() }
            return lockIfOver() ?? startWaiting()
        case .inactive:
            model.isCovered = true
            return lockIfOver()
        case .active:
            // First the lock, so that nothing of the vault appears without the cover.
            let locking = lockIfOver()
            stopWaiting()
            hold?.appDidReturn()
            model.isCovered = false
            // Not after a mere look at the Control Center, during which the time goes on.
            if let autoLock = model.autoLock, !autoLock.isWaiting { autoLock.registerActivity() }
            return locking
        }
    }

    /// Locks whatever the delay is. The returned task ends when the keys are wiped.
    @discardableResult
    public func deviceDidLock() -> Task<Void, Never> { lock() }

    private var remaining: Duration? {
        leftAt.map { max(minute * minutes - $0.duration(to: now()), hold?.remaining ?? .zero) }
    }

    private func lockIfOver() -> Task<Void, Never>? {
        guard let remaining, remaining <= .zero else { return nil }
        return lock()
    }

    private func lock() -> Task<Void, Never> {
        stopWaiting()
        return model.beginLocking()
    }

    private func stopWaiting() {
        waiting?.cancel()
        waiting = nil
        leftAt = nil
    }

    /// Locks on time only while the system lets the app run. After a suspension `sceneChanged` finds out.
    private func startWaiting() -> Task<Void, Never> {
        waiting?.cancel()
        let task = Task { [weak self] in
            #if os(macOS)
            // Otherwise the system may delay the timer of an app that is not visible.
            let activity = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep, reason: "Waiting to lock the vault")
            defer { ProcessInfo.processInfo.endActivity(activity) }
            #endif
            while !Task.isCancelled, let remaining = self?.remaining {
                if remaining <= .zero {
                    await self?.lock().value
                    return
                }
                try? await Task.sleep(for: remaining, clock: .continuous)
            }
        }
        waiting = task
        return task
    }
}
