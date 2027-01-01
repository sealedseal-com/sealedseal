import Foundation
import SealedSealCore
import SealedSealFakeCloud
import Synchronization
import Testing

@testable import SealedSealStorage
@testable import SealedSealSync

/// Holds the calls a test chooses until it lets them go.
private final class Hold: Sendable {
    typealias Choice = @Sendable (FakeCloud.Call) -> Bool
    private let choice: Choice
    private let state = Mutex((held: 0, isOver: false))

    init(_ choice: @escaping Choice) { self.choice = choice }

    /// How many calls have been held.
    var held: Int { state.withLock { $0.held } }
    private var isOver: Bool { state.withLock { $0.isOver } }
    func release() { state.withLock { $0.isOver = true } }

    func pass(_ call: FakeCloud.Call) async {
        guard !isOver, choice(call) else { return }
        state.withLock { $0.held += 1 }
        while !isOver, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(2)) }
    }
}

extension VaultStore {
    /// Everything in the vault, with the trash.
    func allEntries() throws -> [FileID: CatalogEntry] {
        Dictionary(uniqueKeysWithValues: try catalog().all.map { ($0.entry.id, $0.entry) })
    }
}

/// The structure of the vault is the same on all devices within seconds, whatever happens to the content (#253).
@Suite(.timeLimit(.minutes(2))) struct CatalogFirstTests {
    enum Standing: CaseIterable, Sendable { case subscription, loadedThumbnails, sentThumbnail, question }

    private let vaults: TestVaults
    private let cloud = FakeCloud()

    init() throws { vaults = try TestVaults() }

    private func eventually(
        within seconds: Double = 10, _ condition: () async throws -> Bool
    ) async rethrows -> Bool {
        let end = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < end {
            if try await condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return false
    }

    /// The usual times, only shorter.
    private var quick: SyncConfiguration {
        var configuration = SyncConfiguration()
        configuration.changeDelay = 0.2
        return configuration
    }

    private func hold(_ choice: @escaping Hold.Choice) async -> Hold {
        let hold = Hold(choice)
        await cloud.setBeforeCall { await hold.pass($0) }
        return hold
    }

    private func makeFolder(_ name: String, in parent: FileID? = nil, on device: Device) async throws -> FileID {
        let id = try await device.vault.createFolder(named: name, in: parent).id
        await device.engine.vaultChanged()
        return id
    }

    // MARK: When entries are sent

    /// Files of a long import come sooner one after another than the delay after the last change.
    @Test func entriesGoOutDuringLongImport() async throws {
        let phone = try await Device("Phone", vaults, cloud, configuration: quick)
        var count = 0
        let isSent = try await eventually {
            count += 1
            _ = try await makeFolder("\(count)", on: phone)
            return await !cloud.contents().isEmpty
        }
        #expect(isSent)
        await phone.close()
    }

    @Test(arguments: Standing.allCases) func standingRequestDoesNotHoldEntries(_ standing: Standing) async throws {
        let phone = try await Device("Phone", vaults, cloud, configuration: quick)
        let hold = await hold { call in
            switch standing {
            case .subscription: false
            case .loadedThumbnails: call.operation == .changes && call.zone == .thumbnails
            case .sentThumbnail: call.operation == .save && call.zone == .thumbnails
            case .question: call.operation == .existing && call.zone == .chunks
            }
        }
        phone.cloud.holdSubscribing(standing == .subscription)
        _ = try await phone.importFile("a.jpg", chunks: 2, vaults)
        await phone.engine.startCycle()
        #expect(await eventually { hold.held > 0 || phone.cloud.isSubscribing })
        for number in 1...2 {
            _ = try await makeFolder("\(number)", on: phone)
            #expect(await eventually(within: 10) { await cloud.contents().count == number + 1 })
        }
        // It was neither cancelled nor sent again, however long it took.
        #expect(hold.held == (standing == .subscription ? 0 : 1))

        hold.release()
        phone.cloud.holdSubscribing(false)
        await phone.sync()
        #expect(try await phone.isSettled)
        #expect(await cloud.contents().values.allSatisfy { $0 == 1 })
        #expect(await cloud.names(in: .thumbnails).count == 1)
        await phone.close()
    }

    /// The entry of a complete file is saved next to the cycles, but no cycle can run meanwhile.
    @Test func standingCompletionHoldsEntriesOnlyForMoment() async throws {
        var configuration = quick
        configuration.catalogAnswerLimit = 1
        let phone = try await Device("Phone", vaults, cloud, configuration: configuration)
        let hasContent = Mutex(false)
        let hold = Hold { call in
            hasContent.withLock { hasContent in
                if call.operation == .saveChunk { hasContent = true }
                guard hasContent, call.operation == .save, call.zone == .catalog else { return false }
                // Only the first one.
                hasContent = false
                return true
            }
        }
        await cloud.setBeforeCall { await hold.pass($0) }
        _ = try await phone.importFile("a.jpg", chunks: 1, vaults)
        await phone.engine.startCycle()
        #expect(await eventually { hold.held > 0 })
        _ = try await makeFolder("1", on: phone)
        #expect(await eventually(within: 30) { await cloud.contents().count == 2 })
        hold.release()
        await phone.sync()
        #expect(try await phone.isSettled)
        await phone.close()
    }

    /// For example one record the server cannot return.
    @Test func failedFetchDoesNotHoldEntries() async throws {
        let phone = try await Device("Phone", vaults, cloud)
        await phone.sync()
        _ = try await phone.vault.createFolder(named: "a", in: nil)
        await cloud.setFailure(.other(code: 1)) { $0.operation == .changes && $0.zone == .catalog }
        await phone.sync()
        #expect(await cloud.contents().count == 1)
        #expect(try await phone.state.failure == .cloud(code: 1))
        await phone.close()
    }

    /// The system says for a moment that the account is not available, to one chunk.
    @Test func accountUnavailableForMomentDoesNotStopSync() async throws {
        let phone = try await Device("Phone", vaults, cloud, configuration: quick)
        let isFirst = Mutex(true)
        await cloud.setFailure(.notSignedIn) { call in
            guard call.operation == .saveChunk else { return false }
            return isFirst.withLock { first in
                defer { first = false }
                return first
            }
        }
        _ = try await phone.importFile("a.bin", chunks: 2, vaults)
        await phone.sync()
        #expect(await eventually { await cloud.contents().values.allSatisfy { $0 == 1 } })
        #expect(try await phone.state.pause == nil)
        await phone.close()
    }

    // MARK: Content

    /// A finished file does not wait for the others (#255).
    @Test func finishedFileIsCompletedWhileOthersAreSent() async throws {
        let daemon = await FakeDaemon(cloud)
        let phone = try await Device("Phone", vaults, cloud, configuration: quick, daemon: daemon)
        let small = try await phone.importFile("a.bin", chunks: 1, vaults)
        let large = try await phone.importFile("b.bin", chunks: 40, vaults)
        let last = "\(large.id.hex)-39"
        let hold = await hold { $0.operation == .saveChunk && $0.names == [last] }
        await phone.engine.startCycle()
        #expect(await eventually { hold.held > 0 })
        let isCompleted = try await eventually {
            try await phone.vault.status(of: small.id).state == .onDevice
        }
        let percent = try await phone.state.progress[small.id] ?? -1
        #expect(isCompleted, "percent \(percent)")
        hold.release()
        await phone.close()
    }
    // MARK: Whole catalogs

    /// Everything the user can do with the structure, while the content of two large files stands.
    @Test(arguments: [false, true]) func catalogsAreEqualWhileUploadsStand(_ hasDaemon: Bool) async throws {
        let daemon = hasDaemon ? await FakeDaemon(cloud) : nil
        let phone = try await Device("Phone", vaults, cloud, configuration: quick, daemon: daemon)
        let mac = try await Device("Mac", vaults, cloud, configuration: quick)
        let hold = await hold { $0.operation == .saveChunk }
        var files: [FileID] = []
        for name in ["a.mov", "b.mov"] { files.append(try await phone.importFile(name, chunks: 30, vaults).id) }
        await phone.engine.vaultChanged()
        #expect(await eventually { hold.held > 0 })

        func areEqual() async throws -> Bool {
            await mac.engine.askAboutCatalog()
            return try await mac.tree() == phone.tree()
        }
        func change(_ work: (VaultStore) async throws -> Void) async throws {
            try await work(phone.vault)
            await phone.engine.vaultChanged()
            #expect(try await eventually { try await areEqual() })
        }
        let folder = try await phone.vault.createFolder(named: "Folder", in: nil).id
        try await change { _ = try await $0.move(files[0], into: folder) }
        try await change { _ = try await $0.rename(files[1], to: "c.mov") }
        try await change { try await $0.moveToTrash(folder) }
        try await change { _ = try await $0.restore(folder) }
        for number in 0..<10 { _ = try await phone.importFile("\(number).jpg", chunks: 1, vaults) }
        try await change { try await $0.moveToTrash(files[1]) }
        try await change { try await $0.deletePermanently(files[1]) }
        #expect(try await mac.vault.allEntries().count == 12)
        #expect(await cloud.names(in: .chunks).isEmpty)

        hold.release()
        for device in [phone, mac] { await device.close() }
    }
}
