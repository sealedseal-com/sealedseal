import CryptoKit
import Foundation
import SealedSealCore
import SealedSealStorage
import SealedSealUI
import Testing

@testable import SealedSealVault

/// A new place for a vault in the temporary directory, removed when the instance goes away.
final class TemporaryPlace: Sendable {
    let directory = FileManager.default.testDirectory
        .appending(path: "SealedSealVaultTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    /// Two levels that do not exist yet, as in Application Support.
    var root: URL { directory.appending(path: "App/Vault", directoryHint: .isDirectory) }

    deinit { try? FileManager.default.removeItem(at: directory) }

    func contents() throws -> [String: Data] {
        var result: [String: Data] = [:]
        for name in try FileManager.default.subpathsOfDirectory(atPath: root.path) {
            result[name] = (try? Data(contentsOf: root.appending(path: name))) ?? Data()
        }
        return result
    }
}

/// Fast, for tests of everything except the derivation itself.
struct FastHasher: PasswordHashing {
    var onDerive: @Sendable () -> Void = {}

    func deriveKey(password: String, parameters: KDFParameters) throws -> SymmetricKey {
        onDerive()
        return SymmetricKey(data: SHA256.hash(data: parameters.salt + Data(password.utf8)))
    }
}

@Suite(.timeLimit(.minutes(5)), .watchdog) struct StoredVaultServiceTests {
    private let password = "correct horse battery"
    private let place = TemporaryPlace()

    @Test func keepingEverythingIsRemembered() async throws {
        // They have a lock of their own.
        nonisolated(unsafe) let defaults = MemoryDefaults()
        func service() -> StoredVaultService {
            StoredVaultService(root: place.root, hasher: FastHasher(), defaults: defaults)
        }
        // Each one goes away before the next one, because it holds the folder.
        do {
            let vault = service()
            #expect(await vault.keepsEverythingOnDevice())
            await #expect(throws: VaultError.locked) { try await vault.setKeepsEverythingOnDevice(false) }
            _ = try await vault.createVault(password: password)
            try await vault.setKeepsEverythingOnDevice(false)
            #expect(await !vault.keepsEverythingOnDevice())
        }
        do {
            let vault = service()
            #expect(await !vault.keepsEverythingOnDevice())
            try await vault.unlock(password: password)
            try await vault.setKeepsEverythingOnDevice(true)
        }
        let last = service()
        #expect(await last.keepsEverythingOnDevice())
    }

    /// On by default, also after an update. The Mac has no such setting.
    @Test func wifiSettingIsRemembered() async throws {
        nonisolated(unsafe) let defaults = MemoryDefaults()
        func service(isMac: Bool) -> StoredVaultService {
            StoredVaultService(
                root: place.root, hasher: FastHasher(), configuration: nil, isMac: isMac, defaults: defaults)
        }
        let first = service(isMac: false)
        #expect(await first.largeFilesWaitForWiFi() == true)
        await first.setLargeFilesWaitForWiFi(false)
        #expect(await service(isMac: false).largeFilesWaitForWiFi() == false)
        #expect(await service(isMac: true).largeFilesWaitForWiFi() == nil)
    }

    private func service() -> StoredVaultService { StoredVaultService(root: place.root, hasher: FastHasher()) }

    /// The whole life of a vault with the real key derivation.
    @Test func vaultSurvivesClosingAndNewPassword() async throws {
        let recoveryKey: RecoveryKeyCode
        let folder: CatalogEntry
        let inner: CatalogEntry
        do {
            let service = StoredVaultService(root: place.root)
            #expect(try await !service.vaultExists())
            // Asking must not create anything.
            #expect(!FileManager.default.fileExists(atPath: place.directory.path))
            recoveryKey = try await service.createVault(password: password)
            folder = try await service.createFolder(named: "Tajná složka Alfa", in: nil)
            let other = try await service.createFolder(named: "Tajná složka Beta", in: nil)
            inner = try await service.move(other.id, into: folder.id)
            #expect(try await service.rename(inner.id, to: "Tajná složka Gama").name == "Tajná složka Gama")
            await service.lock()
        }

        let service = StoredVaultService(root: place.root)
        #expect(try await service.vaultExists())
        await #expect(throws: VaultError.wrongPassword) { try await service.unlock(password: "wrong") }
        await #expect(throws: VaultError.locked) { try await service.children(of: nil) }
        try await service.unlock(password: password)
        #expect(try await service.children(of: nil).map(\.id) == [folder.id])
        #expect(try await service.children(of: folder.id).map(\.name) == ["Tajná složka Gama"])
        #expect(try await service.path(to: inner.id).map(\.id) == [folder.id])
        #expect(try await service.item(folder.id).name == folder.name)
        await service.lock()

        let wrongKey = try #require(RecoveryKeyCode(rawBytes: Data(count: 32)))
        await #expect(throws: VaultError.wrongRecoveryKey) {
            try await service.unlock(recoveryKey: wrongKey, newPassword: "another long password")
        }
        try await service.unlock(password: password)
        await service.lock()
        try await service.unlock(recoveryKey: recoveryKey, newPassword: "another long password")
        #expect(try await service.children(of: folder.id).map(\.id) == [inner.id])
        await service.lock()
        await #expect(throws: VaultError.wrongPassword) { try await service.unlock(password: password) }
        try await service.unlock(password: "another long password")
        #expect(try await service.children(of: nil).map(\.id) == [folder.id])
    }

    @Test func nothingReadableIsOnDisk() async throws {
        let service = service()
        let recoveryKey = try await service.createVault(password: password)
        for index in 0..<200 { _ = try await service.createFolder(named: "Readable name \(index)", in: nil) }
        // Also while the vault is open, when the write-ahead log of the database exists.
        for isOpen in [true, false] {
            if !isOpen { await service.lock() }
            let contents = try place.contents()
            #expect(contents.values.contains { !$0.isEmpty })
            let secrets = ["Readable name", password, recoveryKey.text].map { Data($0.utf8) } + [recoveryKey.rawBytes]
            for (name, data) in contents {
                #expect(!name.contains("Readable"))
                for secret in secrets { #expect(data.range(of: secret) == nil, "\(name)") }
            }
        }
    }

    @Test func vaultIsNeverReplaced() async throws {
        let service = service()
        _ = try await service.createVault(password: password)
        await #expect(throws: VaultError.vaultAlreadyExists) { try await service.createVault(password: "second one") }
        await service.lock()
        await #expect(throws: VaultError.vaultAlreadyExists) { try await service.createVault(password: "second one") }
        try await service.unlock(password: password)
    }

    @Test func missingVaultCannotBeUnlocked() async throws {
        let service = service()
        let key = try #require(RecoveryKeyCode(rawBytes: Data(count: 32)))
        await #expect(throws: VaultError.vaultNotFound) { try await service.unlock(password: password) }
        await #expect(throws: VaultError.vaultNotFound) {
            try await service.unlock(recoveryKey: key, newPassword: password)
        }
    }

    @Test func secondInstanceReportsVaultInUse() async throws {
        var first: StoredVaultService? = service()
        _ = try await first?.createVault(password: password)
        // Locking does not give the folder up: the first window is still there.
        await first?.lock()
        let second = service()
        await #expect(throws: VaultError.inUse) { try await second.vaultExists() }
        await #expect(throws: VaultError.inUse) { try await second.unlock(password: password) }
        await #expect(throws: VaultError.inUse) { try await second.createVault(password: password) }
        first = nil
        #expect(try await second.vaultExists())
        try await second.unlock(password: password)
    }

    /// The lock arrives while the key is being derived, so it runs right after the unlocking.
    @Test func lockDuringUnlockingWins() async throws {
        let recoveryKey: RecoveryKeyCode
        do { recoveryKey = try await self.service().createVault(password: password) }
        let (derivations, continuation) = AsyncStream.makeStream(of: Void.self)
        let service = StoredVaultService(
            root: place.root,
            hasher: FastHasher {
                continuation.yield()
                Thread.sleep(forTimeInterval: 0.05)
            })
        var iterator = derivations.makeAsyncIterator()

        async let unlocking: Void = service.unlock(password: password)
        await iterator.next()
        await service.lock()
        try await unlocking
        await #expect(throws: VaultError.locked) { try await service.children(of: nil) }

        async let recovering: Void = service.unlock(recoveryKey: recoveryKey, newPassword: "another long password")
        await iterator.next()
        await service.lock()
        try await recovering
        await #expect(throws: VaultError.locked) { try await service.children(of: nil) }
        // Success means that the password is changed.
        try await service.unlock(password: "another long password")
    }

    @Test func damagedHeaderIsReportedAndKept() async throws {
        do { _ = try await self.service().createVault(password: password) }
        let database = place.root.appending(path: "catalog.sqlite")
        var data = try Data(contentsOf: database)
        while let range = data.range(of: Data("\"vaultID\"".utf8)) {
            data.replaceSubrange(range, with: Data("\"vaultIX\"".utf8))
        }
        try data.write(to: database)
        let service = service()
        await #expect(throws: VaultError.vaultDamaged) { try await service.vaultExists() }
        await #expect(throws: VaultError.vaultDamaged) { try await service.createVault(password: password) }
        #expect(try Data(contentsOf: database) == data)
    }

    @Test func vaultSynchronizesWithAccount() async throws {
        let service = service()
        await #expect(throws: VaultError.locked) { try await service.isSynchronized() }
        _ = try await service.createVault(password: password)
        #expect(try await !service.isSynchronized())
        try await SyncStore(root: place.root).bindAccount("made-up account")
        #expect(try await service.isSynchronized())
    }

    @Test func modesReachStorage() async throws {
        let configuration = StorageConfiguration(cacheLimitBytes: 0, keepEverythingLocal: false)
        let service = StoredVaultService(root: place.root, hasher: FastHasher(), configuration: configuration)
        _ = try await service.createVault(password: password)
        let folder = try await service.createFolder(named: "A", in: nil)
        let source = place.directory.appending(path: "a.txt")
        try Data("text".utf8).write(to: source)
        let file = try await service.importFile(at: source, into: folder.id) { _ in }

        // Nothing is removed, so nothing has to be in iCloud.
        for mode in [SealedSealUI.StorageMode.alwaysOffline, .alwaysOnline] {
            try await service.setMode(mode, of: file.id)
            #expect(try await service.status(of: file.id) == .init(state: .onlyOnThisDevice, mode: mode, source: .own))
        }
        try await service.setMode(.automatic, of: file.id)
        #expect(try await service.status(of: file.id) == .init(state: .onlyOnThisDevice))
        await #expect(throws: VaultError.notInCloudYet(files: 1)) { try await service.removeFromDevice(file.id) }

        try await service.setMode(.alwaysOffline, of: folder.id)
        #expect(
            try await service.status(of: file.id)
                == .init(state: .onlyOnThisDevice, mode: .alwaysOffline, source: .folder(folder.id)))
        #expect(VaultError(mapping: StorageError.cloudNotChecked) == .cloudNotChecked)
    }

    @Test func errorsOfStorageAreTranslated() async throws {
        let service = service()
        _ = try await service.createVault(password: password)
        let folder = try await service.createFolder(named: "A", in: nil)
        await #expect(throws: VaultError.itemNotFound) { try await service.item(FileID()) }
        await #expect(throws: VaultError.invalidName) { try await service.rename(folder.id, to: "a/b") }
        await #expect(throws: VaultError.wouldCreateCycle) { try await service.move(folder.id, into: folder.id) }
        #expect(VaultError(mapping: StorageError.io(errno: ENOSPC)) == .diskFull)
        #expect(VaultError(mapping: StorageError.closed) == .locked)
        #expect(VaultError(mapping: CoreError.unsupportedVersion(9)) == .newerVersion)
        #expect(VaultError(mapping: CocoaError(.fileNoSuchFile)) == .storage(code: -1))
        // Often only the app of the cloud service does not run.
        let message = VaultError(mapping: StorageError.sourceDownloadFailed).message
        #expect(message.key.contains("Check that the app of the service is running"))
    }
}
