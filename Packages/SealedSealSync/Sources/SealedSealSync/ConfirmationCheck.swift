import SealedSealCore
import SealedSealStorage

/// Asks iCloud what it really has of files whose confirmations may not hold, without loading any content. Follows a
/// cycle; gives way to what follows the next one after each request and goes on there.
extension SyncEngine {
    /// Returns `false` when it has to go on after the next cycle.
    func checkConfirmations(ifSuspensionsAre suspensions: Int) async throws -> Bool {
        // Only the open vault knows which entry belongs to which file.
        guard let vault else { return true }
        var (needsSending, isComplete, hasAsked) = (false, true, false)
        defer { if needsSending || (!isComplete && !needsRest), !Task.isCancelled { startCycle() } }
        do {
            var rest = try await vault.contentsToCheck()[...]
            let hasItems = !rest.isEmpty
            while !rest.isEmpty {
                try Task.checkCancellation()
                // At least one each time, or a long import would put it off for ever.
                if hasAsked, needsRest { return false }
                hasAsked = true
                let batch = nextBatch(of: &rest)
                touched = []
                let results = try await ask(about: batch)
                // What a cycle sent or received meanwhile makes the answer old. Those files are asked about again.
                let isNeeded = try await withCatalog {
                    let current = results.filter { !touched.contains($0.item.recordName) }
                    if current.count < results.count { isComplete = false }
                    return try await store.finishCheck(current, ifSuspensionsAre: suspensions)
                }
                if isNeeded { needsSending = true }
                // Each batch, because the user may be waiting to release a file.
                try await vault.applyChecks()
            }
            guard isComplete else { return false }
            try await store.finishAllChecks(ifSuspensionsAre: suspensions)
            if hasItems { startDownloads() }
        } catch StorageError.closed {
            // Locked meanwhile. What is left is found again after the unlock.
            return true
        }
        return true
    }

    /// Whole files with about as many chunks as fit in one request, at least one file.
    private func nextBatch(of items: inout ArraySlice<CheckItem>) -> [CheckItem] {
        var batch: [CheckItem] = []
        var chunkCount = 0
        while let item = items.first {
            guard batch.isEmpty || chunkCount + item.chunkCount <= batchLimit(in: .chunks) else { break }
            chunkCount += item.chunkCount
            batch.append(items.removeFirst())
        }
        return batch
    }

    private func ask(about items: [CheckItem]) async throws -> [CheckResult] {
        let chunks = items.flatMap { item in (0..<item.chunkCount).map { Self.chunkName($0, of: item.id) } }
        // Both in an order that does not tell the server which entry belongs to which chunks.
        let foundChunks = try await existing(chunks.shuffled(), in: .chunks)
        let foundEntries = try await existing(items.map(\.recordName).shuffled(), in: .catalog)
        try await checkAnswerCounts()
        return items.map { item in
            let missing = (0..<item.chunkCount).filter { !foundChunks.contains(Self.chunkName($0, of: item.id)) }
            return CheckResult(
                item: item, missingChunks: Set(missing), hasEntry: foundEntries.contains(item.recordName))
        }
    }

    /// To be called after an answer about what iCloud has. The account or a zone may have changed since the cycle checked
    /// them, and then the answer says nothing about this vault. The next cycle finds out what happened.
    func checkAnswerCounts() async throws {
        try await checkAccountCounts()
        let cloud = cloud
        guard try await request({ try await cloud.zoneIDs() }) == store.zoneIDs() else {
            if !Task.isCancelled { startCycle() }
            throw CancellationError()
        }
    }

    /// To be called before something counts as saved or deleted. What another account took waits to be sent again. After a
    /// loss of a zone that happens anyway.
    func checkAccountCounts() async throws {
        let cloud = cloud
        guard try await request({ try await cloud.accountID() }) == store.account() else {
            if !Task.isCancelled { startCycle() }
            throw CancellationError()
        }
    }

    func existing(_ names: [String], in zone: CloudZone) async throws -> Set<String> {
        let cloud = cloud
        var found: Set<String> = []
        var rest = names[...]
        while !rest.isEmpty {
            let batch = Array(rest.prefix(batchLimit(in: zone)))
            do {
                found.formUnion(try await request { try await cloud.existing(batch, in: zone) })
                rest = rest.dropFirst(batch.count)
            } catch CloudError.tooLarge where batch.count > 1 {
                batchLimits[zone] = batch.count / 2
            }
        }
        return found
    }

    static func chunkName(_ index: Int, of id: FileID) -> String { "\(id.hex)-\(index)" }
}

// MARK: - Decisions of the user

extension SyncEngine {
    /// After `SyncState.Pause.removedFromCloud`: makes the missing zones again and sends there what this device has. Does
    /// nothing in another state. Asks once, so that the user learns about an error.
    public func uploadAgain() async throws {
        guard publisher.stop == .removedFromCloud else { return }
        guard try await cloud.accountID() == store.account() else { throw CloudError.notSignedIn }
        let missing = Set(CloudZone.allCases).subtracting(try await cloud.zoneIDs().keys)
        if !missing.isEmpty { try await cloud.createZones(missing) }
        // The removal may have made room.
        triesFullStorage = true
        // It finds the new identifiers, as on every other device.
        startCycle()
    }

    /// After `SyncState.Pause.otherAccount`: the vault leaves its account for the one signed in now and is uploaded there.
    /// Does nothing in another state. Returns `false` and changes nothing when that account already has a vault.
    public func useCurrentAccount() async throws -> Bool {
        guard publisher.stop == .otherAccount else { return true }
        let account = try await cloud.accountID()
        if try await account != store.account() {
            if try await CloudVault.exists(in: cloud) { return false }
            await stop()
            try await store.leaveCloud(for: account)
            forgetRecordNames()
            // Both were true only in the account that was left.
            isSubscribed = false
            setStorageFull(false)
        }
        startCycle()
        return true
    }

    /// After `SyncState.Pause.removedFromCloud`: the vault stays only on this device and this engine does nothing more.
    /// Returns `false` and changes nothing in another state.
    public func leaveCloud() async throws -> Bool {
        guard publisher.stop == .removedFromCloud, !hasLeft else { return false }
        // First, because a cycle started meanwhile would bind the vault to the account again.
        hasLeft = true
        await stop()
        do { try await store.leaveCloud(for: nil) } catch {
            hasLeft = false
            throw error
        }
        return true
    }
}
