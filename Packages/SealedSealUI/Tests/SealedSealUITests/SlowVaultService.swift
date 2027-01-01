import CoreGraphics
import Foundation
import SealedSealCore
import SealedSealInMemoryVault
import SealedSealUI
import Synchronization

/// Creating, unlocking and changing keys wait for `finish()`, so that a test can lock in the meantime. Locking waits only after
/// `holdLocks()`.
actor SlowVaultService: VaultService {
    final class Counter: Sendable {
        private let count = Atomic(0)
        var value: Int { count.load(ordering: .acquiring) }
        func increment() { count.add(1, ordering: .acquiringAndReleasing) }
    }

    let vault: InMemoryVaultService
    nonisolated let finishedLocks = Counter()
    private var isStarted = false
    var hasStarted: Bool { isStarted }
    private var isFinished = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var finishWaiters: [CheckedContinuation<Void, Never>] = []
    private var isHoldingLocks = false
    private var lockWaiters: [CheckedContinuation<Void, Never>] = []

    init(_ vault: InMemoryVaultService) { self.vault = vault }

    func waitUntilStarted() async {
        if !isStarted { await withCheckedContinuation { startWaiters.append($0) } }
    }

    /// The next operation waits again.
    func reset() {
        isStarted = false
        isFinished = false
    }

    func finish() {
        isFinished = true
        finishWaiters.forEach { $0.resume() }
        finishWaiters = []
    }

    func holdLocks() { isHoldingLocks = true }

    func releaseLocks() {
        isHoldingLocks = false
        lockWaiters.forEach { $0.resume() }
        lockWaiters = []
    }

    private func pause() async {
        isStarted = true
        startWaiters.forEach { $0.resume() }
        startWaiters = []
        if !isFinished { await withCheckedContinuation { finishWaiters.append($0) } }
    }

    func vaultExists() async throws -> Bool { try await vault.vaultExists() }
    func createVault(password: String) async throws -> RecoveryKeyCode {
        await pause()
        return try await vault.createVault(password: password)
    }
    func unlock(password: String) async throws {
        await pause()
        try await vault.unlock(password: password)
    }
    func unlock(recoveryKey: RecoveryKeyCode, newPassword: String) async throws {
        await pause()
        try await vault.unlock(recoveryKey: recoveryKey, newPassword: newPassword)
    }
    func changePassword(from current: String, to new: String) async throws {
        await pause()
        try await vault.changePassword(from: current, to: new)
    }
    func replaceRecoveryKey(password: String) async throws -> RecoveryKeyCode {
        // The change is stored before the pause, so a lock during it comes too late.
        let key = try await vault.replaceRecoveryKey(password: password)
        await pause()
        return key
    }
    func cloudVault() async throws -> CloudVaultState { try await vault.cloudVault() }
    func joinVault(password: String) async throws {
        await pause()
        try await vault.joinVault(password: password)
    }
    func joinVault(recoveryKey: RecoveryKeyCode, newPassword: String) async throws {
        await pause()
        try await vault.joinVault(recoveryKey: recoveryKey, newPassword: newPassword)
    }
    func startSync() async throws { try await vault.startSync() }
    func resolveRemovedVault(uploadAgain: Bool) async throws {
        try await vault.resolveRemovedVault(uploadAgain: uploadAgain)
    }
    func useCurrentAccount() async throws { try await vault.useCurrentAccount() }
    func itemsWithMissingContent() async throws -> [CatalogEntry] { try await vault.itemsWithMissingContent() }
    func incompleteFileCount() async throws -> Int { try await vault.incompleteFileCount() }
    func syncNow() async throws { try await vault.syncNow() }
    func keepsEverythingOnDevice() async -> Bool { await vault.keepsEverythingOnDevice() }
    func setKeepsEverythingOnDevice(_ keeps: Bool) async throws { try await vault.setKeepsEverythingOnDevice(keeps) }
    nonisolated var syncStates: AsyncStream<SyncState> { vault.syncStates }
    func needsNewRecoveryKey() async throws -> Bool { try await vault.needsNewRecoveryKey() }
    func confirmRecoveryKey() async throws { try await vault.confirmRecoveryKey() }
    func biometricStatus() async throws -> BiometricStatus { try await vault.biometricStatus() }
    func turnOnBiometrics(password: String) async throws { try await vault.turnOnBiometrics(password: password) }
    func turnOffBiometrics() async throws { try await vault.turnOffBiometrics() }
    func unlockWithBiometrics(reason: String) async throws { try await vault.unlockWithBiometrics(reason: reason) }
    func lock() async {
        if isHoldingLocks { await withCheckedContinuation { lockWaiters.append($0) } }
        await vault.lock()
        finishedLocks.increment()
    }

    // The tests of locking need nothing more.
    func item(_ id: FileID) throws -> CatalogEntry { throw VaultError.locked }
    func children(of folder: FileID?) throws -> [CatalogEntry] { throw VaultError.locked }
    func path(to id: FileID) throws -> [CatalogEntry] { throw VaultError.locked }
    func status(of id: FileID) throws -> ItemStatus { throw VaultError.locked }
    func isSynchronized() throws -> Bool { throw VaultError.locked }
    func setMode(_ mode: StorageMode, of id: FileID) throws { throw VaultError.locked }
    func removeFromDevice(_ id: FileID) throws -> Int { throw VaultError.locked }
    func usage() throws -> StorageUsage { throw VaultError.locked }
    func thumbnail(of id: FileID) throws -> Data? { throw VaultError.locked }
    func foldersWithPicture(among ids: [FileID]) throws -> Set<FileID> { throw VaultError.locked }
    func setThumbnail(_ frame: CGImage, of id: FileID) throws { throw VaultError.locked }
    func setPicture(_ image: CGImage?, ofFolder id: FileID) throws { throw VaultError.locked }
    func createFolder(named name: String, in parent: FileID?) throws -> CatalogEntry { throw VaultError.locked }
    func rename(_ id: FileID, to name: String) throws -> CatalogEntry { throw VaultError.locked }
    func move(_ id: FileID, into parent: FileID?) throws -> CatalogEntry { throw VaultError.locked }
    func importFile(
        at source: URL, named name: String?, into parent: FileID?, progress: @escaping @Sendable (ImportStep) -> Void
    ) throws -> CatalogEntry { throw VaultError.locked }
    func takeOverSharedFiles() throws -> [SharedFileProblem] { throw VaultError.locked }
    func export(_ id: FileID, to target: URL, progress: @escaping @Sendable (ExportStep) -> Void) throws {
        throw VaultError.locked
    }
    func moveToTrash(_ id: FileID) throws { throw VaultError.locked }
    func trash() throws -> [CatalogEntry] { throw VaultError.locked }
    func restore(_ id: FileID) throws -> CatalogEntry { throw VaultError.locked }
    func deletePermanently(_ id: FileID) throws { throw VaultError.locked }
    func trashContents() throws -> TrashContents { throw VaultError.locked }
    func deletePermanently(_ ids: [FileID], of contents: TrashContents) throws { throw VaultError.locked }
    func openContent(_ id: FileID) throws -> any ContentReader { throw VaultError.locked }
}
