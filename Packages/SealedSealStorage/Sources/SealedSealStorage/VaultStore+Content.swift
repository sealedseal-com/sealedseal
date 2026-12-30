import Foundation
import SealedSealCore

extension VaultStore {
    /// Opens the content of a file for reading, also in the trash or when only a part of it is on this device.
    /// A folder is `StorageError.itemNotFound`.
    public func openContent(_ id: FileID) throws -> ContentReader {
        let file = try contentEntry(id)
        let reader = try ContentReader(
            entry: file.entry, layout: file.layout, opener: try opener(for: file), session: session, root: root,
            chunks: chunks)
        do {
            // A lost chunk may be one that should be here.
            if try recordUse(of: id) { refreshDownloads() }
        } catch StorageError.diskFull {
            // Only bookkeeping, which must not prevent reading on a full disk.
        }
        // The reader already exists, so this content stays.
        applyCacheLimit()
        return reader
    }

    /// Asks for the content of a file. Returns `false` when there is nothing to download: it is complete on this device, or
    /// not complete in iCloud. A folder is `StorageError.itemNotFound`.
    public func requestDownload(of id: FileID, priority: TransferPriority) throws -> Bool {
        let file = try contentEntry(id)
        let database = try openDatabase()
        return try database.transaction {
            guard try isDownloadable(id, in: database) else { return false }
            try SyncStore.queueDownload(of: id, layout: file.layout, priority: priority, in: database)
            return true
        }
    }

    /// Which of the chunks a reader needs have to be downloaded, and the size of their readable content.
    ///
    /// Throws `StorageError.contentNotLocal` when they cannot be, because the content is not complete in iCloud.
    public func chunksToDownload(_ indexes: [Int], of id: FileID) throws -> (missing: [Int], chunkSize: Int) {
        let layout = try contentEntry(id).layout
        guard indexes.allSatisfy((0..<layout.chunkCount).contains) else { throw CoreError.malformed }
        let canDownload = try isDownloadable(id, in: openDatabase())
        // Afterwards, because the last chunk may have been stored meanwhile.
        let missing = try indexes.filter { try !chunks.isLocal($0, of: id) }
        guard missing.isEmpty || canDownload else { throw StorageError.contentNotLocal(chunks: missing) }
        return (missing, layout.chunkSize)
    }

    /// Like `SyncStore.storeDownloaded`, for a chunk a reader asked for. The file does not have to wait in the queue,
    /// so its other chunks are not downloaded, and nothing is left there when the app ends.
    public func storeRequested(
        _ file: URL, index: Int, of id: FileID, ifSuspensionsAre expected: Int? = nil
    ) throws {
        let layout = try contentEntry(id).layout
        let database = try openDatabase()
        try chunks.store(file, index: index, of: id, in: database) {
            try Suspensions.check(expected, in: database)
            guard try isDownloadable(id, in: database) else { throw StorageError.itemNotFound }
            return (Int64(layout.chunkCount), Int64(layout.chunkSize))
        }
    }

    private func isDownloadable(_ id: FileID, in database: Database) throws -> Bool {
        try !Self.downloadable(in: database, from: [storedEntry(id)]).isEmpty
    }

    /// Checks at most `limit` chunks that `SyncStore.storeDownloaded` has stored without the key, and applies the cache
    /// limit. A wrong chunk is dropped and waits to be downloaded again; when it is wrong for the second time, it stays
    /// and reading it throws `StorageError.contentDamaged`.
    ///
    /// Returns the number of checked chunks, 0 when nothing is left.
    public func verifyDownloaded(limit: Int) throws -> Int {
        let database = try openDatabase()
        var count = 0
        var position: [SQLValue] = [.text(""), .int(0)]
        batch: while count < limit {
            // Not all at once: hundreds of thousands may wait after a long time with a locked vault.
            let rows = try database.rows(
                """
                SELECT file_id, idx FROM chunks WHERE verified = 0 AND (file_id, idx) > (?, ?)
                ORDER BY file_id, idx LIMIT ?
                """, position + [.int(Int64(limit - count))])
            guard !rows.isEmpty else { break }
            for row in rows {
                position = row
                guard case .text(let hex) = row[0], let id = FileID(hex: hex), case .int(let index) = row[1],
                    let file = try? contentEntry(id)
                else {
                    // The entry may have become unreadable; its chunks are checked when they are read.
                    position[1] = .int(.max)
                    continue batch
                }
                let check = DownloadCheck(
                    id: id, layout: file.layout, opener: try opener(for: file), chunks: chunks, session: session)
                _ = try check.run(Int(index), in: database)
                count += 1
            }
        }
        if count > 0 { applyCacheLimit() }
        return count
    }

    private func contentEntry(_ id: FileID) throws -> (entry: CatalogEntry, layout: ChunkLayout) {
        let entry = try storedEntry(id).entry
        guard entry.kind != .folder, let layout = entry.layout else { throw StorageError.itemNotFound }
        return (entry, layout)
    }

    private func opener(for file: (entry: CatalogEntry, layout: ChunkLayout)) throws -> FileOpener {
        let id = file.entry.id
        return FileOpener(cipher: ChunkCipher(key: try vaultKey().fileKey(for: id), fileID: id), layout: file.layout)
    }

    /// Makes the content the most recently used one and forgets chunks whose files no longer exist.
    /// Returns whether there were any.
    private func recordUse(of id: FileID) throws -> Bool {
        let database = try openDatabase()
        let file = SQLValue.text(id.hex)
        return try database.transaction {
            var isIncomplete = false
            let local = try chunks.localIndexes(of: id)
            for row in try database.rows("SELECT idx FROM chunks WHERE file_id = ?", [file]) {
                guard case .int(let index) = row[0], !local.contains(Int(index)) else { continue }
                try database.run("DELETE FROM chunks WHERE file_id = ? AND idx = ?", [file, .int(index)])
                try SyncStore.forgetCheck(of: file, in: database)
                isIncomplete = true
            }
            try database.run(
                "UPDATE contents SET last_use = (SELECT MAX(last_use) + 1 FROM contents) WHERE file_id = ?", [file])
            return isIncomplete
        }
    }
}
