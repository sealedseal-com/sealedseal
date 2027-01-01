import Foundation
import SealedSealCore
import Testing

@testable import SealedSealStorage

/// Records that arrive without their folder, and one that cannot be stored.
@Suite struct WaitingForFolderTests {
    private let vault: TestVault
    private let cloud = StubCloud()
    private let mac: Device
    private let phone: Device

    init() async throws {
        vault = try TestVault()
        await (try vault.create()).close()
        mac = try Device(vault, root: vault.root)
        phone = try Device(vault, root: vault.root.deletingLastPathComponent().appending(path: "Second"))
        try await phone.sync.bindAccount("account")
    }

    /// A folder with an item, of which only the item has arrived on the phone.
    private func sendItemWithoutFolder() async throws -> (folder: CatalogEntry, item: CatalogEntry) {
        let folder = try await mac.store.createFolder(named: "folder", in: nil)
        let item = try await mac.store.createFolder(named: "item", in: folder.id)
        try await cloud.sync(mac)
        try await cloud.fetch(phone)
        let name = try #require(try await mac.store.catalog()[folder.id]).recordName
        _ = try phone.rows("CREATE TABLE held AS SELECT * FROM inbox WHERE record_name = '\(name)'")
        _ = try phone.rows("DELETE FROM inbox WHERE record_name = '\(name)'")
        _ = try await phone.store.applyInbox()
        return (folder, item)
    }

    private func roots(_ store: VaultStore) async throws -> [String] { try await store.children(of: nil).map(\.name) }

    @Test func itemWaitsForItsFolder() async throws {
        let (folder, item) = try await sendItemWithoutFolder()
        #expect(try await roots(phone.store).isEmpty)
        #expect(await phone.store.waitingForFolderCount == 1)
        #expect(try await phone.store.item(item.id).name == "item")
        // Also after the vault is opened again.
        await phone.store.close()
        let reopened = try Device(vault, root: phone.root, clock: phone.clock)
        #expect(try await roots(reopened.store).isEmpty)
        #expect(await reopened.store.waitingForFolderCount == 1)

        _ = try phone.rows("INSERT INTO inbox SELECT * FROM held")
        let changes = try await reopened.store.applyInbox()
        #expect(changes.added == [folder.id])
        // It has moved on the screen.
        #expect(changes.changed == [item.id])
        #expect(try await roots(reopened.store) == ["folder"])
        #expect(try await reopened.store.children(of: folder.id).map(\.name) == ["item"])
        #expect(await reopened.store.waitingForFolderCount == 0)
        #expect(try phone.rows("SELECT 1 FROM meta WHERE key = 'waiting_for_folder'").isEmpty)
    }

    /// Nothing may stay invisible for good.
    @Test func itemAppearsWhenFolderNeverArrives() async throws {
        let item = try await sendItemWithoutFolder().item
        phone.clock.advance(by: VaultStore.folderPatience - 1)
        #expect(try await phone.store.applyInbox().isEmpty)
        #expect(try await roots(phone.store).isEmpty)
        phone.clock.advance(by: 1)
        #expect(try await phone.store.applyInbox().changed == [item.id])
        #expect(try await roots(phone.store) == ["item"])
        #expect(await phone.store.waitingForFolderCount == 0)
        // And stays there.
        phone.clock.advance(by: 1)
        #expect(try await phone.store.applyInbox().isEmpty)
        #expect(try await roots(phone.store) == ["item"])
    }

    /// The item was added into the folder before its device learned about the deletion, so it belongs to the root.
    @Test(arguments: [false, true]) func nobodyWaitsForDeletedFolder(isReopened: Bool) async throws {
        let folder = try await mac.store.createFolder(named: "folder", in: nil)
        try await cloud.sync(mac)
        // The phone never sees the folder, only what is left of it.
        try await cloud.delete(folder.id, by: mac, vault)
        try await cloud.sync(phone)
        var store = phone.store
        if isReopened {
            await store.close()
            store = try Device(vault, root: phone.root, clock: phone.clock).store
        }
        let item = CatalogEntry(
            id: FileID(), parentID: folder.id, name: "item", kind: .folder, layout: nil, createdAt: phone.clock.now,
            modifiedAt: phone.clock.now)
        let name = VaultStore.newRecordName()
        let sealed = try CatalogCipher(vaultKey: vault.vaultKey).seal(item, recordName: name)
        try await phone.sync.receive(
            ReceivedPage(
                changes: .catalog(
                    entries: [ReceivedEntry(name: name, sealed: sealed, content: 1, systemFields: Data([1]))],
                    header: nil), token: Data([1])))
        _ = try await store.applyInbox()
        #expect(try await roots(store) == ["item"])
        #expect(await store.waitingForFolderCount == 0)
    }

    /// One of 700 records, over the size of a batch.
    @Test func refusedRecordHoldsOnlyItself() async throws {
        var ids: [FileID] = []
        for number in 0..<700 { ids.append(try await mac.store.createFolder(named: "\(number)", in: nil).id) }
        for _ in 0..<8 { try await cloud.sync(mac) }
        try await cloud.fetch(phone, fromStart: true)
        #expect(try phone.rows("SELECT COUNT(*) FROM inbox") == [[.int(700)]])
        let name = try #require(try await mac.store.catalog()[ids[321]]).recordName
        _ = try phone.rows(
            """
            CREATE TRIGGER refuse BEFORE INSERT ON entries WHEN NEW.record_name = '\(name)'
            BEGIN SELECT RAISE(ABORT, 'refused'); END
            """)
        #expect(try await phone.store.applyInbox().added == Set(ids).subtracting([ids[321]]))
        #expect(await phone.store.unreadableEntryCount == 1)
        #expect(try phone.rows("SELECT record_name FROM inbox") == [[.text(name)]])

        _ = try phone.rows("DROP TRIGGER refuse")
        #expect(try await phone.store.applyInbox().added == [ids[321]])
        #expect(await phone.store.unreadableEntryCount == 0)
    }
}
