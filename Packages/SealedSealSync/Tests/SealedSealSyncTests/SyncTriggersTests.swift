import Foundation
import SealedSealCore
import SealedSealFakeCloud
import SealedSealStorage
import Synchronization
import Testing

@testable import SealedSealCloudKit
@testable import SealedSealSync

/// Time that passes only when the test says so.
private final class ManualTime: Sendable {
    private struct Wait {
        let end: Double
        let continuation: CheckedContinuation<Void, any Error>
    }

    private struct Content {
        var now = 0.0
        var waits: [UUID: Wait] = [:]
        var cancelled: Set<UUID> = []
    }

    private let content = Mutex(Content())

    /// Seconds from now to the end of each wait.
    var waits: [Double] { content.withLock { content in content.waits.values.map { $0.end - content.now }.sorted() } }

    func sleep(_ seconds: Double) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let isCancelled = content.withLock {
                    if $0.cancelled.contains(id) { return true }
                    $0.waits[id] = Wait(end: $0.now + seconds, continuation: continuation)
                    return false
                }
                if isCancelled { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            let wait = content.withLock {
                $0.cancelled.insert(id)
                return $0.waits.removeValue(forKey: id)
            }
            wait?.continuation.resume(throwing: CancellationError())
        }
    }

    func advance(by seconds: Double) {
        let ended = content.withLock { content in
            content.now += seconds
            let ended = content.waits.filter { $0.value.end <= content.now }
            for id in ended.keys { content.waits[id] = nil }
            return ended.values
        }
        for wait in ended { wait.continuation.resume() }
    }

    /// Until exactly these waits are left.
    func waitUntil(_ expected: [Double]) async {
        while waits != expected { await Task.yield() }
    }
}

@MainActor private final class FakeTransferTask: TransferTask {
    var isAccepted = true
    private(set) var shown: [TransferProgress] = []
    /// Of the tasks that ended.
    private(set) var results: [Bool] = []
    private(set) var starts = 0
    private(set) var expire: @MainActor () -> Void = {}
    var onFinish: () -> Void = {}

    func start(_ progress: TransferProgress, onExpiration: @escaping @MainActor () -> Void) -> Bool {
        starts += 1
        guard isAccepted else { return false }
        shown.append(progress)
        expire = onExpiration
        return true
    }

    func show(_ progress: TransferProgress) { shown.append(progress) }

    func finish(isComplete: Bool) {
        results.append(isComplete)
        onFinish()
    }
}

/// Only counts what it is asked for.
private actor FakeTarget: SyncTarget {
    enum Call { case synchronize, networkReturned, pause, resume }

    private(set) var calls: [Call] = []
    private let onCall = AsyncStream<Void>.makeStream()

    func synchronize() { add(.synchronize) }
    func networkReturned() { add(.networkReturned) }
    func pauseTransfers() { add(.pause) }
    func resumeTransfers() { add(.resume) }

    private func add(_ call: Call) {
        calls.append(call)
        onCall.continuation.yield()
    }

    func waitForCalls(_ count: Int) async {
        while calls.count < count { await Task.yield() }
    }
}

@Suite(.timeLimit(.minutes(1))) struct SyncTriggersTests {
    private let vaults: TestVaults
    private let cloud = FakeCloud()
    private let time = ManualTime()

    init() throws { vaults = try TestVaults() }

    /// An engine whose only clock is `time`.
    private func makeEngine(_ vault: VaultStore?) async throws -> SyncEngine {
        let engine = SyncEngine(
            store: try SyncStore(root: vaults.directory.appending(path: "Mac")), cloud: await cloud.device(),
            sleep: { [time] in try await time.sleep($0) })
        await engine.attach(vault)
        return engine
    }

    private func cycles() async -> Int {
        await cloud.calls.filter { $0.operation == .changes && $0.zone == .catalog }.count
    }

    // MARK: Events

    /// 20 changes in 1 second start one cycle, 2 seconds after the last one.
    @Test func eventsAreMerged() async throws {
        let vault = try vaults.open("Mac")
        let engine = try await makeEngine(vault)
        for number in 0..<20 {
            _ = try await vault.createFolder(named: "\(number)", in: nil)
            await engine.vaultChanged()
            await time.waitUntil([2])
            if number < 19 { time.advance(by: 0.0625) }
        }
        time.advance(by: 1.9375)
        await time.waitUntil([0.0625])
        #expect(await cycles() == 0)
        time.advance(by: 0.0625)
        await time.waitUntil([900])
        await engine.waitUntilIdle()
        #expect(await cycles() == 1)
        #expect(await cloud.contents().count == 20)
        await engine.stop()
    }

    @Test(arguments: [false, true]) func notificationStartsFetch(_ isLocked: Bool) async throws {
        let vault = try vaults.open("Mac")
        let engine = try await makeEngine(vault)
        await engine.syncNow()
        let phone = try await Device("Phone", vaults, cloud)
        _ = try await phone.vault.createFolder(named: "a", in: nil)
        await phone.sync()
        if isLocked { await engine.attach(nil) }

        let before = await cycles()
        #expect(await SyncTriggers(target: engine).notificationArrived())
        #expect(await cycles() == before + 1)
        #expect(try await vault.children(of: nil).count == (isLocked ? 0 : 1))
        // What arrived while the vault was locked is applied without the network.
        _ = try await vault.applyInbox()
        #expect(try await vault.children(of: nil).count == 1)
        await engine.stop()
    }

    @Test func missedNotificationIsCaughtUp() async throws {
        let vault = try vaults.open("Mac")
        let engine = try await makeEngine(vault)
        await engine.syncNow()
        await time.waitUntil([900])
        let phone = try await Device("Phone", vaults, cloud)
        _ = try await phone.vault.createFolder(named: "a", in: nil)
        await phone.sync()

        time.advance(by: 899)
        await time.waitUntil([1])
        #expect(try await vault.children(of: nil).isEmpty)
        time.advance(by: 1)
        await time.waitUntil([900])
        #expect(try await vault.children(of: nil).count == 1)
        await engine.stop()
    }

    /// The system must get its answer in time also when iCloud does not answer.
    @Test func notificationEndsInTime() async throws {
        let engine = try await makeEngine(try vaults.open("Mac"))
        let gate = AsyncStream<Void>.makeStream()
        await cloud.setBeforeCall { _ in for await _ in gate.stream {} }
        let triggers = SyncTriggers(target: engine) { [time] in try await time.sleep($0) }
        let result = Task { await triggers.notificationArrived() }
        await time.waitUntil([SyncTriggers.notificationLimit])
        time.advance(by: SyncTriggers.notificationLimit)
        #expect(await !result.value)
        gate.continuation.finish()
        await engine.stop()
    }

    @Test func startActivationAndNetworkStartSync() async throws {
        let target = FakeTarget()
        let activations = AsyncStream<Void>.makeStream()
        let network = AsyncStream<Bool>.makeStream()
        let running = Task {
            await SyncTriggers(target: target).run(activations: activations.stream, network: network.stream)
        }
        await target.waitForCalls(1)
        #expect(await target.calls == [.synchronize])
        activations.continuation.yield()
        await target.waitForCalls(3)
        #expect(await target.calls == [.synchronize, .resume, .synchronize])
        // The connection that was there from the beginning did not return.
        for isOnline in [true, true, false, false, true, true] { network.continuation.yield(isOnline) }
        activations.continuation.finish()
        network.continuation.finish()
        await running.value
        #expect(await target.calls == [.synchronize, .resume, .synchronize, .networkReturned])
    }

    /// A request that waits is repeated at once, not after its delay.
    @Test func returnedNetworkEndsWaiting() async throws {
        _ = try vaults.open("Mac")
        let device = await cloud.device()
        device.setOffline(true)
        let engine = SyncEngine(
            store: try SyncStore(root: vaults.directory.appending(path: "Mac")), cloud: device,
            retry: RetryPolicy(sleep: { _ in try await Task.sleep(for: .seconds(3600)) }))
        await engine.startCycle()
        for await state in engine.states where state.pause == .offline { break }
        device.setOffline(false)
        await engine.networkReturned()
        await engine.waitUntilIdle()
        #expect(await cloud.records(in: .catalog).keys.contains(SyncStore.headerName))
        await engine.stop()
    }

    @Test func subscriptionIsMadeOnce() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        for _ in 0..<3 { await mac.sync() }
        #expect(mac.cloud.subscriptions == 1)
        await mac.close()
    }

    // MARK: Transfers in the background

    @Test @MainActor func endedTaskPausesWithoutLoss() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        await mac.sync()
        _ = try await mac.importFile("a.txt", chunks: 20, vaults)
        // The task ends while the first chunks are on their way.
        let started = AsyncStream<Void>.makeStream()
        await cloud.setBeforeCall { call in
            guard call.operation == .saveChunk else { return }
            started.continuation.yield()
            while !Task.isCancelled { await Task.yield() }
        }
        let task = FakeTransferTask()
        let transfer = BackgroundTransfer(target: mac.engine, task: task, isActive: { false })
        transfer.take(largeState())
        await mac.engine.syncNow()
        for await _ in started.stream { break }
        let finished = AsyncStream<Void>.makeStream()
        task.onFinish = { finished.continuation.yield() }
        task.expire()
        for await _ in finished.stream { break }
        await mac.engine.waitUntilIdle()
        #expect(task.results == [false])
        #expect(await cloud.records(in: .chunks).isEmpty)
        #expect(try await mac.store.nextUpload()?.chunks.count == 20)

        // Cycles go on without the content.
        await cloud.setBeforeCall(nil)
        let sent = await cloud.sentChunks().count
        await mac.sync()
        #expect(await cloud.sentChunks().count == sent)

        await mac.engine.resumeTransfers()
        await mac.sync()
        #expect(await cloud.records(in: .chunks).count == 20)
        #expect(await cloud.contents().values.first == 1)
        await mac.close()
    }

    @Test func pauseStopsDownloadsToo() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        let file = try await mac.importFile("a.txt", chunks: 10, vaults)
        await mac.sync()
        await mac.close()
        let phone = try await Device("Phone", vaults, cloud)
        await phone.sync()
        try await phone.vault.setMode(.alwaysOffline, of: file.id)
        let started = AsyncStream<Void>.makeStream()
        await cloud.setBeforeCall { call in
            guard call.operation == .loadChunk else { return }
            started.continuation.yield()
            while !Task.isCancelled { await Task.yield() }
        }
        await phone.engine.syncNow()
        for await _ in started.stream { break }
        await phone.engine.pauseTransfers()
        await phone.engine.waitUntilIdle()
        await cloud.setBeforeCall(nil)
        await phone.sync()
        #expect(try await phone.vault.status(of: file.id).state == .downloading(percent: 0))
        #expect(try await phone.vault.chunkCounts(of: file.id).local == 0)

        await phone.engine.resumeTransfers()
        await phone.sync()
        #expect(try await phone.vault.status(of: file.id).state == .onDevice)
        await phone.close()
    }

    /// Somebody waits for the requested chunk, for example an export, but nobody for the pinned file.
    @Test func pauseFinishesOnlyRequestedChunks() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        let pinned = try await mac.importFile("a.txt", chunks: 10, vaults)
        let opened = try await mac.importFile("b.txt", chunks: 3, vaults)
        await mac.sync()
        await mac.close()
        var configuration = SyncConfiguration()
        configuration.parallelDownloads = 1
        let phone = try await Device("Phone", vaults, cloud, configuration: configuration)
        await phone.sync()
        let started = AsyncStream<Void>.makeStream()
        let gate = AsyncStream<Void>.makeStream()
        await cloud.setBeforeCall { call in
            guard call.operation == .loadChunk else { return }
            started.continuation.yield()
            for await _ in gate.stream {}
        }
        let request = Task { try await phone.engine.requestChunks([0], of: opened.id, priority: .opened) }
        for await _ in started.stream { break }
        try await phone.vault.setMode(.alwaysOffline, of: pinned.id)
        await phone.engine.syncNow()
        await phone.engine.pauseTransfers()
        gate.continuation.finish()
        try await request.value
        await phone.engine.waitUntilIdle()
        #expect(await cloud.calls.filter { $0.operation == .loadChunk }.flatMap(\.names) == ["\(opened.id.hex)-0"])

        await phone.engine.resumeTransfers()
        await phone.sync()
        #expect(try await phone.vault.status(of: pinned.id).state == .onDevice)
        await phone.close()
    }

    private func largeState(requests: Int = 1, waiting: Int64 = 60_000_000) -> SyncState {
        var state = SyncState()
        (state.transferRequests, state.waitingBytes, state.phase) = (requests, waiting, .sending)
        return state
    }

    @Test @MainActor func taskStartsOnlyForLargeNewContent() {
        let task = FakeTransferTask()
        let transfer = BackgroundTransfer(target: FakeTarget(), task: task, isActive: { true })
        // Left from the last time, then a small import.
        transfer.take(largeState(requests: 0))
        transfer.take(largeState(waiting: 50_000_000))
        #expect(task.starts == 0)
        task.isAccepted = false
        transfer.take(largeState())
        transfer.take(largeState())
        #expect(task.starts == 1)
        task.isAccepted = true
        transfer.take(largeState(requests: 2))
        transfer.take(largeState(requests: 3))
        #expect(task.starts == 2)
    }

    @Test @MainActor func taskEndsWithTransfer() throws {
        let task = FakeTransferTask()
        let transfer = BackgroundTransfer(target: FakeTarget(), task: task, isActive: { true })
        let id = try #require(FileID(hex: String(repeating: "ab", count: 16)))
        var state = largeState()
        state.progress = [id: 0]
        transfer.take(state)
        // Sent, confirmed, and more added meanwhile.
        state.sentBytes = 10_000_000
        transfer.take(state)
        (state.sentBytes, state.waitingBytes) = (0, 50_000_000)
        transfer.take(state)
        state.waitingBytes = 80_000_000
        transfer.take(state)
        (state.waitingBytes, state.phase) = (0, .idle)
        transfer.take(state)
        #expect(task.shown.map(\.done) == [0, 10_000_000, 10_000_000, 90_000_000])
        #expect(task.shown.map(\.total) == [60_000_000, 60_000_000, 90_000_000, 90_000_000])
        // The entry of the file is not confirmed yet.
        #expect(task.results.isEmpty)
        state.progress = [:]
        transfer.take(state)
        #expect(task.results == [true])

        // Nothing can be sent into a full storage.
        state = largeState(requests: 2)
        transfer.take(state)
        state.pause = .storageFull
        transfer.take(state)
        #expect(task.results == [true, false])
    }

    /// The user is back in the app, so the transfer goes on without the task.
    @Test @MainActor func endedTaskInOpenAppDoesNotPause() async {
        let (task, target) = (FakeTransferTask(), FakeTarget())
        let transfer = BackgroundTransfer(target: target, task: task, isActive: { true })
        transfer.take(largeState())
        let finished = AsyncStream<Void>.makeStream()
        task.onFinish = { finished.continuation.yield() }
        task.expire()
        for await _ in finished.stream { break }
        #expect(task.results == [false])
        #expect(await target.calls.isEmpty)
    }

    /// The states of a real upload are the only thing the task gets, and it takes only bytes from them.
    @Test @MainActor func progressOfTaskHasNoNames() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        let states = mac.engine.states
        let collected = Task {
            var collected: [SyncState] = []
            for await state in states { collected.append(state) }
            return collected
        }
        _ = try await mac.importFile("secret-name.txt", chunks: 5, vaults)
        await mac.engine.transferRequested()
        await mac.sync()
        await mac.close()
        collected.cancel()
        let received = await collected.value
        #expect(!received.isEmpty)
        #expect(received.allSatisfy { !String(reflecting: $0).contains("secret-name") })
        let fields = Mirror(reflecting: TransferProgress(rest: 1)).children
        #expect(fields.allSatisfy { $0.value is Int64 })
    }
}
