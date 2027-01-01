import Foundation

/// What holds off `BackgroundLock` on the Mac, so that leaving the app does not break it: a running import, files being
/// written outside of the vault, a drag to another app with its question, and a prompt of the system.
///
/// Each of them counts only for a time: for `limit`, the time of the lock for inactivity, since it started or moved
/// forward the last time. iPhone and iPad have none.
@MainActor
final class BackgroundHold {
    enum Reason: Hashable {
        case importing, exporting, systemPrompt
        case drag(ObjectIdentifier)
    }

    /// Enough for the system to make the app active again after its prompt, and for another app to ask for the next
    /// dropped file.
    static let moment = Duration.seconds(3)

    private var isAway = false
    private var isPromptOpen = false
    /// Set by `BackgroundLock`, as `onShorterTime` is. Locks when the time is already over and returns whether it did. What moves too late does not postpone the lock.
    var lockIfOver: () -> Bool = { false }
    /// The time may be over sooner than before. Called also in the middle of the work that has just ended.
    var onShorterTime: () -> Void = {}

    private let now: () -> ContinuousClock.Instant
    private let limit: () -> Duration
    /// Until when each reason holds.
    private var ends: [Reason: ContinuousClock.Instant] = [:]

    init(now: @escaping () -> ContinuousClock.Instant, limit: @escaping () -> Duration) {
        self.now = now
        self.limit = limit
    }

    var remaining: Duration { ends.values.max().map { now().duration(to: $0) } ?? .zero }

    /// It started or moved forward. The vault may be locked when this returns.
    func keep(_ reason: Reason) {
        guard !lockIfOver() else { return }
        ends[reason] = now() + limit()
    }

    /// It ended, but what belongs to it may still follow.
    func keepForMoment(_ reason: Reason) {
        guard ends[reason] != nil else { return }
        ends[reason] = now() + Self.moment
        onShorterTime()
    }

    func end(_ reason: Reason) {
        if ends.removeValue(forKey: reason) != nil { onShorterTime() }
    }

    /// The vault locks, which ends everything.
    func endAll() { ends = [:] }

    func appDidLeave() { isAway = true }

    func appDidReturn() {
        isAway = false
        // What was left for this return must not postpone the next lock.
        if !isPromptOpen { ends[.systemPrompt] = nil }
    }

    /// The prompt may take the place of the app as another app would. The app becomes active again only after the answer.
    func promptChanged(isOpen: Bool) {
        isPromptOpen = isOpen
        if isOpen { keep(.systemPrompt) } else if isAway { keepForMoment(.systemPrompt) } else { end(.systemPrompt) }
    }
}
