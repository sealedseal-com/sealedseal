import Foundation

/// Work that holds off the lock for inactivity while it makes progress.
enum LongWork: Hashable {
    case importing
    /// Preparing files for another app.
    case sharingOut
    /// Comparing the originals in Photos with the vault before they are deleted.
    case checkingPhotos
}

/// Keeps the screen on while an import or another long work makes progress. Otherwise the system
/// would turn the screen off and lock the device, which locks the vault and ends the work.
///
/// A work that has not moved for `limit` stands still and does not count until it moves again. It is the time after which
/// the vault locks, but activity of the user does not extend it here.
@MainActor
final class WorkingScreen {
    var limit: Duration {
        didSet {
            guard limit != oldValue else { return }
            // The running wait counts with the old one.
            stopWaiting()
            update()
        }
    }
    /// Whether the app is active. In every other state the system decides about the screen.
    var isActive = true { didSet { if isActive != oldValue { update() } } }

    private let now: () -> ContinuousClock.Instant
    /// Gets only changes, so that it does not interfere with anything else that keeps the screen on.
    private let keepOn: (Bool) -> Void
    /// When each running work moved the last time.
    private var movedAt: [LongWork: ContinuousClock.Instant] = [:]
    private var isKeptOn = false
    private var waiting: Task<Void, Never>?

    init(limit: Duration, now: @escaping () -> ContinuousClock.Instant, keepOn: @escaping (Bool) -> Void) {
        self.limit = limit
        self.now = now
        self.keepOn = keepOn
    }

    func workDidProgress(_ work: LongWork) {
        movedAt[work] = now()
        update()
    }

    /// The work is finished, failed or cancelled.
    func workDidEnd(_ work: LongWork) {
        guard movedAt.removeValue(forKey: work) != nil else { return }
        // The running wait may count with the time of this work, which is later than that of the others.
        stopWaiting()
        update()
    }

    /// The vault locks, which ends everything.
    func endAll() {
        movedAt = [:]
        update()
    }

    /// Lets the screen go when nothing moves any more.
    func update() {
        let now = now()
        movedAt = movedAt.filter { $0.value.duration(to: now) < limit }
        let isNeeded = isActive && !movedAt.isEmpty
        if isNeeded != isKeptOn {
            isKeptOn = isNeeded
            keepOn(isNeeded)
        }
        if !isNeeded { stopWaiting() } else if waiting == nil { startWaiting() }
    }

    private var remaining: Duration {
        movedAt.values.max().map { limit - $0.duration(to: now()) } ?? .zero
    }

    private func startWaiting() {
        waiting = Task { [weak self] in
            while !Task.isCancelled, let remaining = self?.remaining {
                if remaining <= .zero {
                    self?.update()
                    return
                }
                try? await Task.sleep(for: remaining, clock: .continuous)
            }
        }
    }

    private func stopWaiting() {
        waiting?.cancel()
        waiting = nil
    }
}
