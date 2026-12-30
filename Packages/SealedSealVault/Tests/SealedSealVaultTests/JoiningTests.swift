import Foundation
import SealedSealCore
import SealedSealFakeCloud
import SealedSealStorage
import SealedSealUI
import Testing

@testable import SealedSealSync
@testable import SealedSealVault

/// One device with its own folder and connection to iCloud.
struct TestDevice: Sendable {
    let place = TemporaryPlace()
    let cloud: FakeDevice
    let isMac: Bool
    private(set) var service: StoredVaultService

    private let defaults: String?

    /// `defaults` is the name of the settings, for a test that changes them.
    init(
        _ cloud: FakeCloud, account: String? = FakeCloud.defaultAccount, isMac: Bool = true, defaults: String? = nil
    ) async {
        self.cloud = await cloud.device(account: account)
        self.isMac = isMac
        self.defaults = defaults
        service = Self.service(at: place, self.cloud, isMac: isMac, defaults: defaults)
    }

    private static func service(
        at place: TemporaryPlace, _ cloud: FakeDevice, isMac: Bool, defaults: String?
    ) -> StoredVaultService {
        StoredVaultService(
            root: place.root, hasher: FastHasher(), configuration: nil, cloud: cloud, isMac: isMac,
            defaults: defaults.flatMap { UserDefaults(suiteName: $0) } ?? .standard)
    }

    /// As after the app was closed and started again. The vault is locked.
    mutating func restart() async {
        await service.engine?.stop()
        await service.lock()
        service = Self.service(at: place, cloud, isMac: isMac, defaults: defaults)
    }

    var hasNothing: Bool { !FileManager.default.fileExists(atPath: place.root.path) }

    func sync() async {
        await service.engine?.syncNow()
        await service.engine?.waitUntilIdle()
    }

    func names(in folder: FileID? = nil) async throws -> [String] {
        try await service.children(of: folder).map(\.name)
    }

    /// Waits for the state, because it is passed on by a task of its own.
    func waitForState(_ isExpected: (SealedSealUI.SyncState) -> Bool) async {
        for await state in service.syncStates where isExpected(state) { return }
    }
}

private struct UploadedVault {
    let mac: TestDevice
    let key: RecoveryKeyCode
    let folder: CatalogEntry
}

/// Joining the vault from another device, and what the account does to it.
@Suite(.timeLimit(.minutes(5)), .watchdog) struct JoiningTests {
    private let password = "correct horse battery"
    private let newPassword = "another long password"
    private let cloud = FakeCloud()

    /// A device whose vault, with one file in a folder, is in iCloud.
    private func uploadedVault() async throws -> UploadedVault {
        let mac = await TestDevice(cloud)
        let key = try await mac.service.createVault(password: password)
        let folder = try await mac.service.createFolder(named: "Folder", in: nil)
        let source = mac.place.directory.appending(path: "a.mov")
        try Data(repeating: 7, count: 100_000).write(to: source)
        _ = try await mac.service.importFile(at: source, into: folder.id) { _ in }
        try await mac.service.startSync()
        await mac.sync()
        return UploadedVault(mac: mac, key: key, folder: folder)
    }

    // MARK: Joining

    @Test func secondDeviceJoinsWithPassword() async throws {
        let uploaded = try await uploadedVault()
        let (mac, folder) = (uploaded.mac, uploaded.folder)
        let phone = await TestDevice(cloud, isMac: false)
        #expect(try await phone.service.cloudVault() == .found)
        #expect(phone.hasNothing)
        try await phone.service.joinVault(password: password)
        await phone.sync()
        #expect(try await phone.names() == ["Folder"])
        #expect(try await phone.names(in: folder.id) == ["a.mov"])
        #expect(await cloud.calls.allSatisfy { $0.operation != .loadChunk })
        await phone.waitForState { $0.phase == .idle && $0.loadedItems == nil && $0.catalogVersion > 0 }

        // It goes on after a restart, only by unlocking.
        await phone.service.lock()
        await phone.service.engine?.stop()
        _ = try await mac.service.rename(folder.id, to: "Renamed")
        await mac.sync()
        await #expect(throws: VaultError.vaultAlreadyExists) { try await phone.service.joinVault(password: password) }
        try await phone.service.unlock(password: password)
        await phone.sync()
        #expect(try await phone.names() == ["Renamed"])
        // A lock ends the access, not the sync.
        await phone.service.lock()
        #expect(await phone.service.engine?.vault == nil)
    }

    @Test func wrongPasswordStoresNothing() async throws {
        _ = try await uploadedVault()
        let phone = await TestDevice(cloud)
        await #expect(throws: VaultError.wrongPassword) { try await phone.service.joinVault(password: "wrong") }
        let wrongKey = try #require(RecoveryKeyCode(rawBytes: Data(count: 32)))
        await #expect(throws: VaultError.wrongRecoveryKey) {
            try await phone.service.joinVault(recoveryKey: wrongKey, newPassword: newPassword)
        }
        #expect(phone.hasNothing)
        try await phone.service.joinVault(password: password)
    }

    @Test func joinsWithRecoveryKeyAndNewPassword() async throws {
        let uploaded = try await uploadedVault()
        let (mac, key) = (uploaded.mac, uploaded.key)
        let phone = await TestDevice(cloud)
        // After the account and the header; the server stores the new password, but the phone does not learn it.
        await cloud.fail(.afterStoring(.offline), at: await cloud.calls.count + 3)
        await #expect(throws: VaultError.cloudUnavailable) {
            try await phone.service.joinVault(recoveryKey: key, newPassword: newPassword)
        }
        #expect(phone.hasNothing)
        try await phone.service.joinVault(recoveryKey: key, newPassword: newPassword)
        await phone.sync()
        #expect(try await phone.names() == ["Folder"])

        await mac.sync()
        for device in [mac, phone] {
            await device.service.lock()
            await #expect(throws: VaultError.wrongPassword) { try await device.service.unlock(password: password) }
            try await device.service.unlock(password: newPassword)
        }
    }

    /// The vault is stored, so that the next start asks for its password, but it does not open after the lock.
    @Test func lockDuringJoiningKeepsVaultClosed() async throws {
        _ = try await uploadedVault()
        let phone = await TestDevice(cloud)
        await cloud.setBeforeCall { [service = phone.service] call in
            if call.operation == .record { await service.lock() }
        }
        try await phone.service.joinVault(password: password)
        await cloud.setBeforeCall(nil)
        await #expect(throws: VaultError.locked) { try await phone.service.children(of: nil) }
        try await phone.service.unlock(password: password)
        await phone.sync()
        #expect(try await phone.names() == ["Folder"])
    }

    // MARK: Whether there is a vault

    @Test(arguments: [CloudError.offline, .throttled(after: 3), .other(code: 1), .notFound, .tokenExpired])
    func errorIsNotAnEmptyCloud(_ error: CloudError) async throws {
        let phone = await TestDevice(cloud)
        for call in 1...2 {
            await cloud.fail(.before(error), at: await cloud.calls.count + call)
            #expect(try await phone.service.cloudVault() == .unknown)
        }
        await #expect(throws: VaultError.cloudVaultNotFound) { try await phone.service.joinVault(password: password) }
        await cloud.fail(.before(error), at: await cloud.calls.count + 2)
        await #expect(throws: VaultError.self) { try await phone.service.joinVault(password: password) }
        #expect(phone.hasNothing)
    }

    @Test func onlyAnswerOfServerMeansNoVault() async throws {
        let phone = await TestDevice(cloud)
        #expect(try await phone.service.cloudVault() == .none)
        try await phone.cloud.createZones(Set(CloudZone.allCases))
        #expect(try await phone.service.cloudVault() == .none)
        await cloud.removeAllData()
        #expect(try await phone.service.cloudVault() == .none)
        phone.cloud.signIn(to: nil)
        #expect(try await phone.service.cloudVault() == .noAccount)
        #expect(try await StoredVaultService(root: phone.place.root).cloudVault() == .noAccount)
    }

    // MARK: Account

    @Test func startSyncNeedsAccount() async throws {
        let mac = await TestDevice(cloud, account: nil)
        await #expect(throws: VaultError.locked) { try await mac.service.startSync() }
        _ = try await mac.service.createVault(password: password)
        await #expect(throws: VaultError.noCloudAccount) { try await mac.service.startSync() }
        #expect(await mac.service.engine == nil)
        // Nothing was connected, so the keys can still be changed.
        try await mac.service.changePassword(from: password, to: newPassword)
    }

    @Test(arguments: [nil, "other"]) func lostAccountKeepsVault(_ account: String?) async throws {
        let uploaded = try await uploadedVault()
        let (mac, folder) = (uploaded.mac, uploaded.folder)
        mac.cloud.signIn(to: account)
        _ = try await mac.service.createFolder(named: "New", in: nil)
        await mac.sync()
        await mac.waitForState { $0.pause == (account == nil ? .noAccount : .otherAccount) }
        #expect(await cloud.records(in: .catalog, account: "other").isEmpty)
        #expect(await cloud.records(in: .catalog).count == 3)

        await mac.service.lock()
        try await mac.service.unlock(password: password)
        #expect(try await mac.names() == ["Folder", "New"])
        let file = try #require(try await mac.service.children(of: folder.id).first)
        let reader = try await mac.service.openContent(file.id)
        #expect(try await reader.read(0..<reader.length) == Data(repeating: 7, count: 100_000))

        mac.cloud.signIn(to: FakeCloud.defaultAccount)
        await mac.sync()
        #expect(await cloud.records(in: .catalog).count == 4)
    }

    @Test func secondVaultStaysLocal() async throws {
        _ = try await uploadedVault()
        let before = await cloud.records(in: .catalog)
        let phone = await TestDevice(cloud)
        _ = try await phone.service.createVault(password: password)
        _ = try await phone.service.createFolder(named: "Mine", in: nil)
        try await phone.service.startSync()
        await phone.sync()
        await phone.waitForState { $0.pause == .otherVault }
        #expect(await cloud.records(in: .catalog) == before)
        #expect(try await phone.names() == ["Mine"])

        // It was not accepted, so its keys belong only to this device.
        try await phone.service.changePassword(from: password, to: newPassword)
        let key = try await phone.service.replaceRecoveryKey(password: newPassword)
        await phone.service.lock()
        try await phone.service.unlock(recoveryKey: key, newPassword: password)
        #expect(await cloud.records(in: .catalog) == before)
    }

    @Test func fullStorageIsTriedAgainAtOnce() async throws {
        let mac = try await uploadedVault().mac
        await cloud.setQuota(0)
        _ = try await mac.service.createFolder(named: "Waiting", in: nil)
        await mac.sync()
        await mac.waitForState { $0.pause == .storageFull }
        await cloud.setQuota(nil)
        try await mac.service.syncNow()
        await mac.waitForState { $0.pause == nil && $0.waitingChanges == 0 }
        await mac.service.lock()
        await #expect(throws: VaultError.locked) { try await mac.service.syncNow() }
    }

    // MARK: Without the user

    /// The app may start only for a notification, and then nobody unlocks the vault.
    @Test func vaultSynchronizesBeforeFirstUnlock() async throws {
        let mac = try await uploadedVault().mac
        let phone = await TestDevice(cloud)
        try await phone.service.joinVault(password: password)
        await phone.sync()
        await phone.service.lock()
        await phone.service.engine?.stop()
        _ = try await mac.service.createFolder(named: "New", in: nil)
        await mac.sync()

        // The files of the phone in a new process.
        let copy = await TestDevice(cloud)
        try FileManager.default.createDirectory(
            at: copy.place.root.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: phone.place.root, to: copy.place.root)
        let before = await cloud.calls.count
        await copy.service.synchronize()
        #expect(await cloud.calls.dropFirst(before).contains { $0.operation == .changes && $0.zone == .catalog })
        try await copy.service.unlock(password: password)
        await copy.sync()
        #expect(try await copy.names() == ["Folder", "New"])
    }

    @Test func vaultWithoutSyncStaysLocal() async throws {
        let mac = await TestDevice(cloud)
        await mac.service.synchronize()
        #expect(mac.hasNothing)
        _ = try await mac.service.createVault(password: password)
        await mac.service.synchronize()
        #expect(await mac.service.engine == nil)
        #expect(await cloud.calls.isEmpty)
    }

    /// Only an import asks for time in the background, at once with its size and without waiting for iCloud.
    @Test func importRequestsTransfer() async throws {
        let mac = try await uploadedVault().mac
        _ = try await mac.service.createFolder(named: "New", in: nil)
        let source = mac.place.directory.appending(path: "a.mov")
        mac.cloud.setOffline(true)
        _ = try await mac.service.importFile(at: source, into: nil) { _ in }
        for await state in mac.service.transfers where state.transferRequests > 0 {
            #expect(state.transferRequests == 1)
            #expect(state.waitingBytes > 100_000)
            break
        }
    }

    // MARK: Keys

    /// Until a change can reach all devices (#134).
    @Test func keysOfSynchronizedVaultCannotChange() async throws {
        let uploaded = try await uploadedVault()
        let (mac, key) = (uploaded.mac, uploaded.key)
        let header = try VaultStore.storedHeader(at: mac.place.root)
        await #expect(throws: VaultError.keysCannotChangeYet) {
            try await mac.service.changePassword(from: password, to: newPassword)
        }
        await #expect(throws: VaultError.keysCannotChangeYet) {
            try await mac.service.replaceRecoveryKey(password: password)
        }
        await mac.service.lock()
        await #expect(throws: VaultError.keysCannotChangeYet) {
            try await mac.service.unlock(recoveryKey: key, newPassword: newPassword)
        }
        #expect(try VaultStore.storedHeader(at: mac.place.root) == header)
        try await mac.service.unlock(password: password)
    }
}
