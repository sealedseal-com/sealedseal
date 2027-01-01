import Foundation
import SealedSealCore

/// Items that arrived before their folder. Another device may still be sending it, so they are not shown in the root as if
/// they belonged there.
extension VaultStore {
    /// How long an item waits. Then it is shown in the root, so that it is never lost when the folder does not exist.
    static let folderPatience: TimeInterval = 86_400
    /// Since when each item waits, under its random identifier.
    private static let waitingKey = "waiting_for_folder"

    /// To be called after entries have arrived. What appears in the root because nobody waits for its folder any more, or
    /// disappears from there, is reported.
    func waitForFolders(in database: Database) throws {
        let before = index.waitingForFolder
        let unknown = try Self.isSynchronized(database) ? index.entriesOfUnknownFolders : []
        let stored = try Self.waitingSince(in: database)
        let since = Dictionary(uniqueKeysWithValues: unknown.map { ($0.hex, stored[$0.hex] ?? now()) })
        if since != stored {
            if since.isEmpty {
                try database.run("DELETE FROM meta WHERE key = ?", [.text(Self.waitingKey)])
            } else {
                try database.run(
                    "INSERT OR REPLACE INTO meta (key, value) VALUES (?, ?)",
                    [.text(Self.waitingKey), .blob(try JSONEncoder().encode(since))])
            }
        }
        index.waitingForFolder = Self.waiting(unknown, since: since, at: now())
        for id in index.waitingForFolder.symmetricDifference(before) where index[id] != nil {
            unreportedChanges.recordUpdate(of: id, isNew: false)
        }
    }

    /// For opening the vault.
    static func waitingForFolder(
        _ index: CatalogIndex, at now: Date, in database: Database
    ) throws -> Set<FileID> {
        let since = try waitingSince(in: database)
        guard !since.isEmpty, try isSynchronized(database) else { return [] }
        return waiting(index.entriesOfUnknownFolders, since: since, at: now)
    }

    /// The time may also be in the future, after a change of the clock.
    private static func waiting(_ unknown: Set<FileID>, since: [String: Date], at now: Date) -> Set<FileID> {
        unknown.filter { since[$0.hex].map { abs(now.timeIntervalSince($0)) < folderPatience } ?? false }
    }

    private static func waitingSince(in database: Database) throws -> [String: Date] {
        let rows = try database.rows("SELECT value FROM meta WHERE key = ?", [.text(waitingKey)])
        // Only since when to wait, so damaged data means from now on.
        return SyncStore.data(rows.first?.first).flatMap { try? JSONDecoder().decode([String: Date].self, from: $0) }
            ?? [:]
    }
}
