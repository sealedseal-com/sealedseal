import Foundation
import Observation

/// What the system says about the window of the app on iPhone and iPad.
public enum SceneState: Sendable {
    case active
    /// Visible but not in use: in the app switcher, under the Control Center or a phone call.
    case inactive
    case background
}

/// Covers the content whenever the window is not active and locks after a time in the background. The time is a setting
/// of this device; by default there is none and the vault locks at once. In the background it replaces the time of
/// `AutoLock`, which starts again when the user returns.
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

    public convenience init(model: AppModel, defaults: UserDefaults = .standard) {
        self.init(model: model, defaults: defaults, minute: .seconds(60), now: { ContinuousClock.now })
    }

    /// The clock must run also while the device sleeps and must not follow the system time, which the user can change.
    /// `ContinuousClock` does both.
    init(model: AppModel, defaults: UserDefaults, minute: Duration, now: @escaping () -> ContinuousClock.Instant) {
        self.model = model
        self.defaults = defaults
        self.minute = minute
        self.now = now
        // Zero, the default, also when nothing is stored. Older versions offered longer times.
        let stored = min(defaults.integer(forKey: Self.key), Self.longest)
        minutes = Self.choices.contains(stored) ? stored : 0
    }

    /// The returned task ends when the keys are wiped, or when a wait for that is over because the user came back.
    /// `nil` when nothing is locked.
    @discardableResult
    public func sceneChanged(to state: SceneState) -> Task<Void, Never>? {
        switch state {
        case .background:
            model.isCovered = true
            model.autoLock?.pause()
            guard minutes > 0 else { return lock() }
            model.viewer?.pause()
            if leftAt == nil { leftAt = now() }
            return startWaiting()
        case .inactive:
            model.isCovered = true
            return lockIfOver()
        case .active:
            // First the lock, so that nothing of the vault appears without the cover.
            let locking = lockIfOver()
            stopWaiting()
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
        leftAt.map { minute * minutes - $0.duration(to: now()) }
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
