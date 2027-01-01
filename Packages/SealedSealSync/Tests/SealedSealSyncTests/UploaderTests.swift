import Foundation
import SealedSealCore
import SealedSealFakeCloud
import SealedSealStorage
import SealedSealSync
import Synchronization
import Testing

struct UploaderTests {
    private let vaults: TestVaults
    private let cloud = FakeCloud()

    init() throws { vaults = try TestVaults() }

    /// What another device sees before a call.
    private struct Step {
        let entry: Int?
        let thumbnails: Int
        let chunks: Int
    }

    private func isWaiting(_ file: CatalogEntry, on device: Device) async throws -> Bool {
        try await device.vault.status(of: file.id).isWaitingForUpload
    }

    @Test func fileIsCompleteOnlyAfterLastChunk() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        let file = try await mac.importFile("a.jpg", chunks: 5, vaults)
        let steps = Mutex<[Step]>([])
        await cloud.setBeforeCall { [cloud] _ in
            let entry = await cloud.contents().values.first
            let counts = await (cloud.records(in: .thumbnails).count, cloud.records(in: .chunks).count)
            steps.withLock { $0.append(Step(entry: entry, thumbnails: counts.0, chunks: counts.1)) }
        }
        await mac.sync()
        for step in steps.withLock({ $0 }) {
            #expect(step.entry != 1 || step.chunks == 5)
            #expect(step.thumbnails == 0 || step.entry != nil)
            #expect(step.chunks == 0 || step.thumbnails == 1)
        }
        #expect(await cloud.contents().values.first == 1)
        #expect(try await !isWaiting(file, on: mac))
        try await mac.vault.release(file.id)
        #expect(try await mac.vault.status(of: file.id).state == .inCloudOnly)
    }

    /// The app ends at each call in turn, before the server gets it or after it has done its work.
    @Test(arguments: [false, true]) func everyInterruptionResumes(_ isStored: Bool) async throws {
        let original = try await Device("Original", vaults, FakeCloud())
        for (name, chunks) in [("a.jpg", 5), ("b.txt", 1), ("c.jpg", 8)] {
            _ = try await original.importFile(name, chunks: chunks, vaults)
        }
        await original.close()

        var call = 0
        var wasInterrupted = true
        while wasInterrupted {
            call += 1
            let (cloud, name) = (FakeCloud(), "Mac \(call)")
            try vaults.copy("Original", to: name)
            await cloud.fail(isStored ? .afterStoring(.offline) : .before(.offline), at: call)
            let interrupted = try await Device(name, vaults, cloud, failsOnce: true)
            await interrupted.sync()
            await interrupted.close()
            wasInterrupted = await cloud.calls.count >= call

            let mac = try await Device(name, vaults, cloud)
            await mac.sync()
            #expect(await cloud.contents().values.sorted() == [1, 1, 1], "call \(call)")
            #expect(try await mac.store.waiting() == (0, 0), "call \(call)")
            #expect(try await mac.store.unconfirmedContents().isEmpty, "call \(call)")
            let sent = await cloud.sentChunks()
            #expect(Set(sent).count == 14 && sent.count <= 14 + SyncConfiguration().parallelUploads, "call \(call)")
            await mac.close()
        }
        // The account, zones, fetches and saves before the 14 chunks, and the cycle after them.
        #expect(call > 25)
    }

    @Test func lostChunkResponseIsNotConfirmation() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        await mac.engine.syncNow()
        await mac.close()

        let interrupted = try await Device("Mac", vaults, cloud, failsOnce: true)
        let file = try await interrupted.importFile("a.txt", chunks: 1, vaults)
        // The account, zones, two fetches, the entry and the account again come first.
        await cloud.fail(.afterStoring(.offline), at: await cloud.calls.count + 7)
        await interrupted.sync()
        #expect(await cloud.records(in: .chunks).count == 1)
        await #expect(throws: StorageError.notInCloudYet(files: 1)) { try await interrupted.vault.release(file.id) }
        #expect(try await interrupted.vault.status(of: file.id).state == .waitingForUpload)
        #expect(try await isWaiting(file, on: interrupted))
        #expect(await cloud.contents().values.first == 0)
        await interrupted.close()

        let reopened = try await Device("Mac", vaults, cloud)
        await reopened.sync()
        #expect(try await !isWaiting(file, on: reopened))
        #expect(await cloud.sentChunks().count == 2)
    }

    @Test func fullStoragePausesOnlyUploads() async throws {
        let clock = TestClock()
        let mac = try await Device("Mac", vaults, cloud, clock: clock)
        let phone = try await Device("Phone", vaults, cloud)
        let old = try await mac.importFile("old.jpg", chunks: 1, vaults)
        await mac.sync()
        await phone.sync()

        let file = try await mac.importFile("a.txt", chunks: 20, vaults)
        await cloud.setQuota(await cloud.usedBytes() + 5 * TestVaults.chunkSize)
        await mac.sync()
        #expect(try await mac.state.pause == .storageFull)
        #expect(try await isWaiting(file, on: mac))
        #expect(try await mac.state.progress[file.id].map { (1...99).contains($0) } == true)

        // Receiving and deletions go on, and one chunk is tried after the removal.
        await cloud.setQuota(0)
        _ = try await phone.vault.rename(old.id, to: "b.jpg")
        await phone.sync()
        try await mac.vault.moveToTrash(old.id)
        try await mac.vault.deletePermanently(old.id)
        var sent = await cloud.sentChunks().count
        await mac.engine.startCycle()
        await mac.engine.waitUntilIdle()
        #expect(await cloud.records(in: .thumbnails).isEmpty)
        #expect(await cloud.sentChunks().count == sent + 1)
        #expect(try await mac.state.pause == .storageFull)

        // Then none without a reason, and one after an hour.
        sent = await cloud.sentChunks().count
        await mac.engine.startCycle()
        await mac.engine.waitUntilIdle()
        #expect(await cloud.sentChunks().count == sent)
        clock.advance(by: 3600)
        await mac.engine.startCycle()
        await mac.engine.waitUntilIdle()
        #expect(await cloud.sentChunks().count == sent + 1)

        await cloud.setQuota(nil)
        sent = await cloud.records(in: .chunks).count
        await mac.sync()
        #expect(try await mac.state.pause == nil)
        #expect(try await !isWaiting(file, on: mac))
        #expect(await cloud.records(in: .chunks).count == 20 && sent < 20)
    }

    @Test func lockedVaultStillUploads() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        let phone = try await Device("Phone", vaults, cloud)
        _ = try await mac.importFile("a.txt", chunks: 5, vaults)
        // The vault locks as the first chunk is being sent.
        await cloud.setBeforeCall { call in
            guard call.operation == .saveChunk else { return }
            await mac.engine.attach(nil)
            await mac.vault.close()
        }
        await mac.sync()
        // The name of the record was still in memory.
        #expect(await cloud.contents().values.first == 1)
        await cloud.setBeforeCall(nil)
        await mac.close()

        // Only the entry of the next file is sent before the app ends.
        var configuration = SyncConfiguration()
        configuration.parallelUploads = 0
        let first = try await Device("Mac", vaults, cloud, configuration: configuration)
        _ = try await first.importFile("b.txt", chunks: 3, vaults)
        await first.sync()
        await first.close()

        // After a restart with a locked vault only the content goes on.
        let second = try await Device("Mac", vaults, cloud)
        await second.engine.attach(nil)
        _ = try await phone.vault.createFolder(named: "new", in: nil)
        await phone.sync()
        await second.sync()
        #expect(await cloud.records(in: .chunks).count == 8)
        #expect(await cloud.contents().values.sorted() == [0, 1, 1])
        #expect(try await second.vault.children(of: nil).count == 2)

        await second.engine.attach(second.vault)
        await second.sync()
        #expect(try await second.vault.children(of: nil).count == 3)
        #expect(await cloud.contents().values.allSatisfy { $0 == 1 })
        #expect(await cloud.contents().count == 3)
    }

    /// Other devices could not find the content of a file without its entry.
    @Test func contentWaitsForEntry() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        await mac.sync()
        _ = try await mac.importFile("a.txt", chunks: 3, vaults)
        await mac.engine.attach(nil)
        await mac.sync()
        #expect(await cloud.sentChunks().isEmpty)

        // The server refuses one entry; the content of the other file is sent.
        let other = try await mac.importFile("b.txt", chunks: 2, vaults)
        let name = try await mac.vault.recordName(of: other.id)
        await mac.engine.attach(mac.vault)
        await cloud.setBeforeCall { [cloud] call in
            if call.names.contains(name) { await cloud.fail(.refusing(name, .other(code: 12)), at: call.number) }
        }
        await mac.engine.syncNow()
        await mac.engine.attach(nil)
        await mac.engine.waitUntilIdle()
        #expect(await cloud.contents().count == 1)
        #expect(await cloud.sentChunks().count == 3)
        #expect(await cloud.sentChunks().allSatisfy { !$0.hasPrefix(other.id.hex) })
        await cloud.setBeforeCall(nil)

        await mac.engine.attach(mac.vault)
        await mac.sync()
        #expect(await cloud.contents().values.sorted() == [1, 1])
        #expect(await cloud.sentChunks().count == 5)
    }

    /// The engine stops after the last request of a cycle, which is too late to end it by an error.
    @Test func noUploadStartsAfterStop() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        await mac.sync()
        _ = try await mac.importFile("a.txt", chunks: 3, vaults)
        let stop = Mutex<Task<Void, Never>?>(nil)
        await cloud.setAfterCall { call in
            guard call.operation == .save, call.zone == .catalog else { return }
            stop.withLock { $0 = Task { await mac.engine.stop() } }
            while !Task.isCancelled { await Task.yield() }
        }
        await mac.engine.syncNow()
        await stop.withLock { $0 }?.value
        #expect(await cloud.contents().count == 1)
        #expect(await cloud.sentChunks().isEmpty)
    }

    /// Another task finds out that the zone or the account is gone while the last save of a file is on its way.
    @Test func suspensionStopsCompletion() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        await mac.sync()
        let file = try await mac.importFile("a.txt", chunks: 3, vaults)
        await cloud.setAfterCall { [cloud] call in
            guard call.operation == .save, await cloud.contents().values.first == 1 else { return }
            try? await mac.store.suspendConfirmations()
        }
        await mac.sync()
        #expect(await cloud.contents().values.first == 1)
        #expect(try await isWaiting(file, on: mac))
        await #expect(throws: StorageError.notInCloudYet(files: 1)) { try await mac.vault.release(file.id) }
        #expect(try await mac.vault.status(of: file.id).state == .waitingForUpload)

        await cloud.setAfterCall(nil)
        await mac.sync()
        #expect(try await !isWaiting(file, on: mac))
        #expect(await cloud.sentChunks().count == 3)
    }

    @Test func deletedFileHasNoProgress() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        await mac.sync()
        let file = try await mac.importFile("a.txt", chunks: 9, vaults)
        await cloud.setQuota(await cloud.usedBytes() + 5 * TestVaults.chunkSize)
        await mac.sync()
        #expect(try await mac.state.progress[file.id] != nil)
        try await mac.vault.moveToTrash(file.id)
        try await mac.vault.deletePermanently(file.id)
        await mac.engine.startCycle()
        await mac.engine.waitUntilIdle()
        #expect(try await mac.state.pause == nil)
        #expect(try await mac.state.progress.isEmpty)
    }

    @Test func progressNeverShowsHundredBeforeConfirmation() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        let file = try await mac.importFile("a.txt", chunks: 9, vaults)
        for call in 11...13 { await cloud.fail(.afterStoring(.offline), at: call) }
        let states = mac.engine.states
        let shown = Task {
            var values: [Int] = []
            for await state in states {
                if let value = state.progress[file.id] { values.append(value) } else if !values.isEmpty { break }
            }
            return values
        }
        await mac.sync()
        let values = await shown.value
        #expect(values == values.sorted())
        #expect(values.allSatisfy { (0...99).contains($0) })
        #expect(try await mac.state.progress.isEmpty)
        #expect(try await mac.state.waitingBytes == 0)
    }

    /// The order and grouping of requests must not tell which entry belongs to which file.
    @Test func finishedFilesAreCompletedTogether() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        var names: [String] = []
        for number in 0..<20 {
            let file = try await mac.importFile("\(number).jpg", chunks: 1, vaults)
            names.append(try await mac.vault.recordName(of: file.id))
        }
        await mac.sync()
        let saves = await cloud.saves(in: .catalog).dropFirst()
        #expect(saves.count == 2 && saves.allSatisfy { Set($0) == Set(names) && $0 != names })
        let thumbnails = await cloud.saves(in: .thumbnails)
        #expect(thumbnails.count == 1)
        #expect(await cloud.sentChunks().map { String($0.dropLast(2)) } != thumbnails[0])
    }
}
