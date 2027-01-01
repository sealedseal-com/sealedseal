import CoreGraphics
import Foundation
import SealedSealCore
import SealedSealInMemoryVault
import SealedSealUI

/// The in-memory vault that lets a test act right before each import, so that no test depends on timing.
/// It can also pretend a top level with many files, which would take long to add.
actor HookedVault: VaultService {
    private let vault: InMemoryVaultService
    private var importCount = 0
    private var beforeImport: (@Sendable (_ number: Int) async -> Void)?
    private var duringImport: (@Sendable (Int, @escaping @Sendable (ImportStep) -> Void) async -> Void)?

    private var onSource: (@Sendable (URL) -> Void)?
    private var duringExport: (@Sendable (FileID, URL, @escaping @Sendable (ExportStep) -> Void) async throws -> Void)?
    private var duringUsage: (@Sendable () async -> Void)?
    private var beforeDeletion: (@Sendable ([FileID]) async throws -> Void)?

    private var madeUpItems: [CatalogEntry]?
    private var madeUpThumbnail: Data?
    private(set) var thumbnailCount = 0

    init(_ vault: InMemoryVaultService) {
        self.vault = vault
    }

    func setBeforeImport(_ action: @escaping @Sendable (_ number: Int) async -> Void) {
        beforeImport = action
    }

    /// Gets the file of each import.
    func setOnSource(_ action: @escaping @Sendable (URL) -> Void) { onSource = action }

    /// The next import has the number 1 again.
    func restartCounting() { importCount = 0 }

    /// Called when the answer is known and before it is returned.
    func setDuringUsage(_ action: @escaping @Sendable () async -> Void) { duringUsage = action }

    /// The action runs right before each deletion of several items and can fail instead of it.
    func setBeforeDeletion(_ action: @escaping @Sendable ([FileID]) async throws -> Void) { beforeDeletion = action }

    /// Every item has the same thumbnail.
    func setMadeUpItems(_ items: [CatalogEntry], thumbnail: Data) {
        madeUpItems = items
        madeUpThumbnail = thumbnail
    }

    /// The action can report made-up progress of the import.
    func setDuringImport(
        _ action: @escaping @Sendable (_ number: Int, _ report: @escaping @Sendable (ImportStep) -> Void) async -> Void
    ) {
        duringImport = action
    }

    /// The action runs right before each export and can fail instead of it.
    func setDuringExport(
        _ action: @escaping @Sendable (FileID, URL, @escaping @Sendable (ExportStep) -> Void) async throws -> Void
    ) {
        duringExport = action
    }

    func importFile(
        at source: URL, named name: String?, into parent: FileID?, progress: @escaping @Sendable (ImportStep) -> Void
    ) async throws -> CatalogEntry {
        importCount += 1
        onSource?(source)
        await beforeImport?(importCount)
        await duringImport?(importCount, progress)
        return try await vault.importFile(at: source, named: name, into: parent, progress: progress)
    }

    func vaultExists() async throws -> Bool { try await vault.vaultExists() }
    func createVault(password: String) async throws -> RecoveryKeyCode {
        try await vault.createVault(password: password)
    }
    func unlock(password: String) async throws { try await vault.unlock(password: password) }
    func unlock(recoveryKey: RecoveryKeyCode, newPassword: String) async throws {
        try await vault.unlock(recoveryKey: recoveryKey, newPassword: newPassword)
    }
    func changePassword(from current: String, to new: String) async throws {
        try await vault.changePassword(from: current, to: new)
    }
    func replaceRecoveryKey(password: String) async throws -> RecoveryKeyCode {
        try await vault.replaceRecoveryKey(password: password)
    }
    func cloudVault() async throws -> CloudVaultState { try await vault.cloudVault() }
    func joinVault(password: String) async throws { try await vault.joinVault(password: password) }
    func joinVault(recoveryKey: RecoveryKeyCode, newPassword: String) async throws {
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
    func lock() async { await vault.lock() }
    func item(_ id: FileID) async throws -> CatalogEntry { try await vault.item(id) }
    func children(of folder: FileID?) async throws -> [CatalogEntry] {
        if folder == nil, let madeUpItems { return madeUpItems }
        return try await vault.children(of: folder)
    }
    func path(to id: FileID) async throws -> [CatalogEntry] { try await vault.path(to: id) }
    func status(of id: FileID) async throws -> ItemStatus { try await vault.status(of: id) }
    func isSynchronized() async throws -> Bool { try await vault.isSynchronized() }
    func setMode(_ mode: StorageMode, of id: FileID) async throws { try await vault.setMode(mode, of: id) }
    func removeFromDevice(_ id: FileID) async throws -> Int { try await vault.removeFromDevice(id) }
    func usage() async throws -> StorageUsage {
        let answer = try await vault.usage()
        await duringUsage?()
        return answer
    }
    func setThumbnail(_ frame: CGImage, of id: FileID) async throws { try await vault.setThumbnail(frame, of: id) }
    func foldersWithPicture(among ids: [FileID]) async throws -> Set<FileID> {
        try await vault.foldersWithPicture(among: ids)
    }
    func setPicture(_ image: CGImage?, ofFolder id: FileID) async throws {
        try await vault.setPicture(image, ofFolder: id)
    }

    func thumbnail(of id: FileID) async throws -> Data? {
        thumbnailCount += 1
        if let madeUpThumbnail { return madeUpThumbnail }
        return try await vault.thumbnail(of: id)
    }
    func createFolder(named name: String, in parent: FileID?) async throws -> CatalogEntry {
        try await vault.createFolder(named: name, in: parent)
    }
    func rename(_ id: FileID, to name: String) async throws -> CatalogEntry { try await vault.rename(id, to: name) }
    func move(_ id: FileID, into parent: FileID?) async throws -> CatalogEntry {
        try await vault.move(id, into: parent)
    }
    func takeOverSharedFiles() async throws -> [SharedFileProblem] { try await vault.takeOverSharedFiles() }
    func export(
        _ id: FileID, to target: URL, progress: @escaping @Sendable (ExportStep) -> Void
    ) async throws {
        try await duringExport?(id, target, progress)
        try await vault.export(id, to: target, progress: progress)
    }
    func moveToTrash(_ id: FileID) async throws { try await vault.moveToTrash(id) }
    func trash() async throws -> [CatalogEntry] { try await vault.trash() }
    func restore(_ id: FileID) async throws -> CatalogEntry { try await vault.restore(id) }
    func deletePermanently(_ id: FileID) async throws { try await vault.deletePermanently(id) }
    func trashContents() async throws -> TrashContents { try await vault.trashContents() }
    func deletePermanently(_ ids: [FileID], of contents: TrashContents) async throws {
        try await beforeDeletion?(ids)
        try await vault.deletePermanently(ids, of: contents)
    }
    func openContent(_ id: FileID) async throws -> any ContentReader { try await vault.openContent(id) }
}
