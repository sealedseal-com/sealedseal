import Foundation
import SealedSealCore
import SealedSealUI
import Synchronization

/// iCloud for tests and previews: it only answers what was set.
extension InMemoryVaultService {
    /// A new vault does not synchronize. States that need iCloud can be set also then.
    public func setSynchronized(_ isSynchronized: Bool) { isInCloud = isSynchronized }

    public func isSynchronized() throws -> Bool {
        try checkUnlocked()
        return isInCloud
    }

    public func cloudVault() throws -> CloudVaultState {
        try failIfAsked(.cloud)
        return cloudState
    }

    public func joinVault(password: String) throws {
        try checkCanJoin()
        guard password == cloudKeys.password else { throw VaultError.wrongPassword }
        finishJoining(password: password)
    }

    public func joinVault(recoveryKey: RecoveryKeyCode, newPassword: String) throws {
        try checkCanJoin()
        guard recoveryKey == cloudKeys.recoveryKey else { throw VaultError.wrongRecoveryKey }
        finishJoining(password: newPassword)
    }

    public func startSync() throws {
        try checkUnlocked()
        try failIfAsked(.cloud)
        guard cloudState != .noAccount else { throw VaultError.noCloudAccount }
        startSyncing()
    }

    /// Files with content on this device then wait for the upload, or are only here.
    public func resolveRemovedVault(uploadAgain: Bool) throws {
        try checkUnlocked()
        try failIfAsked(.cloud)
        guard syncing.withLock({ $0.state.pause }) == .removedFromCloud else { return }
        guard uploadAgain else {
            isInCloud = false
            return setSyncState(SyncState())
        }
        for (id, state) in states where state == .onlyOnThisDevice { states[id] = .waitingForUpload }
        endPause()
    }

    public func useCurrentAccount() throws {
        try checkUnlocked()
        try failIfAsked(.cloud)
        guard syncing.withLock({ $0.state.pause }) == .otherAccount else { return }
        guard cloudState != .found else { throw VaultError.cloudVaultExists }
        endPause()
    }

    public func setShownItems(_ ids: Set<FileID>) { shownItems = ids }

    public func isUploadHandedOver() -> Bool { syncing.withLock { $0.state.isHandedOver } }

    public func itemsWithMissingContent() throws -> [CatalogEntry] {
        try checkUnlocked()
        return entries.values.filter { states[$0.id] == .missing && !isInTrash($0.id) }.sorted { $0.name < $1.name }
    }

    public func incompleteFileCount() throws -> Int {
        try checkUnlocked()
        return entries.keys.count { id in
            guard !isInTrash(id) else { return false }
            return switch states[id] {
            case .notUploadedYet, .uploadingElsewhere, .downloading, .partial, .inCloudOnly: true
            default: false
            }
        }
    }

    private func endPause() {
        var state = syncing.withLock { $0.state }
        state.pause = nil
        setSyncState(state)
    }

    public func syncNow() throws {
        try checkUnlocked()
        syncCount += 1
    }

    public func largeFilesWaitForWiFi() async -> Bool? { isWaitingForWiFi }

    public func setLargeFilesWaitForWiFi(_ wait: Bool) async { isWaitingForWiFi = wait }

    public func uploadOverCellular(_ ids: [FileID]) async throws {
        try checkUnlocked()
        for id in ids where states[id] == .waitingForWiFi { states[id] = .uploading(percent: 0) }
    }

    public func keepsEverythingOnDevice() -> Bool { isKeepingEverything }

    public func setKeepsEverythingOnDevice(_ keeps: Bool) throws {
        try checkUnlocked()
        try failIfAsked(.cloud)
        isKeepingEverything = keeps
    }

    public nonisolated var syncStates: AsyncStream<SyncState> {
        let (stream, continuation) = AsyncStream<SyncState>.makeStream(bufferingPolicy: .bufferingNewest(1))
        syncing.withLock {
            continuation.yield($0.state)
            $0.watchers.append(continuation)
        }
        return stream
    }

    private func checkCanJoin() throws {
        try failIfAsked(.cloud)
        guard password == nil else { throw VaultError.vaultAlreadyExists }
        switch cloudState {
        case .none: throw VaultError.cloudVaultNotFound
        case .unknown: throw VaultError.cloudUnavailable
        case .noAccount: throw VaultError.noCloudAccount
        case .found: break
        }
    }

    private func finishJoining(password: String) {
        self.password = password
        recoveryKey = cloudKeys.recoveryKey
        isUnlocked = true
        startSyncing()
    }

    private func startSyncing() {
        isInCloud = true
        var state = syncing.withLock { $0.state }
        (state.phase, state.checkedAt) = (.idle, Date())
        setSyncState(state)
    }
}
