import Foundation
import SealedSealCore
import SealedSealStorage
import Synchronization

/// Keeps the vault and iCloud in step. One cycle at a time fetches, applies and sends the catalog, and nothing else may
/// hold it. What follows it, such as thumbnails and checks, and the transfers of content run next to it. Works also while
/// the vault is locked, as far as it can without the key.
///
/// The first cycle binds the vault to the account and creates the zones, so make the engine only for a vault the user
/// wants to synchronize.
public actor SyncEngine {
    let store: SyncStore
    let cloud: any CloudDatabase
    let configuration: SyncConfiguration
    let publisher = StatePublisher()
    let retry: RetryPolicy
    let now: @Sendable () -> Date
    let sleep: @Sendable (Double) async throws -> Void
    /// `nil` asks the storage.
    let freeBytes: (@Sendable () -> Int64?)?

    private(set) var vault: VaultStore? {
        didSet {
            guard vault !== oldValue else { return }
            forgetElsewhere()
            // What came while it was locked is not in it yet.
            if vault != nil { publisher.update { $0.checkedAt = nil } }
        }
    }
    private(set) var onChange: @Sendable (CatalogChanges) -> Void = { _ in }
    /// Of the files being uploaded whose entries iCloud has, so that they can be completed also after the vault locks.
    /// Only in memory.
    private(set) var recordNames: [FileID: String] = [:]
    /// The `content` of new entries by the name of the record, which says only whether it is a file or a folder, so that
    /// they can be sent also after the vault locks. Only in memory and only until they are sent.
    private(set) var newContents: [String: Int] = [:]

    private(set) var cycle: Task<Void, Never>?
    private(set) var needsCycle = false
    /// What follows the catalog: thumbnails, finished files, removed content and checks.
    private(set) var rest: Task<Void, Never>?
    private(set) var needsRest = false
    /// The running or the next cycle is to be followed by it.
    private var wantsRest = false
    var turn = CatalogTurn()
    private var phases: (catalog: SyncState.Phase?, rest: SyncState.Phase?) = (nil, nil)
    /// Records whose confirmed version has changed since the last question of `checkConfirmations`.
    var touched: Set<String> = []
    /// The vault no longer belongs to iCloud, so no cycle may start.
    var hasLeft = false
    private var timer: Task<Void, Never>?
    private(set) var changeTimer: Task<Void, Never>?
    /// The user can see the app.
    var isVisible = false
    var catalogWatch: Task<Void, Never>?
    var failedQuestions = 0
    var questionsWaitUntil: Date?
    var subscribing: Task<Void, Never>?
    /// A fetch began before the running subscription ended.
    var isSubscribedLate = false
    var uploads: Task<Void, Never>?
    var needsUploads = false
    var hasConfirmedChunk = false
    /// In the running uploads.
    var hasFailedChunk = false
    /// How many times in a row something failed, and whether the next attempt is planned.
    private var failedAttempts = 0
    private var isRetryPlanned = false
    /// Chunks in operations handed over to the system, see `handOverWaiting`.
    var handedChunks: Set<Handover.Chunk> = []
    /// Otherwise the storage is full, and the running uploads only settle the operations handed over before.
    var maySend = true
    /// A smaller operation the server asked for.
    var handoverLimit: Int?
    /// Files over `SyncConfiguration.largeFile` are uploaded only over Wi-Fi, except those the user allowed.
    var largeFilesWaitForWiFi: Bool
    /// The system refused an operation because there is only cellular data. Until that changes no other one is tried.
    var isRefusedWithoutWiFi = false
    /// Operations being sent or waited for.
    var deliveries: [Delivery] = []
    /// Tells the running uploads that there may be new files.
    var uploadSignal: AsyncStream<Void>.Continuation?
    /// How many chunks of each file are on their way, and the deleted files whose content waits for them.
    var sendingChunks: [FileID: Int] = [:]
    var awaitedChunks: Set<FileID> = []
    /// Files with chunks sent again because iCloud did not have them, although it had confirmed them.
    var sentAgain: Set<FileID> = []
    var downloads: Task<Void, Never>?
    var needsDownloads = false
    var downloadState = DownloadState()
    var elsewhere = ElsewhereState()
    /// Set by `pauseTransfers`; the cycles go on.
    var isPaused = false
    /// A cycle has checked the account and the zones since the transfers were last stopped, so a return to the app may
    /// start them without waiting for another one.
    var mayTransfer = false
    var isSubscribed = false
    var notificationsFail = (subscription: false, registration: false) {
        didSet {
            let isFailing = notificationsFail.subscription || notificationsFail.registration
            publisher.update { $0.lacksNotifications = isFailing }
        }
    }

    /// Of the confirmations in the store when this part of the sync began, so that no late answer counts.
    var suspensions: Int {
        if case .rest(let suspensions) = SyncLane.current { suspensions } else { cycleSuspensions }
    }
    var cycleSuspensions = 0
    /// Records the server refused in this cycle, or in what follows it.
    var refused: Set<String> {
        if case .rest = SyncLane.current { refusedInRest } else { refusedInCycle }
    }
    private var (refusedInCycle, refusedInRest): (Set<String>, Set<String>) = ([], [])
    /// Smaller batches the server asked for.
    var batchLimits: [CloudZone: Int] = [:]
    private var fullSince: Date?
    private var mayUpload = false
    /// The user or the app asked for the cycle, so a full storage is tried too.
    var triesFullStorage = false
    /// A full storage is tried with one record.
    var isProbing = false

    /// `now`, `sleep` and `freeBytes` can be replaced in tests; `sleep` must end when its task is cancelled.
    public init(
        store: SyncStore, cloud: any CloudDatabase, configuration: SyncConfiguration = SyncConfiguration(),
        retry: RetryPolicy = RetryPolicy(), now: @escaping @Sendable () -> Date = { Date() },
        sleep: (@Sendable (Double) async throws -> Void)? = nil,
        freeBytes: (@Sendable () -> Int64?)? = nil, network: NetworkKind = .wifi
    ) {
        self.store = store
        self.cloud = cloud
        self.configuration = configuration
        self.retry = retry
        self.now = now
        self.sleep = sleep ?? { try await Task.sleep(for: .seconds($0)) }
        self.freeBytes = freeBytes
        largeFilesWaitForWiFi = configuration.largeFilesWaitForWiFi
        publisher.setNetwork(network)
    }

    public nonisolated var states: AsyncStream<SyncState> { publisher.states }

    /// For `VaultStore.status(of:transfers:)`. In parts of chunks, unlike the percents of whole files in `SyncState`.
    public nonisolated var transfers: [FileID: Double] { publisher.transfers }

    /// The open vault, `nil` when it locks. `onChange` gets what other devices changed. Does not start a cycle.
    public func attach(_ vault: VaultStore?, onChange: @escaping @Sendable (CatalogChanges) -> Void = { _ in }) {
        self.vault = vault
        self.onChange = onChange
        if vault == nil { endRequestsOfClosedVault() }
        watchCatalog()
    }

    /// To be called when `vault` closes. Another vault attached meanwhile stays.
    public func detach(_ vault: VaultStore) {
        if self.vault === vault { attach(nil) }
    }

    /// Runs one cycle, after the current one if there is one. For the unlock, a return to the app, a notification, a
    /// permanent deletion and "Try Again". Transfers may go on after it.
    public func syncNow() async {
        triesFullStorage = true
        startCycle()
        await cycle?.value
        await rest?.value
    }

    /// To be called after each change of the vault.
    public func vaultChanged() async {
        startCycleSoon()
        await countWaitingChanges()
        // The vault may be locked before the cycle begins.
        await rememberNewContents()
    }

    /// Later calls do not move it, so what comes one after another goes together and never waits long.
    func startCycleSoon() {
        guard changeTimer == nil, !hasLeft else { return }
        changeTimer = Task { [weak self, sleep, configuration] in
            guard (try? await sleep(configuration.changeDelay)) != nil, !Task.isCancelled else { return }
            await self?.startCycle()
        }
    }

    private func rememberNewContents() async {
        guard let vault, let new = try? await store.newEntries().subtracting(newContents.keys), !new.isEmpty,
            let contents = try? await vault.initialContent(ofRecords: new)
        else { return }
        newContents.merge(contents) { $1 }
    }

    /// Waits until nothing runs; what failed or cannot be sent now does not count.
    public func waitUntilIdle() async {
        while let task = cycle ?? rest ?? subscribing ?? uploads ?? downloads { await task.value }
    }

    /// Ends all requests. What was not confirmed is sent again later, also by another engine.
    public func stop() async {
        for task in [timer, changeTimer, catalogWatch] { task?.cancel() }
        (timer, changeTimer, catalogWatch) = (nil, nil, nil)
        (needsCycle, needsRest, wantsRest, needsUploads, mayTransfer) = (false, false, false, false, false)
        for task in [cycle, rest, subscribing, uploads] { task?.cancel() }
        cancelDownloads(because: CancellationError())
        await stopWatchingElsewhere()
        await waitUntilIdle()
    }

    // MARK: Cycles

    /// Without waiting for it, and without trying a full storage before its time.
    public func startCycle() {
        guard !hasLeft else { return }
        for task in [timer, changeTimer] { task?.cancel() }
        (timer, changeTimer, isRetryPlanned) = (nil, nil, false)
        (needsCycle, wantsRest) = (true, true)
        if cycle == nil { cycle = Task { await SyncLane.run(.catalog) { await runCycles() } } }
    }

    private func schedule(after seconds: Double) {
        timer?.cancel()
        timer = Task { [weak self, sleep] in
            guard (try? await sleep(seconds)) != nil, !Task.isCancelled else { return }
            await self?.startCycle()
        }
    }

    /// Something failed that waiting inside one request did not help with.
    func retryLater() {
        guard !isRetryPlanned, publisher.stop == nil, !hasLeft else { return }
        let delay = configuration.retryDelay * pow(2, Double(min(failedAttempts, 16)))
        (failedAttempts, isRetryPlanned) = (failedAttempts + 1, true)
        schedule(after: min(delay, configuration.interval))
    }

    func forgetFailedAttempts() { failedAttempts = 0 }

    private func runCycles() async {
        while needsCycle, !Task.isCancelled {
            needsCycle = false
            await publishNotice()
            do {
                if try await withCatalog({ try await runCycle() }), wantsRest { startRest() }
            } catch { await report(error) }
            phases.catalog = nil
            await publishProgress()
        }
        cycle = nil
        if needsCycle {
            // Asked for after this one was cancelled.
            startCycle()
        } else if !Task.isCancelled {
            if timer == nil { schedule(after: configuration.interval) }
        }
        // It may have brought files that another device is uploading. Not after `stop`, which has just ended the questions.
        if !Task.isCancelled {
            watchElsewhere()
            watchCatalog()
        }
    }

    private func startRest() {
        (wantsRest, needsRest) = (false, true)
        if rest == nil { rest = Task { await runRests() } }
    }

    private func runRests() async {
        while needsRest, !Task.isCancelled {
            needsRest = false
            (refusedInRest, phases.rest) = ([], .fetching)
            await SyncLane.run(.rest(suspensions: cycleSuspensions)) {
                do { try await runRest() } catch { await report(error) }
            }
            phases.rest = nil
            await publishProgress()
        }
        phases.rest = nil
        rest = nil
        // Asked for after this one was cancelled.
        if needsRest { startRest() }
    }

    /// After a cycle or what follows it.
    private func publishProgress() async {
        await publishNotice()
        await endDeletedUploads()
        await showFilesForWiFi()
        let waiting = try? await store.waiting()
        let hasFilesToFinish = await hasFilesToFinish()
        publisher.update {
            ($0.phase, $0.hasFilesToFinish) = (phase, hasFilesToFinish)
            if let waiting { ($0.waitingChanges, $0.waitingBytes) = waiting }
        }
    }

    private var phase: SyncState.Phase { phases.catalog ?? phases.rest ?? (needsRest ? .fetching : .idle) }

    private func show(_ new: SyncState.Phase) {
        if case .rest = SyncLane.current { phases.rest = new } else { phases.catalog = new }
        publisher.update { $0.phase = phase }
    }

    private func hasFilesToFinish() async -> Bool {
        let files = try? await store.contentsToComplete()
        return files?.contains { recordNames[$0] != nil } ?? false
    }

    /// Files deleted while nothing of them was being sent.
    private func endDeletedUploads() async {
        // Read first, so that a file whose upload begins meanwhile is not taken for a deleted one.
        let shown = publisher.uploading
        guard !shown.isEmpty, let left = try? await store.unconfirmedContents() else { return }
        publisher.end(Array(shown.subtracting(left)))
    }

    /// The catalog. Returns whether the account and the zones are those of the vault and everything was fetched.
    private func runCycle() async throws -> Bool {
        refusedInCycle = []
        cycleSuspensions = try await store.suspensions
        publisher.update { $0.failure = nil }
        show(.fetching)
        // Otherwise it has stopped the transfers too.
        guard try await checkAccount(), try await checkZones() else { return false }
        publisher.setStop(nil)
        await subscribeIfNeeded()
        var failure: (any Error)?
        do {
            try await fetchCatalog()
            show(.applying)
            if try await applyInbox() { catalogIsCurrent() }
            try await expireTrash()
            publisher.update { $0.loadedItems = nil }
        } catch  where Self.leavesSending(error) {
            // The other devices need the changes made here all the same. A conflict waits in the inbox.
            failure = error
        }
        try Task.checkCancellation()

        show(.sending)
        let isRetryDue = fullSince.map { now().timeIntervalSince($0) >= configuration.fullStorageRetry } ?? true
        mayUpload = triesFullStorage || isRetryDue
        triesFullStorage = false
        isProbing = isStorageFull
        do {
            // A change made on another device matters also when nothing can be saved.
            try await exchangeHeaderIfNeeded(saves: mayUpload)
            if mayUpload { try await sendEntries() }
        } catch CloudError.storageFull {
            setStorageFull(true)
            mayUpload = false
        }
        // Without the fetch a newer restore might not be known.
        if let failure { throw failure }
        try await sendDeletions()
        try await checkNotSuspended()
        return true
    }

    private static func leavesSending(_ error: any Error) -> Bool {
        if let error = error as? CloudError { return !error.stopsSync }
        return !(error is CancellationError)
    }

    /// What follows the catalog. However long it takes, the next cycles do not wait for it.
    private func runRest() async throws {
        try await checkNotSuspended()
        try Task.checkCancellation()
        startDownloads()
        // First, because the other devices wait for the finished files.
        show(.sending)
        try await sendIfPossible { try await completeContents() }
        show(.fetching)
        try await fetchThumbnails()
        show(.sending)
        try await sendIfPossible { try await sendThumbnails() }
        if try await removeDeletedContent(), !Task.isCancelled {
            // The other devices learn about it from the entries, and there may be space again.
            triesFullStorage = isStorageFull
            startCycle()
        }
        try await deleteThumbnails()
        try await checkNotSuspended()
        // The uploads are a task of their own, which a cancellation of this one would not end.
        try Task.checkCancellation()
        // After a loss first, because iCloud may already have the content from another device.
        let isCheckDue = vault == nil ? false : try await store.isCheckDue()
        if isCheckDue, try await !checkConfirmations(ifSuspensionsAre: suspensions) { return }
        if mayUpload {
            mayTransfer = true
            startUploads()
        } else if cloud.backgroundUploads != nil, try await !store.handovers().isEmpty {
            // Deletions that free the storage may wait for them.
            startUploads(sends: false)
        }
        if !isCheckDue { _ = try await checkConfirmations(ifSuspensionsAre: suspensions) }
    }

    private func sendIfPossible(_ work: () async throws -> Void) async throws {
        guard mayUpload else { return }
        do { try await work() } catch CloudError.storageFull {
            setStorageFull(true)
            mayUpload = false
        }
    }

    /// Before the confirmations are suspended. Its late answers would be refused anyway. Not by itself, because it still
    /// has to report why.
    func cancelRest() {
        if case .rest = SyncLane.current { return needsRest = false }
        needsRest = false
        rest?.cancel()
    }

    func forgetRecordNames() { recordNames = [:] }

    /// An upload may find out during the cycle that the account or a zone is gone. The next cycle starts by checking them.
    private func checkNotSuspended() async throws {
        if try await store.suspensions != suspensions { throw CancellationError() }
    }

    /// Shows what ended a cycle or the uploads. The next cycle tries again.
    func report(_ error: any Error) async {
        switch error {
        case is CancellationError: break
        case CloudError.storageFull: setStorageFull(true)
        case CloudError.notSignedIn: await stopSync(.noAccount)
        case CloudError.zoneMissing, CloudError.zoneDeletedByUser: await stopSync(.removedFromCloud)
        case StorageError.wrongVaultKey:
            await stopSync(.otherVault)
            do { try await store.rejectFirstSync() } catch { publisher.update { $0.failure = .other } }
        case let error as CloudError:
            publisher.update { $0.failure = .cloud(code: error.code) }
            retryLater()
        case let error as StorageError: publisher.update { $0.failure = .storage(error) }
        default: publisher.update { $0.failure = .other }
        }
    }

    /// The confirmations may not hold now, so nothing may be released from this device.
    func stopSync(_ reason: SyncState.Pause) async {
        mayTransfer = false
        cancelRest()
        cancelUploads()
        cancelDownloads(because: reason.requestError)
        await cancelHandovers()
        publisher.setStop(reason)
        do { try await store.suspendConfirmations() } catch { publisher.update { $0.failure = .other } }
    }

    var isStorageFull: Bool { fullSince != nil }

    func setStorageFull(_ isFull: Bool) {
        fullSince = isFull ? now() : nil
        publisher.setStorageFull(isFull)
    }
}

// MARK: - Sending

extension SyncEngine {
    func limit(in zone: CloudZone) -> Int { isProbing ? 1 : batchLimit(in: zone) }

    func batchLimit(in zone: CloudZone) -> Int { min(batchLimits[zone] ?? .max, configuration.maxBatchRecords) }

    private func sendEntries() async throws {
        var position: Int64 = 0
        while true {
            let waiting = try await store.nextEntries(
                after: position, limit: limit(in: .catalog), maxBytes: configuration.maxBatchBytes)
            guard let last = waiting.last else { break }
            let records = await withContent(waiting).filter { !refused.contains($0.name) }
            if records.isEmpty {
                position = last.sequence
            } else {
                try await send(records)
                await countWaitingChanges()
            }
        }
        if let vault, let names = try? await vault.recordNames(of: store.unconfirmedContents()) { recordNames = names }
        // Refused ones, and all after the zone was lost.
        let new = try await store.newEntries()
        recordNames = recordNames.filter { !new.contains($0.value) }
        newContents = newContents.filter { new.contains($0.key) }
    }

    /// Only the key tells a file from a folder, so after a lock without new entries that are not in `newContents`.
    private func withContent(_ records: [OutgoingRecord]) async -> [OutgoingRecord] {
        let new = Set(records.filter { $0.content == nil && newContents[$0.name] == nil }.map(\.name))
        if !new.isEmpty, let contents = try? await vault?.initialContent(ofRecords: new) {
            newContents.merge(contents) { $1 }
        }
        return records.compactMap { record in
            var record = record
            record.content = record.content ?? newContents[record.name]
            return record.content == nil ? nil : record
        }
    }

    /// Returns the new system fields of what iCloud has now. A newer version from there waits in the inbox.
    func deliver(_ records: [OutgoingRecord]) async throws -> [String: Data] {
        try await store.willSend(records)
        let answer = try await save(records, in: .catalog)
        var confirmed = answer.saved
        touched.formUnion(records.map(\.name))
        for record in records {
            guard let conflict = answer.conflicts[record.name], let entry = ReceivedEntry(conflict) else { continue }
            if entry.sealed == record.sealed, entry.content == record.content {
                // Our own, whose response was lost.
                confirmed[record.name] = entry.systemFields
            } else {
                try await store.receiveConflict(entry)
                if vault != nil, !Task.isCancelled { startCycle() }
            }
        }
        return confirmed
    }

    func send(_ records: [OutgoingRecord], completing contents: [String: FileID] = [:]) async throws {
        let confirmed = try await deliver(records)
        try await store.confirm(records, systemFields: confirmed, contents: contents, ifSuspensionsAre: suspensions)
        let completed = contents.filter { confirmed[$0.key] != nil }.map(\.value)
        guard !completed.isEmpty else { return }
        publisher.end(completed)
        publisher.update { $0.finishedFiles += completed.count }
        try await checkNotSuspended()
        // Only bookkeeping, which is done again at the next opportunity.
        try? await vault?.enforceCacheLimit()
    }

    /// Each is sent as a new record first. When iCloud has another one, the store decides which of them stays.
    private func sendThumbnails() async throws {
        var position: Int64 = 0
        /// The versions in iCloud that are to be replaced.
        var bases: [String: Data] = [:]
        while true {
            let waiting = try await store.nextThumbnails(
                after: position, limit: limit(in: .thumbnails), maxBytes: configuration.maxBatchBytes)
            guard let last = waiting.last else { return }
            var records = waiting.filter { !refused.contains($0.name) }
            if records.isEmpty {
                position = last.sequence
                continue
            }
            for index in records.indices { records[index].systemFields = bases[records[index].name] }
            let first = try await store.willSendThumbnails(records)
            let (saved, conflicts) = try await save(records, in: .thumbnails)
            try await store.confirm(records, systemFields: saved, ifSuspensionsAre: suspensions)
            guard !conflicts.isEmpty else { continue }
            let received = conflicts.values.reduce(into: [FileID: Data]()) { received, record in
                if let id = FileID(hex: record.name) { received[id] = record.sealed }
            }
            let (kept, hasReplaced) = try await store.resolveThumbnails(
                received, insteadOf: records, first: first, ifSuspensionsAre: suspensions)
            for id in kept { bases[id.hex] = conflicts[id.hex]?.systemFields }
            if hasReplaced { publisher.update { $0.replacedThumbnailVersion += 1 } }
        }
    }

    /// Saves one batch. What is in neither part of the answer is sent again, or is in `refused` until the next cycle.
    private func save(
        _ records: [OutgoingRecord], in zone: CloudZone
    ) async throws -> (saved: [String: Data], conflicts: [String: CloudRecord]) {
        let cloud = cloud
        let batch = records.map {
            CloudRecord(name: $0.name, sealed: $0.sealed, content: $0.content, systemFields: $0.systemFields)
        }
        var results: [String: Result<Data, CloudError>] = [:]
        do {
            results = try await request {
                let results = try await cloud.save(batch, in: zone, policy: .ifServerRecordUnchanged)
                // Waiting or a decision may be asked for with a single record too.
                for case .failure(let error) in results.values where error.stopsSync || error.asksToWait { throw error }
                return results
            }
        } catch CloudError.tooLarge where records.count > 1 {
            batchLimits[zone] = records.count / 2
            return ([:], [:])
        } catch let error as CloudError where !error.stopsSync {
            for record in records { results[record.name] = .failure(error) }
        }
        try await checkAccountCounts()

        var saved: [String: Data] = [:]
        var conflicts: [String: CloudRecord] = [:]
        var wrong: [String: CloudError] = [:]
        for (name, result) in results {
            switch result {
            case .success(let fields): saved[name] = fields
            case .failure(.conflict(let record)): conflicts[name] = record
            case .failure(.refusedWithBatch): break
            case .failure(let error): wrong[name] = error
            }
        }
        // Without a record to blame the same batch would be refused forever.
        if saved.isEmpty, conflicts.isEmpty, wrong.isEmpty {
            for record in records { wrong[record.name] = .refusedWithBatch }
        }
        if case .rest = SyncLane.current {
            refusedInRest.formUnion(wrong.keys)
        } else {
            refusedInCycle.formUnion(wrong.keys)
        }
        if let error = wrong.values.first {
            publisher.update { $0.failure = .cloud(code: error.code) }
            retryLater()
        }
        if !saved.isEmpty { isProbing = false }
        return (saved, conflicts)
    }
}
