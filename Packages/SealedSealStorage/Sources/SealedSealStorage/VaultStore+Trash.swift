import Foundation
import SealedSealCore

extension VaultStore {
    /// How long an item stays in the trash before `removeExpiredTrash` removes it.
    public static let trashRetention: TimeInterval = 30 * 86_400

    /// Hides the item with everything in it. An item that is already in the trash, also inside a folder, keeps its date.
    public func moveToTrash(_ id: FileID) throws {
        let stored = try storedEntry(id)
        guard try !catalog().isInTrash(id) else { return }
        let time = now()
        _ = try renewingUse { try update(stored) { $0.trashedAt = time } }
        // Nothing is kept offline in the trash.
        applyCacheLimit()
        refreshDownloadsOfModes()
    }

    /// The items that were moved to the trash themselves, the newest first. The content of a folder is not listed.
    public func trash() throws -> [CatalogEntry] {
        try catalog().trashed()
    }

    /// Returns the item to its original folder, or to the root when that folder is in the trash or no longer exists.
    ///
    /// Throws `StorageError.itemNotFound` for an item that is not in the trash.
    public func restore(_ id: FileID) throws -> CatalogEntry {
        let stored = try trashedEntry(id)
        let index = try catalog()
        let parent = stored.entry.parentID.flatMap { parent in
            index[parent]?.entry.kind == .folder && !index.isInTrash(parent) ? parent : nil
        }
        let restored = try update(stored) {
            $0.trashedAt = nil
            $0.parentID = parent
        }
        // Always offline it is kept again, so it no longer waits for its release.
        applyCacheLimit()
        refreshDownloadsOfModes()
        return restored
    }

    /// Removes the item and everything in it for good, also content that has not been uploaded. Tombstones stay and wait
    /// to be sent to iCloud.
    ///
    /// Throws `StorageError.itemNotFound` for an item that is not in the trash, and `.catalogIncomplete` for a folder
    /// until a joined vault has its whole catalog: what has not arrived would stay in iCloud without its folder, and the
    /// user could not see it.
    public func deletePermanently(_ id: FileID) throws {
        let stored = try trashedEntry(id)
        guard try stored.entry.kind != .folder || !catalog().hidesOrphans else { throw StorageError.catalogIncomplete }
        try delete([[stored] + catalog().descendants(of: id)], keepsContent: false)
    }

    /// Everything in the trash now, for emptying it.
    public func trashContents() throws -> TrashContents {
        let catalog = try catalog()
        let items = catalog.trashed()
        return TrashContents(items: items, inside: items.flatMap { catalog.descendants(of: $0.id).map(\.entry) })
    }

    /// As `deletePermanently(_:)` for several items at once, either all of them or none, but only what is in `contents`.
    /// An item that is gone, was restored or came back to the trash later is left out. What has come into a folder since
    /// then leaves it for the root and stays.
    public func deletePermanently(_ ids: [FileID], of contents: TrashContents) throws {
        try session.check()
        let catalog = try catalog()
        var (groups, kept): ([[StoredEntry]], [StoredEntry]) = ([], [])
        var deleted: Set<FileID> = []
        // Folders before what is inside them, so that each item is deleted once.
        let roots = ids.compactMap { catalog[$0] }.filter { $0.entry.trashedAt != nil && contents.contains($0.entry) }
            .map { (stored: $0, depth: catalog.ancestors(of: $0.entry.id).count) }.sorted { $0.depth < $1.depth }
        for (root, _) in roots where !deleted.contains(root.entry.id) {
            guard root.entry.kind != .folder || !catalog.hidesOrphans else { throw StorageError.catalogIncomplete }
            let part = Self.divide(root, in: catalog) { !contents.contains($0) }
            groups.append(part.group)
            kept += part.kept
            deleted.formUnion(part.group.map(\.entry.id))
        }
        try delete(groups, keeping: kept, keepsContent: false)
        if !kept.isEmpty { refreshDownloads() }
    }

    /// Permanently deletes what has been in the trash for `trashRetention`. An item with a date in the future stays. An
    /// item changed after its folder was moved to the trash leaves the folder and stays.
    ///
    /// Returns the number of deleted entries, including those inside folders. Always 0 for a synchronized vault, where
    /// only `expireTrash` may do this.
    public func removeExpiredTrash() throws -> Int {
        try session.check()
        guard try !Self.isSynchronized(openDatabase()) else { return 0 }
        try finishExpirations()
        let (expired, kept) = try expiredItems(skipping: [])
        try delete(expired, keeping: kept, keepsContent: false)
        return expired.reduce(0) { $0 + $1.count }
    }

    /// As `removeExpiredTrash`, for a synchronized vault right after a fetch and `applyInbox`: the items are only hidden,
    /// and their content is removed after iCloud confirms the deletion. Items with a change that was not sent yet, or
    /// that cannot be read, wait for the next call, and so does everything until a joined vault has its whole catalog.
    ///
    /// Also queues the removal of content whose deletion another device has not finished in `abandonedContentDelay`.
    public func expireTrash() throws -> CatalogChanges {
        try session.check()
        let database = try openDatabase()
        guard try Self.isSynchronized(database) else {
            _ = try removeExpiredTrash()
            return CatalogChanges()
        }
        guard try !catalog().hidesOrphans else { return CatalogChanges() }
        try removeAbandonedContent(in: database)
        let changing = try database.rows(
            "SELECT key FROM outbox WHERE kind = 'entry' UNION SELECT record_name FROM inbox")
        let (expired, kept) = try expiredItems(skipping: Set(changing.compactMap(\.first)))
        guard !expired.isEmpty else { return CatalogChanges() }
        try delete(expired, keeping: kept, keepsContent: true)
        refreshDownloads()
        var changes = CatalogChanges()
        changes.deleted = Set(expired.joined().map(\.entry.id))
        changes.changed = Set(kept.map(\.entry.id))
        return changes
    }

    /// Expirations that waited for iCloud when the vault left it. Nothing will confirm them any more.
    private func finishExpirations() throws {
        let database = try openDatabase()
        let waiting = try waitingDeletions(in: database, cipher: CatalogCipher(vaultKey: try vaultKey()))
            .values.filter(\.isExpiration)
        guard !waiting.isEmpty else { return }
        try database.transaction {
            for deletion in waiting {
                try Self.forgetContent(of: deletion.tombstone.id, keepsThumbnail: false, in: database)
                try database.run(
                    "UPDATE outbox SET chunk_count = NULL WHERE kind = 'entry' AND key = ?",
                    [.text(deletion.recordName)])
            }
        }
        for deletion in waiting { try? chunks.remove(deletion.tombstone.id) }
    }

    private func trashedEntry(_ id: FileID) throws -> StoredEntry {
        let stored = try storedEntry(id)
        guard try catalog().isInTrash(id) else { throw StorageError.itemNotFound }
        return stored
    }

    /// Each expired item with everything in it, and what leaves such an item for the root. `skipping` are the names of
    /// records that must not be deleted now.
    private func expiredItems(
        skipping skipped: Set<SQLValue>
    ) throws -> (expired: [[StoredEntry]], kept: [StoredEntry]) {
        let time = now()
        let catalog = try catalog()
        let expired = catalog.trashed().filter { entry in
            entry.trashedAt.map { time.timeIntervalSince($0) >= Self.trashRetention } ?? false
        }
        let expiredIDs = Set(expired.map(\.id))
        var result: (expired: [[StoredEntry]], kept: [StoredEntry]) = ([], [])
        for entry in expired where !Self.isInside(entry.id, expiredIDs, in: catalog) {
            guard let root = catalog[entry.id], let trashedAt = entry.trashedAt else { continue }
            let (group, kept) = Self.divide(root, in: catalog) {
                $0.modifiedAt > trashedAt && !expiredIDs.contains($0.id)
            }
            guard !group.contains(where: { skipped.contains(.text($0.recordName)) }) else { continue }
            result.expired.append(group)
            result.kept += kept
        }
        return result
    }

    /// The item with what is deleted with it, and the topmost items inside that stay. What is inside a kept item stays
    /// in it.
    private static func divide(
        _ root: StoredEntry, in catalog: CatalogIndex, keeping isKept: (CatalogEntry) -> Bool
    ) -> (group: [StoredEntry], kept: [StoredEntry]) {
        let content = catalog.descendants(of: root.entry.id)
        let keptAnywhere = content.filter { isKept($0.entry) }
        let ids = Set(keptAnywhere.map(\.entry.id))
        let kept = keptAnywhere.filter { !isInside($0.entry.id, ids, in: catalog) }
        let keptIDs = Set(kept.flatMap { [$0] + catalog.descendants(of: $0.entry.id) }.map(\.entry.id))
        return ([root] + content.filter { !keptIDs.contains($0.entry.id) }, kept)
    }

    private static func isInside(_ id: FileID, _ folders: Set<FileID>, in catalog: CatalogIndex) -> Bool {
        !folders.isEmpty && catalog.ancestors(of: id).contains { folders.contains($0.id) }
    }

    /// Replaces the entries by tombstones, each group with a time of its own, by which the group is found again.
    /// Either all of it is stored, or nothing.
    private func delete(
        _ groups: [[StoredEntry]], keeping kept: [StoredEntry] = [], keepsContent: Bool
    ) throws {
        guard !groups.isEmpty else { return }
        let database = try openDatabase()
        let cipher = CatalogCipher(vaultKey: try vaultKey())
        let time = now()
        let kept = kept.map { stored in
            var stored = stored
            stored.entry.parentID = nil
            stored.entry.markModified(at: time)
            return stored
        }
        try database.transaction {
            let isSynchronized = try Self.isSynchronized(database)
            for (number, group) in groups.enumerated() {
                let deletedAt = time + Double(number) * 0.001
                for stored in group {
                    let tombstone = StoredEntry(
                        recordName: stored.recordName, entry: stored.entry.tombstone(at: deletedAt))
                    try replace(tombstone, .delete, in: database, cipher: cipher)
                    guard !keepsContent else {
                        try database.run(
                            "UPDATE outbox SET chunk_count = 0 WHERE kind = 'entry' AND key = ?",
                            [.text(stored.recordName)])
                        continue
                    }
                    // The deletion may still be cancelled, and iCloud does not send the thumbnail again.
                    try Self.forgetContent(of: stored.entry.id, keepsThumbnail: isSynchronized, in: database)
                }
            }
            for stored in kept { try replace(stored, .save, in: database, cipher: cipher) }
        }
        for stored in groups.joined() {
            index.remove(stored.entry.id)
            // Nothing refers to the files any more; what cannot be removed now is removed when the vault is opened again.
            if !keepsContent, stored.entry.kind != .folder { try? chunks.remove(stored.entry.id) }
        }
        for stored in kept { index.upsert(stored) }
    }

    /// Seals a new version of a stored entry and queues it. To be called in a transaction.
    func replace(
        _ stored: StoredEntry, _ operation: OutboxOperation, in database: Database, cipher: CatalogCipher
    ) throws {
        try database.run(
            "UPDATE entries SET sealed = ? WHERE record_name = ?",
            [.blob(try cipher.seal(stored.entry, recordName: stored.recordName)), .text(stored.recordName)])
        try enqueue(.entry, key: stored.recordName, operation, in: database)
    }

    private static func forgetContent(
        of file: FileID, keepsThumbnail: Bool, removesThumbnailFromCloud: Bool = false, in database: Database
    ) throws {
        try SyncStore.forgetCellular(of: file, in: database)
        let id = SQLValue.text(file.hex)
        if !keepsThumbnail {
            try database.run("DELETE FROM thumbnails WHERE file_id = ?", [id])
            try database.run("DELETE FROM outbox WHERE kind = 'thumbnail' AND key = ?", [id])
            try OldThumbnails.forget(file, removesFromCloud: removesThumbnailFromCloud, in: database)
        }
        // The rows in `chunks` go with it.
        try database.run("DELETE FROM contents WHERE file_id = ?", [id])
        try database.run("DELETE FROM modes WHERE file_id = ?", [id])
        try database.run("DELETE FROM downloads WHERE file_id = ?", [id])
    }
}

// MARK: - Sending deletions

/// Tombstones, or folders that must be in the trash in iCloud before their content is deleted, for one request.
public struct DeletionRequest: Sendable, Equatable {
    public let records: [OutgoingRecord]
    /// The records must be saved all or none, otherwise an item could stay without the folder it is in. True for every
    /// request with tombstones. When the server refuses it as too large, ask for a new one with a smaller limit instead
    /// of dividing this one.
    public let isAtomic: Bool
}

/// A tombstone iCloud has not confirmed yet.
struct WaitingDeletion {
    let recordName: String
    let tombstone: CatalogEntry
    let sealed: Data
    let sequence: Int64
    var baseSealed: Data?
    let systemFields: Data?
    var content: Int64?
    /// Deleted by `expireTrash`, not by the user. In the outbox it is a number of chunks of 0.
    let isExpiration: Bool
    /// A newer version from iCloud waits, so sending would only conflict.
    let isInInbox: Bool

    func base(_ cipher: CatalogCipher) -> CatalogEntry? {
        baseSealed.flatMap { try? cipher.open($0, recordName: recordName) }
    }

    fileprivate var record: OutgoingRecord {
        // A folder has no content to remove, so it is finished at once.
        OutgoingRecord(
            name: recordName, sequence: sequence, sealed: sealed,
            content: tombstone.layout == nil ? 2 : Int(content ?? 0), systemFields: systemFields)
    }
}

extension VaultStore {
    /// How long another device has to remove the content of a file it deleted.
    static let abandonedContentDelay: TimeInterval = 7 * 86_400

    /// What to send next of the permanent deletions, at most `limit` records, `nil` when nothing waits. To be called after
    /// a fetch and `applyInbox`.
    ///
    /// Deletions that fit are returned whole, in an atomic request. Of a larger one, first its folders that are not in the
    /// trash in iCloud are sent there, then the tombstones from the deepest items up. An interruption then leaves the
    /// rest in the trash. Everything is found from the sealed entries, so it continues also after a restart.
    ///
    /// Deletions with a record in `refused`, which the server did not accept, are left out, so that they do not block the
    /// others.
    public func nextDeletion(limit: Int, skipping refused: Set<String> = []) throws -> DeletionRequest? {
        let cipher = CatalogCipher(vaultKey: try vaultKey())
        let waiting = try waitingDeletions(in: openDatabase(), cipher: cipher)
        let groups = Dictionary(grouping: waiting.values) { $0.tombstone.modifiedAt }
            .filter { !$0.value.contains { $0.isInInbox || refused.contains($0.recordName) } }
            .sorted { $0.key < $1.key }.map(\.value)
        guard let first = groups.first else { return nil }
        guard first.count <= limit else {
            return try nextPart(of: first, limit: limit, cipher: cipher)
        }
        var records: [OutgoingRecord] = []
        for group in groups {
            guard records.count + group.count <= limit else { break }
            records += group.map(\.record)
        }
        // The names are random, so this order tells nothing.
        return DeletionRequest(records: records.sorted { $0.name < $1.name }, isAtomic: true)
    }

    private func nextPart(
        of group: [WaitingDeletion], limit: Int, cipher: CatalogCipher
    ) throws -> DeletionRequest {
        // The tree as iCloud has it. An item that is not there can only be counted where it was here.
        let bases = group.map { (deletion: $0, base: $0.base(cipher)) }
        let tree = CatalogIndex(
            bases.map { StoredEntry(recordName: $0.deletion.recordName, entry: $0.base ?? $0.deletion.tombstone) })
        var visible: [OutgoingRecord] = []
        for case (let deletion, var folder?) in bases
        where folder.kind == .folder && !tree.isInTrash(folder.id) && tree.ancestors(of: folder.id).isEmpty {
            let deletedAt = deletion.tombstone.modifiedAt
            folder.trashedAt = deletedAt
            folder.markModified(at: deletedAt)
            visible.append(
                OutgoingRecord(
                    name: deletion.recordName, sequence: deletion.sequence,
                    sealed: try cipher.seal(folder, recordName: deletion.recordName),
                    content: Int(deletion.content ?? 1), systemFields: deletion.systemFields))
        }
        guard visible.isEmpty else {
            return DeletionRequest(
                records: Array(visible.sorted { $0.name < $1.name }.prefix(limit)), isAtomic: false)
        }

        let byDepth = group.map { (record: $0.record, depth: tree.ancestors(of: $0.tombstone.id).count) }
            .sorted { ($1.depth, $0.record.name) < ($0.depth, $1.record.name) }
        return DeletionRequest(records: byDepth.prefix(limit).map(\.record), isAtomic: true)
    }

    /// To be called when the server has confirmed records of the request; those without `systemFields` stay waiting. What
    /// is left of a deleted item on this device is removed and the removal of its content from iCloud is queued.
    ///
    /// Throws `CancellationError` and changes nothing when `SyncStore.suspensions` is not `expected` any more.
    public func confirmDeletion(
        _ request: DeletionRequest, systemFields: [String: Data], ifSuspensionsAre expected: Int? = nil
    ) throws {
        let database = try openDatabase()
        let cipher = CatalogCipher(vaultKey: try vaultKey())
        let deleted = try database.transaction { () -> [FileID] in
            try Suspensions.check(expected, in: database)
            var deleted: [FileID] = []
            for record in request.records {
                guard let fields = systemFields[record.name] else { continue }
                let row = try database.rows(
                    """
                    SELECT sealed FROM entries JOIN outbox ON kind = 'entry' AND key = record_name
                    WHERE record_name = ? AND operation = 'delete'
                    """, [.text(record.name)]
                ).first
                // Otherwise the deletion was decided meanwhile by a received record, and so will be this one.
                guard case .blob(let sealed)? = row?.first else { continue }
                try database.run(
                    "UPDATE entries SET base_sealed = ?, system_fields = ?, cloud_content = ? WHERE record_name = ?",
                    [
                        .blob(record.sealed), .blob(fields), record.content.map { .int(Int64($0)) } ?? .null,
                        .text(record.name),
                    ])
                try database.run("DELETE FROM sent WHERE record_name = ?", [.text(record.name)])
                // A folder that was only moved to the trash.
                guard sealed == record.sealed else { continue }
                try database.run("DELETE FROM outbox WHERE kind = 'entry' AND key = ?", [.text(record.name)])
                let tombstone = try cipher.open(sealed, recordName: record.name)
                if try Self.finishDeletion(tombstone, isOwn: true, in: database) { deleted.append(tombstone.id) }
            }
            return deleted
        }
        for id in deleted { try? chunks.remove(id) }
    }

    /// To be called when the thumbnails and chunks from `SyncStore.contentToRemove` are gone from iCloud. Queues the
    /// message about it for the other devices. Throws as `confirmDeletion`.
    public func confirmContentRemoval(of ids: Set<FileID>, ifSuspensionsAre expected: Int? = nil) throws {
        let database = try openDatabase()
        try database.transaction {
            try Suspensions.check(expected, in: database)
            for (name, tombstone) in try unfinishedTombstones(in: database) where ids.contains(tombstone.id) {
                try database.run("UPDATE entries SET cloud_content = 2 WHERE record_name = ?", [.text(name)])
                try enqueue(.entry, key: name, .save, in: database)
            }
            for id in ids {
                try database.run(
                    "DELETE FROM outbox WHERE kind = 'content' AND operation = 'delete' AND key = ?", [.text(id.hex)])
            }
        }
    }

    /// Removes what this device has of an item whose tombstone is in iCloud. The content is removed also from iCloud when
    /// this device deleted the item, or was uploading it, because a chunk could have been on the way.
    ///
    /// To be called in a transaction. Returns whether there may be files to remove after it.
    static func finishDeletion(_ tombstone: CatalogEntry, isOwn: Bool, in database: Database) throws -> Bool {
        let rows = try database.rows("SELECT uploaded FROM contents WHERE file_id = ?", [.text(tombstone.id.hex)])
        // The removal of content, which takes the thumbnail of a file with it, is not queued for a folder. So every device
        // with its picture removes that, not only the one that chose it.
        if tombstone.kind == .folder { try OldThumbnails.addCurrent(of: tombstone.id, in: database) }
        try forgetContent(of: tombstone.id, keepsThumbnail: false, removesThumbnailFromCloud: true, in: database)
        guard let layout = tombstone.layout else { return false }
        let isUploading = rows == [[.int(0)]]
        if isOwn || isUploading { try queueRemoval(of: tombstone.id, layout, in: database) }
        return isOwn || !rows.isEmpty
    }

    private static func queueRemoval(of id: FileID, _ layout: ChunkLayout, in database: Database) throws {
        try database.run(
            """
            INSERT INTO outbox (kind, key, operation, chunk_count) VALUES ('content', ?, 'delete', ?)
            ON CONFLICT (kind, key) DO UPDATE SET operation = excluded.operation, chunk_count = excluded.chunk_count
            """,
            [.text(id.hex), .int(Int64(layout.chunkCount))])
    }

    private func removeAbandonedContent(in database: Database) throws {
        let time = now()
        try database.transaction {
            for (_, tombstone) in try unfinishedTombstones(in: database) {
                guard let layout = tombstone.layout, let deletedAt = tombstone.deletedAt,
                    time.timeIntervalSince(deletedAt) >= Self.abandonedContentDelay
                else { continue }
                try Self.queueRemoval(of: tombstone.id, layout, in: database)
            }
        }
    }

    /// Confirmed tombstones of items whose content was not removed from iCloud yet, by the name of the record.
    private func unfinishedTombstones(in database: Database) throws -> [(name: String, tombstone: CatalogEntry)] {
        let cipher = CatalogCipher(vaultKey: try vaultKey())
        let live = Set(try catalog().all.map(\.recordName))
        let names = try database.rows(
            """
            SELECT record_name FROM entries WHERE cloud_content IN (0, 1)
                AND record_name NOT IN (SELECT key FROM outbox WHERE kind = 'entry' AND operation = 'delete')
            """)
        return try names.compactMap { row in
            guard case .text(let name) = row[0], !live.contains(name),
                case .blob(let sealed)? = try database.rows(
                    "SELECT sealed FROM entries WHERE record_name = ?", row
                ).first?.first,
                let entry = try? cipher.open(sealed, recordName: name), entry.deletedAt != nil
            else { return nil }
            return (name, entry)
        }
    }

    /// The tombstones that wait to be sent. Those with the same time belong to one deletion.
    func waitingDeletions(in database: Database, cipher: CatalogCipher) throws -> [FileID: WaitingDeletion] {
        let rows = try database.rows(
            """
            SELECT record_name, sequence, sealed, base_sealed, system_fields, cloud_content,
                record_name IN (SELECT record_name FROM inbox), chunk_count
            FROM outbox JOIN entries ON record_name = key WHERE kind = 'entry' AND operation = 'delete'
            """)
        var deletions: [FileID: WaitingDeletion] = [:]
        for row in rows {
            guard case .text(let name) = row[0], case .int(let sequence) = row[1], case .blob(let sealed) = row[2],
                let tombstone = try? cipher.open(sealed, recordName: name), tombstone.deletedAt != nil
            else { continue }
            var content: Int64?
            if case .int(let value) = row[5] { content = value }
            deletions[tombstone.id] = WaitingDeletion(
                recordName: name, tombstone: tombstone, sealed: sealed, sequence: sequence,
                baseSealed: SyncStore.data(row[3]), systemFields: SyncStore.data(row[4]), content: content,
                isExpiration: row[7] == .int(0), isInInbox: row[6] == .int(1))
        }
        return deletions
    }
}
