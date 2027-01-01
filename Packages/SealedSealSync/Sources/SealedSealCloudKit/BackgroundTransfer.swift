import SealedSealSync

/// How much of a transfer is done, in bytes of sealed content.
public struct TransferProgress: Equatable, Sendable {
    public private(set) var done: Int64 = 0
    public private(set) var total: Int64
    private var rest: Int64
    /// Files finished meanwhile.
    private(set) var finished: Int64 = 0

    init(rest: Int64) { (total, self.rest) = (rest, rest) }

    /// What was added meanwhile makes the total larger, so the finished part never gets smaller. With `isPostponed` the
    /// rest is smaller because a part of it waits for Wi-Fi.
    mutating func update(rest new: Int64, isPostponed: Bool = false) {
        if new > rest || isPostponed { total += new - rest } else { done += rest - new }
        rest = new
    }

    mutating func finish(_ files: Int) { finished += Int64(files) }

    /// For the system, which ends a task without progress. Each finished file is a step too, and the last one is missing
    /// until everything is finished.
    var units: (done: Int64, total: Int64) {
        let steps = done + finished
        return (steps, rest == 0 ? steps + 1 : steps + rest)
    }
}

public enum TransferResult: Sendable {
    case complete
    /// The system goes on with the rest without the app, so the user need not do anything.
    case handedOver
    /// It goes on only when the user returns to the app, or does something about what stopped it.
    case incomplete
}

/// The one task of the system during which the transfers go on after the user leaves the app.
@MainActor
public protocol TransferTask: AnyObject {
    /// Returns whether the system accepted it. `onExpiration` is called when the system or the user ends it.
    func start(_ progress: TransferProgress, onExpiration: @escaping @MainActor () -> Void) -> Bool
    func show(_ progress: TransferProgress)
    func finish(_ result: TransferResult)
}

/// Asks the system for time in the background when the user adds a lot of content, and ends the task with the transfer.
@MainActor
public final class BackgroundTransfer {
    /// Less is usually sent before the user leaves the app.
    static let minimumBytes: Int64 = 50_000_000

    /// Seconds without progress after which the task is left to the system in time: one that does not move may be ended by
    /// force. The limit is not documented.
    static let patience = 20.0

    private let target: any SyncTarget
    private let task: any TransferTask
    private let isActive: @MainActor () -> Bool
    private var handledRequests = 0
    /// `nil` when no task runs.
    private var progress: TransferProgress?
    /// What waits for Wi-Fi: at the start of the task, and now.
    private var wifiBytes: (first: Int64, last: Int64) = (0, 0)
    private var finishedFiles = 0
    private let sleep: @Sendable (Double) async throws -> Void
    private var watch: Task<Void, Never>?
    private var quiet = 0.0
    /// The task still waits for its result. Another one would get it, so it starts after that.
    private var isEnding = false
    private var missed: SyncState?

    /// `isActive` tells whether the user is in the app.
    public init(
        target: any SyncTarget, task: any TransferTask,
        sleep: (@Sendable (Double) async throws -> Void)? = nil,
        isActive: @escaping @MainActor () -> Bool
    ) {
        self.sleep = sleep ?? { try await Task.sleep(for: .seconds($0)) }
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
        // What waits for Wi-Fi may wait for days, so no task runs for it.
        let rest = max(0, state.waitingBytes - state.wifiBytes - state.sentBytes)
        guard var new = progress else {
            if isEnding { missed = state } else { startIfNeeded(state, rest: rest) }
            return
        }
        handledRequests = state.transferRequests
        new.update(rest: rest, isPostponed: state.wifiBytes > wifiBytes.last)
        wifiBytes.last = state.wifiBytes
        new.finish(state.finishedFiles - finishedFiles)
        finishedFiles = state.finishedFiles
        if new != progress {
            quiet = 0
            progress = new
            task.show(new)
        }
        if let isComplete = Self.result(of: state) {
            stopWatching()
            // Without Wi-Fi the task has not done all it began with.
            if isComplete, state.wifiBytes <= wifiBytes.first { return task.finish(.complete) }
            guard isComplete else { return task.finish(.incomplete) }
            finishWhenKnown()
        }
    }

    /// Only for something the user has just done, as the system requires. What was left from the last time goes on while
    /// the app is open.
    private func startIfNeeded(_ state: SyncState, rest: Int64) {
        guard state.transferRequests > handledRequests, rest > Self.minimumBytes, Self.result(of: state) == nil else {
            return
        }
        handledRequests = state.transferRequests
        wifiBytes = (state.wifiBytes, state.wifiBytes)
        let new = TransferProgress(rest: rest)
        guard task.start(new, onExpiration: { [weak self] in self?.expire() }) else { return }
        (progress, finishedFiles, quiet) = (new, state.finishedFiles, 0)
        watch = Task { [weak self, sleep] in
            while (try? await sleep(5)) != nil, !Task.isCancelled { await self?.check(after: 5) }
        }
    }

    private func stopWatching() {
        progress = nil
        watch?.cancel()
        watch = nil
    }

    private func finishWhenKnown(after work: @escaping @MainActor () async -> Void = {}) {
        isEnding = true
        Task {
            await work()
            task.finish(await isHandedOver() ? .handedOver : .incomplete)
            isEnding = false
            if let state = missed {
                missed = nil
                take(state)
            }
        }
    }

    private func isHandedOver() async -> Bool { (try? await target.isAllHandedOver()) ?? false }

    /// While the user is in the app, nothing ends the task.
    private func check(after seconds: Double) async {
        quiet = isActive() ? 0 : quiet + seconds
        guard quiet >= Self.patience, await isHandedOver(), quiet >= Self.patience else { return }
        expire()
    }

    /// Whether an upload goes on by itself.
    static func canGoOn(_ pause: SyncState.Pause?) -> Bool {
        switch pause {
        // A full device stops only downloads.
        case nil, .offline, .stalled, .busy, .accountUnavailable, .deviceFull: true
        default: false
        }
    }

    /// `nil` while the transfer can go on.
    private static func result(of state: SyncState) -> Bool? {
        guard canGoOn(state.pause) else { return false }
        guard state.waitingBytes == state.wifiBytes, state.phase == .idle else { return nil }
        // The entries of the uploaded files are confirmed in the cycle after the last chunk.
        if state.waitingForWiFi.isSuperset(of: state.progress.keys) { return true }
        return state.failure == nil ? nil : false
    }

    private func expire() {
        guard progress != nil else { return }
        stopWatching()
        let wasActive = isActive()
        finishWhenKnown { [target, isActive] in
            // Nothing may run after the end of the task. While the user is in the app, the transfer needs no task.
            guard !wasActive else { return }
            await target.pauseTransfers()
            // The user may have returned meanwhile, and `resumeTransfers` may have come before the pause.
            if isActive() { await target.resumeTransfers() }
        }
    }
}
