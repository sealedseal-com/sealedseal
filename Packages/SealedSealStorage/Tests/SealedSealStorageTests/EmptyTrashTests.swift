import Foundation
import SealedSealCore
import Testing

@testable import SealedSealStorage

/// Deleting what was in the trash at one moment.
@Suite struct EmptyTrashTests {
    private let vault: TestVault
    private let clock = TestClock()
    private let store: VaultStore

    init() async throws {
        vault = try TestVault()
        await (try vault.create()).close()
        store = try VaultStore.open(
            at: vault.root, vaultKey: vault.vaultKey, configuration: TestVault.configuration,
            environment: StorageEnvironment(now: { [clock] in clock.now }, chunkSize: TestVault.chunkSize))
    }

    /// Changes that are not in the same moment.
    private func trash(_ ids: FileID...) async throws {
        for id in ids {
            clock.advance(by: 1)
            try await store.moveToTrash(id)
        }
    }

    private func folder(_ name: String, in parent: FileID? = nil) async throws -> FileID {
        try await store.createFolder(named: name, in: parent).id
    }

    private func file(_ name: String, in parent: FileID? = nil) async throws -> FileID {
        try await store.importFile(at: vault.makeSource(name, length: 3000), into: parent).id
    }

    private func empty(_ contents: TrashContents) async throws {
        try await store.deletePermanently(contents.items, of: contents)
    }

    @Test func emptyTrashHasNothing() async throws {
        let kept = try await file("a.jpg")
        let before = try vault.snapshot()
        let contents = try await store.trashContents()
        #expect(contents.items.isEmpty && contents.size == 0)
        try await empty(contents)
        #expect(try await store.children(of: nil).map(\.id) == [kept])
        #expect(try vault.snapshot() == before)
    }

    /// An item moved to the trash before its folder is listed too, and counts once.
    @Test(arguments: [false, true]) func nestedFoldersGoWithTheirContent(isReversed: Bool) async throws {
        let outer = try await folder("A")
        let inner = try await folder("B", in: outer)
        _ = try await file("a.jpg", in: inner)
        let own = try await file("b.jpg", in: inner)
        let single = try await file("c.jpg")
        let kept = try await file("d.jpg")
        try await trash(own, single, outer)

        let contents = try await store.trashContents()
        #expect(contents.items == [outer, single, own])
        #expect(contents.size == 9000)
        try await store.deletePermanently(isReversed ? contents.items.reversed() : contents.items, of: contents)
        #expect(try await store.trash().isEmpty)
        #expect(try await store.children(of: nil).map(\.id) == [kept])
        #expect(try vault.names(in: "chunks") == [kept.hex])
        #expect(try vault.query("SELECT 1 FROM outbox WHERE kind = 'entry' AND operation = 'delete'").count == 5)
    }

    @Test func laterItemsStay() async throws {
        let (early, late) = (try await file("a.jpg"), try await file("b.jpg"))
        let (restored, returned) = (try await file("c.jpg"), try await file("d.jpg"))
        try await trash(early, restored, returned)
        let contents = try await store.trashContents()
        try await trash(late)
        for id in [restored, returned] { _ = try await store.restore(id) }
        try await trash(returned)

        try await empty(contents)
        #expect(try await store.trash().map(\.id) == [returned, late])
        #expect(try await store.children(of: nil).map(\.id) == [restored])
        #expect(Set(try vault.names(in: "chunks")) == Set([late, restored, returned].map(\.hex)))
    }

    /// As when another device adds a file to the folder, or restores one from it, before it knows about the trash.
    @Test func newContentOfFolderLeavesIt() async throws {
        let outer = try await folder("A")
        let old = try await file("old.jpg", in: outer)
        let restored = try await file("restored.jpg", in: outer)
        try await trash(restored, outer)
        let contents = try await store.trashContents()

        func put(_ entry: CatalogEntry) async throws {
            try await store.save([StoredEntry(recordName: VaultStore.newRecordName(), entry: entry)]) { _ in }
        }
        let newFolder = CatalogEntry(
            id: FileID(), parentID: outer, name: "new", kind: .folder, layout: nil, createdAt: clock.now,
            modifiedAt: clock.now)
        try await put(newFolder)
        let inside = CatalogEntry(
            id: FileID(), parentID: newFolder.id, name: "new.jpg", kind: .photo,
            layout: ChunkLayout(chunkSize: 1024, plaintextLength: 1), createdAt: clock.now, modifiedAt: clock.now)
        try await put(inside)
        _ = try await store.restore(restored)

        try await empty(contents)
        #expect(Set(try await store.children(of: nil).map(\.id)) == [newFolder.id, restored])
        #expect(try await store.children(of: newFolder.id).map(\.id) == [inside.id])
        await #expect(throws: StorageError.itemNotFound) { try await store.item(old) }
        #expect(try await store.trash().isEmpty)
    }

    @Test func failureDeletesNothingOfBatch() async throws {
        try await trash(try await file("a.jpg"), try await file("b.jpg"))
        let contents = try await store.trashContents()
        _ = try vault.query(
            """
            CREATE TRIGGER fail BEFORE INSERT ON outbox WHEN NEW.kind = 'entry' AND NEW.operation = 'delete'
                AND (SELECT COUNT(*) FROM outbox WHERE operation = 'delete') = 1
            BEGIN SELECT RAISE(ABORT, 'test'); END
            """)
        let before = try vault.snapshot()
        await #expect(throws: StorageError.self) { try await empty(contents) }
        #expect(try vault.snapshot() == before)
        #expect(try await store.trash().count == 2)
    }

    @Test func closedVaultRefuses() async throws {
        try await trash(try await folder("A"))
        let contents = try await store.trashContents()
        await store.close()
        await #expect(throws: StorageError.closed) { try await store.trashContents() }
        await #expect(throws: StorageError.closed) { try await empty(contents) }
        await #expect(throws: StorageError.closed) { try await store.deletePermanently([], of: contents) }
    }
}
