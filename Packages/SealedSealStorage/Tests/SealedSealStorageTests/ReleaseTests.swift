import Foundation
import SealedSealCore
import Testing

@testable import SealedSealStorage

/// Releases of content that is not, or not any more, safely in iCloud.
@Suite struct ReleaseTests {
    private static let length = 3 * TestVault.chunkSize

    private let vault: TestVault
    private let store: VaultStore
    private let sync: SyncStore

    init() throws {
        vault = try TestVault()
        store = try vault.create()
        sync = try SyncStore(root: vault.root)
    }

    private func importFiles(_ names: [String], into folder: FileID? = nil) async throws -> [FileID] {
        var files: [FileID] = []
        for name in names {
            files.append(try await store.importFile(at: vault.makeSource(name, length: Self.length), into: folder).id)
        }
        return files
    }

    private func states(of files: [FileID], in store: VaultStore) async throws -> [ItemState] {
        var states: [ItemState] = []
        for file in files { states.append(try await store.status(of: file).state) }
        return states
    }

    @Test func fileNotInCloudCannotBeReleased() async throws {
        let file = try await importFiles(["a.jpg"])[0]
        try await store.pin(file)
        // Sent chunks are not enough without the entry that says so.
        for index in 0..<3 { try await sync.confirmChunk(index, of: file) }
        await #expect(throws: StorageError.notInCloudYet(files: 1)) { try await store.release(file) }
        #expect(try await store.status(of: file) == ItemStatus(state: .onlyOnThisDevice, pin: .own))
        #expect(try await store.openContent(file).read(0..<Int64(Self.length)).count == Self.length)
        // The refused release does not wait for the confirmation.
        try await store.markUploaded(file)
        #expect(try await store.status(of: file) == ItemStatus(state: .onDevice, pin: .own))
    }

    /// Refusing would say that the file stays on this device, and the pin could never be removed from lost content.
    @Test func fileWithNothingHereCanBeUnpinned() async throws {
        let device = try StatusDevice()
        let folder = try await device.store.createFolder(named: "A", in: nil)
        let received = try await device.receiveFile(content: 0, into: folder.id)
        try await device.store.pin(received)
        #expect(try await device.store.release(received) == 0)
        #expect(try await device.store.status(of: received) == ItemStatus(state: .notUploadedYet, pin: .none))

        let lost = try await device.importFile("a.jpg", into: folder.id)
        try await device.store.pin(lost)
        for index in 0..<4 { try await device.loseChunk(index, of: lost) }
        await #expect(throws: StorageError.notInCloudYet(files: 1)) { try await device.store.release(lost) }
        #expect(try await device.store.status(of: lost) == ItemStatus(state: .missing, pin: .own))
        try await device.loseChunk(4, of: lost)
        #expect(try await device.store.release(lost) == 0)
        #expect(try await device.store.status(of: lost) == ItemStatus(state: .missing, pin: .none))
    }

    @Test func mixedFolderReleasesConfirmedFiles() async throws {
        let folder = try await store.createFolder(named: "A", in: nil)
        let confirmed = try await importFiles(["a.jpg", "b.jpg", "c.jpg"], into: folder.id)
        let waiting = try await importFiles(["d.jpg", "e.jpg"], into: folder.id)
        // It stays too, but nobody sees it in the folder.
        let trashed = try await importFiles(["f.jpg"], into: folder.id)[0]
        try await store.moveToTrash(trashed)
        for file in confirmed { try await store.markUploaded(file) }
        try await store.pin(folder.id)

        #expect(try await store.release(folder.id) == 2)
        #expect(try await !store.status(of: folder.id).isPinned)
        #expect(try await states(of: confirmed, in: store) == [.inCloudOnly, .inCloudOnly, .inCloudOnly])
        #expect(try await states(of: waiting, in: store) == [.onlyOnThisDevice, .onlyOnThisDevice])

        try await store.markUploaded(waiting[0])
        #expect(try await states(of: waiting, in: store) == [.inCloudOnly, .onlyOnThisDevice])
        // Confirmed while the vault is locked, so it is released by the next opening.
        let name = try await store.recordName(of: waiting[1])
        await store.close()
        for index in 0..<3 { try await sync.confirmChunk(index, of: waiting[1]) }
        let record = try #require(try await sync.completedEntry(name, of: waiting[1]))
        try await sync.confirmContent(of: waiting[1], sent: record, systemFields: Data([1]))
        let reopened = try vault.open()
        #expect(try await states(of: waiting, in: reopened) == [.inCloudOnly, .inCloudOnly])
        #expect(try vault.names(in: "chunks") == [trashed.hex])
        #expect(
            try vault.query("SELECT file_id FROM contents WHERE release_when_uploaded = 1") == [[.text(trashed.hex)]])
    }

    @Test func pinningAgainCancelsWaitingRelease() async throws {
        let folder = try await store.createFolder(named: "A", in: nil)
        let other = try await store.createFolder(named: "B", in: nil)
        let files = try await importFiles(["a.jpg", "b.jpg", "c.jpg"], into: folder.id)
        #expect(try await store.release(folder.id) == 3)
        try await store.pin(files[0])
        // Kept since by a folder that was pinned before.
        try await store.pin(other.id)
        _ = try await store.move(files[1], into: other.id)
        for file in files { try await store.markUploaded(file) }
        #expect(try await states(of: files, in: store) == [.onDevice, .onDevice, .inCloudOnly])

        let more = try await importFiles(["d.jpg"], into: folder.id)
        #expect(try await store.release(folder.id) == 1)
        try await store.pin(folder.id)
        try await store.markUploaded(more[0])
        #expect(try await states(of: more, in: store) == [.onDevice])
        #expect(try vault.query("SELECT 1 FROM contents WHERE release_when_uploaded = 1").isEmpty)
    }

    /// Being in a pinned folder for a while is enough, although nothing was confirmed meanwhile. The same as for `pin`.
    @Test func pinnedFolderCancelsReleaseBeforeConfirmation() async throws {
        let folder = try await store.createFolder(named: "A", in: nil)
        let pinned = try await store.createFolder(named: "B", in: nil)
        let files = try await importFiles(["a.jpg", "b.jpg", "c.jpg"], into: folder.id)
        #expect(try await store.release(folder.id) == 3)
        try await store.pin(pinned.id)
        _ = try await store.move(files[0], into: pinned.id)
        _ = try await store.move(files[0], into: folder.id)

        // The same through the trash, where pins do not count.
        try await store.moveToTrash(files[1])
        _ = try await store.move(files[1], into: pinned.id)
        _ = try await store.restore(files[1])
        _ = try await store.move(files[1], into: folder.id)

        for file in files { try await store.markUploaded(file) }
        #expect(try await states(of: files, in: store) == [.onDevice, .onDevice, .inCloudOnly])
    }

    @Test func keepingEverythingCancelsWaitingRelease() async throws {
        let folder = try await store.createFolder(named: "A", in: nil)
        let files = try await importFiles(["a.jpg"], into: folder.id)
        #expect(try await store.release(folder.id) == 1)
        try await store.setConfiguration(StorageConfiguration(cacheLimitBytes: 0, keepEverythingLocal: true))
        try await store.setConfiguration(TestVault.configuration)
        try await store.markUploaded(files[0])
        #expect(try await states(of: files, in: store) == [.onDevice])
    }

    @Test func withdrawnConfirmationStopsRelease() async throws {
        let folder = try await store.createFolder(named: "A", in: nil)
        let files = try await importFiles(["a.jpg", "b.jpg"], into: folder.id)
        for file in files { try await store.markUploaded(file) }
        try await sync.suspendConfirmations()
        await #expect(throws: StorageError.cloudNotChecked) { try await store.release(files[0]) }
        #expect(try await store.release(folder.id) == 2)
        try await store.setConfiguration(StorageConfiguration(cacheLimitBytes: 0, keepEverythingLocal: false))
        #expect(try await store.usage().cacheBytes == 0)
        #expect(try await states(of: files, in: store) == [.onDevice, .onDevice])

        try await sync.zoneLost(.chunks)
        await #expect(throws: StorageError.notInCloudYet(files: 1)) { try await store.release(files[0]) }
        try await store.enforceCacheLimit()
        #expect(try await states(of: files, in: store) == [.onlyOnThisDevice, .onlyOnThisDevice])
        for file in files { #expect(try await store.chunkCounts(of: file) == (3, 3)) }
    }

    /// Also when the cache is far from its limit.
    @Test func openFileIsReleasedAfterReading() async throws {
        let file = try await importFiles(["a.jpg"])[0]
        try await store.markUploaded(file)
        var reader: ContentReader? = try await store.openContent(file)
        #expect(try await store.release(file) == 0)
        #expect(try reader?.read(0..<10).count == 10)
        #expect(try await store.status(of: file).state == .onDevice)
        reader = nil
        let deadline = ContinuousClock.now + .seconds(5)
        while try await store.status(of: file).state != .inCloudOnly, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await store.status(of: file).state == .inCloudOnly)
    }

    @Test func switchInsidePinnedFolderNamesFolder() async throws {
        let folder = try await store.createFolder(named: "A", in: nil)
        let file = try await importFiles(["a.jpg"], into: folder.id)[0]
        try await store.pin(folder.id)
        #expect(try await store.status(of: folder.id).pin == .own)
        await #expect(throws: StorageError.pinnedByFolder(folder.id)) { try await store.release(file) }
        // Its own pin does not make the switch of the file work.
        try await store.pin(file)
        #expect(try await store.status(of: file).pin == .byFolder(folder.id))
        try await store.moveToTrash(folder.id)
        #expect(try await store.status(of: file).pin == .none)
    }
}
