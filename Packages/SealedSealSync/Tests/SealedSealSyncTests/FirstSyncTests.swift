import Foundation
import SealedSealCore
import SealedSealFakeCloud
import SealedSealSync
import Synchronization
import Testing

@testable import SealedSealStorage

/// The first fetch of a vault that was joined from iCloud.
struct FirstSyncTests {
    private let vaults: TestVaults
    private let cloud = FakeCloud()

    init() throws { vaults = try TestVaults() }

    private func folder(_ name: String, in parent: FileID? = nil) -> CatalogEntry {
        let time = Date(timeIntervalSince1970: 1_800_000_000)
        return CatalogEntry(
            id: FileID(), parentID: parent, name: name, kind: .folder, layout: nil, createdAt: time, modifiedAt: time)
    }

    /// Puts the vault into iCloud; the entries arrive in the given order.
    private func upload(_ entries: [CatalogEntry]) async throws {
        let device = await cloud.device()
        try await device.createZones(Set(CloudZone.allCases))
        let cipher = CatalogCipher(vaultKey: vaults.key)
        var records = [CloudRecord(name: SyncStore.headerName, sealed: try VaultStore.encoded(vaults.header))]
        for entry in entries {
            let name = VaultStore.newRecordName()
            records.append(CloudRecord(name: name, sealed: try cipher.seal(entry, recordName: name), content: 1))
        }
        for start in stride(from: 0, to: records.count, by: 400) {
            let batch = Array(records[start..<min(start + 400, records.count)])
            for result in try await device.save(batch, in: .catalog, policy: .allKeys).values { _ = try result.get() }
        }
    }

    private func join(_ name: String) async throws {
        let vault = try VaultStore.create(
            at: vaults.directory.appending(path: name), header: vaults.header, vaultKey: vaults.key,
            configuration: TestVaults.configuration, joining: FakeCloud.defaultAccount)
        await vault.close()
    }

    @Test func interruptedFirstSyncContinues() async throws {
        // 40 folders after the 49 items in each of them.
        var entries: [CatalogEntry] = []
        for number in 0..<40 {
            let parent = folder("folder \(number)")
            entries += (0..<49).map { folder("item \($0)", in: parent.id) } + [parent]
        }
        try await upload(entries)
        try await join("Phone")

        let interrupted = try await Device("Phone", vaults, cloud, failsOnce: true)
        let before = await cloud.calls.count
        // After the account, the zones, the header and two pages.
        await cloud.fail(.before(.offline), at: before + 6)
        await interrupted.sync()
        #expect(try await interrupted.state.loadedItems == 799)
        // What has arrived can be used, and nothing is out of its place.
        let shown = try await interrupted.vault.children(of: nil)
        #expect(shown.count == 15)
        #expect(try await interrupted.vault.children(of: shown[0].id).count == 49)
        await interrupted.close()

        let phone = try await Device("Phone", vaults, cloud)
        let start = await cloud.calls.count
        await phone.sync()
        // The other four pages of six.
        let pages = await cloud.calls.dropFirst(start).filter { $0.operation == .changes && $0.zone == .catalog }
        #expect(pages.count == 4)
        for entry in entries { #expect(try await phone.vault.item(entry.id) == entry) }
        #expect(try await phone.vault.children(of: nil).count == 40)
        #expect(try await phone.state == SyncState())
        // The header came from there, so it is not sent.
        #expect(await cloud.calls.dropFirst(start).allSatisfy { $0.operation != .save })
    }

    /// Also when the vault is locked until everything has arrived.
    @Test(arguments: [false, true]) func orphansAreHiddenDuringFirstSync(isLocked: Bool) async throws {
        let parent = folder("folder")
        let child = folder("child", in: parent.id)
        let orphan = folder("orphan", in: FileID())
        try await upload([child, orphan, parent])
        await cloud.setLimits(recordsPerPage: 1)
        try await join("Phone")

        let phone = try await Device("Phone", vaults, cloud)
        let shown = Mutex<[Set<String>]>([])
        await cloud.setBeforeCall { [vault = phone.vault] call in
            guard call.operation == .changes, call.zone == .catalog else { return }
            let names = Set(((try? await vault.children(of: nil)) ?? []).map(\.name))
            shown.withLock { $0.append(names) }
        }
        let added = Mutex<Set<FileID>>([])
        if isLocked {
            await phone.engine.attach(nil)
            await phone.sync()
            #expect(try await phone.vault.children(of: nil).isEmpty)
        }
        await phone.engine.attach(phone.vault) { changes in added.withLock { $0.formUnion(changes.added) } }
        await phone.sync()
        #expect(shown.withLock { $0.allSatisfy(\.isEmpty) })
        #expect(try await Set(phone.vault.children(of: nil).map(\.name)) == ["folder", "orphan"])
        #expect(added.withLock { $0 } == [parent.id, child.id, orphan.id])
        await phone.close()

        let reopened = try vaults.open("Phone")
        #expect(try await reopened.children(of: nil).count == 2)
    }

    /// Both devices saw an empty iCloud before either sent its vault.
    @Test func vaultCreatedMeanwhileIsNotOverwritten() async throws {
        let other = try TestVaults()
        let first = try await Device("Mac", other, cloud)
        _ = try await first.vault.createFolder(named: "theirs", in: nil)
        let mine = try await Device("Mac", vaults, cloud)
        _ = try await mine.vault.createFolder(named: "mine", in: nil)
        let isDone = Mutex(false)
        await cloud.setBeforeCall { call in
            guard call.operation == .changes else { return }
            let isFirst = isDone.withLock { done in
                defer { done = true }
                return !done
            }
            if isFirst { await first.sync() }
        }
        for _ in 0..<2 {
            await mine.sync()
            #expect(try await mine.state.pause == .otherVault)
        }
        #expect(await cloud.contents().count == 1)
        let header = try #require(await cloud.records(in: .catalog)[SyncStore.headerName])
        #expect(try header.sealed == VaultStore.encoded(other.header))
        #expect(try await mine.vault.children(of: nil).map(\.name) == ["mine"])
        // Nothing of this vault is there, so its keys can be changed.
        #expect(try await mine.store.zoneIDs().isEmpty)
        try await mine.vault.replaceHeader(vaults.header.replacingRecoveryKey(vaultKey: vaults.key).header)
    }
}
