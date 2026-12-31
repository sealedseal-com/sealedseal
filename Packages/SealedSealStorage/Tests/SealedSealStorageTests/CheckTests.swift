import Foundation
import SealedSealCore
import Testing

@testable import SealedSealStorage

/// What is stored after iCloud was asked what it really has. Files have 3 chunks.
@Suite struct CheckTests {
    private let vault: TestVault
    private let store: VaultStore
    private let sync: SyncStore

    init() throws {
        vault = try TestVault()
        store = try vault.create()
        sync = try SyncStore(root: vault.root)
    }

    /// A file with all chunks and its entry confirmed; `local` of the chunks stay on this device.
    private func confirmedFile(_ name: String, local: Set<Int> = [0, 1, 2]) async throws -> CatalogEntry {
        let file = try await store.importFile(at: vault.makeSource(name, length: 3000))
        for index in 0..<3 where !local.contains(index) {
            try FileManager.default.removeItem(at: vault.chunkURL(file, index))
            _ = try vault.query(
                "DELETE FROM chunks WHERE file_id = ? AND idx = ?", [.text(file.id.hex), .int(Int64(index))])
        }
        _ = try vault.query("UPDATE contents SET uploaded = 1, checked = 1")
        _ = try vault.query("UPDATE chunks SET uploaded = 1")
        _ = try vault.query("UPDATE entries SET cloud_content = 1, base_sealed = sealed, system_fields = x'01'")
        _ = try vault.query("DELETE FROM outbox")
        return file
    }

    private func check(_ missing: Set<Int> = [], hasEntry: Bool = true) async throws -> Bool {
        let results = try await store.contentsToCheck().map {
            CheckResult(item: $0, missingChunks: missing, hasEntry: hasEntry)
        }
        return try await sync.finishCheck(results, ifSuspensionsAre: sync.suspensions)
    }

    private func marks(of file: CatalogEntry) throws -> [SQLValue]? {
        try vault.query("SELECT uploaded, checked FROM contents WHERE file_id = ?", [.text(file.id.hex)]).first
    }

    private func queuedEntries() throws -> Int {
        try vault.query("SELECT 1 FROM outbox WHERE kind = 'entry' AND operation = 'save'").count
    }

    @Test func confirmedContentIsCheckedOnlyAfterSuspension() async throws {
        let file = try await confirmedFile("a.pdf")
        #expect(try await store.contentsToCheck().isEmpty)
        try await sync.suspendConfirmations()
        #expect(try await store.contentsToCheck().map(\.id) == [file.id])
        #expect(try await !check())
        #expect(try marks(of: file) == [.int(1), .int(1)])
        #expect(try await store.contentsToCheck().isEmpty)
        #expect(try queuedEntries() == 0)
    }

    /// Those the user waits for go first.
    @Test func wantedReleasesAreCheckedFirst() async throws {
        var files: [CatalogEntry] = []
        for index in 0..<6 { files.append(try await confirmedFile("\(index).pdf")) }
        try await sync.suspendConfirmations()
        await #expect(throws: StorageError.cloudNotChecked) { try await store.release(files[4].id) }
        _ = try vault.query(
            "UPDATE contents SET release_when_uploaded = 1 WHERE file_id = ?", [.text(files[2].id.hex)])
        let order = try await store.contentsToCheck().map(\.id)
        #expect(Set(order.prefix(2)) == [files[2].id, files[4].id])
        #expect(Set(order) == Set(files.map(\.id)))
    }

    /// The answer may come from an account or a zone that no longer counts.
    @Test func lateAnswerIsNotStored() async throws {
        let file = try await confirmedFile("a.pdf")
        try await sync.suspendConfirmations()
        let before = try await sync.suspensions
        let results = try await store.contentsToCheck().map {
            CheckResult(item: $0, missingChunks: [], hasEntry: true)
        }
        try await sync.suspendConfirmations()
        await #expect(throws: CancellationError.self) {
            try await sync.finishCheck(results, ifSuspensionsAre: before)
        }
        await #expect(throws: CancellationError.self) { try await sync.finishAllChecks(ifSuspensionsAre: before) }
        #expect(try marks(of: file) == [.int(1), .int(0)])
    }

    /// Another device has finished the upload, so a later loss of the zone does not send the file over cellular data.
    @Test func finishedUploadEndsCellularException() async throws {
        let file = try await confirmedFile("a.pdf")
        try await sync.suspendConfirmations()
        _ = try vault.query("UPDATE contents SET uploaded = 0")
        try await sync.allowCellular(for: [file.id])
        let exceptions = "SELECT key FROM meta WHERE key LIKE 'cellular.%'"
        #expect(try vault.query(exceptions).count == 1)
        _ = try await check()
        #expect(try marks(of: file) == [.int(1), .int(1)])
        #expect(try vault.query(exceptions).isEmpty)
    }

    @Test func onlyMissingChunksAreUploaded() async throws {
        let whole = try await confirmedFile("a.pdf")
        try await sync.suspendConfirmations()
        #expect(try await check([1]))
        #expect(try await sync.nextUpload()?.chunks == [1])
        #expect(try await sync.contentsToComplete().isEmpty)
        await #expect(throws: StorageError.notInCloudYet(files: 1)) { try await store.release(whole.id) }
        try await sync.confirmChunk(1, of: whole.id)
        #expect(try await sync.contentsToComplete() == [whole.id])
    }

    /// The missing chunk is here, the others are only in iCloud.
    @Test func partCompletesFile() async throws {
        let part = try await confirmedFile("a.pdf", local: [1])
        try await sync.suspendConfirmations()
        #expect(try await check([1]))
        let upload = try #require(try await sync.nextUpload())
        #expect(upload.chunks == [1])
        #expect(upload.sizes.count == 3 && upload.sizes[0] == 0 && upload.sizes[1] > 0)
        #expect(try await store.status(of: part.id).isWaitingForUpload)

        // The chunk is lost before it is sent, so the file must never be called complete.
        try FileManager.default.removeItem(at: vault.chunkURL(part, 1))
        await #expect(throws: StorageError.contentNotLocal(chunks: [1])) { try await sync.uploadFile(1, of: part.id) }
        #expect(try await sync.nextUpload() == nil)
        #expect(try await sync.contentsToComplete().isEmpty)
        #expect(try await store.status(of: part.id).state == .missing)
    }

    @Test func contentMissingEverywhereIsMarked() async throws {
        let part = try await confirmedFile("a.pdf", local: [0])
        try await sync.suspendConfirmations()
        #expect(try await check([1]))
        #expect(try marks(of: part) == [.int(0), .int(0)])
        #expect(try await sync.nextEntries(limit: 9, maxBytes: 1_000_000).map(\.content) == [0])
        #expect(try await store.itemsWithMissingContent().map(\.id) == [part.id])
        // It cannot be sent, so it does not wait.
        #expect(try await sync.waiting().bytes == 0)
        #expect(try await store.contentsToCheck().isEmpty)
        try await store.enforceCacheLimit()
        #expect(try await store.chunkCounts(of: part.id).local == 1)
        // The user can still get rid of it.
        try await store.moveToTrash(part.id)
        #expect(try await store.itemsWithMissingContent().isEmpty)
    }

    /// What another account would not get, although it is not lost.
    @Test func incompleteFilesAreCountedWithoutMissing() async throws {
        let missing = try await confirmedFile("a.pdf", local: [0])
        try await sync.suspendConfirmations()
        #expect(try await check([1]))
        #expect(try await store.itemsWithMissingContent().map(\.id) == [missing.id])
        #expect(try await store.incompleteFileCount() == 0)

        _ = try await store.createFolder(named: "A", in: nil)
        _ = try await confirmedFile("b.pdf")
        _ = try await confirmedFile("c.pdf", local: [1])
        let elsewhere = try await confirmedFile("d.pdf", local: [])
        // The helper confirms all files.
        _ = try vault.query(
            "UPDATE contents SET uploaded = 0, checked = 0 WHERE file_id = ?", [.text(missing.id.hex)])
        #expect(try await store.incompleteFileCount() == 2)
        try await sync.suspendConfirmations()
        #expect(try await store.incompleteFileCount() == 2)
        try await store.moveToTrash(elsewhere.id)
        #expect(try await store.incompleteFileCount() == 1)
        #expect(try await store.itemsWithMissingContent().map(\.id) == [missing.id])
    }

    @Test func missingEntryIsSentAsNew() async throws {
        let file = try await confirmedFile("a.pdf")
        try await sync.suspendConfirmations()
        #expect(try await check(hasEntry: false))
        #expect(
            try vault.query("SELECT base_sealed, system_fields, cloud_content FROM entries") == [[.null, .null, .null]])
        #expect(try queuedEntries() == 1)
        #expect(try await sync.nextUpload() == nil)
        #expect(try await sync.contentsToComplete() == [file.id])
    }

    /// Its name and thumbnail must reach iCloud again although its content cannot.
    @Test(arguments: [1, 0]) func missingEntryWithMissingContentIsSentAsNew(cloudContent: Int64) async throws {
        _ = try await confirmedFile("a.pdf", local: [0])
        _ = try vault.query("UPDATE entries SET cloud_content = ?", [.int(cloudContent)])
        try await sync.suspendConfirmations()
        #expect(try await check([1], hasEntry: false))
        #expect(
            try vault.query("SELECT base_sealed, system_fields, cloud_content FROM entries")
                == [[.null, .null, .int(0)]])
        #expect(try await sync.nextEntries(limit: 9, maxBytes: 1_000_000).map(\.content) == [0])
    }

    /// Also what was never on this device, and only until everything is checked.
    @Test func everythingIsCheckedAfterLoss() async throws {
        _ = try await store.createFolder(named: "A", in: nil)
        let here = try await confirmedFile("a.pdf")
        let elsewhere = try await confirmedFile("b.pdf", local: [])
        _ = try vault.query("DELETE FROM contents WHERE file_id = ?", [.text(elsewhere.id.hex)])
        try await sync.bindAccount("account")
        try await sync.zoneLost(.chunks)
        #expect(try await !sync.isCheckDue())
        #expect(try await store.status(of: here.id).state == .onlyOnThisDevice)
        try await sync.adoptZones([.chunks: Data([7])])
        #expect(try await sync.zoneIDs()[.chunks] == Data([7]))
        #expect(try await sync.isCheckDue())
        #expect(try await store.status(of: here.id).state == .waitingForUpload)

        #expect(Set(try await store.contentsToCheck().map(\.id)) == [here.id, elsewhere.id])
        #expect(try await check([0, 1, 2]))
        try await sync.finishAllChecks(ifSuspensionsAre: sync.suspensions)
        #expect(try await !sync.isCheckDue())
        #expect(try await store.contentsToCheck().isEmpty)
        #expect(try await sync.nextUpload()?.id == here.id)
        #expect(try await store.itemsWithMissingContent().map(\.id) == [elsewhere.id])
        // The folder did not lose anything.
        #expect(try vault.query("SELECT 1 FROM entries WHERE cloud_content IS NULL").isEmpty)
        #expect(try queuedEntries() == 1)
    }

    /// Partly checked files must not be forgotten when the check of a loss starts again.
    @Test func suspensionDuringLossChecksAgain() async throws {
        let file = try await confirmedFile("a.pdf", local: [1])
        try await sync.suspendConfirmations()
        #expect(try await check([1]))
        #expect(try marks(of: file) == [.int(0), .int(1)])
        try await sync.suspendConfirmations()
        #expect(try await sync.isCheckDue())
        #expect(try await store.contentsToCheck().map(\.id) == [file.id])
        #expect(try await check([1]))
        #expect(try await sync.nextUpload()?.chunks == [1])
    }

    @Test(arguments: [nil, "new"]) func leavingCloudForgetsZones(_ account: String?) async throws {
        let file = try await confirmedFile("a.pdf")
        try await sync.bindAccount("old")
        try await sync.storeZoneIDs([.catalog: Data([1]), .thumbnails: Data([2]), .chunks: Data([3])])
        try await sync.leaveCloud(for: account)
        #expect(try await sync.account() == account)
        #expect(try await sync.zoneIDs().isEmpty)
        #expect(try marks(of: file) == [.int(0), .int(0)])
        #expect(try await sync.isCheckDue() == (account != nil))
        #expect(try await store.status(of: file.id).state == (account == nil ? .onlyOnThisDevice : .waitingForUpload))
        #expect(try await store.item(file.id).name == "a.pdf")
    }

    /// The user has already been given the new password.
    @Test(arguments: [nil, "new"]) func leavingCloudKeepsChangeOfPassword(_ account: String?) async throws {
        try await sync.bindAccount("old")
        try await sync.storeZoneIDs([.catalog: Data([1]), .thumbnails: Data([2]), .chunks: Data([3])])
        let old = try await sync.headers().current
        let kdf = KDFParameters(salt: KDFParameters.standard().salt, opsLimit: 1, memLimitBytes: 8 * 1024 * 1024)
        let new = try old.changingPassword(to: "another password", vaultKey: vault.vaultKey, kdf: kdf)
        try await store.setPendingHeader(new, replacing: old)
        try await sync.leaveCloud(for: account)
        let headers = try await sync.headers()
        #expect(headers.current == (account == nil ? new : old))
        #expect(headers.pending == (account == nil ? nil : new))
        #expect(!headers.isSynchronized && headers.received == nil)
    }

    /// 10,000 files, as in the acceptance tests of the sync.
    @Test func checkOfLargeVaultIsFast() async throws {
        let count = 10_000
        try await store.addConfirmedFiles(count)
        try await sync.suspendConfirmations()
        let clock = ContinuousClock()
        var start = clock.now
        let items = try await store.contentsToCheck()
        let listing = clock.now - start
        #expect(items.count == count)
        start = clock.now
        let results = items.map { CheckResult(item: $0, missingChunks: [], hasEntry: true) }
        for first in stride(from: 0, to: count, by: 40) {
            let batch = Array(results[first..<min(first + 40, count)])
            #expect(try await !sync.finishCheck(batch, ifSuspensionsAre: sync.suspensions))
        }
        let storing = clock.now - start
        print("Check of 10,000 files: listing \(listing), storing \(storing)")
        #expect(try await store.contentsToCheck().isEmpty)
        // Usually 5 seconds; 25 were measured on a computer busy with other builds.
        #expect(max(listing, storing) < .seconds(90))
    }
}

extension VaultStore {
    /// Only the rows of released files of 5 chunks.
    fileprivate func addConfirmedFiles(_ count: Int) throws {
        let layout = ChunkLayout(chunkSize: chunkSize, plaintextLength: Int64(5 * chunkSize))
        let entries = (0..<count).map { number in
            StoredEntry(
                recordName: Self.newRecordName(),
                entry: CatalogEntry(
                    id: FileID(), parentID: nil, name: "\(number).jpg", kind: .photo, layout: layout,
                    createdAt: now(), modifiedAt: now()))
        }
        try save(entries) { database in
            for stored in entries {
                try database.run(
                    "INSERT INTO contents (file_id, chunk_count, uploaded, checked, last_use) VALUES (?, 5, 1, 1, 1)",
                    [.text(stored.entry.id.hex)])
            }
            try database.run("UPDATE entries SET cloud_content = 1, base_sealed = sealed")
            try database.run("DELETE FROM outbox")
        }
    }
}
