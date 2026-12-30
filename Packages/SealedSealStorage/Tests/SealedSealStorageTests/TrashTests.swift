import Foundation
import SealedSealCore
import Synchronization
import Testing

@testable import SealedSealStorage

@Suite struct TrashTests {
    private static let day: TimeInterval = 86_400

    private let vault: TestVault
    private let clock = TestClock()

    init() async throws {
        vault = try TestVault()
        await (try vault.create()).close()
    }

    // MARK: Moving to the trash

    @Test func trashedItemIsHiddenAndReadable() async throws {
        let store = try open()
        let source = try vault.makeSource("a.jpg", length: 3000)
        let file = try await store.importFile(at: source)
        try await store.moveToTrash(file.id)
        await store.close()

        let reopened = try open()
        #expect(try await reopened.children(of: nil).isEmpty)
        let trash = try await reopened.trash()
        #expect(trash.map(\.id) == [file.id])
        #expect(trash.first?.trashedAt == clock.now)
        #expect(try await vault.storedPlaintext(#require(trash.first)) == Data(contentsOf: source))
    }

    @Test func trashingTwiceKeepsDate() async throws {
        let store = try open()
        let folder = try await store.createFolder(named: "A", in: nil)
        let inner = try await store.createFolder(named: "B", in: folder.id)
        try await store.moveToTrash(folder.id)
        let before = try vault.snapshot()

        clock.advance(by: 10 * Self.day)
        try await store.moveToTrash(folder.id)
        // Already in the trash with its folder.
        try await store.moveToTrash(inner.id)
        #expect(try await store.trash().map(\.trashedAt) == [clock.now - 10 * Self.day])
        #expect(try vault.snapshot() == before)
    }

    // MARK: Restoring

    @Test func restoreReturnsToOriginalFolder() async throws {
        let store = try open()
        let folder = try await store.createFolder(named: "A", in: nil)
        let file = try await store.importFile(at: vault.makeSource("a.jpg", length: 10), into: folder.id)
        try await store.moveToTrash(file.id)
        clock.advance(by: 5)
        let restored = try await store.restore(file.id)
        #expect(restored.parentID == folder.id)
        #expect(restored.trashedAt == nil)
        #expect(restored.modifiedAt == clock.now)
        await store.close()

        let reopened = try open()
        #expect(try await reopened.children(of: folder.id) == [restored])
        #expect(try await reopened.trash().isEmpty)
    }

    @Test func restoreFromTrashedOrRemovedFolderGoesToRoot() async throws {
        let store = try open()
        let folder = try await store.createFolder(named: "A", in: nil)
        let first = try await store.createFolder(named: "B", in: folder.id)
        let second = try await store.createFolder(named: "C", in: folder.id)
        try await store.moveToTrash(first.id)
        try await store.moveToTrash(folder.id)
        #expect(try await store.restore(first.id).parentID == nil)
        // Only its folder was moved to the trash.
        #expect(try await store.restore(second.id).parentID == nil)

        // Possible after concurrent changes on two devices.
        let orphan = CatalogEntry(
            id: FileID(), parentID: FileID(), name: "D", kind: .folder, layout: nil, createdAt: clock.now,
            modifiedAt: clock.now, trashedAt: clock.now)
        try await store.save([StoredEntry(recordName: VaultStore.newRecordName(), entry: orphan)]) { _ in }
        #expect(try await store.restore(orphan.id).parentID == nil)
        #expect(try await store.children(of: nil).map(\.name) == ["B", "C", "D"])
    }

    @Test func nothingIsKeptOfflineInTrash() async throws {
        let store = try open()
        let folder = try await store.createFolder(named: "A", in: nil)
        let file = try await store.importFile(at: vault.makeSource("a.jpg", length: 3000), into: folder.id)
        let nested = try await store.importFile(at: vault.makeSource("b.jpg", length: 3000), into: folder.id)
        try await store.setMode(.alwaysOffline, of: file.id)
        try await store.setMode(.alwaysOffline, of: folder.id)
        for id in [file.id, nested.id] { try await store.markUploaded(id) }
        try await store.setConfiguration(StorageConfiguration(cacheLimitBytes: 0, keepEverythingLocal: false))
        #expect(try await store.status(of: folder.id).state == .onDevice)

        try await store.moveToTrash(file.id)
        #expect(
            try await store.status(of: file.id)
                == ItemStatus(state: .inCloudOnly))
        #expect(try await store.status(of: nested.id).state == .onDevice)
        #expect(try await store.contentToDownload().isEmpty)
        _ = try await store.restore(file.id)
        #expect(try await store.status(of: file.id).isKept)
        #expect(try await store.contentToDownload() == [file.id])

        try await store.moveToTrash(folder.id)
        #expect(try await store.status(of: nested.id).state == .inCloudOnly)
        // An item in the trash is not kept by its folder, so it can be released.
        try await store.release(nested.id)
    }

    @Test func liveItemCannotBeRestored() async throws {
        let store = try open()
        let folder = try await store.createFolder(named: "A", in: nil)
        await #expect(throws: StorageError.itemNotFound) { try await store.restore(folder.id) }
        #expect(try await store.item(folder.id) == folder)
    }

    // MARK: Permanent deletion

    @Test func expiryIsExact() async throws {
        let store = try open()
        let file = try await store.importFile(at: vault.makeSource("a.jpg", length: 3000))
        try await store.moveToTrash(file.id)

        clock.advance(by: 30 * Self.day - 1)
        #expect(try await store.removeExpiredTrash() == 0)
        #expect(try await store.trash().count == 1)
        #expect(try vault.names(in: "chunks") == [file.id.hex])

        clock.advance(by: 1)
        #expect(try await store.removeExpiredTrash() == 1)
        #expect(try await store.trash().isEmpty)
        await #expect(throws: StorageError.itemNotFound) { try await store.item(file.id) }
        try expectNoContent()
    }

    @Test func futureDateDoesNotExpire() async throws {
        let store = try open()
        let folder = try await store.createFolder(named: "A", in: nil)
        try await store.moveToTrash(folder.id)
        clock.advance(by: -365 * Self.day)
        #expect(try await store.removeExpiredTrash() == 0)
        #expect(try await store.trash().map(\.id) == [folder.id])
    }

    @Test func folderGoesWithDescendants() async throws {
        let store = try open()
        let kept = try await store.importFile(at: vault.makeSource("kept.jpg", length: 10))
        let folder = try await makeFolderWithFiles(in: store)
        try addThumbnailsAndModes()
        clock.advance(by: 30 * Self.day)
        #expect(try await store.removeExpiredTrash() == 4)

        #expect(try await store.children(of: nil) == [kept])
        await #expect(throws: StorageError.itemNotFound) { try await store.item(folder.id) }
        let deletes = try vault.query(
            "SELECT kind, count(*) FROM outbox WHERE operation = 'delete' GROUP BY kind ORDER BY kind")
        #expect(
            deletes == [
                [.text("entry"), .int(4)]
            ])
        for table in ["contents", "chunks", "thumbnails", "modes"] {
            #expect(try vault.query("SELECT DISTINCT file_id FROM \(table)") == [[.text(kept.id.hex)]])
        }
        // The tombstones stay.
        #expect(try vault.query("SELECT count(*) FROM entries") == [[.int(5)]])
        #expect(try vault.names(in: "chunks") == [kept.id.hex])
    }

    @Test func expiredItemInsideExpiredFolderCountsOnce() async throws {
        let store = try open()
        let folder = try await store.createFolder(named: "A", in: nil)
        let inner = try await store.createFolder(named: "B", in: folder.id)
        try await store.moveToTrash(inner.id)
        try await store.moveToTrash(folder.id)
        clock.advance(by: 30 * Self.day)
        #expect(try await store.removeExpiredTrash() == 2)
    }

    @Test func itemInTrashCanBeDeletedAtOnce() async throws {
        let store = try open()
        let folder = try await makeFolderWithFiles(in: store)
        try await store.deletePermanently(folder.id)
        #expect(try await store.trash().isEmpty)
        try expectNoContent()
        await store.close()
        #expect(try await open().children(of: nil).isEmpty)
    }

    @Test func liveItemCannotBeDeletedPermanently() async throws {
        let store = try open()
        let file = try await store.importFile(at: vault.makeSource("a.jpg", length: 3000))
        let before = try vault.snapshot()
        await #expect(throws: StorageError.itemNotFound) { try await store.deletePermanently(file.id) }
        #expect(try await store.item(file.id) == file)
        #expect(try vault.snapshot() == before)
    }

    @Test func largeFolderIsDeleted() async throws {
        let store = try open()
        let folder = try await store.createFolder(named: "A", in: nil)
        let entries = (0..<5000).map { number in
            StoredEntry(
                recordName: VaultStore.newRecordName(),
                entry: CatalogEntry(
                    id: FileID(), parentID: folder.id, name: "\(number).jpg", kind: .photo,
                    layout: ChunkLayout(chunkSize: 1024, plaintextLength: 1), createdAt: clock.now,
                    modifiedAt: clock.now))
        }
        try await store.save(entries) { _ in }
        try await store.moveToTrash(folder.id)
        clock.advance(by: 30 * Self.day)
        #expect(try await store.removeExpiredTrash() == 5001)
        #expect(try await store.children(of: nil).isEmpty)
    }

    // MARK: Interruption

    @Test func crashDuringDeletionIsFinishedOnOpen() async throws {
        for operation in 1...100 {
            let store = try open()
            let folder = try await makeFolderWithFiles(in: store)
            await store.close()

            let counter = FaultyFileSystem()
            await (try open(fileSystem: counter)).close()
            let faulty = FaultyFileSystem(.crash(atOperation: counter.operationCount + operation))
            // Not closed, exactly as after a kill.
            try await open(fileSystem: faulty).deletePermanently(folder.id)
            let isInterrupted = faulty.operationCount >= counter.operationCount + operation
            #expect(try vault.names(in: "chunks").isEmpty == !isInterrupted)

            let reopened = try open()
            #expect(try await reopened.trash().isEmpty)
            await reopened.close()
            try expectNoContent()
            guard isInterrupted else {
                // The loop has really covered the removal of both files.
                #expect(operation == 3)
                return
            }
        }
        Issue.record("The deletion was always interrupted")
    }

    @Test func failedDeletionChangesNothing() async throws {
        let store = try open()
        let folder = try await makeFolderWithFiles(in: store)
        _ = try vault.query(
            """
            CREATE TRIGGER fail BEFORE INSERT ON outbox WHEN NEW.kind = 'entry' AND NEW.operation = 'delete'
            BEGIN SELECT RAISE(ABORT, 'test'); END
            """)
        let before = try vault.snapshot()
        await #expect(throws: StorageError.self) { try await store.deletePermanently(folder.id) }
        #expect(try vault.snapshot() == before)
        #expect(try await store.trash().map(\.id) == [folder.id])

        _ = try vault.query("DROP TRIGGER fail")
        try await store.deletePermanently(folder.id)
        try expectNoContent()
    }

    @Test func closedVaultRefusesTrash() async throws {
        let store = try open()
        let folder = try await store.createFolder(named: "A", in: nil)
        await store.close()
        await #expect(throws: StorageError.closed) { try await store.moveToTrash(folder.id) }
        await #expect(throws: StorageError.closed) { try await store.trash() }
        await #expect(throws: StorageError.closed) { try await store.restore(folder.id) }
        await #expect(throws: StorageError.closed) { try await store.deletePermanently(folder.id) }
        await #expect(throws: StorageError.closed) { try await store.removeExpiredTrash() }
    }
}

// MARK: - Helpers

extension TrashTests {
    private func open(fileSystem: any FileSystem = PosixFileSystem()) throws -> VaultStore {
        try VaultStore.open(
            at: vault.root, vaultKey: vault.vaultKey, configuration: TestVault.configuration,
            environment: StorageEnvironment(
                fileSystem: fileSystem, now: { [clock] in clock.now }, chunkSize: TestVault.chunkSize))
    }

    /// A folder in the trash with a folder with two files of 3 chunks.
    private func makeFolderWithFiles(in store: VaultStore) async throws -> CatalogEntry {
        let folder = try await store.createFolder(named: "A", in: nil)
        let inner = try await store.createFolder(named: "B", in: folder.id)
        for name in ["a.jpg", "b.pdf"] {
            _ = try await store.importFile(at: vault.makeSource(name, length: 3000), into: inner.id)
        }
        try await store.moveToTrash(folder.id)
        return folder
    }

    /// For every file; the sources are noise, of which the import makes no thumbnails.
    private func addThumbnailsAndModes() throws {
        _ = try vault.query("INSERT INTO thumbnails SELECT file_id, x'00' FROM contents")
        _ = try vault.query("INSERT INTO modes SELECT file_id, 1 FROM contents")
    }

    private func expectNoContent(sourceLocation: SourceLocation = #_sourceLocation) throws {
        #expect(
            try vault.query("SELECT 1 FROM entries WHERE record_name NOT IN (SELECT key FROM outbox)").isEmpty,
            sourceLocation: sourceLocation)
        #expect(
            try vault.query("SELECT 1 FROM outbox WHERE operation = 'save'").isEmpty, sourceLocation: sourceLocation)
        for table in ["contents", "chunks", "thumbnails"] {
            #expect(try vault.query("SELECT * FROM \(table)").isEmpty, sourceLocation: sourceLocation)
        }
        #expect(try vault.names(in: "chunks").isEmpty, sourceLocation: sourceLocation)
    }
}

final class TestClock: Sendable {
    private let time = Mutex(Date(timeIntervalSince1970: 1_800_000_000))

    var now: Date { time.withLock { $0 } }

    func advance(by seconds: TimeInterval) { time.withLock { $0 += seconds } }
}
