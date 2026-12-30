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
        _ = try update(stored) { $0.trashedAt = time }
        // Pins do not count in the trash.
        applyCacheLimit()
        refreshPinnedDownloads()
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
        // In a pinned folder it is kept again, so it no longer waits for its release.
        applyCacheLimit()
        refreshPinnedDownloads()
        return restored
    }

    /// Removes the item and everything in it for good, also content that has not been uploaded.
    ///
    /// Throws `StorageError.itemNotFound` for an item that is not in the trash.
    public func deletePermanently(_ id: FileID) throws {
        _ = try trashedEntry(id)
        _ = try removeWithDescendants([id])
    }

    /// Permanently deletes what has been in the trash for `trashRetention`. An item with a date in the future stays.
    ///
    /// Returns the number of removed entries, including those inside folders.
    public func removeExpiredTrash() throws -> Int {
        let time = now()
        let expired = try catalog().trashed().filter { entry in
            entry.trashedAt.map { time.timeIntervalSince($0) >= Self.trashRetention } ?? false
        }
        return try removeWithDescendants(expired.map(\.id))
    }

    private func trashedEntry(_ id: FileID) throws -> StoredEntry {
        let stored = try storedEntry(id)
        guard try catalog().isInTrash(id) else { throw StorageError.itemNotFound }
        return stored
    }

    /// Either all the entries are removed, or none.
    private func removeWithDescendants(_ ids: [FileID]) throws -> Int {
        let catalog = try catalog()
        // An expired item can also be inside another one.
        var removed: [FileID: StoredEntry] = [:]
        for id in ids where removed[id] == nil {
            guard let stored = catalog[id] else { continue }
            removed[id] = stored
            for descendant in catalog.descendants(of: id) { removed[descendant.entry.id] = descendant }
        }
        guard !removed.isEmpty else { return 0 }

        let database = try openDatabase()
        try database.transaction {
            for stored in removed.values { try deleteRows(of: stored, in: database) }
        }
        for (id, stored) in removed {
            index.remove(id)
            // Nothing refers to the files any more; what cannot be removed now is removed when the vault is opened again.
            if stored.entry.kind != .folder { try? chunks.remove(id) }
        }
        return removed.count
    }

    private func deleteRows(of stored: StoredEntry, in database: Database) throws {
        let id = stored.entry.id.hex
        try database.run("DELETE FROM entries WHERE record_name = ?", [.text(stored.recordName)])
        try database.run("DELETE FROM thumbnails WHERE file_id = ?", [.text(id)])
        // The rows in `chunks` go with it.
        try database.run("DELETE FROM contents WHERE file_id = ?", [.text(id)])
        try database.run("DELETE FROM pins WHERE file_id = ?", [.text(id)])
        try database.run("DELETE FROM downloads WHERE file_id = ?", [.text(id)])

        try enqueue(.entry, key: stored.recordName, .delete, in: database)
        guard stored.entry.kind != .folder else { return }
        // Also without local rows: iCloud may hold what this device does not.
        try enqueue(.thumbnail, key: id, .delete, in: database)
        try enqueue(.content, key: id, .delete, in: database)
    }
}
