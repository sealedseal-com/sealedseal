import Foundation
import SealedSealCore
import Synchronization
import Testing

@testable import SealedSealStorage

@Suite struct VaultStoreTests {
    private static let configuration = StorageConfiguration(cacheLimitBytes: 1_000_000, keepEverythingLocal: false)
    private static let start = Date(timeIntervalSince1970: 1_800_000_000)

    private let directory: TemporaryDirectory
    private let root: URL
    private let clock = Clock(start)
    private let header: VaultHeader
    private let vaultKey: VaultKey

    init() throws {
        directory = try TemporaryDirectory()
        root = directory.url.appending(path: "Library/Vault")
        (header, vaultKey) = try Self.makeHeader()
    }

    // MARK: Create, open, close

    @Test func foldersSurviveReopening() async throws {
        let store = try create()
        let contracts = try await store.createFolder(named: "Smlouvy", in: nil)
        clock.advance(by: 5)
        let year = try await store.createFolder(named: " 2025 ", in: contracts.id)
        await store.close()

        let reopened = try open()
        #expect(try await reopened.children(of: nil) == [contracts])
        #expect(try await reopened.children(of: contracts.id) == [year])
        #expect(try await reopened.path(to: year.id) == [contracts])
        #expect(try await reopened.item(year.id) == year)
        #expect(await reopened.unreadableEntryCount == 0)
        #expect(year.name == "2025")
        #expect(year.createdAt == Self.start + 5)
        #expect(year.modifiedAt == Self.start + 5)
    }

    @Test func manyEntriesSurviveReopening() async throws {
        let store = try create()
        let entries = (0..<5000).map { number in
            StoredEntry(
                recordName: UUID().uuidString.lowercased(),
                entry: CatalogEntry(
                    id: FileID(), parentID: nil, name: "Folder \(number)", kind: .folder, layout: nil,
                    createdAt: Self.start, modifiedAt: Self.start))
        }
        try await store.save(entries) { _ in }
        await store.close()
        #expect(try await open().children(of: nil).map(\.name) == entries.map(\.entry.name))
    }

    @Test func headerIsAvailableBeforeUnlock() async throws {
        #expect(try VaultStore.storedHeader(at: root) == nil)
        #expect(try VaultStore.storedHeader(at: directory.url) == nil)
        #expect(try directory.names().isEmpty)

        let store = try create()
        #expect(try VaultStore.storedHeader(at: root) == header)
        await store.close()
        #expect(try VaultStore.storedHeader(at: root) == header)
    }

    @Test func headerCanBeReplacedOnlyWithinTheVault() async throws {
        let store = try create()
        let changed = try header.replacingRecoveryKey(vaultKey: vaultKey).header
        try await store.replaceHeader(changed)
        #expect(try VaultStore.storedHeader(at: root) == changed)

        let foreign = try Self.makeHeader().header
        await #expect(throws: StorageError.wrongVaultKey) { try await store.replaceHeader(foreign) }
        #expect(try VaultStore.storedHeader(at: root) == changed)
    }

    @Test func damagedHeaderIsReportedAndCanBeReplaced() async throws {
        let store = try create()
        try execute("UPDATE meta SET value = ?", [.blob(Data("{}".utf8))])
        #expect(throws: CoreError.corruptedHeader) { try VaultStore.storedHeader(at: root) }
        try await store.replaceHeader(header)
        #expect(try VaultStore.storedHeader(at: root) == header)
    }

    @Test func createRefusesExistingVault() async throws {
        let store = try create()
        let folder = try await store.createFolder(named: "Smlouvy", in: nil)
        await store.close()

        let other = try Self.makeHeader()
        #expect(throws: StorageError.vaultAlreadyExists) {
            try VaultStore.create(
                at: root, header: other.header, vaultKey: other.vaultKey, configuration: Self.configuration)
        }
        #expect(try VaultStore.storedHeader(at: root) == header)
        #expect(try await open().children(of: nil) == [folder])
    }

    @Test func createFinishesInterruptedCreation() async throws {
        // Killed between creating the database and storing the header.
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data().write(to: root.appending(path: "catalog.sqlite"))
        #expect(try VaultStore.storedHeader(at: root) == nil)
        #expect(throws: StorageError.vaultNotFound) { try open() }

        await (try create()).close()
        #expect(try VaultStore.storedHeader(at: root) == header)
    }

    @Test func openRequiresVault() throws {
        #expect(throws: StorageError.vaultNotFound) { try open() }
        #expect(throws: StorageError.vaultNotFound) {
            try VaultStore.open(at: directory.url, vaultKey: vaultKey, configuration: Self.configuration)
        }
        #expect(try directory.names().isEmpty)
    }

    @Test func newerVaultIsNotTouched() async throws {
        await (try create()).close()
        try execute("PRAGMA user_version = \(Schema.version + 1)")
        #expect(throws: StorageError.newerDatabase(version: Schema.version + 1)) {
            try VaultStore.storedHeader(at: root)
        }
        #expect(throws: StorageError.newerDatabase(version: Schema.version + 1)) { try open() }
        #expect(throws: StorageError.newerDatabase(version: Schema.version + 1)) { try create() }
    }

    @Test func wrongKeyIsReported() async throws {
        let store = try create()
        _ = try await store.createFolder(named: "Smlouvy", in: nil)
        await store.close()
        #expect(throws: StorageError.wrongVaultKey) {
            try VaultStore.open(at: root, vaultKey: VaultKey(), configuration: Self.configuration)
        }
        #expect(try await open().children(of: nil).count == 1)
    }

    @Test func wrongKeyIsReportedDespiteUnsupportedEntry() async throws {
        let store = try create()
        for name in ["a", "b"] { _ = try await store.createFolder(named: name, in: nil) }
        await store.close()
        let newer = Data([2]) + Data(count: 100)
        try execute("INSERT INTO entries (record_name, sealed) VALUES (?, ?)", [.text("newer"), .blob(newer)])

        #expect(throws: StorageError.wrongVaultKey) {
            try VaultStore.open(at: root, vaultKey: VaultKey(), configuration: Self.configuration)
        }
        #expect(try await open().children(of: nil).count == 2)
    }

    @Test func damagedEntryDoesNotBlockVault() async throws {
        let store = try create()
        for name in ["a", "b", "c"] { _ = try await store.createFolder(named: name, in: nil) }
        await store.close()

        let rows = try query("SELECT record_name, sealed FROM entries ORDER BY record_name")
        try #require(rows.count == 3)
        for (row, position) in [(rows[0], 20), (rows[1], 0)] {
            guard case .blob(var sealed) = row[1] else { throw TestError() }
            // Position 0 is the version: 1 becomes 2. The other one is inside the ciphertext.
            sealed[position] = position == 0 ? 2 : sealed[position] ^ 1
            try execute("UPDATE entries SET sealed = ? WHERE record_name = ?", [.blob(sealed), row[0]])
        }
        let damaged = try query("SELECT * FROM entries ORDER BY record_name")

        let reopened = try open()
        #expect(try await reopened.children(of: nil).count == 1)
        #expect(await reopened.unreadableEntryCount == 2)
        await reopened.close()
        #expect(try query("SELECT * FROM entries ORDER BY record_name") == damaged)
    }

    @Test func openRemovesLeftoversAndKeepsContent() async throws {
        await (try create()).close()
        let (known, unknown) = (FileID(), FileID())
        for path in ["chunks/\(known.hex)", "chunks/\(unknown.hex)", "staging/leftover"] {
            let url = root.appending(path: path)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try Data([1]).write(to: url.appending(path: "0"))
            try Data([1]).write(to: url.appending(path: "1"))
        }
        try execute(
            "INSERT INTO contents (file_id, chunk_count, uploaded, last_use) VALUES (?, 2, 0, 1)",
            [.text(known.hex)])
        try execute("INSERT INTO chunks (file_id, idx, size) VALUES (?, 0, 1)", [.text(known.hex)])

        await (try open()).close()
        let fileSystem = PosixFileSystem()
        #expect(try fileSystem.names(in: root.appending(path: "chunks")) == [known.hex])
        #expect(try fileSystem.names(in: root.appending(path: "chunks/\(known.hex)")) == ["0"])
        #expect(try fileSystem.names(in: root.appending(path: "staging")).isEmpty)
    }

    @Test func nothingReadableOnDisk() async throws {
        let name = "Nájemní smlouva"
        let store = try create()
        let folder = try await store.createFolder(named: name, in: nil)
        _ = try await store.rename(folder.id, to: name + " 2")

        var secrets = [Data(name.utf8), Data(name.decomposedStringWithCanonicalMapping.utf8), vaultKey.rawBytes]
        secrets += [String.Encoding.utf16LittleEndian, .utf16BigEndian].compactMap { name.data(using: $0) }
        secrets.append(Data(vaultKey.rawBytes.base64EncodedString().utf8))
        try #require(secrets.count == 6)
        // While the vault is open, there is also the write-ahead log.
        try expectNoFile(contains: secrets)
        await store.close()
        try expectNoFile(contains: secrets)
    }

    @Test func vaultIsExcludedFromBackup() throws {
        _ = try create()
        let values = try URL(filePath: root.path).resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(values.isExcludedFromBackup == true)
    }

    @Test func closedStoreRefusesWork() async throws {
        let store = try create()
        let folder = try await store.createFolder(named: "a", in: nil)
        await store.close()
        await store.close()

        await #expect(throws: StorageError.closed) { try await store.children(of: nil) }
        await #expect(throws: StorageError.closed) { try await store.item(folder.id) }
        await #expect(throws: StorageError.closed) { try await store.path(to: folder.id) }
        await #expect(throws: StorageError.closed) { try await store.createFolder(named: "b", in: nil) }
        await #expect(throws: StorageError.closed) { try await store.rename(folder.id, to: "b") }
        await #expect(throws: StorageError.closed) { try await store.move(folder.id, into: nil) }
        await #expect(throws: StorageError.closed) { try await store.replaceHeader(header) }
        await #expect(throws: StorageError.closed) { try await store.save([]) { _ in } }
        #expect(throws: StorageError.closed) { try store.session.check() }
    }

    // MARK: Changes

    @Test func everyChangeIsQueuedOnce() async throws {
        let store = try create()
        let target = try await store.createFolder(named: "target", in: nil)
        try execute("DELETE FROM outbox")

        let folder = try await store.createFolder(named: "a", in: nil)
        var sequences = [try onlyQueuedSequence()]
        _ = try await store.rename(folder.id, to: "b")
        sequences.append(try onlyQueuedSequence())
        _ = try await store.move(folder.id, into: target.id)
        sequences.append(try onlyQueuedSequence())
        #expect(sequences == sequences.sorted() && Set(sequences).count == 3)
        #expect(try query("SELECT count(*) FROM entries") == [[.int(2)]])

        // Nothing changed, so there is nothing to send and `modifiedAt` must not win over another device.
        clock.advance(by: 60)
        let same = try await store.rename(folder.id, to: "b")
        #expect(try await store.move(folder.id, into: target.id) == same)
        #expect(same.modifiedAt == Self.start)
        #expect(try onlyQueuedSequence() == sequences.last)
    }

    @Test func failedSaveKeepsMemoryAndDiskInSync() async throws {
        let store = try create()
        let folder = try await store.createFolder(named: "a", in: nil)
        let queued = try query("SELECT * FROM outbox")
        var stored = try #require(try await store.catalog()[folder.id])
        stored.entry.name = "b"
        let changed = stored
        await #expect(throws: TestError.self) {
            try await store.save([changed]) { database in
                try database.run("INSERT INTO pins VALUES ('x')")
                throw TestError()
            }
        }
        #expect(try await store.children(of: nil) == [folder])
        #expect(try query("SELECT * FROM outbox") == queued)
        #expect(try query("SELECT * FROM pins").isEmpty)
        await store.close()
        #expect(try await open().children(of: nil) == [folder])
    }

    @Test func changeMovesModifiedAt() async throws {
        let store = try create()
        let folder = try await store.createFolder(named: "a", in: nil)
        let target = try await store.createFolder(named: "target", in: nil)
        clock.advance(by: 60)
        let renamed = try await store.rename(folder.id, to: "b")
        #expect(renamed.modifiedAt == Self.start + 60)
        #expect(renamed.createdAt == Self.start)
        clock.advance(by: 60)
        let moved = try await store.move(folder.id, into: target.id)
        #expect(moved.modifiedAt == Self.start + 120)
        #expect(moved.createdAt == Self.start)
        #expect(try await store.item(folder.id) == moved)
        #expect(try await store.children(of: target.id) == [moved])
    }

    @Test func folderNamesFollowTheRules() async throws {
        let store = try create()
        _ = try await store.createFolder(named: "2025", in: nil)
        let second = try await store.createFolder(named: "2025", in: nil)
        #expect(second.name == "2025 2")
        // The user chose the name, so renaming allows a duplicate.
        #expect(try await store.rename(second.id, to: "2025").name == "2025")
        await #expect(throws: StorageError.invalidName) { try await store.createFolder(named: "a/b", in: nil) }
        await #expect(throws: StorageError.invalidName) { try await store.rename(second.id, to: " ") }
    }

    @Test func unusableTargetsAreRefused() async throws {
        let store = try create()
        let folder = try await store.createFolder(named: "a", in: nil)
        let inner = try await store.createFolder(named: "b", in: folder.id)
        let file = CatalogEntry(
            id: FileID(), parentID: nil, name: "x.pdf", kind: .pdf, layout: ChunkLayout(plaintextLength: 1),
            createdAt: Self.start, modifiedAt: Self.start)
        var trashed = try await store.createFolder(named: "trashed", in: nil)
        trashed.trashedAt = Self.start
        let trashedRecord = try #require(try await store.catalog()[trashed.id]).recordName
        try await store.save([
            StoredEntry(recordName: UUID().uuidString.lowercased(), entry: file),
            StoredEntry(recordName: trashedRecord, entry: trashed),
        ]) { _ in }

        await #expect(throws: StorageError.itemNotFound) { try await store.item(FileID()) }
        await #expect(throws: StorageError.itemNotFound) { try await store.path(to: FileID()) }
        await #expect(throws: StorageError.itemNotFound) { try await store.children(of: FileID()) }
        await #expect(throws: StorageError.notAFolder) { try await store.children(of: file.id) }
        await #expect(throws: StorageError.itemNotFound) { try await store.createFolder(named: "c", in: FileID()) }
        await #expect(throws: StorageError.itemNotFound) { try await store.createFolder(named: "c", in: trashed.id) }
        await #expect(throws: StorageError.notAFolder) { try await store.createFolder(named: "c", in: file.id) }
        await #expect(throws: StorageError.wouldCreateCycle) { try await store.move(folder.id, into: inner.id) }
        await #expect(throws: StorageError.notAFolder) { try await store.move(folder.id, into: file.id) }
        // Renaming keeps the kind.
        #expect(try await store.rename(file.id, to: "x.txt").kind == .pdf)
    }
}

// MARK: - Helpers

extension VaultStoreTests {
    private static func makeHeader() throws -> (header: VaultHeader, vaultKey: VaultKey) {
        // Weak parameters, only to keep the tests quick.
        let kdf = KDFParameters(salt: KDFParameters.standard().salt, opsLimit: 1, memLimitBytes: 8 * 1024 * 1024)
        let vault = try VaultHeader.create(password: "password", kdf: kdf)
        return (vault.header, vault.vaultKey)
    }

    private func create() throws -> VaultStore {
        try VaultStore.create(
            at: root, header: header, vaultKey: vaultKey, configuration: Self.configuration,
            environment: StorageEnvironment(now: { [clock] in clock.now }, chunkSize: 1024))
    }

    private func open() throws -> VaultStore {
        try VaultStore.open(
            at: root, vaultKey: vaultKey, configuration: Self.configuration,
            environment: StorageEnvironment(now: { [clock] in clock.now }, chunkSize: 1024))
    }

    /// Through a second connection, so also what an open vault has really stored.
    private func query(_ sql: String, _ values: [SQLValue] = []) throws -> [[SQLValue]] {
        let database = try Database(url: root.appending(path: "catalog.sqlite"), create: false)
        defer { database.close() }
        return try database.rows(sql, values)
    }

    private func execute(_ sql: String, _ values: [SQLValue] = []) throws {
        _ = try query(sql, values)
    }

    private func onlyQueuedSequence() throws -> Int64 {
        let rows = try query("SELECT sequence, kind, operation, key FROM outbox")
        guard rows.count == 1, case .int(let sequence) = rows[0][0] else { throw TestError() }
        #expect(Array(rows[0][1...2]) == [.text("entry"), .text("save")])
        #expect(try query("SELECT count(*) FROM entries WHERE record_name = ?", [rows[0][3]]) == [[.int(1)]])
        return sequence
    }

    private func expectNoFile(contains secrets: [Data]) throws {
        let enumerator = try #require(FileManager.default.enumerator(atPath: root.path))
        var fileCount = 0
        for case let path as String in enumerator
        where enumerator.fileAttributes?[.type] as? FileAttributeType == .typeRegular {
            let content = try Data(contentsOf: root.appending(path: path))
            fileCount += 1
            for secret in secrets { #expect(content.range(of: secret) == nil) }
        }
        #expect(fileCount > 0)
    }
}

extension TemporaryDirectory {
    fileprivate func names() throws -> [String] { try PosixFileSystem().names(in: url) }
}

/// Time controlled by the test.
private final class Clock: Sendable {
    private let time: Mutex<Date>

    init(_ start: Date) { time = Mutex(start) }

    var now: Date { time.withLock { $0 } }

    func advance(by seconds: TimeInterval) { time.withLock { $0 += seconds } }
}
