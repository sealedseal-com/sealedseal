import Foundation
import SealedSealCore
import SealedSealStorage

/// Permanent deletions: first the tombstones, and only after iCloud confirmed them the content. Needs the open vault;
/// what is left when it locks is found again in the next cycle.
extension SyncEngine {
    /// To be called right after a fetch and `applyInbox`, so that a newer restore is known.
    func expireTrash() async throws {
        guard let vault else { return }
        try await unlessLocked {
            let changes = try await vault.expireTrash()
            if !changes.isEmpty { onChange(changes) }
        }
    }

    /// Also with a full storage, because this is what frees it.
    func sendDeletions() async throws {
        guard let vault else { return }
        do {
            try await unlessLocked {
                // A request that is too large lowers the limit, one in conflict waits in the inbox, and one with a refused
                // record is skipped, so it always ends.
                while let request = try await vault.nextDeletion(limit: batchLimit(in: .catalog), skipping: refused) {
                    let confirmed = try await deliver(request.records)
                    try await vault.confirmDeletion(
                        request, systemFields: confirmed, ifSuspensionsAre: suspensions)
                }
            }
        } catch CloudError.storageFull {
            // Otherwise the time of the next attempt to save would move with every cycle.
            if !isStorageFull { setStorageFull(true) }
        }
    }

    /// Removes thumbnails and chunks of deleted files from iCloud. Returns whether something was removed.
    func removeDeletedContent() async throws -> Bool {
        guard let vault else { return false }
        var files: [(id: FileID, chunkCount: Int)] = []
        let deleted = try await store.contentToRemove()
        let handed = try await handedFiles(deleting: Set(deleted.map(\.id)))
        for file in deleted {
            // A chunk on its way could arrive after the deletion. No other one of a deleted file starts.
            let isAwaited = sendingChunks[file.id] != nil || handed.contains(file.id)
            if isAwaited { awaitedChunks.insert(file.id) } else { files.append(file) }
        }
        var rest = files[...]
        while !rest.isEmpty {
            // Confirmed by parts, so that an interruption does not repeat all of a large deletion.
            var ids: Set<FileID> = []
            var chunks: [String] = []
            while chunks.count < batchLimit(in: .chunks), let file = rest.popFirst() {
                ids.insert(file.id)
                chunks += (0..<file.chunkCount).map { "\(file.id.hex)-\($0)" }
            }
            do {
                try await delete(ids.map(\.hex), in: .thumbnails)
                try await delete(chunks, in: .chunks)
            } catch let error as CloudError where !error.stopsSync {
                // It stays in the queue and must not hold back the uploads.
                publisher.update { $0.failure = .cloud(code: error.code) }
                return rest.startIndex > files.startIndex + ids.count
            }
            try await unlessLocked {
                try await vault.confirmContentRemoval(of: ids, ifSuspensionsAre: suspensions)
            }
        }
        return !files.isEmpty
    }

    /// Missing records count as deleted.
    func delete(_ names: [String], in zone: CloudZone) async throws {
        let cloud = cloud
        var rest = names[...]
        while !rest.isEmpty {
            let batch = Array(rest.prefix(batchLimit(in: zone)))
            do {
                try await request { try await cloud.delete(batch, in: zone) }
                rest = rest.dropFirst(batch.count)
            } catch CloudError.tooLarge where batch.count > 1 {
                batchLimits[zone] = batch.count / 2
            }
        }
        if !names.isEmpty { try await checkAccountCounts() }
    }

    private func unlessLocked(_ work: () async throws -> Void) async throws {
        do { try await work() } catch StorageError.closed {}
    }

    // MARK: Chunks on their way

    func chunkStarts(of id: FileID) { sendingChunks[id, default: 0] += 1 }

    func chunkEnds(of id: FileID) {
        sendingChunks[id] = sendingChunks[id].flatMap { $0 > 1 ? $0 - 1 : nil }
        guard sendingChunks[id] == nil, awaitedChunks.remove(id) != nil, !Task.isCancelled else { return }
        startCycle()
    }

    func deleteThumbnails() async throws {
        while true {
            let names = try await store.thumbnailsToDelete(limit: batchLimit(in: .thumbnails))
            if names.isEmpty { return }
            try await delete(names.map(\.name), in: .thumbnails)
            try await store.confirm(
                names, systemFields: Dictionary(uniqueKeysWithValues: names.map { ($0.name, Data()) }),
                ifSuspensionsAre: suspensions)
        }
    }
}
