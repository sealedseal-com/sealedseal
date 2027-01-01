import Foundation
import SealedSealCore

public struct StorageConfiguration: Sendable, Equatable {
    /// How much content of automatic files may stay on the device.
    public var cacheLimitBytes: Int64
    /// Automatic files are all downloaded and stay. The option of the Mac app, and of any vault that does not synchronize.
    public var keepEverythingLocal: Bool
    /// With less free space on the device the cache is reduced also below its limit.
    public var minimumFreeBytes: Int64

    public init(cacheLimitBytes: Int64, keepEverythingLocal: Bool, minimumFreeBytes: Int64 = 0) {
        self.cacheLimitBytes = cacheLimitBytes
        self.keepEverythingLocal = keepEverythingLocal
        self.minimumFreeBytes = minimumFreeBytes
    }
}

/// What tests replace.
struct StorageEnvironment: Sendable {
    var fileSystem: any FileSystem = PosixFileSystem()
    var now: @Sendable () -> Date = { Date() }
    var chunkSize = ChunkLayout.defaultChunkSize
    var sourceAccess: any SourceAccess = CoordinatedAccess()
    var thumbnails: any ThumbnailRendering = SystemThumbnailRenderer()
}

/// What is sent to iCloud. The raw values are stored in the database.
enum OutboxKind: String {
    case header, entry, thumbnail, content
}

enum OutboxOperation: String {
    case save, delete
}

/// An open vault on this device and the only writer of its data.
///
/// The disk holds only sealed data and bookkeeping under random identifiers. The readable catalog exists only in
/// memory between opening and `close`.
public actor VaultStore {
    /// The number of entries that could not be opened or stored: damaged, or written by a newer version of the app.
    /// They stay in the database unchanged. Those received from iCloud count since the last `applyInbox`.
    public var unreadableEntryCount: Int { unreadableRecords.count }

    /// The number of entries not shown anywhere, because their folder has not arrived yet.
    public var waitingForFolderCount: Int { index.waitingForFolder.count }

    let root: URL
    let fileSystem: any FileSystem
    let chunks: ChunkStore
    /// Change it through `setConfiguration`, which applies the limit.
    var configuration: StorageConfiguration
    let now: @Sendable () -> Date
    let chunkSize: Int
    let sourceAccess: any SourceAccess
    let thumbnails: any ThumbnailRendering
    nonisolated let session: Session

    /// Read it through `catalog()`, which fails once the vault is closed. Change it only after a commit.
    var index: CatalogIndex
    /// The names of the records counted by `unreadableEntryCount`.
    var unreadableRecords: Set<String>
    /// Changes applied by an `applyInbox` that then failed.
    var unreportedChanges = CatalogChanges()
    /// Files the user wanted to release before they were checked, which are then checked first.
    var refusedReleases: Set<FileID> = []
    /// See `setOnCacheRelease`.
    var onCacheRelease: @Sendable () -> Void = {}
    private var database: Database?
    private var key: VaultKey?

    private init(
        root: URL, database: sending Database, vaultKey: VaultKey, configuration: StorageConfiguration,
        environment: StorageEnvironment, session: Session,
        contents: (index: CatalogIndex, unreadable: Set<String>)
    ) {
        self.session = session
        self.root = root
        self.database = database
        key = vaultKey
        self.configuration = configuration
        fileSystem = environment.fileSystem
        chunks = ChunkStore(root: root, fileSystem: environment.fileSystem)
        now = environment.now
        chunkSize = environment.chunkSize
        sourceAccess = environment.sourceAccess
        thumbnails = environment.thumbnails
        index = contents.index
        unreadableRecords = contents.unreadable
    }

    /// Ends the work with the vault and drops the readable catalog and the key from memory.
    /// Every later call throws `StorageError.closed`.
    public func close() {
        session.close()
        index = CatalogIndex()
        key = nil
        database?.close()
        database = nil
    }

    /// Stores the header after a change of the password or of the recovery key.
    ///
    /// Throws `StorageError.wrongVaultKey` for a header of another vault, which could never unlock this one, and
    /// `.headerIsSynchronized` when the change would not reach the other devices.
    public func replaceHeader(_ header: VaultHeader) throws {
        let database = try openDatabase()
        try database.transaction {
            // Here, because the sync may start while the new header is being made.
            guard try !Self.isHeaderSynchronized(in: database) else { throw StorageError.headerIsSynchronized }
            do {
                guard try Self.header(in: database)?.vaultID == header.vaultID else {
                    throw StorageError.wrongVaultKey
                }
            } catch CoreError.corruptedHeader {
                // The new header repairs the damaged one.
            }
            try Self.store(header, in: database)
        }
    }

    // MARK: For the extensions

    /// The catalog of the open vault.
    func catalog() throws -> CatalogIndex {
        try session.check()
        return index
    }

    func openDatabase() throws -> Database {
        guard let database else { throw StorageError.closed }
        return database
    }

    func vaultKey() throws -> VaultKey {
        guard let key else { throw StorageError.closed }
        return key
    }

    /// Seals and stores the entries, queues them for iCloud and runs `body`, all in one transaction.
    /// The catalog in memory changes only after the commit, so on an error everything stays as it was.
    func save(_ entries: [StoredEntry], also body: (Database) throws -> Void) throws {
        let database = try openDatabase()
        let cipher = CatalogCipher(vaultKey: try vaultKey())
        let sealed = try entries.map { try cipher.seal($0.entry, recordName: $0.recordName) }
        try database.transaction {
            for (stored, sealed) in zip(entries, sealed) {
                // Not `INSERT OR REPLACE`, which would forget the version confirmed by iCloud.
                try database.run(
                    """
                    INSERT INTO entries (record_name, sealed) VALUES (?, ?)
                    ON CONFLICT (record_name) DO UPDATE SET sealed = excluded.sealed
                    """,
                    [.text(stored.recordName), .blob(sealed)])
                try enqueue(.entry, key: stored.recordName, .save, in: database)
            }
            try body(database)
        }
        for stored in entries { index.upsert(stored) }
    }

    /// Must be called in the transaction of the change. A repeated change gets a new `sequence`, so the uploader
    /// can tell that the record changed while it was being sent. It is random and says nothing about the order of changes.
    func enqueue(
        _ kind: OutboxKind, key: String, _ operation: OutboxOperation, in database: Database
    ) throws {
        try database.run(
            """
            INSERT INTO outbox (kind, key, operation) VALUES (?, ?, ?)
            ON CONFLICT (kind, key) DO UPDATE SET sequence = excluded.sequence, operation = excluded.operation,
                chunk_count = excluded.chunk_count, choice = excluded.choice
            """,
            [.text(kind.rawValue), .text(key), .text(operation.rawValue)])
    }
}

// MARK: - Create and open

extension VaultStore {
    /// Creates an empty vault. `vaultKey` must be the one `header` wraps; this cannot be checked here.
    ///
    /// With `account` it is a vault that already is in iCloud of this account and whose catalog will arrive from there.
    /// Until then, items whose folder has not arrived are hidden instead of shown in the root.
    public static func create(
        at root: URL, header: VaultHeader, vaultKey: VaultKey, configuration: StorageConfiguration,
        joining account: String? = nil
    ) throws -> VaultStore {
        try create(
            at: root, header: header, vaultKey: vaultKey, configuration: configuration, joining: account,
            environment: StorageEnvironment())
    }

    static func create(
        at root: URL, header: VaultHeader, vaultKey: VaultKey, configuration: StorageConfiguration,
        joining account: String? = nil, environment: StorageEnvironment
    ) throws -> VaultStore {
        try createDirectories(root.absoluteURL, fileSystem: environment.fileSystem)
        try excludeFromBackup(root)
        let database = try Database(url: databaseURL(root), create: true)
        try Schema.migrate(database)
        // The names of the new files must be durable before the vault counts as created.
        try environment.fileSystem.flush(root)
        let session = try database.transaction { () -> Session in
            // Entries without a header would be a damaged vault, which must not get a new key.
            guard try database.rows("SELECT 1 FROM meta UNION ALL SELECT 1 FROM entries LIMIT 1").isEmpty else {
                throw StorageError.vaultAlreadyExists
            }
            // `Self`, because older compilers would take the constant below for it.
            try Self.store(header, in: database)
            if let account { try Self.startJoining(account, in: database) }
            return Session(handleLock: ChunkStore(root: root, fileSystem: environment.fileSystem).lockHandle())
        }
        let store = VaultStore(
            root: root, database: database, vaultKey: vaultKey, configuration: configuration,
            environment: environment, session: session,
            contents: (CatalogIndex(hidesOrphans: account != nil), []))
        store.applyCacheLimitAfterReading()
        return store
    }

    /// Removes what an interrupted import left behind and decrypts the catalog into memory.
    ///
    /// Throws `StorageError.wrongVaultKey` when the key opens no entry and some refuse it. In a vault without
    /// entries of a known version a wrong key cannot be detected, so the key must come from unlocking the header of this vault.
    public static func open(
        at root: URL, vaultKey: VaultKey, configuration: StorageConfiguration
    ) throws -> VaultStore {
        try open(
            at: root, vaultKey: vaultKey, configuration: configuration,
            environment: StorageEnvironment())
    }

    static func open(
        at root: URL, vaultKey: VaultKey, configuration: StorageConfiguration,
        environment: StorageEnvironment
    ) throws -> VaultStore {
        let database = try openDatabase(at: root)
        let chunks = ChunkStore(root: root, fileSystem: environment.fileSystem)
        let session = try database.transaction { () -> Session in
            let session = Session(handleLock: chunks.lockHandle())
            try chunks.removeLeftovers(known: storedChunks(in: database))
            return session
        }
        var contents = try readCatalog(in: database, vaultKey: vaultKey)
        contents.index.waitingForFolder = try waitingForFolder(contents.index, at: environment.now(), in: database)
        // Only bookkeeping, which must not prevent opening the vault.
        try? enforceCacheLimit(
            configuration, in: database, contents: (contents.index, contents.unreadable.count), chunks: chunks,
            session: session)
        // The configuration may differ from the last one.
        try? updateDownloads(configuration, in: database, catalog: contents.index)
        let store = VaultStore(
            root: root, database: database, vaultKey: vaultKey, configuration: configuration,
            environment: environment, session: session, contents: contents)
        store.applyCacheLimitAfterReading()
        return store
    }

    /// The cache limit skips files that are being read, so it is applied again when the last reader is gone.
    private nonisolated func applyCacheLimitAfterReading() {
        session.setOnLastRelease { [weak self] _ in
            Task { [weak self] in await self?.applyCacheLimit() }
        }
    }

    /// The header needed to unlock the vault, `nil` when there is no vault. Creates nothing.
    ///
    /// Throws `CoreError.corruptedHeader` for a damaged header and `CoreError.unsupportedVersion` for a newer one.
    public static func storedHeader(at root: URL) throws -> VaultHeader? {
        guard try exists(databaseURL(root)) else { return nil }
        let database = try Database(url: databaseURL(root), create: false)
        defer { database.close() }
        return try header(in: database)
    }

    /// Opens the database of an existing vault and brings it to the current version. Needs no key.
    static func openDatabase(at root: URL) throws -> Database {
        guard try exists(databaseURL(root)) else { throw StorageError.vaultNotFound }
        let database = try Database(url: databaseURL(root), create: false)
        guard try headerData(in: database) != nil else { throw StorageError.vaultNotFound }
        try Schema.migrate(database)
        return database
    }

    private static func databaseURL(_ root: URL) -> URL { root.appending(path: "catalog.sqlite") }

    private static func readCatalog(
        in database: Database, vaultKey: VaultKey
    ) throws -> (index: CatalogIndex, unreadable: Set<String>) {
        let cipher = CatalogCipher(vaultKey: vaultKey)
        let rows = try database.rows("SELECT record_name, sealed FROM entries ORDER BY record_name")
        var entries: [StoredEntry] = []
        var unreadable: Set<String> = []
        var deleted: Set<FileID> = []
        var (openedCount, refusedCount) = (0, 0)
        for row in rows {
            guard case .text(let recordName) = row[0], case .blob(let sealed) = row[1] else { continue }
            do {
                let entry = try cipher.open(sealed, recordName: recordName)
                openedCount += 1
                // What remains of a deleted item is only for the sync.
                if entry.deletedAt == nil {
                    entries.append(StoredEntry(recordName: recordName, entry: entry))
                } else {
                    deleted.insert(entry.id)
                }
            } catch {
                if case CoreError.authenticationFailed = error { refusedCount += 1 }
                unreadable.insert(recordName)
            }
        }
        // Entries of another version say nothing about the key, so they must not hide that it opens none of the others.
        guard refusedCount == 0 || openedCount > 0 else { throw StorageError.wrongVaultKey }
        let isJoining = try joiningState(in: database) != nil
        return (CatalogIndex(entries, hidesOrphans: isJoining, deleted: deleted), unreadable)
    }

    private static func storedChunks(in database: Database) throws -> [FileID: Set<Int>] {
        var chunks: [FileID: Set<Int>] = [:]
        for row in try database.rows("SELECT file_id, idx FROM chunks") {
            guard case .text(let hex) = row[0], case .int(let index) = row[1], let id = FileID(hex: hex) else {
                continue
            }
            chunks[id, default: []].insert(Int(index))
        }
        return chunks
    }
}

// MARK: - Header

extension VaultStore {
    static func header(in database: Database) throws -> VaultHeader? {
        guard let data = try headerData(in: database) else { return nil }
        do {
            return try JSONDecoder().decode(VaultHeader.self, from: data)
        } catch let error as CoreError {
            throw error
        } catch {
            throw CoreError.corruptedHeader
        }
    }

    /// Does not need the current schema: `nil` also for an empty database left by an interrupted creation.
    private static func headerData(in database: Database) throws -> Data? {
        guard case .int(let version)? = try database.rows("PRAGMA user_version").first?.first, version > 0 else {
            return nil
        }
        guard version <= Schema.version else { throw StorageError.newerDatabase(version: Int(version)) }
        guard case .blob(let data)? = try database.rows("SELECT value FROM meta WHERE key = 'header'").first?.first
        else { return nil }
        return data
    }

    static func store(_ header: VaultHeader, in database: Database) throws {
        try database.run(
            "INSERT OR REPLACE INTO meta (key, value) VALUES ('header', ?)", [.blob(try encoded(header))])
    }

    /// As it is stored here and in iCloud.
    public static func encoded(_ header: VaultHeader) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(header)
    }
}

// MARK: - Directory of the vault

extension VaultStore {
    /// Creates the directory with all missing ones above it. Each new name is made durable, because the vault may
    /// soon hold the only copy of a file.
    static func createDirectories(_ url: URL, fileSystem: any FileSystem) throws {
        guard try !exists(url) else { return }
        let parent = url.deletingLastPathComponent()
        try createDirectories(parent, fileSystem: fileSystem)
        try fileSystem.createDirectory(url)
        try fileSystem.flush(parent)
    }

    private static func exists(_ url: URL) throws -> Bool {
        var info = stat()
        guard stat(url.path, &info) != 0 else { return true }
        let code = errno
        guard code == ENOENT else { throw StorageError(errno: code) }
        return false
    }

    /// iCloud already holds the vault, and a backup would count against the quota twice.
    static func excludeFromBackup(_ root: URL) throws {
        var root = root
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        do {
            try root.setResourceValues(values)
        } catch {
            // An error of Foundation contains the path.
            throw StorageError.io(errno: EIO)
        }
    }
}
