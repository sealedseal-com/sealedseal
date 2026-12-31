import Foundation
import SealedSealCore
import SealedSealStorage
import Synchronization

public struct SyncConfiguration: Sendable {
    public var parallelUploads = 6
    public var parallelDownloads = 3
    /// Where the system goes on with uploads without the app: how many chunks one operation carries and how many
    /// operations are handed over at once. Together 4 GiB.
    public var handedChunks = 16
    public var handedOperations = 64
    /// How many of them are left for files that need not wait for Wi-Fi.
    public var reservedOperations = 8
    /// Content of more bytes is large.
    public var largeFile: Int64 = 50_000_000
    /// At the start, see `SyncEngine.setLargeFilesWaitForWiFi`.
    public var largeFilesWaitForWiFi = false
    public var maxBatchRecords = 200
    public var maxBatchBytes = 1_000_000
    /// Seconds from the last local change to the cycle that sends it.
    public var changeDelay = 2.0
    /// Seconds between cycles when nothing happens.
    public var interval = 900.0
    /// Seconds after which a full storage is tried again without the user.
    public var fullStorageRetry = 3600.0
    /// Seconds without progress of any chunk in the same direction after which one is given up and transferred again. More
    /// than the 60 seconds after which CloudKit itself should report a dead connection, so that its reason comes first.
    public var stallLimit = 120.0
    /// Seconds without an answer after which any other request is given up and repeated.
    public var answerLimit = 300.0
    /// Bytes that downloads leave free on this device.
    public var freeSpaceReserve: Int64 = 100_000_000
    /// Seconds between the questions about what other devices are uploading, and how many requests of `maxBatchRecords`
    /// chunks one question may take.
    public var elsewhereInterval = 20.0
    public var elsewhereRequests = 3
    /// Seconds without a new chunk after which such an upload is shown as standing. An iPhone hands over 64 MB at once and
    /// their records may appear together, which takes three minutes at 3 Mbit/s.
    public var elsewherePatience = 180.0

    public init() {}
}

/// Keeps the vault and iCloud in step: fetches, applies and sends changes in one cycle at a time, and transfers content
/// next to it. Works also while the vault is locked, as far as it can without the key.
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
        didSet { if vault !== oldValue { forgetElsewhere() } }
    }
    private(set) var onChange: @Sendable (CatalogChanges) -> Void = { _ in }
    /// Of the files being uploaded whose entries iCloud has, so that they can be completed also after the vault locks.
    /// Only in memory.
    private(set) var recordNames: [FileID: String] = [:]

    private(set) var cycle: Task<Void, Never>?
    var needsCycle = false
    /// The vault no longer belongs to iCloud, so no cycle may start.
    var hasLeft = false
    private var timer: Task<Void, Never>?
    var uploads: Task<Void, Never>?
    var needsUploads = false
    var hasConfirmedChunk = false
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

    /// Of the confirmations in the store when this cycle began.
    var suspensions = 0
    /// Records the server refused in this cycle.
    private(set) var refused: Set<String> = []
    /// Smaller batches the server asked for.
    var batchLimits: [CloudZone: Int] = [:]
    private var fullSince: Date?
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
    }

    /// To be called after each change of the vault.
    public func vaultChanged() { schedule(after: configuration.changeDelay) }

    /// Waits until nothing runs; what failed or cannot be sent now does not count.
    public func waitUntilIdle() async {
        while let task = cycle ?? uploads ?? downloads { await task.value }
    }

    /// Ends all requests. What was not confirmed is sent again later, also by another engine.
    public func stop() async {
        timer?.cancel()
        timer = nil
        (needsCycle, needsUploads, mayTransfer) = (false, false, false)
        for task in [cycle, uploads] { task?.cancel() }
        cancelDownloads(because: CancellationError())
        await stopWatchingElsewhere()
        await waitUntilIdle()
    }

    // MARK: Cycles

    /// Without waiting for it, and without trying a full storage before its time.
    public func startCycle() {
        guard !hasLeft else { return }
        timer?.cancel()
        timer = nil
        needsCycle = true
        if cycle == nil { cycle = Task { await runCycles() } }
    }

    private func schedule(after seconds: Double) {
        timer?.cancel()
        timer = Task { [weak self, sleep] in
            guard (try? await sleep(seconds)) != nil, !Task.isCancelled else { return }
            await self?.startCycle()
        }
    }

    private func runCycles() async {
        while needsCycle, !Task.isCancelled {
            needsCycle = false
            await publishNotice()
            do { try await runCycle() } catch { await report(error) }
            await publishNotice()
            await endDeletedUploads()
            await showFilesForWiFi()
            let waiting = try? await store.waiting()
            let hasFilesToFinish = await hasFilesToFinish()
            publisher.update {
                ($0.phase, $0.hasFilesToFinish) = (.idle, hasFilesToFinish)
                if let waiting { ($0.waitingChanges, $0.waitingBytes) = waiting }
            }
        }
        cycle = nil
        if needsCycle {
            // Asked for after this one was cancelled.
            startCycle()
        } else if !Task.isCancelled, timer == nil {
            // A timer set during the cycle belongs to a change it may have missed.
            schedule(after: configuration.interval)
        }
        // It may have brought files that another device is uploading. Not after `stop`, which has just ended the questions.
        if !Task.isCancelled { watchElsewhere() }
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

    private func runCycle() async throws {
        refused = []
        suspensions = try await store.suspensions
        publisher.update { ($0.phase, $0.failure) = (.fetching, nil) }
        // Otherwise it has stopped the transfers too.
        guard try await checkAccount(), try await checkZones() else { return }
        publisher.setStop(nil)
        // Before the fetch, so that no change falls between them. Without it changes come with the regular cycle.
        if !isSubscribed { isSubscribed = (try? await cloud.subscribe()) != nil }
        try await fetchCatalog()
        publisher.update { $0.phase = .applying }
        try await applyInbox()
        try await expireTrash()
        try Task.checkCancellation()
        startDownloads()
        publisher.update { ($0.phase, $0.loadedItems) = (.fetching, nil) }
        try await fetchThumbnails()

        publisher.update { $0.phase = .sending }
        let isRetryDue = fullSince.map { now().timeIntervalSince($0) >= configuration.fullStorageRetry } ?? true
        var mayUpload = triesFullStorage || isRetryDue
        triesFullStorage = false
        isProbing = isStorageFull
        do {
            // A change made on another device matters also when nothing can be saved.
            try await exchangeHeaderIfNeeded(saves: mayUpload)
            if mayUpload {
                try await sendEntries()
                try await sendThumbnails()
                try await completeContents()
            }
        } catch CloudError.storageFull {
            setStorageFull(true)
            mayUpload = false
        }
        try await sendDeletions()
        if try await removeDeletedContent(), !Task.isCancelled {
            // The other devices learn about it from the entries, and there may be space again.
            needsCycle = true
            triesFullStorage = isStorageFull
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
        case let error as CloudError: publisher.update { $0.failure = .cloud(code: error.code) }
        case let error as StorageError: publisher.update { $0.failure = .storage(error) }
        default: publisher.update { $0.failure = .other }
        }
    }

    /// The confirmations may not hold now, so nothing may be released from this device.
    func stopSync(_ reason: SyncState.Pause) async {
        mayTransfer = false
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

// MARK: - Receiving

extension SyncEngine {
    /// The first pages of a joined vault are applied at once, so that it can be used before the last one arrives.
    private func fetchCatalog() async throws {
        let loaded = try await store.joinedItemCount()
        publisher.update { $0.loadedItems = loaded }
        let afterPage = {
            guard loaded != nil else { return }
            try await self.applyInbox()
            let loaded = try await self.store.joinedItemCount()
            self.publisher.update { $0.loadedItems = loaded }
        }
        try await fetch(.catalog, afterPage: afterPage) { records in
            var header: Data?
            var entries: [ReceivedEntry] = []
            for record in records {
                if record.name == SyncStore.headerName {
                    header = record.sealed
                } else if let entry = ReceivedEntry(record) {
                    entries.append(entry)
                }
            }
            return .catalog(entries: entries, header: header)
        }
        if loaded != nil { try await store.finishFetchingJoinedVault() }
    }

    private func fetchThumbnails() async throws {
        try await fetch(.thumbnails) { records in
            .thumbnails(
                records.reduce(into: [:]) { thumbnails, record in
                    if let id = FileID(hex: record.name) { thumbnails[id] = record.sealed }
                })
        }
    }

    /// Records deleted in iCloud are ignored, because a deletion is a record of our own.
    private func fetch(
        _ zone: CloudZone, afterPage: () async throws -> Void = {},
        _ changes: ([CloudRecord]) throws -> ReceivedPage.Changes
    ) async throws {
        let cloud = cloud
        var token = try await store.token(of: zone)
        while true {
            do {
                let page = try await request { [token] in try await cloud.changes(in: zone, since: token) }
                try await store.receive(ReceivedPage(changes: try changes(page.records), token: page.token))
                if zone == .thumbnails, !page.records.isEmpty { publisher.update { $0.thumbnailVersion += 1 } }
                try await afterPage()
                guard page.hasMore else { return }
                token = page.token
            } catch CloudError.tokenExpired where token != nil {
                token = nil
            }
        }
    }

    func applyInbox() async throws {
        guard let vault else { return }
        do {
            let changes = try await vault.applyInbox()
            if !changes.isEmpty { onChange(changes) }
        } catch StorageError.closed {
            // Locked meanwhile; the inbox waits.
            if self.vault === vault { self.vault = nil }
        }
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
            }
        }
        if let vault, let names = try? await vault.recordNames(of: store.unconfirmedContents()) { recordNames = names }
        // Refused ones, and all after the zone was lost.
        let new = try await store.newEntries()
        recordNames = recordNames.filter { !new.contains($0.value) }
    }

    /// Without new entries while the vault is locked, because only the key tells a file from a folder.
    private func withContent(_ records: [OutgoingRecord]) async -> [OutgoingRecord] {
        let new = Set(records.filter { $0.content == nil }.map(\.name))
        let contents = new.isEmpty ? nil : try? await vault?.initialContent(ofRecords: new)
        return records.compactMap { record in
            var record = record
            record.content = record.content ?? contents?[record.name]
            return record.content == nil ? nil : record
        }
    }

    /// Returns the new system fields of what iCloud has now. A newer version from there waits in the inbox.
    func deliver(_ records: [OutgoingRecord]) async throws -> [String: Data] {
        try await store.willSend(records)
        let answer = try await save(records, in: .catalog)
        var confirmed = answer.saved
        for record in records {
            guard let conflict = answer.conflicts[record.name], let entry = ReceivedEntry(conflict) else { continue }
            if entry.sealed == record.sealed, entry.content == record.content {
                // Our own, whose response was lost.
                confirmed[record.name] = entry.systemFields
            } else {
                try await store.receiveConflict(entry)
                if vault != nil, !Task.isCancelled { needsCycle = true }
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
        try await checkNotSuspended()
        // Only bookkeeping, which is done again at the next opportunity.
        try? await vault?.enforceCacheLimit()
    }

    private func sendThumbnails() async throws {
        var position: Int64 = 0
        while true {
            let waiting = try await store.nextThumbnails(
                after: position, limit: limit(in: .thumbnails), maxBytes: configuration.maxBatchBytes)
            guard let last = waiting.last else { return }
            let records = waiting.filter { !refused.contains($0.name) }
            if records.isEmpty {
                position = last.sequence
            } else {
                let saved = try await save(records, in: .thumbnails).saved
                try await store.confirm(records, systemFields: saved, ifSuspensionsAre: suspensions)
            }
        }
    }

    private func deleteThumbnails() async throws {
        while true {
            let names = try await store.thumbnailsToDelete(limit: batchLimit(in: .thumbnails))
            if names.isEmpty { return }
            try await delete(names.map(\.name), in: .thumbnails)
            try await store.confirm(
                names, systemFields: Dictionary(uniqueKeysWithValues: names.map { ($0.name, Data()) }),
                ifSuspensionsAre: suspensions)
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
        // Thumbnails never change, so they need no versions.
        let policy = zone == .catalog ? SavePolicy.ifServerRecordUnchanged : .allKeys
        var results: [String: Result<Data, CloudError>] = [:]
        do {
            results = try await request {
                let results = try await cloud.save(batch, in: zone, policy: policy)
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
        refused.formUnion(wrong.keys)
        if let error = wrong.values.first { publisher.update { $0.failure = .cloud(code: error.code) } }
        if !saved.isEmpty { isProbing = false }
        return (saved, conflicts)
    }
}

extension ReceivedEntry {
    /// `nil` for a record that did not come from the server.
    init?(_ record: CloudRecord) {
        guard let systemFields = record.systemFields else { return nil }
        self.init(name: record.name, sealed: record.sealed, content: record.content ?? 0, systemFields: systemFields)
    }
}

extension CloudError {
    /// Nothing more can be sent, whatever it is.
    var stopsSync: Bool {
        switch self {
        case .storageFull, .notSignedIn, .zoneMissing, .zoneDeletedByUser: true
        default: false
        }
    }

    fileprivate var asksToWait: Bool {
        switch self {
        case .offline, .stalled, .throttled: true
        default: false
        }
    }

    /// The code of `CKError`, for the message.
    public var code: Int {
        switch self {
        case .offline, .stalled: 4
        case .throttled: 7
        case .storageFull: 25
        case .tooLarge: 27
        case .notSignedIn: 9
        case .tokenExpired: 21
        case .zoneMissing: 26
        case .zoneDeletedByUser: 28
        case .conflict: 14
        case .notFound: 11
        case .other(let code): code
        }
    }
}
