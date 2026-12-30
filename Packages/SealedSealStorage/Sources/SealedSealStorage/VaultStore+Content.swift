import Foundation
import SealedSealCore

extension VaultStore {
    /// Opens the content of a file for reading, also in the trash or when only a part of it is on this device.
    /// A folder is `StorageError.itemNotFound`.
    public func openContent(_ id: FileID) throws -> ContentReader {
        let file = try contentEntry(id)
        let reader = try ContentReader(
            entry: file.entry, layout: file.layout, opener: try opener(for: file), session: session, chunks: chunks)
        do {
            try recordUse(of: id)
        } catch StorageError.diskFull {
            // Only bookkeeping, which must not prevent reading on a full disk.
        }
        // The reader already exists, so this content stays.
        applyCacheLimit()
        return reader
    }

    /// Stores one sealed chunk downloaded from iCloud. A chunk already present is left alone.
    ///
    /// Throws `StorageError.contentDamaged`, and stores nothing, when it is not this chunk of this file.
    public func storeChunk(_ sealed: Data, index: Int, of id: FileID) throws {
        let file = try contentEntry(id)
        do {
            _ = try opener(for: file).open(chunk: sealed, index: index)
        } catch let error as CoreError {
            throw StorageError.damage(error, chunk: index)
        }

        var isAdopted = false
        do {
            try openDatabase().transaction {
                let database = try openDatabase()
                let key: [SQLValue] = [.text(id.hex), .int(Int64(index))]
                if try chunks.localIndexes(of: id).contains(index) {
                    if try isRecorded(index, of: id, in: database) { return }
                    // A leftover of an interrupted change; it may be incomplete.
                    try removeChunkFile(index, of: id)
                }

                let staging = try chunks.makeStaging()
                defer { chunks.discard(staging) }
                try chunks.write(sealed, index: index, to: staging)
                try chunks.adoptChunk(index, from: staging, into: id)
                isAdopted = true
                try database.run(
                    """
                    INSERT INTO contents (file_id, chunk_count, uploaded, last_use)
                    VALUES (?, ?, 1, (SELECT COALESCE(MAX(last_use), 0) + 1 FROM contents))
                    ON CONFLICT (file_id) DO NOTHING
                    """, [.text(id.hex), .int(Int64(file.layout.chunkCount))])
                try database.run(
                    "INSERT OR REPLACE INTO chunks (file_id, idx, size) VALUES (?, ?, ?)",
                    key + [.int(Int64(sealed.count))])
            }
        } catch {
            // What cannot be removed now is removed when the vault is opened again.
            if isAdopted { try? removeUnrecordedChunk(index, of: id) }
            throw error
        }
        applyCacheLimit()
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
    private func recordUse(of id: FileID) throws {
        let database = try openDatabase()
        let file = SQLValue.text(id.hex)
        try database.transaction {
            let local = try chunks.localIndexes(of: id)
            for row in try database.rows("SELECT idx FROM chunks WHERE file_id = ?", [file]) {
                guard case .int(let index) = row[0], !local.contains(Int(index)) else { continue }
                try database.run("DELETE FROM chunks WHERE file_id = ? AND idx = ?", [file, .int(index)])
            }
            try database.run(
                "UPDATE contents SET last_use = (SELECT MAX(last_use) + 1 FROM contents) WHERE file_id = ?", [file])
        }
    }

    /// The failed transaction has released its lock, so another process may have stored the same chunk since.
    private func removeUnrecordedChunk(_ index: Int, of id: FileID) throws {
        let database = try openDatabase()
        try database.transaction {
            guard try !isRecorded(index, of: id, in: database) else { return }
            try removeChunkFile(index, of: id)
        }
    }

    private func isRecorded(_ index: Int, of id: FileID, in database: Database) throws -> Bool {
        try !database.rows(
            "SELECT 1 FROM chunks WHERE file_id = ? AND idx = ?", [.text(id.hex), .int(Int64(index))]
        ).isEmpty
    }

    private func removeChunkFile(_ index: Int, of id: FileID) throws {
        try fileSystem.remove(root.appending(path: "chunks/\(id.hex)/\(index)"))
    }
}
