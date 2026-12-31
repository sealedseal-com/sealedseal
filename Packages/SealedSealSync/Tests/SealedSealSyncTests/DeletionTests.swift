import Foundation
import SealedSealCore
import SealedSealFakeCloud
import SealedSealStorage
import SealedSealSync
import Synchronization
import Testing

struct DeletionTests {
    private let vaults: TestVaults
    private let cloud = FakeCloud()

    init() throws { vaults = try TestVaults() }

    private func delete(_ id: FileID, on device: Device) async throws {
        try await device.vault.moveToTrash(id)
        try await device.vault.deletePermanently(id)
    }

    private func isContentGone(from cloud: FakeCloud) async -> Bool {
        let counts = await (cloud.records(in: .thumbnails).count, cloud.records(in: .chunks).count)
        return counts == (0, 0)
    }

    @Test func deletionReachesOtherDeviceAndFreesCloud() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        let phone = try await Device("Phone", vaults, cloud)
        let file = try await mac.importFile("a.jpg", chunks: 5, vaults)
        let other = try await mac.importFile("b.jpg", chunks: 2, vaults)
        await mac.sync()
        await phone.sync()

        let name = try await mac.vault.recordName(of: file.id)
        let before = await cloud.records(in: .catalog)[name]
        try await delete(file.id, on: mac)
        let wasConfirmed = Mutex<[Bool]>([])
        await cloud.setBeforeCall { [cloud] call in
            guard call.operation == .delete else { return }
            let isSaved = await cloud.records(in: .catalog)[name]?.sealed != before?.sealed
            wasConfirmed.withLock { $0.append(isSaved) }
        }
        await mac.sync()
        // The thumbnail and the chunks, both after the tombstone.
        #expect(wasConfirmed.withLock { $0 } == [true, true])
        #expect(await cloud.contents()[name] == 2)
        #expect(await cloud.records(in: .thumbnails).keys.sorted() == [other.id.hex])
        #expect(await cloud.records(in: .chunks).keys.sorted() == ["\(other.id.hex)-0", "\(other.id.hex)-1"])
        #expect(try await mac.store.waiting() == (0, 0))

        await phone.sync()
        #expect(try await phone.vault.children(of: nil).map(\.id) == [other.id])
    }

    /// The app ends at each call in turn, before the server gets it or after it has done its work. The requests hold at
    /// most three records, so the folder is deleted by parts.
    @Test(arguments: [false, true]) func everyInterruptionIsFinishedLater(_ isStored: Bool) async throws {
        var configuration = SyncConfiguration()
        configuration.maxBatchRecords = 3
        var call = 0
        var wasInterrupted = true
        while wasInterrupted {
            call += 1
            let (cloud, name, comment) = (FakeCloud(), "Mac \(isStored) \(call)", Comment("call \(call)"))
            let first = try await Device(name, vaults, cloud)
            let folder = try await first.vault.createFolder(named: "F", in: nil)
            for number in 0..<4 {
                let source = try vaults.makeSource("\(number).jpg", chunks: 1)
                _ = try await first.vault.importFile(at: source, named: "\(number).jpg", into: folder.id)
            }
            await first.sync()
            let phone = try await Device("Phone \(isStored) \(call)", vaults, cloud)
            await phone.sync()
            try await delete(folder.id, on: first)
            await first.close()

            let start = await cloud.calls.count
            await cloud.fail(isStored ? .afterStoring(.offline) : .before(.offline), at: start + call)
            let interrupted = try await Device(
                name, vaults, cloud, configuration: configuration, failsOnce: true)
            await interrupted.sync()
            await interrupted.close()
            wasInterrupted = await cloud.calls.count >= start + call

            // The folder is whole, or it is not live.
            await phone.sync()
            let live = try await phone.vault.children(of: nil)
            #expect(live.isEmpty || live.map(\.id) == [folder.id], comment)
            if !live.isEmpty { #expect(try await phone.vault.children(of: folder.id).count == 4, comment) }

            let mac = try await Device(name, vaults, cloud, configuration: configuration)
            await mac.sync()
            #expect(await isContentGone(from: cloud), comment)
            #expect(await cloud.contents().values.sorted() == Array(repeating: 2, count: 5), comment)
            #expect(try await mac.store.waiting() == (0, 0), comment)
            await phone.sync()
            #expect(try await phone.vault.children(of: nil).isEmpty, comment)
            #expect(try await phone.vault.trash().isEmpty, comment)
            await mac.close()
            await phone.close()
        }
        // The account, zones, two fetches, the folder to the trash, two parts, thumbnails and chunks at least.
        #expect(call > 9)
    }

    /// The server allows less than our setting.
    @Test func refusedRequestIsPreparedAgain() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        let phone = try await Device("Phone", vaults, cloud)
        let folder = try await mac.vault.createFolder(named: "F", in: nil)
        for number in 0..<30 { _ = try await mac.vault.createFolder(named: "\(number)", in: folder.id) }
        await mac.sync()
        await phone.sync()
        try await delete(folder.id, on: mac)
        await cloud.setLimits(recordsPerRequest: 10)
        let isWhole = Mutex(true)
        await cloud.setAfterCall { call in
            guard call.operation == .save else { return }
            await phone.engine.syncNow()
            guard let live = try? await phone.vault.children(of: nil), !live.isEmpty else { return }
            let count = try? await phone.vault.children(of: folder.id).count
            if count != 30 { isWhole.withLock { $0 = false } }
        }
        await mac.sync()
        await cloud.setAfterCall(nil)
        #expect(isWhole.withLock { $0 })
        #expect(await cloud.contents().values.allSatisfy { $0 == 2 })
        // 31 and 15 are refused; after the first refusal the folder goes to the trash.
        #expect(await cloud.saves(in: .catalog).suffix(8).map(\.count) == [31, 1, 15, 7, 7, 7, 7, 3])
        await phone.sync()
        #expect(try await phone.vault.trash().isEmpty)
    }

    @Test func newerRestoreWins() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        let phone = try await Device("Phone", vaults, cloud)
        let file = try await mac.importFile("a.jpg", chunks: 2, vaults)
        try await mac.vault.moveToTrash(file.id)
        await mac.sync()
        await phone.sync()
        try await mac.vault.deletePermanently(file.id)
        _ = try await phone.vault.restore(file.id)
        // The restore reaches iCloud after the fetch of the cycle that sends the deletion.
        let isDone = Mutex(false)
        await cloud.setBeforeCall { call in
            guard call.operation == .save, !isDone.withLock({ $0 }) else { return }
            isDone.withLock { $0 = true }
            await phone.engine.syncNow()
        }
        await mac.sync()
        #expect(try await mac.vault.children(of: nil).map(\.id) == [file.id])
        #expect(await cloud.contents().values.first == 1)
        #expect(await cloud.records(in: .chunks).count == 2)
    }

    /// The chunk on its way arrives after the tombstone, so the chunks are removed only after it.
    @Test func removalWaitsForChunkOnItsWay() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        let file = try await mac.importFile("a.txt", chunks: 9, vaults)
        let other = try await mac.importFile("b.txt", chunks: 2, vaults)
        let hasStarted = Mutex(false)
        let isDeleted = Gate()
        await cloud.setBeforeCall { call in
            guard call.operation == .saveChunk, call.names.first?.hasPrefix(file.id.hex) == true else { return }
            let isFirst = hasStarted.withLock { started in
                defer { started = true }
                return !started
            }
            // The others must not make room for more chunks before the file is deleted.
            guard isFirst else { return await isDeleted.wait() }
            try? await delete(file.id, on: mac)
            isDeleted.open()
            await mac.engine.syncNow()
        }
        await mac.sync()
        // The action holds this suite, and the suite the cloud, so the temporary directory would never be removed.
        await cloud.setBeforeCall(nil)
        #expect(await cloud.records(in: .chunks).keys.allSatisfy { $0.hasPrefix(other.id.hex) })
        #expect(await cloud.records(in: .chunks).count == 2)
        #expect(await cloud.contents().values.sorted() == [1, 2])
        // One whose file was deleted before it was read is tried again, so only different ones count.
        let sent = Set(await cloud.sentChunks().filter { $0.hasPrefix(file.id.hex) })
        #expect(sent.count <= SyncConfiguration().parallelUploads)
        #expect(try await mac.state.failure == nil)
        #expect(try await mac.state.progress.isEmpty)
        #expect(try await mac.store.contentToRemove().isEmpty)
    }

    @Test func expiredTrashDisappearsEverywhere() async throws {
        let clock = TestClock()
        let mac = try await Device("Mac", vaults, cloud, vaultClock: clock)
        let phone = try await Device("Phone", vaults, cloud, vaultClock: clock)
        let file = try await mac.importFile("a.jpg", chunks: 2, vaults)
        try await mac.vault.moveToTrash(file.id)
        await mac.sync()
        await phone.sync()
        clock.advance(by: VaultStore.trashRetention - 1)
        await mac.sync()
        #expect(try await mac.vault.trash().count == 1)

        let deleted = Mutex<Set<FileID>>([])
        await mac.engine.attach(mac.vault) { changes in deleted.withLock { $0.formUnion(changes.deleted) } }
        clock.advance(by: 1)
        await mac.sync()
        #expect(deleted.withLock { $0 } == [file.id])
        #expect(await isContentGone(from: cloud))
        await phone.sync()
        #expect(try await phone.vault.trash().isEmpty)
        #expect(await cloud.contents().values.first == 2)
    }

    /// The device that deleted the file never came back.
    @Test func abandonedContentIsRemovedByOtherDevice() async throws {
        let clock = TestClock()
        let mac = try await Device("Mac", vaults, cloud, failsOnce: true, vaultClock: clock)
        let phone = try await Device("Phone", vaults, cloud, vaultClock: clock)
        let file = try await mac.importFile("a.jpg", chunks: 3, vaults)
        await mac.sync()
        await phone.sync()
        try await delete(file.id, on: mac)
        await cloud.setAfterCall { call in
            if call.operation == .save { mac.cloud.setOffline(true) }
        }
        await mac.sync()
        await phone.sync()
        #expect(await cloud.records(in: .chunks).count == 3)
        clock.advance(by: 7 * 86_400)
        await phone.sync()
        #expect(await isContentGone(from: cloud))
        #expect(await cloud.contents().values.first == 2)
    }

    @Test func deletionFreesFullStorage() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        let old = try await mac.importFile("a long name of an old file.jpg", chunks: 5, vaults)
        await mac.sync()
        await cloud.setQuota(await cloud.usedBytes())
        let new = try await mac.importFile("new.jpg", chunks: 2, vaults)
        await mac.sync()
        #expect(try await mac.state.pause == .storageFull)
        try await delete(old.id, on: mac)
        // Not started by the user, so nothing else is tried with the full storage.
        await mac.engine.startCycle()
        await mac.engine.waitUntilIdle()
        #expect(try await mac.state.pause == nil)
        #expect(await cloud.contents().values.sorted() == [1, 2])
        #expect(await cloud.records(in: .chunks).keys.allSatisfy { $0.hasPrefix(new.id.hex) })
    }

    @Test func refusedDeletionDoesNotBlockOthers() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        var names: [String] = []
        for number in 0..<3 {
            let file = try await mac.importFile("\(number).txt", chunks: 1, vaults)
            names.append(try await mac.vault.recordName(of: file.id))
        }
        await mac.sync()
        for item in try await mac.vault.children(of: nil) { try await delete(item.id, on: mac) }
        let start = await cloud.calls.count
        for call in 1...30 { await cloud.fail(.refusing(names[0], .other(code: 12)), at: start + call) }
        await mac.sync()
        #expect(await cloud.contents()[names[0]] == 1)
        #expect(await cloud.contents().values.sorted() == [1, 2, 2])
        #expect(await cloud.records(in: .chunks).count == 1)
        #expect(try await mac.state.failure == .cloud(code: 12))
    }

    @Test func lockedVaultFinishesAfterUnlock() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        let file = try await mac.importFile("a.jpg", chunks: 2, vaults)
        await mac.sync()
        try await delete(file.id, on: mac)
        // It locks as the tombstone is being sent.
        await cloud.setBeforeCall { call in
            if call.operation == .save { await mac.vault.close() }
        }
        await mac.sync()
        #expect(await cloud.records(in: .chunks).count == 2)
        #expect(try await mac.state.failure == nil)
        await cloud.setBeforeCall(nil)
        await mac.close()

        let reopened = try await Device("Mac", vaults, cloud)
        await reopened.sync()
        #expect(await isContentGone(from: cloud))
        #expect(await cloud.contents().values.first == 2)
    }
}
