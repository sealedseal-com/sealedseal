import Foundation
import SealedSealCore
import SealedSealFakeCloud
import SealedSealStorage
import Synchronization
import Testing

@testable import SealedSealCloudKit
@testable import SealedSealSync

/// Transfers that would stand still although the app is open (#225).
@Suite(.timeLimit(.minutes(1))) struct StalledTransferTests {
    private let vaults: TestVaults
    private let cloud = FakeCloud()
    private let time = ManualTime()
    private let clock = TestClock()

    init() throws { vaults = try TestVaults() }

    /// A failure must not wait for the limit of the test, because held requests would then keep running.
    private func eventually(_ condition: () async throws -> Bool) async rethrows -> Bool {
        let end = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < end {
            if try await condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return false
    }

    /// Lets the time pass in the steps of the watchdog, with one request on its way.
    private func pass(_ seconds: Double) async {
        for _ in 0..<Int(seconds / Watchdog.step) {
            #expect(await eventually { time.waits.first == Watchdog.step })
            clock.advance(by: Watchdog.step)
            time.advance(by: Watchdog.step)
        }
        // What the last step has caused.
        try? await Task.sleep(for: .milliseconds(20))
    }

    /// The same until something happens, but at most for so many seconds.
    private func pass(atMost seconds: Double, until condition: () async throws -> Bool) async rethrows -> Bool {
        var steps = Int(seconds / Watchdog.step)
        return try await eventually {
            if try await condition() { return true }
            if steps > 0, time.waits.first == Watchdog.step {
                steps -= 1
                clock.advance(by: Watchdog.step)
                time.advance(by: Watchdog.step)
            }
            return false
        }
    }

    private func calls(_ operation: FakeCloud.Call.Operation) async -> Int {
        await cloud.calls.filter { $0.operation == operation }.count
    }

    private func finish(_ device: Device) async throws {
        await device.sync()
        #expect(try await device.isSettled)
        #expect(await cloud.contents().values.allSatisfy { $0 == 1 })
        await device.close()
    }

    // MARK: Without progress

    /// Only the chunk that stands is sent again, and nothing is complete before the answer.
    @Test func uploadWithoutAnswerIsRepeated() async throws {
        let mac = try await Device("Mac", vaults, cloud, clock: clock, time: time)
        _ = try await mac.importFile("a.txt", chunks: 3, vaults)
        let isStuck = Mutex(true)
        await cloud.setBeforeCall { call in
            guard call.operation == .saveChunk, call.names[0].hasSuffix("-2") else { return }
            while isStuck.withLock({ $0 }), !Task.isCancelled { try? await Task.sleep(for: .milliseconds(2)) }
        }
        await mac.engine.syncNow()
        #expect(await eventually { await cloud.names(in: .chunks).count == 2 })
        await pass(40)
        #expect(try await mac.state.pause == .stalled)
        #expect(try await mac.state.moving.isEmpty)
        #expect(await cloud.sentChunks().count == 3)
        await pass(90)
        #expect(await cloud.contents().values.first == 0)

        isStuck.withLock { $0 = false }
        await mac.engine.waitUntilIdle()
        let sent = await cloud.sentChunks()
        #expect(sent.count == 4 && Set(sent).count == 3)
        #expect(sent.filter { $0.hasSuffix("-2") }.count == 2)
        try await finish(mac)
    }

    /// The limit doubles, so that a line too slow for the first one gets through.
    @Test func attemptsGetLonger() async throws {
        let mac = try await Device("Mac", vaults, cloud, clock: clock, time: time)
        _ = try await mac.importFile("a.txt", chunks: 1, vaults)
        await cloud.setDuringTransfer { _, progress in
            progress(0.4)
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(2)) }
            throw CancellationError()
        }
        await mac.engine.syncNow()
        #expect(await eventually { await calls(.saveChunk) == 1 })
        #expect(try await eventually { try await mac.state.moving.count == 1 })
        await pass(100)
        #expect(await calls(.saveChunk) == 1)
        await pass(40)
        #expect(await calls(.saveChunk) == 2)
        #expect(await cloud.names(in: .chunks).isEmpty)
        #expect(await cloud.contents().values.first == 0)
        await pass(200)
        #expect(await calls(.saveChunk) == 2)
        await cloud.setDuringTransfer(nil)
        #expect(await pass(atMost: 60) { await cloud.names(in: .chunks).count == 1 })
        #expect(await calls(.saveChunk) == 3)
        try await finish(mac)
    }

    /// A chunk that needs a quarter of an hour, with a little progress every 100 seconds.
    @Test func slowUploadIsNotCut() async throws {
        let mac = try await Device("Mac", vaults, cloud, clock: clock, time: time)
        let file = try await mac.importFile("a.txt", chunks: 1, vaults)
        let (parts, part) = AsyncStream<Double>.makeStream()
        await cloud.setDuringTransfer { _, progress in
            for await part in parts { progress(part) }
            try Task.checkCancellation()
        }
        await mac.engine.syncNow()
        for step in 1...9 {
            part.yield(Double(step) / 10)
            #expect(try await eventually { try await mac.state.moving == [file.id] })
            #expect(try await mac.state.pause == nil)
            await pass(100)
            #expect(try await mac.state.moving.isEmpty)
            #expect(try await mac.state.pause == .stalled)
        }
        part.finish()
        await mac.engine.waitUntilIdle()
        #expect(await calls(.saveChunk) == 1)
        try await finish(mac)
    }

    /// The hours of a suspension say nothing about the network, but after the return nobody waits for two minutes.
    @Test func suspensionIsNotStandingStill() async throws {
        let mac = try await Device("Mac", vaults, cloud, clock: clock, time: time)
        _ = try await mac.importFile("a.txt", chunks: 1, vaults)
        await cloud.setDuringTransfer { _, _ in
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(2)) }
            throw CancellationError()
        }
        await mac.engine.syncNow()
        await pass(20)
        #expect(await eventually { time.waits.first == Watchdog.step })
        clock.advance(by: 36_000)
        // Less than the regular cycle.
        time.advance(by: 800)
        await pass(20)
        #expect(await calls(.saveChunk) == 1)

        await mac.engine.resumeTransfers()
        await cloud.setDuringTransfer(nil)
        #expect(await pass(atMost: 35) { await cloud.names(in: .chunks).count == 1 })
        #expect(await calls(.saveChunk) == 2)
        try await finish(mac)
    }

    @Test func downloadWithoutAnswerIsRepeated() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        let file = try await mac.importFile("a.txt", chunks: 1, vaults)
        try await finish(mac)
        let phone = try await Device("Phone", vaults, cloud, clock: clock, time: time)
        await phone.sync()
        try await phone.vault.setMode(.alwaysOffline, of: file.id)
        await cloud.setDuringTransfer { _, progress in
            progress(0.5)
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(2)) }
            throw CancellationError()
        }
        await phone.engine.syncNow()
        await pass(100)
        #expect(await calls(.loadChunk) == 1)
        #expect(try await phone.state.pause == .stalled)
        await cloud.setDuringTransfer(nil)
        #expect(await pass(atMost: 40) { await calls(.loadChunk) == 2 })
        await phone.engine.waitUntilIdle()
        #expect(await calls(.loadChunk) == 2)
        #expect(try await phone.vault.status(of: file.id).state == .onDevice)
        #expect(try await phone.isSettled)
        await phone.close()
    }

    @Test func cycleWithoutAnswerIsRepeated() async throws {
        let mac = try await Device("Mac", vaults, cloud, clock: clock, time: time)
        await cloud.setBeforeCall { _ in
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(2)) }
        }
        await mac.engine.startCycle()
        await pass(20)
        #expect(await cloud.calls.count == 1)
        await cloud.setBeforeCall(nil)
        await pass(10)
        await mac.engine.waitUntilIdle()
        #expect(try await mac.isSettled)
        await mac.close()
    }

    /// iCloud asks to wait for two hours, and the user sees until when.
    @Test func longThrottlingSaysUntilWhen() async throws {
        let retry = RetryPolicy(sleep: { [time] in try await time.sleep($0) })
        let mac = try await Device("Mac", vaults, cloud, clock: clock, retry: retry, time: time)
        await mac.sync()
        let file = try await mac.importFile("a.txt", chunks: 1, vaults)
        // The account, zones, two fetches, the entry and the account again come first.
        await cloud.fail(.before(.throttled(after: 7200)), at: await cloud.calls.count + 7)
        await mac.engine.syncNow()
        #expect(try await eventually { try await mac.state.pause == .busy })
        #expect(try await mac.state.retryAt == clock.now.addingTimeInterval(7200))
        #expect(try await mac.state.moving.isEmpty)
        #expect(try await mac.state.progress[file.id] == 0)
        #expect(await calls(.saveChunk) == 1)
        time.advance(by: 7200)
        await mac.engine.waitUntilIdle()
        #expect(try await mac.state.pause == nil)
        #expect(try await mac.state.retryAt == nil)
        try await finish(mac)
    }

    /// An operation whose blocks are never called, not even after the cancellation.
    @Test func cancelledRequestEndsWithoutAnswer() async throws {
        let (started, start) = AsyncStream<Void>.makeStream()
        let late = LateAnswer()
        let task = Task {
            try await FirstAnswer<Int>.wait(
                grace: .milliseconds(20), discard: { late.discard($0) },
                { finish in
                    late.keep(finish)
                    start.yield()
                    return {}
                })
        }
        for await _ in started { break }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        late.finish(with: 7)
        #expect(late.discarded == [7])
        let value = try await FirstAnswer<Int>.wait { finish in
            finish(.success(1))
            finish(.failure(CancellationError()))
            return {}
        }
        #expect(value == 1)
    }

    // MARK: Return to the app

    /// The cycle of the first return never ends, so the second one must not wait for it. Several at once, because the end of
    /// the cancelled uploads may meet the second return, and must not take the wish to start them again with it.
    @Test(arguments: 0..<10) func returnResumesTransfersDuringStuckCycle(_ run: Int) async throws {
        let (vaults, cloud) = (try TestVaults(), FakeCloud())
        let mac = try await Device("Mac", vaults, cloud)
        await mac.sync()
        _ = try await mac.importFile("a.txt", chunks: 12, vaults)
        let uploads = AsyncStream<Void>.makeStream()
        await cloud.setBeforeCall { call in
            guard call.operation == .saveChunk else { return }
            uploads.continuation.yield()
            while !Task.isCancelled { await Task.yield() }
        }
        await mac.engine.syncNow()
        for await _ in uploads.stream { break }

        // From now on no request of a cycle is answered.
        let cycles = AsyncStream<Void>.makeStream()
        await cloud.setBeforeCall { call in
            guard call.operation == .accountID else { return }
            cycles.continuation.yield()
            while !Task.isCancelled { await Task.yield() }
        }
        let activations = AsyncStream<Void>.makeStream()
        let network = AsyncStream<NetworkKind>.makeStream()
        let running = Task {
            await SyncTriggers(target: mac.engine).run(activations: activations.stream, network: network.stream)
        }
        for await _ in cycles.stream { break }
        activations.continuation.yield()
        await mac.engine.pauseTransfers()
        #expect(try await mac.state.wasInterrupted)
        activations.continuation.yield()
        #expect(await eventually { await cloud.names(in: .chunks).count == 12 })
        #expect(try await eventually { try await !mac.state.wasInterrupted })

        await cloud.setBeforeCall(nil)
        activations.continuation.finish()
        network.continuation.finish()
        await mac.close()
        await running.value
    }

    /// The task of the system expires in the background, but the user is back before the transfers are paused.
    @Test @MainActor func expirationDuringReturnDoesNotPause() async {
        let target = ReturningTarget()
        let task = FakeTransferTask()
        let transfer = BackgroundTransfer(target: target, task: task, isActive: { target.isActive })
        var state = SyncState()
        (state.transferRequests, state.waitingBytes, state.phase) = (1, 60_000_000, .sending)
        transfer.take(state)
        let finished = AsyncStream<Void>.makeStream()
        task.onFinish = { finished.continuation.yield() }
        task.expire()
        for await _ in finished.stream { break }
        #expect(!target.isPaused)
    }
}

/// Keeps the block of a request until long after its end.
private final class LateAnswer: Sendable {
    private let state = Mutex<(finish: FirstAnswer<Int>.Finish?, discarded: [Int])>((nil, []))

    var discarded: [Int] { state.withLock { $0.discarded } }

    func keep(_ finish: @escaping FirstAnswer<Int>.Finish) { state.withLock { $0.finish = finish } }
    func discard(_ value: Int) { state.withLock { $0.discarded.append(value) } }
    func finish(with value: Int) { state.withLock { $0.finish }?(.success(value)) }
}

/// The user returns, and the app is told so, just before the pause takes effect.
@MainActor private final class ReturningTarget: SyncTarget {
    func setVisible(_ isVisible: Bool) {}
    func setRegistered(_ isRegistered: Bool) {}
    func sendChanges() {}
    func isAllHandedOver() -> Bool { false }

    private(set) var isActive = false
    private(set) var isPaused = false

    func synchronize() {}
    func networkReturned() {}
    func networkChanged(to network: NetworkKind) {}
    func resumeTransfers() { isPaused = false }
    func waitUntilIdle() {}

    func pauseTransfers() {
        isActive = true
        resumeTransfers()
        isPaused = true
    }
}
