/// Tables of the local database. File identifiers are hex text; everything readable is sealed by the core.
enum Schema {
    static var version: Int { steps.count }

    /// The statements leading from each version to the next one. A released step never changes.
    static let steps = [version1, version2, version3]

    /// Brings the database to the current version. A database of a newer version of the app stays unchanged.
    static func migrate(_ database: Database) throws {
        try database.transaction {
            // Read under the write lock, so that two processes cannot migrate at once.
            guard case .int(let stored)? = try database.rows("PRAGMA user_version").first?.first else { return }
            guard stored <= version else { throw StorageError.newerDatabase(version: Int(stored)) }
            guard stored < version else { return }
            for statement in steps[Int(stored)...].joined() {
                try database.run(statement)
            }
            try database.run("PRAGMA user_version = \(version)")
        }
    }

    private static let version1 = [
        """
        CREATE TABLE meta (
            key TEXT NOT NULL PRIMARY KEY,
            value BLOB NOT NULL
        ) STRICT
        """,
        """
        CREATE TABLE entries (
            record_name TEXT NOT NULL PRIMARY KEY,
            sealed BLOB NOT NULL
        ) STRICT
        """,
        """
        CREATE TABLE thumbnails (
            file_id TEXT NOT NULL PRIMARY KEY,
            sealed BLOB NOT NULL
        ) STRICT
        """,
        // last_use is a growing counter, not a time.
        """
        CREATE TABLE contents (
            file_id TEXT NOT NULL PRIMARY KEY,
            chunk_count INTEGER NOT NULL,
            uploaded INTEGER NOT NULL CHECK (uploaded IN (0, 1)),
            last_use INTEGER NOT NULL
        ) STRICT
        """,
        """
        CREATE TABLE chunks (
            file_id TEXT NOT NULL REFERENCES contents (file_id) ON DELETE CASCADE,
            idx INTEGER NOT NULL,
            size INTEGER NOT NULL,
            PRIMARY KEY (file_id, idx)
        ) STRICT
        """,
        """
        CREATE TABLE pins (
            file_id TEXT NOT NULL PRIMARY KEY
        ) STRICT
        """,
        // AUTOINCREMENT never reuses a sequence, so a replaced row can be told from the original one.
        """
        CREATE TABLE outbox (
            sequence INTEGER PRIMARY KEY AUTOINCREMENT,
            kind TEXT NOT NULL CHECK (kind IN ('entry', 'thumbnail', 'content')),
            key TEXT NOT NULL,
            operation TEXT NOT NULL CHECK (operation IN ('save', 'delete')),
            UNIQUE (kind, key)
        ) STRICT
        """,
    ]

    /// The state of the sync. The database must not tell which records belong together: neither which entry describes
    /// which file, nor whether an entry is a folder.
    private static let version2 = [
        // The version iCloud confirmed last; NULL for an entry that is not there.
        "ALTER TABLE entries ADD COLUMN base_sealed BLOB",
        "ALTER TABLE entries ADD COLUMN system_fields BLOB",
        "ALTER TABLE entries ADD COLUMN cloud_content INTEGER CHECK (cloud_content IN (0, 1, 2))",
        // Whether the confirmation in `uploaded` holds now.
        "ALTER TABLE contents ADD COLUMN checked INTEGER NOT NULL DEFAULT 0 CHECK (checked IN (0, 1))",
        """
        ALTER TABLE contents ADD COLUMN release_when_uploaded INTEGER NOT NULL DEFAULT 0
            CHECK (release_when_uploaded IN (0, 1))
        """,
        "ALTER TABLE chunks ADD COLUMN uploaded INTEGER NOT NULL DEFAULT 0 CHECK (uploaded IN (0, 1))",
        // 0 for a chunk downloaded without the key, until it is checked.
        "ALTER TABLE chunks ADD COLUMN verified INTEGER NOT NULL DEFAULT 1 CHECK (verified IN (0, 1))",
        // Received entries wait here for the key. `system_fields` is NULL when the zone of the record was lost since.
        """
        CREATE TABLE inbox (
            record_name TEXT NOT NULL PRIMARY KEY,
            system_fields BLOB,
            sealed BLOB NOT NULL,
            content INTEGER NOT NULL CHECK (content IN (0, 1, 2))
        ) STRICT
        """,
        // A `CHECK` cannot be changed, so the table is made again.
        "ALTER TABLE outbox RENAME TO outbox1",
        """
        CREATE TABLE outbox (
            sequence INTEGER PRIMARY KEY AUTOINCREMENT,
            kind TEXT NOT NULL CHECK (kind IN ('header', 'entry', 'thumbnail', 'content')),
            key TEXT NOT NULL,
            operation TEXT NOT NULL CHECK (operation IN ('save', 'delete')),
            chunk_count INTEGER,
            UNIQUE (kind, key)
        ) STRICT
        """,
        // Nothing was sent before this version, so there is nothing to delete in iCloud.
        """
        INSERT INTO outbox (sequence, kind, key, operation)
        SELECT sequence, kind, key, operation FROM outbox1 WHERE operation = 'save'
        """,
        // The counter of AUTOINCREMENT may be higher than any row.
        "DELETE FROM sqlite_sequence WHERE name = 'outbox'",
        """
        INSERT INTO sqlite_sequence (name, seq)
        SELECT 'outbox', seq FROM sqlite_sequence WHERE name = 'outbox1'
        """,
        "DROP TABLE outbox1",
        """
        CREATE TABLE downloads (
            sequence INTEGER PRIMARY KEY AUTOINCREMENT,
            file_id TEXT NOT NULL UNIQUE,
            chunk_count INTEGER NOT NULL,
            priority INTEGER NOT NULL
        ) STRICT
        """,
    ]

    /// The queues of transfers.
    private static let version3 = [
        // The upload queue is read from `contents`. These rows stood right after the entry of the same file.
        "DELETE FROM outbox WHERE kind = 'content' AND operation = 'save'",
        // The size before sealing. The default is never used, the table was empty until now.
        "ALTER TABLE downloads ADD COLUMN chunk_size INTEGER NOT NULL DEFAULT 0",
        // Few chunks wait to be checked, so they are found without reading the others.
        "CREATE INDEX unverified_chunks ON chunks (file_id, idx) WHERE verified = 0",
    ]
}
