/// The sync as the app sees it when something outside happens. Works also while the vault is locked, and does nothing for
/// a vault that is not synchronized.
public protocol SyncTarget: Sendable {
    /// Runs one cycle. Transfers may go on after it.
    func synchronize() async

    /// Requests that wait for a connection are repeated at once, and a cycle starts.
    func networkReturned() async

    /// Whether the user can see the app.
    func setVisible(_ isVisible: Bool) async

    /// Whether the system registered this device for notifications. Without them changes come later.
    func setRegistered(_ isRegistered: Bool) async

    /// Sends the changes of the catalog at once and waits for it, for a user who is leaving the app.
    func sendChanges() async

    /// To be called with every change, before `networkReturned`.
    func networkChanged(to network: NetworkKind) async

    /// Ends the transfers, not the cycles. A chunk iCloud has not confirmed is sent again later. Uploads that the system
    /// goes on with are left alone.
    func pauseTransfers() async

    /// To be called at each return to the app. The transfers go on at once, without waiting for a cycle.
    func resumeTransfers() async

    /// Whether the system goes on with everything that waits to be uploaded, also without the app.
    func isAllHandedOver() async throws -> Bool

    /// Waits until no cycle and no transfer runs.
    func waitUntilIdle() async
}

extension SyncEngine: SyncTarget {
    public func synchronize() async { await syncNow() }

    public func networkReturned() {
        retry.tryNow()
        startCycle()
    }

    public func pauseTransfers() {
        isPaused = true
        publisher.didLeave()
        if cloud.backgroundUploads == nil {
            publisher.update { $0.wasInterrupted = $0.waitingBytes > 0 }
            cancelUploads()
        }
        // Somebody waits for the requested chunks.
        if downloadState.waitingRequests == 0 { cancelDownloads(because: CancellationError()) }
    }

    public func resumeTransfers() {
        isPaused = false
        publisher.didReturn()
        retry.tryNow()
        guard mayTransfer, !hasLeft else { return }
        startUploads()
        startDownloads()
        watchElsewhere()
    }

    /// The user did something that may move a lot of content, such as an import. What waits is counted now and not after
    /// the next cycle, because the user may leave the app before it ends, or be offline.
    public func transferRequested() async {
        await showFilesForWiFi()
        let waiting = try? await store.waiting()
        let isHandedOver = (try? await isAllHandedOver()) ?? false
        publisher.update {
            $0.transferRequests += 1
            $0.isHandedOver = isHandedOver
            if let waiting { ($0.waitingChanges, $0.waitingBytes) = waiting }
        }
    }
}
