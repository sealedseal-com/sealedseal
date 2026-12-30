import SealedSealCore
import SealedSealStorage
import SealedSealSync
import SealedSealUI

/// Changes of the password and of the recovery key.
extension StoredVaultService {
    /// The newest header that `unlock` opens, with its vault key. The one known to work here is the last, and its error
    /// counts, so a header that was damaged or changed elsewhere never keeps the owner out.
    func openHeader(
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
    func changeHeader<T: Sendable>(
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
