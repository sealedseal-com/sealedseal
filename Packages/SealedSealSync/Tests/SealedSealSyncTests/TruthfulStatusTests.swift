import Foundation
import SealedSealCore
import SealedSealFakeCloud
import Testing

@testable import SealedSealStorage
@testable import SealedSealSync

/// What the sync says about itself (#253).
@Suite(.timeLimit(.minutes(1))) struct TruthfulStatusTests {
    private let vaults: TestVaults
    private let cloud = FakeCloud()
    private let clock = TestClock()
    private let time = ManualTime()

    init() throws { vaults = try TestVaults() }

    private func pass(_ seconds: Double) {
        clock.advance(by: seconds)
        time.advance(by: seconds)
    }

    private func state(of device: Device, _ isExpected: (SyncState) -> Bool) async {
        for await state in device.engine.states where isExpected(state) { return }
    }

    @Test func checkIsNotedOnlyWhenVaultShowsEverything() async throws {
        let mac = try await Device("Mac", vaults, cloud, clock: clock, time: time)
        #expect(try await mac.state.checkedAt == nil)
        await mac.sync()
        let first = clock.now
        #expect(try await mac.state.checkedAt == first)

        // Nothing is fetched without a connection, and a locked vault does not apply what was.
        pass(100)
        mac.cloud.setOffline(true)
        await mac.engine.startCycle()
        await state(of: mac) { $0.pause == .offline }
        #expect(try await mac.state.checkedAt == first)
        mac.cloud.setOffline(false)
        await mac.engine.attach(nil)
        await mac.engine.networkReturned()
        await mac.engine.waitUntilIdle()
        #expect(try await mac.state.checkedAt == first)

        // After an unlock it is not known what came meanwhile.
        await mac.engine.attach(mac.vault)
        #expect(try await mac.state.checkedAt == nil)
        await mac.sync()
        #expect(try await mac.state.checkedAt == clock.now)
        await mac.close()
    }

    @Test func questionWithoutNewsIsCheck() async throws {
        let mac = try await Device("Mac", vaults, cloud, clock: clock, time: time)
        // The second cycle gets what the first one has sent.
        for _ in 0..<2 { await mac.sync() }
        let first = clock.now
        clock.advance(by: 10)
        await mac.engine.askAboutCatalog()
        // A new state every few seconds would only cost energy.
        #expect(try await mac.state.checkedAt == first)
        clock.advance(by: 10)
        await mac.engine.askAboutCatalog()
        #expect(try await mac.state.checkedAt == clock.now)

        let last = clock.now
        clock.advance(by: 100)
        await cloud.fail(.before(.other(code: 1)), at: await cloud.calls.count + 1)
        await mac.engine.askAboutCatalog()
        #expect(try await mac.state.checkedAt == last)
        await mac.close()
    }

    /// Before the cycle that sends them, which may take long to begin.
    @Test func unsentChangesAreCountedAtOnce() async throws {
        let mac = try await Device("Mac", vaults, cloud, clock: clock, time: time)
        await mac.sync()
        for number in 1...3 {
            _ = try await mac.vault.createFolder(named: "\(number)", in: nil)
            await mac.engine.vaultChanged()
            #expect(try await mac.state.waitingChanges == number)
        }
        await mac.sync()
        #expect(try await mac.state.waitingChanges == 0)
        await mac.close()
    }

    /// Their number falls while they are being sent.
    @Test func unsentChangesAreCountedAfterEachBatch() async throws {
        var configuration = SyncConfiguration()
        configuration.maxBatchRecords = 2
        let mac = try await Device("Mac", vaults, cloud, configuration: configuration, clock: clock, time: time)
        await mac.sync()
        for number in 0..<6 { _ = try await mac.vault.createFolder(named: "\(number)", in: nil) }
        await mac.engine.vaultChanged()
        let counts = Counts()
        await cloud.setBeforeCall { [engine = mac.engine] call in
            guard call.operation == .save, call.zone == .catalog else { return }
            for await state in engine.states {
                await counts.add(state.waitingChanges)
                break
            }
        }
        await mac.sync()
        #expect(await counts.all == [6, 4, 2])
        await mac.close()
    }

    @Test func missingNotificationsAreKnown() async throws {
        let mac = try await Device("Mac", vaults, cloud, clock: clock, time: time)
        mac.cloud.holdSubscribing(true)
        let cycle = Task { await mac.engine.syncNow() }
        while !time.waits.contains(Watchdog.step) { await Task.yield() }
        // Until the limit of the request passes.
        let steps = Task {
            while !Task.isCancelled {
                pass(Watchdog.step)
                try await Task.sleep(for: .milliseconds(2))
            }
        }
        await state(of: mac) { $0.lacksNotifications }
        steps.cancel()
        await cycle.value
        mac.cloud.holdSubscribing(false)
        await mac.sync()
        #expect(try await !mac.state.lacksNotifications)

        await mac.engine.setRegistered(false)
        #expect(try await mac.state.lacksNotifications)
        await mac.engine.setRegistered(true)
        #expect(try await !mac.state.lacksNotifications)
        await mac.close()
    }
}

private actor Counts {
    private(set) var all: [Int] = []
    func add(_ count: Int) { all.append(count) }
}
