import Foundation
import SealedSealCore
import SealedSealFakeCloud
import SealedSealStorage
import SealedSealSync
import Synchronization
import Testing

/// The last look for the chunks of a file before it counts as complete, when the account or the zones change right then or
/// when a chunk is missing. A copy may be released only when iCloud really has all of the file.
@Suite(.timeLimit(.minutes(2))) struct CompletionTests {
    private let vaults: TestVaults
    private let cloud = FakeCloud()

    init() throws { vaults = try TestVaults() }

    /// Does the action before the first look for chunks only.
    private func beforeFirstLook(_ action: @escaping @Sendable () async -> Void) async {
        let isDone = Mutex(false)
        await cloud.setBeforeCall { call in
            guard call.operation == .existing, call.zone == .chunks else { return }
            let isFirst = isDone.withLock { done in
                defer { done = true }
                return !done
            }
            if isFirst { await action() }
        }
    }

    private func looks(after call: Int = 0) async -> Int {
        await cloud.calls.dropFirst(call).filter { $0.operation == .existing && $0.zone == .chunks }.count
    }

    /// The account changes after the last chunk was confirmed, and the other one answers. It may even have the chunks,
    /// from an earlier stay there, while the account of the vault has lost one.
    @Test(arguments: [false, true]) func answerOfOtherAccountDoesNotCount(hasChunks: Bool) async throws {
        let mac = try await Device("Mac", vaults, cloud)
        await mac.sync()
        let other = await cloud.device(account: "other")
        try await other.createZones(Set(CloudZone.allCases))
        let file = try await mac.importFile("a.mov", chunks: 3, vaults).id
        let names = (0..<3).map { "\(file.hex)-\($0)" }
        if hasChunks {
            for (index, name) in names.enumerated() {
                let sealed = vaults.directory.appending(path: "Mac/chunks/\(file.hex)/\(index)")
                try await other.saveChunk(sealed, name: name) { _ in }
            }
        }
        let owner = await cloud.device()
        await beforeFirstLook {
            if hasChunks { try? await owner.delete([names[1]], in: .chunks) }
            mac.cloud.signIn(to: "other")
        }
        await mac.sync()
        #expect(await looks() == 1)
        #expect(try await mac.state.pause == .otherAccount)
        #expect(await cloud.contents().values.sorted() == [0])
        #expect(await cloud.records(in: .catalog, account: "other").isEmpty)
        await #expect(throws: StorageError.self) { try await mac.vault.release(file) }

        let sent = await cloud.sentChunks().count
        mac.cloud.signIn(to: FakeCloud.defaultAccount)
        for _ in 0..<2 { await mac.sync() }
        #expect(try await mac.state == SyncState())
        // Only what is really missing there.
        #expect(await cloud.sentChunks().dropFirst(sent) == (hasChunks ? [names[1]] : []))
        #expect(await cloud.names(in: .chunks) == Set(names))
        #expect(await cloud.contents().values.sorted() == [1])
        #expect(try await mac.vault.release(file) == 0)
    }

    /// The same with files that were confirmed long ago and are checked after the return: another switch in the middle of
    /// the check must not make them missing.
    @Test func switchDuringCheckChangesNothing() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        let file = try await mac.importFile("a.mov", chunks: 3, vaults).id
        await mac.sync()
        try await cloud.device(account: "other").createZones(Set(CloudZone.allCases))
        mac.cloud.signIn(to: "other")
        await mac.sync()
        mac.cloud.signIn(to: FakeCloud.defaultAccount)
        await beforeFirstLook { mac.cloud.signIn(to: "other") }
        await mac.sync()
        #expect(try await mac.state.pause == .otherAccount)
        await #expect(throws: StorageError.cloudNotChecked) { try await mac.vault.release(file) }
        #expect(await cloud.contents().values.sorted() == [1])

        mac.cloud.signIn(to: FakeCloud.defaultAccount)
        await mac.sync()
        #expect(try await mac.state == SyncState())
        #expect(await cloud.sentChunks().count == 3)
        #expect(try await mac.vault.release(file) == 0)
    }

    enum Message: CaseIterable { case completion, rename, deletion, folder }

    /// The account changes just before an entry is sent. The other one refuses a change of an entry it does not have, but
    /// takes a new one. For this vault neither was sent.
    @Test(arguments: Message.allCases) func entrySentToOtherAccountIsSentAgain(_ message: Message) async throws {
        let mac = try await Device("Mac", vaults, cloud)
        let phone = try await Device("Phone", vaults, cloud)
        try await cloud.device(account: "other").createZones(Set(CloudZone.allCases))
        let file = try await mac.importFile("a.mov", chunks: 2, vaults).id
        let isCompletion = message == .completion
        if !isCompletion { for device in [mac, phone] { await device.sync() } }
        switch message {
        case .completion: break
        case .folder: _ = try await mac.vault.createFolder(named: "Folder", in: nil)
        case .rename: _ = try await mac.vault.rename(file, to: "b.mov")
        case .deletion:
            try await mac.vault.moveToTrash(file)
            try await mac.vault.deletePermanently(file)
        }
        await cloud.setAfterCall { [cloud] call in
            // The entry with `content = 1` is sent right after the account and the zones were compared.
            let hasLooked = await cloud.calls.contains { $0.operation == .existing }
            let isNext =
                isCompletion
                ? call.operation == .zoneIDs && hasLooked
                : call.operation == .changes && call.zone == .thumbnails
            if isNext { mac.cloud.signIn(to: "other") }
        }
        await mac.sync()
        await cloud.setAfterCall(nil)
        await mac.sync()
        #expect(await cloud.records(in: .catalog, account: "other").count == (message == .folder ? 1 : 0))
        #expect(try await mac.state.pause == .otherAccount)
        if isCompletion { await #expect(throws: StorageError.self) { try await mac.vault.release(file) } }

        mac.cloud.signIn(to: FakeCloud.defaultAccount)
        for device in [mac, mac, phone] { await device.sync() }
        #expect(try await mac.state == SyncState())
        let expected =
            switch message {
            case .completion, .rename: [1]
            case .deletion: [2]
            case .folder: [1, 1]
            }
        let trees = [try await mac.tree(), try await phone.tree()]
        #expect(trees[0] == trees[1])
        #expect(await cloud.contents().values.sorted() == expected)
        #expect(await cloud.names(in: .chunks).count == (message == .deletion ? 0 : 2))
        if message != .deletion { #expect(try await mac.vault.release(file) == 0) }
    }

    /// Without the header no other device could join.
    @Test func headerSentToOtherAccountIsSentAgain() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        try await cloud.device(account: "other").createZones(Set(CloudZone.allCases))
        await cloud.setAfterCall { call in
            if call.operation == .changes, call.zone == .thumbnails { mac.cloud.signIn(to: "other") }
        }
        await mac.sync()
        await cloud.setAfterCall(nil)
        await mac.sync()
        #expect(try await mac.state.pause == .otherAccount)
        #expect(await cloud.names(in: .catalog).isEmpty)
        mac.cloud.signIn(to: FakeCloud.defaultAccount)
        await mac.sync()
        #expect(try await mac.state == SyncState())
        #expect(await cloud.names(in: .catalog) == [SyncStore.headerName])
    }

    /// The zones are deleted and made again by another device between the last chunk and the entry. Then nothing of what was
    /// confirmed is there.
    @Test func zonesMadeAgainBeforeCompletion() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        let older = try await mac.importFile("older.mov", chunks: 2, vaults).id
        await mac.sync()
        #expect(await cloud.contents().values.sorted() == [1])
        let file = try await mac.importFile("a.mov", chunks: 3, vaults).id
        await beforeFirstLook { [cloud] in
            await cloud.removeAllData()
            try? await cloud.device().createZones(Set(CloudZone.allCases))
        }
        let looks = Mutex(0)
        let wasReleased = Mutex(false)
        await cloud.setAfterCall { [cloud] call in
            // Until iCloud has all five again, no copy may go. During the first look the Mac cannot know yet that the older
            // file is gone.
            guard call.operation == .existing, await cloud.names(in: .chunks).count < 5 else { return }
            let isFirst = looks.withLock { count in
                count += 1
                return count == 1
            }
            for id in isFirst ? [file] : [older, file] where (try? await mac.vault.release(id)) == 0 {
                wasReleased.withLock { $0 = true }
            }
        }
        for _ in 0..<3 { await mac.sync() }
        await cloud.setAfterCall(nil)
        #expect(looks.withLock { $0 } > 1)
        #expect(!wasReleased.withLock { $0 })
        #expect(try await mac.state == SyncState())
        #expect(await cloud.names(in: .chunks).count == 5)
        #expect(await cloud.contents().values.sorted() == [1, 1])
        for id in [older, file] { #expect(try await mac.vault.release(id) == 0) }

        let phone = try await Device("Phone", vaults, cloud)
        await phone.sync()
        #expect(try await phone.content(of: older, chunks: 2) == TestVaults.content(chunks: 2))
        #expect(try await phone.content(of: file, chunks: 3) == TestVaults.content(chunks: 3))
    }

    /// Another device says that iCloud does not have all of the content. This copy may be the only one, so it stays until
    /// iCloud was asked, and what is missing is sent again.
    @Test(arguments: [false, true]) func contentMarkedIncompleteIsCheckedBeforeRelease(isMissing: Bool) async throws {
        let mac = try await Device("Mac", vaults, cloud)
        let file = try await mac.importFile("a.mov", chunks: 2, vaults).id
        await mac.sync()
        try await markIncomplete()
        if isMissing { try await cloud.device().delete(["\(file.hex)-1"], in: .chunks) }
        let refusals = Mutex<[StorageError?]>([])
        await cloud.setBeforeCall { call in
            guard call.operation == .existing, call.zone == .chunks else { return }
            var refusal: StorageError?
            do { _ = try await mac.vault.release(file) } catch { refusal = error as? StorageError }
            refusals.withLock { $0.append(refusal) }
        }
        let sent = await cloud.sentChunks().count
        for _ in 0..<2 { await mac.sync() }
        await cloud.setBeforeCall(nil)
        #expect(refusals.withLock { $0.first } == .cloudNotChecked)
        #expect(refusals.withLock { $0.allSatisfy { $0 != nil } })
        #expect(await cloud.sentChunks().count == sent + (isMissing ? 1 : 0))
        #expect(await cloud.names(in: .chunks).count == 2)
        #expect(await cloud.contents().values.sorted() == [1])
        #expect(try await mac.vault.release(file) == 0)
    }

    private func markIncomplete() async throws {
        var entry = try #require(await cloud.records(in: .catalog).values.first { $0.content == 1 })
        entry.content = 0
        for result in try await cloud.device().save([entry], in: .catalog, policy: .ifServerRecordUnchanged).values {
            _ = try result.get()
        }
    }

    /// A device with a part of a file is about to complete it, but a chunk it does not have is gone from iCloud. It must say
    /// so and not ask for ever; the device with the whole file then completes it.
    @Test func missingChunkOfPartialFileIsCompletedByOtherDevice() async throws {
        let phone = try await Device("Phone", vaults, cloud)
        let file = try await phone.importFile("a.mov", chunks: 3, vaults).id
        await phone.sync()
        let mac = try await Device("Mac", vaults, cloud)
        await mac.sync()
        try await mac.engine.requestChunks([0], of: file, priority: .opened)
        try await markIncomplete()
        // All is there during the check, and the chunk disappears before the entry is sent.
        let looksDone = Mutex(0)
        await cloud.setBeforeCall { [cloud] call in
            guard call.operation == .existing, call.zone == .chunks else { return }
            let look = looksDone.withLock { count in
                count += 1
                return count
            }
            if look == 2 { try? await cloud.device().delete(["\(file.hex)-2"], in: .chunks) }
        }
        for _ in 0..<3 { await mac.sync() }
        await cloud.setBeforeCall(nil)
        #expect(await cloud.contents().values.sorted() == [0])
        #expect(try await mac.vault.itemsWithMissingContent().map(\.id) == [file])
        #expect(try await mac.vault.chunkCounts(of: file).local == 1)
        let before = await cloud.calls.count
        for _ in 0..<3 { await mac.sync() }
        #expect(await looks(after: before) == 0)

        for device in [phone, phone, mac] { await device.sync() }
        #expect(await cloud.contents().values.sorted() == [1])
        #expect(try await mac.vault.itemsWithMissingContent().isEmpty)
        #expect(try await mac.content(of: file, chunks: 3) == TestVaults.content(chunks: 3))
        #expect(try await phone.vault.release(file) == 0)
    }
}
