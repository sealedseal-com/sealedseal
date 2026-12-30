import Foundation
import SealedSealCore

// MARK: - The first sync

extension SyncStore {
    /// The name of the record with the header of the vault.
    public static let headerName = "vault"

    /// Stores the zones of a vault that has not been synchronized yet, and queues its header unless iCloud has it.
    public func startSync(in ids: [CloudZone: Data], sendsHeader: Bool = true) throws {
        if sendsHeader {
            try database.run(
                """
                INSERT INTO outbox (kind, key, operation) VALUES ('header', 'vault', 'save')
                ON CONFLICT (kind, key) DO NOTHING
                """)
        }
        // The last step, because it is what tells that the sync has started.
        try storeZoneIDs(ids)
    }
}

// MARK: - The outbox

extension SyncStore {
    /// The header as JSON, when it waits to be sent.
    public func nextHeader() throws -> OutgoingRecord? {
        try outgoing(
            """
            SELECT 'vault', sequence, value, NULL, NULL FROM outbox JOIN meta ON meta.key = 'header'
            WHERE kind = 'header' AND operation = 'save'
            """, [], maxBytes: .max
        ).first
    }

    /// Waiting thumbnails, named by their files, within the limits of `nextEntries`.
    public func nextThumbnails(after sequence: Int64 = 0, limit: Int, maxBytes: Int) throws -> [OutgoingRecord] {
        try outgoing(
            """
            SELECT file_id, sequence, sealed, NULL, NULL FROM outbox JOIN thumbnails ON file_id = key
            WHERE kind = 'thumbnail' AND operation = 'save' AND sequence > ? ORDER BY sequence LIMIT ?
            """, [.int(sequence), .int(Int64(limit))], maxBytes: maxBytes)
    }

    /// Thumbnails to be deleted in iCloud, without sealed data. `confirm` takes them out of the queue.
    public func thumbnailsToDelete(limit: Int) throws -> [OutgoingRecord] {
        try outgoing(
            """
            SELECT key, sequence, x'', NULL, NULL FROM outbox
            WHERE kind = 'thumbnail' AND operation = 'delete' ORDER BY sequence LIMIT ?
            """, [.int(Int64(limit))], maxBytes: .max)
    }

    /// Rows with the name, sequence, sealed data, content and system fields, as many as fit in `maxBytes`, at least one.
    func outgoing(_ sql: String, _ values: [SQLValue], maxBytes: Int) throws -> [OutgoingRecord] {
        var records: [OutgoingRecord] = []
        var bytes = 0
        for row in try database.rows(sql, values) {
            guard case .text(let name) = row[0], case .int(let sequence) = row[1], case .blob(let sealed) = row[2]
            else { continue }
            bytes += sealed.count
            guard records.isEmpty || bytes <= maxBytes else { break }
            var record = OutgoingRecord(
                name: name, sequence: sequence, sealed: sealed, content: nil, systemFields: Self.data(row[4]))
            if case .int(let content) = row[3] { record.content = Int(content) }
            records.append(record)
        }
        return records
    }

    /// `confirm` for the records of one request that are in `systemFields`. With the files in `contents`, by the name of
    /// the record, it does what `confirmContent` does; a file deleted meanwhile is left out.
    ///
    /// Returns `false` and changes nothing when the confirmations of `contents` were suspended since `suspensions` was
    /// read: the response may then come from a zone that no longer exists. It counts as a lost one.
    @discardableResult public func confirm(
        _ sent: [OutgoingRecord], systemFields: [String: Data], contents: [String: FileID] = [:],
        ifSuspensionsAre expected: Int? = nil
    ) throws -> Bool {
        guard contents.isEmpty || expected == nil || expected == suspensions else { return false }
        try database.transaction {
            for record in sent {
                guard let fields = systemFields[record.name] else { continue }
                do {
                    if let id = contents[record.name] {
                        try storeContentConfirmation(of: id, sent: record, systemFields: fields)
                    } else {
                        try storeConfirmation(of: record, systemFields: fields)
                    }
                } catch StorageError.itemNotFound {
                    // Nothing is left to be confirmed.
                }
            }
        }
        return true
    }

    /// The version the server returned instead of saving ours waits in the inbox. The token does not change.
    public func receiveConflict(_ entry: ReceivedEntry) throws {
        try database.transaction { try storeInInbox(entry) }
    }

    /// How many changes and how many bytes of content wait to be sent.
    public func waiting() throws -> (changes: Int, bytes: Int64) {
        let row = try database.rows(
            """
            SELECT (SELECT COUNT(*) FROM outbox WHERE kind IN ('header', 'entry')),
                (SELECT COALESCE(SUM(size), 0) FROM chunks JOIN contents USING (file_id)
                WHERE contents.uploaded = 0 AND chunks.uploaded = 0 AND \(Self.canBeCompleted))
            """
        ).first
        guard case .int(let changes)? = row?[0], case .int(let bytes)? = row?[1] else { return (0, 0) }
        return (Int(changes), bytes)
    }

    /// The names of waiting entries of which iCloud has not confirmed any version.
    public func newEntries() throws -> Set<String> {
        let rows = try database.rows(
            """
            SELECT key FROM outbox JOIN entries ON record_name = key
            WHERE kind = 'entry' AND operation = 'save' AND base_sealed IS NULL
            """)
        return Set(rows.compactMap { if case .text(let name) = $0[0] { name } else { nil } })
    }

    /// The files whose content on this device iCloud has not confirmed.
    public func unconfirmedContents() throws -> [FileID] {
        try database.rows("SELECT file_id FROM contents WHERE uploaded = 0").compactMap { row in
            if case .text(let hex) = row[0] { FileID(hex: hex) } else { nil }
        }
    }
}

// MARK: - What only the open vault knows

extension VaultStore {
    /// `recordName(of:)` for many files, without those that do not exist. Keep it only in memory.
    public func recordNames(of ids: [FileID]) throws -> [FileID: String] {
        let catalog = try catalog()
        return ids.reduce(into: [:]) { names, id in names[id] = catalog[id]?.recordName }
    }

    /// The `content` with which new entries are sent: 0 for a file, 1 for a folder. Without names that are not known.
    public func initialContent(ofRecords names: Set<String>) throws -> [String: Int] {
        try catalog().all.reduce(into: [:]) { contents, stored in
            guard names.contains(stored.recordName) else { return }
            contents[stored.recordName] = stored.entry.kind == .folder ? 1 : 0
        }
    }
}
