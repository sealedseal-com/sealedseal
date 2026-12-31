import Foundation
import SealedSealCore
import Testing

@testable import SealedSealStorage

@Suite struct TransferQueueTests {
    /// Files in these tests have 5 chunks unless said otherwise.
    private static let length = 5000

    private let vault: TestVault
    private let store: VaultStore
    private let sync: SyncStore

    init() throws {
        vault = try TestVault()
        store = try vault.create()
        sync = try SyncStore(root: vault.root)
    }

    private func importFile(_ name: String = "a.pdf", into folder: FileID? = nil) async throws -> CatalogEntry {
        try await store.importFile(at: vault.makeSource(name, length: Self.length), into: folder)
    }

    private struct CloudFile {
        let entry: CatalogEntry
        let chunks: [Data]
        let content: Data
    }

    /// A file only in the cloud, as if its entry had come from another device, and its sealed chunks.
    private func cloudFile(
        _ name: String = "a.pdf", into folder: FileID? = nil
    ) async throws -> CloudFile {
        let entry = try await importFile(name, into: folder)
        let content = try await store.openContent(entry.id).read(0..<Int64(Self.length))
        let chunks = try (0..<5).map { try Data(contentsOf: vault.chunkURL(entry, $0)) }
        _ = try vault.query("DELETE FROM contents WHERE file_id = ?", [.text(entry.id.hex)])
        try FileManager.default.removeItem(at: vault.chunkURL(entry, 0).deletingLastPathComponent())
        try setCloudContent(1, of: try await store.recordName(of: entry.id))
        return CloudFile(entry: entry, chunks: chunks, content: content)
    }

    private func setCloudContent(_ content: Int64, of recordName: String) throws {
        _ = try vault.query(
            "UPDATE entries SET cloud_content = ? WHERE record_name = ?", [.int(content), .text(recordName)])
        _ = try vault.query("DELETE FROM outbox WHERE key = ?", [.text(recordName)])
    }

    private func marks(of entry: CatalogEntry) throws -> [SQLValue]? {
        try vault.query("SELECT uploaded, checked FROM contents WHERE file_id = ?", [.text(entry.id.hex)]).first
    }

    private func download(_ data: Data, _ index: Int, of entry: CatalogEntry) async throws {
        try await sync.storeDownloaded(vault.makeDownload(data), index: index, of: entry.id)
    }

    private func queuedEntry(content: Int) async throws -> OutgoingRecord {
        var record = try #require(try await sync.nextEntries(limit: 1, maxBytes: 1_000_000).first)
        record.content = content
        return record
    }

    private func queuedFiles() throws -> Set<String> {
        Set(
            try vault.query("SELECT file_id FROM downloads").compactMap { row in
                if case .text(let hex) = row[0] { hex } else { nil }
            })
    }

    // MARK: Uploads

    @Test func contentIsUploadedOnlyWithAllChunks() async throws {
        let file = try await importFile()
        let name = try await store.recordName(of: file.id)
        for index in 0..<4 { try await sync.confirmChunk(index, of: file.id) }
        #expect(try await sync.contentsToComplete().isEmpty)
        await #expect(throws: StorageError.chunksNotConfirmed) { try await sync.completedEntry(name, of: file.id) }
        let early = try await queuedEntry(content: 1)
        let before = try vault.snapshot()
        await #expect(throws: StorageError.chunksNotConfirmed) {
            try await sync.confirmContent(of: file.id, sent: early, systemFields: Data([7]))
        }
        #expect(try vault.snapshot() == before)
        #expect(try marks(of: file) == [.int(0), .int(0)])
        await #expect(throws: StorageError.notInCloudYet(files: 1)) { try await store.release(file.id) }
        #expect(try await store.status(of: file.id).state == .onlyOnThisDevice)

        try await sync.confirmChunk(4, of: file.id)
        #expect(try await sync.nextUpload() == nil)
        #expect(try await sync.contentsToComplete() == [file.id])
        // Without the entry that says so, the content is still not safely in iCloud.
        #expect(try marks(of: file) == [.int(0), .int(0)])
        let record = try #require(try await sync.completedEntry(name, of: file.id))
        #expect(record.content == 1)
        let incomplete = try await queuedEntry(content: 0)
        await #expect(throws: StorageError.chunksNotConfirmed) {
            try await sync.confirmContent(of: file.id, sent: incomplete, systemFields: Data([7]))
        }
        try await sync.confirmContent(of: file.id, sent: record, systemFields: Data([7]))
        #expect(try marks(of: file) == [.int(1), .int(1)])
        #expect(try await sync.contentsToComplete().isEmpty)
        #expect(try vault.query("SELECT * FROM outbox").isEmpty)
        #expect(
            try vault.query("SELECT sealed = base_sealed, system_fields, cloud_content FROM entries")
                == [[.int(1), .blob(Data([7])), .int(1)]])
        try await store.release(file.id)
        #expect(try await store.status(of: file.id).state == .inCloudOnly)
    }

    @Test func uploadContinuesWithUnconfirmedChunks() async throws {
        let first = try await importFile()
        let second = try await importFile("b.pdf")
        for index in 0..<2 { try await sync.confirmChunk(index, of: first.id) }
        await store.close()

        let reopened = try SyncStore(root: vault.root)
        #expect(try await reopened.nextUpload().map { $0.chunks + [$0.sizes.count] } == [2, 3, 4, 5])
        let url = try await reopened.uploadFile(2, of: first.id)
        #expect(try Data(contentsOf: url) == Data(contentsOf: vault.chunkURL(first, 2)))
        for index in 2..<5 { try await reopened.confirmChunk(index, of: first.id) }
        // A file waiting for the open vault does not block the next one.
        #expect(try await reopened.nextUpload()?.id == second.id)
    }

    @Test func lostChunkDoesNotBlockOtherUploads() async throws {
        let damaged = try await importFile()
        let next = try await importFile("b.pdf")
        try FileManager.default.removeItem(at: vault.chunkURL(damaged, 3))
        #expect(try await sync.nextUpload()?.id == damaged.id)
        await #expect(throws: StorageError.contentNotLocal(chunks: [3])) {
            try await sync.uploadFile(3, of: damaged.id)
        }
        #expect(try await sync.nextUpload()?.id == next.id)
        await #expect(throws: StorageError.itemNotFound) { try await sync.confirmChunk(3, of: damaged.id) }
        #expect(try await store.status(of: damaged.id).state == .missing)
    }

    @Test func changeDuringCompletionStaysQueued() async throws {
        let file = try await importFile()
        for index in 0..<5 { try await sync.confirmChunk(index, of: file.id) }
        let name = try await store.recordName(of: file.id)
        let sent = try #require(try await sync.completedEntry(name, of: file.id))
        _ = try await store.rename(file.id, to: "b.pdf")
        try await sync.confirmContent(of: file.id, sent: sent, systemFields: Data([7]))
        let waiting = try await sync.nextEntries(limit: 10, maxBytes: 1_000_000)
        #expect(waiting.map(\.content) == [1])
        #expect(waiting.first?.systemFields == Data([7]))
    }

    @Test func entryThatWouldConflictIsNotCompleted() async throws {
        let file = try await importFile()
        for index in 0..<5 { try await sync.confirmChunk(index, of: file.id) }
        let name = try await store.recordName(of: file.id)
        let received = ReceivedEntry(name: name, sealed: Data([1]), content: 0, systemFields: Data([1]))
        try await sync.receive(
            ReceivedPage(changes: .catalog(entries: [received], header: nil), token: Data([1])))
        #expect(try await sync.completedEntry(name, of: file.id) == nil)
        _ = try vault.query("DELETE FROM inbox")
        #expect(try await sync.completedEntry(name, of: file.id) != nil)
        _ = try vault.query("UPDATE outbox SET operation = 'delete' WHERE key = ?", [.text(name)])
        #expect(try await sync.completedEntry(name, of: file.id) == nil)
    }

    /// The row of the content would tell which entry it belongs to, because it would follow it.
    @Test func contentToUploadIsNotInOutbox() async throws {
        _ = try await importFile()
        #expect(try vault.query("SELECT kind FROM outbox") == [[.text("entry")]])
    }

    @Test func receivedFlagDoesNotConfirmOwnContent() async throws {
        let file = try await importFile()
        let name = try await store.recordName(of: file.id)
        let received = ReceivedEntry(name: name, sealed: Data([1]), content: 1, systemFields: Data([1]))
        try await sync.receive(
            ReceivedPage(changes: .catalog(entries: [received], header: nil), token: Data([1])))
        // Also after the entry is applied.
        try setCloudContent(1, of: name)
        #expect(try marks(of: file) == [.int(0), .int(0)])
        #expect(try await !store.requestDownload(of: file.id, priority: .opened))
        await #expect(throws: StorageError.notInCloudYet(files: 1)) { try await store.release(file.id) }
        #expect(try await store.status(of: file.id).state == .onlyOnThisDevice)
        #expect(try await sync.nextUpload()?.chunks == [0, 1, 2, 3, 4])
    }

    // MARK: Downloads

    @Test func downloadedFileCanBeReleased() async throws {
        let file = try await cloudFile()
        #expect(try await store.requestDownload(of: file.entry.id, priority: .opened))
        for index in [3, 0, 4, 1] { try await download(file.chunks[index], index, of: file.entry) }
        #expect(
            try await sync.nextDownload()
                == DownloadItem(id: file.entry.id, chunkCount: 5, chunkSize: 1024, priority: .opened, chunks: [2]))
        try await download(file.chunks[2], 2, of: file.entry)
        #expect(try await sync.nextDownload() == nil)
        #expect(try queuedFiles().isEmpty)
        #expect(try marks(of: file.entry) == [.int(1), .int(1)])
        #expect(try vault.query("SELECT DISTINCT uploaded FROM chunks") == [[.int(1)]])
        #expect(try await sync.nextUpload() == nil)
        #expect(try await !store.requestDownload(of: file.entry.id, priority: .playback))

        #expect(try await store.status(of: file.entry.id).state == .onDevice)
        try await store.release(file.entry.id)
        #expect(try await store.status(of: file.entry.id).state == .inCloudOnly)
        #expect(try vault.names(in: "chunks").isEmpty)
    }

    @Test func pinnedFolderFillsDownloads() async throws {
        let folder = try await store.createFolder(named: "A", in: nil)
        var files: [CatalogEntry] = []
        for name in ["a.pdf", "b.pdf", "c.pdf"] { files.append(try await cloudFile(name, into: folder.id).entry) }
        // Not complete in iCloud yet, and content of this device.
        let unfinished = try await cloudFile("d.pdf", into: folder.id).entry
        try setCloudContent(0, of: try await store.recordName(of: unfinished.id))
        _ = try await importFile("e.pdf", into: folder.id)
        #expect(try queuedFiles().isEmpty)

        try await store.setMode(.alwaysOffline, of: folder.id)
        #expect(try queuedFiles() == Set(files.map(\.id.hex)))
        #expect(
            try vault.query("SELECT DISTINCT chunk_count, chunk_size, priority FROM downloads")
                == [[.int(5), .int(1024), .int(0)]])
        _ = try await store.move(files[0].id, into: nil)
        try await store.moveToTrash(files[1].id)
        #expect(try queuedFiles() == [files[2].id.hex])
        _ = try await store.restore(files[1].id)
        #expect(try queuedFiles() == [files[1].id.hex, files[2].id.hex])
        try await store.setMode(.automatic, of: folder.id)
        #expect(try queuedFiles().isEmpty)
    }

    @Test func configurationFillsDownloads() async throws {
        let file = try await cloudFile().entry
        let everything = StorageConfiguration(cacheLimitBytes: 0, keepEverythingLocal: true)
        try await store.setConfiguration(everything)
        #expect(try queuedFiles() == [file.id.hex])
        try await store.setConfiguration(TestVault.configuration)
        #expect(try queuedFiles().isEmpty)
        await store.close()
        let reopened = try VaultStore.open(at: vault.root, vaultKey: vault.vaultKey, configuration: everything)
        #expect(try queuedFiles() == [file.id.hex])
        try await reopened.moveToTrash(file.id)
        try await reopened.deletePermanently(file.id)
        #expect(try queuedFiles().isEmpty)
    }

    // MARK: Changes from other devices

    private func receive(_ entry: CatalogEntry, content: Int, as name: String) async throws {
        let sealed = try CatalogCipher(vaultKey: vault.vaultKey).seal(entry, recordName: name)
        try await receive(sealed, content: content, as: name)
    }

    private func receive(_ sealed: Data, content: Int, as name: String) async throws {
        let entry = ReceivedEntry(name: name, sealed: sealed, content: content, systemFields: Data([1]))
        try await sync.receive(ReceivedPage(changes: .catalog(entries: [entry], header: nil), token: Data([1])))
        _ = try await store.applyInbox()
    }

    @Test func receivedFileIsQueuedWhenComplete() async throws {
        let folder = try await store.createFolder(named: "A", in: nil)
        try await store.setMode(.alwaysOffline, of: folder.id)
        let layout = ChunkLayout(chunkSize: 1024, plaintextLength: 5000)
        let file = CatalogEntry(
            id: FileID(), parentID: folder.id, name: "a.pdf", kind: .pdf, layout: layout, createdAt: Date(),
            modifiedAt: Date())
        let name = VaultStore.newRecordName()
        let sealed = try CatalogCipher(vaultKey: vault.vaultKey).seal(file, recordName: name)
        // The other device is still uploading it.
        try await receive(sealed, content: 0, as: name)
        #expect(try queuedFiles().isEmpty)
        // The same entry, only the content is complete now.
        try await receive(sealed, content: 1, as: name)
        let expected = DownloadItem(
            id: file.id, chunkCount: 5, chunkSize: 1024, priority: .pinned, chunks: [0, 1, 2, 3, 4])
        #expect(try await sync.nextDownload() == expected)
    }

    @Test func receivedTrashLeavesQueue() async throws {
        let file = try await cloudFile().entry
        try await store.setMode(.alwaysOffline, of: file.id)
        #expect(try queuedFiles() == [file.id.hex])
        var trashed = file
        trashed.trashedAt = Date()
        trashed.modifiedAt += 1
        try await receive(trashed, content: 1, as: try await store.recordName(of: file.id))
        #expect(try await store.trash().map(\.id) == [file.id])
        #expect(try queuedFiles().isEmpty)
    }

    @Test(arguments: [nil, TransferPriority.opened, .playback])
    func receivedDeletionLeavesQueue(_ requested: TransferPriority?) async throws {
        let file = try await cloudFile()
        let other = try await cloudFile("b.pdf").entry
        try await store.setMode(.alwaysOffline, of: file.entry.id)
        if let requested { #expect(try await store.requestDownload(of: file.entry.id, priority: requested)) }
        #expect(try await store.requestDownload(of: other.id, priority: .opened))
        try await receive(
            file.entry.tombstone(at: Date()), content: 1, as: try await store.recordName(of: file.entry.id))
        #expect(try queuedFiles() == [other.id.hex])
        // A chunk that was on the way.
        await #expect(throws: StorageError.itemNotFound) { try await download(file.chunks[0], 0, of: file.entry) }
    }

    // MARK: Order and storing

    @Test func playbackGoesFirst() async throws {
        let pinned = try await cloudFile("a.pdf").entry
        let second = try await cloudFile("b.pdf").entry
        let video = try await cloudFile("c.mov").entry
        for file in [pinned, second, video] { try await store.setMode(.alwaysOffline, of: file.id) }
        #expect(try await sync.nextDownload()?.id == pinned.id)
        #expect(try await store.requestDownload(of: second.id, priority: .opened))
        #expect(try await store.requestDownload(of: video.id, priority: .playback))
        #expect(try await sync.nextDownload()?.id == video.id)
        // A lower request does not slow it down, and it does not end with the mode.
        #expect(try await store.requestDownload(of: video.id, priority: .opened))
        try await store.setMode(.automatic, of: video.id)
        #expect(try await sync.nextDownload()?.priority == .playback)
        _ = try vault.query("DELETE FROM downloads WHERE file_id = ?", [.text(video.id.hex)])
        #expect(try await sync.nextDownload()?.id == second.id)
    }

    @Test func chunkIsStoredWhileLocked() async throws {
        let file = try await cloudFile()
        #expect(try await store.requestDownload(of: file.entry.id, priority: .opened))
        await store.close()
        try await download(file.chunks[1], 1, of: file.entry)
        let verified = "SELECT idx, verified FROM chunks"
        #expect(try vault.query(verified) == [[.int(1), .int(0)]])

        let reopened = try vault.open()
        #expect(try await reopened.verifyDownloaded(limit: 10) == 1)
        #expect(try await reopened.verifyDownloaded(limit: 10) == 0)
        #expect(try vault.query(verified) == [[.int(1), .int(1)]])
        #expect(try await reopened.openContent(file.entry.id).read(1024..<2048) == file.content[1024..<2048])
    }

    @Test func forgedChunkIsDownloadedAgainOnce() async throws {
        let file = try await cloudFile()
        #expect(try await store.requestDownload(of: file.entry.id, priority: .opened))
        for index in 0..<5 { try await download(file.chunks[index == 1 ? 2 : index], index, of: file.entry) }
        #expect(try queuedFiles().isEmpty)
        #expect(try await store.verifyDownloaded(limit: 3) == 3)
        #expect(try await store.verifyDownloaded(limit: 3) == 2)
        #expect(try await sync.nextDownload()?.chunks == [1])
        #expect(try vault.names(in: "chunks/\(file.entry.id.hex)") == ["0", "2", "3", "4"])

        try await download(file.chunks[2], 1, of: file.entry)
        #expect(try await store.verifyDownloaded(limit: 3) == 1)
        #expect(try await sync.nextDownload() == nil)
        let reader = try await store.openContent(file.entry.id)
        #expect(throws: StorageError.contentDamaged(chunk: 1)) { try reader.read(0..<5000) }
        #expect(try reader.read(2048..<5000) == file.content[2048..<5000])
    }

    /// The chunks of an unreadable entry stay unchecked; they must neither block the others nor be read in every batch.
    @Test func smallBatchesDoNotReadAllUncheckedChunks() async throws {
        let file = try await cloudFile()
        #expect(try await store.requestDownload(of: file.entry.id, priority: .opened))
        for index in 0..<2 { try await download(file.chunks[index], index, of: file.entry) }
        // Before the file and after it.
        for id in [String(repeating: "0", count: 32), String(repeating: "f", count: 32)] {
            _ = try vault.query(
                "INSERT INTO contents (file_id, chunk_count, uploaded, last_use) VALUES (?, 125000, 1, 1)", [.text(id)])
            _ = try vault.query(
                """
                WITH RECURSIVE numbers (n) AS (SELECT 0 UNION ALL SELECT n + 1 FROM numbers WHERE n < 124999)
                INSERT INTO chunks (file_id, idx, size, verified) SELECT ?, n, 1000, 0 FROM numbers
                """, [.text(id)])
        }
        #expect(try await store.verifyDownloaded(limit: 1) == 1)
        #expect(try await store.verifyDownloaded(limit: 1) == 1)
        let clock = ContinuousClock()
        let start = clock.now
        for _ in 0..<50 { #expect(try await store.verifyDownloaded(limit: 1) == 0) }
        #expect(clock.now - start < .seconds(2))
        #expect(try vault.query("SELECT count(*) FROM chunks WHERE verified = 0") == [[.int(250_000)]])
    }

    /// Reading must not wait for `verifyDownloaded`.
    @Test func readerDropsForgedChunk() async throws {
        let file = try await cloudFile()
        #expect(try await store.requestDownload(of: file.entry.id, priority: .playback))
        for index in 0..<5 { try await download(file.chunks[index == 1 ? 2 : index], index, of: file.entry) }
        let reader = try await store.openContent(file.entry.id)
        #expect(throws: StorageError.contentNotLocal(chunks: [1])) { try reader.read(0..<5000) }
        #expect(reader.missingChunks(in: 0..<5000) == [1])
        #expect(try await sync.nextDownload()?.chunks == [1])
        try await download(file.chunks[1], 1, of: file.entry)
        #expect(try reader.read(0..<5000) == file.content)
    }

    @Test func impossibleChunkIsRefused() async throws {
        let file = try await cloudFile()
        await #expect(throws: StorageError.itemNotFound) { try await download(file.chunks[0], 0, of: file.entry) }
        #expect(try await store.requestDownload(of: file.entry.id, priority: .opened))
        let full = TestVault.chunkSize + ChunkCipher.overhead
        for (size, index) in [(full, -1), (full, 5), (full + 1, 0), (ChunkCipher.overhead - 1, 0)] {
            await #expect(throws: StorageError.contentDamaged(chunk: index)) {
                try await download(Data(count: size), index, of: file.entry)
            }
        }
        let link = vault.root.appending(path: "link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: vault.makeDownload(file.chunks[0]))
        await #expect(throws: StorageError.notARegularFile) {
            try await sync.storeDownloaded(link, index: 0, of: file.entry.id)
        }
        #expect(try vault.query("SELECT 1 FROM contents").isEmpty)
        #expect(try vault.names(in: "chunks").isEmpty)
        #expect(try vault.names(in: "staging").isEmpty)
    }

    @Test func crashWhileStoringLeavesNoHalfChunk() async throws {
        let file = try await cloudFile()
        #expect(try await store.requestDownload(of: file.entry.id, priority: .opened))
        await store.close()
        var operation = 0
        var isFinished = false
        while !isFinished {
            operation += 1
            try #require(operation < 50)
            let crashing = try SyncStore(
                root: vault.root, fileSystem: FaultyFileSystem(.crash(atOperation: operation)))
            do {
                try await crashing.storeDownloaded(
                    vault.makeDownload(file.chunks[1]), index: 1, of: file.entry.id)
            } catch is SimulatedCrash {}

            // Opening removes what is left, as after a kill.
            let reopened = try vault.open()
            let rows = try vault.query("SELECT idx FROM chunks")
            let names = try vault.names(in: "chunks/\(file.entry.id.hex)")
            #expect(try vault.names(in: "staging").isEmpty)
            if rows.isEmpty {
                #expect(names.isEmpty)
            } else {
                #expect(rows == [[.int(1)]] && names == ["1"])
                let reader = try await reopened.openContent(file.entry.id)
                #expect(try reader.read(1024..<2048) == file.content[1024..<2048])
                isFinished = true
            }
            await reopened.close()
        }
        // The crash came at each step of the storing.
        #expect(operation > 5)
    }

    // MARK: Size

    /// 5,000 files with 50 chunks each, about 1 TB with the real chunk size: first all to upload, then all to download.
    @Test func queuesOfLargeVaultAreFast() async throws {
        let folder = try await store.createFolder(named: "A", in: nil)
        let files = try await store.addRows(fileCount: 5000, chunksEach: 50, into: folder.id)
        let last = try #require(files.last)
        // The search goes through all files.
        _ = try vault.query("UPDATE chunks SET uploaded = 1 WHERE file_id != ?", [.text(last.hex)])
        let clock = ContinuousClock()
        var start = clock.now
        #expect(try await sync.nextUpload()?.id == last)
        #expect(try await sync.contentsToComplete().count == 4999)
        let upload = clock.now - start
        _ = try vault.query("DELETE FROM contents")
        _ = try vault.query("UPDATE entries SET cloud_content = 1")
        start = clock.now
        try await store.setMode(.alwaysOffline, of: folder.id)
        let pin = clock.now - start
        #expect(try queuedFiles().count == 5000)
        start = clock.now
        #expect(try await sync.nextDownload()?.chunks.count == 50)
        let download = clock.now - start
        print("Queues of 5,000 files: upload \(upload), pin \(pin), download \(download)")
        // Generous; each takes a fraction of a second.
        #expect(max(upload, pin, download) < .seconds(10))
    }
}

// MARK: Requests of readers

extension TransferQueueTests {
    @Test func otherFilesCanBeSkipped() async throws {
        let first = try await cloudFile("a.pdf").entry
        let second = try await cloudFile("b.pdf").entry
        for file in [first, second] { try await store.setMode(.alwaysOffline, of: file.id) }
        #expect(try await sync.nextDownload(excluding: [first.id])?.id == second.id)
        #expect(try await sync.nextDownload(excluding: [first.id, second.id]) == nil)
    }

    /// Only the chunks a reader needs, without a row in the queue.
    @Test func requestedChunkIsStoredWithoutQueue() async throws {
        let file = try await cloudFile()
        let id = file.entry.id
        let request = try await store.chunksToDownload([1, 3], of: id)
        #expect(request.missing == [1, 3] && request.chunkSize == TestVault.chunkSize)
        try await store.storeRequested(vault.makeDownload(file.chunks[1]), index: 1, of: id)
        #expect(try await store.chunksToDownload([1, 3], of: id).missing == [3])
        #expect(try await sync.isLocal(1, of: id))
        #expect(try await !sync.isLocal(3, of: id))
        #expect(try queuedFiles().isEmpty)
        #expect(try marks(of: file.entry) == [.int(1), .int(1)])
        #expect(try await store.openContent(id).read(1024..<2048) == file.content[1024..<2048])
        await #expect(throws: CoreError.malformed) { try await store.chunksToDownload([5], of: id) }

        // Not whole in iCloud any more.
        try setCloudContent(0, of: try await store.recordName(of: id))
        await #expect(throws: StorageError.contentNotLocal(chunks: [3])) {
            try await store.chunksToDownload([1, 3], of: id)
        }
        let late = try vault.makeDownload(file.chunks[3])
        await #expect(throws: StorageError.itemNotFound) { try await store.storeRequested(late, index: 3, of: id) }
        #expect(try vault.names(in: "chunks/\(id.hex)") == ["1"])
    }

    @Test func freeSpaceIsKnown() async throws { #expect(try #require(await sync.freeBytes()) > 0) }
}

extension VaultStore {
    /// Only the rows of content that waits for upload.
    fileprivate func addRows(fileCount: Int, chunksEach: Int, into folder: FileID) throws -> [FileID] {
        let layout = ChunkLayout(chunkSize: chunkSize, plaintextLength: Int64(chunksEach * chunkSize))
        let entries = (0..<fileCount).map { number in
            StoredEntry(
                recordName: Self.newRecordName(),
                entry: CatalogEntry(
                    id: FileID(), parentID: folder, name: "\(number).jpg", kind: .photo, layout: layout,
                    createdAt: now(), modifiedAt: now()))
        }
        try save(entries) { database in
            for stored in entries {
                let file = SQLValue.text(stored.entry.id.hex)
                try database.run(
                    "INSERT INTO contents (file_id, chunk_count, uploaded, last_use) VALUES (?, ?, 0, 1)",
                    [file, .int(Int64(chunksEach))])
                try database.run(
                    """
                    WITH RECURSIVE numbers (n) AS (SELECT 0 UNION ALL SELECT n + 1 FROM numbers WHERE n + 1 < ?)
                    INSERT INTO chunks (file_id, idx, size) SELECT ?, n, 1000 FROM numbers
                    """, [.int(Int64(chunksEach)), file])
            }
        }
        return entries.map(\.entry.id)
    }
}

extension TransferQueueTests {
    /// iCloud has the other chunks, and nothing here says how long they are.
    @Test func shortRestOfLargeFileWaitsForWiFi() async throws {
        let file = try await importFile()
        _ = try vault.query("UPDATE contents SET checked = 1")
        _ = try vault.query("DELETE FROM chunks WHERE idx < 3")
        #expect(try await sync.filesForWiFi(over: 4999).keys.map(\.self) == [file.id])
        #expect(try await sync.filesForWiFi(over: 5000).isEmpty)
        _ = try vault.query("DELETE FROM chunks WHERE idx < 4")
        #expect(try await sync.filesForWiFi(over: 4999).keys.map(\.self) == [file.id])
        #expect(try await sync.filesForWiFi(over: 50_000_000).isEmpty)
    }

    /// The bytes before sealing decide. The exception ends with the upload or with the content.
    @Test func largeFilesWaitForWiFi() async throws {
        let (file, other) = (try await importFile(), try await importFile("b.pdf"))
        let sealed = Int64(Self.length + 5 * ChunkCipher.overhead)
        #expect(try await sync.filesForWiFi(over: 5000).isEmpty)
        #expect(try await sync.filesForWiFi(over: 4999) == [file.id: sealed, other.id: sealed])
        #expect(try await sync.filesForWiFi(over: 4999, among: [file.id]) == [file.id: sealed])
        try await sync.confirmChunk(0, of: file.id)
        #expect(try await sync.filesForWiFi(over: 4999)[file.id] == sealed - Int64(1024 + ChunkCipher.overhead))

        try await sync.allowCellular(for: [file.id, other.id])
        #expect(try await SyncStore(root: vault.root).filesForWiFi(over: 4999).isEmpty)
        let exceptions = "SELECT key FROM meta WHERE key LIKE 'cellular.%' ORDER BY rowid"
        #expect(try vault.query(exceptions) == [file, other].map { [.text("cellular.\($0.id.hex)")] })
        try await store.moveToTrash(other.id)
        try await store.deletePermanently(other.id)
        #expect(try vault.query(exceptions).count == 1)
        for index in 1..<5 { try await sync.confirmChunk(index, of: file.id) }
        let sent = try #require(try await sync.completedEntry(store.recordName(of: file.id), of: file.id))
        try await sync.confirmContent(of: file.id, sent: sent, systemFields: Data())
        #expect(try vault.query(exceptions).isEmpty)
        try await sync.allowCellular(for: [file.id, other.id])
        #expect(try vault.query(exceptions).isEmpty)
    }
}
