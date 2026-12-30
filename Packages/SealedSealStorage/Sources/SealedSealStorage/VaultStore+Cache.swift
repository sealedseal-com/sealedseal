import Foundation
import SealedSealCore

public enum LocalState: Sendable, Equatable {
    case onDevice
    case partial(localChunks: Int, totalChunks: Int)
    case inCloudOnly
    /// Content that has not been uploaded is no longer complete on this device: a damage the user must see.
    case missing
}

public struct ItemStatus: Sendable, Equatable {
    public let state: LocalState
    /// By its own pin or by a folder above it. Pins do not count in the trash.
    public let isPinned: Bool
    /// For a folder, whether any file in it is waiting.
    public let isWaitingForUpload: Bool
}

/// Each content is counted once: as waiting for upload, otherwise as pinned, otherwise as cache. Content that may be
/// pinned, which entries that could not be opened prevent from telling, is only in `localBytes`.
public struct StorageUsage: Sendable, Equatable {
    /// The size of all files before encryption, including the trash and what is only in iCloud.
    public let vaultBytes: Int64
    /// How much of `vaultBytes` is on this device, so also before encryption. The sizes below are those on the disk.
    public let readableLocalBytes: Int64
    public let localBytes: Int64
    public let pinnedBytes: Int64
    /// What counts towards `StorageConfiguration.cacheLimitBytes`.
    public let cacheBytes: Int64
    public let waitingForUploadBytes: Int64
}

/// What the database knows about the content of one file.
private struct LocalContent {
    let id: FileID
    let isUploaded: Bool
    let chunkCount: Int
    let bytes: Int64
}

extension VaultStore {
    /// Keeps the item on this device, a folder with everything that is or will be in it.
    public func pin(_ id: FileID) throws {
        _ = try storedEntry(id)
        try openDatabase().run("INSERT OR IGNORE INTO pins (file_id) VALUES (?)", [.text(id.hex)])
        refreshPinnedDownloads()
    }

    /// Removes the pin and at once the local content of the item, or of all files in the folder. Content that is still
    /// pinned, is open or has not been uploaded stays, and later follows the cache limit. With `keepEverythingLocal`
    /// all content stays.
    ///
    /// Throws `StorageError.pinnedByFolder` for an item without its own pin in a pinned folder.
    public func release(_ id: FileID) throws {
        _ = try storedEntry(id)
        let catalog = try catalog()
        let database = try openDatabase()
        let released = try database.transaction { () -> [FileID] in
            var pins = try Self.pins(in: database)
            if pins.remove(id) != nil {
                try database.run("DELETE FROM pins WHERE file_id = ?", [.text(id.hex)])
            } else if let folder = Self.pinnedFolder(above: id, pins: pins, in: catalog) {
                throw StorageError.pinnedByFolder(folder.id)
            }
            guard !configuration.keepEverythingLocal else { return [] }

            let items = Set([id] + catalog.descendants(of: id).map(\.entry.id))
            let releasable = try Self.localContents(in: database).filter {
                items.contains($0.id) && $0.isUploaded && $0.chunkCount > 0 && !session.isOpen($0.id)
                    && !Self.isPinned($0.id, by: pins, in: catalog)
            }
            for content in releasable { try Self.forgetChunks(of: content.id, in: database) }
            return releasable.map(\.id)
        }
        Self.removeFiles(of: released, in: database, chunks: chunks)
        applyCacheLimit()
        refreshPinnedDownloads()
    }

    public func status(of id: FileID) throws -> ItemStatus {
        let stored = try storedEntry(id)
        let catalog = try catalog()
        let database = try openDatabase()
        let isFolder = stored.entry.kind == .folder
        guard isFolder || stored.entry.layout != nil else { throw StorageError.itemNotFound }

        let files = isFolder ? Self.liveFiles(in: id, of: catalog) : [stored.entry]
        let contents = try Self.localContents(in: database, of: isFolder ? nil : id)
        let contentByID = Dictionary(uniqueKeysWithValues: contents.map { ($0.id, $0) })
        var (localChunks, totalChunks) = (0, 0)
        var (isMissing, isWaiting) = (false, false)
        for file in files {
            let chunkCount = file.layout?.chunkCount ?? 0
            totalChunks += chunkCount
            // Without a row the content is known only to iCloud.
            guard let content = contentByID[file.id] else { continue }
            localChunks += content.chunkCount
            guard !content.isUploaded else { continue }
            isWaiting = true
            // Nothing can complete it, so not even a part is only `.partial`.
            if content.chunkCount < chunkCount { isMissing = true }
        }

        let state: LocalState =
            if isMissing {
                .missing
            } else if localChunks == totalChunks {
                .onDevice
            } else if localChunks == 0 {
                .inCloudOnly
            } else {
                .partial(localChunks: localChunks, totalChunks: totalChunks)
            }
        return ItemStatus(
            state: state, isPinned: Self.isPinned(id, by: try Self.pins(in: database), in: catalog),
            isWaitingForUpload: isWaiting)
    }

    public func usage() throws -> StorageUsage {
        let catalog = try catalog()
        let database = try openDatabase()
        let pins = try Self.pins(in: database)
        let isComplete = try Self.isComplete(unreadableCount: unreadableEntryCount, in: database)
        var (readable, local): (Int64, Int64) = (0, 0)
        var (pinned, cache): (Int64, Int64) = (0, 0)
        var waiting: Int64 = 0
        for content in try Self.localContents(in: database) {
            local += content.bytes
            // Only what `vaultBytes` counts too, so without entries that could not be opened.
            if catalog[content.id] != nil {
                readable += content.bytes - Int64(content.chunkCount * ChunkCipher.overhead)
            }
            if !content.isUploaded {
                waiting += content.bytes
            } else if Self.isPinned(content.id, by: pins, in: catalog) {
                pinned += content.bytes
            } else if !Self.mayBePinned(content.id, by: pins, in: catalog, isComplete: isComplete) {
                cache += content.bytes
            }
        }
        return StorageUsage(
            vaultBytes: catalog.all.reduce(0) { $0 + ($1.entry.layout?.plaintextLength ?? 0) },
            readableLocalBytes: readable, localBytes: local, pinnedBytes: pinned, cacheBytes: cache,
            waitingForUploadBytes: waiting)
    }

    /// Applies the new limit at once.
    public func setConfiguration(_ configuration: StorageConfiguration) throws {
        try session.check()
        self.configuration = configuration
        refreshDownloads()
        try enforceCacheLimit()
    }

    /// Files that should be on this device and are not complete, in no particular order: the pinned ones, or all with
    /// `keepEverythingLocal`. Without content that is not complete in iCloud.
    public func contentToDownload() throws -> [FileID] {
        try Self.wantedContents(configuration, in: openDatabase(), catalog: catalog()).map(\.id)
    }

    /// Brings the queue of downloads in line with `contentToDownload`. To be called after a change of what is complete in
    /// iCloud, of the configuration or of the content on this device. A failure must not look like a failure of the
    /// change; the queue is made again when the vault is opened.
    func refreshDownloads() {
        guard let database = try? openDatabase(), let catalog = try? catalog() else { return }
        try? Self.updateDownloads(configuration, in: database, catalog: catalog)
    }

    /// After a change of pins or of the folder tree, which do not matter with `keepEverythingLocal`.
    func refreshPinnedDownloads() {
        if !configuration.keepEverythingLocal { refreshDownloads() }
    }

    /// Static, because `open` needs it before the actor exists. Requests with a higher priority stay, unless the file was deleted.
    static func updateDownloads(
        _ configuration: StorageConfiguration, in database: Database, catalog: CatalogIndex
    ) throws {
        let wanted = try wantedContents(configuration, in: database, catalog: catalog)
        let wantedIDs = Set(wanted.map(\.id.hex))
        var (queued, ended): (Set<String>, [[SQLValue]]) = ([], [])
        for row in try database.rows("SELECT file_id, priority FROM downloads") {
            guard case .text(let hex) = row[0] else { continue }
            let isDeleted = FileID(hex: hex).flatMap { catalog[$0] } == nil
            if isDeleted || (row[1] == .int(0) && !wantedIDs.contains(hex)) {
                ended.append(row)
            } else {
                queued.insert(hex)
            }
        }
        guard !ended.isEmpty || !wantedIDs.isSubset(of: queued) else { return }
        try database.transaction {
            // A reader may have asked for the file with a higher priority meanwhile.
            for row in ended { try database.run("DELETE FROM downloads WHERE file_id = ? AND priority = ?", row) }
            for entry in wanted where !queued.contains(entry.id.hex) {
                guard let layout = entry.layout else { continue }
                try SyncStore.queueDownload(of: entry.id, layout: layout, priority: .pinned, in: database)
            }
        }
    }

    private static func wantedContents(
        _ configuration: StorageConfiguration, in database: Database, catalog: CatalogIndex
    ) throws -> [CatalogEntry] {
        let pins = try pins(in: database)
        guard configuration.keepEverythingLocal || !pins.isEmpty else { return [] }
        return try downloadable(in: database, from: catalog.all).map(\.entry).filter {
            configuration.keepEverythingLocal || isPinned($0.id, by: pins, in: catalog)
        }
    }

    /// Those of the entries whose content is complete in iCloud and not on this device.
    static func downloadable(in database: Database, from entries: [StoredEntry]) throws -> [StoredEntry] {
        let single = entries.count == 1 ? entries[0] : nil
        let rows = try database.rows(
            "SELECT record_name FROM entries WHERE cloud_content = 1 \(single == nil ? "" : "AND record_name = ?")",
            single.map { [.text($0.recordName)] } ?? [])
        // Nothing before the first sync.
        guard !rows.isEmpty else { return [] }
        let complete = Set(rows.map(\.first))
        let contents = try localContents(in: database, of: single?.entry.id)
        let contentByID = Dictionary(uniqueKeysWithValues: contents.map { ($0.id, $0) })
        return entries.filter { stored in
            guard stored.entry.kind != .folder, let layout = stored.entry.layout,
                complete.contains(.text(stored.recordName))
            else { return false }
            guard let content = contentByID[stored.entry.id] else { return true }
            // Content of this device that was not confirmed is not downloaded over.
            return content.isUploaded && content.chunkCount < layout.chunkCount
        }
    }

    /// Releases whole files from the least recently used one until the cache fits the limit. While another handle of
    /// this vault is open, also in another process, nothing is released, because its readers cannot be seen from here;
    /// the limit is then applied at the next opportunity.
    ///
    /// To be called after `SyncStore.confirmContent`; changes made through this vault apply the limit themselves.
    public func enforceCacheLimit() throws {
        try Self.enforceCacheLimit(
            configuration, in: try openDatabase(), contents: (try catalog(), unreadableEntryCount), chunks: chunks,
            session: session)
    }

    /// For the end of a change that is already stored: a failure must not look like a failure of the change.
    /// The limit is applied again at the next opportunity.
    func applyCacheLimit() {
        try? enforceCacheLimit()
    }

    /// Static, because `open` needs it before the actor exists.
    static func enforceCacheLimit(
        _ configuration: StorageConfiguration, in database: Database,
        contents: (index: CatalogIndex, unreadableCount: Int), chunks: ChunkStore, session: Session
    ) throws {
        guard !configuration.keepEverythingLocal, let handleLock = session.handleLock else { return }
        // Usually everything fits, which can be told without the write lock and the pins.
        let uploaded = try database.rows(
            "SELECT COALESCE(SUM(size), 0) FROM chunks JOIN contents USING (file_id) WHERE contents.uploaded = 1")
        guard case .int(let bytes)? = uploaded.first?.first, bytes > configuration.cacheLimitBytes else { return }

        // The files are removed after the exclusive lock ends. A handle opened in between does not know these chunks any
        // more: it removes the files itself, and chunks it then downloads have rows again, which `removeFiles` respects.
        let release = { () throws -> [FileID] in
            let pins = try Self.pins(in: database)
            let isComplete = try Self.isComplete(unreadableCount: contents.unreadableCount, in: database)
            let cache = try localContents(in: database).filter {
                $0.isUploaded && $0.chunkCount > 0
                    && !mayBePinned($0.id, by: pins, in: contents.index, isComplete: isComplete)
            }
            var size = cache.reduce(0) { $0 + $1.bytes }
            var released: [FileID] = []
            for content in cache where size > configuration.cacheLimitBytes && !session.isOpen(content.id) {
                try forgetChunks(of: content.id, in: database)
                size -= content.bytes
                released.append(content.id)
            }
            return released
        }
        let released = try database.transaction { try handleLock.whileAlone(release) ?? [] }
        removeFiles(of: released, in: database, chunks: chunks)
    }
}

// MARK: - Helpers

extension VaultStore {
    private static func pins(in database: Database) throws -> Set<FileID> {
        let rows = try database.rows("SELECT file_id FROM pins")
        return Set(
            rows.compactMap { row in
                guard case .text(let hex) = row[0] else { return nil }
                return FileID(hex: hex)
            })
    }

    private static func isPinned(_ id: FileID, by pins: Set<FileID>, in catalog: CatalogIndex) -> Bool {
        guard !pins.isEmpty, let entry = catalog[id]?.entry else { return false }
        let path = [entry] + catalog.ancestors(of: id)
        return path.contains { pins.contains($0.id) } && !path.contains { $0.trashedAt != nil }
    }

    /// Also true when it cannot be told, because the entry of the item or of a folder above it could not be opened;
    /// such content is not released automatically. `isComplete` says that all entries were opened. A missing folder was
    /// then deleted, on this or another device, and keeps nothing.
    private static func mayBePinned(
        _ id: FileID, by pins: Set<FileID>, in catalog: CatalogIndex, isComplete: Bool
    ) -> Bool {
        guard let entry = catalog[id]?.entry else { return true }
        if isPinned(id, by: pins, in: catalog) { return true }
        guard !isComplete, !pins.isEmpty, !catalog.isInTrash(id) else { return false }
        guard let parent = (catalog.ancestors(of: id).last ?? entry).parentID else { return false }
        return catalog[parent] == nil
    }

    /// Whether no entry is missing from the catalog in memory. A received one may still wait to be merged.
    private static func isComplete(unreadableCount: Int, in database: Database) throws -> Bool {
        try unreadableCount == 0 && database.rows("SELECT 1 FROM inbox LIMIT 1").isEmpty
    }

    /// The nearest folder that keeps the item pinned.
    private static func pinnedFolder(
        above id: FileID, pins: Set<FileID>, in catalog: CatalogIndex
    ) -> CatalogEntry? {
        guard !catalog.isInTrash(id) else { return nil }
        return catalog.ancestors(of: id).first { pins.contains($0.id) }
    }

    /// The files in the folder without those moved to the trash from it. The folder itself may be in the trash.
    private static func liveFiles(in folder: FileID, of catalog: CatalogIndex) -> [CatalogEntry] {
        catalog.descendants(of: folder).map(\.entry).filter { entry in
            guard entry.kind != .folder, entry.trashedAt == nil else { return false }
            return catalog.ancestors(of: entry.id).prefix { $0.id != folder }.allSatisfy { $0.trashedAt == nil }
        }
    }

    /// From the least recently used one; all of them, or only the one of the given file.
    private static func localContents(in database: Database, of id: FileID? = nil) throws -> [LocalContent] {
        let rows = try database.rows(
            """
            SELECT contents.file_id, contents.uploaded, COUNT(idx), COALESCE(SUM(size), 0)
            FROM contents LEFT JOIN chunks ON chunks.file_id = contents.file_id
            \(id == nil ? "" : "WHERE contents.file_id = ?")
            GROUP BY contents.file_id ORDER BY last_use
            """, id.map { [.text($0.hex)] } ?? [])
        return rows.compactMap { row in
            guard case .text(let hex) = row[0], let id = FileID(hex: hex), case .int(let uploaded) = row[1],
                case .int(let count) = row[2], case .int(let bytes) = row[3]
            else { return nil }
            return LocalContent(id: id, isUploaded: uploaded == 1, chunkCount: Int(count), bytes: bytes)
        }
    }

    /// The row in `contents` stays, so the content is known to be in iCloud. A running download would bring back what is
    /// being released.
    private static func forgetChunks(of id: FileID, in database: Database) throws {
        try database.run("DELETE FROM chunks WHERE file_id = ?", [.text(id.hex)])
        try database.run("DELETE FROM downloads WHERE file_id = ?", [.text(id.hex)])
    }

    /// To be called after the commit that removed the rows. What cannot be removed now is removed when the vault is
    /// opened again.
    private static func removeFiles(of ids: [FileID], in database: Database, chunks: ChunkStore) {
        guard !ids.isEmpty else { return }
        // Under the write lock, because another process may have stored a chunk of the same file since the commit.
        try? database.transaction {
            for id in ids {
                let rows = try database.rows("SELECT 1 FROM chunks WHERE file_id = ? LIMIT 1", [.text(id.hex)])
                if rows.isEmpty { try? chunks.remove(id) }
            }
        }
    }
}
