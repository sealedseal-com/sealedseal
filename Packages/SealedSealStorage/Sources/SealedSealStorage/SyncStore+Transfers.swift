import Foundation
import SealedSealCore

/// Why a file is downloaded; the higher ones go first. The raw values are stored in the database.
public enum TransferPriority: Int, Sendable {
    /// Kept on this device by its mode or by the configuration. Leaves the queue by itself when that ends.
    case pinned
    case opened
    case playback
}

/// A file whose chunks wait to be sent to iCloud.
public struct UploadItem: Sendable, Equatable {
    public let id: FileID
    /// Of the whole file.
    public let chunkCount: Int
    /// The chunks iCloud has not confirmed yet, in order.
    public let chunks: [Int]
    /// Sizes of all sealed chunks in order, 0 for one that is only in iCloud.
    public let sizes: [Int64]
    /// Among the files to upload, for `nextUpload(after:)`.
    public let position: Int64
}

/// A file whose content is being downloaded.
public struct DownloadItem: Sendable, Equatable {
    public let id: FileID
    /// Of the whole file.
    public let chunkCount: Int
    /// Of the readable content of a chunk. Only the last one may be shorter.
    public let chunkSize: Int
    public let priority: TransferPriority
    /// The chunks that are not on this device, in order.
    public let chunks: [Int]
}

// MARK: - Uploads

extension SyncStore {
    /// The file imported first of those with chunks to send. Without files with a chunk that is neither on this device
    /// nor in iCloud, which cannot be completed and must not block the others. `position` skips the files up to that one.
    ///
    /// The queue is made of `contents`, not of the outbox, where the order would tell which entry belongs to which file.
    public func nextUpload(after position: Int64 = 0) throws -> UploadItem? {
        // One statement, because the vault may forget a missing chunk through its own connection at any time.
        let rows = try database.rows(
            """
            SELECT file_id, chunk_count, contents.rowid, idx, size, chunks.uploaded
            FROM contents JOIN chunks USING (file_id)
            WHERE contents.rowid = (
                SELECT rowid FROM contents
                WHERE uploaded = 0 AND rowid > ? AND \(Self.canBeCompleted)
                    AND EXISTS (SELECT 1 FROM chunks WHERE chunks.file_id = contents.file_id AND chunks.uploaded = 0)
                ORDER BY rowid LIMIT 1)
            ORDER BY idx
            """, [.int(position)])
        guard let first = rows.first, case .text(let hex) = first[0], let id = FileID(hex: hex),
            case .int(let count) = first[1], case .int(let found) = first[2]
        else { return nil }
        var chunks: [Int] = []
        var sizes = [Int64](repeating: 0, count: Int(count))
        for row in rows {
            guard case .int(let index) = row[3], case .int(let size) = row[4] else { continue }
            if sizes.indices.contains(Int(index)) { sizes[Int(index)] = size }
            if row[5] == .int(0) { chunks.append(Int(index)) }
        }
        return UploadItem(id: id, chunkCount: Int(count), chunks: chunks, sizes: sizes, position: found)
    }

    /// The file with the sealed chunk, only to be read.
    ///
    /// Throws `StorageError.contentNotLocal` when it no longer exists, and forgets the chunk, so `nextUpload` goes on
    /// with other files.
    public func uploadFile(_ index: Int, of id: FileID) throws -> URL {
        try database.transaction {
            guard try !chunks.isLocal(index, of: id) else { return }
            try database.run("DELETE FROM chunks WHERE file_id = ? AND idx = ?", Self.key(index, of: id))
            try Self.forgetCheck(of: .text(id.hex), in: database)
        }
        guard try chunks.isLocal(index, of: id) else { throw StorageError.contentNotLocal(chunks: [index]) }
        return chunks.url(of: id, index: index)
    }

    /// To be called when the server has confirmed the chunk. The content is safe only after `confirmContent`.
    ///
    /// Throws `StorageError.itemNotFound` for a chunk that is no longer known, for example of a deleted file, and
    /// `CancellationError` when `suspensions` is not `expected` any more.
    public func confirmChunk(_ index: Int, of id: FileID, ifSuspensionsAre expected: Int? = nil) throws {
        try database.transaction {
            try Suspensions.check(expected, in: database)
            guard try Self.isRecorded(index, of: id, in: database) else { throw StorageError.itemNotFound }
            try database.run(
                "UPDATE chunks SET uploaded = 1 WHERE file_id = ? AND idx = ?", Self.key(index, of: id))
        }
    }

    /// To be called when the server does not have these chunks of a file that is not complete there, although it had
    /// confirmed them. Those on this device wait to be sent again. Without the others this device cannot complete the file,
    /// so everything is checked once more, and that decides whether the content is missing.
    public func chunksNotFound(_ indexes: [Int], of id: FileID) throws {
        let file = SQLValue.text(id.hex)
        try database.transaction {
            guard try !database.rows("SELECT 1 FROM contents WHERE file_id = ? AND uploaded = 0", [file]).isEmpty else {
                return
            }
            for index in indexes {
                let isHere = try !database.rows(
                    "SELECT 1 FROM chunks WHERE file_id = ? AND idx = ?", Self.key(index, of: id)
                )
                .isEmpty
                if isHere {
                    try database.run(
                        "UPDATE chunks SET uploaded = 0 WHERE file_id = ? AND idx = ?", Self.key(index, of: id))
                } else {
                    try Self.forgetCheck(of: file, in: database)
                    if try VaultStore.lossState(in: database) == nil {
                        try VaultStore.setLossState(.unchecked, in: database)
                    }
                }
            }
        }
    }

    /// Of the whole files, without those that are not known any more.
    public func chunkCounts(of ids: [FileID]) throws -> [FileID: Int] {
        try ids.reduce(into: [:]) { counts, id in
            let row = try database.rows("SELECT chunk_count FROM contents WHERE file_id = ?", [.text(id.hex)]).first
            if case .int(let count)? = row?.first { counts[id] = Int(count) }
        }
    }

    /// Files with all chunks confirmed whose entry has yet to say so, after a loss only those already checked. Together,
    /// so that one request can finish several of them and does not tell the server which entry belongs to the chunk sent
    /// last.
    public func contentsToComplete() throws -> [FileID] {
        try database.rows(
            """
            SELECT file_id FROM contents WHERE uploaded = 0 AND \(Self.isCompleteInCloud)
                \(try isCheckDue() ? "AND checked = 1" : "")
            ORDER BY contents.rowid
            """
        ).compactMap { row in
            guard case .text(let hex) = row[0] else { return nil }
            return FileID(hex: hex)
        }
    }

    /// The entry of the file with `content = 1`, for `confirmContent`. Which entry belongs to the file is known only to
    /// the open vault, see `VaultStore.recordName(of:)`.
    ///
    /// Returns `nil` for an entry that is gone, deleted or has a newer version in the inbox. Throws
    /// `StorageError.chunksNotConfirmed` unless all chunks are confirmed.
    public func completedEntry(_ recordName: String, of id: FileID) throws -> OutgoingRecord? {
        try checkChunksAreConfirmed(of: id)
        let row = try database.rows(
            """
            SELECT sealed, system_fields, sequence, operation
            FROM entries LEFT JOIN outbox ON kind = 'entry' AND key = record_name
            WHERE record_name = ? AND record_name NOT IN (SELECT record_name FROM inbox)
            """, [.text(recordName)]
        ).first
        guard let row, case .blob(let sealed) = row[0], row[3] != .text(OutboxOperation.delete.rawValue)
        else { return nil }
        // No row of the outbox has the sequence 0.
        var sequence: Int64 = 0
        if case .int(let queued) = row[2] { sequence = queued }
        return OutgoingRecord(
            name: recordName, sequence: sequence, sealed: sealed, content: 1, systemFields: Self.data(row[1]))
    }

    /// To be called when the server has confirmed the entry of the file with `content = 1`. Only this makes the content
    /// safely in iCloud, so that it may be released. `sent` must be the entry of this file, which cannot be checked
    /// without the key.
    ///
    /// Throws `StorageError.chunksNotConfirmed` and changes nothing unless all chunks were confirmed before.
    public func confirmContent(of id: FileID, sent: OutgoingRecord, systemFields: Data) throws {
        try database.transaction { try storeContentConfirmation(of: id, sent: sent, systemFields: systemFields) }
    }

    /// To be called in a transaction.
    func storeContentConfirmation(of id: FileID, sent: OutgoingRecord, systemFields: Data) throws {
        try checkChunksAreConfirmed(of: id)
        guard sent.content == 1 else { throw StorageError.chunksNotConfirmed }
        try storeConfirmation(of: sent, systemFields: systemFields)
        try database.run("UPDATE contents SET uploaded = 1, checked = 1 WHERE file_id = ?", [.text(id.hex)])
        try Self.forgetCellular(of: id, in: database)
    }

    private func checkChunksAreConfirmed(of id: FileID) throws {
        let row = try database.rows(
            "SELECT \(Self.isCompleteInCloud) FROM contents WHERE file_id = ?", [.text(id.hex)]
        ).first
        guard let row else { throw StorageError.itemNotFound }
        guard row == [.int(1)] else { throw StorageError.chunksNotConfirmed }
    }
}

// MARK: - Downloads

extension SyncStore {
    /// The file to download next: by priority, then the one waiting longest. `excluded` are files to skip.
    public func nextDownload(excluding excluded: Set<FileID> = []) throws -> DownloadItem? {
        let skipped = "[" + excluded.map { "\"\($0.hex)\"" }.joined(separator: ",") + "]"
        let row = try database.rows(
            """
            SELECT file_id, downloads.chunk_count, priority, chunk_size
            FROM downloads LEFT JOIN contents USING (file_id)
            WHERE COALESCE(contents.uploaded, 1) = 1 AND file_id NOT IN (SELECT value FROM json_each(?))
                AND (SELECT COUNT(*) FROM chunks WHERE chunks.file_id = downloads.file_id) < downloads.chunk_count
            ORDER BY priority DESC, downloads.sequence LIMIT 1
            """, [.text(skipped)]
        ).first
        guard let row, case .text(let hex) = row[0], let id = FileID(hex: hex), case .int(let count) = row[1],
            case .int(let priority) = row[2], let priority = TransferPriority(rawValue: Int(priority)),
            case .int(let chunkSize) = row[3]
        else { return nil }
        let local = Set(try indexes("SELECT idx FROM chunks WHERE file_id = ?", of: id))
        return DownloadItem(
            id: id, chunkCount: Int(count), chunkSize: Int(chunkSize), priority: priority,
            chunks: (0..<Int(count)).filter { !local.contains($0) })
    }

    /// Moves a downloaded sealed chunk into the vault. It came from the server, so it counts as confirmed; whether it is
    /// the right one can be told only with the key, by `VaultStore.verifyDownloaded` or when it is read. A chunk
    /// already present is left alone and the file is removed.
    ///
    /// Throws `StorageError.itemNotFound` when the file does not wait for a download any more, and
    /// `StorageError.contentDamaged` when this cannot be its chunk, and `CancellationError` when `suspensions` is not
    /// `expected` any more: it would count as safely in iCloud, which nobody knows then. Nothing is then stored.
    public func storeDownloaded(
        _ file: URL, index: Int, of id: FileID, ifSuspensionsAre expected: Int? = nil
    ) throws {
        try chunks.store(file, index: index, of: id, in: database) {
            try Suspensions.check(expected, in: database)
            let row = try database.rows(
                "SELECT chunk_count, chunk_size FROM downloads WHERE file_id = ?", [.text(id.hex)]
            ).first
            guard let row, case .int(let chunkCount) = row[0], case .int(let chunkSize) = row[1] else {
                throw StorageError.itemNotFound
            }
            return (chunkCount, chunkSize)
        }
    }

    /// Whether the chunk is on this device. Works without the key.
    public func isLocal(_ index: Int, of id: FileID) throws -> Bool {
        try Self.isRecorded(index, of: id, in: database) && chunks.isLocal(index, of: id)
    }

    /// The free space for the vault as the system tells it to an app that works for the user, `nil` if not known.
    public func freeBytes() -> Int64? {
        // Without cached values, which a URL keeps.
        let root = URL(filePath: chunks.root.path)
        let keys: Set<URLResourceKey> = [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]
        guard let values = try? root.resourceValues(forKeys: keys) else { return nil }
        // Volumes that cannot tell the first one say 0.
        if let bytes = values.volumeAvailableCapacityForImportantUsage, bytes > 0 { return bytes }
        return values.volumeAvailableCapacity.map(Int64.init)
    }

    fileprivate static func size(of file: URL) throws -> Int64 {
        var info = stat()
        guard lstat(file.path, &info) == 0 else { throw StorageError(errno: errno) }
        guard info.st_mode & S_IFMT == S_IFREG else { throw StorageError.notARegularFile }
        return Int64(info.st_size)
    }
}

extension ChunkStore {
    /// Moves a sealed chunk from the server into the vault, unless it is there already. `layout` returns the number of
    /// chunks of the file and their size, or throws when the chunk must not be stored; it runs in the transaction.
    func store(
        _ file: URL, index: Int, of id: FileID, in database: Database,
        layout: () throws -> (chunkCount: Int64, chunkSize: Int64)
    ) throws {
        let key = SyncStore.key(index, of: id)
        var isAdopted = false
        do {
            try database.transaction {
                if try SyncStore.isRecorded(index, of: id, in: database), try isLocal(index, of: id) {
                    try? fileSystem.remove(file)
                    return
                }
                let (chunkCount, chunkSize) = try layout()
                let size = try SyncStore.size(of: file)
                guard (0..<chunkCount).contains(Int64(index)),
                    (0...chunkSize).contains(size - Int64(ChunkCipher.overhead))
                else { throw StorageError.contentDamaged(chunk: index) }

                // A leftover of an interrupted change.
                try remove(index, of: id)
                let staging = try makeStaging()
                defer { discard(staging) }
                try moveIn(file, index: index, to: staging)
                try adoptChunk(index, from: staging, into: id)
                isAdopted = true
                // A file is downloaded only when it is complete in iCloud. Content of this device, which was not
                // confirmed yet, stays so.
                try database.run(
                    """
                    INSERT INTO contents (file_id, chunk_count, uploaded, checked, last_use)
                    VALUES (?, ?, 1, 1, (SELECT COALESCE(MAX(last_use), 0) + 1 FROM contents))
                    ON CONFLICT (file_id) DO NOTHING
                    """, [key[0], .int(chunkCount)])
                try database.run(
                    "INSERT OR REPLACE INTO chunks (file_id, idx, size, uploaded, verified) VALUES (?, ?, ?, 1, 0)",
                    key + [.int(size)])
                try database.run(
                    """
                    DELETE FROM downloads
                    WHERE file_id = ?1 AND chunk_count <= (SELECT COUNT(*) FROM chunks WHERE file_id = ?1)
                    """, [key[0]])
            }
        } catch {
            // What cannot be removed now is removed when the vault is opened again.
            if isAdopted { try? SyncStore.removeUnrecordedChunk(index, of: id, in: database, chunks: self) }
            throw error
        }
    }
}

// MARK: - Shared with the open vault

extension SyncStore {
    /// To be called in a transaction. A file that already waits only gets the higher of both priorities.
    static func queueDownload(
        of id: FileID, layout: ChunkLayout, priority: TransferPriority, in database: Database
    ) throws {
        try database.run(
            """
            INSERT INTO downloads (file_id, chunk_count, chunk_size, priority) VALUES (?, ?, ?, ?)
            ON CONFLICT (file_id) DO UPDATE SET priority = MAX(priority, excluded.priority)
            """,
            [
                .text(id.hex), .int(Int64(layout.chunkCount)), .int(Int64(layout.chunkSize)),
                .int(Int64(priority.rawValue)),
            ])
    }

    /// Removes the file of a chunk after the change of its row. In a transaction of its own, because another connection
    /// may have stored the same chunk since.
    static func removeUnrecordedChunk(
        _ index: Int, of id: FileID, in database: Database, chunks: ChunkStore
    ) throws {
        try database.transaction {
            guard try !isRecorded(index, of: id, in: database) else { return }
            try chunks.remove(index, of: id)
        }
    }

    fileprivate static func isRecorded(_ index: Int, of id: FileID, in database: Database) throws -> Bool {
        try !database.rows("SELECT 1 FROM chunks WHERE file_id = ? AND idx = ?", key(index, of: id)).isEmpty
    }

    fileprivate static func key(_ index: Int, of id: FileID) -> [SQLValue] { [.text(id.hex), .int(Int64(index))] }

    private func indexes(_ sql: String, of id: FileID) throws -> [Int] {
        try database.rows(sql, [.text(id.hex)]).compactMap { row in
            if case .int(let index) = row[0] { Int(index) } else { nil }
        }
    }
}
