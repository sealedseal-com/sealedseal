import Foundation
import SealedSealCore
import Testing

@testable import SealedSealStorage

struct TestError: Error {}

/// A new directory in the temporary directory, removed when the instance goes away.
final class TemporaryDirectory: Sendable {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory.appending(path: "SealedSealStorageTests-\(UUID().uuidString)")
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

    func create(chunkSize: Int = Self.chunkSize) throws -> VaultStore {
        try VaultStore.create(
            at: root, header: header, vaultKey: vaultKey, configuration: Self.configuration,
            environment: StorageEnvironment(chunkSize: chunkSize))
    }

    func open(fileSystem: any FileSystem = PosixFileSystem()) throws -> VaultStore {
        try VaultStore.open(
            at: root, vaultKey: vaultKey, configuration: Self.configuration,
            environment: StorageEnvironment(fileSystem: fileSystem, chunkSize: Self.chunkSize))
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

    /// Through a second connection, so also what an open vault has really stored.
    func query(_ sql: String, _ values: [SQLValue] = []) throws -> [[SQLValue]] {
        let database = try Database(url: root.appending(path: "catalog.sqlite"), create: false)
        defer { database.close() }
        return try database.rows(sql, values)
    }

    /// Names in a directory of the vault, a missing one is empty.
    func names(in path: String) throws -> [String] {
        let url = root.appending(path: path)
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try PosixFileSystem().names(in: url).sorted()
    }

    /// Reads the chunks directly; they must open with the key derived from the vault key and with the stored layout.
    func storedPlaintext(_ entry: CatalogEntry) throws -> Data {
        let layout = try #require(entry.layout)
        let chunks = ChunkStore(root: root, fileSystem: PosixFileSystem())
        let cipher = ChunkCipher(key: vaultKey.fileKey(for: entry.id), fileID: entry.id)
        let opener = FileOpener(cipher: cipher, layout: layout)
        return try (0..<layout.chunkCount).reduce(into: Data()) { content, index in
            content += try opener.open(chunk: chunks.read(entry.id, index: index), index: index)
        }
    }

    /// Everything an import may change, to compare the states before and after it.
    func snapshot() throws -> Snapshot {
        Snapshot(
            rows: try ["entries", "contents", "chunks", "outbox"].map {
                try query("SELECT * FROM \($0) ORDER BY 1, 2")
            },
            chunks: try names(in: "chunks").map { [$0] + (try names(in: "chunks/\($0)")) },
            staging: try names(in: "staging"))
    }

    struct Snapshot: Equatable {
        let rows: [[[SQLValue]]]
        let chunks: [[String]]
        let staging: [String]
    }
}
