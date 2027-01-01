import SealedSealCore
import SealedSealFakeCloud
import SealedSealStorage
import Synchronization
import Testing

@testable import SealedSealCloudKit
@testable import SealedSealSync

@MainActor private final class FakeRequests: WakeRequests {
    private(set) var isWaiting = false
    private(set) var submissions = 0

    func submit() { (isWaiting, submissions) = (true, submissions + 1) }
    func cancel() { isWaiting = false }
}

/// Holds the chunks in the daemon until it opens.
private final class WakeGate: Sendable {
    private let state = Mutex(false)
    var isOpen: Bool { state.withLock { $0 } }
    func open() { state.withLock { $0 = true } }
}

/// Only remembers the order of the calls.
private actor RecordingTarget: SyncTarget {
    func setVisible(_ isVisible: Bool) {}
    func setRegistered(_ isRegistered: Bool) {}
    func sendChanges() {}
    func isAllHandedOver() -> Bool { false }

    private(set) var calls: [String] = []

    func synchronize() { calls.append("synchronize") }
    func networkReturned() {}
    func networkChanged(to network: NetworkKind) {}
    func pauseTransfers() { calls.append("pause") }
    func resumeTransfers() { calls.append("resume") }
    func waitUntilIdle() { calls.append("wait") }
}

/// The app woken by the system to finish an upload (#228).
@Suite(.timeLimit(.minutes(2))) struct UploadWakeTests {
    private let vaults: TestVaults
    private let cloud = FakeCloud()
    private let daemon: FakeDaemon

    init() async throws {
        vaults = try TestVaults()
        daemon = await FakeDaemon(cloud)
    }

    private func phone() async throws -> Device { try await Device("Phone", vaults, cloud, daemon: daemon) }

    private func eventually(_ condition: () async throws -> Bool) async rethrows -> Bool {
        let end = ContinuousClock.now + .seconds(30)
        while ContinuousClock.now < end {
            if try await condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return false
    }

    /// Imports a file and waits until all of it is handed over. The daemon sends nothing until the returned gate opens.
    private func handOver(_ device: Device, chunks: Int) async throws -> WakeGate {
        let gate = WakeGate()
        await device.sync()
        await cloud.setBeforeCall { call in
            guard call.operation == .saveChunk else { return }
            while !gate.isOpen, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(2)) }
        }
        _ = try await device.importFile("a.mov", chunks: chunks, vaults)
        await device.engine.transferRequested()
        #expect(try await !device.state.isHandedOver)
        await device.engine.syncNow()
        #expect(try await eventually { try await device.state.isHandedOver })
        #expect(try await device.store.handovers().flatMap(\.chunks).count == chunks)
        return gate
    }

    /// Wakes the app and returns what the system was told.
    @MainActor private func wake(_ device: Device) async -> Bool {
        let wakes = UploadWakes(target: device.engine, requests: FakeRequests()) { false }
        return await withCheckedContinuation { continuation in _ = wakes.wake { continuation.resume(returning: $0) } }
    }

    /// The process survived, so it still knows which entry belongs to the file, also while the vault is locked.
    @Test func lockedVaultSendsLastEntry() async throws {
        let device = try await phone()
        let gate = try await handOver(device, chunks: 20)
        await device.engine.attach(nil)
        await device.engine.pauseTransfers()
        #expect(await cloud.contents().values.first == 0)
        gate.open()
        #expect(await wake(device))
        #expect(await cloud.contents().values.first == 1)
        #expect(await cloud.sentChunks().count == 20)
        #expect(try await device.store.handovers().isEmpty)
        #expect(try await !device.state.isHandedOver)
        await device.close()
    }

    /// Without the process the chunks are confirmed, and the entry waits for the unlock.
    @Test func newProcessConfirmsChunks() async throws {
        let first = try await phone()
        let gate = try await handOver(first, chunks: 20)
        await first.die()
        gate.open()
        let device = try await phone()
        await device.engine.attach(nil)
        #expect(await wake(device))
        #expect(try await device.store.waiting().bytes == 0)
        #expect(await cloud.contents().values.first == 0)
        await device.engine.attach(device.vault)
        await device.sync()
        #expect(await cloud.contents().values.first == 1)
        #expect(await cloud.sentChunks().count == 20)
        await device.close()
    }

    /// The system gets its answer at once, only once, and the operations stay.
    @Test @MainActor func endOfTimeStopsNothing() async throws {
        let device = try await phone()
        let gate = try await handOver(device, chunks: 20)
        let operations = daemon.known
        var answers: [Bool] = []
        let requests = FakeRequests()
        let wakes = UploadWakes(target: device.engine, requests: requests) { false }
        let expire = wakes.wake { answers.append($0) }
        #expect(requests.isWaiting)
        expire()
        #expect(answers == [false])
        #expect(daemon.known == operations && !daemon.isIdle)
        gate.open()
        await device.engine.waitUntilIdle()
        await device.sync()
        #expect(answers == [false])
        #expect(await cloud.sentChunks().count == 20)
        await device.close()
    }

    /// Otherwise a cycle that takes long could replace operations that only wait for their turn.
    @Test @MainActor func wakeSaysFirstThatNobodyIsInApp() async {
        for isActive in [false, true] {
            let target = RecordingTarget()
            let wakes = UploadWakes(target: target, requests: FakeRequests()) { isActive }
            let isComplete = await withCheckedContinuation { continuation in
                _ = wakes.wake { continuation.resume(returning: $0) }
            }
            #expect(isComplete)
            #expect(await target.calls == (isActive ? [] : ["pause"]) + ["synchronize", "wait"])
        }
    }

    /// All chunks are confirmed, but the entry could not be sent. Only a wake can send it before the next opening.
    @Test @MainActor func wakeStaysRequestedForLastEntry() async throws {
        let device = try await phone()
        let gate = try await handOver(device, chunks: 5)
        await device.engine.attach(nil)
        let requests = FakeRequests()
        let wakes = UploadWakes(target: device.engine, requests: requests) { false }
        try await wakes.take(device.state)
        await cloud.setBeforeCall { [cloud] call in
            guard call.operation == .save, call.zone == .catalog else { return }
            await cloud.fail(.before(.other(code: 15)), at: call.number)
        }
        gate.open()
        await device.engine.waitUntilIdle()
        var state = SyncState()
        state.phase = .sending
        wakes.take(state)
        try await wakes.take(device.state)
        #expect(try await device.state.waitingBytes == 0)
        #expect(await cloud.contents().values.first == 0)
        #expect(requests.isWaiting)

        await cloud.setBeforeCall(nil)
        #expect(await wake(device))
        #expect(await cloud.contents().values.first == 1)
        try await wakes.take(device.state)
        #expect(!requests.isWaiting)
        await device.close()
    }

    @Test @MainActor func wakeIsRequestedOnlyWhileContentWaits() async throws {
        let device = try await phone()
        let requests = FakeRequests()
        let wakes = UploadWakes(target: device.engine, requests: requests) { true }
        var state = SyncState()
        wakes.take(state)
        #expect(requests.submissions == 0)
        (state.phase, state.waitingBytes) = (.sending, 5)
        wakes.take(state)
        state.waitingBytes = 3
        wakes.take(state)
        #expect(requests.submissions == 1 && requests.isWaiting)
        (state.phase, state.waitingBytes) = (.idle, 0)
        wakes.take(state)
        #expect(!requests.isWaiting)
        // Nothing can be sent until the user does something.
        (state.waitingBytes, state.pause) = (5, .noAccount)
        wakes.take(state)
        #expect(requests.submissions == 1)

        // Started by the system: what waits is known only after the first cycle.
        let started = UploadWakes(target: device.engine, requests: requests) { true }
        _ = started.wake { _ in }
        started.take(SyncState())
        #expect(requests.isWaiting)
        await device.engine.waitUntilIdle()
        await device.close()
    }
}
