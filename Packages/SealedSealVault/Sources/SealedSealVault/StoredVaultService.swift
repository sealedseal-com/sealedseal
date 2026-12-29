import Foundation
import SealedSealCore
import SealedSealStorage
import SealedSealUI

/// The real vault: `VaultService` on top of the encrypted storage in one folder of this device.
///
/// Only one instance works with the folder at a time; another one, also in another process, gets `VaultError.inUse`.
/// The actor keeps the derivation of keys and the work with the database away from the main thread.
public actor StoredVaultService: VaultService {
    /// `Application Support/SealedSeal/Vault`, inside the container when the app is sandboxed.
    public static var defaultLocation: URL {
        URL.applicationSupportDirectory.appending(path: "SealedSeal/Vault", directoryHint: .isDirectory)
    }

    /// Without iCloud everything must stay on the device, so the limit of the cache is not used.
    private static let configuration = StorageConfiguration(cacheLimitBytes: .max, keepEverythingLocal: true)

    private let root: URL
    private let hasher: any PasswordHashing
    /// Taken at the first use of an existing vault and kept until this instance goes away, also while locked.
    private var folderLock: FolderLock?
    /// `nil` while the vault is locked.
    private var store: VaultStore?
    /// Grows with every `lock()`, so that an unlocking that was already running does not leave the vault open.
    private var lockCount = 0

    public init(root: URL = StoredVaultService.defaultLocation, hasher: any PasswordHashing = Argon2idHasher()) {
        self.root = root
        self.hasher = hasher
    }

    // MARK: Setup and lock

    public func vaultExists() throws -> Bool {
        try mappingErrors { try storedHeader() != nil }
    }

    public func createVault(password: String) throws -> RecoveryKeyCode {
        try mappingErrors {
            try FolderLock.createFolder(root)
            guard try storedHeader() == nil else { throw VaultError.vaultAlreadyExists }
            let (header, vaultKey, recoveryKey) = try VaultHeader.create(password: password, hasher: hasher)
            // Before anything is stored: a vault whose recovery key cannot be shown must not come into being.
            guard let code = RecoveryKeyCode(rawBytes: recoveryKey.rawBytes) else { throw CoreError.invalidKeyLength }
            store = try VaultStore.create(
                at: root, header: header, vaultKey: vaultKey, configuration: Self.configuration)
            return code
        }
    }

    public func unlock(password: String) throws {
        try mappingErrors {
            guard let header = try storedHeader() else { throw VaultError.vaultNotFound }
            let vaultKey = try header.unlock(password: password, hasher: hasher)
            // An open vault stays as it is; the password was only checked.
            guard store == nil else { return }
            store = try VaultStore.open(at: root, vaultKey: vaultKey, configuration: Self.configuration)
        }
    }

    public func unlock(recoveryKey: RecoveryKeyCode, newPassword: String) async throws {
        let startedAt = lockCount
        let (opened, newHeader) = try mappingErrors {
            guard let header = try storedHeader() else { throw VaultError.vaultNotFound }
            let vaultKey: VaultKey
            do {
                vaultKey = try header.unlock(recoveryKey: RecoveryKey(rawBytes: recoveryKey.rawBytes))
            } catch CoreError.authenticationFailed {
                throw VaultError.wrongRecoveryKey
            }
            let newHeader = try header.changingPassword(to: newPassword, vaultKey: vaultKey, hasher: hasher)
            // The catalog must open before the password changes, so a failure leaves the old password valid.
            return (
                try VaultStore.open(at: root, vaultKey: vaultKey, configuration: Self.configuration), newHeader
            )
        }
        do {
            try await opened.replaceHeader(newHeader)
        } catch {
            await opened.close()
            throw VaultError(mapping: error)
        }
        // Other calls could run during the `await`. The password is changed in any case.
        guard lockCount == startedAt, store == nil else { return await opened.close() }
        store = opened
    }

    public func lock() async {
        lockCount += 1
        let closing = store
        // First, so that nothing can start using the vault during the `await`.
        store = nil
        await closing?.close()
    }

    // MARK: Browsing

    public func item(_ id: FileID) async throws -> CatalogEntry {
        let store = try openStore()
        return try await mappingErrors { try await store.item(id) }
    }

    public func children(of folder: FileID?) async throws -> [CatalogEntry] {
        let store = try openStore()
        return try await mappingErrors { try await store.children(of: folder) }
    }

    public func path(to id: FileID) async throws -> [CatalogEntry] {
        let store = try openStore()
        return try await mappingErrors { try await store.path(to: id) }
    }

    // MARK: Changes

    public func createFolder(named name: String, in parent: FileID?) async throws -> CatalogEntry {
        let store = try openStore()
        return try await mappingErrors { try await store.createFolder(named: name, in: parent) }
    }

    public func rename(_ id: FileID, to name: String) async throws -> CatalogEntry {
        let store = try openStore()
        return try await mappingErrors { try await store.rename(id, to: name) }
    }

    public func move(_ id: FileID, into parent: FileID?) async throws -> CatalogEntry {
        let store = try openStore()
        return try await mappingErrors { try await store.move(id, into: parent) }
    }

    // MARK: Waiting for the storage

    // The storage cannot do these yet; they come with the second part of
    // https://github.com/sealedseal-com/sealedseal/issues/25. Until then the app does not use this service.

    public func status(of id: FileID) throws -> SealedSealUI.ItemStatus { throw try notConnected() }
    public func usage() throws -> SealedSealUI.StorageUsage { throw try notConnected() }
    public func importFile(
        at source: URL, into parent: FileID?, progress: @escaping @Sendable (Double) -> Void
    ) throws -> CatalogEntry { throw try notConnected() }
    public func export(_ id: FileID, to target: URL) throws { throw try notConnected() }
    public func moveToTrash(_ id: FileID) throws { throw try notConnected() }
    public func trash() throws -> [CatalogEntry] { throw try notConnected() }
    public func restore(_ id: FileID) throws -> CatalogEntry { throw try notConnected() }
    public func deletePermanently(_ id: FileID) throws { throw try notConnected() }
    public func openContent(_ id: FileID) throws -> any SealedSealUI.ContentReader { throw try notConnected() }

    private func notConnected() throws -> VaultError {
        _ = try openStore()
        return .storage(code: ENOTSUP)
    }

    // MARK: Helpers

    private func openStore() throws -> VaultStore {
        guard let store else { throw VaultError.locked }
        return store
    }

    /// `nil` when there is no vault. Makes sure that no other instance uses the folder.
    private func storedHeader() throws -> VaultHeader? {
        if folderLock == nil { folderLock = try FolderLock(root) }
        guard folderLock != nil else { return nil }
        return try VaultStore.storedHeader(at: root)
    }
}
