import Foundation
import SealedSealCore
import SealedSealStorage

private struct ChunkID: Hashable {
    let file: FileID
    let index: Int
}

/// One chunk being downloaded, also for all who asked for it meanwhile.
private struct Load {
    let chunk: ChunkID
    let chunkSize: Int
    /// For a reader, not for the queue of the storage.
    let isRequested: Bool
}

/// The chunks a reader waits for.
private struct ChunkRequest {
    let file: FileID
    let indexes: [Int]
    let chunkSize: Int
    let priority: TransferPriority
    let continuation: CheckedContinuation<Void, any Error>
    var missing: Set<Int>
    /// Order of the requests.
    var number = 0

    func needs(_ chunk: ChunkID) -> Bool { chunk.file == file && missing.contains(chunk.index) }
}

/// What the downloads keep in memory. Files to be kept on this device wait in the storage, requests of readers only here.
struct DownloadState {
    fileprivate var requests: [UUID: ChunkRequest] = [:]
    fileprivate var requestCount = 0
    fileprivate var loading: Set<ChunkID> = []
    /// How many times in a row each chunk found no connection.
    fileprivate var offlineAttempts: [ChunkID: Int] = [:]
    /// Chunks that wait for the next cycle, unless a reader asks for them.
    fileprivate var failed: Set<ChunkID> = []
    /// A chunk ended all downloads that are running, so no other may start.
    fileprivate var isStopping = false
    /// Tells the running downloads that a chunk is finished or requested.
    fileprivate var signal: AsyncStream<Void>.Continuation?

    /// The file from the queue being downloaded, its chunks to load, and all files taken from the queue.
    fileprivate var item: DownloadItem?
    fileprivate var chunks: ArraySlice<Int> = []
    fileprivate var taken: Set<FileID> = []

    var waitingRequests: Int { requests.count }

    fileprivate func isRequested(_ chunk: ChunkID) -> Bool { requests.values.contains { $0.needs(chunk) } }

    /// The next chunk a reader waits for and nobody loads: by priority, then from the oldest request.
    fileprivate func nextRequested() -> Load? {
        let waiting = requests.values.sorted {
            ($1.priority.rawValue, $0.number) < ($0.priority.rawValue, $1.number)
        }
        for request in waiting {
            for index in request.indexes where request.missing.contains(index) {
                let chunk = ChunkID(file: request.file, index: index)
                if !loading.contains(chunk) {
                    return Load(chunk: chunk, chunkSize: request.chunkSize, isRequested: true)
                }
            }
        }
        return nil
    }
}

// MARK: - Requests

extension SyncEngine {
    /// Downloads the chunks that are not on this device and returns when all are. They go before everything with a lower
    /// priority that has not started, and a chunk already on the way is not loaded again. When the task is cancelled,
    /// those that have not started are not loaded.
    ///
    /// Throws `CloudError.offline` soon after it is clear that there is no connection, and other errors of the cloud that
    /// waiting does not solve; `StorageError.closed` when the vault locks, `.contentNotLocal` when the content is not
    /// complete in iCloud, `.contentDamaged` when iCloud lost the chunk, and `.diskFull`.
    public func requestChunks(_ indexes: [Int], of id: FileID, priority: TransferPriority) async throws {
        guard let vault else { throw StorageError.closed }
        let (missing, chunkSize) = try await vault.chunksToDownload(indexes, of: id)
        if missing.isEmpty { return }
        if let error = publisher.stop?.requestError { throw error }

        let key = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let request = ChunkRequest(
                    file: id, indexes: missing, chunkSize: chunkSize, priority: priority, continuation: continuation,
                    missing: Set(missing))
                add(request, as: key)
            }
        } onCancel: {
            Task { await self.cancelRequest(key) }
        }
    }

    private func add(_ request: ChunkRequest, as key: UUID) {
        // The vault may have locked since the checks. A later cancellation finds the request.
        if Task.isCancelled { return request.continuation.resume(throwing: CancellationError()) }
        guard vault != nil else { return request.continuation.resume(throwing: StorageError.closed) }
        var request = request
        downloadState.requestCount += 1
        request.number = downloadState.requestCount
        downloadState.requests[key] = request
        resumeDownloads()
        // The network may be back, and whoever waits for it holds the places of the others.
        if !downloadState.offlineAttempts.isEmpty { retry.tryNow() }
    }

    private func cancelRequest(_ key: UUID) {
        downloadState.requests.removeValue(forKey: key)?.continuation.resume(throwing: CancellationError())
    }

    /// Without `chunk` all requests.
    private func failRequests(for chunk: ChunkID? = nil, with error: any Error) {
        for (key, request) in downloadState.requests where chunk.map(request.needs) ?? true {
            downloadState.requests[key] = nil
            request.continuation.resume(throwing: error)
        }
    }

    /// Nothing requested can be stored without the vault.
    func endRequestsOfClosedVault() { failRequests(with: StorageError.closed) }
}

// MARK: - Downloads

extension SyncEngine {
    /// Downloads run next to the cycles. To be called by each cycle, which also tries again what failed.
    func startDownloads() {
        guard !isPaused else { return }
        downloadState.failed = []
        resumeDownloads()
    }

    private func resumeDownloads() {
        needsDownloads = true
        downloadState.signal?.yield()
        if downloads == nil { downloads = Task { await SyncLane.run(nil) { await runDownloads() } } }
    }

    func cancelDownloads(because error: any Error) {
        needsDownloads = false
        downloads?.cancel()
        failRequests(with: error)
    }

    private func runDownloads() async {
        while needsDownloads, !Task.isCancelled {
            needsDownloads = false
            do {
                try await downloadWaiting()
                try Task.checkCancellation()
                publisher.endDownloads()
                publisher.setDeviceFull(false)
                // A wrong chunk is in the queue again.
                if try await verifyDownloads() { needsDownloads = true }
            } catch {
                // Requests made after a cancellation are for the next downloads.
                guard !Task.isCancelled else { break }
                failRequests(with: error)
                if error as? StorageError == .diskFull {
                    publisher.setDeviceFull(true)
                } else {
                    await report(error)
                }
            }
        }
        downloads = nil
        if needsDownloads { resumeDownloads() }
    }

    private func downloadWaiting() async throws {
        let (signals, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        (downloadState.signal, downloadState.isStopping) = (signal, false)
        defer {
            downloadState.signal = nil
            (downloadState.item, downloadState.chunks, downloadState.taken) = (nil, [], [])
        }
        try await withThrowingDiscardingTaskGroup { group in
            var signals = signals.makeAsyncIterator()
            while !downloadState.isStopping {
                while downloadState.loading.count < max(1, configuration.parallelDownloads) {
                    guard let load = try await nextLoad() else { break }
                    downloadState.loading.insert(load.chunk)
                    group.addTask { try await self.run(load) }
                }
                // Also a request ends the wait, so that it does not wait for a chunk while a place is free.
                guard !downloadState.loading.isEmpty, await signals.next() != nil else { return }
            }
        }
    }

    private func nextLoad() async throws -> Load? {
        while true {
            if let load = downloadState.nextRequested() { return load }
            // Only what somebody waits for; the queue goes on after `resumeTransfers`.
            if isPaused { return nil }
            if let item = downloadState.item, let index = downloadState.chunks.popFirst() {
                let chunk = ChunkID(file: item.id, index: index)
                if downloadState.loading.contains(chunk) || downloadState.failed.contains(chunk) { continue }
                return Load(chunk: chunk, chunkSize: item.chunkSize, isRequested: false)
            }
            downloadState.item = nil
            guard let item = try await store.nextDownload(excluding: downloadState.taken) else {
                // One may have come during the `await`.
                return downloadState.nextRequested()
            }
            downloadState.taken.insert(item.id)
            (downloadState.item, downloadState.chunks) = (item, item.chunks[...])
            publisher.beginDownload(item)
        }
    }

    /// Throws only what stops all downloads. A chunk that failed otherwise waits for the next cycle.
    private func run(_ load: Load) async throws {
        let chunk = load.chunk
        defer {
            downloadState.loading.remove(chunk)
            downloadState.offlineAttempts[chunk] = nil
            downloadState.signal?.yield()
        }
        publisher.setDownload(0, of: chunk.index, in: chunk.file)
        do {
            try await download(load)
            publisher.finishDownload(of: chunk.index, in: chunk.file)
            for (key, request) in downloadState.requests where request.needs(chunk) {
                downloadState.requests[key]?.missing.remove(chunk.index)
                guard request.missing.count == 1 else { continue }
                downloadState.requests[key] = nil
                request.continuation.resume()
            }
        } catch {
            publisher.setDownload(nil, of: chunk.index, in: chunk.file)
            switch error {
            case is CancellationError:
                // Nobody waits for it any more, but the queue may still need it.
                if !Task.isCancelled { needsDownloads = true }
                return
            case StorageError.closed:
                if !Task.isCancelled { needsDownloads = true }
            case StorageError.itemNotFound:
                // Deleted, or not to be kept on this device any more.
                if !load.isRequested {
                    if downloadState.item?.id == chunk.file { downloadState.chunks = [] }
                    publisher.endDownload(chunk.file)
                }
            case StorageError.contentNotLocal:
                // Gone from iCloud; the open vault will tell whether it was deleted or is damaged.
                downloadState.failed.insert(chunk)
            case StorageError.contentDamaged:
                downloadState.failed.insert(chunk)
                await report(error)
            case let cloudError as CloudError where !cloudError.stopsSync:
                downloadState.failed.insert(chunk)
                await report(error)
            default:
                downloadState.isStopping = true
                throw error
            }
            failRequests(for: chunk, with: error)
        }
    }

    private func download(_ load: Load) async throws {
        let chunk = load.chunk
        // Stored since somebody asked for it.
        if try await store.isLocal(chunk.index, of: chunk.file) { return }
        try await checkFreeSpace(for: load)
        let suspensions = try await currentSuspensions()
        let file = try await loadFile(load)
        // What was not moved into the vault.
        defer { try? FileManager.default.removeItem(at: file) }
        // Not compared here: the vault may be busy, and until it stores the chunk everything may change.
        if let vault, load.isRequested || downloadState.isRequested(chunk) {
            try await vault.storeRequested(
                file, index: chunk.index, of: chunk.file, ifSuspensionsAre: suspensions)
        } else {
            try await store.storeDownloaded(
                file, index: chunk.index, of: chunk.file, ifSuspensionsAre: suspensions)
        }
    }

    private func checkFreeSpace(for load: Load) async throws {
        let free: Int64? = if let freeBytes { freeBytes() } else { await store.freeBytes() }
        let needed = Int64(downloadState.loading.count * load.chunkSize) + configuration.freeSpaceReserve
        if let free, free < needed { throw StorageError.diskFull }
    }

    /// A file is downloaded only when it is complete in iCloud, so a chunk missing there is a damage. But only when this
    /// still is the iCloud the vault belongs to.
    private func loadFile(_ load: Load) async throws -> URL {
        do { return try await requestFile(load) } catch CloudError.notFound {}
        do { return try await requestFile(load) } catch CloudError.notFound {
            guard try await cloud.accountID() == store.account() else {
                await stopSync(.otherAccount)
                throw CancellationError()
            }
            guard try await cloud.zoneIDs() == store.zoneIDs() else { throw CloudError.zoneMissing }
            try await checkIsNotDeleted(load.chunk)
            throw StorageError.contentDamaged(chunk: load.chunk.index)
        }
    }

    /// The chunks of a file deleted on another device may be gone before this one fetches the deletion, which is always
    /// in iCloud first. Throws `StorageError.itemNotFound` for a deleted file.
    private func checkIsNotDeleted(_ chunk: ChunkID) async throws {
        // Without the key nothing tells which entry belongs to the file.
        guard let vault else { throw StorageError.contentNotLocal(chunks: [chunk.index]) }
        guard let name = try await vault.recordNames(of: [chunk.file])[chunk.file] else {
            throw StorageError.itemNotFound
        }
        let cloud = cloud
        let record = try await request { try await cloud.record(name, in: .catalog) }
        if let entry = record.flatMap(ReceivedEntry.init) {
            try await store.receiveConflict(entry)
            _ = try await applyInbox()
        }
        _ = try await vault.item(chunk.file)
    }

    private func requestFile(_ load: Load) async throws -> URL {
        let (chunk, cloud, publisher) = (load.chunk, cloud, publisher)
        let recordStall = { @Sendable in await self.recordOffline(chunk) }
        return try await transfer(.down, of: chunk.file, onStall: recordStall) { progress in
            try await self.checkIsNeeded(load)
            do {
                return try await cloud.loadChunk("\(chunk.file.hex)-\(chunk.index)") {
                    publisher.setDownload($0, of: chunk.index, in: chunk.file)
                    progress($0)
                }
            } catch CloudError.offline {
                await self.recordOffline(chunk)
                throw CloudError.offline
            }
        }
    }

    private func checkIsNeeded(_ load: Load) throws {
        if load.isRequested, !downloadState.isRequested(load.chunk) { throw CancellationError() }
    }

    /// A reader does not wait for the network, only for one more attempt. All of them, because the others wait for the
    /// places of chunks that cannot be loaded now.
    private func recordOffline(_ chunk: ChunkID) {
        downloadState.offlineAttempts[chunk, default: 0] += 1
        if downloadState.offlineAttempts[chunk, default: 0] > 1 { failRequests(with: CloudError.offline) }
    }

    /// Returns whether any chunk was checked. Without the key they wait.
    private func verifyDownloads() async throws -> Bool {
        var hasChecked = false
        do {
            // In small batches, so that the vault can do other work, and only until somebody needs a chunk.
            while !needsDownloads, let vault, try await vault.verifyDownloaded(limit: 8) > 0 { hasChecked = true }
        } catch StorageError.closed {}
        return hasChecked
    }
}

extension SyncState.Pause {
    /// For the requests that cannot be answered while the sync is stopped.
    var requestError: CloudError {
        switch self {
        case .removedFromCloud: .zoneMissing
        default: .notSignedIn
        }
    }
}
