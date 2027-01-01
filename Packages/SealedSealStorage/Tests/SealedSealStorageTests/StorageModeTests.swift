import Foundation
import SealedSealCore
import Testing

@testable import SealedSealStorage

/// Automatic, always offline and always online.
@Suite struct StorageModeTests {
    private static let length = 5 * TestVault.chunkSize
    private static let sealedBytes = Int64(5 * (TestVault.chunkSize + ChunkCipher.overhead))
    private static let everything = StorageConfiguration(cacheLimitBytes: 0, keepEverythingLocal: true)

    private let vault: TestVault
    private let store: VaultStore
    private let sync: SyncStore

    init() throws {
        vault = try TestVault()
        store = try vault.create()
        sync = try SyncStore(root: vault.root)
    }

    private func addFile(_ name: String, into folder: FileID? = nil, uploaded: Bool = true) async throws -> FileID {
        let id = try await store.importFile(at: vault.makeSource(name, length: Self.length), into: folder).id
        if uploaded { try await store.markUploaded(id) }
        return id
    }

    private func states(of files: [FileID], in other: VaultStore? = nil) async throws -> [ItemState] {
        var states: [ItemState] = []
        for file in files { states.append(try await (other ?? store).status(of: file).state) }
        return states
    }

    private func mode(of id: FileID) async throws -> (StorageMode, ModeSource) {
        let status = try await store.status(of: id)
        return (status.mode, status.source)
    }

    private static func limit(_ files: Int64) -> StorageConfiguration {
        StorageConfiguration(cacheLimitBytes: files * sealedBytes, keepEverythingLocal: false)
    }

    private func queuedFiles() throws -> [[SQLValue]] { try vault.query("SELECT file_id FROM downloads") }

    // MARK: Changes of the mode

    /// The report of issue #196.
    @Test func offlineFileSetToAutomaticStaysComplete() async throws {
        let video = try await addFile("video.mov")
        try await store.setMode(.alwaysOffline, of: video)
        #expect(try await store.status(of: video) == .offline(.onDevice))
        try await store.setMode(.automatic, of: video)
        #expect(try await store.status(of: video) == ItemStatus(state: .onDevice))
        #expect(try await store.chunkCounts(of: video) == (5, 5))
        #expect(try vault.query("SELECT * FROM modes").isEmpty)
        #expect(try await store.usage().cacheBytes == Self.sealedBytes)
    }

    /// It counts as opened just now, so files opened since it was last read go first.
    @Test(arguments: [false, true]) func fileNoLongerOfflineIsReleasedLast(byMove: Bool) async throws {
        let folder = try await store.createFolder(named: "A", in: nil).id
        let old = [try await addFile("a.jpg", into: folder), try await addFile("b.jpg", into: folder)]
        try await store.setMode(.alwaysOffline, of: folder)
        let recent = [try await addFile("c.jpg"), try await addFile("d.jpg")]
        if byMove {
            for file in old { _ = try await store.move(file, into: nil) }
        } else {
            try await store.setMode(.automatic, of: folder)
        }
        try await store.setConfiguration(Self.limit(2))
        #expect(try await states(of: old + recent) == [.onDevice, .onDevice, .inCloudOnly, .inCloudOnly])
        try await store.setConfiguration(Self.limit(1))
        #expect(try await states(of: old) == [.inCloudOnly, .onDevice])
    }

    @Test func downloadStopsAndItsPartStays() async throws {
        let device = try StatusDevice()
        let file = try await device.receiveFile(content: 1, into: nil)
        try await device.store.setMode(.alwaysOffline, of: file)
        for index in 0..<2 {
            let chunk = try device.vault.makeDownload(Data(count: 1024 + ChunkCipher.overhead))
            try await device.sync.storeDownloaded(chunk, index: index, of: file)
        }
        try await device.store.setMode(.automatic, of: file)
        #expect(try await device.sync.nextDownload() == nil)
        #expect(try await device.store.status(of: file) == ItemStatus(state: .partial(percent: 40)))
        try await device.store.setMode(.alwaysOnline, of: file)
        #expect(try await device.store.status(of: file).state == .inCloudOnly)
        try await device.store.setMode(.alwaysOffline, of: file)
        #expect(try await device.sync.nextDownload()?.chunks == [0, 1, 2, 3, 4])
    }

    @Test func onlineFileIsRemovedAtOnce() async throws {
        let files = [try await addFile("a.jpg"), try await addFile("b.jpg")]
        for mode in [StorageMode.automatic, .alwaysOffline] {
            try await store.setMode(mode, of: files[0])
            #expect(try await states(of: files) == [.onDevice, .onDevice])
        }
        try await store.setMode(.alwaysOnline, of: files[0])
        #expect(
            try await store.status(of: files[0])
                == ItemStatus(state: .inCloudOnly, mode: .alwaysOnline, source: .own))
        #expect(try await states(of: files) == [.inCloudOnly, .onDevice])
        #expect(try vault.names(in: "chunks") == [files[1].hex])
    }

    @Test func releaseDoesNotChangeMode() async throws {
        let files = [try await addFile("a.jpg"), try await addFile("b.jpg")]
        try await store.setMode(.alwaysOffline, of: files[1])
        for file in files { #expect(try await store.release(file) == 0) }
        #expect(try await store.status(of: files[0]) == ItemStatus(state: .inCloudOnly))
        // Kept by its mode.
        #expect(try await store.status(of: files[1]) == .offline(.onDevice))
    }

    // MARK: The mode of a folder

    /// Also when the folder has the mode already.
    @Test(arguments: StorageMode.all, StorageMode.all)
    func folderGivesModeToEverythingInIt(from before: StorageMode, to mode: StorageMode) async throws {
        let folder = try await store.createFolder(named: "A", in: nil).id
        let plain = try await store.createFolder(named: "B", in: folder).id
        let outside = try await store.createFolder(named: "C", in: nil).id
        var (inside, own): ([FileID], [FileID]) = ([plain], [])
        try await store.setMode(before, of: folder)
        for nestedMode in StorageMode.all {
            let nested = try await store.createFolder(named: "D", in: plain).id
            try await store.setMode(nestedMode, of: nested)
            inside.append(nested)
            for parent in [folder, plain, nested] {
                for fileMode in StorageMode.all {
                    let file = try await addFile("a.jpg", into: parent)
                    try await store.setMode(fileMode, of: file)
                    #expect(try await self.mode(of: file).0 == fileMode)
                    inside.append(file)
                }
            }
            let other = try await addFile("b.jpg", into: outside)
            try await store.setMode(nestedMode, of: other)
            own.append(other)
        }

        try await store.setMode(mode, of: folder)
        for id in inside {
            #expect(try await self.mode(of: id) == (mode, mode == .automatic ? .device : .folder(folder)))
        }
        for (id, expected) in zip(own, StorageMode.all) { #expect(try await self.mode(of: id).0 == expected) }
        let rows = (mode == .automatic ? 0 : 1) + 2
        #expect(try vault.query("SELECT count(*) FROM modes") == [[.int(Int64(rows))]])

        // Another mode holds until the next choice for a folder above it.
        let (file, sibling) = (inside[2], inside[3])
        let another: StorageMode = mode == .alwaysOffline ? .alwaysOnline : .alwaysOffline
        try await store.setMode(another, of: file)
        #expect(try await self.mode(of: file) == (another, .own))
        #expect(try await self.mode(of: sibling).0 == mode)
        #expect(try await self.mode(of: folder).0 == mode)
        try await store.setMode(mode, of: folder)
        #expect(try await self.mode(of: file).0 == mode)
    }

    /// The nearest folder with a mode is then the inner one.
    @Test func automaticInnerFolderCoversItsItems() async throws {
        let outer = try await store.createFolder(named: "A", in: nil).id
        let inner = try await store.createFolder(named: "B", in: outer).id
        let files = [try await addFile("a.jpg", into: inner), try await addFile("b.jpg", into: outer)]
        try await store.setMode(.alwaysOffline, of: outer)
        for file in files { try await store.setMode(.alwaysOffline, of: file) }
        try await store.setMode(.automatic, of: inner)
        #expect(try await mode(of: files[0]) == (.automatic, .folder(inner)))
        #expect(try await mode(of: files[1]) == (.alwaysOffline, .own))
    }

    @Test func contentFollowsModeOfFolder() async throws {
        let folder = try await store.createFolder(named: "A", in: nil).id
        let inner = try await store.createFolder(named: "B", in: folder).id
        let safe = [try await addFile("a.jpg", into: folder), try await addFile("b.jpg", into: inner)]
        let waiting = try await addFile("c.jpg", into: inner, uploaded: false)
        for file in safe + [waiting] { try await store.setMode(.alwaysOffline, of: file) }
        try await store.setMode(.automatic, of: folder)
        for file in safe + [waiting] { #expect(try await store.chunkCounts(of: file) == (5, 5)) }

        for file in safe + [waiting] { try await store.setMode(.alwaysOffline, of: file) }
        var reader: ContentReader? = try await store.openContent(safe[1])
        try await store.setMode(.alwaysOnline, of: folder)
        #expect(try await states(of: [safe[0]]) == [.inCloudOnly])
        #expect(try await store.chunkCounts(of: waiting) == (5, 5))
        #expect(try reader?.read(0..<Int64(Self.length)).count == Self.length)
        withExtendedLifetime(reader) {}
        reader = nil
        try await store.markUploaded(waiting)
        try await store.enforceCacheLimit()
        #expect(try await states(of: safe + [waiting]) == [.inCloudOnly, .inCloudOnly, .inCloudOnly])

        try await store.setMode(.automatic, of: safe[0])
        #expect(try queuedFiles().isEmpty)
        try await store.setMode(.alwaysOffline, of: folder)
        #expect(try queuedFiles().count == 3)
    }

    // MARK: Precedence

    @Test func nearestModeWins() async throws {
        let outer = try await store.createFolder(named: "A", in: nil).id
        let inner = try await store.createFolder(named: "B", in: outer).id
        let file = try await addFile("a.jpg", into: inner)
        #expect(try await mode(of: file) == (.automatic, .device))
        try await store.setMode(.alwaysOffline, of: outer)
        #expect(try await mode(of: file) == (.alwaysOffline, .folder(outer)))
        #expect(try await mode(of: outer) == (.alwaysOffline, .own))
        try await store.setMode(.alwaysOnline, of: inner)
        #expect(try await mode(of: file) == (.alwaysOnline, .folder(inner)))
        #expect(try await states(of: [file]) == [.inCloudOnly])
        try await store.setMode(.alwaysOffline, of: file)
        #expect(try await mode(of: file) == (.alwaysOffline, .own))
        #expect(try queuedFiles() == [[.text(file.hex)]])
        // Automatic is a choice too, against the folder.
        try await store.setMode(.automatic, of: file)
        #expect(try await mode(of: file) == (.automatic, .own))
        // Without a mode above it is the default again, and so it follows a later mode of the folder.
        for id in [outer, inner, file] { try await store.setMode(.automatic, of: id) }
        #expect(try vault.query("SELECT * FROM modes").isEmpty)
        try await store.setMode(.alwaysOffline, of: outer)
        #expect(try await mode(of: file) == (.alwaysOffline, .folder(outer)))
    }

    /// The setting is the default of automatic items only.
    @Test func onlineWinsOverKeepingEverything() async throws {
        let folder = try await store.createFolder(named: "A", in: nil).id
        let files = [try await addFile("a.jpg", into: folder), try await addFile("b.jpg", into: folder)]
        try await store.setConfiguration(Self.everything)
        try await store.setMode(.alwaysOnline, of: folder)
        #expect(try await states(of: files) == [.inCloudOnly, .inCloudOnly])
        #expect(try queuedFiles().isEmpty)
        try await store.setMode(.automatic, of: files[0])
        #expect(try await store.status(of: files[0]).isKept)
        #expect(try queuedFiles() == [[.text(files[0].hex)]])
        // Also after a move and in the trash, where it would otherwise be downloaded again.
        _ = try await store.move(files[1], into: nil)
        #expect(try queuedFiles().count == 2)
        _ = try await store.move(files[1], into: folder)
        try await store.moveToTrash(files[1])
        #expect(try queuedFiles() == [[.text(files[0].hex)]])
    }

    @Test func moveAppliesModeOfFolder() async throws {
        let online = try await store.createFolder(named: "A", in: nil).id
        let offline = try await store.createFolder(named: "B", in: nil).id
        try await store.setMode(.alwaysOnline, of: online)
        try await store.setMode(.alwaysOffline, of: offline)
        let file = try await addFile("a.jpg", into: offline)
        _ = try await store.move(file, into: online)
        #expect(try await states(of: [file]) == [.inCloudOnly])
        _ = try await store.move(file, into: offline)
        #expect(try queuedFiles() == [[.text(file.hex)]])
        try await store.moveToTrash(file)
        #expect(try queuedFiles().isEmpty)
    }

    /// Another device has moved the file out of the folder that keeps it here.
    @Test func moveOnAnotherDeviceFollowsSameRules() async throws {
        let folder = try await store.createFolder(named: "A", in: nil).id
        let online = try await store.createFolder(named: "B", in: nil).id
        try await store.setMode(.alwaysOffline, of: folder)
        try await store.setMode(.alwaysOnline, of: online)
        let files = [try await addFile("a.jpg", into: folder), try await addFile("b.jpg", into: folder)]
        let recent = try await addFile("c.jpg")
        for (file, parent) in [(files[0], nil), (files[1], online)] {
            var entry = try await store.item(file)
            (entry.parentID, entry.modifiedAt) = (parent, entry.modifiedAt + 1)
            let name = try await store.recordName(of: file)
            let sealed = try CatalogCipher(vaultKey: vault.vaultKey).seal(entry, recordName: name)
            let received = ReceivedEntry(name: name, sealed: sealed, content: 1, systemFields: Data([1]))
            try await sync.receive(ReceivedPage(changes: .catalog(entries: [received], header: nil), token: Data([1])))
        }
        _ = try await store.applyInbox()
        #expect(try await states(of: files + [recent]) == [.onDevice, .inCloudOnly, .onDevice])
        try await store.setConfiguration(Self.limit(1))
        #expect(try await states(of: files + [recent]) == [.onDevice, .inCloudOnly, .inCloudOnly])
    }

    // MARK: Nothing is lost

    @Test func onlineFileWaitsForConfirmation() async throws {
        let file = try await addFile("a.jpg", uploaded: false)
        try await store.setMode(.alwaysOnline, of: file)
        for index in 0..<5 { try await sync.confirmChunk(index, of: file) }
        try await store.enforceCacheLimit()
        #expect(try await store.chunkCounts(of: file) == (5, 5))
        try await store.markUploaded(file)
        #expect(try await states(of: [file]) == [.inCloudOnly])
    }

    @Test func onlineFileStaysWhenICloudMayHaveLostIt() async throws {
        let file = try await addFile("a.jpg")
        try await sync.suspendConfirmations()
        try await store.setMode(.alwaysOnline, of: file)
        #expect(try await store.chunkCounts(of: file) == (5, 5))
        try await sync.zoneLost(.chunks)
        try await store.enforceCacheLimit()
        #expect(try await store.chunkCounts(of: file) == (5, 5))
    }

    @Test func openOnlineFileStaysUntilClosed() async throws {
        let file = try await addFile("a.jpg")
        let (removals, removal) = AsyncStream.makeStream(of: Void.self)
        await store.setOnCacheRelease { removal.yield() }
        var reader: ContentReader? = try await store.openContent(file)
        try await store.setMode(.alwaysOnline, of: file)
        try await store.enforceCacheLimit()
        #expect(try reader?.read(0..<Int64(Self.length)).count == Self.length)
        withExtendedLifetime(reader) {}
        reader = nil
        for await _ in removals { break }
        #expect(try await states(of: [file]) == [.inCloudOnly])
    }

    /// Readers of another handle, also in another process, cannot be seen from here.
    @Test func onlineFileStaysWhileAnotherHandleIsOpen() async throws {
        let file = try await addFile("a.jpg")
        let other = try vault.open()
        try await store.setMode(.alwaysOnline, of: file)
        #expect(try await states(of: [file]) == [.onDevice])
        await other.close()
        try await store.enforceCacheLimit()
        #expect(try await states(of: [file]) == [.inCloudOnly])
    }

    /// The damaged folder has another mode than the one above it, which the file must not get.
    @Test func fileUnderDamagedFolderStays() async throws {
        let outer = try await store.createFolder(named: "A", in: nil).id
        let damaged = try await store.createFolder(named: "B", in: outer).id
        let inner = try await store.createFolder(named: "C", in: damaged).id
        try await store.setMode(.alwaysOnline, of: outer)
        try await store.setMode(.automatic, of: damaged)
        let files = [try await addFile("a.jpg", into: inner), try await addFile("b.jpg", into: inner)]
        let name = try await store.recordName(of: damaged)
        await store.close()
        _ = try vault.query("UPDATE entries SET sealed = x'01' WHERE record_name = ?", [.text(name)])
        let reopened = try vault.open()
        #expect(await reopened.unreadableEntryCount == 1)
        #expect(try vault.names(in: "chunks").count == 2)
        // Its own mode is certain.
        try await reopened.setMode(.alwaysOnline, of: files[0])
        #expect(try vault.names(in: "chunks") == [files[1].hex])
    }

    // MARK: Free space

    @Test func littleFreeSpaceReducesCache() async throws {
        let files = [try await addFile("a.jpg"), try await addFile("b.jpg"), try await addFile("c.jpg")]
        let waiting = try await addFile("d.jpg", uploaded: false)
        try await store.setMode(.alwaysOffline, of: files[0])
        _ = try await store.openContent(files[1])
        await store.close()

        func open(free: Int64, keepEverythingLocal: Bool = false) throws -> VaultStore {
            try VaultStore.open(
                at: vault.root, vaultKey: vault.vaultKey,
                configuration: StorageConfiguration(
                    cacheLimitBytes: 1_000_000, keepEverythingLocal: keepEverythingLocal, minimumFreeBytes: 100_000),
                environment: StorageEnvironment(
                    fileSystem: FaultyFileSystem(availableCapacity: free), chunkSize: TestVault.chunkSize))
        }
        let here: [ItemState] = [.onDevice, .onDevice, .onDevice, .onlyOnThisDevice]
        for (free, keepEverythingLocal) in [(100_000, false), (0, true)] {
            let store = try open(free: Int64(free), keepEverythingLocal: keepEverythingLocal)
            #expect(try await states(of: files + [waiting], in: store) == here)
            await store.close()
        }
        // One file is enough, and it is the least recently opened one.
        let low = try open(free: 99_999)
        #expect(
            try await states(of: files + [waiting], in: low) == [.onDevice, .onDevice, .inCloudOnly, .onlyOnThisDevice])
        await low.close()
        let full = try open(free: 0)
        #expect(
            try await states(of: files + [waiting], in: full)
                == [.onDevice, .inCloudOnly, .inCloudOnly, .onlyOnThisDevice])
    }

    // MARK: Migration

    @Test func versionFourIsMigrated() async throws {
        let pinned = try await store.createFolder(named: "A", in: nil).id
        let files = [
            try await addFile("a.jpg", into: pinned), try await addFile("b.jpg"), try await addFile("c.jpg"),
        ]
        await store.close()
        _ = try vault.query("DROP TABLE modes")
        _ = try vault.query("CREATE TABLE pins (file_id TEXT NOT NULL PRIMARY KEY) STRICT")
        _ = try vault.query("INSERT INTO pins VALUES (?)", [.text(pinned.hex)])
        // The user has turned the switch off and the content waited to be removed.
        _ = try vault.query(
            "UPDATE contents SET release_when_uploaded = 1 WHERE file_id = ?", [.text(files[1].hex)])
        _ = try vault.query("DROP TABLE old_thumbnails")
        _ = try vault.query("ALTER TABLE outbox DROP COLUMN choice")
        _ = try vault.query("PRAGMA user_version = 4")
        let tables = [
            "* FROM entries", "* FROM chunks", "sequence, kind, key, operation FROM outbox", "* FROM downloads",
        ]
        let before = try tables.map { try vault.query("SELECT \($0) ORDER BY 1, 2") }

        let migrated = try vault.open()
        #expect(try await migrated.status(of: pinned) == .offline(.onDevice))
        #expect(try await migrated.status(of: files[0]) == .offline(.onDevice, by: pinned))
        for file in files[1...] { #expect(try await migrated.status(of: file) == ItemStatus(state: .onDevice)) }
        #expect(try tables.map { try vault.query("SELECT \($0) ORDER BY 1, 2") } == before)
        #expect(try vault.query("SELECT 1 FROM contents WHERE release_when_uploaded = 1").isEmpty)
        #expect(try vault.query("PRAGMA user_version") == [[.int(Int64(Schema.version))]])
    }

    // MARK: Large vault

    /// Every opened file and every few downloaded chunks look for content to remove.
    @Test func modesOfLargeVaultAreFast() async throws {
        let folder = try await store.createFolder(named: "A", in: nil).id
        let inner = try await store.createFolder(named: "B", in: folder).id
        let online = try await store.createFolder(named: "C", in: nil).id
        try await store.addDownloadedFiles(count: 10_000, chunksEach: 5, chunkBytes: 1000, into: inner)
        try await store.setConfiguration(StorageConfiguration(cacheLimitBytes: 1 << 40, keepEverythingLocal: false))
        try await store.setMode(.alwaysOnline, of: online)
        try await store.setMode(.alwaysOffline, of: folder)
        let clock = ContinuousClock()
        var (enforcing, changing): ([Duration], [Duration]) = ([], [])
        for _ in 0..<5 {
            enforcing.append(try await clock.measure { try await store.enforceCacheLimit() })
            for mode in [StorageMode.automatic, .alwaysOffline] {
                changing.append(try await clock.measure { try await store.setMode(mode, of: folder) })
            }
        }
        #expect(try vault.query("SELECT count(*) FROM chunks") == [[.int(50_000)]])
        // With a mode of every file.
        _ = try vault.query("INSERT INTO modes SELECT file_id, 1 FROM contents")
        let clearing = try await clock.measure { try await store.setMode(.alwaysOnline, of: folder) }
        #expect(try vault.query("SELECT count(*) FROM modes") == [[.int(2)]])
        let best = (try #require(enforcing.min()), try #require(changing.min()))
        print("196: 10,000 files, looking for content to remove \(best.0), change of a mode \(best.1)")
        print("209: 10,000 files with own modes get the one of their folder \(clearing)")
        // Generous, because next to other tests it takes longer.
        #expect(best.0 < .seconds(1) && best.1 < .seconds(3) && clearing < .seconds(20))
    }
}

extension StorageMode {
    fileprivate static let all = [automatic, alwaysOffline, alwaysOnline]
}
