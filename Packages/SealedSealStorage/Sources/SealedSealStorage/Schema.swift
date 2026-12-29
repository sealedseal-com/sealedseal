/// Tables of the local database. File identifiers are hex text; everything readable is sealed by the core.
enum Schema {
    static let version = 1

    /// Brings the database to the current version. A database of a newer version of the app stays unchanged.
    static func migrate(_ database: Database) throws {
        try database.transaction {
            // Read under the write lock, so that two processes cannot migrate at once.
            guard case .int(let stored)? = try database.rows("PRAGMA user_version").first?.first else { return }
            guard stored <= version else { throw StorageError.newerDatabase(version: Int(stored)) }
            guard stored < version else { return }
            for statement in version1 {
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
}
