import SealedSealSync

/// What asks the system to run the app for a while in the background. The system decides when, or whether at all.
@MainActor
public protocol WakeRequests: AnyObject {
    /// Replaces an earlier request.
    func submit()
    func cancel()
}

/// Lets the system wake the app while something waits to be uploaded, so that finished operations are confirmed, the next
/// ones handed over and the entry of a complete file sent. The entry needs the process that knows it or an unlock.
@MainActor
public final class UploadWakes {
    /// The system expects one answer for each time it woke the app.
    private final class Answer {
        private var give: ((Bool) -> Void)?
        init(_ give: @escaping (Bool) -> Void) { self.give = give }
        func callAsFunction(_ isComplete: Bool) {
            give?(isComplete)
            give = nil
        }
    }

    private let target: any SyncTarget
    private let requests: any WakeRequests
    private let isActive: @MainActor () -> Bool
    private var isRequested = false
    /// Before the first cycle nothing is known to wait, which must not cancel a request.
    private var hasCycled = false

    /// `isActive` tells whether the user is in the app, or the transfers have time in the background anyway.
    public init(target: any SyncTarget, requests: any WakeRequests, isActive: @escaping @MainActor () -> Bool) {
        self.target = target
        self.requests = requests
        self.isActive = isActive
    }

    func take(_ state: SyncState) {
        if state.phase != .idle { hasCycled = true }
        if state.waitingBytes > 0 || state.hasFilesToFinish, BackgroundTransfer.canGoOn(state.pause) {
            guard !isRequested else { return }
            isRequested = true
            requests.submit()
        } else if isRequested, hasCycled, state.phase == .idle {
            isRequested = false
            requests.cancel()
        }
    }

    /// To be called when the system wakes the app. `finish` is called once, with whether everything was done. Returns what
    /// to call when the time is over.
    public func wake(_ finish: @escaping @MainActor (Bool) -> Void) -> @MainActor () -> Void {
        // The request is used up, and this time may not be enough.
        isRequested = true
        requests.submit()
        let answer = Answer(finish)
        Task {
            if !isActive() {
                // Before anything can attach to an operation: one that only waits for its turn must not be replaced now.
                await target.pauseTransfers()
                // The user may have returned meanwhile, and `resumeTransfers` may have come before the pause.
                if isActive() { await target.resumeTransfers() }
            }
            await target.synchronize()
            await target.waitUntilIdle()
            answer(true)
        }
        return { answer(false) }
    }
}
