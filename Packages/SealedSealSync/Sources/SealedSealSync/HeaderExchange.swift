import SealedSealCore
import SealedSealStorage

/// Changes of the password and of the recovery key. The decisions are in `SyncStore.takeCloudHeader`; here are the
/// requests. A lost response needs no special care: the next check finds in iCloud what was sent, or something else.
extension SyncEngine {
    /// Another device may win a few times in a row, but not forever.
    private static let attempts = 5

    /// The part of a cycle. Works also while the vault is locked. Without `saves` it only finds out what iCloud has.
    func exchangeHeaderIfNeeded(saves: Bool) async throws {
        guard try await store.needsHeaderCheck() else { return }
        do {
            var refusals = 0
            try await exchangeHeader(saves: saves, repeats: true, refusals: &refusals)
        } catch let error as CloudError where !error.stopsSync {
            // The entries do not have to wait for it.
            publisher.update { $0.failure = .cloud(code: error.code) }
        }
    }

    /// For the user who waits for a change of the password or of the recovery key, so every request is sent once.
    ///
    /// Afterwards this device knows which header iCloud has, and an earlier change made here is resolved.
    public func synchronizeHeader() async throws {
        var refusals = 0
        try await synchronizeHeader(refusals: &refusals)
    }

    private func synchronizeHeader(refusals: inout Int) async throws {
        do {
            try await checkVaultIsInCloud()
            try await exchangeHeader(saves: true, repeats: false, refusals: &refusals)
        } catch StorageError.wrongVaultKey {
            await report(StorageError.wrongVaultKey)
            throw CloudError.notFound
        } catch {
            await publishNotice()
            throw error
        }
        await publishNotice()
    }

    /// Nothing may be sent to another account, or to a zone that waits for a decision of the user.
    private func checkVaultIsInCloud() async throws {
        guard try await cloud.accountID() == store.account() else { throw CloudError.notSignedIn }
        let found = try await cloud.zoneIDs()[.catalog]
        let known = try await store.zoneIDs()[.catalog]
        guard let found, known == nil || known == found else { throw CloudError.zoneMissing }
    }

    /// Sends a header stored by `VaultStore.setPendingHeader`.
    ///
    /// Throws when it is certain that iCloud does not have it; the change is then taken back. After any other failure it
    /// may be there, so the next cycles find out and `StoredHeaders.notice` is `.unconfirmed` until then.
    public func sendPendingHeader(_ header: VaultHeader) async throws {
        var refusals = 0
        do { try await synchronizeHeader(refusals: &refusals) } catch {
            // If it cannot be taken back, it stays unconfirmed.
            guard (try? await store.cancelPendingHeader(header, refusedSends: refusals)) == true else { return }
            await publishNotice()
            throw error
        }
    }

    /// Adds to `refusals` each save that certainly did not happen.
    private func exchangeHeader(saves: Bool, repeats: Bool, refusals: inout Int) async throws {
        let cloud = cloud
        for _ in 0..<Self.attempts {
            let seen = try await store.headers()
            let record = try await ask(repeats) { try await cloud.record(SyncStore.headerName, in: .catalog) }
            switch try await store.takeCloudHeader(record?.sealed, seen: seen) {
            case .done: return
            case .askAgain: continue
            case .send(let header):
                guard saves else { return }
                let new = CloudRecord(
                    name: SyncStore.headerName, sealed: header, systemFields: record?.systemFields)
                do {
                    try await ask(repeats) {
                        let results = try await cloud.save([new], in: .catalog, policy: .ifServerRecordUnchanged)
                        guard let result = results[new.name] else { throw CloudError.refusedWithBatch }
                        _ = try result.get()
                    }
                } catch let error as CloudError where error.isRefusal {
                    refusals += 1
                    // Of another version than the one just read.
                    if error.isAboutVersion { continue }
                    throw error
                }
                isProbing = false
                // For the user the account was compared just before.
                if repeats { try await checkAccountCounts() }
                if try await store.takeCloudHeader(header, seen: seen) == .done { return }
            }
        }
        throw CloudError.throttled(after: nil)
    }

    private func ask<Value: Sendable>(
        _ repeats: Bool, _ operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        repeats ? try await request(operation) : try await operation()
    }

    func publishNotice() async {
        guard let headers = try? await store.headers() else { return }
        publisher.update { $0.keyNotice = headers.notice }
    }
}

extension CloudError {
    /// Nothing was saved. After any other error it may have been.
    fileprivate var isRefusal: Bool {
        switch self {
        case .storageFull, .tooLarge, .notSignedIn, .accountUnavailable, .zoneMissing, .zoneDeletedByUser: true
        default: isAboutVersion
        }
    }

    fileprivate var isAboutVersion: Bool {
        switch self {
        case .conflict, .notFound: true
        default: false
        }
    }
}
