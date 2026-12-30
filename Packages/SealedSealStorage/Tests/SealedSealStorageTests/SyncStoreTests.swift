import Foundation
import SealedSealCore
import Testing

@testable import SealedSealStorage

@Suite struct SyncStoreTests {
    private let vault: TestVault
    private let store: VaultStore
    private let sync: SyncStore

    init() throws {
        vault = try TestVault()
        store = try vault.create()
        sync = try SyncStore(root: vault.root)
    }

    private static func entry(_ name: String, _ sealed: Data = Data([1]), content: Int = 1) -> ReceivedEntry {
        ReceivedEntry(name: name, sealed: sealed, content: content, systemFields: Data("fields-\(name)".utf8))
    }

    private static func page(
        _ entries: [ReceivedEntry], header: VaultHeader? = nil, token: String = "token"
    ) -> ReceivedPage {
        ReceivedPage(changes: .catalog(entries: entries, header: header), token: Data(token.utf8))
    }

    private func next(limit: Int = 200, maxBytes: Int = 1_000_000) async throws -> [OutgoingRecord] {
        try await sync.nextEntries(limit: limit, maxBytes: maxBytes)
    }

    private func recordName(of entry: CatalogEntry) async throws -> String {
        try #require(try await store.catalog()[entry.id]).recordName
    }

    /// Sends everything queued as the engine will, with complete content.
    private func confirmAll() async throws {
        for var record in try await next() {
            record.content = 1
            try await sync.confirm(record, systemFields: Data("fields".utf8))
        }
    }

    // MARK: Account and zones

    @Test func requiresVault() throws {
        #expect(throws: StorageError.vaultNotFound) { try SyncStore(root: vault.root.appending(path: "missing")) }
    }

    @Test func accountAndZonesSurviveReopening() async throws {
        #expect(try await sync.account() == nil)
        #expect(try await sync.zoneIDs().isEmpty)
        try await sync.bindAccount("_account")
        let ids = [CloudZone.catalog: Data([1]), .thumbnails: Data([2]), .chunks: Data([3])]
        try await sync.storeZoneIDs(ids)
        // Works also while the vault is locked.
        await store.close()

        let reopened = try SyncStore(root: vault.root)
        #expect(try await reopened.account() == "_account")
        #expect(try await reopened.zoneIDs() == ids)
        #expect(try await reopened.token(of: .catalog) == nil)
    }

    // MARK: Receiving

    @Test func pageAndTokenAreStoredTogether() async throws {
        try await sync.receive(Self.page([Self.entry("a")], token: "first"))
        try await sync.fillDisk()
        let large = Self.entry("c", Data(count: 1_000_000))
        await #expect(throws: StorageError.diskFull) {
            try await sync.receive(Self.page([Self.entry("b"), large], token: "second"))
        }
        #expect(try await sync.token(of: .catalog) == Data("first".utf8))
        #expect(try vault.query("SELECT record_name FROM inbox") == [[.text("a")]])
    }

    @Test func newerRecordReplacesWaitingOne() async throws {
        try await sync.receive(Self.page([Self.entry("a", content: 0)], token: "first"))
        try await sync.receive(Self.page([Self.entry("a", Data([2]))], token: "second"))
        #expect(
            try vault.query("SELECT * FROM inbox")
                == [[.text("a"), .blob(Data("fields-a".utf8)), .blob(Data([2])), .int(1)]])
        #expect(try await sync.token(of: .catalog) == Data("second".utf8))
    }

    /// Otherwise the echo of a save would hold back the entry until the unlock.
    @Test func confirmedVersionDoesNotWaitInInbox() async throws {
        let folder = try await store.createFolder(named: "a", in: nil)
        var sent = try #require(try await next().first)
        sent.content = 1
        try await sync.confirm(sent, systemFields: Data([7]))
        _ = try await store.rename(folder.id, to: "b")

        var echo = Self.entry(sent.name, sent.sealed)
        try await sync.receive(Self.page([echo]))
        #expect(try vault.query("SELECT * FROM inbox").isEmpty)
        #expect(try await next().map(\.systemFields) == [echo.systemFields])
        // With another state of the content it says something new.
        echo.content = 0
        try await sync.receive(Self.page([echo]))
        #expect(try await next().isEmpty)
    }

    @Test func thumbnailsGoToTheirTable() async throws {
        let id = FileID()
        for byte: UInt8 in [1, 2] {
            try await sync.receive(ReceivedPage(changes: .thumbnails([id: Data([byte])]), token: Data([byte])))
        }
        #expect(try vault.query("SELECT * FROM thumbnails") == [[.text(id.hex), .blob(Data([2]))]])
        #expect(try await sync.token(of: .thumbnails) == Data([2]))
        #expect(try await sync.token(of: .catalog) == nil)
    }

    @Test func headerOfThisVaultIsStored() async throws {
        let header = try #require(try VaultStore.storedHeader(at: vault.root))
        let changed = try header.replacingRecoveryKey(vaultKey: vault.vaultKey).header
        try await sync.receive(Self.page([], header: changed))
        #expect(try VaultStore.storedHeader(at: vault.root) == changed)
    }

    @Test func headerOfAnotherVaultIsRefused() async throws {
        let header = try VaultStore.storedHeader(at: vault.root)
        let other = try TestVault()
        let otherStore = try other.create()
        let foreign = try VaultStore.storedHeader(at: other.root)
        await otherStore.close()
        await #expect(throws: StorageError.wrongVaultKey) {
            try await sync.receive(Self.page([Self.entry("a")], header: foreign))
        }
        #expect(try VaultStore.storedHeader(at: vault.root) == header)
        #expect(try vault.query("SELECT * FROM inbox").isEmpty)
        #expect(try await sync.token(of: .catalog) == nil)
    }

    // MARK: Sending

    @Test func entriesAreReturnedWithinLimits() async throws {
        var names: [String] = []
        for name in ["a", "b", "c"] {
            names.append(try await recordName(of: try await store.createFolder(named: name, in: nil)))
        }
        let all = try await next()
        #expect(Set(all.map(\.name)) == Set(names) && all.count == 3)
        // Whether it is a file or a folder is sealed.
        #expect(all.allSatisfy { $0.content == nil && $0.systemFields == nil })
        #expect(try await next(limit: 2).map(\.name) == all.prefix(2).map(\.name))
        let size = all[0].sealed.count
        #expect(try await next(maxBytes: size + all[1].sealed.count).map(\.name) == all.prefix(2).map(\.name))
        // A larger entry must not block the queue.
        #expect(try await next(maxBytes: size - 1).map(\.name) == [all[0].name])
    }

    @Test func receivedAndDeletedEntriesAreNotReturned() async throws {
        let received = try await store.createFolder(named: "a", in: nil)
        let deleted = try await store.createFolder(named: "b", in: nil)
        let kept = try await store.createFolder(named: "c", in: nil)
        try await sync.receive(Self.page([Self.entry(try await recordName(of: received))]))
        // A waiting tombstone is a row `delete` whose entry still exists.
        _ = try vault.query(
            "UPDATE outbox SET operation = 'delete' WHERE key = ?", [.text(try await recordName(of: deleted))])
        #expect(try await next().map(\.name) == [try await recordName(of: kept)])
    }

    @Test func confirmedEntryLeavesQueue() async throws {
        let folder = try await store.createFolder(named: "a", in: nil)
        var sent = try #require(try await next().first)
        sent.content = 1
        try await sync.confirm(sent, systemFields: Data([7]))
        #expect(try vault.query("SELECT * FROM outbox").isEmpty)
        #expect(
            try vault.query("SELECT sealed = base_sealed, system_fields, cloud_content FROM entries")
                == [[.int(1), .blob(Data([7])), .int(1)]])

        // The next change is sent on top of the confirmed version.
        _ = try await store.rename(folder.id, to: "b")
        let second = try #require(try await next().first)
        #expect(second.systemFields == Data([7]))
        #expect(second.content == 1)
        #expect(second.sealed != sent.sealed)
        #expect(try vault.query("SELECT base_sealed FROM entries") == [[.blob(sent.sealed)]])
    }

    @Test func changeDuringSendingStaysQueued() async throws {
        let folder = try await store.createFolder(named: "a", in: nil)
        let sent = try #require(try await next().first)
        _ = try await store.rename(folder.id, to: "b")
        try await sync.confirm(sent, systemFields: Data([7]))

        #expect(try vault.query("SELECT base_sealed FROM entries") == [[.blob(sent.sealed)]])
        let waiting = try await next()
        #expect(waiting.count == 1)
        #expect(waiting.first?.systemFields == Data([7]))
        #expect(waiting.first?.sealed != sent.sealed)
        #expect(try await store.item(folder.id).name == "b")
    }

    @Test func bothConnectionsWrite() async throws {
        for number in 0..<200 { _ = try await store.createFolder(named: "Folder \(number)", in: nil) }
        let folders = try await store.children(of: nil)
        let sent = try await next()
        try #require(sent.count == 200)

        async let renames: Void = {
            for folder in folders { _ = try await store.rename(folder.id, to: "New \(folder.name)") }
        }()
        async let confirmations: Void = {
            for record in sent { try await sync.confirm(record, systemFields: Data([7])) }
        }()
        _ = try await (renames, confirmations)

        // Every rename waits to be sent, whether it came before the confirmation or after it.
        #expect(try await next().count == 200)
        let confirmed = try vault.query("SELECT record_name, base_sealed FROM entries ORDER BY record_name")
        #expect(confirmed == sent.sorted { $0.name < $1.name }.map { [.text($0.name), .blob($0.sealed)] })
        await store.close()
        let names = try await vault.open().children(of: nil).map(\.name)
        #expect(Set(names) == Set(folders.map { "New \($0.name)" }))
    }

    // MARK: Suspended and lost confirmations

    /// A confirmed vault with a file, a folder and a thumbnail; the outbox is empty.
    private func fillConfirmed() async throws -> CatalogEntry {
        _ = try await store.createFolder(named: "a", in: nil)
        let file = try await store.importFile(at: vault.makeSource("note.txt", length: 3000))
        try await confirmAll()
        try await sync.storeZoneIDs([.catalog: Data([1]), .thumbnails: Data([2]), .chunks: Data([3])])
        try await sync.receive(Self.page([Self.entry("waiting")]))
        try await sync.receive(ReceivedPage(changes: .thumbnails([file.id: Data([9])]), token: Data([9])))
        _ = try vault.query("UPDATE contents SET uploaded = 1, checked = 1")
        _ = try vault.query("UPDATE chunks SET uploaded = 1")
        _ = try vault.query("DELETE FROM outbox")
        return file
    }

    /// Everything the sync knows, by table.
    private func state() throws -> [String: [[SQLValue]]] {
        var state: [String: [[SQLValue]]] = [:]
        for table in ["meta", "entries", "inbox", "thumbnails", "contents", "chunks"] {
            state[table] = try vault.query("SELECT * FROM \(table) ORDER BY 1, 2")
        }
        state["outbox"] = try vault.query("SELECT kind, key, operation FROM outbox ORDER BY 1, 2")
        return state
    }

    @Test func suspendingKeepsConfirmations() async throws {
        _ = try await fillConfirmed()
        var expected = try state()
        try await sync.suspendConfirmations()
        #expect(try vault.query("SELECT uploaded, checked FROM contents") == [[.int(1), .int(0)]])
        // Nothing else changed, so also the tokens and the bases stay.
        let after = try state()
        expected["contents"] = after["contents"]
        #expect(after == expected)
    }

    @Test(arguments: CloudZone.allCases) func lostZoneDropsOnlyItsState(_ zone: CloudZone) async throws {
        let file = try await fillConfirmed()
        var expected = try state()
        try await sync.zoneLost(zone)
        let after = try state()

        let tokens = try await [sync.token(of: .catalog), sync.token(of: .thumbnails)]
        let marks = try vault.query("SELECT uploaded, checked FROM contents")
        let chunkMarks = try vault.query("SELECT DISTINCT uploaded FROM chunks")
        let changed: [String]
        switch zone {
        case .catalog:
            #expect(tokens == [nil, Data([9])])
            #expect(marks == [[.int(0), .int(0)]])
            #expect(chunkMarks == [[.int(1)]])
            let known = "base_sealed IS NOT NULL OR system_fields IS NOT NULL OR cloud_content IS NOT NULL"
            #expect(try vault.query("SELECT 1 FROM entries WHERE \(known)").isEmpty)
            // The received change is still there, but not as a version of the new zone.
            #expect(
                try vault.query("SELECT * FROM inbox") == [[.text("waiting"), .null, .blob(Data([1])), .int(1)]])
            #expect(after["outbox"]?.map(\.first) == [.text("entry"), .text("entry"), .text("header")])
            #expect(try await next().count == 2)
            changed = ["meta", "entries", "inbox", "contents", "outbox"]
        case .thumbnails:
            #expect(tokens == [Data("token".utf8), nil])
            #expect(after["outbox"] == [[.text("thumbnail"), .text(file.id.hex), .text("save")]])
            changed = ["meta", "outbox"]
        case .chunks:
            #expect(tokens == [Data("token".utf8), Data([9])])
            #expect(marks == [[.int(0), .int(0)]])
            #expect(chunkMarks == [[.int(0)]])
            // Of the folder too, so that it does not tell which entries are files.
            #expect(try vault.query("SELECT DISTINCT cloud_content FROM entries") == [[.null]])
            changed = ["meta", "entries", "contents", "chunks"]
        }
        for table in changed { expected[table] = after[table] }
        #expect(after == expected)
        // The user has yet to decide, unless only thumbnails were lost.
        let loss = try vault.query("SELECT value FROM meta WHERE key = 'loss'")
        #expect(loss == (zone == .thumbnails ? [] : [[.blob(Data([LossState.lost.rawValue]))]]))
        // Otherwise the zone would be created again without asking.
        #expect(try await sync.zoneIDs().count == 3)
        #expect(try await store.item(file.id) == file)
    }

    @Test func lostCatalogKeepsWaitingChanges() async throws {
        let folder = try await store.createFolder(named: "a", in: nil)
        let deleted = try await store.createFolder(named: "b", in: nil)
        try await confirmAll()
        _ = try await store.rename(folder.id, to: "c")
        let name = SQLValue.text(try await recordName(of: deleted))
        _ = try vault.query("INSERT INTO outbox (kind, key, operation) VALUES ('entry', ?, 'delete')", [name])
        let waiting = try vault.query("SELECT * FROM outbox ORDER BY sequence")

        try await sync.zoneLost(.catalog)
        #expect(try vault.query("SELECT * FROM outbox WHERE kind = 'entry' ORDER BY sequence") == waiting)
        let sent = try await next()
        #expect(sent.count == 1 && sent.first?.systemFields == nil)
    }
}

extension SyncStore {
    /// SQLite raises the limit to the current number of pages.
    fileprivate func fillDisk() throws {
        try database.run("PRAGMA max_page_count = 1")
    }
}
