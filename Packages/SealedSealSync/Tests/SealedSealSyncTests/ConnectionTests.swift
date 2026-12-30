import Foundation
import SealedSealCore
import SealedSealFakeCloud
import SealedSealStorage
import Synchronization
import Testing

@testable import SealedSealSync

private struct Devices {
    let mac: Device
    let phone: Device
    let file: FileID
}

/// Downloads, deletions and the validity of confirmations meeting each other.
@Suite(.timeLimit(.minutes(2))) struct ConnectionTests {
    private let vaults: TestVaults
    private let cloud = FakeCloud()

    init() throws { vaults = try TestVaults() }

    /// A file complete in iCloud and another device that knows only its entry.
    private func devices(chunks: Int) async throws -> Devices {
        let mac = try await Device("Mac", vaults, cloud)
        let file = try await mac.importFile("a.mov", chunks: chunks, vaults)
        await mac.sync()
        let phone = try await Device("Phone", vaults, cloud)
        await phone.sync()
        return Devices(mac: mac, phone: phone, file: file.id)
    }

    private func delete(_ id: FileID, on device: Device) async throws {
        try await device.vault.moveToTrash(id)
        try await device.vault.deletePermanently(id)
    }

    /// Holds the loads of the device until the gate opens, and returns once one of them waits.
    private func pinAndHoldLoads(of id: FileID, on phone: Device, _ gate: Gate) async throws {
        await cloud.setBeforeCall { call in if call.operation == .loadChunk { await gate.wait() } }
        try await phone.vault.pin(id)
        await phone.engine.syncNow()
        while await !cloud.calls.contains(where: { $0.operation == .loadChunk }) { await Task.yield() }
    }

    /// The device has not fetched the deletion yet, so all it sees is that the chunks are gone.
    @Test func fileDeletedElsewhereIsNotDamaged() async throws {
        let devices = try await devices(chunks: 3)
        let (mac, phone, file) = (devices.mac, devices.phone, devices.file)
        try await delete(file, on: mac)
        await mac.sync()
        #expect(await cloud.records(in: .chunks).isEmpty)

        let deleted = Mutex<Set<FileID>>([])
        await phone.engine.attach(phone.vault) { changes in deleted.withLock { $0.formUnion(changes.deleted) } }
        await #expect(throws: StorageError.itemNotFound) {
            try await phone.engine.requestChunks([1], of: file, priority: .playback)
        }
        #expect(try await phone.state.failure == nil)
        #expect(try await phone.vault.children(of: nil).isEmpty)
        #expect(deleted.withLock { $0 } == [file])
    }

    @Test(arguments: [false, true]) func pinnedFileDeletedElsewhereIsNotDamaged(isLocked: Bool) async throws {
        let devices = try await devices(chunks: 5)
        let (mac, phone, file) = (devices.mac, devices.phone, devices.file)
        let gate = Gate()
        try await pinAndHoldLoads(of: file, on: phone, gate)
        if isLocked { await phone.engine.attach(nil) }
        try await delete(file, on: mac)
        await mac.sync()
        gate.open()
        await phone.engine.waitUntilIdle()
        #expect(try await phone.state.failure == nil)

        if isLocked { await phone.engine.attach(phone.vault) }
        await phone.sync()
        #expect(try await phone.vault.children(of: nil).isEmpty)
        #expect(try await phone.state.failure == nil)
        #expect(try await phone.state.downloadProgress.isEmpty)
    }

    @Test func fileDeletedHereWhileLoadingLeavesNothing() async throws {
        let devices = try await devices(chunks: 5)
        let (phone, file) = (devices.phone, devices.file)
        let gate = Gate()
        try await pinAndHoldLoads(of: file, on: phone, gate)
        let reader = Task { try await phone.engine.requestChunks([4], of: file, priority: .playback) }
        while await phone.engine.waitingRequests == 0 { await Task.yield() }
        try await delete(file, on: phone)
        // Removes the chunks from iCloud before the loads get to them.
        await phone.engine.syncNow()
        gate.open()
        await phone.engine.waitUntilIdle()
        await #expect(throws: StorageError.itemNotFound) { try await reader.value }
        #expect(await cloud.records(in: .chunks).isEmpty)
        for index in 0..<5 { #expect(try await !phone.store.isLocal(index, of: file)) }
        #expect(try await phone.state.failure == nil)
        #expect(try await phone.state.downloadProgress.isEmpty)
        #expect(try await phone.vault.usage().localBytes == 0)
    }

    /// Nothing confirms any more that the chunk is in iCloud, so it must not be stored as confirmed.
    @Test(arguments: [false, true]) func chunkOnItsWayDuringSignOutIsNotConfirmed(isPinned: Bool) async throws {
        let devices = try await devices(chunks: 1)
        let (phone, file) = (devices.phone, devices.file)
        let isOpen = Mutex(false)
        // The response is already here, so the end of the downloads does not stop it.
        await cloud.setAfterCall { call in
            while call.operation == .loadChunk, !isOpen.withLock({ $0 }) { await Task.yield() }
        }
        var reader: Task<Void, any Error>?
        if isPinned {
            try await phone.vault.pin(file)
            await phone.engine.syncNow()
        } else {
            reader = Task { try await phone.engine.requestChunks([0], of: file, priority: .opened) }
        }
        while await !cloud.calls.contains(where: { $0.operation == .loadChunk }) { await Task.yield() }
        phone.cloud.signIn(to: nil)
        await phone.engine.syncNow()
        #expect(try await phone.state.pause == .noAccount)
        isOpen.withLock { $0 = true }
        await phone.engine.waitUntilIdle()
        if let reader { await #expect(throws: CloudError.notSignedIn) { try await reader.value } }
        #expect(try await phone.vault.chunkCounts(of: file) == (0, 1))
    }

    // MARK: Before the only copy may be released

    /// The uploads go on for hours between two checks of the account, and the other one has zones of the same names.
    @Test func chunkSentToOtherAccountIsNotConfirmed() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        await mac.sync()
        try await cloud.device(account: "other").createZones(Set(CloudZone.allCases))
        let file = try await mac.importFile("a.mov", chunks: 12, vaults).id
        await cloud.setBeforeCall { call in
            if call.operation == .saveChunk, call.names[0].hasSuffix("-8") { mac.cloud.signIn(to: "other") }
        }
        await mac.sync()
        #expect(try await mac.state.pause == .otherAccount)
        #expect(await !cloud.records(in: .chunks, account: "other").isEmpty)
        await cloud.setBeforeCall(nil)

        mac.cloud.signIn(to: FakeCloud.defaultAccount)
        await mac.sync()
        #expect(await cloud.contents().values.first == 1)
        #expect(await cloud.records(in: .chunks).count == 12)
        try await mac.vault.release(file)
        try await mac.engine.requestChunks(Array(0..<12), of: file, priority: .opened)
    }

    /// Whatever the reason: what the server does not have when the file is to be completed is sent again, but not in a
    /// loop without an end when it says the same afterwards.
    @Test func missingChunkIsFoundBeforeCompletion() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        let file = try await mac.importFile("a.mov", chunks: 5, vaults).id
        await cloud.setBeforeCall { [cloud] call in
            guard call.operation == .existing else { return }
            try? await cloud.device().delete(["\(file.hex)-3"], in: .chunks)
        }
        await mac.sync()
        #expect(await cloud.contents().values.first == 0)
        #expect(await cloud.sentChunks().count == 6)
        await #expect(throws: StorageError.notInCloudYet(files: 1)) { try await mac.vault.release(file) }

        await cloud.setBeforeCall(nil)
        await mac.sync()
        await mac.sync()
        #expect(await cloud.contents().values.first == 1)
        #expect(await cloud.records(in: .chunks).count == 5)
        try await mac.vault.release(file)
    }

    /// Another device found out that iCloud does not have all of the content. This copy may be the only one.
    @Test func contentMarkedIncompleteIsNotReleased() async throws {
        let devices = try await devices(chunks: 2)
        let (mac, phone, file) = (devices.mac, devices.phone, devices.file)
        var entry = try #require(await cloud.records(in: .catalog).values.first { $0.content == 1 })
        entry.content = 0
        _ = try await phone.cloud.save([entry], in: .catalog, policy: .ifServerRecordUnchanged)
        try await mac.vault.setConfiguration(StorageConfiguration(cacheLimitBytes: 5000, keepEverythingLocal: false))
        await mac.sync()
        await #expect(throws: StorageError.cloudNotChecked) { try await mac.vault.release(file) }
        try await mac.vault.setConfiguration(StorageConfiguration(cacheLimitBytes: 0, keepEverythingLocal: false))
        #expect(try await mac.vault.chunkCounts(of: file) == (2, 2))
    }

    // MARK: The status of files

    private func state(of id: FileID, on device: Device) async throws -> ItemState {
        try await device.vault.status(of: id, transfers: device.engine.transfers).state
    }

    @Test func chunksOnTheirWayAreInTheStatus() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        let file = try await mac.importFile("a.mov", chunks: 12, vaults).id
        #expect(try await state(of: file, on: mac) == .onlyOnThisDevice)
        let gate = Gate()
        // The server has these chunks, but their confirmations are still on the way.
        await cloud.setAfterCall { call in
            if [.saveChunk, .loadChunk].contains(call.operation) { await gate.wait() }
        }
        await mac.engine.syncNow()
        while mac.engine.transfers[file] != 6 { await Task.yield() }
        #expect(try await state(of: file, on: mac) == .uploading(percent: 50))
        // A pause keeps the number.
        await mac.engine.stop()
        #expect(try await state(of: file, on: mac) == .uploading(percent: 50))
        gate.open()
        await mac.sync()
        #expect(mac.engine.transfers.isEmpty)
        #expect(try await state(of: file, on: mac) == .onDevice)

        let phone = try await Device("Phone", vaults, cloud)
        await phone.sync()
        #expect(try await state(of: file, on: phone) == .inCloudOnly)
        let phoneGate = Gate()
        await cloud.setAfterCall { call in if call.operation == .loadChunk { await phoneGate.wait() } }
        try await phone.vault.pin(file)
        await phone.engine.syncNow()
        while phone.engine.transfers[file] != 3 { await Task.yield() }
        #expect(try await state(of: file, on: phone) == .downloading(percent: 25))
        phoneGate.open()
        await phone.engine.waitUntilIdle()
        #expect(phone.engine.transfers.isEmpty)
        #expect(try await state(of: file, on: phone) == .onDevice)
    }

    /// The row keeps the number, and the status bar says why the upload waits.
    @Test func lostConnectionKeepsNumber() async throws {
        let retry = RetryPolicy(sleep: { _ in try await Task.sleep(for: .seconds(1000)) })
        let mac = try await Device("Mac", vaults, cloud, retry: retry)
        await mac.sync()
        let file = try await mac.importFile("a.mov", chunks: 10, vaults).id
        let gate = Gate()
        // The first six go together. None returns, and so no other one starts, before the connection is lost.
        await cloud.setAfterCall { [cloud] call in
            guard call.operation == .saveChunk else { return }
            if await cloud.sentChunks().count == 6 {
                mac.cloud.setOffline(true)
                gate.open()
            }
            await gate.wait()
        }
        await mac.engine.syncNow()
        while try await mac.state.pause != .offline { await Task.yield() }
        guard case .uploading(let percent) = try await state(of: file, on: mac) else {
            Issue.record("The upload has begun.")
            return
        }
        #expect((10...90).contains(percent))
        await mac.close()
    }
}

extension SyncEngine {
    fileprivate var waitingRequests: Int { downloadState.waitingRequests }
}
