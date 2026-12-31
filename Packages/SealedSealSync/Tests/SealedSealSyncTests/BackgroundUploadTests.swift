import Foundation
import SealedSealCore
import SealedSealFakeCloud
import SealedSealStorage
import Synchronization
import Testing

@testable import SealedSealSync

/// Holds the chunks in the daemon until it opens.
private final class DaemonGate: Sendable {
    private let state = Mutex(false)
    var isOpen: Bool { state.withLock { $0 } }
    func open() { state.withLock { $0 = true } }
}

/// Uploads the system goes on with while the app is suspended or closed (#228).
@Suite(.timeLimit(.minutes(2))) struct BackgroundUploadTests {
    enum Loss: CaseIterable, Sendable { case account, zone }

    private let vaults: TestVaults
    private let cloud = FakeCloud()
    private let daemon: FakeDaemon

    init() async throws {
        vaults = try TestVaults()
        daemon = await FakeDaemon(cloud)
    }

    private func phone(
        _ configuration: SyncConfiguration = SyncConfiguration(), clock: TestClock = TestClock(),
        time: ManualTime? = nil
    ) async throws -> Device {
        try await Device("Phone", vaults, cloud, configuration: configuration, clock: clock, time: time, daemon: daemon)
    }

    private func eventually(_ condition: () async throws -> Bool) async rethrows -> Bool {
        let end = ContinuousClock.now + .seconds(30)
        while ContinuousClock.now < end {
            if try await condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return false
    }

    /// Chunks wait in the daemon until the gate opens; those of the other names pass.
    private func hold(_ gate: DaemonGate, _ isHeld: @escaping @Sendable (String) -> Bool = { _ in true }) async {
        await cloud.setBeforeCall { call in
            guard call.operation == .saveChunk, isHeld(call.names[0]) else { return }
            while !gate.isOpen, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(2)) }
        }
    }

    /// Imports a file, hands it over and lets the system end the app while the chunks wait in the daemon.
    private func dieDuringUpload(chunks: Int, _ gate: DaemonGate) async throws -> FileID {
        let device = try await phone()
        await device.sync()
        await hold(gate)
        let file = try await device.importFile("a.mov", chunks: chunks, vaults)
        await device.engine.syncNow()
        let isHanded = try await eventually {
            try await device.store.handovers().flatMap(\.chunks).count == chunks && !daemon.known.isEmpty
        }
        #expect(isHanded)
        await device.die()
        return file.id
    }

    private func expectComplete(_ device: Device) async throws {
        #expect(await cloud.contents().values.allSatisfy { $0 == 1 })
        #expect(try await device.store.handovers().isEmpty)
        #expect(try await device.store.unconfirmedContents().isEmpty)
        #expect(try await device.isSettled)
        #expect(daemon.known.isEmpty)
    }

    // MARK: Return

    /// A file of 2 GB has about 500 chunks. All of them are handed over at once.
    @Test func closedAppFinishesAtNextStart() async throws {
        let gate = DaemonGate()
        _ = try await dieDuringUpload(chunks: 500, gate)
        #expect(daemon.known.count == 32)
        gate.open()
        #expect(await eventually { daemon.isIdle })
        #expect(await cloud.names(in: .chunks).count == 500)
        #expect(await cloud.contents().values.first == 0)

        let reopened = try await phone()
        #expect(try await reopened.store.nextUpload()?.chunks.count == 500)
        await reopened.sync()
        #expect(await cloud.sentChunks().count == 500)
        try await expectComplete(reopened)
        await reopened.close()
    }

    @Test func runningOperationsAreNotSentAgain() async throws {
        let gate = DaemonGate()
        let file = try await dieDuringUpload(chunks: 40, gate)
        let reopened = try await phone()
        await reopened.engine.syncNow()
        #expect(try await reopened.state.progress[file] == 0)
        #expect(await cloud.contents().values.first == 0)
        gate.open()
        await reopened.engine.waitUntilIdle()
        #expect(await cloud.sentChunks().count == 40)
        try await expectComplete(reopened)
        await reopened.close()
    }

    @Test func onlyFailedChunkIsSentAgain() async throws {
        let gate = DaemonGate()
        let file = try await dieDuringUpload(chunks: 20, gate)
        await cloud.setDuringTransfer { call, _ in
            if call.names[0].hasSuffix("-7") { throw CloudError.offline }
        }
        gate.open()
        #expect(await eventually { daemon.isIdle })
        await cloud.setDuringTransfer(nil)
        let reopened = try await phone()
        await reopened.sync()
        let sent = await cloud.sentChunks()
        #expect(sent.count == 21 && sent.last == "\(file.hex)-7")
        try await expectComplete(reopened)
        await reopened.close()
    }

    /// Some chunks arrived before the system forgot the operations. iCloud is asked first.
    @Test func forgottenOperationIsChecked() async throws {
        let gate = DaemonGate()
        let device = try await phone()
        await device.sync()
        await hold(gate) { $0.hasSuffix("-3") }
        _ = try await device.importFile("a.mov", chunks: 5, vaults)
        await device.engine.syncNow()
        #expect(await eventually { await (cloud.sentChunks().count, cloud.names(in: .chunks).count) == (4, 3) })
        await device.die()
        daemon.forgetEverything()
        gate.open()
        let before = await cloud.calls.count

        let reopened = try await phone()
        await reopened.sync()
        let calls = await cloud.calls.dropFirst(before)
        #expect(calls.filter { $0.operation == .saveChunk }.flatMap(\.names).count == 2)
        let asked = try #require(calls.first { $0.operation == .existing && $0.zone == .chunks })
        let sent = try #require(calls.first { $0.operation == .saveChunk })
        #expect(asked.names.count == 5 && asked.number < sent.number)
        try await expectComplete(reopened)
        await reopened.close()
    }

    /// Without the key the chunks are confirmed, but nothing tells which entry belongs to the file until the unlock.
    @Test func lockedVaultConfirmsChunksOnly() async throws {
        let gate = DaemonGate()
        _ = try await dieDuringUpload(chunks: 20, gate)
        gate.open()
        #expect(await eventually { daemon.isIdle })
        let reopened = try await phone()
        await reopened.engine.attach(nil)
        await reopened.sync()
        #expect(try await reopened.store.nextUpload() == nil)
        #expect(try await reopened.store.handovers().isEmpty)
        #expect(await cloud.contents().values.first == 0)
        await reopened.engine.attach(reopened.vault)
        await reopened.sync()
        #expect(await cloud.sentChunks().count == 20)
        try await expectComplete(reopened)
        await reopened.close()
    }

    // MARK: Losses

    /// What the daemon sent meanwhile does not count until iCloud was asked again.
    @Test(arguments: Loss.allCases) func lossMeanwhileConfirmsNothing(_ loss: Loss) async throws {
        let gate = DaemonGate()
        let file = try await dieDuringUpload(chunks: 20, gate)
        gate.open()
        #expect(await eventually { daemon.isIdle })
        let reopened = try await phone()
        switch loss {
        case .account: reopened.cloud.signIn(to: "other")
        case .zone: await cloud.removeZone(.chunks)
        }
        await reopened.sync()
        #expect(try await reopened.state.pause == (loss == .account ? .otherAccount : .removedFromCloud))
        #expect(try await reopened.store.nextUpload()?.chunks.count == 20)
        await #expect(throws: (any Error).self) { try await reopened.vault.release(file) }

        let sent = await cloud.sentChunks().count
        if loss == .account {
            reopened.cloud.signIn(to: FakeCloud.defaultAccount)
        } else {
            try await reopened.engine.uploadAgain()
        }
        for _ in 0..<3 { await reopened.sync() }
        // The original zone still has them, the new one nothing.
        #expect(await cloud.sentChunks().count == sent + (loss == .account ? 0 : 20))
        try await expectComplete(reopened)
        await reopened.close()
    }

    @Test func signingOutCancelsOperations() async throws {
        let gate = DaemonGate()
        _ = try await dieDuringUpload(chunks: 20, gate)
        let reopened = try await phone()
        reopened.cloud.signIn(to: nil)
        await reopened.sync()
        #expect(await eventually { daemon.isIdle })
        gate.open()
        #expect(await cloud.names(in: .chunks).isEmpty)
        reopened.cloud.signIn(to: FakeCloud.defaultAccount)
        for _ in 0..<2 { await reopened.sync() }
        try await expectComplete(reopened)
        await reopened.close()
    }

    /// Nothing of the deleted file may stay in iCloud, although its chunks were still on their way.
    @Test(arguments: [false, true]) func deletedFileLeavesNothing(_ isClosed: Bool) async throws {
        let gate = DaemonGate()
        var device = try await phone()
        await device.sync()
        await hold(gate) { !$0.hasSuffix("-0") }
        let file = try await device.importFile("a.mov", chunks: 20, vaults)
        await device.engine.syncNow()
        #expect(await eventually { await !cloud.names(in: .chunks).isEmpty })
        if isClosed {
            await device.die()
            device = try await phone()
        }
        try await device.vault.moveToTrash(file.id)
        try await device.vault.deletePermanently(file.id)
        await device.sync()
        gate.open()
        await device.sync()
        #expect(await cloud.names(in: .chunks).isEmpty)
        #expect(await cloud.contents().values.first == 2)
        #expect(try await device.store.handovers().isEmpty)
        #expect(try await device.isSettled)
        await device.close()
    }

    /// Another file shares the operation, so it is not cancelled, and the deletion waits for it.
    @Test func deletionWaitsForSharedOperation() async throws {
        let gate = DaemonGate()
        let device = try await phone()
        await device.sync()
        await hold(gate)
        let deleted = try await device.importFile("a.mov", chunks: 5, vaults)
        let kept = try await device.importFile("b.mov", chunks: 3, vaults)
        await device.engine.syncNow()
        #expect(await eventually { daemon.known.count == 1 })
        await device.die()

        let reopened = try await phone()
        try await reopened.vault.moveToTrash(deleted.id)
        try await reopened.vault.deletePermanently(deleted.id)
        await reopened.engine.syncNow()
        #expect(!daemon.isIdle)
        #expect(await !cloud.calls.contains { $0.operation == .delete && $0.zone == .chunks })
        gate.open()
        await reopened.sync()
        #expect(await cloud.names(in: .chunks) == Set((0..<3).map { "\(kept.id.hex)-\($0)" }))
        #expect(await cloud.contents().values.sorted() == [1, 2])
        #expect(try await reopened.store.handovers().isEmpty)
        await reopened.close()
    }

    // MARK: While the app runs

    /// The end of the time in the background stops nothing, and a file imported during an upload is handed over at once.
    @Test func pauseKeepsOperationsAndNewFileJoins() async throws {
        let gate = DaemonGate()
        let device = try await phone()
        await device.sync()
        await hold(gate)
        _ = try await device.importFile("a.mov", chunks: 20, vaults)
        await device.engine.syncNow()
        #expect(await eventually { daemon.known.count == 2 })
        await device.engine.pauseTransfers()
        #expect(try await !device.state.wasInterrupted)
        #expect(daemon.known.count == 2 && !daemon.isIdle)
        for name in ["b.jpg", "c.jpg", "d.jpg"] { _ = try await device.importFile(name, chunks: 1, vaults) }
        await device.engine.syncNow()
        #expect(try await eventually { try await device.store.handovers().flatMap(\.chunks).count == 23 })
        // Small files share an operation.
        #expect(daemon.known.count == 3)
        gate.open()
        await device.engine.resumeTransfers()
        await device.sync()
        #expect(await cloud.sentChunks().count == 23)
        try await expectComplete(device)
        await device.close()
    }

    /// Nothing at all moves, so the operation is cancelled, and iCloud is asked before its chunks are sent again.
    @Test func standingOperationIsReplaced() async throws {
        let (time, clock, gate) = (ManualTime(), TestClock(), DaemonGate())
        let device = try await phone(clock: clock, time: time)
        await hold(gate) { !$0.hasSuffix("-0") }
        _ = try await device.importFile("a.mov", chunks: 3, vaults)
        await device.engine.syncNow()
        #expect(await eventually { await cloud.sentChunks().count == 2 })
        let first = daemon.known
        // Away for longer than the limit, but awake for a moment now and then.
        await device.engine.pauseTransfers()
        for _ in 0..<40 {
            #expect(await eventually { time.waits.first == Watchdog.step })
            clock.advance(by: Watchdog.step)
            time.advance(by: Watchdog.step)
        }
        #expect(await eventually { time.waits.first == Watchdog.step })
        #expect(daemon.known == first && !daemon.isIdle)
        await device.engine.resumeTransfers()
        // Like a cable pulled out for more than two minutes.
        let isReplaced = await eventually {
            if time.waits.first == Watchdog.step, daemon.known == first {
                clock.advance(by: Watchdog.step)
                time.advance(by: Watchdog.step)
            }
            return !daemon.known.isEmpty && daemon.known.isDisjoint(with: first)
        }
        #expect(isReplaced)
        gate.open()
        await device.engine.waitUntilIdle()
        #expect(await cloud.sentChunks().filter { $0.hasSuffix("-0") }.count == 1)
        await device.sync()
        try await expectComplete(device)
        await device.close()
    }

    @Test func fullStorageStopsOperationsWithoutLoss() async throws {
        let device = try await phone()
        await device.sync()
        await cloud.setQuota(await cloud.usedBytes() + 5 * TestVaults.chunkSize)
        let file = try await device.importFile("a.mov", chunks: 40, vaults)
        await device.sync()
        #expect(try await device.state.pause == .storageFull)
        await #expect(throws: (any Error).self) { try await device.vault.release(file.id) }
        await cloud.setQuota(nil)
        for _ in 0..<2 { await device.sync() }
        try await expectComplete(device)
        await device.close()
    }

    /// A new entry does not fit into iCloud, so nothing is sent. The operation of a deleted file is settled anyway, because
    /// the deletion that frees the space waits for it.
    @Test func fullStorageDoesNotHoldBackDeletion() async throws {
        let gate = DaemonGate()
        let first = try await phone()
        await first.sync()
        await hold(gate) { !$0.hasSuffix("-0") }
        let deleted = try await first.importFile("a.mov", chunks: 5, vaults)
        await first.engine.syncNow()
        #expect(await eventually { await !cloud.names(in: .chunks).isEmpty })
        await first.die()

        let device = try await phone()
        try await device.vault.moveToTrash(deleted.id)
        try await device.vault.deletePermanently(deleted.id)
        _ = try await device.importFile("b.jpg", chunks: 1, vaults)
        await cloud.setQuota(await cloud.usedBytes())
        await device.sync()
        #expect(await cloud.names(in: .chunks).filter { $0.hasPrefix(deleted.id.hex) }.isEmpty)
        gate.open()
        await cloud.setQuota(nil)
        for _ in 0..<2 { await device.sync() }
        #expect(try await device.store.handovers().isEmpty)
        #expect(try await device.isSettled)
        await device.close()
    }

    /// What the system sent before the storage got full counts, and the rest is not sent until there is space.
    @Test func fullStorageOnlySettlesOperations() async throws {
        let gate = DaemonGate()
        _ = try await dieDuringUpload(chunks: 20, gate)
        await cloud.setDuringTransfer { call, _ in
            if call.names[0].hasSuffix("-7") { throw CloudError.storageFull }
        }
        gate.open()
        #expect(await eventually { daemon.isIdle })
        await cloud.setDuringTransfer(nil)
        let sent = await cloud.sentChunks().count
        let device = try await phone()
        _ = try await device.importFile("b.jpg", chunks: 1, vaults)
        await cloud.setQuota(await cloud.usedBytes())
        await device.sync()
        #expect(try await device.state.pause == .storageFull)
        #expect(try await device.store.handovers().isEmpty)
        #expect(try await device.store.nextUpload()?.chunks.count == 1)
        #expect(await cloud.sentChunks().count == sent)
        await cloud.setQuota(nil)
        for _ in 0..<2 { await device.sync() }
        try await expectComplete(device)
        await device.close()
    }

    /// The server takes only smaller operations.
    @Test func tooLargeOperationIsDivided() async throws {
        let device = try await phone()
        await device.sync()
        _ = try await device.importFile("a.mov", chunks: 40, vaults)
        let sent = await cloud.sentChunks().count
        await cloud.setDuringTransfer { [cloud] _, _ in
            if await cloud.sentChunks().count <= sent + 16 { throw CloudError.tooLarge }
        }
        for _ in 0..<3 { await device.sync() }
        #expect(await device.engine.handoverLimit.map { $0 < 16 } == true)
        try await expectComplete(device)
        await device.close()
    }

    @Test func recordsHaveNoNames() async throws {
        let gate = DaemonGate()
        let device = try await phone()
        await hold(gate)
        let file = try await device.importFile("secret-name.mov", chunks: 2, vaults)
        await device.engine.syncNow()
        #expect(try await eventually { try await !device.store.handovers().isEmpty })
        let handover = try #require(try await device.store.handovers().first)
        let text = try #require(String(data: JSONEncoder().encode(handover), encoding: .utf8))
        let entry = try await device.vault.recordName(of: file.id)
        #expect(!text.contains("secret-name") && !text.contains(entry))
        gate.open()
        await device.close()
    }
}

// MARK: - What moves

extension BackgroundUploadTests {
    /// What was sent without the app is shown in percent, but only what moves now counts as moving. The first operation is
    /// finished, the second one stands in the middle of a chunk.
    @Test func onlyNewProgressMovesAfterReturn() async throws {
        let (parts, part) = AsyncStream<Double>.makeStream()
        let clock = TestClock()
        let first = try await phone(clock: clock)
        await first.sync()
        await cloud.setDuringTransfer { call, progress in
            guard call.names[0].hasSuffix("-16") else { return }
            for await part in parts { progress(part) }
        }
        let file = try await first.importFile("a.mov", chunks: 20, vaults).id
        part.yield(0.5)
        await first.engine.syncNow()
        #expect(try await eventually { try await first.state.progress[file] == 82 })
        #expect(try await first.state.moving == [file])
        await first.die()

        let device = try await phone(clock: clock)
        let other = try await device.importFile("b.jpg", chunks: 1, vaults).id
        await device.engine.syncNow()
        #expect(try await eventually { try await device.state.progress[file] == 82 })
        #expect(try await device.store.nextUpload()?.chunks.count == 4)
        #expect(try await !device.state.moving.contains(file))

        clock.advance(by: 6)
        part.yield(0.9)
        #expect(try await eventually { try await device.state.moving.contains(file) })

        // Away for hours: the last progress is old.
        await device.engine.pauseTransfers()
        await device.engine.resumeTransfers()
        #expect(try await device.state.moving.isEmpty)
        part.finish()
        await device.engine.waitUntilIdle()
        await device.sync()
        #expect(try await device.state.progress[other] == nil)
        #expect(await cloud.sentChunks().count == 21)
        try await expectComplete(device)
        await device.close()
    }

    /// Of the files that share an operation only the one whose chunk is being sent moves.
    @Test func waitingFileInOperationDoesNotMove() async throws {
        let (parts, part) = AsyncStream<Double>.makeStream()
        let device = try await phone()
        await device.sync()
        await cloud.setDuringTransfer { _, progress in for await part in parts { progress(part) } }
        let sent = try await device.importFile("a.jpg", chunks: 1, vaults).id
        let waiting = try await device.importFile("b.jpg", chunks: 1, vaults).id
        await device.engine.syncNow()
        #expect(try await eventually { try await device.store.handovers().count == 1 })
        #expect(try await device.state.moving.isEmpty)
        part.yield(0.5)
        #expect(try await eventually { try await !device.state.moving.isEmpty })
        #expect(try await device.state.moving == [sent])
        #expect(try await device.state.progress[waiting] == 0)
        part.finish()
        await device.sync()
        #expect(try await device.state.moving.isEmpty)
        await device.close()
    }
}
