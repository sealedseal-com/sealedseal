import Foundation
import SealedSealCore
import Synchronization
import Testing

@testable import SealedSealStorage

@Suite struct CacheTests {
    /// Files in these tests have 10 chunks unless said otherwise.
    private static let length = 10 * TestVault.chunkSize
    private static let sealedBytes = Int64(10 * (TestVault.chunkSize + ChunkCipher.overhead))

    private let vault: TestVault

    init() async throws {
        vault = try TestVault()
        await (try vault.create()).close()
    }

    // MARK: Limit

    @Test func oldestContentIsReleasedFirst() async throws {
        let store = try open()
        let files = try await importFiles(["a.jpg", "b.jpg", "c.jpg"], to: store)
        _ = try await store.openContent(files[0].id)
        try await store.setConfiguration(Self.limit(2 * Self.sealedBytes))
        #expect(try await states(of: files, in: store) == [.onDevice, .inCloudOnly, .onDevice])
        #expect(try vault.names(in: "chunks") == [files[0], files[2]].map(\.id.hex).sorted())
    }

    @Test func limitIsAppliedOnlyWhenExceeded() async throws {
        let store = try open(limit: 2 * Self.sealedBytes)
        let files = try await importFiles(["a.jpg", "b.jpg"], to: store)
        #expect(try await states(of: files, in: store) == [.onDevice, .onDevice])
        // The limit is exceeded by the third one, once it is uploaded.
        let third = try await importFiles(["c.jpg"], to: store, uploaded: false)
        #expect(try await states(of: files + third, in: store) == [.onDevice, .onDevice, .onlyOnThisDevice])
        try await store.markUploaded(third[0].id)
        #expect(try await states(of: files + third, in: store) == [.inCloudOnly, .onDevice, .onDevice])
    }

    @Test func limitIsAppliedWhenOpeningVault() async throws {
        let store = try open()
        let files = try await importFiles(["a.jpg", "b.jpg"], to: store)
        await store.close()

        let reopened = try open(limit: Self.sealedBytes)
        #expect(try await states(of: files, in: reopened) == [.inCloudOnly, .onDevice])
    }

    /// Downloading into a full cache makes room, but not at the expense of the file being read.
    @Test func downloadedChunkReleasesOlderContent() async throws {
        let store = try open(limit: Self.sealedBytes)
        let old = try await importFiles(["a.jpg"], to: store, uploaded: false)[0]
        let sealed = try Data(contentsOf: vault.root.appending(path: "chunks/\(old.id.hex)/4"))
        try await store.markUploaded(old.id)
        try await store.release(old.id)
        let recent = try await importFiles(["b.jpg"], to: store)[0]

        let reader = try await store.openContent(old.id)
        #expect(try await states(of: [old, recent], in: store) == [.inCloudOnly, .onDevice])
        #expect(try await store.requestDownload(of: old.id, priority: .opened))
        try await SyncStore(root: vault.root).storeDownloaded(vault.makeDownload(sealed), index: 4, of: old.id)
        #expect(try await store.verifyDownloaded(limit: 1) == 1)
        #expect(
            try await states(of: [old, recent], in: store)
                == [.downloading(percent: 10), .inCloudOnly])
        #expect(reader.missingChunks(in: 4096..<5120).isEmpty)
    }

    @Test func notUploadedContentIsNeverReleased() async throws {
        let store = try open(limit: 0)
        let files = try await importFiles(["a.jpg", "b.jpg", "c.jpg"], to: store, uploaded: false)
        for file in files {
            await #expect(throws: StorageError.notInCloudYet(files: 1)) { try await store.release(file.id) }
        }
        try await store.enforceCacheLimit()
        #expect(try await store.status(of: files[0].id).isWaitingForUpload)
        await store.close()
        for file in files { #expect(try await vault.storedPlaintext(file).count == Self.length) }
        // Opening the vault with the limit does not remove them either.
        #expect(try await states(of: files, in: open(limit: 0)) == Array(repeating: .onlyOnThisDevice, count: 3))
    }

    @Test func pinnedContentIsNeverReleased() async throws {
        let store = try open(limit: 0)
        let files = try await importFiles(["a.jpg"], to: store, uploaded: false)
        try await store.setMode(.alwaysOffline, of: files[0].id)
        try await store.markUploaded(files[0].id)
        #expect(try await store.status(of: files[0].id) == ItemStatus.offline(.onDevice))
        #expect(try await store.usage().cacheBytes == 0)
    }

    @Test func openContentIsNotReleased() async throws {
        let store = try open()
        let files = try await importFiles(["a.jpg"], to: store)
        var reader: ContentReader? = try await store.openContent(files[0].id)
        try await store.setConfiguration(Self.limit(0))
        try await store.release(files[0].id)
        #expect(try reader?.read(0..<Int64(Self.length)).count == Self.length)
        reader = nil

        let deadline = ContinuousClock.now + .seconds(5)
        while try await store.status(of: files[0].id).state != .inCloudOnly, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await store.status(of: files[0].id).state == .inCloudOnly)
    }

    /// Nobody asked for it, so the interface has to be told. Nothing is said when nothing was removed.
    @Test func releaseByLimitIsAnnounced() async throws {
        let store = try open()
        let files = try await importFiles(["a.jpg", "b.jpg"], to: store)
        let count = Mutex(0)
        await store.setOnCacheRelease { count.withLock { $0 += 1 } }
        try await store.enforceCacheLimit()
        #expect(count.withLock(\.self) == 0)
        try await store.setConfiguration(Self.limit(Self.sealedBytes))
        #expect(try await states(of: files, in: store) == [.inCloudOnly, .onDevice])
        #expect(count.withLock(\.self) == 1)

        // After the last reader is gone.
        let (releases, release) = AsyncStream.makeStream(of: Void.self)
        await store.setOnCacheRelease { release.yield() }
        var reader: ContentReader? = try await store.openContent(files[1].id)
        try await store.setConfiguration(Self.limit(0))
        #expect(try await store.status(of: files[1].id).state == .onDevice)
        withExtendedLifetime(reader) {}
        reader = nil
        for await _ in releases { break }
        #expect(try await store.status(of: files[1].id).state == .inCloudOnly)
    }

    // MARK: Other handles of the same vault

    @Test func readerOfAnotherHandleKeepsItsContent() async throws {
        let first = try open()
        let files = try await importFiles(["a.jpg", "b.jpg"], to: first)
        let reader = try await first.openContent(files[0].id)

        let second = try open(limit: 0)
        #expect(try await states(of: files, in: second) == [.onDevice, .onDevice])
        // Each of these applies the limit too.
        _ = try await second.openContent(files[1].id)
        try await second.setConfiguration(Self.limit(1))
        #expect(try await states(of: files, in: second) == [.onDevice, .onDevice])
        #expect(try reader.read(0..<Int64(Self.length)).count == Self.length)

        // A refused attempt must not cost the second one its own protection.
        try await first.setConfiguration(Self.limit(0))
        #expect(try await states(of: files, in: first) == [.onDevice, .onDevice])

        await first.close()
        try await second.enforceCacheLimit()
        #expect(try await states(of: files, in: second) == [.inCloudOnly, .inCloudOnly])
        #expect(try vault.names(in: "chunks").isEmpty)
        // After its own release of content it is still protected from others.
        let more = try await importFiles(["c.jpg"], to: second, uploaded: false)
        try await second.setConfiguration(Self.limit(1_000_000))
        try await second.markUploaded(more[0].id)
        _ = try open(limit: 0)
        #expect(try await states(of: more, in: second) == [.onDevice])
    }

    /// The reader outlives its store, which was not closed.
    @Test func readerWithoutItsStoreKeepsItsContent() async throws {
        var first: VaultStore? = try open()
        let files = try await importFiles(["a.jpg"], to: #require(first))
        var reader: ContentReader? = try await first?.openContent(files[0].id)
        first = nil

        let second = try open(limit: 0)
        #expect(try reader?.read(0..<Int64(Self.length)).count == Self.length)
        reader = nil
        try await second.enforceCacheLimit()
        #expect(try await states(of: files, in: second) == [.inCloudOnly])
    }

    @Test func failedOpeningDoesNotBlockTheLimit() async throws {
        let store = try open()
        let files = try await importFiles(["a.jpg"], to: store)
        #expect(throws: StorageError.wrongVaultKey) {
            try VaultStore.open(at: vault.root, vaultKey: TestVault().vaultKey, configuration: Self.limit(0))
        }
        try await store.setConfiguration(Self.limit(0))
        #expect(try await states(of: files, in: store) == [.inCloudOnly])
    }

    #if os(macOS)
    /// A process being started has the files of this one until it runs its own program. It must not keep the lock of a
    /// handle that is already gone. In a process of its own, because the copy would also have the locks of other tests.
    @Test func startingProcessDoesNotKeepTheLock() async throws {
        try FileManager.default.createDirectory(
            at: vault.root.appending(path: "chunks"), withIntermediateDirectories: true)
        let path = vault.root.appending(path: "chunks").path
        await #expect(processExitsWith: .success) { [path = path as String] in
            let directory = URL(filePath: path)
            var first = HandleLock(directory)
            let second = try #require(HandleLock(directory))
            #expect(first != nil && second.whileAlone { true } == nil)

            // Swift does not offer `fork`. The copy only waits here, exactly between `fork` and `exec`.
            let symbol = try #require(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "fork"))
            let fork = unsafeBitCast(symbol, to: (@convention(c) () -> pid_t).self)
            let child = fork()
            if child == 0 { while true { pause() } }
            try #require(child > 0)
            defer {
                kill(child, SIGKILL)
                waitpid(child, nil, 0)
            }
            first = nil
            #expect(second.whileAlone { true } == true)
        }
    }

    @Test func readerKeepsItsContentFromAnotherProcess() async throws {
        let store = try open()
        let files = try await importFiles(["a.jpg"], to: store)
        let reader = try await store.openContent(files[0].id)
        let path = vault.root.path
        await #expect(processExitsWith: .success) { [path = path as String] in
            let url = URL(filePath: path)
            let header = try #require(try VaultStore.storedHeader(at: url))
            let other = try VaultStore.open(
                at: url, vaultKey: header.unlock(password: TestVault.password),
                configuration: StorageConfiguration(cacheLimitBytes: 0, keepEverythingLocal: false))
            try await other.enforceCacheLimit()
        }
        #expect(try reader.read(0..<Int64(Self.length)).count == Self.length)
        #expect(try await states(of: files, in: store) == [.onDevice])
    }
    #endif

    @Test func unreadableEntryKeepsContent() async throws {
        let store = try open()
        let files = try await importFiles(["a.jpg", "b.jpg"], to: store)
        let damagedName = try await store.recordName(of: files[0].id)
        await store.close()
        // The entry of the first file is damaged, so it is not known whether some folder keeps the file pinned.
        _ = try vault.query("UPDATE entries SET sealed = x'01' WHERE record_name = ?", [.text(damagedName)])
        let reopened = try open(limit: 0)
        #expect(await reopened.unreadableEntryCount == 1)
        #expect(try vault.names(in: "chunks") == [files[0].id.hex])
        #expect(try await reopened.usage().cacheBytes == 0)
    }

    /// The pin of a folder must not stop working because an entry above the file is damaged.
    @Test func unreadableFolderKeepsContentWhileSomethingIsPinned() async throws {
        let store = try open()
        let pinned = try await store.createFolder(named: "A", in: nil)
        let damaged = try await store.createFolder(named: "B", in: pinned.id)
        let inner = try await store.createFolder(named: "C", in: damaged.id)
        let files = try await importFiles(["a.jpg", "b.jpg"], to: store, into: inner.id)
        let outside = try await importFiles(["c.jpg"], to: store)
        try await store.setMode(.alwaysOffline, of: pinned.id)
        let damagedName = try await store.recordName(of: damaged.id)
        await store.close()
        _ = try vault.query("UPDATE entries SET sealed = x'01' WHERE record_name = ?", [.text(damagedName)])

        let reopened = try open(limit: 0)
        #expect(await reopened.unreadableEntryCount == 1)
        #expect(try await states(of: files + outside, in: reopened) == [.onDevice, .onDevice, .inCloudOnly])
        #expect(try await reopened.usage().cacheBytes == 0)
        // In the trash no pin counts, whatever is above.
        try await reopened.moveToTrash(files[0].id)
        #expect(try await states(of: files, in: reopened) == [.inCloudOnly, .onDevice])
        try await reopened.setMode(.automatic, of: pinned.id)
        #expect(try await states(of: files, in: reopened) == [.inCloudOnly, .inCloudOnly])
    }

    /// A folder deleted on another device leaves files whose parent will never appear.
    @Test func missingFolderDoesNotKeepContent() async throws {
        let store = try open()
        let folder = try await store.createFolder(named: "A", in: nil)
        try await store.setMode(.alwaysOffline, of: folder.id)
        let file = try await importFiles(["a.jpg"], to: store, into: folder.id)[0]
        let orphan = try await importFiles(["b.jpg"], to: store)[0]
        try await store.setParent(FileID(), of: orphan.id)
        try await store.setConfiguration(Self.limit(0))
        #expect(try await states(of: [file, orphan], in: store) == [.onDevice, .inCloudOnly])
    }

    @Test func keepEverythingLocalReleasesNothing() async throws {
        let store = try open(limit: 0, keepEverythingLocal: true)
        let files = try await importFiles(["a.jpg", "b.jpg"], to: store)
        try await store.release(files[0].id)
        #expect(try await store.status(of: files[0].id) == ItemStatus(state: .onDevice, isKept: true))
        #expect(try await states(of: files, in: store) == [.onDevice, .onDevice])
        #expect(try await store.contentToDownload().isEmpty)

        try await loseChunks([3], of: files[1], in: store)
        #expect(try await store.contentToDownload() == [files[1].id])
        try await store.setConfiguration(Self.limit(1_000_000))
        #expect(try await store.contentToDownload().isEmpty)
    }

    @Test func manyFilesFitTheLimit() async throws {
        let store = try open()
        let folder = try await store.createFolder(named: "A", in: nil)
        try await store.addDownloadedFiles(count: 5000, chunksEach: 3, chunkBytes: 1000, into: folder.id)
        #expect(try await store.usage().cacheBytes == 15_000_000)
        let start = ContinuousClock.now
        try await store.setConfiguration(Self.limit(3_000_000))
        // Generous; it takes a fraction of a second.
        #expect(ContinuousClock.now - start < .seconds(20))
        #expect(try await store.usage().cacheBytes == 3_000_000)
        #expect(
            try vault.query("SELECT min(last_use), count(DISTINCT file_id) FROM contents JOIN chunks USING (file_id)")
                == [[.int(4001), .int(1000)]])
    }

    // MARK: Folders

    @Test func movingOutOfPinnedFolderAppliesLimit() async throws {
        let store = try open(limit: 0)
        let folder = try await store.createFolder(named: "A", in: nil)
        let inner = try await store.createFolder(named: "B", in: folder.id)
        try await store.setMode(.alwaysOffline, of: folder.id)
        let files = try await importFiles(["a.jpg", "b.jpg"], to: store, into: inner.id)
        #expect(try await states(of: files, in: store) == [.onDevice, .onDevice])
        _ = try await store.move(inner.id, into: nil)
        #expect(try await states(of: files, in: store) == [.inCloudOnly, .inCloudOnly])
    }

    @Test func folderModeCoversNewAndNestedFiles() async throws {
        let store = try open()
        let folder = try await store.createFolder(named: "A", in: nil)
        let inner = try await store.createFolder(named: "B", in: folder.id)
        try await store.setMode(.alwaysOffline, of: folder.id)
        let file = try await importFiles(["a.jpg"], to: store, into: inner.id)[0]
        #expect(try await store.status(of: file.id).isKept)
        #expect(try await store.status(of: inner.id).isKept)
        _ = try await store.move(file.id, into: nil)
        #expect(try await !store.status(of: file.id).isKept)
    }

    @Test func releasingFolderKeepsOfflineFiles() async throws {
        let store = try open()
        let folder = try await store.createFolder(named: "A", in: nil)
        let files = try await importFiles(["a.jpg", "b.jpg"], to: store, into: folder.id)
        let outside = try await importFiles(["c.jpg"], to: store)
        try await store.setMode(.alwaysOffline, of: files[0].id)
        #expect(try await store.release(folder.id) == 0)
        #expect(try await states(of: files + outside, in: store) == [.onDevice, .inCloudOnly, .onDevice])
        #expect(try await store.status(of: folder.id) == ItemStatus(state: .partial(percent: 50)))
    }

    // MARK: Release

    @Test func releaseFreesSpaceAtOnce() async throws {
        let store = try open()
        let file = try await importFiles(["a.jpg"], to: store)[0]
        try await store.release(file.id)
        #expect(try await store.status(of: file.id) == ItemStatus(state: .inCloudOnly))
        #expect(try vault.names(in: "chunks").isEmpty)
        #expect(try await store.children(of: nil) == [file])
    }

    @Test func interruptedReleaseIsFinishedOnOpen() async throws {
        let store = try open()
        let file = try await importFiles(["a.jpg"], to: store)[0]
        await store.close()

        let counter = FaultyFileSystem()
        await (try open(fileSystem: counter)).close()
        let faulty = FaultyFileSystem(.crash(atOperation: counter.operationCount + 1))
        // Not closed, exactly as after a kill.
        try await open(fileSystem: faulty).release(file.id)
        #expect(try vault.names(in: "chunks") == [file.id.hex])

        #expect(try await open().status(of: file.id).state == .inCloudOnly)
        #expect(try vault.names(in: "chunks").isEmpty)
    }

    // MARK: Status and usage

    @Test func partialContentHasPartialStatus() async throws {
        let store = try open()
        let file = try await importFiles(["a.jpg"], to: store, length: 5 * TestVault.chunkSize)[0]
        try await loseChunks([0, 2, 4], of: file, in: store)
        #expect(try await store.status(of: file.id).state == .partial(percent: 40))
        #expect(try await store.contentToDownload().isEmpty)
        try await store.setMode(.alwaysOffline, of: file.id)
        #expect(try await store.contentToDownload() == [file.id])
    }

    @Test func lostUnsentContentIsMissing() async throws {
        let store = try open()
        let folder = try await store.createFolder(named: "A", in: nil)
        let files = try await importFiles(["a.jpg", "b.jpg"], to: store, into: folder.id, uploaded: false)
        // One lost chunk is enough, the file can no longer be put together.
        try await loseChunks([3], of: files[0], in: store)
        #expect(try await states(of: files, in: store) == [.missing, .onlyOnThisDevice])
        #expect(try await store.status(of: folder.id).state == .missing)
        try await loseChunks([0, 1, 2, 4, 5, 6, 7, 8, 9], of: files[0], in: store)
        #expect(try await states(of: files, in: store) == [.missing, .onlyOnThisDevice])
        #expect(try await store.status(of: folder.id).state == .missing)
        // It is not in iCloud, so there is nothing to download.
        try await store.setMode(.alwaysOffline, of: folder.id)
        #expect(try await store.contentToDownload().isEmpty)
    }

    @Test func folderStatusCountsOnlyLiveFiles() async throws {
        let store = try open()
        let folder = try await store.createFolder(named: "A", in: nil)
        #expect(try await store.status(of: folder.id).state == .onDevice)
        let files = try await importFiles(["a.jpg", "b.jpg"], to: store, into: folder.id)
        try await store.release(files[0].id)
        #expect(try await store.status(of: folder.id).state == .partial(percent: 50))
        try await store.moveToTrash(files[0].id)
        #expect(try await store.status(of: folder.id).state == .onDevice)
        try await store.release(folder.id)
        #expect(try await store.status(of: folder.id).state == .inCloudOnly)
    }

    @Test func usageAddsUp() async throws {
        let store = try open()
        let files = try await importFiles(["a.jpg", "b.jpg"], to: store)
        _ = try await importFiles(["c.jpg"], to: store, uploaded: false, length: 100)
        try await store.setMode(.alwaysOffline, of: files[0].id)
        let waiting = Int64(100 + ChunkCipher.overhead)
        #expect(
            try await store.usage()
                == StorageUsage(
                    vaultBytes: Int64(2 * Self.length + 100), readableLocalBytes: Int64(2 * Self.length + 100),
                    localBytes: 2 * Self.sealedBytes + waiting,
                    offlineBytes: Self.sealedBytes, cacheBytes: Self.sealedBytes, waitingForUploadBytes: waiting))
        try await store.moveToTrash(files[1].id)
        #expect(try await store.usage().vaultBytes == Int64(2 * Self.length + 100))
        try await store.release(files[1].id)
        #expect(try await store.usage().readableLocalBytes == Int64(Self.length + 100))
    }

    @Test func modesSurviveReopening() async throws {
        let store = try open()
        let file = try await importFiles(["a.jpg"], to: store)[0]
        let before = try vault.query("SELECT * FROM outbox")
        try await store.setMode(.alwaysOffline, of: file.id)
        try await store.setMode(.alwaysOffline, of: file.id)
        #expect(try vault.query("SELECT * FROM outbox") == before)
        await store.close()
        #expect(try await open().status(of: file.id).isKept)
    }

    @Test func unknownItemAndClosedVaultAreRefused() async throws {
        let store = try open()
        let folder = try await store.createFolder(named: "A", in: nil)
        await #expect(throws: StorageError.itemNotFound) { try await store.setMode(.alwaysOffline, of: FileID()) }
        await #expect(throws: StorageError.itemNotFound) { try await store.release(FileID()) }
        await #expect(throws: StorageError.itemNotFound) { try await store.status(of: FileID()) }
        await store.close()
        await #expect(throws: StorageError.closed) { try await store.setMode(.alwaysOffline, of: folder.id) }
        await #expect(throws: StorageError.closed) { try await store.release(folder.id) }
        await #expect(throws: StorageError.closed) { try await store.status(of: folder.id) }
        await #expect(throws: StorageError.closed) { try await store.usage() }
        await #expect(throws: StorageError.closed) { try await store.contentToDownload() }
        await #expect(throws: StorageError.closed) { try await store.setConfiguration(Self.limit(0)) }
    }
}

// MARK: - Helpers

extension CacheTests {
    private static func limit(_ bytes: Int64) -> StorageConfiguration {
        StorageConfiguration(cacheLimitBytes: bytes, keepEverythingLocal: false)
    }

    private func open(
        limit: Int64 = 1_000_000, keepEverythingLocal: Bool = false, fileSystem: any FileSystem = PosixFileSystem()
    ) throws -> VaultStore {
        try VaultStore.open(
            at: vault.root, vaultKey: vault.vaultKey,
            configuration: StorageConfiguration(cacheLimitBytes: limit, keepEverythingLocal: keepEverythingLocal),
            environment: StorageEnvironment(fileSystem: fileSystem, chunkSize: TestVault.chunkSize))
    }

    private func importFiles(
        _ names: [String], to store: VaultStore, into parent: FileID? = nil, uploaded: Bool = true,
        length: Int = Self.length
    ) async throws -> [CatalogEntry] {
        var entries: [CatalogEntry] = []
        for name in names {
            let entry = try await store.importFile(at: vault.makeSource(name, length: length), into: parent)
            if uploaded { try await store.markUploaded(entry.id) }
            entries.append(entry)
        }
        return entries
    }

    private func states(of entries: [CatalogEntry], in store: VaultStore) async throws -> [ItemState] {
        var states: [ItemState] = []
        for entry in entries { states.append(try await store.status(of: entry.id).state) }
        return states
    }

    /// Deletes the files; opening the content then notices it.
    private func loseChunks(_ indexes: [Int], of entry: CatalogEntry, in store: VaultStore) async throws {
        for index in indexes {
            try FileManager.default.removeItem(at: vault.root.appending(path: "chunks/\(entry.id.hex)/\(index)"))
        }
        _ = try await store.openContent(entry.id)
    }
}

extension VaultStore {
    /// Also a parent that does not exist, as after concurrent changes on two devices.
    fileprivate func setParent(_ parent: FileID, of id: FileID) throws {
        _ = try update(storedEntry(id)) { $0.parentID = parent }
    }

    /// Only the rows, `last_use` counts from 1.
    func addDownloadedFiles(
        count: Int, chunksEach: Int, chunkBytes: Int64, into folder: FileID
    ) throws {
        let layout = ChunkLayout(chunkSize: chunkSize, plaintextLength: Int64(chunksEach * chunkSize))
        let time = now()
        let entries = (0..<count).map { number in
            StoredEntry(
                recordName: Self.newRecordName(),
                entry: CatalogEntry(
                    id: FileID(), parentID: folder, name: "\(number).jpg", kind: .photo, layout: layout,
                    createdAt: time, modifiedAt: time))
        }
        try save(entries) { database in
            for (number, stored) in entries.enumerated() {
                let file = SQLValue.text(stored.entry.id.hex)
                try database.run(
                    "INSERT INTO contents (file_id, chunk_count, uploaded, checked, last_use) VALUES (?, ?, 1, 1, ?)",
                    [file, .int(Int64(chunksEach)), .int(Int64(number + 1))])
                for index in 0..<chunksEach {
                    try database.run(
                        "INSERT INTO chunks (file_id, idx, size) VALUES (?, ?, ?)",
                        [file, .int(Int64(index)), .int(chunkBytes)])
                }
            }
        }
    }
}
