/// The sync as the app sees it when something outside happens. Works also while the vault is locked, and does nothing for
/// a vault that is not synchronized.
public protocol SyncTarget: Sendable {
    /// Runs one cycle. Transfers may go on after it.
    func synchronize() async

    /// Requests that wait for a connection are repeated at once, and a cycle starts.
    func networkReturned() async

    /// Ends the transfers, not the cycles. A chunk iCloud has not confirmed is sent again later.
    func pauseTransfers() async

    /// The next cycle starts the transfers again.
    func resumeTransfers() async
}

extension SyncEngine: SyncTarget {
    public func synchronize() async { await syncNow() }

    public func networkReturned() {
        retry.tryNow()
        startCycle()
    }

    public func pauseTransfers() {
        isPaused = true
        cancelUploads()
        // Somebody waits for the requested chunks.
        if downloadState.waitingRequests == 0 { cancelDownloads(because: CancellationError()) }
    }

    public func resumeTransfers() { isPaused = false }

    /// The user did something that may move a lot of content, such as an import.
    public func transferRequested() { publisher.update { $0.transferRequests += 1 } }
}
