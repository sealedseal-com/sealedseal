import Foundation
import SealedSealCore
import Synchronization
import Testing

@testable import SealedSealStorage

@Suite struct ContentReaderTests {
    private let vault: TestVault

    init() throws {
        vault = try TestVault()
    }

    // MARK: Reading

    @Test func readsAnyRange() async throws {
        let (store, (entry, content)) = try await vaultWithFile()
        let reader = try await store.openContent(entry.id)
        #expect(reader.entry == entry)
        for range in [0..<5000, 1500..<2600, 1024..<2048, 4999..<5000, 700..<700, 5000..<5000] as [Range<Int64>] {
            #expect(try reader.read(range) == content[Int(range.lowerBound)..<Int(range.upperBound)])
        }
        for range in [-1..<10, 0..<5001, 6000..<6000] as [Range<Int64>] {
            #expect(throws: CoreError.malformed) { try reader.read(range) }
        }
    }

    /// Listing the directory for every read would make reading a large file quadratic.
    @Test func readingDoesNotListAllChunks() async throws {
        let (store, (entry, content)) = try await vaultWithFile()
        let reader = try await store.openContent(entry.id)
        try FileManager.default.removeItem(at: chunkURL(entry, 3))
        let directory = chunkURL(entry, 0).deletingLastPathComponent().path
        // The files can be opened, but not listed.
        #expect(chmod(directory, 0o300) == 0)
        defer { chmod(directory, 0o700) }
        #expect(throws: StorageError.self) { try PosixFileSystem().names(in: URL(filePath: directory)) }
        #expect(try reader.read(1000..<3000) == content[1000..<3000])
        #expect(throws: StorageError.contentNotLocal(chunks: [3])) { try reader.read(0..<5000) }
    }

    @Test func readsEmptyFile() async throws {
        let (store, (entry, _)) = try await vaultWithFile(length: 0)
        let reader = try await store.openContent(entry.id)
        #expect(try reader.read(0..<0) == Data())
        #expect(reader.missingChunks(in: 0..<10).isEmpty)
    }

    @Test func readsAfterReopening() async throws {
        let (store, (entry, content)) = try await vaultWithFile()
        await store.close()
        #expect(try await vault.open().openContent(entry.id).read(0..<5000) == content)
    }

    /// Chunks of the real size.
    @Test func readsLargeFile() async throws {
        let source = try vault.makeSource("a.mov", length: 10_000_000)
        let content = try Data(contentsOf: source)
        let store = try vault.create(chunkSize: ChunkLayout.defaultChunkSize)
        let reader = try await store.openContent(store.importFile(at: source).id)
        #expect(try reader.read(0..<10_000_000) == content)
        #expect(try reader.read(4_194_000..<8_390_000) == content[4_194_000..<8_390_000])
    }

    @Test func readsFromSeveralThreads() async throws {
        let (store, (entry, content)) = try await vaultWithFile()
        let reader = try await store.openContent(entry.id)
        try await withThrowingTaskGroup(of: Bool.self) { group in
            for start in 0..<20 {
                group.addTask {
                    try reader.read(Int64(start * 200)..<Int64(start * 200 + 1200))
                        == content[(start * 200)..<(start * 200 + 1200)]
                }
            }
            for try await isEqual in group { #expect(isEqual) }
        }
    }

    @Test func onlyFilesHaveContent() async throws {
        let store = try vault.create()
        let folder = try await store.createFolder(named: "Smlouvy", in: nil)
        for id in [folder.id, FileID()] {
            await #expect(throws: StorageError.itemNotFound) { try await store.openContent(id) }
            await #expect(throws: StorageError.itemNotFound) { try await store.storeChunk(Data(), index: 0, of: id) }
        }
    }

    @Test func openedContentIsMostRecent() async throws {
        let (store, (first, _)) = try await vaultWithFile()
        let second = try await store.importFile(at: vault.makeSource("b.pdf", length: 10))
        let order = "SELECT file_id FROM contents ORDER BY last_use DESC"
        #expect(try vault.query(order) == [[.text(second.id.hex)], [.text(first.id.hex)]])
        _ = try await store.openContent(first.id)
        #expect(try vault.query(order) == [[.text(first.id.hex)], [.text(second.id.hex)]])
    }

    @Test func fullDiskDoesNotPreventReading() async throws {
        let (store, (entry, content)) = try await vaultWithFile()
        try await store.failUpdatesOfContentsWithFullDisk()
        #expect(try await store.openContent(entry.id).read(0..<5000) == content)
        #expect(try vault.query("SELECT last_use FROM contents") == [[.int(1)]])
    }

    // MARK: Session

    @Test func closedVaultStopsReader() async throws {
        let (store, (entry, _)) = try await vaultWithFile()
        let reader = try await store.openContent(entry.id)
        await store.close()
        #expect(throws: StorageError.closed) { try reader.read(0..<10) }
        #expect(throws: StorageError.closed) { try reader.read(0..<0) }
        #expect(!store.session.isOpen(entry.id))
        await #expect(throws: StorageError.closed) { try await store.openContent(entry.id) }
    }

    @Test func contentIsOpenUntilLastReaderIsGone() async throws {
        let (store, (entry, _)) = try await vaultWithFile()
        var first: ContentReader? = try await store.openContent(entry.id)
        var second: ContentReader? = try await store.openContent(entry.id)
        #expect(try first?.read(0..<1).count == 1)
        first = nil
        #expect(store.session.isOpen(entry.id))
        #expect(try second?.read(0..<1).count == 1)
        second = nil
        #expect(!store.session.isOpen(entry.id))
    }

    // MARK: Missing and damaged chunks

    @Test func reportsAllMissingChunks() async throws {
        let (store, (entry, content)) = try await vaultWithFile()
        let reader = try await store.openContent(entry.id)
        for index in [1, 3] { try FileManager.default.removeItem(at: chunkURL(entry, index)) }
        #expect(throws: StorageError.contentNotLocal(chunks: [1, 3])) { try reader.read(0..<5000) }
        #expect(throws: StorageError.contentNotLocal(chunks: [3])) { try reader.read(2048..<5000) }
        #expect(reader.missingChunks(in: 0..<5000) == [1, 3])
        #expect(reader.missingChunks(in: 2048..<3072).isEmpty)
        #expect(try reader.read(10..<1000) == content[10..<1000])

        // Opening forgets the chunks that are gone.
        _ = try await store.openContent(entry.id)
        #expect(try vault.query("SELECT idx FROM chunks ORDER BY idx") == [[.int(0)], [.int(2)], [.int(4)]])
    }

    @Test func damagedChunkIsReportedAndKept() async throws {
        let (store, (entry, content)) = try await vaultWithFile()
        let url = chunkURL(entry, 1)
        var damaged = try Data(contentsOf: url)
        damaged[100] ^= 1
        try damaged.write(to: url)
        let reader = try await store.openContent(entry.id)
        #expect(throws: StorageError.contentDamaged(chunk: 1)) { try reader.read(0..<5000) }
        #expect(try reader.read(2048..<5000) == content[2048..<5000])
        #expect(try Data(contentsOf: url) == damaged)

        // Cut off, and written by a newer version of the app.
        try damaged.prefix(10).write(to: url)
        #expect(throws: StorageError.contentDamaged(chunk: 1)) { try reader.read(1024..<1025) }
        damaged[0] = 2
        try damaged.write(to: url)
        #expect(throws: CoreError.unsupportedVersion(2)) { try reader.read(1024..<1025) }
    }

    // MARK: Downloaded chunks

    @Test func downloadedChunkCompletesContent() async throws {
        let (store, (entry, content)) = try await vaultWithFile()
        let sealed = try Data(contentsOf: chunkURL(entry, 1))
        let before = try vault.snapshot()
        try FileManager.default.removeItem(at: chunkURL(entry, 1))
        let reader = try await store.openContent(entry.id)
        try await store.storeChunk(sealed, index: 1, of: entry.id)
        #expect(try reader.read(0..<5000) == content)
        #expect(try vault.snapshot() == before)
    }

    /// An entry that came from iCloud: no content is known to this device.
    @Test func downloadedContentIsUploaded() async throws {
        let (store, (entry, content)) = try await vaultWithFile()
        let sealed = try (0..<5).map { try Data(contentsOf: chunkURL(entry, $0)) }
        try await store.forgetContent(of: entry.id)
        let reader = try await store.openContent(entry.id)
        #expect(throws: StorageError.contentNotLocal(chunks: [0, 1, 2, 3, 4])) { try reader.read(0..<5000) }
        for (index, chunk) in sealed.enumerated().reversed() {
            try await store.storeChunk(chunk, index: index, of: entry.id)
        }
        #expect(try reader.read(0..<5000) == content)
        #expect(try vault.query("SELECT chunk_count, uploaded FROM contents") == [[.int(5), .int(1)]])
        #expect(try vault.query("SELECT 1 FROM outbox WHERE kind = 'content'").isEmpty)
        await store.close()
        #expect(try await vault.open().openContent(entry.id).read(0..<5000) == content)
    }

    @Test func foreignChunkIsRefused() async throws {
        let (store, (entry, _)) = try await vaultWithFile()
        let other = try await store.importFile(at: vault.makeSource("b.pdf", length: 5000))
        let foreign = try Data(contentsOf: chunkURL(other, 1))
        let shifted = try Data(contentsOf: chunkURL(entry, 2))
        try FileManager.default.removeItem(at: chunkURL(entry, 1))
        let before = try vault.snapshot()
        for chunk in [foreign, shifted, Data()] {
            await #expect(throws: StorageError.contentDamaged(chunk: 1)) {
                try await store.storeChunk(chunk, index: 1, of: entry.id)
            }
        }
        for index in [-1, 5] {
            await #expect(throws: StorageError.contentDamaged(chunk: index)) {
                try await store.storeChunk(shifted, index: index, of: entry.id)
            }
        }
        #expect(try vault.snapshot() == before)
    }

    @Test func presentChunkIsLeftAlone() async throws {
        let (store, (entry, _)) = try await vaultWithFile()
        let sealed = try Data(contentsOf: chunkURL(entry, 1))
        let kept = Data("kept".utf8)
        try kept.write(to: chunkURL(entry, 1))
        try await store.storeChunk(sealed, index: 1, of: entry.id)
        #expect(try Data(contentsOf: chunkURL(entry, 1)) == kept)
    }

    @Test func chunkLeftByInterruptedChangeIsReplaced() async throws {
        let (store, (entry, content)) = try await vaultWithFile()
        let sealed = try Data(contentsOf: chunkURL(entry, 1))
        try FileManager.default.removeItem(at: chunkURL(entry, 1))
        let reader = try await store.openContent(entry.id)
        try sealed.prefix(100).write(to: chunkURL(entry, 1))
        try await store.storeChunk(sealed, index: 1, of: entry.id)
        #expect(try reader.read(0..<5000) == content)
    }

    @Test func failedStoringLeavesNothing() async throws {
        let (store, (entry, content)) = try await vaultWithFile()
        let sealed = try Data(contentsOf: chunkURL(entry, 1))
        try FileManager.default.removeItem(at: chunkURL(entry, 1))
        _ = try await store.openContent(entry.id)
        let before = try vault.snapshot()

        // The database refuses the row after the file is in place.
        try await store.runInDatabase(
            "CREATE TEMP TRIGGER refuse BEFORE INSERT ON chunks BEGIN SELECT RAISE(ABORT, 'refused'); END")
        await #expect(throws: StorageError.self) { try await store.storeChunk(sealed, index: 1, of: entry.id) }
        #expect(try vault.snapshot() == before)
        try await store.runInDatabase("DROP TRIGGER refuse")
        await store.close()

        let full = try vault.open(fileSystem: FaultyFileSystem(.diskFull(atWrite: 1)))
        await #expect(throws: StorageError.diskFull) { try await full.storeChunk(sealed, index: 1, of: entry.id) }
        #expect(try vault.snapshot() == before)
        await full.close()

        let healthy = try vault.open()
        try await healthy.storeChunk(sealed, index: 1, of: entry.id)
        #expect(try await healthy.openContent(entry.id).read(0..<5000) == content)
    }

    /// Another process could otherwise store the same chunk just before the cleanup removes it.
    @Test func failedStoringCleansUpUnderWriteLock() async throws {
        let (store, (entry, _)) = try await vaultWithFile()
        let sealed = try Data(contentsOf: chunkURL(entry, 1))
        try FileManager.default.removeItem(at: chunkURL(entry, 1))
        _ = try await store.openContent(entry.id)
        await store.close()

        let fileSystem = LockCheckingFileSystem(chunk: chunkURL(entry, 1), database: vault.root)
        let checked = try vault.open(fileSystem: fileSystem)
        try await checked.runInDatabase(
            "CREATE TEMP TRIGGER refuse BEFORE INSERT ON chunks BEGIN SELECT RAISE(ABORT, 'refused'); END")
        await #expect(throws: StorageError.self) { try await checked.storeChunk(sealed, index: 1, of: entry.id) }
        #expect(fileSystem.wasLocked.withLock { $0 } == [true])
        #expect(try vault.names(in: "chunks/\(entry.id.hex)") == ["0", "2", "3", "4"])
    }

    // MARK: Helpers

    /// With the default length the file has five chunks.
    private func vaultWithFile(length: Int = 5000) async throws -> (VaultStore, (CatalogEntry, Data)) {
        let source = try vault.makeSource("a.pdf", length: length)
        let store = try vault.create()
        return (store, (try await store.importFile(at: source), try Data(contentsOf: source)))
    }

    private func chunkURL(_ entry: CatalogEntry, _ index: Int) -> URL {
        vault.root.appending(path: "chunks/\(entry.id.hex)/\(index)")
    }
}

/// Records whether the database was locked for writing each time the given chunk was removed.
private final class LockCheckingFileSystem: FileSystem {
    let wasLocked = Mutex<[Bool]>([])
    private let base = PosixFileSystem()
    private let chunk: URL
    private let database: URL

    init(chunk: URL, database root: URL) {
        self.chunk = chunk
        database = root.appending(path: "catalog.sqlite")
    }

    func remove(_ url: URL) throws {
        if url.path == chunk.path {
            let other = try Database(url: database, create: false)
            defer { other.close() }
            try other.run("PRAGMA busy_timeout = 0")
            let isFree = (try? other.transaction {}) != nil
            wasLocked.withLock { $0.append(!isFree) }
        }
        try base.remove(url)
    }

    func createDirectory(_ url: URL) throws { try base.createDirectory(url) }
    func write(_ data: Data, to url: URL) throws { try base.write(data, to: url) }
    func flush(_ directory: URL) throws { try base.flush(directory) }
    func move(_ source: URL, to target: URL) throws { try base.move(source, to: target) }
    func read(_ url: URL) throws -> Data { try base.read(url) }
    func names(in directory: URL) throws -> [String] { try base.names(in: directory) }
    func availableCapacity(at url: URL) throws -> Int64 { try base.availableCapacity(at: url) }
}

extension VaultStore {
    fileprivate func runInDatabase(_ sql: String) throws {
        try openDatabase().run(sql)
    }

    /// As if the entry had come from iCloud.
    fileprivate func forgetContent(of id: FileID) throws {
        try openDatabase().run("DELETE FROM contents")
        try openDatabase().run("DELETE FROM outbox WHERE kind = 'content'")
        try chunks.remove(id)
    }

    /// The change of `last_use` then needs more pages than the database may get.
    fileprivate func failUpdatesOfContentsWithFullDisk() throws {
        try runInDatabase(
            """
            CREATE TEMP TRIGGER grow AFTER UPDATE ON contents
            BEGIN INSERT INTO meta (key, value) VALUES ('filler', zeroblob(1000000)); END
            """)
        // SQLite raises the limit to the current number of pages.
        try runInDatabase("PRAGMA max_page_count = 1")
    }
}
