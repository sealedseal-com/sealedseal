import Foundation
import SealedSealCore
import SealedSealFakeCloud
import SealedSealStorage
import Synchronization
import Testing

@testable import SealedSealSync

/// Answers of iCloud that are stored only after the sync has stopped or a zone was lost. Nothing may count as confirmed
/// then: the copy on this device may be the only one.
@Suite(.timeLimit(.minutes(2))) struct LateAnswerTests {
    enum Loss: CaseIterable, Sendable {
        case signOut, zone

        var pause: SyncState.Pause { self == .zone ? .removedFromCloud : .noAccount }
    }

    private let vaults: TestVaults
    private let cloud = FakeCloud()

    init() throws { vaults = try TestVaults() }

    private func lose(_ loss: Loss, on device: Device) async throws {
        switch loss {
        case .signOut: device.cloud.signIn(to: nil)
        case .zone: await cloud.removeZone(.chunks)
        }
        await device.engine.syncNow()
        #expect(try await device.state.pause == loss.pause)
    }

    /// Holds the answers of this kind. They are already on this device, so the end of the transfers does not stop them.
    private func holdAnswers(_ operation: FakeCloud.Call.Operation, _ isOpen: @escaping @Sendable () -> Bool) async {
        await cloud.setAfterCall { call in
            while call.operation == operation, !isOpen() { await Task.yield() }
        }
    }

    private func waitForCall(_ operation: FakeCloud.Call.Operation) async {
        while await !cloud.calls.contains(where: { $0.operation == operation }) { await Task.yield() }
    }

    /// The vault is busy when the chunk should be stored, and gets to it only after the loss.
    @Test(arguments: Loss.allCases) func requestedChunkWaitingForVaultIsNotConfirmed(_ loss: Loss) async throws {
        let mac = try await Device("Mac", vaults, cloud)
        let file = try await mac.importFile("a.mov", chunks: 1, vaults).id
        await mac.sync()
        let clock = TestClock()
        let phone = try await Device("Phone", vaults, cloud, vaultClock: clock)
        await phone.sync()

        let isOpen = Mutex(false)
        await holdAnswers(.loadChunk) { isOpen.withLock { $0 } }
        let reader = Task { try await phone.engine.requestChunks([0], of: file, priority: .opened) }
        await waitForCall(.loadChunk)
        clock.holdVault()
        let work = Task { try await phone.vault.createFolder(named: "A", in: nil) }
        while !clock.stopsVault { await Task.yield() }
        isOpen.withLock { $0 = true }
        // Nothing tells that the chunk waits for the vault. When this is too short, the test only proves less.
        try await Task.sleep(for: .milliseconds(200))
        try await lose(loss, on: phone)
        clock.release()

        _ = try await work.value
        await #expect(throws: (any Error).self) { try await reader.value }
        await phone.engine.waitUntilIdle()
        #expect(try await phone.vault.chunkCounts(of: file) == (0, 1))
    }

    @Test(arguments: Loss.allCases) func sentChunkIsNotConfirmed(_ loss: Loss) async throws {
        let mac = try await Device("Mac", vaults, cloud)
        await mac.sync()
        let file = try await mac.importFile("a.mov", chunks: 1, vaults)
        let isOpen = Mutex(false)
        await holdAnswers(.saveChunk) { isOpen.withLock { $0 } }
        await mac.engine.syncNow()
        await waitForCall(.saveChunk)
        try await lose(loss, on: mac)
        isOpen.withLock { $0 = true }
        await mac.engine.waitUntilIdle()
        #expect(try await mac.store.nextUpload()?.chunks == [0])
        await #expect(throws: StorageError.notInCloudYet(files: 1)) { try await mac.vault.release(file.id) }
    }

    /// What was saved into a zone that is lost now must be sent again, thumbnails and entries too.
    @Test(arguments: [CloudZone.catalog, .thumbnails]) func savedRecordsStayQueued(_ zone: CloudZone) async throws {
        let mac = try await Device("Mac", vaults, cloud)
        await mac.sync()
        _ = try await mac.importFile("a.jpg", chunks: 1, vaults)
        await cloud.setAfterCall { call in
            if call.operation == .save, call.zone == zone { try? await mac.store.zoneLost(zone) }
        }
        await mac.engine.syncNow()
        let store = mac.store
        let waiting =
            zone == .catalog
            ? try await store.nextEntries(limit: 10, maxBytes: 1_000_000)
            : try await store.nextThumbnails(limit: 10, maxBytes: 1_000_000)
        #expect(waiting.count == 1)
        #expect(waiting.allSatisfy { $0.systemFields == nil })
    }
}
