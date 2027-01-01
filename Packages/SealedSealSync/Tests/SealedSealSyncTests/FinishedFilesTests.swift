import Foundation
import SealedSealCore
import SealedSealFakeCloud
import Synchronization
import Testing

@testable import SealedSealStorage
@testable import SealedSealSync

/// A file is finished as soon as all of it is in iCloud (#255), and stays finished.
@Suite(.timeLimit(.minutes(2))) struct FinishedFilesTests {
    enum Loss: CaseIterable, Sendable { case nothing, chunk, entry }

    private let vaults: TestVaults
    private let cloud = FakeCloud()

    init() throws { vaults = try TestVaults() }

    private var quick: SyncConfiguration {
        var configuration = SyncConfiguration()
        (configuration.changeDelay, configuration.retryDelay) = (0.05, 0.05)
        return configuration
    }

    private func eventually(_ condition: () async throws -> Bool) async rethrows -> Bool {
        let end = ContinuousClock.now + .seconds(20)
        while ContinuousClock.now < end {
            if try await condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return false
    }

    /// The chunks wait until the returned gate opens.
    private func hold(_ names: Set<String>) async -> Gate {
        let gate = Gate()
        await cloud.setBeforeCall { call in
            if call.operation == .saveChunk, !names.isDisjoint(with: call.names) { await gate.wait() }
        }
        return gate
    }

    /// The other files still wait, and the device that wants the finished one can have it.
    @Test(arguments: [false, true]) func otherDeviceGetsFinishedFileAtOnce(_ hasDaemon: Bool) async throws {
        let daemon = hasDaemon ? await FakeDaemon(cloud) : nil
        let phone = try await Device("Phone", vaults, cloud, configuration: quick, daemon: daemon)
        let small = try await phone.importFile("a.bin", chunks: 2, vaults).id
        let large = try await phone.importFile("b.bin", chunks: 40, vaults).id
        let gate = await hold(["\(large.hex)-39"])
        await phone.engine.startCycle()

        let mac = try await Device("Mac", vaults, cloud, configuration: quick)
        #expect(
            try await eventually {
                await mac.sync()
                return try await mac.vault.children(of: nil).count == 2
            })
        try await mac.vault.setMode(.alwaysOffline, of: small)
        #expect(
            try await eventually {
                await mac.engine.askAboutCatalog()
                return try await mac.vault.status(of: small).state == .onDevice
            })
        #expect(try await phone.vault.status(of: large, transfers: phone.engine.transfers).state != .onDevice)
        gate.open()
        for device in [phone, mac] { await device.close() }
    }

    /// A chunk that could not be saved does not wait for the end of everything else.
    @Test func failedChunkGoesBeforeNewFiles() async throws {
        var configuration = quick
        configuration.parallelUploads = 1
        let phone = try await Device("Phone", vaults, cloud, configuration: configuration)
        let first = try await phone.importFile("a.bin", chunks: 3, vaults).id
        let second = try await phone.importFile("b.bin", chunks: 60, vaults).id
        let failed = "\(first.hex)-1"
        // As many as the attempts of one request.
        let failures = Mutex(5)
        await cloud.setFailure(.other(code: 1)) { call in
            guard call.names == [failed], call.operation == .saveChunk else { return false }
            return failures.withLock { left in
                left -= 1
                return left >= 0
            }
        }
        await cloud.setBeforeCall { call in
            if call.operation == .saveChunk { try? await Task.sleep(for: .milliseconds(20)) }
        }
        await phone.engine.startCycle()
        #expect(try await eventually { try await phone.vault.status(of: first).state == .onDevice })
        #expect(await cloud.sentChunks().count < 63)
        await cloud.setBeforeCall(nil)
        #expect(try await eventually { try await phone.vault.status(of: second).state == .onDevice })
        await phone.close()
    }

    /// The last chunk arrives after the vault has locked, and another file still waits.
    @Test func lockedVaultFinishesFile() async throws {
        let phone = try await Device("Phone", vaults, cloud, configuration: quick)
        let small = try await phone.importFile("a.bin", chunks: 1, vaults).id
        let large = try await phone.importFile("b.bin", chunks: 2, vaults).id
        let gates = (Gate(), Gate())
        let isHeld = Mutex(false)
        await cloud.setBeforeCall { call in
            guard call.operation == .saveChunk else { return }
            if call.names[0].hasPrefix(small.hex) {
                isHeld.withLock { $0 = true }
                await gates.0.wait()
            } else {
                await gates.1.wait()
            }
        }
        await phone.engine.startCycle()
        #expect(await eventually { isHeld.withLock { $0 } })
        await phone.engine.attach(nil)
        gates.0.open()
        #expect(await eventually { await cloud.contents().values.sorted() == [0, 1] })
        gates.1.open()
        #expect(await eventually { await cloud.contents().values.sorted() == [1, 1] })
        #expect(try await eventually { try await phone.vault.status(of: large).state == .onDevice })
        await phone.close()
    }

    /// Nothing is sent and nothing forgotten until the account is ready, and then everything goes on by itself.
    @Test func accountThatIsNotReadyOnlyDelays() async throws {
        let phone = try await Device("Phone", vaults, cloud, configuration: quick)
        let finished = try await phone.importFile("a.bin", chunks: 2, vaults).id
        await phone.sync()
        let suspensions = try await phone.store.suspensions
        let isReady = Mutex(true)
        await cloud.setFailure(.accountUnavailable) { call in
            isReady.withLock { isReady in
                if call.operation == .saveChunk { isReady = false }
                return !isReady
            }
        }
        _ = try await phone.importFile("b.bin", chunks: 20, vaults)
        await phone.engine.startCycle()
        #expect(try await eventually { try await phone.state.pause == .accountUnavailable })
        // Each running chunk was refused once; since then only the account is asked about.
        let sent = await cloud.sentChunks().count
        #expect(sent <= 2 + quick.parallelUploads)
        #expect(await cloud.calls.suffix(5).allSatisfy { $0.operation == .accountID })
        #expect(try await phone.store.suspensions == suspensions)
        #expect(try await phone.vault.status(of: finished).state == .onDevice)

        await cloud.setFailure(.accountUnavailable) { _ in false }
        #expect(await eventually { await cloud.contents().values.sorted() == [1, 1] })
        #expect(try await phone.state.pause == nil)
        await phone.close()
    }

    /// After a visit to another account everything is checked. A file may leave the finished state only when something of it
    /// is really gone, and then it is finished again by itself.
    @Test(arguments: Loss.allCases) func finishedFileIsFinishedAgain(_ loss: Loss) async throws {
        let mac = try await Device("Mac", vaults, cloud, configuration: quick)
        let file = try await mac.importFile("a.mov", chunks: 3, vaults).id
        await mac.sync()
        #expect(try await mac.vault.status(of: file).state == .onDevice)
        let name = try #require(await cloud.contents().keys.first)
        mac.cloud.signIn(to: "other")
        await mac.sync()
        switch loss {
        case .nothing: break
        case .chunk: try await cloud.device().delete(["\(file.hex)-1"], in: .chunks)
        case .entry: try await cloud.device().delete([name], in: .catalog)
        }
        mac.cloud.signIn(to: FakeCloud.defaultAccount)
        let sent = await cloud.sentChunks().count
        await mac.sync()
        #expect(
            try await eventually {
                let contents = await cloud.contents()
                return try await mac.vault.status(of: file).state == .onDevice && contents == [name: 1]
            })
        #expect(await cloud.sentChunks().count == sent + (loss == .chunk ? 1 : 0))
        #expect(await cloud.names(in: .chunks).count == 3)
        #expect(try await mac.vault.release(file) == 0)
        await mac.close()
    }
}
