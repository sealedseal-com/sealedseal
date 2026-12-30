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

    public func syncNow() throws {
        try checkUnlocked()
        syncCount += 1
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
        state.phase = .idle
        setSyncState(state)
    }
}
