import Foundation
import SealedSealCore
import SealedSealFakeCloud
import Synchronization
import Testing

@testable import SealedSealStorage
@testable import SealedSealSync

/// Changes of other devices without any notification, and changes made just before the vault locks or the user leaves (#253).
@Suite(.timeLimit(.minutes(1))) struct CatalogWatchTests {
    private let vaults: TestVaults
    private let cloud = FakeCloud()
    private let clock = TestClock()
    private let time = ManualTime()

    init() throws { vaults = try TestVaults() }

    private func eventually(_ condition: () async throws -> Bool) async rethrows -> Bool {
        for _ in 0..<2000 {
            if try await condition() { return true }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return false
    }

    private func pass(_ seconds: Double) {
        clock.advance(by: seconds)
        time.advance(by: seconds)
    }

    /// A synchronized device whose user sees the open vault.
    private func watchingMac() async throws -> Device {
        let mac = try await Device("Mac", vaults, cloud, clock: clock, time: time)
        await mac.sync()
        await mac.engine.setVisible(true)
        #expect(await eventually { time.waits.contains(10) })
        return mac
    }

    private func nextQuestion(_ mac: Device) async {
        pass(10)
        _ = await eventually { time.waits.contains(10) }
        await mac.engine.waitUntilIdle()
    }

    @Test func changeArrivesWithoutNotification() async throws {
        let mac = try await watchingMac()
        let phone = try await Device("Phone", vaults, cloud)
        _ = try await phone.vault.createFolder(named: "a", in: nil)
        await phone.sync()
        await nextQuestion(mac)
        #expect(try await mac.tree() == phone.tree())
        #expect(try await mac.vault.children(of: nil).count == 1)

        // Nothing new costs one small request.
        await nextQuestion(mac)
        let before = await cloud.calls.count
        for _ in 0..<3 { await nextQuestion(mac) }
        #expect(await cloud.calls.dropFirst(before).map(\.operation) == [.changes, .changes, .changes])
        for device in [mac, phone] { await device.close() }
    }

    @Test(arguments: [false, true]) func nobodyAsksWhenNobodyLooks(_ isLocked: Bool) async throws {
        let mac = try await watchingMac()
        if isLocked { await mac.engine.attach(nil) } else { await mac.engine.setVisible(false) }
        #expect(await eventually { !time.waits.contains(10) })
        let before = await cloud.calls.count
        pass(60)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await cloud.calls.count == before)
        await mac.close()
    }

    @Test func serverDecidesWhenToAskAgain() async throws {
        let mac = try await watchingMac()
        await cloud.fail(.before(.throttled(after: 120)), at: await cloud.calls.count + 1)
        pass(10)
        #expect(await eventually { time.waits.contains(120) })
        let before = await cloud.calls.count
        pass(119)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await cloud.calls.count == before)
        pass(1)
        #expect(await eventually { await cloud.calls.count > before })
        await mac.close()
    }

    /// The question does not check the account, so nothing of its answer may be used.
    @Test func answerOfOtherAccountIsNotAccepted() async throws {
        let mac = try await watchingMac()
        let other = try await cloud.device(account: "other")
        try await other.createZones(Set(CloudZone.allCases))
        _ = try await other.save(
            [CloudRecord(name: "foreign", sealed: Data([1]), content: 1)], in: .catalog, policy: .allKeys)
        mac.cloud.signIn(to: "other")
        pass(10)
        #expect(try await eventually { try await mac.state.pause == .otherAccount })
        await mac.engine.waitUntilIdle()
        #expect(try await mac.vault.allEntries().isEmpty)
        // Nor does it wait for a better time.
        mac.cloud.signIn(to: FakeCloud.defaultAccount)
        await mac.sync()
        #expect(try await mac.isSettled)
        #expect(try await mac.vault.allEntries().isEmpty)
        await mac.close()
    }

    /// Only whether the record is a file or a folder is remembered, and only until it is sent.
    @Test func newItemsAreSentAfterLock() async throws {
        let mac = try await Device("Mac", vaults, cloud, clock: clock, time: time)
        await mac.sync()
        _ = try await mac.importFile("a.txt", chunks: 1, vaults)
        _ = try await mac.vault.createFolder(named: "b", in: nil)
        await mac.engine.vaultChanged()
        #expect(await mac.engine.newContents.values.sorted() == [0, 1])
        await mac.engine.attach(nil)
        // The user leaves the app, so nothing waits for the usual second.
        await mac.engine.sendChanges()
        #expect(await cloud.contents().values.sorted() == [0, 1])
        #expect(await mac.engine.newContents.isEmpty)
        await mac.close()
    }

    /// A slow line needs more than the first limit, and then more time is given.
    @Test func slowRequestGetsThrough() async throws {
        let mac = try await Device("Mac", vaults, cloud, clock: clock, time: time)
        await mac.sync()
        _ = try await mac.vault.createFolder(named: "a", in: nil)
        await cloud.setBeforeCall { [time] call in
            if call.operation == .save, call.zone == .catalog { try? await time.sleep(45) }
        }
        await mac.engine.startCycle()
        for _ in 0..<60 where await cloud.contents().isEmpty {
            // The request and the step of its watchdog.
            _ = await eventually {
                let isSent = await !cloud.contents().isEmpty
                return isSent || time.waits.count >= 2
            }
            time.advance(by: 5)
        }
        #expect(await cloud.contents().count == 1)
        let attempts = await cloud.saves(in: .catalog).count
        #expect(attempts > 1)
        await cloud.setBeforeCall(nil)
        await mac.close()
    }

    /// An entry sent while iCloud is being asked about it makes the answer old.
    @Test func oldAnswerOfCheckIsNotUsed() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        let file = try await mac.importFile("a.txt", chunks: 1, vaults)
        await mac.sync()
        try await mac.store.suspendConfirmations()
        let isFirst = Mutex(true)
        await cloud.setAfterCall { call in
            guard call.operation == .existing, call.zone == .catalog,
                isFirst.withLock({ first in
                    defer { first = false }
                    return first
                })
            else { return }
            _ = try? await mac.vault.rename(file.id, to: "b.txt")
            await mac.engine.startCycle()
            await mac.engine.cycle?.value
        }
        await mac.sync()
        let questions = await cloud.calls.count { $0.operation == .existing && $0.zone == .catalog }
        #expect(questions == 2)
        #expect(try await mac.isSettled)
        #expect(try await mac.vault.release(file.id) == 0)
        await mac.close()
    }
}
