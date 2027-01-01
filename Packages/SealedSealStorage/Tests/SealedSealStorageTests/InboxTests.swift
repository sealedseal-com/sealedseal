import Foundation
import SealedSealCore
import Testing

@testable import SealedSealStorage

@Suite struct InboxTests {
    private static let storedEntries = "SELECT record_name, sealed FROM entries ORDER BY record_name"

    private let vault: TestVault
    private let cloud = StubCloud()
    private let mac: Device
    private let phone: Device

    init() async throws {
        vault = try TestVault()
        await (try vault.create()).close()
        mac = try Device(vault, root: vault.root)
        phone = try Device(vault, root: vault.root.deletingLastPathComponent().appending(path: "Second"))
    }

    private func syncAll() async throws {
        for device in [mac, phone, mac, phone] { try await cloud.sync(device) }
    }

    private func sharedFolder(_ name: String, in parent: FileID? = nil) async throws -> CatalogEntry {
        let folder = try await mac.store.createFolder(named: name, in: parent)
        try await syncAll()
        return folder
    }

    private func expectSame() async throws {
        #expect(
            try mac.rows(Self.storedEntries) == phone.rows(Self.storedEntries))
        for device in [mac, phone] {
            #expect(try device.rows("SELECT * FROM outbox WHERE kind = 'entry'").isEmpty)
            #expect(try device.rows("SELECT * FROM inbox").isEmpty)
        }
    }

    // MARK: Two devices

    @Test(arguments: [true, false]) func renameMoveAndTrashSurvive(_ macIsFirst: Bool) async throws {
        let target = try await sharedFolder("target")
        let moved = try await sharedFolder("moved")
        let trashed = try await sharedFolder("trashed")
        _ = try await mac.store.rename(moved.id, to: "new name")
        _ = try await mac.store.rename(trashed.id, to: "new trashed")
        _ = try await phone.store.move(moved.id, into: target.id)
        try await phone.store.moveToTrash(trashed.id)

        for device in macIsFirst ? [mac, phone, mac, phone] : [phone, mac, phone, mac] { try await cloud.sync(device) }
        for device in [mac, phone] {
            #expect(try await device.store.children(of: target.id).map(\.name) == ["new name"])
            #expect(try await device.store.trash().map(\.name) == ["new trashed"])
        }
        try await expectSame()
    }

    @Test func mergedResultIsSameOnBothDevices() async throws {
        var ids: [FileID] = []
        for number in 0..<12 { ids.append(try await mac.store.createFolder(named: "\(number)", in: nil).id) }
        try await syncAll()
        var generator = SeededGenerator(state: 107)
        for round in 0..<200 {
            for device in [mac, phone] {
                device.clock.advance(by: Double.random(in: 0...5, using: &generator).rounded())
                for _ in 0..<Int.random(in: 1...3, using: &generator) {
                    try await change(device, ids, &generator)
                }
            }
            for device in round.isMultiple(of: 2) ? [mac, phone, mac, phone] : [phone, mac, phone, mac] {
                try await cloud.sync(device)
            }
            try await expectSame()
            for id in ids {
                let (first, second) = (try await mac.store.item(id), try await phone.store.item(id))
                #expect(first.hasSameName(as: second) && first.parentID == second.parentID)
                #expect((first.trashedAt == nil) == (second.trashedAt == nil))
                let paths = (try await mac.store.path(to: id), try await phone.store.path(to: id))
                #expect(paths.0.map(\.id) == paths.1.map(\.id))
            }
        }
    }

    private func change(_ device: Device, _ ids: [FileID], _ generator: inout SeededGenerator) async throws {
        let id = ids[Int.random(in: 0..<ids.count, using: &generator)]
        let other = ids[Int.random(in: 0..<ids.count, using: &generator)]
        let kind = Int.random(in: 0..<5, using: &generator)
        let name = "name \(UInt16.random(in: 0...UInt16.max, using: &generator))"
        do {
            switch kind {
            case 0, 1: _ = try await device.store.rename(id, to: name)
            case 2: _ = try await device.store.move(id, into: other)
            case 3: try await device.store.moveToTrash(id)
            default: _ = try await device.store.restore(id)
            }
        } catch StorageError.itemNotFound, StorageError.wouldCreateCycle {
            // Not possible in this state.
        }
    }

    @Test func changesTellWhatHappened() async throws {
        let folder = try await sharedFolder("a")
        let gone = try await sharedFolder("b")
        _ = try await mac.store.rename(folder.id, to: "c")
        let new = try await mac.store.createFolder(named: "d", in: nil)
        try await cloud.sync(mac)
        try await cloud.delete(gone.id, by: mac, vault)
        try await cloud.fetch(phone)
        let changes = try await phone.store.applyInbox()
        #expect(changes.changed == [folder.id])
        #expect(changes.added == [new.id])
        #expect(changes.deleted == [gone.id])
        #expect(try await phone.store.applyInbox().isEmpty)
    }

    // MARK: Repeated delivery and lost responses

    @Test func repeatedDeliveryChangesNothing() async throws {
        let folder = try await sharedFolder("a")
        _ = try await sharedFolder("b")
        _ = try await phone.store.rename(folder.id, to: "mine")
        let before = try phone.rows("SELECT * FROM entries ORDER BY 1") + phone.rows("SELECT * FROM outbox")
        try await cloud.fetch(phone, fromStart: true)
        #expect(try await phone.store.applyInbox().isEmpty)
        #expect(try phone.rows("SELECT * FROM entries ORDER BY 1") + phone.rows("SELECT * FROM outbox") == before)
        #expect(try phone.rows("SELECT * FROM inbox").isEmpty)
    }

    @Test func ownRecordAfterLostResponseIsConfirmation() async throws {
        let folder = try await mac.store.createFolder(named: "a", in: nil)
        try await cloud.send(mac, losesResponse: true)
        #expect(try mac.rows("SELECT * FROM outbox").count == 1)
        try await cloud.fetch(mac)
        #expect(try await mac.store.applyInbox().isEmpty)
        #expect(try mac.rows("SELECT * FROM outbox").isEmpty)
        #expect(try mac.rows("SELECT sealed = base_sealed, cloud_content FROM entries") == [[.int(1), .int(1)]])
        #expect(try await mac.store.item(folder.id).modifiedAt == folder.modifiedAt)
    }

    @Test func echoOfFirstSaveKeepsCompletion() async throws {
        let file = try await mac.store.importFile(at: vault.makeSource("a.txt", length: 3000))
        try await cloud.send(mac, content: 0, losesResponse: true)
        // The echo of a save whose content is still being uploaded is its confirmation.
        _ = try mac.rows("UPDATE chunks SET uploaded = 1 WHERE idx < 2")
        try await cloud.fetch(mac)
        _ = try await mac.store.applyInbox()
        #expect(try mac.rows("SELECT * FROM outbox WHERE kind = 'entry'").isEmpty)

        _ = try await mac.store.rename(file.id, to: "b.txt")
        try await cloud.send(mac, content: 0, losesResponse: true)
        _ = try mac.rows("UPDATE chunks SET uploaded = 1")
        try await cloud.fetch(mac)
        _ = try await mac.store.applyInbox()
        let waiting = try await mac.sync.nextEntries(limit: 10, maxBytes: 100_000)
        #expect(waiting.map(\.systemFields) == [try await cloud.systemFields(waiting[0].name)])
        #expect(try mac.rows("SELECT uploaded FROM contents") == [[.int(0)]])

        try await cloud.send(mac, content: 1)
        try await cloud.sync(phone)
        #expect(try phone.rows("SELECT cloud_content FROM entries") == [[.int(1)]])
        #expect(try await phone.store.item(file.id).name == "b.txt")
    }

    @Test func clockBehindStillChanges() async throws {
        mac.clock.advance(by: 4 * 365 * 86_400)
        let folder = try await sharedFolder("a")
        let renamed = try await phone.store.rename(folder.id, to: "b")
        #expect(abs(renamed.modifiedAt.timeIntervalSince(folder.modifiedAt) - 0.001) < 0.0001)
        try await syncAll()
        #expect(try await mac.store.item(folder.id).name == "b")
        try await expectSame()
    }

    @Test func secondRenameBeatsUnconfirmedFirst() async throws {
        mac.clock.advance(by: 4 * 365 * 86_400)
        let folder = try await sharedFolder("a")
        _ = try await phone.store.rename(folder.id, to: "b")
        try await cloud.send(phone, losesResponse: true)
        _ = try await phone.store.rename(folder.id, to: "c")
        try await cloud.fetch(phone)
        _ = try await phone.store.applyInbox()
        #expect(try await phone.sync.nextEntries(limit: 10, maxBytes: 100_000).count == 1)
        try await syncAll()
        for device in [mac, phone] { #expect(try await device.store.item(folder.id).name == "c") }
        try await expectSame()
    }

    /// The server stored a change without an answer and the user returned the entry to its former state meanwhile.
    @Test(arguments: [1, 2]) func returnAfterLostResponseReachesServer(lostCount: Int) async throws {
        let target = try await sharedFolder("target")
        let folder = try await sharedFolder("a")
        for number in 1...lostCount {
            _ = try await phone.store.rename(folder.id, to: "b\(number)")
            _ = try await phone.store.move(folder.id, into: target.id)
            // Only the first one reaches the server, the next ones are refused there.
            try await cloud.send(phone, losesResponse: true)
        }
        _ = try await phone.store.rename(folder.id, to: "a")
        _ = try await phone.store.move(folder.id, into: nil)
        try await syncAll()
        for device in [mac, phone] {
            #expect(try await device.store.item(folder.id).name == "a")
            #expect(try await device.store.item(folder.id).parentID == nil)
            #expect(try device.rows("SELECT * FROM sent").isEmpty)
        }
        try await expectSame()
    }

    @Test func returnFromTrashAfterLostResponseReachesServer() async throws {
        let folder = try await sharedFolder("a")
        try await phone.store.moveToTrash(folder.id)
        try await cloud.send(phone, losesResponse: true)
        _ = try await phone.store.restore(folder.id)
        // The other device builds on the lost version meanwhile.
        try await cloud.sync(mac)
        #expect(try await mac.store.trash().count == 1)
        mac.clock.advance(by: 60)
        _ = try await mac.store.rename(folder.id, to: "b")
        try await cloud.sync(mac)
        try await syncAll()
        for device in [mac, phone] {
            #expect(try await device.store.children(of: nil).map(\.name) == ["b"])
            #expect(try await device.store.trash().isEmpty)
        }
        try await expectSame()
    }

    // MARK: Folders in the trash and deleted

    /// The changes made here arrive before the folder in the trash, or after it.
    @Test(arguments: [true, false]) func importIntoTrashedFolderGoesToRoot(_ sendsFirst: Bool) async throws {
        let folder = try await sharedFolder("F")
        let old = try await sharedFolder("old", in: folder.id)
        let moved = try await sharedFolder("moved")
        let source = try vault.makeSource("a.txt", length: 3000)
        let file = try await phone.store.importFile(at: source, into: folder.id)
        let new = try await phone.store.createFolder(named: "new", in: folder.id)
        let inner = try await phone.store.importFile(at: source, into: new.id)
        _ = try await phone.store.move(moved.id, into: folder.id)
        _ = try await phone.store.rename(old.id, to: "renamed")
        if sendsFirst { _ = try await mac.store.rename(moved.id, to: "renamed there") }
        try await mac.store.moveToTrash(folder.id)
        try await cloud.sync(mac)
        try await cloud.fetch(phone)
        _ = try await phone.store.applyInbox()

        #expect(try await phone.store.item(file.id).parentID == nil)
        let sent = try phone.rows("SELECT 1 FROM outbox WHERE kind = 'entry' AND operation = 'save'")
        #expect(sent.count == 5)
        try await syncAll()
        for device in [mac, phone] {
            #expect(Set(try await device.store.children(of: nil).map(\.id)) == [file.id, new.id, moved.id])
            #expect(try await device.store.children(of: new.id).map(\.id) == [inner.id])
            // What was there before went to the trash with the folder, and the new name is kept.
            #expect(try await device.store.path(to: old.id).map(\.id) == [folder.id])
            #expect(try await device.store.item(old.id).name == "renamed")
        }
        try await expectSame()
    }

    /// The other device moved the item into the folder too, so it moved it to the trash knowingly. The record of the
    /// item arrives before the one of the folder, or after it.
    @Test(arguments: [true, false]) func sameMoveThereGoesToTrashWithFolder(_ itemIsFirst: Bool) async throws {
        let source = try await sharedFolder("source")
        let folder = try await sharedFolder("F")
        let item = try await sharedFolder("item", in: source.id)
        _ = try await mac.store.move(item.id, into: folder.id)
        try await mac.store.moveToTrash(folder.id)
        if !itemIsFirst { _ = try await mac.store.rename(item.id, to: "renamed") }
        phone.clock.advance(by: 10)
        _ = try await phone.store.move(item.id, into: folder.id)
        try await syncAll()
        for device in [mac, phone] {
            #expect(try await device.store.item(item.id).parentID == folder.id)
            #expect(try await device.store.trash().map(\.id) == [folder.id])
        }
        try await expectSame()
    }

    @Test func ownTrashedSubfolderStaysInTrash() async throws {
        let folder = try await sharedFolder("F")
        let inner = try await phone.store.createFolder(named: "inner", in: folder.id)
        let item = try await phone.store.createFolder(named: "item", in: inner.id)
        try await phone.store.moveToTrash(inner.id)
        try await mac.store.moveToTrash(folder.id)
        try await syncAll()
        for device in [mac, phone] {
            #expect(try await device.store.children(of: nil).isEmpty)
            #expect(try await device.store.item(item.id).parentID == inner.id)
        }
    }

    @Test func deletionWinsAndNewFileSurvives() async throws {
        let folder = try await sharedFolder("F")
        _ = try await phone.store.rename(folder.id, to: "G")
        let file = try await phone.store.importFile(at: vault.makeSource("a.txt", length: 10), into: folder.id)
        try await cloud.delete(folder.id, by: mac, vault)
        try await syncAll()
        for device in [mac, phone] {
            await #expect(throws: StorageError.itemNotFound) { try await device.store.item(folder.id) }
            #expect(try await device.store.children(of: nil).map(\.id) == [file.id])
        }
        try await expectSame()

        // The tombstone is neither shown nor counted after opening.
        await phone.store.close()
        let reopened = try Device(vault, root: phone.root)
        #expect(await reopened.store.unreadableEntryCount == 0)
        #expect(try await reopened.store.children(of: nil).map(\.id) == [file.id])
    }

    @Test func ownDeletionIsNotUndone() async throws {
        let folder = try await sharedFolder("a")
        try await phone.store.moveToTrash(folder.id)
        try await phone.store.deletePermanently(folder.id)
        try await cloud.fetch(phone, fromStart: true)
        #expect(try await phone.store.applyInbox().isEmpty)
        await #expect(throws: StorageError.itemNotFound) { try await phone.store.item(folder.id) }
        #expect(try phone.rows("SELECT 1 FROM inbox").isEmpty)
        #expect(try phone.rows("SELECT operation FROM outbox") == [[.text("delete")]])
    }

    // MARK: Unreadable records

    @Test func entryOfNewerVersionIsNotOverwritten() async throws {
        let folder = try await sharedFolder("a")
        _ = try await phone.store.rename(folder.id, to: "mine")
        let record = try await cloud.replace(only: { Data([2]) + $0.dropFirst() })
        for _ in 0..<2 {
            try await cloud.fetch(phone, fromStart: true)
            #expect(try await phone.store.applyInbox().isEmpty)
            #expect(await phone.store.unreadableEntryCount == 1)
        }
        #expect(try await phone.sync.nextEntries(limit: 10, maxBytes: 100_000).isEmpty)
        #expect(try phone.rows("SELECT sealed FROM inbox") == [[.blob(record)]])
        // The change made here waits for a version that can merge it.
        #expect(try await phone.store.item(folder.id).name == "mine")
        _ = try await cloud.replace(only: { Data([1]) + $0.dropFirst() })
        try await syncAll()
        #expect(await phone.store.unreadableEntryCount == 0)
        #expect(try await mac.store.item(folder.id).name == "mine")
        try await expectSame()
    }

    @Test func damagedRecordKeepsLocalEntry() async throws {
        let folder = try await sharedFolder("a")
        let name = try #require(try await phone.store.catalog()[folder.id]).recordName
        var foreign = folder
        foreign.id = FileID()
        let other = try CatalogCipher(vaultKey: vault.vaultKey).seal(foreign, recordName: name)
        for sealed in [Data((0..<200).map { _ in UInt8.random(in: 0...255) }), Data(), other] {
            _ = try await cloud.replace(only: { _ in sealed })
            try await cloud.fetch(phone)
            #expect(try await phone.store.applyInbox().isEmpty)
            #expect(try await phone.store.item(folder.id).name == "a")
            #expect(await phone.store.unreadableEntryCount == 1)
        }
        await phone.store.close()
        let reopened = try Device(vault, root: phone.root)
        #expect(try await reopened.store.children(of: nil).map(\.id) == [folder.id])
    }

    // MARK: Lost zone and interruption

    @Test func recordOfLostZoneIsSentAgain() async throws {
        let folder = try await sharedFolder("a")
        _ = try await mac.store.rename(folder.id, to: "b")
        _ = try await mac.store.createFolder(named: "new", in: nil)
        try await cloud.sync(mac)
        try await cloud.fetch(phone)
        try await phone.sync.zoneLost(.catalog)
        _ = try await phone.store.applyInbox()
        #expect(Set(try await phone.store.children(of: nil).map(\.name)) == ["b", "new"])
        let waiting = try await phone.sync.nextEntries(limit: 10, maxBytes: 100_000)
        #expect(waiting.count == 2 && waiting.allSatisfy { $0.systemFields == nil && $0.content == nil })
        #expect(try phone.rows("SELECT 1 FROM entries WHERE base_sealed IS NOT NULL").isEmpty)
    }

    @Test func interruptionLosesNothing() async throws {
        let mine = try await sharedFolder("mine")
        for number in 0..<600 { _ = try await mac.store.createFolder(named: "\(number)", in: nil) }
        _ = try await phone.store.rename(mine.id, to: "renamed here")
        try await cloud.sync(mac)
        try await cloud.fetch(phone)
        // The first batch is stored, the second one fails near its end.
        let last = try phone.rows("SELECT record_name FROM inbox ORDER BY rowid DESC LIMIT 1")
        guard case .text(let name)? = last.first?.first else { throw TestError() }
        _ = try phone.rows(
            "CREATE TRIGGER failure BEFORE INSERT ON entries WHEN NEW.record_name = '\(name)' "
                + "BEGIN SELECT json('{'); END")
        // Not the fault of the record, unlike in `refusedRecordHoldsOnlyItself`.
        await #expect(throws: StorageError.self) { try await phone.store.applyInbox() }
        #expect(try phone.rows("SELECT 1 FROM inbox").count == 100)
        #expect(try await phone.store.children(of: nil).count == 501)
        #expect(try phone.rows("SELECT 1 FROM entries").count == 501)

        _ = try phone.rows("DROP TRIGGER failure")
        // Also what the failed call had stored is reported.
        #expect(try await phone.store.applyInbox().added.count == 600)
        try await syncAll()
        #expect(try await mac.store.item(mine.id).name == "renamed here")
        try await expectSame()
    }

    #if os(macOS)
    /// Processor time in a process of its own, as in `AcceptanceTests.largeCatalogOpensQuickly`.
    @Test func largeInboxIsFast() async throws {
        await #expect(processExitsWith: .success) {
            let vault = try TestVault()
            let store = try vault.create()
            let cipher = CatalogCipher(vaultKey: vault.vaultKey)
            let entries = try (0..<10_000).map { number in
                let name = VaultStore.newRecordName()
                let entry = CatalogEntry(
                    id: FileID(), parentID: nil, name: "Folder \(number)", kind: .folder, layout: nil,
                    createdAt: Date(), modifiedAt: Date())
                return ReceivedEntry(
                    name: name, sealed: try cipher.seal(entry, recordName: name), content: 1, systemFields: Data([1]))
            }
            let sync = try SyncStore(root: vault.root)
            try await sync.receive(
                ReceivedPage(changes: .catalog(entries: entries, header: nil), token: Data([1])))

            let start = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
            let changes = try await store.applyInbox()
            let duration = Duration.nanoseconds(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID) - start)

            #expect(changes.added.count == 10_000)
            let isCI = ProcessInfo.processInfo.environment["CI"] != nil
            #expect(duration < .seconds(isCI ? 15 : 3))
        }
    }
    #endif
}

// MARK: - Support

struct Device: Sendable {
    let root: URL
    let store: VaultStore
    let sync: SyncStore
    let clock: TestClock

    /// Creates the vault of another device with the same header when there is none.
    init(_ vault: TestVault, root: URL, clock: TestClock = TestClock()) throws {
        (self.root, self.clock) = (root, clock)
        let environment = StorageEnvironment(now: { clock.now }, chunkSize: TestVault.chunkSize)
        if FileManager.default.fileExists(atPath: root.path) {
            store = try VaultStore.open(
                at: root, vaultKey: vault.vaultKey, configuration: TestVault.configuration, environment: environment)
        } else {
            let header = try #require(try VaultStore.storedHeader(at: vault.root))
            store = try VaultStore.create(
                at: root, header: header, vaultKey: vault.vaultKey, configuration: TestVault.configuration,
                environment: environment)
        }
        sync = try SyncStore(root: root)
    }

    func rows(_ sql: String) throws -> [[SQLValue]] {
        let database = try Database(url: root.appending(path: "catalog.sqlite"), create: false)
        defer { database.close() }
        return try database.rows(sql)
    }
}

/// The catalog zone: refuses a save that is not based on its current version.
actor StubCloud {
    private struct Record {
        let sealed: Data
        let content: Int
        let version: Int
    }

    private var records: [String: Record] = [:]
    private var version = 0

    /// One cycle, and another one when something was in conflict.
    func sync(_ device: Device) async throws {
        for _ in 0..<2 {
            try await fetch(device)
            _ = try await device.store.applyInbox()
            try await send(device)
        }
    }

    func fetch(_ device: Device, fromStart: Bool = false) async throws {
        let token = fromStart ? nil : try await device.sync.token(of: .catalog)
        let known = token.flatMap { Int(String(bytes: $0, encoding: .utf8) ?? "") } ?? 0
        let entries = records.filter { $0.value.version > known }.sorted { $0.value.version < $1.value.version }
            .map { name, record in
                ReceivedEntry(
                    name: name, sealed: record.sealed, content: record.content, systemFields: fields(record.version))
            }
        try await device.sync.receive(
            ReceivedPage(changes: .catalog(entries: entries, header: nil), token: fields(version)))
    }

    func send(_ device: Device, content: Int = 1, losesResponse: Bool = false) async throws {
        for var record in try await device.sync.nextEntries(limit: 10_000, maxBytes: 100_000_000) {
            guard record.systemFields == systemFields(record.name) else { continue }
            record.content = content
            try await device.sync.willSend([record])
            save(record.name, record.sealed, content)
            if !losesResponse { try await device.sync.confirm(record, systemFields: fields(version)) }
        }
    }

    /// Sends the next request of permanent deletions. When a record is in conflict, nothing of an atomic request is
    /// saved, and only the others of another one.
    func sendDeletion(
        _ device: Device, limit: Int = 200, losesResponse: Bool = false
    ) async throws -> DeletionRequest? {
        guard let request = try await device.store.nextDeletion(limit: limit) else { return nil }
        #expect(request.records.count <= limit)
        let accepted = request.records.filter { $0.systemFields == systemFields($0.name) }
        guard !request.isAtomic || accepted.count == request.records.count else { return request }
        var confirmed: [String: Data] = [:]
        for record in accepted {
            save(record.name, record.sealed, record.content ?? 0)
            confirmed[record.name] = fields(version)
        }
        if !losesResponse { try await device.store.confirmDeletion(request, systemFields: confirmed) }
        return request
    }

    /// Uploads the content of a file made on the device.
    func upload(_ id: FileID, by device: Device) async throws {
        while let item = try await device.sync.nextUpload(), item.id == id {
            for index in item.chunks { try await device.sync.confirmChunk(index, of: id) }
        }
        let sent = try #require(try await device.sync.completedEntry(device.store.recordName(of: id), of: id))
        save(sent.name, sent.sealed, 1)
        try await device.sync.confirmContent(of: id, sent: sent, systemFields: fields(version))
    }

    /// As if all entries of the device had been sent, in one transaction, because thousands of them take too long.
    func sendAll(_ device: Device) throws {
        let database = try Database(url: device.root.appending(path: "catalog.sqlite"), create: false)
        defer { database.close() }
        try database.run("BEGIN IMMEDIATE")
        for row in try database.rows("SELECT record_name, sealed FROM entries") {
            guard case .text(let name) = row[0], case .blob(let sealed) = row[1] else { continue }
            save(name, sealed, 1)
            try database.run(
                "UPDATE entries SET base_sealed = sealed, system_fields = ?, cloud_content = 1 WHERE record_name = ?",
                [.blob(fields(version)), row[0]])
        }
        try database.run("DELETE FROM outbox")
        try database.run("COMMIT")
    }

    func content(_ name: String) -> Int? { records[name]?.content }

    func systemFields(_ name: String) -> Data? { records[name].map { fields($0.version) } }

    /// Deletes the item permanently, as a device does with a tombstone.
    func delete(_ id: FileID, by device: Device, _ vault: TestVault) async throws {
        let stored = try #require(try await device.store.catalog()[id])
        let tombstone = stored.entry.tombstone(at: device.clock.now)
        let sealed = try CatalogCipher(vaultKey: vault.vaultKey).seal(tombstone, recordName: stored.recordName)
        save(stored.recordName, sealed, 2)
    }

    /// Changes the bytes of the only record and returns them.
    func replace(only change: (Data) throws -> Data) throws -> Data {
        let (name, record) = try #require(records.first)
        let sealed = try change(record.sealed)
        save(name, sealed, record.content)
        return sealed
    }

    private func save(_ name: String, _ sealed: Data, _ content: Int) {
        version += 1
        records[name] = Record(sealed: sealed, content: content, version: version)
    }

    private func fields(_ version: Int) -> Data { Data(String(version).utf8) }
}

/// SplitMix64, so that a failure can be repeated.
private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}
