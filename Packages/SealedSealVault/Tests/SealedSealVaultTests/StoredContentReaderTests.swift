import Foundation
import SealedSealCore
import SealedSealFakeCloud
import SealedSealStorage
import SealedSealSync
import SealedSealUI
import Synchronization
import Testing

@testable import SealedSealVault

/// Reading content that is only in iCloud, with the chunks of real size.
@Suite(.timeLimit(.minutes(5)), .watchdog) struct StoredContentReaderTests {
    /// Three chunks.
    private static let length = 9 << 20

    private let place = TemporaryPlace()
    private let cloud = FakeCloud()
    private let content = Data((0..<length).map { UInt8(truncatingIfNeeded: $0 / 7) })

    private struct Phone {
        let vault: VaultStore
        let cloud: FakeDevice
        let engine: SyncEngine
        let id: FileID

        func reader() async throws -> StoredContentReader {
            StoredContentReader(try await vault.openContent(id), cache: ChunkCache(), engine: engine)
        }
    }

    /// The file is complete in iCloud, and this device has only its entry.
    private func makePhone() async throws -> Phone {
        let (header, key, _) = try VaultHeader.create(password: "password", hasher: FastHasher())
        let source = place.directory.appending(path: "video.mov")
        try FileManager.default.createDirectory(at: place.directory, withIntermediateDirectories: true)
        try content.write(to: source)

        var phone: Phone?
        var id: FileID?
        for name in ["Mac", "Phone"] {
            let root = place.directory.appending(path: name)
            let vault = try VaultStore.create(
                at: root, header: header, vaultKey: key,
                configuration: StorageConfiguration(cacheLimitBytes: 1 << 30, keepEverythingLocal: false))
            if id == nil { id = try await vault.importFile(at: source).id }
            let device = await cloud.device()
            let engine = SyncEngine(store: try SyncStore(root: root), cloud: device)
            await engine.attach(vault)
            await engine.syncNow()
            await engine.waitUntilIdle()
            await phone?.engine.stop()
            phone = Phone(vault: vault, cloud: device, engine: engine, id: try #require(id))
        }
        return try #require(phone)
    }

    private func loads() async -> [String] {
        await cloud.calls.filter { $0.operation == .loadChunk }.flatMap(\.names)
    }

    @Test func readingDownloadsWhatIsMissing() async throws {
        let phone = try await makePhone()
        let reader = try await phone.reader()
        let content = content
        // Within the second chunk.
        try await withThrowingTaskGroup { group in
            for part in 0..<10 {
                let range = (5 << 20) + part * 1000..<(5 << 20) + (part + 1) * 1000
                group.addTask {
                    let data = try await reader.read(Int64(range.lowerBound)..<Int64(range.upperBound))
                    #expect(data == content[range])
                }
            }
            try await group.waitForAll()
        }
        #expect(await loads() == ["\(phone.id.hex)-1"])
        #expect(try await phone.vault.status(of: phone.id).state == .partial(percent: 44))
        #expect(try await phone.vault.chunkCounts(of: phone.id) == (1, 3))
        #expect(try await reader.read(0..<Int64(Self.length)) == content)
        #expect(await loads().count == 3)
    }

    /// With the real waiting between attempts.
    @Test func readingOfflineSaysSo() async throws {
        let phone = try await makePhone()
        let reader = try await phone.reader()
        #expect(try await reader.read(0..<10) == content[0..<10])
        phone.cloud.setOffline(true)
        let start = ContinuousClock.now
        await #expect(throws: VaultError.notAvailableOffline) { try await reader.read(0..<Int64(Self.length)) }
        #expect(ContinuousClock.now - start < .seconds(5))
        #expect(try await reader.read(100..<200) == content[100..<200])
        phone.cloud.setOffline(false)
        #expect(try await reader.read(0..<Int64(Self.length)) == content)
        await phone.engine.stop()
    }

    @Test func forgedChunkIsDownloadedAgain() async throws {
        let phone = try await makePhone()
        let name = "\(phone.id.hex)-0"
        let files = ["right", "forged"].map { place.directory.appending(path: $0) }
        let chunks = await cloud.records(in: .chunks)
        try #require(chunks[name]).sealed.write(to: files[0])
        try #require(chunks["\(phone.id.hex)-1"]).sealed.write(to: files[1])
        try await phone.cloud.saveChunk(files[1], name: name) { _ in }
        // Before anything is read, because a wrong chunk puts the whole file in the queue.
        try await phone.cloud.delete(["\(phone.id.hex)-2"], in: .chunks)
        // The right one is back after the first download.
        let device = phone.cloud
        let isForged = Mutex(true)
        await cloud.setAfterCall { call in
            guard call.operation == .loadChunk,
                isForged.withLock({ isFirst in
                    defer { isFirst = false }
                    return isFirst
                })
            else { return }
            try? await device.saveChunk(files[0], name: name) { _ in }
        }
        #expect(try await phone.reader().read(0..<10) == content[0..<10])
        await phone.engine.stop()

        await cloud.setAfterCall(nil)
        let reader = try await phone.reader()
        await #expect(throws: VaultError.contentDamaged(chunk: 2)) {
            try await reader.read((8 << 20)..<(8 << 20) + 1)
        }
    }

    @Test(arguments: [true, false]) func onlySynchronizedVaultOnPhoneReleases(isMac: Bool) {
        let alone = StoredVaultService.defaultConfiguration(isSynchronized: false, isMac: isMac)
        #expect(alone.keepEverythingLocal)
        let synchronized = StoredVaultService.defaultConfiguration(isSynchronized: true, isMac: isMac)
        #expect(synchronized.keepEverythingLocal == isMac)
        #expect(synchronized.cacheLimitBytes == (isMac ? 20_000_000_000 : 5_000_000_000))
        #expect(synchronized.minimumFreeBytes == 2_000_000_000)
        // The option of the Mac, which never applies to a vault that is only on this device.
        for isSynchronized in [true, false] {
            let limited = StoredVaultService.defaultConfiguration(
                isSynchronized: isSynchronized, isMac: isMac, keepsEverything: false)
            #expect(limited.keepEverythingLocal == !isSynchronized)
        }
    }

    /// The limit applies only to what iCloud confirmed, and only once the vault synchronizes.
    @Test func unconfirmedContentStaysOverLimit() async throws {
        let (header, key, _) = try VaultHeader.create(password: "password", hasher: FastHasher())
        let root = place.directory.appending(path: "Mac")
        let source = place.directory.appending(path: "video.mov")
        try FileManager.default.createDirectory(at: place.directory, withIntermediateDirectories: true)
        try content.write(to: source)
        // As on an iPhone, only with a limit that everything exceeds.
        var configuration = StoredVaultService.defaultConfiguration(isSynchronized: true, isMac: false)
        configuration.cacheLimitBytes = 0
        let vault = try VaultStore.create(at: root, header: header, vaultKey: key, configuration: configuration)
        let id = try await vault.importFile(at: source).id
        #expect(try !VaultStore.isSynchronized(at: root))

        var settings = SyncConfiguration()
        for (uploads, state) in [(0, SealedSealStorage.ItemState.waitingForUpload), (6, .inCloudOnly)] {
            settings.parallelUploads = uploads
            let engine = SyncEngine(
                store: try SyncStore(root: root), cloud: await cloud.device(), configuration: settings)
            await engine.attach(vault)
            await engine.syncNow()
            await engine.waitUntilIdle()
            await engine.stop()
            try await vault.enforceCacheLimit()
            #expect(try VaultStore.isSynchronized(at: root))
            #expect(try await vault.status(of: id).state == state)
        }
    }

    @Test func exportDownloadsFirst() async throws {
        let phone = try await makePhone()
        let reader = try await phone.reader()
        let target = place.directory.appending(path: "export.mov")
        let original = Data("an older file".utf8)
        try original.write(to: target)
        phone.cloud.setOffline(true)
        await #expect(throws: VaultError.notAvailableOffline) { try await export(reader, to: target) }
        #expect(try Data(contentsOf: target) == original)
        phone.cloud.setOffline(false)
        let steps = Mutex<[ExportStep]>([])
        try await export(reader, to: target) { step in steps.withLock { $0.append(step) } }
        #expect(try Data(contentsOf: target) == content)
        let writing = [1, 2, 3].map { ExportStep.writing(Double($0) / 3) }
        // One report for each chunk, in the order in which they come; all but the last one are equally large.
        let downloading = steps.withLock { $0 }.dropLast(3).compactMap {
            if case .downloading(let part) = $0 { part } else { nil }
        }
        #expect(downloading.count == 4 && downloading.first == 0 && downloading.last == 1)
        #expect(zip(downloading, downloading.dropFirst()).allSatisfy { $0 < $1 })
        #expect(steps.withLock { $0 }.suffix(3) == writing[...])
        await phone.engine.stop()
    }

    @Test func cancelledExportLeavesNothing() async throws {
        let phone = try await makePhone()
        let reader = try await phone.reader()
        let target = place.directory.appending(path: "export.mov")
        for cancelled in [ExportStep.downloading(0), .writing(1.0 / 3)] {
            let task = Task {
                try await export(reader, to: target) { step in
                    if step == cancelled { withUnsafeCurrentTask { $0?.cancel() } }
                }
            }
            await #expect(throws: CancellationError.self) { try await task.value }
            #expect(!FileManager.default.fileExists(atPath: target.path))
            // The rest of the test needs the content here.
            _ = try await reader.read(0..<Int64(Self.length))
        }
        await phone.engine.stop()
    }
}
