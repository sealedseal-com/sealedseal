import Foundation
import SealedSealCore
import SealedSealFakeCloud
import SealedSealStorage
import Synchronization
import Testing

@testable import SealedSealSync

/// Holds calls until it is opened.
final class Gate: Sendable {
    private let isOpen = Mutex(false)
    func open() { isOpen.withLock { $0 = true } }
    func wait() async { while !isOpen.withLock({ $0 }), !Task.isCancelled { await Task.yield() } }
}

@Suite(.timeLimit(.minutes(2))) struct DownloaderTests {
    private let vaults: TestVaults
    private let cloud = FakeCloud()

    init() throws { vaults = try TestVaults() }

    /// Files with these numbers of chunks, complete in iCloud, and another device that knows only their entries.
    private func phone(
        files: [(name: String, chunks: Int)], configuration: SyncConfiguration = SyncConfiguration(),
        freeBytes: (@Sendable () -> Int64?)? = nil
    ) async throws -> (phone: Device, files: [CatalogEntry]) {
        let mac = try await Device("Mac", vaults, cloud)
        var entries: [CatalogEntry] = []
        for file in files { entries.append(try await mac.importFile(file.name, chunks: file.chunks, vaults)) }
        await mac.sync()
        await mac.close()
        let phone = try await Device("Phone", vaults, cloud, configuration: configuration, freeBytes: freeBytes)
        await phone.sync()
        #expect(await cloud.loadedChunks().isEmpty)
        return (phone, entries)
    }

    private func oneAtOnce() -> SyncConfiguration {
        var configuration = SyncConfiguration()
        configuration.parallelDownloads = 1
        return configuration
    }

    private func isWhole(_ file: CatalogEntry, on device: Device) async throws -> Bool {
        let length = try #require(file.layout).plaintextLength
        let content = try await device.vault.openContent(file.id).read(0..<length)
        return content == TestVaults.content(chunks: Int(length) / TestVaults.chunkSize)
    }

    private func waitForRequests(_ count: Int, _ device: Device) async {
        while await device.engine.downloadState.waitingRequests != count { await Task.yield() }
    }

    /// Holds all loads and returns when `count` of them have started.
    private func holdLoads(_ gate: Gate) async {
        await cloud.setBeforeCall { call in if call.operation == .loadChunk { await gate.wait() } }
    }

    private func waitForLoads(_ count: Int) async {
        while await cloud.loadedChunks().count < count { await Task.yield() }
    }

    // MARK: Files to be kept

    @Test func pinnedFolderIsDownloaded() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        let folder = try await mac.vault.createFolder(named: "A", in: nil)
        var files: [CatalogEntry] = []
        for (name, chunks) in [("a.jpg", 5), ("b.txt", 1), ("c.mov", 8)] {
            let source = try vaults.makeSource(name, chunks: chunks)
            files.append(try await mac.vault.importFile(at: source, named: name, into: folder.id))
        }
        let other = try await mac.importFile("other.txt", chunks: 2, vaults)
        await mac.sync()

        let phone = try await Device("Phone", vaults, cloud)
        await phone.sync()
        try await phone.vault.setMode(.alwaysOffline, of: folder.id)
        await phone.sync()
        #expect(try await phone.vault.status(of: folder.id).state == .onDevice)
        #expect(try await phone.vault.status(of: other.id).state == .inCloudOnly)
        for file in files { #expect(try await isWhole(file, on: phone)) }
        #expect(await cloud.loadedChunks().count == 14)
        // Checked with the key, and nothing is sent back.
        #expect(try await phone.vault.verifyDownloaded(limit: 1) == 0)
        #expect(await cloud.sentChunks().count == 16)
        #expect(try await phone.state.downloadProgress.isEmpty)
    }

    /// The viewer shows where the content is, and a video that is only played has no progress.
    @Test func storedChunksAreAnnounced() async throws {
        let (phone, files) = try await phone(files: [("a.mov", 3), ("b.mov", 2)])
        let before = try await phone.state
        #expect(before.contentVersion == 0)
        for index in 0..<3 {
            try await phone.engine.requestChunks([index], of: files[0].id, priority: .playback)
            #expect(try await phone.state.contentVersion == index + 1)
        }
        await phone.engine.waitUntilIdle()
        #expect(try await phone.vault.status(of: files[0].id).state == .onDevice)
        #expect(try await phone.isSettled)
        // Also those that have a progress.
        try await phone.vault.setMode(.alwaysOffline, of: files[1].id)
        await phone.sync()
        #expect(try await phone.state.contentVersion == 5)
    }

    @Test func downloadResumesAfterRestart() async throws {
        let (phone, files) = try await phone(files: [("a.txt", 8)], configuration: oneAtOnce())
        try await phone.vault.setMode(.alwaysOffline, of: files[0].id)
        let stop = Mutex<Task<Void, Never>?>(nil)
        let count = Mutex(0)
        await cloud.setBeforeCall { call in
            guard call.operation == .loadChunk,
                count.withLock({
                    $0 += 1; return $0
                }) == 4
            else { return }
            stop.withLock { $0 = Task { await phone.engine.stop() } }
            while !Task.isCancelled { await Task.yield() }
        }
        await phone.sync()
        await stop.withLock { $0 }?.value
        let progress = try #require(try await phone.state.downloadProgress[files[0].id])
        #expect(progress == 37)
        await phone.close()
        await cloud.setBeforeCall(nil)

        let before = await cloud.loadedChunks().count
        let reopened = try await Device("Phone", vaults, cloud)
        await reopened.sync()
        #expect(before == 4)
        #expect(await cloud.loadedChunks().count == before + 5)
        #expect(try await isWhole(files[0], on: reopened))
    }

    @Test func lockedVaultStillDownloads() async throws {
        let (phone, files) = try await phone(files: [("a.txt", 6)])
        try await phone.vault.setMode(.alwaysOffline, of: files[0].id)
        await phone.engine.attach(nil)
        await phone.sync()
        #expect(await cloud.loadedChunks().count == 6)
        #expect(try await phone.vault.verifyDownloaded(limit: 1) == 1)
        await phone.engine.attach(phone.vault)
        await phone.sync()
        #expect(try await phone.vault.verifyDownloaded(limit: 1) == 0)
        #expect(try await isWhole(files[0], on: phone))
    }

    @Test func unpinnedFileStopsLoading() async throws {
        let (phone, files) = try await phone(files: [("a.txt", 50), ("b.txt", 2)])
        let gate = Gate()
        await holdLoads(gate)
        for file in files { try await phone.vault.setMode(.alwaysOffline, of: file.id) }
        await phone.engine.syncNow()
        await waitForLoads(3)
        try await phone.vault.setMode(.automatic, of: files[0].id)
        gate.open()
        await phone.engine.waitUntilIdle()
        #expect(try await phone.vault.status(of: files[0].id).state == .inCloudOnly)
        #expect(try await isWhole(files[1], on: phone))
        #expect(await cloud.loadedChunks().count < 10)
        #expect(try await phone.state.downloadProgress.isEmpty)
    }

    @Test func fullDiskPausesDownloadsOnly() async throws {
        let free = Mutex<Int64>(0)
        let (phone, files) = try await phone(files: [("a.txt", 3)], freeBytes: { free.withLock { $0 } })
        try await phone.vault.setMode(.alwaysOffline, of: files[0].id)
        let own = try await phone.importFile("own.txt", chunks: 4, vaults)
        await phone.sync()
        #expect(try await phone.state.pause == .deviceFull)
        #expect(try await !phone.vault.status(of: own.id).isWaitingForUpload)
        #expect(try await phone.vault.status(of: files[0].id).state == .downloading(percent: 0))
        #expect(await cloud.loadedChunks().isEmpty)
        await #expect(throws: StorageError.diskFull) {
            try await phone.engine.requestChunks([1], of: files[0].id, priority: .opened)
        }

        free.withLock { $0 = 1 << 40 }
        await phone.sync()
        #expect(try await phone.state.pause == nil)
        #expect(try await isWhole(files[0], on: phone))
    }

    /// A chunk that is wrong twice is not loaded for ever.
    @Test func forgedChunkIsLoadedTwice() async throws {
        let (phone, files) = try await phone(files: [("a.txt", 4)])
        let (id, chunks) = (files[0].id, await cloud.records(in: .chunks))
        let forged = vaults.directory.appending(path: "forged")
        try #require(chunks["\(id.hex)-2"]).sealed.write(to: forged)
        try await phone.cloud.saveChunk(forged, name: "\(id.hex)-1") { _ in }
        try await phone.vault.setMode(.alwaysOffline, of: id)
        for _ in 0..<2 { await phone.sync() }
        #expect(await cloud.loadedChunks().sorted() == [0, 1, 1, 2, 3].map { "\(id.hex)-\($0)" })
        await #expect(throws: StorageError.contentDamaged(chunk: 1)) { try await isWhole(files[0], on: phone) }
    }

    // MARK: Requests

    @Test func onlyRequestedChunksAreLoaded() async throws {
        let (phone, files) = try await phone(files: [("a.mov", 20)])
        try await phone.engine.requestChunks([7, 3, 4], of: files[0].id, priority: .playback)
        #expect(try await phone.vault.chunksToDownload([3, 4, 5, 7], of: files[0].id).missing == [5])
        await phone.sync()
        #expect(await cloud.loadedChunks().sorted() == [3, 4, 7].map { "\(files[0].id.hex)-\($0)" })
    }

    @Test func playbackOvertakesPinned() async throws {
        let (phone, files) = try await phone(files: [("a.txt", 60), ("b.txt", 5), ("c.mov", 101)])
        let gate = Gate()
        await holdLoads(gate)
        try await phone.vault.setMode(.alwaysOffline, of: files[0].id)
        await phone.engine.syncNow()
        await waitForLoads(3)
        let requests = [(files[1].id, 0, TransferPriority.opened), (files[2].id, 100, .playback)]
        var tasks: [Task<Void, any Error>] = []
        for (id, index, priority) in requests {
            tasks.append(Task { try await phone.engine.requestChunks([index], of: id, priority: priority) })
            await waitForRequests(tasks.count, phone)
        }
        #expect(await cloud.loadedChunks().count == 3)
        gate.open()
        for task in tasks { try await task.value }
        await phone.engine.waitUntilIdle()
        let loaded = await cloud.loadedChunks()
        #expect(loaded[3] == "\(files[2].id.hex)-100" && loaded[4] == "\(files[1].id.hex)-0")
        #expect(loaded.count == 62)
        #expect(try await isWhole(files[0], on: phone))
    }

    /// A place that is free is used at once, although a chunk is still being loaded.
    @Test func requestDoesNotWaitForRunningChunk() async throws {
        let (phone, files) = try await phone(files: [("a.txt", 1), ("b.mov", 5)])
        let (gate, pinned) = (Gate(), files[0].id.hex)
        await cloud.setBeforeCall { call in if call.names.first?.hasPrefix(pinned) == true { await gate.wait() } }
        try await phone.vault.setMode(.alwaysOffline, of: files[0].id)
        await phone.engine.syncNow()
        await waitForLoads(1)
        try await phone.engine.requestChunks([2], of: files[1].id, priority: .playback)
        #expect(try await phone.vault.status(of: files[0].id).state == .downloading(percent: 0))
        gate.open()
        await phone.engine.waitUntilIdle()
        #expect(try await isWhole(files[0], on: phone))
    }

    @Test func sameChunkIsLoadedOnce() async throws {
        let (phone, files) = try await phone(files: [("a.mov", 5)])
        try await phone.vault.setMode(.alwaysOffline, of: files[0].id)
        await phone.engine.startCycle()
        try await withThrowingTaskGroup { group in
            for _ in 0..<10 {
                group.addTask { try await phone.engine.requestChunks([2, 3], of: files[0].id, priority: .playback) }
            }
            try await group.waitForAll()
        }
        await phone.engine.waitUntilIdle()
        #expect(await cloud.loadedChunks().count == 5)
    }

    @Test func cancelledRequestIsNotLoaded() async throws {
        let (phone, files) = try await phone(files: [("a.txt", 3), ("b.mov", 5)], configuration: oneAtOnce())
        let gate = Gate()
        await holdLoads(gate)
        try await phone.vault.setMode(.alwaysOffline, of: files[0].id)
        await phone.engine.syncNow()
        await waitForLoads(1)
        // The pinned file needs its chunk in any case.
        let tasks = [(files[1].id, 4), (files[0].id, 2)].map { id, index in
            Task { try await phone.engine.requestChunks([index], of: id, priority: .playback) }
        }
        await waitForRequests(2, phone)
        for task in tasks {
            task.cancel()
            await #expect(throws: CancellationError.self) { try await task.value }
        }
        gate.open()
        await phone.engine.waitUntilIdle()
        #expect(await cloud.loadedChunks() == (0..<3).map { "\(files[0].id.hex)-\($0)" })
    }

    @Test func lockEndsRequests() async throws {
        let (phone, files) = try await phone(files: [("a.mov", 5)])
        let gate = Gate()
        await holdLoads(gate)
        let task = Task { try await phone.engine.requestChunks([0, 1], of: files[0].id, priority: .playback) }
        await waitForLoads(2)
        await phone.engine.attach(nil)
        await #expect(throws: StorageError.closed) { try await task.value }
        await #expect(throws: StorageError.closed) {
            try await phone.engine.requestChunks([0], of: files[0].id, priority: .playback)
        }
        gate.open()
        await phone.engine.waitUntilIdle()
        #expect(try await phone.vault.status(of: files[0].id).state == .inCloudOnly)
    }

    // MARK: Failures

    @Test func missingChunkOfCompleteFileIsDamage() async throws {
        let (phone, files) = try await phone(files: [("a.txt", 5)])
        let id = files[0].id
        try await phone.cloud.delete(["\(id.hex)-1"], in: .chunks)
        await #expect(throws: StorageError.contentDamaged(chunk: 1)) {
            try await phone.engine.requestChunks([1], of: id, priority: .opened)
        }
        #expect(await cloud.loadedChunks().count == 2)
        // It does not stop the others.
        try await phone.vault.setMode(.alwaysOffline, of: id)
        await phone.sync()
        #expect(try await phone.vault.chunkCounts(of: id) == (4, 5))
        #expect(try await phone.state.failure == .storage(.contentDamaged(chunk: 1)))
        #expect(await cloud.loadedChunks().count == 8)
    }

    /// Nothing is damaged only because it is not in the iCloud of somebody else.
    @Test func otherAccountIsNotDamage() async throws {
        let (phone, files) = try await phone(files: [("a.txt", 5)])
        phone.cloud.signIn(to: "other")
        try await phone.cloud.createZones(Set(CloudZone.allCases))
        for _ in 0..<2 {
            await #expect(throws: CloudError.notSignedIn) {
                try await phone.engine.requestChunks([1], of: files[0].id, priority: .opened)
            }
        }
        #expect(await cloud.loadedChunks().count == 2)
        #expect(try await phone.state.pause == .otherAccount)
    }

    /// Chunks that wait for the network keep all places, but not the reader.
    @Test func requestDoesNotWaitForNetwork() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        let (big, video) = try await (
            mac.importFile("a.txt", chunks: 10, vaults), mac.importFile("b.mov", chunks: 3, vaults)
        )
        await mac.sync()
        // Longer waits end only when somebody ends them.
        let retry = RetryPolicy(sleep: { if $0 > 2 { try await Task.sleep(for: .seconds(1000)) } })
        let phone = try await Device("Phone", vaults, cloud, retry: retry)
        await phone.sync()
        try await phone.vault.setMode(.alwaysOffline, of: big.id)
        await cloud.setAfterCall { call in
            if call.operation == .changes, call.zone == .thumbnails { phone.cloud.setOffline(true) }
        }
        await phone.engine.syncNow()
        await waitForLoads(3 * 3)
        await #expect(throws: CloudError.offline) {
            try await phone.engine.requestChunks([1], of: video.id, priority: .playback)
        }
        await cloud.setAfterCall(nil)
        phone.cloud.setOffline(false)
        try await phone.engine.requestChunks([1], of: video.id, priority: .playback)
        await phone.engine.waitUntilIdle()
        #expect(try await isWhole(big, on: phone))
        #expect(try await phone.vault.chunkCounts(of: video.id) == (1, 3))
    }
}

extension FakeCloud {
    /// All attempts in order.
    fileprivate func loadedChunks() -> [String] { calls.filter { $0.operation == .loadChunk }.flatMap(\.names) }
}
