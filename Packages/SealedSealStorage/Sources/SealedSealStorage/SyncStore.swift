import Foundation
import SealedSealCore

/// An entry received from iCloud. `content` is 0 while its content is being uploaded, 1 when it is complete and
/// 2 when it was removed.
public struct ReceivedEntry: Sendable, Equatable {
    public var name: String
    public var sealed: Data
    public var content: Int
    public var systemFields: Data

    public init(name: String, sealed: Data, content: Int, systemFields: Data) {
        self.name = name
        self.sealed = sealed
        self.content = content
        self.systemFields = systemFields
    }
}

/// Changes of one zone received together, and the token from which the next fetch continues.
public struct ReceivedPage: Sendable, Equatable {
    /// Chunks are never listed, so they have no pages. The header is as it came, because it may be damaged.
    public enum Changes: Sendable, Equatable {
        case catalog(entries: [ReceivedEntry], header: Data?)
        case thumbnails([FileID: Data])
    }

    public var changes: Changes
    public var token: Data

    public init(changes: Changes, token: Data) {
        self.changes = changes
        self.token = token
    }
}

/// An entry to be sent to iCloud.
public struct OutgoingRecord: Sendable, Equatable {
    public let name: String
    /// Tells whether the entry changed again while it was being sent.
    public let sequence: Int64
    public let sealed: Data
    /// As in `ReceivedEntry`. `nil` for an entry that is not in iCloud: only the open vault knows whether it is a file,
    /// which starts with 0, or a folder, which always has 1. Must be set before sending.
    public var content: Int?
    /// Of the version in iCloud this one is based on, `nil` for a new record.
    public var systemFields: Data?
}

/// The state of the sync in the database of the vault. Works also while the vault is locked, because it has no key and
/// sees only sealed data.
///
/// It has its own connection next to the one of `VaultStore`; every change of either is one transaction with the write
/// lock.
public actor SyncStore {
    let database: Database
    let fileSystem: any FileSystem
    let chunks: ChunkStore
    /// How many times this header, as sealed data, was handed out to be sent. For `cancelPendingHeader`.
    var headerSends: (header: Data, count: Int) = (Data(), 0)

    /// Throws `StorageError.vaultNotFound` when there is no vault.
    public init(root: URL) throws {
        try self.init(root: root, fileSystem: PosixFileSystem())
    }

    init(root: URL, fileSystem: any FileSystem) throws {
        database = try VaultStore.openDatabase(at: root)
        self.fileSystem = fileSystem
        chunks = ChunkStore(root: root, fileSystem: fileSystem)
    }

    // MARK: Account and zones

    /// The identifier of the iCloud account the vault belongs to, `nil` before the first sync. Never log it.
    public func account() throws -> String? {
        try value(of: "account").flatMap { String(bytes: $0, encoding: .utf8) }
    }

    public func bindAccount(_ id: String) throws {
        try database.transaction { try setValue(Data(id.utf8), of: "account") }
    }

    /// The identifiers of the zones in which the confirmations arose.
    public func zoneIDs() throws -> [CloudZone: Data] {
        var ids: [CloudZone: Data] = [:]
        for zone in CloudZone.allCases { ids[zone] = try value(of: Self.idKey(zone)) }
        return ids
    }

    /// Zones that are not in `ids` keep their identifier.
    public func storeZoneIDs(_ ids: [CloudZone: Data]) throws {
        try database.transaction {
            for (zone, id) in ids { try setValue(id, of: Self.idKey(zone)) }
        }
    }

    /// `nil` when the zone must be fetched from the beginning.
    public func token(of zone: CloudZone) throws -> Data? {
        try value(of: Self.tokenKey(zone))
    }

    /// How many times confirmations were suspended or lost. To be read before iCloud is asked: whatever stores its answer
    /// as confirmed takes this number and stores nothing when it is another one by then.
    public var suspensions: Int { get throws { try Suspensions.count(in: database) } }

    /// Forgets that the confirmations hold now, for example after signing out. The confirmations themselves stay.
    public func suspendConfirmations() throws {
        try database.transaction {
            try Suspensions.add(in: database)
            // What iCloud has of these is known only from the check.
            let isLosing = try !database.rows("SELECT 1 FROM contents WHERE uploaded = 0 AND checked = 1 LIMIT 1")
                .isEmpty
            if try isLosing && VaultStore.lossState(in: database) == nil {
                try VaultStore.setLossState(.unchecked, in: database)
            }
            try database.run("UPDATE contents SET checked = 0")
        }
    }

    /// Drops what was confirmed in a zone that no longer exists and queues what it held to be sent again.
    ///
    /// The identifier of the zone stays, so it is not taken for a zone that never existed and created again without a
    /// decision of the user.
    public func zoneLost(_ zone: CloudZone) throws {
        try database.transaction {
            try Suspensions.add(in: database)
            try drop(zone)
            if zone != .thumbnails { try VaultStore.setLossState(.lost, in: database) }
        }
    }

    /// To be called in a transaction.
    func drop(_ zone: CloudZone) throws {
        try database.run("DELETE FROM meta WHERE key = ?", [.text(Self.tokenKey(zone))])
        // What already waits, also a deletion, stays as it is. SQLite needs the `WHERE` before `ON CONFLICT`.
        switch zone {
        case .catalog:
            try database.run("UPDATE entries SET base_sealed = NULL, system_fields = NULL, cloud_content = NULL")
            // The changes are kept, they may exist nowhere else now.
            try database.run("UPDATE inbox SET system_fields = NULL")
            try database.run("DELETE FROM sent")
            try database.run("UPDATE contents SET uploaded = 0, checked = 0")
            try database.run(
                """
                INSERT INTO outbox (kind, key, operation) VALUES ('header', 'vault', 'save')
                ON CONFLICT (kind, key) DO NOTHING
                """)
            try database.run(
                """
                INSERT INTO outbox (kind, key, operation)
                SELECT 'entry', record_name, 'save' FROM entries WHERE true
                ON CONFLICT (kind, key) DO NOTHING
                """)
        case .thumbnails:
            try database.run(
                """
                INSERT INTO outbox (kind, key, operation)
                SELECT 'thumbnail', file_id, 'save' FROM thumbnails WHERE true
                ON CONFLICT (kind, key) DO NOTHING
                """)
        case .chunks:
            try database.run("UPDATE contents SET uploaded = 0, checked = 0")
            try database.run("UPDATE chunks SET uploaded = 0")
            // Of all entries, so that it does not tell files from folders.
            try database.run("UPDATE entries SET cloud_content = NULL WHERE cloud_content = 1")
            // Queued again when it is known what the new zone has.
            try database.run("DELETE FROM downloads")
        }
    }

    // MARK: Receiving

    /// Stores the changes together with the token, so an interruption can never skip a page. Entries wait in the inbox
    /// for the open vault; a newer version replaces one that is still waiting.
    ///
    /// Throws `StorageError.wrongVaultKey` for a header of another vault and stores nothing of the page. Returns whether a
    /// thumbnail was replaced by another one.
    @discardableResult
    public func receive(_ page: ReceivedPage) throws -> Bool {
        try database.transaction {
            var hasReplaced = false
            switch page.changes {
            case .catalog(let entries, let header):
                if let header { try noteReceivedHeader(header) }
                for entry in entries { try storeInInbox(entry) }
                try setValue(page.token, of: Self.tokenKey(.catalog))
            case .thumbnails(let thumbnails):
                for (id, sealed) in thumbnails {
                    if try takeThumbnail(sealed, of: id) == .replaced { hasReplaced = true }
                }
                try setValue(page.token, of: Self.tokenKey(.thumbnails))
            }
            return hasReplaced
        }
    }

    /// To be called in a transaction. The version iCloud confirmed last, such as the echo of a save, does not wait in the
    /// inbox: there is nothing to merge, and it would hold back what is sent next while the vault is locked.
    func storeInInbox(_ entry: ReceivedEntry) throws {
        let known = try database.rows(
            """
            UPDATE entries SET system_fields = ? WHERE record_name = ? AND base_sealed = ? AND cloud_content = ?
                AND record_name NOT IN (SELECT record_name FROM inbox)
            RETURNING 1
            """, [.blob(entry.systemFields), .text(entry.name), .blob(entry.sealed), .int(Int64(entry.content))])
        guard known.isEmpty else { return }
        try database.run(
            "INSERT OR REPLACE INTO inbox (record_name, system_fields, sealed, content) VALUES (?, ?, ?, ?)",
            [.text(entry.name), .blob(entry.systemFields), .blob(entry.sealed), .int(Int64(entry.content))])
    }

    // MARK: Sending

    /// Waiting entries in random order, at most `limit` of them with at most `maxBytes` of sealed data together; a larger
    /// entry is returned alone. Without entries that have a newer version in the inbox, which would only conflict, and
    /// without permanent deletions, which only the open vault can prepare. `sequence` skips entries up to that one.
    public func nextEntries(after sequence: Int64 = 0, limit: Int, maxBytes: Int) throws -> [OutgoingRecord] {
        try outgoing(
            """
            SELECT record_name, sequence, sealed, cloud_content, system_fields
            FROM outbox JOIN entries ON record_name = key
            WHERE kind = 'entry' AND operation = 'save' AND key NOT IN (SELECT record_name FROM inbox)
                AND sequence > ?
            ORDER BY sequence LIMIT ?
            """, [.int(sequence), .int(Int64(limit))], maxBytes: maxBytes)
    }

    /// Files whose thumbnail and chunks, all of them from 0, are to be deleted from iCloud. Their tombstones are already
    /// there. `VaultStore.confirmContentRemoval` ends it.
    public func contentToRemove() throws -> [(id: FileID, chunkCount: Int)] {
        try database.rows(
            "SELECT key, chunk_count FROM outbox WHERE kind = 'content' AND operation = 'delete' ORDER BY sequence"
        ).compactMap { row in
            // Without a count it was deleted before the vault could be synchronized.
            guard case .text(let hex) = row[0], let id = FileID(hex: hex), case .int(let count) = row[1] else {
                return nil
            }
            return (id, Int(count))
        }
    }

    /// To be called before the entries are sent. The response may be lost after the server stored them, and only this
    /// tells later that a received version is an own one, on which the entry may have changed since.
    public func willSend(_ records: [OutgoingRecord]) throws {
        try database.transaction {
            for record in records {
                try database.run(
                    """
                    INSERT INTO sent (record_name, sealed) SELECT record_name, ? FROM entries WHERE record_name = ?
                    ON CONFLICT (record_name, sealed) DO NOTHING
                    """, [.blob(record.sealed), .text(record.name)])
            }
        }
    }

    /// To be called when the server has confirmed the record. What was sent becomes the base of later merges; an entry
    /// that changed meanwhile stays queued on top of it.
    public func confirm(_ sent: OutgoingRecord, systemFields: Data) throws {
        try database.transaction { try storeConfirmation(of: sent, systemFields: systemFields) }
    }

    /// To be called in a transaction.
    func storeConfirmation(of sent: OutgoingRecord, systemFields: Data) throws {
        try database.run(
            "UPDATE entries SET base_sealed = ?, system_fields = ?, cloud_content = ? WHERE record_name = ?",
            [
                .blob(sent.sealed), .blob(systemFields), sent.content.map { .int(Int64($0)) } ?? .null,
                .text(sent.name),
            ])
        try database.run("DELETE FROM sent WHERE record_name = ?", [.text(sent.name)])
        // A later change has another `sequence`.
        try database.run("DELETE FROM outbox WHERE sequence = ?", [.int(sent.sequence)])
    }
}

// MARK: - Database

extension SyncStore {
    private static func tokenKey(_ zone: CloudZone) -> String { "token." + zone.rawValue }
    static func idKey(_ zone: CloudZone) -> String { "zone." + zone.rawValue }

    static func data(_ value: SQLValue?) -> Data? {
        if case .blob(let data)? = value { data } else { nil }
    }

    func value(of key: String) throws -> Data? {
        Self.data(try database.rows("SELECT value FROM meta WHERE key = ?", [.text(key)]).first?.first)
    }

    func setValue(_ value: Data, of key: String) throws {
        try database.run("INSERT OR REPLACE INTO meta (key, value) VALUES (?, ?)", [.text(key), .blob(value)])
    }
}
