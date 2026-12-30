import Foundation
import SealedSealCore
import Testing

@testable import SealedSealStorage

struct TestError: Error {}

/// A new directory in the temporary directory, removed when the instance goes away.
final class TemporaryDirectory: Sendable {
    let url: URL

    init() throws {
        url = FileManager.default.testDirectory.appending(path: "SealedSealStorageTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }

    var databaseURL: URL { url.appending(path: "catalog.sqlite") }
}

extension Database {
    /// The first column of the first row.
    func value(_ sql: String, _ values: [SQLValue] = []) throws -> SQLValue? {
        try rows(sql, values).first?.first
    }
}

extension ItemStatus {
    /// Always offline by the mode of the item itself, or of the folder.
    static func offline(_ state: ItemState, by folder: FileID? = nil) -> ItemStatus {
        ItemStatus(state: state, mode: .alwaysOffline, source: folder.map { .folder($0) } ?? .own, isKept: true)
    }
}

extension VaultStore {
    /// As if all chunks and then the entry had been sent and confirmed.
    func markUploaded(_ id: FileID) async throws {
        let sync = try SyncStore(root: root)
        for index in 0..<(try chunkCounts(of: id).total) { try await sync.confirmChunk(index, of: id) }
        let record = try #require(try await sync.completedEntry(recordName(of: id), of: id))
        try await sync.confirmContent(of: id, sent: record, systemFields: Data("fields".utf8))
        try enforceCacheLimit()
    }
}

/// A vault in a temporary directory together with made-up source files.
struct TestVault {
    static let password = "password"
    static let configuration = StorageConfiguration(cacheLimitBytes: 1_000_000, keepEverythingLocal: false)
    static let chunkSize = 1024

    let root: URL
    let vaultKey: VaultKey
    private let directory: TemporaryDirectory
    private let header: VaultHeader

    init() throws {
        directory = try TemporaryDirectory()
        root = directory.url.appending(path: "Vault")
        // Weak parameters, only to keep the tests quick.
        let kdf = KDFParameters(salt: KDFParameters.standard().salt, opsLimit: 1, memLimitBytes: 8 * 1024 * 1024)
        let vault = try VaultHeader.create(password: Self.password, kdf: kdf)
        (header, vaultKey) = (vault.header, vault.vaultKey)
    }

    func create(
        chunkSize: Int = Self.chunkSize, thumbnails: any ThumbnailRendering = SystemThumbnailRenderer()
    ) throws -> VaultStore {
        try VaultStore.create(
            at: root, header: header, vaultKey: vaultKey, configuration: Self.configuration,
            environment: StorageEnvironment(chunkSize: chunkSize, thumbnails: thumbnails))
    }

    func open(
        fileSystem: any FileSystem = PosixFileSystem(), sourceAccess: any SourceAccess = CoordinatedAccess(),
        thumbnails: any ThumbnailRendering = SystemThumbnailRenderer()
    ) throws -> VaultStore {
        try VaultStore.open(
            at: root, vaultKey: vaultKey, configuration: Self.configuration,
            environment: StorageEnvironment(
                fileSystem: fileSystem, chunkSize: Self.chunkSize, sourceAccess: sourceAccess,
                thumbnails: thumbnails))
    }

    /// Creates a source file with random content.
    func makeSource(_ name: String, length: Int) throws -> URL {
        let sources = directory.url.appending(path: "sources")
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
        let url = sources.appending(path: name)
        var generator = SystemRandomNumberGenerator()
        try Data((0..<length).map { _ in UInt8.random(in: .min ... .max, using: &generator) }).write(to: url)
        return url
    }

    /// Fills a closed vault with folders in the root and small files in them, stored as an import stores them but in
    /// one transaction and without waiting for the drive. Thousands of real imports would take minutes.
    func fill(folderCount: Int, filesPerFolder: Int, content: Data) throws {
        let database = try Database(url: root.appending(path: "catalog.sqlite"), create: false)
        defer { database.close() }
        let cipher = CatalogCipher(vaultKey: vaultKey)
        let chunks = root.appending(path: "chunks")
        try FileManager.default.createDirectory(at: chunks, withIntermediateDirectories: true)

        func insert(_ name: String, _ kind: EntryKind, in parent: FileID?) throws -> FileID {
            let layout = kind == .folder ? nil : ChunkLayout(plaintextLength: Int64(content.count))
            let entry = CatalogEntry(
                id: FileID(), parentID: parent, name: name, kind: kind, layout: layout, createdAt: Date(),
                modifiedAt: Date())
            let recordName = VaultStore.newRecordName()
            try database.run(
                "INSERT INTO entries (record_name, sealed) VALUES (?, ?)",
                [.text(recordName), .blob(try cipher.seal(entry, recordName: recordName))])
            return entry.id
        }

        try database.transaction {
            for folder in 0..<folderCount {
                let parent = try insert("Folder \(folder)", .folder, in: nil)
                for file in 0..<filesPerFolder {
                    let id = try insert("Note \(file).txt", .text, in: parent)
                    let sealed = try ChunkCipher(key: vaultKey.fileKey(for: id), fileID: id)
                        .seal(content, index: 0, isFinal: true)
                    let directory = chunks.appending(path: id.hex)
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
                    try sealed.write(to: directory.appending(path: "0"))
                    try database.run(
                        "INSERT INTO contents (file_id, chunk_count, uploaded, last_use) VALUES (?, 1, 0, 1)",
                        [.text(id.hex)])
                    try database.run(
                        "INSERT INTO chunks (file_id, idx, size) VALUES (?, 0, ?)",
                        [.text(id.hex), .int(Int64(sealed.count))])
                }
            }
        }
    }

    /// Through a second connection, so also what an open vault has really stored.
    func query(_ sql: String, _ values: [SQLValue] = []) throws -> [[SQLValue]] {
        let database = try Database(url: root.appending(path: "catalog.sqlite"), create: false)
        defer { database.close() }
        return try database.rows(sql, values)
    }

    func chunkURL(_ entry: CatalogEntry, _ index: Int) -> URL {
        root.appending(path: "chunks/\(entry.id.hex)/\(index)")
    }

    /// A temporary file, as iCloud hands over a downloaded chunk.
    func makeDownload(_ data: Data) throws -> URL {
        let url = directory.url.appending(path: "download-\(UUID().uuidString)")
        try data.write(to: url)
        return url
    }

    /// Names in a directory of the vault, a missing one is empty.
    func names(in path: String) throws -> [String] {
        let url = root.appending(path: path)
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try PosixFileSystem().names(in: url).sorted()
    }

    /// Reads the content through a newly opened vault, so only what is really stored.
    func storedPlaintext(_ entry: CatalogEntry) async throws -> Data {
        let layout = try #require(entry.layout)
        let store = try open()
        let content = try await store.openContent(entry.id).read(0..<layout.plaintextLength)
        await store.close()
        return content
    }

    /// Everything an import may change, to compare the states before and after it. Without `last_use`, which changes
    /// also by reading.
    func snapshot() throws -> Snapshot {
        Snapshot(
            rows: try [
                "* FROM entries", "* FROM thumbnails", "file_id, chunk_count, uploaded FROM contents",
                "* FROM chunks", "* FROM outbox",
            ].map { try query("SELECT \($0) ORDER BY 1, 2") },
            chunks: try names(in: "chunks").map { [$0] + (try names(in: "chunks/\($0)")) },
            staging: try names(in: "staging"))
    }

    struct Snapshot: Equatable {
        let rows: [[[SQLValue]]]
        let chunks: [[String]]
        let staging: [String]
    }
}
