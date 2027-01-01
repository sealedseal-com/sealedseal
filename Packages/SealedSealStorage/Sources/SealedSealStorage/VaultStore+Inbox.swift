import Foundation
import SQLite3
import SealedSealCore

/// What the changes from other devices did to the catalog.
public struct CatalogChanges: Sendable, Equatable {
    public internal(set) var changed: Set<FileID> = []
    public internal(set) var added: Set<FileID> = []
    public internal(set) var deleted: Set<FileID> = []

    public var isEmpty: Bool { changed.isEmpty && added.isEmpty && deleted.isEmpty }

    mutating func recordUpdate(of id: FileID, isNew: Bool) {
        if isNew {
            added.insert(id)
        } else if !added.contains(id) {
            changed.insert(id)
        }
    }

    fileprivate mutating func recordDeletion(of id: FileID) {
        added.remove(id)
        changed.remove(id)
        deleted.insert(id)
    }
}

/// What a batch changes in memory once it is committed.
private struct InboxState {
    var index: CatalogIndex
    var unreadableRecords: Set<String>
    var changes: CatalogChanges
    /// The permanent deletions made here that were not sent, read when first needed.
    var deletions: [FileID: WaitingDeletion]?
    /// Items whose files on this device are to be removed.
    var deletedFiles: [FileID] = []
}

/// A waiting record together with what this device has under the same name.
private struct ReceivedRecord {
    let name: String
    let sealed: Data
    /// `nil` when the zone of the record was lost since.
    let systemFields: Data?
    let content: Int64
    let localSealed: Data?
    let baseSealed: Data?
    /// What `content` was before, or what waits to be sent.
    let localContent: SQLValue
    let waitingOperation: OutboxOperation?
}

private struct Resolution {
    let entry: CatalogEntry
    let sealed: Data
    let needsSending: Bool
}

extension VaultStore {
    private static let inboxBatchSize = 500

    /// Merges the entries received from iCloud into the catalog and queues what the merge changed.
    ///
    /// A record that cannot be opened stays in the inbox. The entry on this device then stays as it is and is not sent
    /// over that record. A newer version of the app, or a newer record, resolves it. The same goes for a record that the
    /// database refuses; the others are applied.
    ///
    /// Works in batches, each in one transaction. After an error the finished ones stay applied, and the next successful
    /// call reports also their changes.
    public func applyInbox() throws -> CatalogChanges {
        let changes = try renewingUse { try mergeInbox() }
        // An item may have left a folder that kept it.
        if !changes.isEmpty { applyCacheLimit() }
        return changes
    }

    private func mergeInbox() throws -> CatalogChanges {
        let database = try openDatabase()
        let cipher = CatalogCipher(vaultKey: try vaultKey())
        var last: Int64 = 0
        while true {
            let rows = try database.rows(
                "SELECT rowid, record_name FROM inbox WHERE rowid > ? ORDER BY rowid LIMIT ?",
                [.int(last), .int(Int64(Self.inboxBatchSize))])
            var names: [String] = []
            for row in rows {
                guard case .int(let id) = row[0], case .text(let name) = row[1] else { continue }
                last = id
                names.append(name)
            }
            try merge(names[...], in: database, cipher: cipher)
            guard rows.count == Self.inboxBatchSize else { break }
        }
        if index.hidesOrphans, try Self.joiningState(in: database) == .fetched {
            try database.transaction { try Self.finishJoining(in: database) }
            index.hidesOrphans = false
            try waitForFolders(in: database)
            for id in index.orphans.subtracting(index.waitingForFolder) {
                unreportedChanges.recordUpdate(of: id, isNew: true)
            }
        } else {
            try waitForFolders(in: database)
        }
        // Not only after a reported change: a record may say just that the content is complete in iCloud now. What a failed
        // call has applied is covered by the next one, which finds the rest of the inbox.
        if last > 0 { refreshDownloads() }
        defer { unreportedChanges = CatalogChanges() }
        return unreportedChanges
    }

    /// In one transaction. When the database refuses a record, the batch is halved until only that one is left out.
    private func merge(_ names: ArraySlice<String>, in database: Database, cipher: CatalogCipher) throws {
        guard let first = names.first else { return }
        var state = InboxState(index: index, unreadableRecords: unreadableRecords, changes: unreportedChanges)
        do {
            try database.transaction {
                for name in names { try apply(name, to: &state, in: database, cipher: cipher) }
            }
        } catch  where Self.concernsOneRecord(error) {
            guard names.count > 1 else {
                unreadableRecords.insert(first)
                return
            }
            let middle = names.startIndex + names.count / 2
            try merge(names[..<middle], in: database, cipher: cipher)
            return try merge(names[middle...], in: database, cipher: cipher)
        }
        // What cannot be removed now is removed when the vault is opened again.
        for id in state.deletedFiles { try? chunks.remove(id) }
        (index, unreadableRecords, unreportedChanges) = (state.index, state.unreadableRecords, state.changes)
    }

    /// Otherwise the whole storage is in trouble, such as a full disk, and the next call tries everything again.
    private static func concernsOneRecord(_ error: any Error) -> Bool {
        switch error {
        case StorageError.database(let code): [SQLITE_CONSTRAINT, SQLITE_MISMATCH, SQLITE_TOOBIG].contains(code & 0xff)
        case is StorageError: false
        default: error is CoreError
        }
    }

    private func apply(
        _ name: String, to state: inout InboxState, in database: Database, cipher: CatalogCipher
    ) throws {
        guard let record = try receivedRecord(name, in: database) else { return }
        guard let remote = try? cipher.open(record.sealed, recordName: name) else {
            state.unreadableRecords.insert(name)
            return
        }
        if record.waitingOperation == .delete {
            return try applyToDeletion(record, remote: remote, state: &state, in: database, cipher: cipher)
        }
        let isQueued = record.waitingOperation == .save
        var local: CatalogEntry?
        do {
            local = try record.localSealed.map { try cipher.open($0, recordName: name) }
        } catch CoreError.unsupportedVersion where isQueued {
            // An unsent change made by a newer version of the app, which only that version can merge.
            return
        } catch {
            // The received version replaces a damaged one.
        }
        // An entry never changes its identifier and no two records share one.
        guard local.map({ $0.id == remote.id }) ?? true,
            state.index[remote.id].map({ $0.recordName == name }) ?? true
        else {
            state.unreadableRecords.insert(name)
            return
        }

        let sent = try sentVersions(of: name, in: database, cipher: cipher)
        let resolution = try resolve(record, local: local, remote: remote, sent: sent, cipher: cipher)
        let (entry, sealed) = (resolution.entry, resolution.sealed)
        var needsSending = resolution.needsSending
        // An echo of the first save must not cancel the message that the content is complete.
        if isQueued, !needsSending, record.content == 0, entry.deletedAt == nil {
            needsSending = try isUploadComplete(of: entry.id, in: database)
        }

        // Neither the message that the content of a deleted file was removed.
        let isRemoved = isQueued && entry.deletedAt != nil && record.localContent == .int(2) && record.content != 2
        if isRemoved { needsSending = true }

        try store(sealed, for: record, content: isRemoved ? 2 : record.content, in: database)
        try doubtConfirmation(of: entry, content: record.content, in: database)
        if needsSending, !isQueued || sealed != record.localSealed {
            try enqueue(.entry, key: name, .save, in: database)
        } else if !needsSending, isQueued {
            try database.run("DELETE FROM outbox WHERE kind = 'entry' AND key = ?", [.text(name)])
        }
        try database.run("DELETE FROM inbox WHERE record_name = ?", [.text(name)])
        try database.run("DELETE FROM sent WHERE record_name = ?", [.text(name)])

        state.unreadableRecords.remove(name)
        let known = state.index[entry.id]
        if entry.deletedAt != nil {
            if try Self.finishDeletion(entry, isOwn: false, in: database) { state.deletedFiles.append(entry.id) }
            guard known != nil else { return state.index.recordDeletion(of: entry.id) }
            state.index.remove(entry.id)
            state.changes.recordDeletion(of: entry.id)
        } else if known == nil || sealed != record.localSealed {
            let wasInTrash = known != nil && state.index.isInTrash(entry.id)
            state.index.upsert(StoredEntry(recordName: name, entry: entry))
            state.changes.recordUpdate(of: entry.id, isNew: known == nil)
            if entry.kind == .folder, !wasInTrash, state.index.isInTrash(entry.id) {
                try moveUnsentItems(outOf: entry.id, state: &state, in: database, cipher: cipher)
            }
        }
    }

    /// Another device found out that iCloud does not have the whole content, so the confirmation here may not hold.
    private func doubtConfirmation(of entry: CatalogEntry, content: Int64, in database: Database) throws {
        guard content == 0, entry.kind != .folder else { return }
        try database.run(
            "UPDATE contents SET checked = 0 WHERE file_id = ? AND uploaded = 1", [.text(entry.id.hex)])
    }

    /// A record of an item deleted here before iCloud learned about it. The deletion stays, unless the item was restored
    /// there meanwhile.
    private func applyToDeletion(
        _ record: ReceivedRecord, remote: CatalogEntry, state: inout InboxState, in database: Database,
        cipher: CatalogCipher
    ) throws {
        var deletions = try state.deletions ?? waitingDeletions(in: database, cipher: cipher)
        // Not kept twice, so that it is not copied with every change.
        state.deletions = nil
        defer { state.deletions = deletions }
        guard let deletion = deletions[remote.id], deletion.recordName == record.name else {
            state.unreadableRecords.insert(record.name)
            return
        }
        state.unreadableRecords.remove(record.name)
        // A version this device sent before the deletion.
        let isEcho = try !database.rows(
            "SELECT 1 FROM sent WHERE record_name = ? AND sealed = ?", [.text(record.name), .blob(record.sealed)]
        ).isEmpty
        try database.run("DELETE FROM inbox WHERE record_name = ?", [.text(record.name)])
        try database.run("DELETE FROM sent WHERE record_name = ?", [.text(record.name)])
        // From a zone that was lost, so it says nothing about what is in iCloud now.
        guard record.systemFields != nil else { return }

        if remote.deletedAt != nil {
            try store(record.sealed, for: record, content: record.content, in: database)
            try database.run("DELETE FROM outbox WHERE kind = 'entry' AND key = ?", [.text(record.name)])
            if try Self.finishDeletion(remote, isOwn: true, in: database) { state.deletedFiles.append(remote.id) }
            deletions[remote.id] = nil
            return
        }
        let isCancelled = !isEcho && isCancelled(deletion, by: remote, among: deletions, cipher: cipher)
        try store(deletion.sealed, for: record, content: record.content, in: database)
        deletions[remote.id]?.baseSealed = record.sealed
        deletions[remote.id]?.content = record.content
        if isCancelled { try revive(remote.id, from: &deletions, state: &state, in: database, cipher: cipher) }
    }

    /// Whether another device restored the item after it was deleted here. An expiration is cancelled by any change,
    /// because nobody decided it.
    private func isCancelled(
        _ deletion: WaitingDeletion, by remote: CatalogEntry, among deletions: [FileID: WaitingDeletion],
        cipher: CatalogCipher
    ) -> Bool {
        guard let base = deletion.base(cipher), !remote.hasSameState(as: base) else { return false }
        if deletion.isExpiration { return true }
        // Whether iCloud had it in the trash, itself or with a folder deleted together with it.
        var trashedAt = base.trashedAt
        var visited: Set<FileID> = [base.id]
        var parent = base.parentID
        while trashedAt == nil, let id = parent, visited.insert(id).inserted, let folder = deletions[id] {
            guard folder.tombstone.deletedAt == deletion.tombstone.deletedAt, let entry = folder.base(cipher)
            else { break }
            (trashedAt, parent) = (entry.trashedAt, entry.parentID)
        }
        guard trashedAt != nil, let deletedAt = deletion.tombstone.deletedAt else { return false }
        let isRestored = remote.trashedAt == nil && (base.trashedAt != nil || remote.parentID != base.parentID)
        return isRestored && remote.modifiedAt > deletedAt
    }

    /// Returns the item and what was deleted with it inside to the version iCloud has. A file whose content is neither
    /// complete in iCloud nor on this device stays deleted.
    private func revive(
        _ id: FileID, from deletions: inout [FileID: WaitingDeletion], state: inout InboxState,
        in database: Database, cipher: CatalogCipher
    ) throws {
        guard let root = deletions[id] else { return }
        let group = deletions.values.filter { $0.tombstone.deletedAt == root.tombstone.deletedAt }
        let tree = CatalogIndex(group.map { StoredEntry(recordName: $0.recordName, entry: $0.tombstone) })
        for id in [id] + tree.descendants(of: id).map(\.entry.id) {
            guard let deletion = deletions[id], let base = deletion.base(cipher) else { continue }
            let hasContent =
                try base.kind == .folder || deletion.content == 1
                || !database.rows("SELECT 1 FROM contents WHERE file_id = ?", [.text(id.hex)]).isEmpty
            guard hasContent else { continue }
            let name = SQLValue.text(deletion.recordName)
            try database.run("UPDATE entries SET sealed = base_sealed WHERE record_name = ?", [name])
            try database.run("DELETE FROM outbox WHERE kind = 'entry' AND key = ?", [name])
            deletions[id] = nil
            state.index.upsert(StoredEntry(recordName: deletion.recordName, entry: base))
            state.changes.recordUpdate(of: id, isNew: true)
        }
    }

    /// What the entry becomes. The inbox does not change.
    private func resolve(
        _ record: ReceivedRecord, local: CatalogEntry?, remote: CatalogEntry, sent: [CatalogEntry],
        cipher: CatalogCipher
    ) throws -> Resolution {
        let received = Resolution(entry: remote, sealed: record.sealed, needsSending: record.systemFields == nil)
        // A deletion is final, so a tombstone stays also when nothing waits to be sent.
        guard let local, let localSealed = record.localSealed, localSealed != record.sealed,
            record.waitingOperation == .save || local.deletedAt != nil
        else { return received }
        // Delivered again, so there is nothing to merge.
        if record.sealed == record.baseSealed {
            return Resolution(entry: local, sealed: localSealed, needsSending: true)
        }

        let base = record.baseSealed.flatMap { try? cipher.open($0, recordName: record.name) }
        var merged = CatalogEntry.merge(base: base, sent: sent, local: local, remote: remote)
        guard !merged.hasSameState(as: remote) else { return received }
        merged.modifiedAt = max(local.modifiedAt, remote.modifiedAt)
        merged.markModified(at: merged.modifiedAt)
        return Resolution(
            entry: merged, sealed: try cipher.seal(merged, recordName: record.name), needsSending: true)
    }

    /// Moves to the root what was added, moved or restored here into a folder that another device has moved to the trash
    /// meanwhile, so that it does not disappear with the folder. What is inside a moved folder stays in it.
    private func moveUnsentItems(
        outOf folder: FileID, state: inout InboxState, in database: Database, cipher: CatalogCipher
    ) throws {
        // Their own records first, so that the result does not depend on the order of arrival: an item the other device
        // has in the folder too went to the trash knowingly. The caller then does not find these records any more.
        for stored in state.index.descendants(of: folder) {
            try apply(stored.recordName, to: &state, in: database, cipher: cipher)
        }
        var candidates: [(stored: StoredEntry, depth: Int)] = []
        for stored in state.index.descendants(of: folder) where stored.entry.trashedAt == nil {
            let rows = try database.rows(
                """
                SELECT base_sealed FROM outbox JOIN entries ON record_name = key
                WHERE kind = 'entry' AND operation = 'save' AND key = ?
                """, [.text(stored.recordName)])
            guard let row = rows.first else { continue }
            var base: CatalogEntry?
            if case .blob(let sealed) = row[0] { base = try? cipher.open(sealed, recordName: stored.recordName) }
            let wasHere = base.map { $0.parentID == stored.entry.parentID && $0.trashedAt == nil } ?? false
            guard !wasHere else { continue }
            let ancestors = state.index.ancestors(of: stored.entry.id)
            // A folder in between that was already in the trash took the item there on purpose.
            guard ancestors.prefix(while: { $0.id != folder }).allSatisfy({ $0.trashedAt == nil }) else { continue }
            candidates.append((stored, ancestors.count))
        }
        for (stored, _) in candidates.sorted(by: { $0.depth < $1.depth })
        where state.index.isInTrash(stored.entry.id) {
            var stored = stored
            stored.entry.parentID = nil
            stored.entry.markModified(at: now())
            try replace(stored, .save, in: database, cipher: cipher)
            state.index.upsert(stored)
            state.changes.recordUpdate(of: stored.entry.id, isNew: false)
        }
    }

    private func receivedRecord(_ name: String, in database: Database) throws -> ReceivedRecord? {
        let rows = try database.rows(
            """
            SELECT inbox.sealed, inbox.system_fields, inbox.content, entries.sealed, base_sealed, operation,
                cloud_content
            FROM inbox LEFT JOIN entries ON entries.record_name = inbox.record_name
                LEFT JOIN outbox ON kind = 'entry' AND key = inbox.record_name
            WHERE inbox.record_name = ?
            """, [.text(name)])
        guard let row = rows.first, case .blob(let sealed) = row[0], case .int(let content) = row[2] else {
            return nil
        }
        func data(_ value: SQLValue) -> Data? { if case .blob(let data) = value { data } else { nil } }
        var operation: OutboxOperation?
        if case .text(let text) = row[5] { operation = OutboxOperation(rawValue: text) }
        return ReceivedRecord(
            name: name, sealed: sealed, systemFields: data(row[1]), content: content, localSealed: data(row[3]),
            baseSealed: data(row[4]), localContent: row[6], waitingOperation: operation)
    }

    /// What was sent since the last version iCloud confirmed.
    private func sentVersions(
        of name: String, in database: Database, cipher: CatalogCipher
    ) throws -> [CatalogEntry] {
        try database.rows("SELECT sealed FROM sent WHERE record_name = ?", [.text(name)]).compactMap { row in
            guard case .blob(let sealed) = row[0] else { return nil }
            return try? cipher.open(sealed, recordName: name)
        }
    }

    /// The received version becomes the base of later merges, unless its zone was lost.
    private func store(
        _ sealed: Data, for record: ReceivedRecord, content: Int64, in database: Database
    ) throws {
        guard let systemFields = record.systemFields else {
            return try database.run(
                """
                INSERT INTO entries (record_name, sealed) VALUES (?, ?)
                ON CONFLICT (record_name) DO UPDATE SET sealed = excluded.sealed
                """, [.text(record.name), .blob(sealed)])
        }
        try database.run(
            """
            INSERT INTO entries (record_name, sealed, base_sealed, system_fields, cloud_content) VALUES (?, ?, ?, ?, ?)
            ON CONFLICT (record_name) DO UPDATE SET sealed = excluded.sealed, base_sealed = excluded.base_sealed,
                system_fields = excluded.system_fields, cloud_content = excluded.cloud_content
            """,
            [
                .text(record.name), .blob(sealed), .blob(record.sealed), .blob(systemFields), .int(content),
            ])
    }

    /// Whether iCloud has all chunks of content from this device and only the message about it is missing.
    private func isUploadComplete(of id: FileID, in database: Database) throws -> Bool {
        try !database.rows(
            "SELECT 1 FROM contents WHERE file_id = ? AND uploaded = 0 AND \(SyncStore.isCompleteInCloud)",
            [.text(id.hex)]
        ).isEmpty
    }
}
