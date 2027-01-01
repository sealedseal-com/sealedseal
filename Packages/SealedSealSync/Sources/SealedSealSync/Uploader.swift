import Foundation
import SealedSealCore
import SealedSealStorage

/// The next chunks to send, file by file in the order of import.
struct UploadQueue {
    /// Which files it has: those that may be sent over any network, or those that wait for Wi-Fi.
    var allowsCellular = true
    var item: UploadItem?
    var chunks: ArraySlice<Int> = []
    var position: Int64 = 0
}

extension SyncEngine {
    /// Uploads run next to the cycles. Those already running then look for files from the first one again. Without `sends`
    /// they only settle the operations handed over before, unless others already run.
    func startUploads(sends: Bool = true) {
        // The system goes on with what it has got, so there is nothing to pause.
        guard !isPaused || cloud.backgroundUploads != nil else { return }
        if sends || uploads == nil { maySend = sends }
        needsUploads = true
        uploadSignal?.yield()
        if uploads == nil {
            (hasFailedChunk, uploads) = (false, Task { await SyncLane.run(nil) { await runUploads() } })
        }
    }

    func cancelUploads() {
        needsUploads = false
        uploads?.cancel()
    }

    private func runUploads() async {
        hasConfirmedChunk = false
        while needsUploads, !Task.isCancelled {
            needsUploads = false
            do {
                if let background = cloud.backgroundUploads {
                    try await handOverWaiting(to: background)
                } else {
                    try await uploadWaiting()
                }
                // What was refused says nothing about the storage.
                if maySend, !isRefusedWithoutWiFi { setStorageFull(false) }
            } catch {
                if error as? CloudError == .storageFull { maySend = false }
                await report(error)
            }
        }
        uploads = nil
        // Asked for after these were cancelled.
        if needsUploads { return startUploads(sends: maySend) }
        if !hasFailedChunk, !publisher.hasFailure, !Task.isCancelled { forgetFailedAttempts() }
        if hasConfirmedChunk, !Task.isCancelled { startCycle() }
    }

    private func uploadWaiting() async throws {
        var queue = UploadQueue()
        try await withThrowingTaskGroup(of: Void.self) { group in
            var running = 0
            while true {
                // What was asked for after the cancellation is for the next uploads.
                try Task.checkCancellation()
                if needsUploads {
                    // From the first file again, so that a chunk that failed goes before new files.
                    needsUploads = false
                    queue = UploadQueue()
                }
                // A full storage is tried with one chunk.
                let limit = isStorageFull ? 1 : configuration.parallelUploads
                while running < limit, let next = try await nextChunk(&queue) {
                    handedChunks.insert(Handover.Chunk(next.index, of: next.item.id))
                    group.addTask { try await self.upload(next.index, of: next.item) }
                    running += 1
                }
                guard try await group.next() != nil else { return }
                running -= 1
            }
        }
    }

    func nextChunk(_ queue: inout UploadQueue) async throws -> (item: UploadItem, index: Int)? {
        while true {
            if let item = queue.item, let index = queue.chunks.popFirst() { return (item, index) }
            queue.item = nil
            // Read first, because a chunk may be confirmed while the store is asked.
            let handed = handedChunks
            guard let item = try await store.nextUpload(after: queue.position) else { return nil }
            queue.position = item.position
            // Its entry goes first. The cycle that sends it starts the uploads again.
            guard try await isEntryConfirmed(of: item.id) else { continue }
            let isForWiFi = try await !filesForWiFi(among: [item.id]).isEmpty
            guard isForWiFi != queue.allowsCellular else { continue }
            let chunks = item.chunks.filter { !handed.contains(Handover.Chunk($0, of: item.id)) }
            // Those already on their way keep their progress.
            if chunks.count == item.chunks.count || !publisher.uploading.contains(item.id) { publisher.begin(item) }
            (queue.item, queue.chunks) = (item, chunks[...])
        }
    }

    /// Without the key nothing tells which entry belongs to the file, so then no new entry may wait at all.
    private func isEntryConfirmed(of id: FileID) async throws -> Bool {
        if recordNames[id] != nil { return true }
        guard vault == nil else { return false }
        return try await store.newEntries().isEmpty
    }

    /// `SyncStore.suspensions` for a chunk about to be transferred. A stop of the sync first cancels the transfers and then
    /// raises the number, so with the old one the store refuses the answer, and with the new one this throws.
    func currentSuspensions() async throws -> Int {
        let suspensions = try await store.suspensions
        try Task.checkCancellation()
        return suspensions
    }

    /// Throws only what stops all uploads. A chunk that failed otherwise waits for the next cycle.
    private func upload(_ index: Int, of item: UploadItem) async throws {
        let (id, cloud, publisher) = (item.id, cloud, publisher)
        chunkStarts(of: id)
        defer {
            handedChunks.remove(Handover.Chunk(index, of: id))
            chunkEnds(of: id)
        }
        do {
            let suspensions = try await currentSuspensions()
            let file = try await store.uploadFile(index, of: id)
            try await transfer(.up, of: id) { progress in
                try await cloud.saveChunk(file, name: Self.chunkName(index, of: id)) {
                    publisher.setProgress($0, of: index, in: id)
                    progress($0)
                }
            }
            try await store.confirmChunk(index, of: id, ifSuspensionsAre: suspensions)
        } catch StorageError.itemNotFound, StorageError.contentNotLocal {
            // Deleted meanwhile, or lost on this device.
            return publisher.end([id])
        } catch let error as CloudError where !error.stopsSync {
            // The file may have been deleted while it was being read.
            guard (try? await store.uploadFile(index, of: id)) != nil else { return publisher.end([id]) }
            publisher.setProgress(nil, of: index, in: id)
            hasFailedChunk = true
            publisher.update { $0.failure = .cloud(code: error.code) }
            return retryLater()
        }
        publisher.confirm(index, of: id)
        chunkConfirmed(of: id)
        setStorageFull(false)
    }
}
