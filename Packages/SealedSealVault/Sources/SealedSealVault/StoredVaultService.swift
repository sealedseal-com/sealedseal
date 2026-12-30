import Foundation
import SealedSealCore
import SealedSealStorage
import SealedSealSync
import SealedSealUI
import Synchronization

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
    static let defaultConfiguration = StorageConfiguration(cacheLimitBytes: .max, keepEverythingLocal: true)

    private let root: URL
    private let hasher: any PasswordHashing
    private let configuration: StorageConfiguration
    private let biometrics: BiometricKeys?
    /// The open prompt, so that a lock can close it.
    private var keyRequest: (any BiometricKeyRequest)?
    /// Taken at the first use of an existing vault and kept until this instance goes away, also while locked.
    private var folderLock: FolderLock?
    /// `nil` while the vault is locked.
    private var store: VaultStore?
    /// Replaced by every lock, so that a reader from before it stays closed.
    private var cache = ChunkCache()
    /// Grows with every `lock()`, so that an unlocking that was already running does not leave the vault open.
    private var lockCount = 0
    /// Held while the header is read, changed and stored, so that two changes never undo each other.
    private var isChangingHeader = false
    private var headerWaiters: [CheckedContinuation<Void, Never>] = []
    private let cloud: (any CloudDatabase)?
    /// Only for a vault that belongs to an account. It goes on while the vault is locked.
    private(set) var engine: SyncEngine?
    private let syncStatus = SyncStatus()

    /// Without `biometrics` the vault opens only with the password and the recovery key, without `cloud` it stays on this
    /// device.
    public init(
        root: URL = StoredVaultService.defaultLocation, hasher: any PasswordHashing = Argon2idHasher(),
        biometrics: BiometricKeys? = nil, cloud: (any CloudDatabase)? = nil
    ) {
        self.init(
            root: root, hasher: hasher, configuration: Self.defaultConfiguration, biometrics: biometrics, cloud: cloud)
    }

    /// For tests of another configuration.
    init(
        root: URL, hasher: any PasswordHashing, configuration: StorageConfiguration, biometrics: BiometricKeys? = nil,
        cloud: (any CloudDatabase)? = nil
    ) {
        self.root = root
        self.hasher = hasher
        self.configuration = configuration
        self.biometrics = biometrics
        self.cloud = cloud
    }

    deinit {
        // Its requests would hold it and the database.
        if let engine { Task { await engine.stop() } }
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
                at: root, header: header, vaultKey: vaultKey, configuration: configuration)
            biometrics?.forgetEverything()
            return code
        }
    }

    public func unlock(password: String) async throws {
        let header = try mappingErrors {
            let opened = try openHeader { try $0.unlock(password: password, hasher: hasher) }
            biometrics?.forgetLostKey(of: opened.header.vaultID)
            // An open vault stays as it is; the password was only checked.
            if store == nil {
                store = try VaultStore.open(at: root, vaultKey: opened.vaultKey, configuration: configuration)
            }
            return opened.header
        }
        // When this fails, the next unlocking tries it again.
        try? await store?.acceptReceivedHeader(header)
        await vaultDidOpen()
    }

    public func unlock(recoveryKey: RecoveryKeyCode, newPassword: String) async throws {
        let startedAt = lockCount
        await beginHeaderChange()
        defer { endHeaderChange() }
        let (opened, header, newHeader) = try mappingErrors {
            let (_, header, vaultKey) = try openHeader { try Self.vaultKey(of: $0, recoveryKey: recoveryKey) }
            let newHeader = try header.changingPassword(to: newPassword, vaultKey: vaultKey, hasher: hasher)
            // The catalog must open before the password changes, so a failure leaves the old password valid.
            return (
                try VaultStore.open(at: root, vaultKey: vaultKey, configuration: configuration), header, newHeader
            )
        }
        do {
            do { try await opened.replaceHeader(newHeader) } catch StorageError.headerIsSynchronized {
                // Works also offline: the password was forgotten. The next cycle sends it.
                try await opened.setPendingHeader(newHeader, replacing: header, isValidHere: true)
            }
        } catch {
            await opened.close()
            throw VaultError(mapping: error)
        }
        biometrics?.forgetLostKey(of: newHeader.vaultID)
        // Other calls could run during the `await`. The password is changed in any case.
        guard lockCount == startedAt, store == nil else { return await opened.close() }
        store = opened
        await vaultDidOpen()
    }

    private static func vaultKey(of header: VaultHeader, recoveryKey: RecoveryKeyCode) throws -> VaultKey {
        do {
            return try header.unlock(recoveryKey: RecoveryKey(rawBytes: recoveryKey.rawBytes))
        } catch CoreError.authenticationFailed {
            throw VaultError.wrongRecoveryKey
        }
    }

    public func lock() async {
        lockCount += 1
        keyRequest?.cancel()
        keyRequest = nil
        let closing = store
        // First, so that nothing can start using the vault during the `await`.
        store = nil
        cache.close()
        cache = ChunkCache()
        guard let closing else { return }
        await closing.close()
        await engine?.detach(closing)
    }

    // MARK: iCloud

    public nonisolated var syncStates: AsyncStream<SealedSealUI.SyncState> { syncStatus.states }

    public func cloudVault() async throws -> CloudVaultState {
        guard let cloud else { return .noAccount }
        do {
            return try await CloudVault.exists(in: cloud) ? .found : .none
        } catch CloudError.notSignedIn {
            return .noAccount
        } catch {
            return .unknown
        }
    }

    public func joinVault(password: String) async throws {
        let startedAt = lockCount
        let found = try await vaultToJoin()
        let vaultKey = try mappingErrors { try found.header.unlock(password: password, hasher: hasher) }
        try await store(found.header, vaultKey, account: found.account, startedAt: startedAt)
    }

    public func joinVault(recoveryKey: RecoveryKeyCode, newPassword: String) async throws {
        let startedAt = lockCount
        let found = try await vaultToJoin()
        let (header, vaultKey) = try mappingErrors {
            let vaultKey = try Self.vaultKey(of: found.header, recoveryKey: recoveryKey)
            return (try found.header.changingPassword(to: newPassword, vaultKey: vaultKey, hasher: hasher), vaultKey)
        }
        // First there, so that this device never has a password the others do not get.
        try await mappingErrors { [cloud] in
            guard let cloud else { throw VaultError.noCloudAccount }
            try await found.replaceHeader(with: header, in: cloud)
        }
        try await store(header, vaultKey, account: found.account, startedAt: startedAt)
    }

    private func vaultToJoin() async throws -> CloudVault {
        guard let cloud else { throw VaultError.noCloudAccount }
        guard try !vaultExists() else { throw VaultError.vaultAlreadyExists }
        guard let found = try await mappingErrors({ try await CloudVault.load(from: cloud) }) else {
            throw VaultError.cloudVaultNotFound
        }
        return found
    }

    /// Stores the vault from iCloud on this device and opens it, unless a lock came since `startedAt`.
    private func store(_ header: VaultHeader, _ vaultKey: VaultKey, account: String, startedAt: Int) async throws {
        let joined = try mappingErrors {
            try FolderLock.createFolder(root)
            guard try storedHeader() == nil else { throw VaultError.vaultAlreadyExists }
            return try VaultStore.create(
                at: root, header: header, vaultKey: vaultKey, configuration: configuration, joining: account)
        }
        biometrics?.forgetEverything()
        guard lockCount == startedAt else { return await joined.close() }
        store = joined
        await connect()
    }

    public func startSync() async throws {
        _ = try openStore()
        guard let cloud else { throw VaultError.noCloudAccount }
        let account = try await mappingErrors { try await cloud.accountID() }
        if try mappingErrors({ try !VaultStore.isSynchronized(at: root) }) {
            let syncStore = try mappingErrors { try SyncStore(root: root) }
            try await mappingErrors { try await syncStore.bindAccount(account) }
        }
        await connect()
    }

    /// Hands the open vault to the engine, which is made at the first use, and starts a cycle. Does nothing for a vault
    /// that is not synchronized.
    private func connect() async {
        guard let cloud, let opened = store else { return }
        do {
            if engine == nil {
                guard try VaultStore.isSynchronized(at: root) else { return }
                let new = SyncEngine(store: try SyncStore(root: root), cloud: cloud)
                engine = new
                syncStatus.follow(new.states)
            }
        } catch {
            return syncStatus.update { $0.failure = VaultError(mapping: error) }
        }
        await engine?.attach(opened) { [syncStatus] _ in syncStatus.update { $0.catalogVersion += 1 } }
        // A lock may have come during the `await`.
        guard store === opened else { return await engine?.detach(opened) ?? () }
        await engine?.startCycle()
    }

    // MARK: Keys

    public func changePassword(from current: String, to new: String) async throws {
        try await changeHeader(password: current) { [hasher] header, vaultKey in
            (try header.changingPassword(to: new, vaultKey: vaultKey, hasher: hasher), ())
        }
    }

    public func replaceRecoveryKey(password: String) async throws -> RecoveryKeyCode {
        try await changeHeader(password: password, hasNewRecoveryKey: true) { header, vaultKey in
            let (newHeader, recoveryKey) = try header.replacingRecoveryKey(vaultKey: vaultKey)
            // Before anything is stored: a key that cannot be shown must not replace the old one.
            guard let code = RecoveryKeyCode(rawBytes: recoveryKey.rawBytes) else { throw CoreError.invalidKeyLength }
            return (newHeader, code)
        }
    }

    public func needsNewRecoveryKey() throws -> Bool {
        _ = try openStore()
        return try mappingErrors {
            guard let headers = try storedHeaders() else { return false }
            return headers.current.isRecoveryPartDamaged || headers.isRecoveryKeyUnseen
        }
    }

    public func confirmRecoveryKey() throws {
        try mappingErrors { try VaultStore.confirmRecoveryKey(at: root) }
    }

    private func beginHeaderChange() async {
        if isChangingHeader {
            await withCheckedContinuation { headerWaiters.append($0) }
        } else {
            isChangingHeader = true
        }
    }

    /// Hands the turn over to the next waiting change, if there is one.
    private func endHeaderChange() {
        if headerWaiters.isEmpty { isChangingHeader = false } else { headerWaiters.removeFirst().resume() }
    }

    // MARK: Biometrics

    public func biometricStatus() throws -> BiometricStatus {
        guard let biometrics else { return .unavailable }
        return try mappingErrors {
            guard let header = try storedHeader() else { return .unavailable }
            return biometrics.status(of: header.vaultID)
        }
    }

    /// The key comes from the password, never from the open vault, so nobody else at an unlocked device can turn it on.
    public func turnOnBiometrics(password: String) throws {
        _ = try openStore()
        try mappingErrors {
            let opened = try openHeader { try $0.unlock(password: password, hasher: hasher) }
            guard let biometrics else { throw VaultError.biometricsUnavailable }
            try biometrics.turnOn(opened.vaultKey, for: opened.header.vaultID)
        }
    }

    public func turnOffBiometrics() throws {
        _ = try openStore()
        try mappingErrors {
            guard let header = try storedHeader() else { throw VaultError.vaultNotFound }
            try biometrics?.turnOff(for: header.vaultID)
        }
    }

    public func unlockWithBiometrics(reason: String) async throws {
        guard store == nil else { return }
        guard let biometrics else { throw VaultError.biometricsUnavailable }
        let startedAt = lockCount
        let (vaultID, request) = try mappingErrors {
            guard let header = try storedHeader() else { throw VaultError.vaultNotFound }
            return (header.vaultID, try biometrics.request(for: header.vaultID, reason: reason))
        }
        // Set before the `await`, so that a lock closes also a prompt that has not appeared yet.
        keyRequest?.cancel()
        keyRequest = request
        let answer: Result<VaultKey, any Error>
        do { answer = .success(try await request.key()) } catch { answer = .failure(error) }
        if keyRequest === request { keyRequest = nil }
        // Whatever the answer is, it came too late.
        guard lockCount == startedAt else { throw VaultError.locked }
        try mappingErrors {
            let vaultKey = try biometrics.key(from: answer, for: vaultID)
            // Opened in another way during the prompt.
            guard store == nil else { return }
            store = try VaultStore.open(at: root, vaultKey: vaultKey, configuration: configuration)
        }
        await vaultDidOpen()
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

    public func thumbnail(of id: FileID) async throws -> Data? {
        let store = try openStore()
        return try await mappingErrors { try await store.thumbnail(of: id) }
    }

    // MARK: Changes

    public func createFolder(named name: String, in parent: FileID?) async throws -> CatalogEntry {
        try await change { try await $0.createFolder(named: name, in: parent) }
    }

    public func rename(_ id: FileID, to name: String) async throws -> CatalogEntry {
        try await change { try await $0.rename(id, to: name) }
    }

    public func move(_ id: FileID, into parent: FileID?) async throws -> CatalogEntry {
        try await change { try await $0.move(id, into: parent) }
    }

    /// Reports progress by the sealed bytes, whose total is known from the size of the source.
    public func importFile(
        at source: URL, into parent: FileID?, progress: @escaping @Sendable (ImportStep) -> Void
    ) async throws -> CatalogEntry {
        let total = Atomic<Int64>(1)
        return try await change { store in
            try await store.importFile(at: source, into: parent) { sealedBytes in
                progress(.encrypting(min(Double(sealedBytes) / Double(total.load(ordering: .relaxed)), 1)))
            } phase: { phase in
                switch phase {
                case .downloading(let fraction): progress(.downloading(fraction))
                case .sealing(let size):
                    let overhead = Int64(ChunkLayout(plaintextLength: size).chunkCount * ChunkCipher.overhead)
                    total.store(size + overhead, ordering: .relaxed)
                    progress(.encrypting(0))
                }
            }
        }
    }

    public func export(_ id: FileID, to target: URL) async throws {
        let reader = try await openReader(id)
        try await SealedSealVault.export(reader, to: target)
    }

    // MARK: Status

    /// Without iCloud a file that is not whole on this device is damaged. The status of a folder says nothing about
    /// the files in it yet. `VaultStore.status(of:)` is for a vault with iCloud: it would not see a chunk lost from the
    /// disk and would call a file that is waiting for upload missing as soon as one chunk is.
    public func status(of id: FileID) async throws -> SealedSealUI.ItemStatus {
        let store = try openStore()
        return try await mappingErrors {
            guard try await store.item(id).kind != .folder else { return SealedSealUI.ItemStatus(state: .onDevice) }
            let count = try await store.chunkCounts(of: id)
            if count.local == count.total { return SealedSealUI.ItemStatus(state: .onDevice) }
            guard count.local > 0 else { return SealedSealUI.ItemStatus(state: .missing) }
            return SealedSealUI.ItemStatus(state: .partial(localChunks: count.local, totalChunks: count.total))
        }
    }

    public func usage() async throws -> SealedSealUI.StorageUsage {
        let store = try openStore()
        return try await mappingErrors {
            let usage = try await store.usage()
            return SealedSealUI.StorageUsage(vaultBytes: usage.vaultBytes, localBytes: usage.readableLocalBytes)
        }
    }

    // MARK: Trash

    public func moveToTrash(_ id: FileID) async throws {
        try await change { try await $0.moveToTrash(id) }
    }

    public func trash() async throws -> [CatalogEntry] {
        let store = try openStore()
        return try await mappingErrors { try await store.trash() }
    }

    public func restore(_ id: FileID) async throws -> CatalogEntry {
        try await change { store in
            try await Self.checkIsListedInTrash(id, of: store)
            return try await store.restore(id)
        }
    }

    public func deletePermanently(_ id: FileID) async throws {
        try await change { store in
            try await Self.checkIsListedInTrash(id, of: store)
            try await store.deletePermanently(id)
        }
    }

    /// The storage also accepts an item inside a folder in the trash, which `VaultService` does not allow.
    private static func checkIsListedInTrash(_ id: FileID, of store: VaultStore) async throws {
        guard try await store.item(id).trashedAt != nil else { throw VaultError.itemNotFound }
    }

    // MARK: Content

    public func openContent(_ id: FileID) async throws -> any SealedSealUI.ContentReader {
        try await openReader(id)
    }

    private func openReader(_ id: FileID) async throws -> StoredContentReader {
        let store = try openStore()
        // Of this session: after a lock it stays closed.
        let cache = cache
        return try await mappingErrors { StoredContentReader(try await store.openContent(id), cache: cache) }
    }

    // MARK: Helpers

    /// The vault is already open and stays so when this fails; the next unlocking tries it again.
    private func vaultDidOpen() async {
        _ = try? await store?.removeExpiredTrash()
        await connect()
    }

    /// Runs a change of the open vault, which is then sent to iCloud.
    private func change<T: Sendable>(_ body: @Sendable (VaultStore) async throws -> T) async throws -> T {
        let store = try openStore()
        let result = try await mappingErrors { try await body(store) }
        await engine?.vaultChanged()
        return result
    }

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

    /// Like `storedHeader`, with what waits for iCloud and what came from there.
    private func storedHeaders() throws -> StoredHeaders? {
        try storedHeader() == nil ? nil : try VaultStore.storedHeaders(at: root)
    }
}

// MARK: - Headers

extension StoredVaultService {
    /// The newest header that `unlock` opens, with its vault key. The one known to work here is the last, and its error
    /// counts, so a header that was damaged or changed elsewhere never keeps the owner out.
    private func openHeader(
        _ unlock: (VaultHeader) throws -> VaultKey
            // swiftlint:disable:next large_tuple
    ) throws -> (headers: StoredHeaders, header: VaultHeader, vaultKey: VaultKey) {
        guard let headers = try storedHeaders() else { throw VaultError.vaultNotFound }
        var newer = [headers.pending].compactMap(\.self)
        if case .unproven(let received) = headers.received { newer.insert(received, at: 0) }
        for header in newer where header != headers.current {
            if let vaultKey = try? unlock(header) { return (headers, header, vaultKey) }
        }
        return (headers, headers.current, try unlock(headers.current))
    }

    /// Checks the password, which also gives the vault key of exactly this header, and stores the changed header.
    private func changeHeader<T: Sendable>(
        password: String, hasNewRecoveryKey: Bool = false, _ change: (VaultHeader, VaultKey) throws -> (VaultHeader, T)
    ) async throws -> T {
        await beginHeaderChange()
        defer { endHeaderChange() }
        let store = try openStore()
        do {
            guard let headers = try storedHeaders() else { throw VaultError.vaultNotFound }
            if !headers.isSynchronized {
                let vaultKey = try headers.current.unlock(password: password, hasher: hasher)
                let (newHeader, result) = try change(headers.current, vaultKey)
                do {
                    // A lock may come during the `await`: the store then either has the new header, or refuses it as
                    // closed.
                    try await store.replaceHeader(newHeader)
                    return result
                } catch StorageError.headerIsSynchronized {
                    // The first sync began meanwhile.
                }
            }
            return try await changeSynchronizedHeader(
                of: store, password: password, hasNewRecoveryKey: hasNewRecoveryKey, change)
        } catch let error as CancellationError {
            throw error
        } catch {
            throw VaultError(mapping: error)
        }
    }

    /// Stored here, saved in iCloud and only then valid here, so that a failure never leaves the owner without a key.
    private func changeSynchronizedHeader<T: Sendable>(
        of store: VaultStore, password: String, hasNewRecoveryKey: Bool,
        _ change: (VaultHeader, VaultKey) throws -> (VaultHeader, T)
    ) async throws -> T {
        guard let engine else { throw VaultError.noCloudAccount }
        // Without a connection nothing changes, and a change made on another device is known before this one.
        try await engine.synchronizeHeader()
        let (headers, header, vaultKey) = try openHeader { try $0.unlock(password: password, hasher: hasher) }
        switch headers.received {
        case .newerVersion: throw VaultError.newerVersion
        case .unproven(let received) where received != header: throw VaultError.keysChangedElsewhere
        // The new header repairs a damaged one.
        case .unproven, .damaged, nil: break
        }
        try await store.acceptReceivedHeader(header)
        let (newHeader, result) = try change(header, vaultKey)
        try await store.setPendingHeader(newHeader, replacing: header, hasNewRecoveryKey: hasNewRecoveryKey)
        try await engine.sendPendingHeader(newHeader)
        // Whatever else fails now, the new keys may be valid, so the user must get them.
        if let after = try? storedHeaders(), after.isChangeRefused, after.current != newHeader {
            throw VaultError.keysChangedElsewhere
        }
        return result
    }
}
