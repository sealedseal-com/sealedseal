import Foundation
import SealedSealCore
import SealedSealFakeCloud
import SealedSealStorage
import Synchronization
import Testing

@testable import SealedSealSync

struct SyncEngineTests {
    private let vaults: TestVaults
    private let cloud = FakeCloud()

    init() throws { vaults = try TestVaults() }

    private func makeFolders(_ count: Int, on device: Device) async throws -> [CatalogEntry] {
        var folders: [CatalogEntry] = []
        for number in 0..<count { folders.append(try await device.vault.createFolder(named: "\(number)", in: nil)) }
        return folders
    }

    private func names(on device: Device) async throws -> Set<String> {
        Set(try await device.vault.children(of: nil).map(\.name))
    }

    @Test func fetchComesBeforeSend() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        _ = try await makeFolders(1, on: mac)
        await mac.sync()
        let calls = await cloud.calls
        #expect(
            calls.map(\.operation) == [
                .accountID, .zoneIDs, .createZones, .zoneIDs, .record, .changes, .changes, .record, .save, .accountID,
                .save,
                .accountID,
            ])
        // The catalog is first, and in it the header, without which no device could join.
        #expect(calls.compactMap(\.zone) == [.catalog, .catalog, .thumbnails, .catalog, .catalog, .catalog])
        #expect(calls[8].names == [SyncStore.headerName])
        #expect(try await mac.state == SyncState())
    }

    @Test func changesReachOtherDevice() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        let phone = try await Device("Phone", vaults, cloud)
        let folder = try await makeFolders(1, on: mac)[0]
        await mac.sync()
        let received = Mutex<[CatalogChanges]>([])
        await phone.engine.attach(phone.vault) { changes in received.withLock { $0.append(changes) } }
        await phone.sync()
        #expect(received.withLock { $0.map(\.added) } == [[folder.id]])
        _ = try await phone.vault.rename(folder.id, to: "b")
        await phone.sync()
        await mac.sync()
        #expect(try await names(on: mac) == ["b"])
        // The first token still holds, so each change was fetched once.
        await cloud.expireTokens()
        await mac.sync()
        #expect(try await names(on: mac) == ["b"])
        #expect(try await mac.state.failure == nil)
    }

    @Test func largeBatchIsHalved() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        await cloud.setLimits(recordsPerRequest: 50)
        _ = try await makeFolders(180, on: mac)
        await mac.sync()
        #expect(await cloud.contents().count == 180)
        // 180 and 90 are refused; the limit is then remembered.
        #expect(await cloud.saves(in: .catalog).dropFirst().map(\.count) == [180, 90, 45, 45, 45, 45])
        #expect(try await mac.state.waitingChanges == 0)
    }

    @Test func oneConflictDoesNotStopOthers() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        let phone = try await Device("Phone", vaults, cloud)
        let folders = try await makeFolders(100, on: mac)
        await mac.sync()
        await phone.sync()
        for folder in folders { _ = try await phone.vault.rename(folder.id, to: "phone \(folder.name)") }
        _ = try await mac.vault.move(folders[0].id, into: folders[1].id)
        // The Mac sends its change after the phone has fetched.
        let isDone = Mutex(false)
        let first = await cloud.calls.count
        await cloud.setBeforeCall { call in
            guard call.operation == .save,
                isDone.withLock({ done in
                    defer { done = true }; return !done
                })
            else {
                return
            }
            await mac.sync()
        }
        await phone.sync()
        let saves = await cloud.calls.dropFirst(first).filter { $0.operation == .save }.map(\.names.count)
        // The phone, the Mac, the phone without the conflict, and the merged one in the next cycle.
        #expect(saves == [100, 1, 99, 1])
        await mac.sync()
        for device in [mac, phone] {
            #expect(try await names(on: device).count == 99)
            #expect(try await device.vault.children(of: folders[1].id).map(\.name) == ["phone 0"])
        }
    }

    @Test func refusedRecordDoesNotStopOthers() async throws {
        var configuration = SyncConfiguration()
        configuration.maxBatchRecords = 10
        let mac = try await Device("Mac", vaults, cloud, configuration: configuration)
        let folders = try await makeFolders(30, on: mac)
        let wrong = try await mac.vault.recordName(of: folders[3].id)
        for call in 1...40 { await cloud.fail(.refusing(wrong, .other(code: 12)), at: call) }
        await mac.engine.syncNow()
        #expect(await cloud.contents().count == 29)
        #expect(try await mac.state.failure == .cloud(code: 12))
        #expect(try await mac.state.waitingChanges == 1)
    }

    /// The rename is stored, its response is lost and the user returns the old name.
    @Test func returnedChangeReachesServer() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        let folder = try await makeFolders(1, on: mac)[0]
        await mac.sync()
        await mac.close()

        let interrupted = try await Device("Mac", vaults, cloud, failsOnce: true)
        _ = try await interrupted.vault.rename(folder.id, to: "b")
        // After the account, the zones and two fetches.
        await cloud.fail(.afterStoring(.offline), at: await cloud.calls.count + 5)
        await interrupted.sync()
        #expect(try await interrupted.state.waitingChanges == 1)
        _ = try await interrupted.vault.rename(folder.id, to: folder.name)
        await interrupted.close()

        let reopened = try await Device("Mac", vaults, cloud)
        await reopened.sync()
        let phone = try await Device("Phone", vaults, cloud)
        await phone.sync()
        for device in [reopened, phone] { #expect(try await names(on: device) == [folder.name]) }
    }

    @Test func lostResponseIsConfirmedWithoutNextCycle() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        _ = try await makeFolders(3, on: mac)
        await cloud.fail(.afterStoring(.offline), at: 10)
        await mac.sync()
        #expect(await cloud.calls.count(where: { $0.operation == .changes }) == 2)
        #expect(try await mac.state.waitingChanges == 0)
    }

    @Test func fullStoragePausesOnlySaves() async throws {
        let clock = TestClock()
        let mac = try await Device("Mac", vaults, cloud, clock: clock)
        let phone = try await Device("Phone", vaults, cloud)
        let old = try await mac.importFile("old.jpg", chunks: 1, vaults)
        let folder = try await makeFolders(1, on: mac)[0]
        await mac.sync()
        #expect(await cloud.records(in: .thumbnails).count == 1)
        await phone.sync()

        // A new name of the same length needs no space, so a change is still received.
        _ = try await phone.vault.rename(folder.id, to: "1")
        await phone.sync()
        try await mac.vault.moveToTrash(old.id)
        try await mac.vault.deletePermanently(old.id)
        for number in 0..<20 { _ = try await mac.vault.createFolder(named: "new \(number)", in: nil) }
        await cloud.setQuota(0)
        await mac.sync()
        #expect(try await mac.state.pause == .storageFull)
        #expect(try await mac.vault.item(folder.id).name == "1")
        #expect(await cloud.records(in: .thumbnails).isEmpty)

        // Without a reason nothing is tried, after an hour one record.
        let saves = await cloud.saves(in: .catalog).count
        let calls = await cloud.calls.count
        await mac.engine.startCycle()
        await mac.engine.waitUntilIdle()
        #expect(await cloud.calls.count > calls)
        #expect(await cloud.saves(in: .catalog).count == saves)
        clock.advance(by: 3600)
        await mac.engine.startCycle()
        await mac.engine.waitUntilIdle()
        #expect(await cloud.saves(in: .catalog).dropFirst(saves).map(\.count) == [1])
        #expect(try await mac.state.pause == .storageFull)

        await cloud.setQuota(nil)
        await mac.sync()
        #expect(try await mac.state.pause == nil)
        #expect(await cloud.contents().count == 22)
    }

    @Test func lockedVaultOnlyReceives() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        let phone = try await Device("Phone", vaults, cloud)
        _ = try await makeFolders(1, on: mac)
        await mac.sync()
        await phone.sync()
        let known = try #require(try await mac.vault.children(of: nil).first)
        _ = try await mac.vault.rename(known.id, to: "renamed")
        _ = try await mac.vault.createFolder(named: "mine", in: nil)
        _ = try await phone.vault.createFolder(named: "theirs", in: nil)
        await phone.sync()

        await mac.engine.attach(nil)
        await mac.sync()
        // Only the key tells whether the new entry is a folder, but the known one can be sent.
        #expect(await cloud.contents().count == 2)
        #expect(try await mac.state.waitingChanges == 1)
        #expect(try await names(on: mac) == ["renamed", "mine"])
        await mac.engine.attach(mac.vault)
        await mac.sync()
        #expect(try await names(on: mac) == ["renamed", "mine", "theirs"])
        #expect(await cloud.contents().count == 3)
    }

    // MARK: Account and zones

    @Test func otherAccountNeitherSendsNorReceives() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        _ = try await makeFolders(1, on: mac)
        await mac.sync()
        _ = try await mac.vault.createFolder(named: "new", in: nil)
        mac.cloud.signIn(to: "other")
        let before = await cloud.calls.count
        await mac.sync()
        #expect(try await mac.state.pause == .otherAccount)
        #expect(await cloud.calls.dropFirst(before).map(\.operation) == [.accountID])
        mac.cloud.signIn(to: nil)
        await mac.sync()
        #expect(try await mac.state.pause == .noAccount)
        mac.cloud.signIn(to: FakeCloud.defaultAccount)
        await mac.sync()
        #expect(try await mac.state == SyncState())
        #expect(await cloud.contents().count == 2)
    }

    @Test(arguments: [CloudZone.catalog, .chunks]) func lostZoneIsNotMadeAgain(_ zone: CloudZone) async throws {
        let mac = try await Device("Mac", vaults, cloud)
        _ = try await makeFolders(1, on: mac)
        await mac.sync()
        await cloud.removeZone(zone)
        let before = await cloud.calls.count
        for _ in 0..<2 { await mac.sync() }
        #expect(try await mac.state.pause == .removedFromCloud)
        #expect(await cloud.calls.dropFirst(before).allSatisfy { [.accountID, .zoneIDs].contains($0.operation) })
        #expect(try await names(on: mac) == ["0"])
    }

    @Test func otherVaultIsNotOverwritten() async throws {
        let other = try TestVaults()
        let first = try await Device("Mac", other, cloud)
        _ = try await makeFolders(1, on: first)
        await first.sync()
        let mine = try await Device("Mac", vaults, cloud)
        _ = try await mine.importFile("a.jpg", chunks: 2, vaults)
        let before = await cloud.records(in: .catalog)
        await mine.sync()
        #expect(try await mine.state.pause == .otherVault)
        #expect(await cloud.records(in: .catalog) == before)
        #expect(await cloud.sentChunks().isEmpty)
    }

    // MARK: When a cycle starts

    /// The end of a cycle must not put off a change made during it until the next regular one.
    @Test func changeDuringCycleIsSentSoon() async throws {
        let vault = try vaults.open("Mac")
        let store = try SyncStore(root: vaults.directory.appending(path: "Mac"))
        _ = try await vault.importFile(at: vaults.makeSource("a.jpg", chunks: 1), named: "a.jpg")
        let isIdle = Mutex(false)
        // Finished uploads would start another cycle.
        var configuration = SyncConfiguration()
        configuration.parallelUploads = 0
        let engine = SyncEngine(
            store: store, cloud: await cloud.device(), configuration: configuration,
            sleep: { seconds in
                // The short wait ends after the cycle, the long one never.
                while seconds > 2 || !isIdle.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(1)) }
            })
        await engine.attach(vault)
        await cloud.setBeforeCall { call in
            // The entries of the first cycle are already sent.
            guard call.operation == .save, call.zone == .thumbnails else { return }
            _ = try? await vault.createFolder(named: "a", in: nil)
            await engine.vaultChanged()
        }
        await engine.syncNow()
        #expect(await cloud.contents().count == 1)
        isIdle.withLock { $0 = true }
        for _ in 0..<2_000 {
            if await cloud.contents().count == 2 { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(await cloud.contents().count == 2)
        await engine.stop()
    }

    @Test func changesStartOneCycleAfterDelay() async throws {
        let vault = try vaults.open("Mac")
        let store = try SyncStore(root: vaults.directory.appending(path: "Mac"))
        let waits = Mutex<[Double]>([])
        let gate = AsyncStream<Void>.makeStream()
        let engine = SyncEngine(
            store: store, cloud: await cloud.device(),
            sleep: { seconds in
                if seconds != Watchdog.step { waits.withLock { $0.append(seconds) } }
                if seconds == 2 { for await _ in gate.stream { return } }
                try await Task.sleep(for: .seconds(seconds))
            })
        await engine.attach(vault)
        _ = try await vault.createFolder(named: "a", in: nil)
        await engine.vaultChanged()
        gate.continuation.yield()
        var states = engine.states.makeAsyncIterator()
        while let state = await states.next(), state.phase == .idle {}
        await engine.waitUntilIdle()
        #expect(await cloud.contents().count == 1)
        while waits.withLock({ $0 }) != [2, 900] { await Task.yield() }
        await engine.stop()
    }
}
