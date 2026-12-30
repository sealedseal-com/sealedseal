import Foundation
import SealedSealCore
import SealedSealFakeCloud
import SealedSealStorage
import SealedSealSync
import Synchronization
import Testing

@Suite(.timeLimit(.minutes(2))) struct ConfirmationTests {
    private let vaults: TestVaults
    private let cloud = FakeCloud()

    init() throws { vaults = try TestVaults() }

    /// Three files complete in iCloud, of three chunks each.
    private struct Files {
        /// All chunks are on the device.
        let whole: CatalogEntry
        /// Only the first chunk is.
        let part: CatalogEntry
        /// Nothing is.
        let released: CatalogEntry

        var all: [CatalogEntry] { [whole, part, released] }
    }

    private func makeFiles(on device: Device) async throws -> Files {
        let files = Files(
            whole: try await device.importFile("whole.jpg", chunks: 3, vaults),
            part: try await device.importFile("part.jpg", chunks: 3, vaults),
            released: try await device.importFile("released.jpg", chunks: 3, vaults))
        await device.sync()
        for file in [files.part, files.released] { #expect(try await device.vault.release(file.id) == 0) }
        try await device.engine.requestChunks([0], of: files.part.id, priority: .opened)
        #expect(try await states(of: files, on: device) == [.onDevice, .partial(percent: 33), .inCloudOnly])
        return files
    }

    private func states(of files: Files, on device: Device) async throws -> [ItemState] {
        var states: [ItemState] = []
        for file in files.all { states.append(try await device.vault.status(of: file.id).state) }
        return states
    }

    private func localChunks(of files: Files, on device: Device) async throws -> [Int] {
        var counts: [Int] = []
        for file in files.all { counts.append(try await device.vault.chunkCounts(of: file.id).local) }
        return counts
    }

    /// Confirmations are suspended by a cycle in another account, or in none.
    private func visitOtherAccount(_ device: Device, _ account: String? = "other") async throws {
        device.cloud.signIn(to: account)
        await device.sync()
        #expect(try await device.state.pause == (account == nil ? .noAccount : .otherAccount))
        device.cloud.signIn(to: FakeCloud.defaultAccount)
    }

    private func checkedChunks(after call: Int) async -> [[String]] {
        await cloud.calls.dropFirst(call).filter { $0.operation == .existing && $0.zone == .chunks }.map(\.names)
    }

    private func isWhole(_ file: CatalogEntry, on device: Device) async throws -> Bool {
        let length = try #require(file.layout).plaintextLength
        let content = try await device.vault.openContent(file.id).read(0..<length)
        return content == TestVaults.content(chunks: Int(length) / TestVaults.chunkSize)
    }

    private func download(_ file: CatalogEntry, on device: Device) async throws {
        try await device.vault.setMode(.alwaysOffline, of: file.id)
        await device.sync()
        #expect(try await isWhole(file, on: device))
    }

    // MARK: The check

    @Test(arguments: [nil, "other"]) func accountRoundTripRestoresConfirmations(account: String?) async throws {
        let mac = try await Device("Mac", vaults, cloud)
        let files = try await makeFiles(on: mac)
        let sent = await cloud.sentChunks().count
        try await visitOtherAccount(mac, account)
        for file in [files.whole, files.part] {
            await #expect(throws: StorageError.cloudNotChecked) { try await mac.vault.release(file.id) }
        }
        let before = await cloud.calls.count
        await mac.sync()
        #expect(try await mac.isSettled)
        #expect(await checkedChunks(after: before).flatMap(\.self).count == 9)
        // Without content, and only once.
        #expect(await cloud.calls.dropFirst(before).allSatisfy { $0.operation != .loadChunk })
        let after = await cloud.calls.count
        await mac.sync()
        #expect(await checkedChunks(after: after).isEmpty)

        #expect(try await states(of: files, on: mac) == [.onDevice, .partial(percent: 33), .inCloudOnly])
        for file in [files.whole, files.part] { #expect(try await mac.vault.release(file.id) == 0) }
        #expect(try await states(of: files, on: mac) == [.inCloudOnly, .inCloudOnly, .inCloudOnly])
        #expect(await cloud.sentChunks().count == sent)
        try await download(files.released, on: mac)
    }

    @Test func nothingIsReleasedBeforeTheCheck() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        let files = try await makeFiles(on: mac)
        try await visitOtherAccount(mac)
        let isOpen = Mutex(false)
        let isHeld = Mutex(false)
        await cloud.setBeforeCall { call in
            guard call.operation == .existing else { return }
            isHeld.withLock { $0 = true }
            while !isOpen.withLock({ $0 }) { await Task.yield() }
        }
        async let sync: Void = mac.sync()
        while !isHeld.withLock({ $0 }) { await Task.yield() }
        await #expect(throws: StorageError.cloudNotChecked) { try await mac.vault.release(files.whole.id) }
        try await mac.vault.setConfiguration(StorageConfiguration(cacheLimitBytes: 0, keepEverythingLocal: false))
        #expect(try await localChunks(of: files, on: mac) == [3, 1, 0])
        isOpen.withLock { $0 = true }
        await sync
        // The limit applies as soon as the confirmations hold.
        #expect(try await localChunks(of: files, on: mac) == [0, 0, 0])
    }

    @Test func checkFindsMissingChunks() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        let files = try await makeFiles(on: mac)
        let missing = files.all.prefix(2).map { "\($0.id.hex)-2" }
        try await cloud.device().delete(missing, in: .chunks)
        try await visitOtherAccount(mac)
        let sent = await cloud.sentChunks().count
        await mac.sync()
        #expect(await cloud.sentChunks().dropFirst(sent) == [missing[0]])
        #expect(try await states(of: files, on: mac) == [.onDevice, .missing, .inCloudOnly])
        #expect(try await localChunks(of: files, on: mac) == [3, 1, 0])
        #expect(await cloud.contents().values.sorted() == [0, 1, 1])
        #expect(try await mac.vault.itemsWithMissingContent().map(\.id) == [files.part.id])
        #expect(try await mac.vault.release(files.whole.id) == 0)
    }

    @Test func otherDeviceCompletesMissingContent() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        let files = try await makeFiles(on: mac)
        let phone = try await Device("Phone", vaults, cloud)
        await phone.sync()
        try await download(files.part, on: phone)
        let missing = "\(files.part.id.hex)-2"
        try await cloud.device().delete([missing], in: .chunks)
        try await visitOtherAccount(mac)
        await mac.sync()
        #expect(await cloud.contents().values.sorted() == [0, 1, 1])

        let sent = await cloud.sentChunks().count
        await phone.sync()
        #expect(await cloud.sentChunks().dropFirst(sent) == [missing])
        #expect(await cloud.contents().values.sorted() == [1, 1, 1])
        #expect(try await phone.vault.status(of: files.part.id).state == .onDevice)
        await mac.sync()
        #expect(try await mac.vault.itemsWithMissingContent().isEmpty)
        try await download(files.part, on: mac)
    }

    @Test func interruptedCheckContinues() async throws {
        // One file in each request.
        var configuration = SyncConfiguration()
        configuration.maxBatchRecords = 1
        let mac = try await Device("Mac", vaults, cloud, configuration: configuration, failsOnce: true)
        for index in 0..<10 { _ = try await mac.importFile("\(index).txt", chunks: 1, vaults) }
        await mac.sync()
        try await visitOtherAccount(mac)
        let before = await cloud.calls.count
        let count = Mutex(0)
        await cloud.setBeforeCall { [cloud] call in
            guard call.operation == .existing, call.zone == .chunks else { return }
            let isFourth = count.withLock {
                $0 += 1
                return $0 == 4
            }
            if isFourth { await cloud.fail(.before(.offline), at: call.number) }
        }
        await mac.sync()
        #expect(await checkedChunks(after: before).count == 4)
        await mac.close()

        let reopened = try await Device("Mac", vaults, cloud, configuration: configuration)
        let after = await cloud.calls.count
        await reopened.sync()
        #expect(await checkedChunks(after: after).count == 7)
        #expect(Set(await checkedChunks(after: before).flatMap(\.self)).count == 10)
        for file in try await reopened.vault.children(of: nil) {
            #expect(try await reopened.vault.release(file.id) == 0)
        }
    }

    /// The server may take fewer records than the engine asks about.
    @Test func largeCheckIsSplit() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        let file = try await mac.importFile("a.mov", chunks: 50, vaults)
        await mac.sync()
        try await visitOtherAccount(mac)
        await cloud.setLimits(recordsPerRequest: 20)
        await mac.sync()
        #expect(try await mac.vault.release(file.id) == 0)
    }

    @Test func offlineDoesNotSuspend() async throws {
        let mac = try await Device("Mac", vaults, cloud, failsOnce: true)
        let file = try await mac.importFile("a.jpg", chunks: 2, vaults)
        await mac.sync()
        mac.cloud.setOffline(true)
        await mac.sync()
        #expect(try await mac.vault.release(file.id) == 0)
        #expect(try await mac.vault.status(of: file.id).state == .inCloudOnly)
    }

    // MARK: Another account

    @Test func otherAccountIsUsedOnlyByDecision() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        let files = try await makeFiles(on: mac)
        let other = try TestVaults()
        let stranger = try await Device("Stranger", other, cloud)
        stranger.cloud.signIn(to: "taken")
        _ = try await stranger.importFile("b.jpg", chunks: 1, other)
        await stranger.sync()
        let taken = await cloud.records(in: .catalog, account: "taken")

        mac.cloud.signIn(to: "taken")
        await mac.sync()
        #expect(try await !mac.engine.useCurrentAccount())
        #expect(try await mac.store.account() == FakeCloud.defaultAccount)
        #expect(await cloud.records(in: .catalog, account: "taken") == taken)

        mac.cloud.signIn(to: "other")
        let before = await cloud.calls.count
        for _ in 0..<20 { await mac.sync() }
        #expect(await cloud.calls.dropFirst(before).allSatisfy { $0.operation == .accountID })

        #expect(try await mac.engine.useCurrentAccount())
        await mac.engine.waitUntilIdle()
        await mac.sync()
        #expect(try await mac.isSettled)
        #expect(try await mac.store.account() == "other")
        // The whole file with its content, of the others only what is here to be told.
        #expect(
            await cloud.records(in: .chunks, account: "other").keys.filter { $0.hasPrefix(files.whole.id.hex) }.count
                == 3)
        #expect(await cloud.records(in: .catalog, account: "other").count == 4)
        #expect(
            await cloud.records(in: .catalog, account: "other").values.compactMap(\.content).filter { $0 == 1 }.count
                == 1)
        #expect(try await states(of: files, on: mac) == [.onDevice, .missing, .missing])
        #expect(try await mac.vault.release(files.whole.id) == 0)
        // What was in the first account stays there.
        #expect(await cloud.contents().values.sorted() == [1, 1, 1])
    }

    /// What was found out about the first account does not apply to the new one.
    @Test func newAccountStartsWithoutStateOfTheOld() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        await mac.sync()
        #expect(mac.cloud.subscriptions == 1)
        await cloud.setQuota(await cloud.usedBytes())
        let file = try await mac.importFile("a.jpg", chunks: 2, vaults)
        await mac.sync()
        #expect(try await mac.state.pause == .storageFull)

        mac.cloud.signIn(to: "other")
        await mac.engine.startCycle()
        await mac.engine.waitUntilIdle()
        #expect(try await mac.engine.useCurrentAccount())
        await mac.engine.waitUntilIdle()
        #expect(try await mac.isSettled)
        #expect(await cloud.records(in: .chunks, account: "other").count == 2)
        #expect(try await mac.vault.status(of: file.id).state == .onDevice)
        #expect(mac.cloud.subscriptions == 2)
    }

    /// Removing the vault has made room, so the decision does not wait for the next try.
    @Test func uploadAgainTriesFullStorage() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        await mac.sync()
        await cloud.setQuota(await cloud.usedBytes())
        _ = try await mac.importFile("a.jpg", chunks: 2, vaults)
        await mac.sync()
        #expect(try await mac.state.pause == .storageFull)

        await cloud.removeAllData()
        await cloud.setQuota(nil)
        await mac.engine.startCycle()
        await mac.engine.waitUntilIdle()
        #expect(try await mac.state.pause == .removedFromCloud)
        try await mac.engine.uploadAgain()
        await mac.engine.waitUntilIdle()
        #expect(try await mac.isSettled)
        #expect(await cloud.records(in: .chunks).count == 2)
    }

    // MARK: Loss of zones

    @Test(arguments: CloudZone.allCases) func lossOfOneZone(_ zone: CloudZone) async throws {
        let mac = try await Device("Mac", vaults, cloud)
        let files = try await makeFiles(on: mac)
        await cloud.removeZone(zone)
        let before = await cloud.calls.count
        for _ in 0..<3 { await mac.sync() }
        #expect(try await mac.state.pause == .removedFromCloud)
        #expect(await cloud.calls.dropFirst(before).allSatisfy { [.accountID, .zoneIDs].contains($0.operation) })
        #expect(try await localChunks(of: files, on: mac) == [3, 1, 0])
        let expected: [ItemState] =
            zone == .thumbnails
            ? [.onDevice, .partial(percent: 33), .inCloudOnly] : [.onlyOnThisDevice, .missing, .missing]
        #expect(try await states(of: files, on: mac) == expected)
        let missing = zone == .thumbnails ? [] : [files.part.id, files.released.id]
        #expect(try await mac.vault.itemsWithMissingContent().map(\.id) == missing)
        for file in [files.whole, files.part] {
            await #expect(throws: StorageError.self) { try await mac.vault.release(file.id) }
        }
        #expect(try await localChunks(of: files, on: mac) == [3, 1, 0])
    }

    @Test func recreatedZoneIsNotTheOldOne() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        let files = try await makeFiles(on: mac)
        await cloud.removeAllData()
        try await cloud.device().createZones(Set(CloudZone.allCases))
        let isRefused = Mutex(false)
        await cloud.setBeforeCall { call in
            guard call.operation == .existing else { return }
            do { _ = try await mac.vault.release(files.whole.id) } catch { isRefused.withLock { $0 = true } }
        }
        let sent = await cloud.sentChunks().count
        await mac.sync()
        #expect(isRefused.withLock { $0 })
        #expect(try await mac.isSettled)
        #expect(
            Set(await cloud.sentChunks().dropFirst(sent)).isSuperset(of: (0..<3).map { "\(files.whole.id.hex)-\($0)" }))
        #expect(await cloud.contents().values.sorted() == [0, 0, 1])
        #expect(await cloud.records(in: .catalog)[SyncStore.headerName] != nil)
        #expect(await cloud.records(in: .thumbnails).count == 3)
        #expect(try await states(of: files, on: mac) == [.onDevice, .missing, .missing])
    }

    /// Another vault took the place of this one.
    @Test func recreatedZonesOfAnotherVaultAreLeftAlone() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        let files = try await makeFiles(on: mac)
        await cloud.removeAllData()
        let other = try TestVaults()
        let stranger = try await Device("Stranger", other, cloud)
        _ = try await stranger.importFile("b.jpg", chunks: 1, other)
        await stranger.sync()
        let records = await cloud.records(in: .catalog)
        for _ in 0..<3 { await mac.sync() }
        #expect(try await mac.state.pause == .otherVault)
        #expect(await cloud.records(in: .catalog) == records)
        #expect(await cloud.records(in: .chunks).count == 1)
        #expect(try await localChunks(of: files, on: mac) == [3, 1, 0])
    }

    @Test func uploadAgainIsCompletedByOtherDevice() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        let phone = try await Device("Phone", vaults, cloud)
        let first = try await mac.importFile("x.jpg", chunks: 3, vaults)
        let second = try await phone.importFile("y.jpg", chunks: 4, vaults)
        for device in [mac, phone, mac] { await device.sync() }
        await cloud.removeAllData()
        for device in [mac, phone] {
            await device.sync()
            #expect(try await device.state.pause == .removedFromCloud)
        }

        try await mac.engine.uploadAgain()
        await mac.engine.waitUntilIdle()
        #expect(try await mac.isSettled)
        #expect(await cloud.contents().values.sorted() == [0, 1])
        #expect(try await mac.vault.itemsWithMissingContent().map(\.id) == [second.id])
        // Without a question.
        await phone.sync()
        #expect(try await phone.isSettled)
        #expect(await cloud.contents().values.sorted() == [1, 1])
        await mac.sync()
        #expect(try await mac.vault.itemsWithMissingContent().isEmpty)
        try await download(second, on: mac)
        try await download(first, on: phone)
    }

    /// Each device has another part of the file, so only together they have it whole.
    @Test func devicesCompleteFileTogether() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        let files = try await makeFiles(on: mac)
        let phone = try await Device("Phone", vaults, cloud)
        await phone.sync()
        try await phone.engine.requestChunks([1, 2], of: files.part.id, priority: .opened)
        await cloud.removeZone(.chunks)
        for device in [mac, phone] { await device.sync() }
        try await mac.engine.uploadAgain()
        await mac.engine.waitUntilIdle()
        for device in [phone, mac, phone, mac] { await device.sync() }
        // The plan promises only files that some device has whole; nothing may be lost or called complete.
        #expect(try await mac.vault.chunkCounts(of: files.part.id).local == 1)
        #expect(try await phone.vault.chunkCounts(of: files.part.id).local == 2)
        #expect(await cloud.contents().values.sorted() == [0, 0, 1])
    }

    @Test func lostCatalogKeepsChunks() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        let files = try await makeFiles(on: mac)
        await cloud.removeZone(.catalog)
        await mac.sync()
        let sent = await cloud.sentChunks().count
        try await mac.engine.uploadAgain()
        await mac.engine.waitUntilIdle()
        #expect(try await mac.isSettled)
        #expect(await cloud.sentChunks().count == sent)
        #expect(await cloud.contents().values.sorted() == [1, 1, 1])
        #expect(try await states(of: files, on: mac) == [.onDevice, .partial(percent: 33), .inCloudOnly])
        #expect(try await mac.vault.release(files.whole.id) == 0)
        try await download(files.released, on: mac)
    }

    @Test func vaultStaysOnlyHere() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        let files = try await makeFiles(on: mac)
        // Only after the loss.
        #expect(try await !mac.engine.leaveCloud())
        try await mac.engine.uploadAgain()
        await cloud.removeAllData()
        await mac.sync()
        #expect(try await mac.engine.leaveCloud())
        #expect(try await mac.store.account() == nil)
        #expect(try await mac.store.zoneIDs().isEmpty)
        #expect(try await states(of: files, on: mac) == [.onlyOnThisDevice, .missing, .missing])
        await #expect(throws: StorageError.self) { try await mac.vault.release(files.whole.id) }
        #expect(try await mac.vault.itemsWithMissingContent().map(\.id) == [files.part.id, files.released.id])
        // Nothing may bind it again, not even an engine that is still used by mistake.
        let calls = await cloud.calls.count
        await mac.engine.vaultChanged()
        await mac.sync()
        #expect(await cloud.calls.count == calls)
        #expect(try await mac.store.account() == nil)
    }
}
