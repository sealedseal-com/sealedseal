import Foundation
import SealedSealCore

/// Each content is counted once: as waiting for upload, otherwise as kept offline, otherwise as cache. Content that is
/// always online, whose confirmation does not hold now, or whose mode cannot be told because of entries that could not be
/// opened, is only in `localBytes`.
public struct StorageUsage: Sendable, Equatable {
    /// The size of all files before encryption, including the trash and what is only in iCloud.
    public let vaultBytes: Int64
    /// How much of `vaultBytes` is on this device, so also before encryption. The sizes below are those on the disk.
    public let readableLocalBytes: Int64
    public let localBytes: Int64
    /// Of files that are always offline.
    public let offlineBytes: Int64
    /// What counts towards `StorageConfiguration.cacheLimitBytes`.
    public let cacheBytes: Int64
    public let waitingForUploadBytes: Int64
}

/// What the database knows about the content of one file.
struct LocalContent {
    let id: FileID
    let isUploaded: Bool
    /// Whether the confirmation in `isUploaded` holds now.
    let isChecked: Bool
    let chunkCount: Int
    let bytes: Int64
    /// Of the chunks iCloud has confirmed.
    let confirmedBytes: Int64

    /// Only such content may be removed from this device.
    var isSafeInCloud: Bool { isUploaded && isChecked }
}

extension VaultStore {
    /// Removes the content of an automatic file, or of all of them in the folder, from this device once. The mode does not
    /// change. In a folder, files that are not safely in iCloud stay, and each is released once it is confirmed; an open file
    /// is released when its last reader is gone. Content that is always offline stays, and so does all with
    /// `keepEverythingLocal`.
    ///
    /// Returns the number of files in the folder that stay until they are uploaded or checked, without those in the trash.
    ///
    /// Throws `StorageError.notInCloudYet` for a file that is not safely in iCloud, or `.cloudNotChecked` when it was. With
    /// nothing of it on this device there is nothing to remove.
    @discardableResult
    public func release(_ id: FileID) throws -> Int {
        let isFolder = try storedEntry(id).entry.kind == .folder
        let catalog = try catalog()
        let database = try openDatabase()
        var stayingCount = 0
        let released = try database.transaction { () -> [FileID] in
            let modes = try StorageModes(in: database)
            let items = Set([id] + catalog.descendants(of: id).map(\.entry.id))
            let contents = try Self.localContents(in: database, of: isFolder ? nil : [id]).filter {
                items.contains($0.id) && $0.chunkCount > 0 && modes.resolve($0.id, in: catalog).mode != .alwaysOffline
            }
            if !isFolder, let content = contents.first {
                guard content.isUploaded else { throw StorageError.notInCloudYet(files: 1) }
                guard content.isChecked else {
                    refusedReleases.insert(id)
                    throw StorageError.cloudNotChecked
                }
            }
            guard !configuration.keepEverythingLocal else { return [] }

            let live = Set(catalog.descendants(of: id, includingTrash: false).map(\.entry.id))
            var released: [FileID] = []
            for content in contents {
                if content.isSafeInCloud, !session.isOpen(content.id) {
                    try Self.forgetChunks(of: content.id, in: database)
                    released.append(content.id)
                } else {
                    try Self.setWaitingForRelease(true, content.id, in: database)
                    if !content.isSafeInCloud, live.contains(content.id) { stayingCount += 1 }
                }
            }
            return released
        }
        Self.removeFiles(of: released, in: database, chunks: chunks)
        applyCacheLimit()
        refreshDownloadsOfModes()
        return stayingCount
    }

    public func usage() throws -> StorageUsage {
        let catalog = try catalog()
        let database = try openDatabase()
        let modes = try StorageModes(in: database)
        let isComplete = try Self.isComplete(unreadableCount: unreadableEntryCount, in: database)
        var (readable, local): (Int64, Int64) = (0, 0)
        var (offline, cache): (Int64, Int64) = (0, 0)
        var waiting: Int64 = 0
        for content in try Self.localContents(in: database) {
            local += content.bytes
            // Only what `vaultBytes` counts too, so without entries that could not be opened.
            if catalog[content.id] != nil {
                readable += content.bytes - Int64(content.chunkCount * ChunkCipher.overhead)
            }
            if !content.isUploaded {
                waiting += content.bytes
            } else {
                switch modes.knownMode(of: content.id, in: catalog, isComplete: isComplete) {
                case .alwaysOffline: offline += content.bytes
                case .automatic where content.isChecked: cache += content.bytes
                default: break
                }
            }
        }
        return StorageUsage(
            vaultBytes: catalog.all.reduce(0) { $0 + ($1.entry.layout?.plaintextLength ?? 0) },
            readableLocalBytes: readable, localBytes: local, offlineBytes: offline, cacheBytes: cache,
            waitingForUploadBytes: waiting)
    }

    /// Applies the new limit at once.
    public func setConfiguration(_ configuration: StorageConfiguration) throws {
        try session.check()
        self.configuration = configuration
        refreshDownloads()
        try enforceCacheLimit()
    }

    /// Files that should be on this device and are not complete, in no particular order: those always offline, with
    /// `keepEverythingLocal` also the automatic ones. Without content that is not complete in iCloud.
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

    /// After a change of the folder tree, which does not matter when everything is kept and no item has a mode.
    func refreshDownloadsOfModes() {
        guard configuration.keepEverythingLocal else { return refreshDownloads() }
        guard let database = try? openDatabase(), (try? StorageModes(in: database).isEmpty) != true else { return }
        refreshDownloads()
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
        let modes = try StorageModes(in: database)
        guard configuration.keepEverythingLocal || modes.contains(.alwaysOffline) else { return [] }
        return try downloadable(in: database, from: catalog.all).map(\.entry).filter {
            isKept(modes.resolve($0.id, in: catalog).mode, configuration)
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
        let contents = try localContents(in: database, of: single.map { [$0.entry.id] })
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

    /// Removes content that is always online and finishes releases that waited for a confirmation or for a reader. Then
    /// releases whole automatic files from the least recently used one until the cache fits the limit and enough space is
    /// free. Only content safely in iCloud is ever released. While another handle of this vault is open, also in another
    /// process, nothing is released, because its readers cannot be seen from here; it is then done at the next opportunity.
    ///
    /// To be called after `SyncStore.confirmContent`; changes made through this vault apply the limit themselves.
    public func enforceCacheLimit() throws {
        let hasReleased = try Self.enforceCacheLimit(
            configuration, in: try openDatabase(), contents: (try catalog(), unreadableEntryCount), chunks: chunks,
            session: session)
        if hasReleased { onCacheRelease() }
    }

    /// `action` is called when `enforceCacheLimit` has removed content from this device, which may happen after any
    /// change or after the last reader of a file is gone. It must return at once.
    public func setOnCacheRelease(_ action: @escaping @Sendable () -> Void) { onCacheRelease = action }

    /// For the end of a change that is already stored: a failure must not look like a failure of the change.
    /// The limit is applied again at the next opportunity.
    func applyCacheLimit() {
        try? enforceCacheLimit()
    }

    /// Static, because `open` needs it before the actor exists. Returns whether anything was released.
    @discardableResult
    static func enforceCacheLimit(
        _ configuration: StorageConfiguration, in database: Database,
        contents: (index: CatalogIndex, unreadableCount: Int), chunks: ChunkStore, session: Session
    ) throws -> Bool {
        let hasFinished = try finishReleases(
            configuration, in: database, contents: contents, chunks: chunks, session: session)
        guard !configuration.keepEverythingLocal, let handleLock = session.handleLock else { return hasFinished }
        // Usually everything fits, which can be told without the write lock and the modes.
        let uploaded = try database.rows(
            """
            SELECT COALESCE(SUM(size), 0) FROM chunks JOIN contents USING (file_id)
            WHERE contents.uploaded = 1 AND checked = 1
            """)
        guard case .int(let bytes)? = uploaded.first?.first, bytes > 0 else { return hasFinished }
        let missingSpace = Self.missingSpace(configuration, chunks: chunks)
        guard bytes > configuration.cacheLimitBytes || missingSpace > 0 else { return hasFinished }

        // The files are removed after the exclusive lock ends. A handle opened in between does not know these chunks any
        // more: it removes the files itself, and chunks it then downloads have rows again, which `removeFiles` respects.
        let release = { () throws -> [FileID] in
            let modes = try StorageModes(in: database)
            let isComplete = try Self.isComplete(unreadableCount: contents.unreadableCount, in: database)
            let cache = try localContents(in: database).filter {
                $0.isSafeInCloud && $0.chunkCount > 0
                    && modes.knownMode(of: $0.id, in: contents.index, isComplete: isComplete) == .automatic
            }
            var excess = max(cache.reduce(0) { $0 + $1.bytes } - configuration.cacheLimitBytes, missingSpace)
            var released: [FileID] = []
            for content in cache where excess > 0 && !session.isOpen(content.id) {
                try forgetChunks(of: content.id, in: database)
                excess -= content.bytes
                released.append(content.id)
            }
            return released
        }
        let released = try database.transaction { try handleLock.whileAlone(release) ?? [] }
        removeFiles(of: released, in: database, chunks: chunks)
        return hasFinished || !released.isEmpty
    }

    /// How much has to be removed so that `minimumFreeBytes` are free. 0 also when the free space is not known.
    private static func missingSpace(_ configuration: StorageConfiguration, chunks: ChunkStore) -> Int64 {
        guard configuration.minimumFreeBytes > 0,
            let free = try? chunks.fileSystem.availableCapacity(at: chunks.root)
        else { return 0 }
        return max(configuration.minimumFreeBytes - free, 0)
    }

    /// Removes what is always online, and what `release` could not remove at once unless it has been kept since.
    /// Returns whether anything was removed.
    private static func finishReleases(
        _ configuration: StorageConfiguration, in database: Database,
        contents: (index: CatalogIndex, unreadableCount: Int), chunks: ChunkStore, session: Session
    ) throws -> Bool {
        try cancelKeptReleases(configuration, in: database, catalog: contents.index)
        let release = { () throws -> [FileID] in
            let files = try removableContents(in: database, contents: contents, session: session)
            for id in files { try forgetChunks(of: id, in: database) }
            return files
        }
        // Usually nothing, which can be told without the write lock.
        guard let handleLock = session.handleLock,
            try !removableContents(in: database, contents: contents, session: session).isEmpty
        else { return false }
        let released = try database.transaction { try handleLock.whileAlone(release) ?? [] }
        removeFiles(of: released, in: database, chunks: chunks)
        return !released.isEmpty
    }

    private static func removableContents(
        in database: Database, contents: (index: CatalogIndex, unreadableCount: Int), session: Session
    ) throws -> [FileID] {
        let modes = try StorageModes(in: database)
        let online = "OR EXISTS (SELECT 1 FROM chunks WHERE chunks.file_id = contents.file_id)"
        let rows = try database.rows(
            """
            SELECT file_id, release_when_uploaded FROM contents
            WHERE uploaded = 1 AND checked = 1
                AND (release_when_uploaded = 1 \(modes.contains(.alwaysOnline) ? online : ""))
            """)
        guard !rows.isEmpty else { return [] }
        let isComplete = try Self.isComplete(unreadableCount: contents.unreadableCount, in: database)
        return rows.compactMap { row in
            guard case .text(let hex) = row[0], let id = FileID(hex: hex), !session.isOpen(id) else { return nil }
            return switch modes.knownMode(of: id, in: contents.index, isComplete: isComplete) {
            case .alwaysOnline: id
            case .automatic: row[1] == .int(1) ? id : nil
            case .alwaysOffline, nil: nil
            }
        }
    }

    /// Also for files that are not confirmed yet: they may leave the folder that keeps them again before they are. Nothing
    /// is removed here, so other handles of the vault do not matter.
    private static func cancelKeptReleases(
        _ configuration: StorageConfiguration, in database: Database, catalog: CatalogIndex
    ) throws {
        let sql = "SELECT file_id FROM contents WHERE release_when_uploaded = 1"
        guard try !database.rows(sql + " LIMIT 1").isEmpty else { return }
        try database.transaction {
            let modes = try StorageModes(in: database)
            for row in try database.rows(sql) {
                guard case .text(let hex) = row[0], let id = FileID(hex: hex),
                    isKept(modes.resolve(id, in: catalog).mode, configuration)
                else { continue }
                try setWaitingForRelease(false, id, in: database)
            }
        }
    }
}

// MARK: - Helpers

extension VaultStore {
    /// Whether content with this mode is downloaded and never released by itself.
    static func isKept(_ mode: StorageMode, _ configuration: StorageConfiguration) -> Bool {
        mode == .alwaysOffline || (mode == .automatic && configuration.keepEverythingLocal)
    }

    /// Whether no entry is missing from the catalog in memory. A received one may still wait to be merged.
    private static func isComplete(unreadableCount: Int, in database: Database) throws -> Bool {
        try unreadableCount == 0 && database.rows("SELECT 1 FROM inbox LIMIT 1").isEmpty
    }

    /// From the least recently used one; all of them, or only those of the given files.
    static func localContents(
        in database: Database, of ids: (some Collection<FileID>)? = [FileID]?.none
    ) throws -> [LocalContent] {
        let filter = Self.filter("contents.file_id", ids?.lazy.map(\.hex))
        let rows = try database.rows(
            """
            SELECT contents.file_id, contents.uploaded, checked, COUNT(idx), COALESCE(SUM(size), 0),
                COALESCE(SUM(size * chunks.uploaded), 0)
            FROM contents LEFT JOIN chunks ON chunks.file_id = contents.file_id
            WHERE \(filter.sql)
            GROUP BY contents.file_id ORDER BY last_use
            """, filter.values)
        return rows.compactMap { row in
            guard case .text(let hex) = row[0], let id = FileID(hex: hex), case .int(let uploaded) = row[1],
                case .int(let checked) = row[2], case .int(let count) = row[3], case .int(let bytes) = row[4],
                case .int(let confirmed) = row[5]
            else { return nil }
            return LocalContent(
                id: id, isUploaded: uploaded == 1, isChecked: checked == 1, chunkCount: Int(count), bytes: bytes,
                confirmedBytes: confirmed)
        }
    }

    /// A condition that the column is one of the values; `nil`, or too many of them, does not limit it.
    static func filter(_ column: String, _ values: (some Collection<String>)?) -> (sql: String, values: [SQLValue]) {
        guard let values, values.count <= 1000 else { return ("true", []) }
        let list = repeatElement("?", count: values.count).joined(separator: ", ")
        return ("\(column) IN (\(list))", values.map { .text($0) })
    }

    /// The row in `contents` stays, so the content is known to be in iCloud. A running download would bring back what is
    /// being released.
    private static func forgetChunks(of id: FileID, in database: Database) throws {
        try database.run("DELETE FROM chunks WHERE file_id = ?", [.text(id.hex)])
        try database.run("DELETE FROM downloads WHERE file_id = ?", [.text(id.hex)])
        try setWaitingForRelease(false, id, in: database)
    }

    private static func setWaitingForRelease(_ isWaiting: Bool, _ id: FileID, in database: Database) throws {
        try database.run(
            "UPDATE contents SET release_when_uploaded = ? WHERE file_id = ?",
            [.int(isWaiting ? 1 : 0), .text(id.hex)])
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
