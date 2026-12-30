import Foundation
import SealedSealCore
import SealedSealStorage
import Synchronization

public struct SyncConfiguration: Sendable {
    public var parallelUploads = 6
    public var parallelDownloads = 3
    public var maxBatchRecords = 200
    public var maxBatchBytes = 1_000_000
    /// Seconds from the last local change to the cycle that sends it.
    public var changeDelay = 2.0
    /// Seconds between cycles when nothing happens.
    public var interval = 900.0
    /// Seconds after which a full storage is tried again without the user.
    public var fullStorageRetry = 3600.0
    /// Bytes that downloads leave free on this device.
    public var freeSpaceReserve: Int64 = 100_000_000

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
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (Double) async throws -> Void
    /// `nil` asks the storage.
    let freeBytes: (@Sendable () -> Int64?)?

    private(set) var vault: VaultStore?
    private(set) var onChange: @Sendable (CatalogChanges) -> Void = { _ in }
    /// Of the files being uploaded whose entries iCloud has, so that they can be completed also after the vault locks.
    /// Only in memory.
    private(set) var recordNames: [FileID: String] = [:]

    private var cycle: Task<Void, Never>?
    var needsCycle = false
    private var timer: Task<Void, Never>?
    var uploads: Task<Void, Never>?
    var needsUploads = false
    var hasConfirmedChunk = false
    /// How many chunks of each file are on their way, and the deleted files whose content waits for them.
    var sendingChunks: [FileID: Int] = [:]
    var awaitedChunks: Set<FileID> = []
    var downloads: Task<Void, Never>?
    var needsDownloads = false
    var downloadState = DownloadState()

    /// Of the confirmations in the store when this cycle began.
    private var suspensions = 0
    /// Records the server refused in this cycle.
    private(set) var refused: Set<String> = []
    /// Smaller batches the server asked for.
    var batchLimits: [CloudZone: Int] = [:]
    private var fullSince: Date?
    /// The user or the app asked for the cycle, so a full storage is tried too.
    private var triesFullStorage = false
    /// A full storage is tried with one record.
    private var isProbing = false

    /// `now`, `sleep` and `freeBytes` can be replaced in tests; `sleep` must end when its task is cancelled.
    public init(
        store: SyncStore, cloud: any CloudDatabase, configuration: SyncConfiguration = SyncConfiguration(),
        retry: RetryPolicy = RetryPolicy(), now: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (Double) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
        freeBytes: (@Sendable () -> Int64?)? = nil
    ) {
        self.store = store
        self.cloud = cloud
        self.configuration = configuration
        self.retry = retry
        self.now = now
        self.sleep = sleep
        self.freeBytes = freeBytes
    }

    public nonisolated var states: AsyncStream<SyncState> { publisher.states }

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
        (needsCycle, needsUploads) = (false, false)
        for task in [cycle, uploads] { task?.cancel() }
        cancelDownloads(because: CancellationError())
        await waitUntilIdle()
    }

    // MARK: Cycles

    /// Without waiting for it, and without trying a full storage before its time.
    public func startCycle() {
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
            do { try await runCycle() } catch { await report(error) }
            await endDeletedUploads()
            let waiting = try? await store.waiting()
            publisher.update {
                $0.phase = .idle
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
        suspensions = await store.suspensions
        publisher.update { ($0.phase, $0.failure) = (.fetching, nil) }
        // Otherwise it has stopped the transfers too.
        guard try await checkAccount(), try await checkZones() else { return }
        publisher.setStop(nil)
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
        if mayUpload {
            isProbing = isStorageFull
            do {
                try await sendHeader()
                try await sendEntries()
                try await sendThumbnails()
                try await completeContents()
            } catch CloudError.storageFull {
                setStorageFull(true)
                mayUpload = false
            }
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
        if mayUpload { startUploads() }
        if !isCheckDue { _ = try await checkConfirmations(ifSuspensionsAre: suspensions) }
    }

    func forgetRecordNames() { recordNames = [:] }

    /// An upload may find out during the cycle that the account or a zone is gone. The next cycle starts by checking them.
    private func checkNotSuspended() async throws {
        if await store.suspensions != suspensions { throw CancellationError() }
    }

    /// Repeats the request while waiting can help, and shows why it waits.
    func request<Value: Sendable>(_ operation: @Sendable () async throws -> Value) async throws -> Value {
        let publisher = publisher
        let waited = Mutex(0.0)
        defer { publisher.endWaiting() }
        return try await retry.run(
            onWait: { error, delay in
                let seconds = waited.withLock {
                    $0 += delay
                    return $0
                }
                publisher.setWaiting(because: error, for: seconds)
            }, operation)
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
        cancelUploads()
        cancelDownloads(because: reason.requestError)
        publisher.setStop(reason)
        do { try await store.suspendConfirmations() } catch { publisher.update { $0.failure = .other } }
    }

    var isStorageFull: Bool { fullSince != nil }

    func setStorageFull(_ isFull: Bool) {
        fullSince = isFull ? now() : nil
        publisher.setStorageFull(isFull)
    }
}

// MARK: - Account and zones

extension SyncEngine {
    private func checkAccount() async throws -> Bool {
        let cloud = cloud
        let account = try await request { try await cloud.accountID() }
        guard let known = try await store.account() else {
            try await store.bindAccount(account)
            return true
        }
        if known != account { await stopSync(.otherAccount) }
        return known == account
    }

    private func checkZones() async throws -> Bool {
        let cloud = cloud
        var found = try await request { try await cloud.zoneIDs() }
        let known = try await store.zoneIDs()
        if known.isEmpty {
            let missing = Set(CloudZone.allCases).subtracting(found.keys)
            if !missing.isEmpty {
                try await request { try await cloud.createZones(missing) }
                found = try await request { try await cloud.zoneIDs() }
            }
            guard found.count == CloudZone.allCases.count else { throw CloudError.zoneMissing }
            // Before anything of another vault is received.
            let record = try await request { try await cloud.record(SyncStore.headerName, in: .catalog) }
            if let record, try await CloudVault.decodedHeader(record).vaultID != store.vaultID() {
                throw StorageError.wrongVaultKey
            }
            try await store.startSync(in: found, sendsHeader: record == nil)
            return true
        }
        let lost = CloudZone.allCases.filter { found[$0] == nil || found[$0] != known[$0] }
        guard !lost.isEmpty else { return true }
        if found.count < CloudZone.allCases.count {
            await stopSync(.removedFromCloud)
            // Repeating it changes nothing.
            for zone in lost { try await store.zoneLost(zone) }
            return false
        }
        return try await adopt(found, insteadOf: lost)
    }

    /// The user has decided on another device to upload the vault again, or on this one, so nobody is asked. This device
    /// adds what it has.
    private func adopt(_ found: [CloudZone: Data], insteadOf lost: [CloudZone]) async throws -> Bool {
        let cloud = cloud
        cancelUploads()
        cancelDownloads(because: CloudError.zoneMissing)
        // What they still confirm belongs to the old zones.
        while let task = uploads ?? downloads { await task.value }
        try await store.suspendConfirmations()
        for zone in lost { try await store.zoneLost(zone) }
        let record = try await request { try await cloud.record(SyncStore.headerName, in: .catalog) }
        if let record, try await CloudVault.decodedHeader(record).vaultID != store.vaultID() {
            await stopSync(.otherVault)
            return false
        }
        try await store.adoptZones(found)
        suspensions = await store.suspensions
        return true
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
            var header: VaultHeader?
            var entries: [ReceivedEntry] = []
            for record in records {
                if record.name == SyncStore.headerName {
                    header = try JSONDecoder().decode(VaultHeader.self, from: record.sealed)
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
    private func limit(in zone: CloudZone) -> Int { isProbing ? 1 : batchLimit(in: zone) }

    func batchLimit(in zone: CloudZone) -> Int { min(batchLimits[zone] ?? .max, configuration.maxBatchRecords) }

    private func sendHeader() async throws {
        guard let header = try await store.nextHeader() else { return }
        let answer = try await save([header], in: .catalog)
        var confirmed = answer.saved
        if let conflict = answer.conflicts[header.name] {
            // The one in iCloud counts. A header of another vault is refused and ends the cycle before anything is sent.
            let received = try JSONDecoder().decode(VaultHeader.self, from: conflict.sealed)
            if let token = try await store.token(of: .catalog) {
                try await store.receive(ReceivedPage(changes: .catalog(entries: [], header: received), token: token))
            }
            confirmed[header.name] = conflict.systemFields
        }
        try await store.confirm([header], systemFields: confirmed)
    }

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

    /// The entries of files whose chunks are all confirmed. Several in one request and in random order, so that the server
    /// does not learn which entry belongs to which chunks.
    private func completeContents() async throws {
        var skipped: Set<FileID> = []
        while true {
            let ids = try await store.contentsToComplete().filter { !skipped.contains($0) }.shuffled()
            if ids.isEmpty { return }
            var records: [OutgoingRecord] = []
            var contents: [String: FileID] = [:]
            for id in ids.prefix(limit(in: .catalog)) {
                guard let name = recordNames[id], !refused.contains(name),
                    let record = try await store.completedEntry(name, of: id)
                else {
                    skipped.insert(id)
                    continue
                }
                records.append(record)
                contents[name] = id
            }
            if !records.isEmpty { try await send(records, completing: contents) }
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

    private func send(_ records: [OutgoingRecord], completing contents: [String: FileID] = [:]) async throws {
        let confirmed = try await deliver(records)
        guard
            try await store.confirm(
                records, systemFields: confirmed, contents: contents, ifSuspensionsAre: suspensions)
        else { throw CancellationError() }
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
                try await store.confirm(records, systemFields: try await save(records, in: .thumbnails).saved)
            }
        }
    }

    private func deleteThumbnails() async throws {
        while true {
            let names = try await store.thumbnailsToDelete(limit: batchLimit(in: .thumbnails))
            if names.isEmpty { return }
            try await delete(names.map(\.name), in: .thumbnails)
            try await store.confirm(
                names, systemFields: Dictionary(uniqueKeysWithValues: names.map { ($0.name, Data()) }))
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
        case .offline, .throttled: true
        default: false
        }
    }

    /// The code of `CKError`, for the message.
    public var code: Int {
        switch self {
        case .offline: 4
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
