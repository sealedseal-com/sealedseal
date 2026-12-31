import Foundation
import SealedSealCore
import Testing

@testable import SealedSealStorage

/// An answer of iCloud that comes after the confirmations were suspended or lost must change nothing, whichever part of
/// the store gets it. Files have 3 chunks.
@Suite struct SuspensionTests {
    enum Loss: CaseIterable, Sendable {
        case suspension, zone, account
    }

    private let vault: TestVault
    private let store: VaultStore
    private let sync: SyncStore

    init() throws {
        vault = try TestVault()
        store = try vault.create()
        sync = try SyncStore(root: vault.root)
    }

    private func lose(_ loss: Loss) async throws {
        switch loss {
        case .suspension: try await sync.suspendConfirmations()
        case .zone: for zone in CloudZone.allCases { try await sync.zoneLost(zone) }
        case .account: try await sync.leaveCloud(for: "other")
        }
    }

    private func importFile(_ name: String = "a.pdf") async throws -> CatalogEntry {
        try await store.importFile(at: vault.makeSource(name, length: 3000))
    }

    /// Everything the vault knows about what iCloud has.
    private func confirmations() throws -> [[[SQLValue]]] {
        try [
            "SELECT * FROM contents", "SELECT * FROM chunks", "SELECT * FROM entries", "SELECT * FROM outbox",
            "SELECT * FROM downloads",
        ].map { try vault.query($0) }
    }

    /// `answer` gets the number of suspensions from before the loss.
    private func expectRefused(_ loss: Loss, _ answer: (Int) async throws -> Void) async throws {
        let before = try await sync.suspensions
        try await lose(loss)
        let expected = try confirmations()
        await #expect(throws: CancellationError.self) { try await answer(before) }
        #expect(try confirmations() == expected)
    }

    /// They outlive the process and a stop of the sync, but not the account.
    @Test func handoversAreKeptUntilTheirEnd() async throws {
        let id = try await importFile().id
        let handovers = ["B", "A"].enumerated().map { index, name in
            Handover(operation: name, chunks: [Handover.Chunk(index, of: id)], suspensions: 0)
        }
        for handover in handovers { try await sync.addHandover(handover) }
        try await lose(.suspension)
        let reopened = try SyncStore(root: vault.root)
        #expect(try await reopened.handovers() == handovers)
        #expect(try await reopened.handovers().flatMap(\.chunks).map(\.id) == [id, id])
        try await reopened.removeHandover("B")
        #expect(try await sync.handovers() == [handovers[1]])
        try await lose(.account)
        #expect(try await sync.handovers().isEmpty)
    }

    @Test(arguments: Loss.allCases, [true, false])
    func downloadedChunkIsRefused(_ loss: Loss, isRequested: Bool) async throws {
        let file = try await importFile()
        let id = file.id
        let chunk = try Data(contentsOf: vault.chunkURL(file, 0))
        let name = try await store.recordName(of: id)
        _ = try vault.query("DELETE FROM contents WHERE file_id = ?", [.text(id.hex)])
        try FileManager.default.removeItem(at: vault.chunkURL(file, 0).deletingLastPathComponent())
        _ = try vault.query("UPDATE entries SET cloud_content = 1")
        _ = try vault.query("DELETE FROM outbox")
        try await store.setMode(.alwaysOffline, of: id)

        let before = try await sync.suspensions
        try await lose(loss)
        // As if the loss were already over, so that only the number tells that the chunk is late.
        _ = try vault.query("UPDATE entries SET cloud_content = 1 WHERE record_name = ?", [.text(name)])
        try await store.applyChecks()
        let download = try vault.makeDownload(chunk)
        await #expect(throws: CancellationError.self) {
            if isRequested {
                try await store.storeRequested(download, index: 0, of: id, ifSuspensionsAre: before)
            } else {
                try await sync.storeDownloaded(download, index: 0, of: id, ifSuspensionsAre: before)
            }
        }
        #expect(try vault.query("SELECT 1 FROM contents").isEmpty)
        #expect(try await !sync.isLocal(0, of: id))
        #expect(!FileManager.default.fileExists(atPath: vault.chunkURL(file, 0).path))

        // Loaded again, it is stored.
        let now = try await sync.suspensions
        let again = FileManager.default.fileExists(atPath: download.path) ? download : try vault.makeDownload(chunk)
        if isRequested {
            try await store.storeRequested(again, index: 0, of: id, ifSuspensionsAre: now)
        } else {
            try await sync.storeDownloaded(again, index: 0, of: id, ifSuspensionsAre: now)
        }
        #expect(try await sync.isLocal(0, of: id))
    }

    @Test(arguments: Loss.allCases) func sentChunkIsRefused(_ loss: Loss) async throws {
        let file = try await importFile()
        try await expectRefused(loss) { try await sync.confirmChunk(1, of: file.id, ifSuspensionsAre: $0) }
    }

    @Test(arguments: Loss.allCases) func savedRecordsAreRefused(_ loss: Loss) async throws {
        let file = try await importFile()
        _ = try vault.query(
            "INSERT OR REPLACE INTO thumbnails (file_id, sealed) VALUES (?, x'01')", [.text(file.id.hex)])
        _ = try vault.query(
            "INSERT INTO outbox (kind, key, operation) VALUES ('thumbnail', ?, 'save')", [.text(file.id.hex)])
        for index in 0..<3 { try await sync.confirmChunk(index, of: file.id) }
        var entry = try #require(try await sync.nextEntries(limit: 1, maxBytes: 1_000_000).first)
        entry.content = 1
        let thumbnails = try await sync.nextThumbnails(limit: 1, maxBytes: 1_000_000)
        #expect(thumbnails.count == 1)
        let fields = [entry.name: Data([1]), file.id.hex: Data([1])]
        // One after the other, each after a loss of its own.
        try await expectRefused(loss) {
            try await sync.confirm(thumbnails, systemFields: fields, ifSuspensionsAre: $0)
        }
        try await expectRefused(loss) { try await sync.confirm([entry], systemFields: fields, ifSuspensionsAre: $0) }
        try await expectRefused(loss) {
            try await sync.confirm(
                [entry], systemFields: fields, contents: [entry.name: file.id], ifSuspensionsAre: $0)
        }
    }

    @Test(arguments: Loss.allCases) func deletionsAreRefused(_ loss: Loss) async throws {
        let file = try await importFile()
        let entry = try #require(try await sync.nextEntries(limit: 1, maxBytes: 1_000_000).first)
        try await sync.confirm(entry, systemFields: Data([1]))
        try await store.moveToTrash(file.id)
        try await store.deletePermanently(file.id)
        let request = try #require(try await store.nextDeletion(limit: 10))
        let fields = Dictionary(uniqueKeysWithValues: request.records.map { ($0.name, Data([2])) })
        try await expectRefused(loss) {
            try await store.confirmDeletion(request, systemFields: fields, ifSuspensionsAre: $0)
        }
        try await expectRefused(loss) {
            try await store.confirmContentRemoval(of: [file.id], ifSuspensionsAre: $0)
        }
    }

    /// Both stores and a later start of the app see the same number.
    @Test func numberIsInTheDatabase() async throws {
        #expect(try await sync.suspensions == 0)
        for loss in Loss.allCases { try await lose(loss) }
        let count = try await sync.suspensions
        #expect(count == 2 + CloudZone.allCases.count)
        #expect(try await SyncStore(root: vault.root).suspensions == count)
    }
}
