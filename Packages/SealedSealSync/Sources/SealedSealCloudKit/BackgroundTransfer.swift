import SealedSealSync

/// How much of a transfer is done, in bytes of sealed content.
public struct TransferProgress: Equatable, Sendable {
    public private(set) var done: Int64 = 0
    public private(set) var total: Int64
    private var rest: Int64

    init(rest: Int64) { (total, self.rest) = (rest, rest) }

    /// What was added meanwhile makes the total larger, so the finished part never gets smaller.
    mutating func update(rest new: Int64) {
        if new > rest { total += new - rest } else { done += rest - new }
        rest = new
    }
}

/// The one task of the system during which the transfers go on after the user leaves the app.
@MainActor
public protocol TransferTask: AnyObject {
    /// Returns whether the system accepted it. `onExpiration` is called when the system or the user ends it.
    func start(_ progress: TransferProgress, onExpiration: @escaping @MainActor () -> Void) -> Bool
    func show(_ progress: TransferProgress)
    func finish(isComplete: Bool)
}

/// Asks the system for time in the background when the user adds a lot of content, and ends the task with the transfer.
@MainActor
public final class BackgroundTransfer {
    /// Less is usually sent before the user leaves the app.
    static let minimumBytes: Int64 = 50_000_000

    private let target: any SyncTarget
    private let task: any TransferTask
    private let isActive: @MainActor () -> Bool
    private var handledRequests = 0
    /// `nil` when no task runs.
    private var progress: TransferProgress?

    /// `isActive` tells whether the user is in the app.
    public init(target: any SyncTarget, task: any TransferTask, isActive: @escaping @MainActor () -> Bool) {
        self.target = target
        self.task = task
        self.isActive = isActive
    }

    public var isRunning: Bool { progress != nil }

    /// Runs as long as the states of the sync come. `wakes` gets them too.
    public func run(_ states: AsyncStream<SyncState>, wakes: UploadWakes? = nil) async {
        for await state in states {
            take(state)
            wakes?.take(state)
        }
    }

    func take(_ state: SyncState) {
        let rest = max(0, state.waitingBytes - state.sentBytes)
        guard var new = progress else { return startIfNeeded(state, rest: rest) }
        handledRequests = state.transferRequests
        new.update(rest: rest)
        if new != progress {
            progress = new
            task.show(new)
        }
        if let isComplete = Self.result(of: state) {
            progress = nil
            task.finish(isComplete: isComplete)
        }
    }

    /// Only for something the user has just done, as the system requires. What was left from the last time goes on while
    /// the app is open.
    private func startIfNeeded(_ state: SyncState, rest: Int64) {
        guard state.transferRequests > handledRequests, rest > Self.minimumBytes, Self.result(of: state) == nil else {
            return
        }
        handledRequests = state.transferRequests
        let new = TransferProgress(rest: rest)
        if task.start(new, onExpiration: { [weak self] in self?.expire() }) { progress = new }
    }

    /// Whether an upload goes on by itself.
    static func canGoOn(_ pause: SyncState.Pause?) -> Bool {
        switch pause {
        // A full device stops only downloads.
        case nil, .offline, .stalled, .busy, .deviceFull: true
        default: false
        }
    }

    /// `nil` while the transfer can go on.
    private static func result(of state: SyncState) -> Bool? {
        guard canGoOn(state.pause) else { return false }
        guard state.waitingBytes == 0, state.phase == .idle else { return nil }
        // The entries of the uploaded files are confirmed in the cycle after the last chunk.
        if state.progress.isEmpty { return true }
        return state.failure == nil ? nil : false
    }

    private func expire() {
        guard progress != nil else { return }
        progress = nil
        let wasActive = isActive()
        Task {
            // Nothing may run after the end of the task. While the user is in the app, the transfer needs no task.
            if !wasActive {
                await target.pauseTransfers()
                // The user may have returned meanwhile, and `resumeTransfers` may have come before the pause.
                if isActive() { await target.resumeTransfers() }
            }
            task.finish(isComplete: false)
        }
    }
}
