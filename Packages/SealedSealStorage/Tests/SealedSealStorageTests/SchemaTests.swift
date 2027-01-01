import Foundation
import SealedSealCore
import Testing

@testable import SealedSealStorage

@Suite struct SchemaTests {
    private let directory: TemporaryDirectory
    private let database: Database

    init() throws {
        directory = try TemporaryDirectory()
        database = try Database(url: directory.databaseURL, create: true)
    }

    private func tableNames() throws -> [[SQLValue]] {
        try database.rows(
            "SELECT name FROM sqlite_schema WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name")
    }

    @Test func migrationCreatesAllTables() throws {
        try Schema.migrate(database)
        let expected = [
            "chunks", "contents", "downloads", "entries", "inbox", "meta", "modes", "old_thumbnails", "outbox", "sent",
            "thumbnails",
        ]
        #expect(try tableNames() == expected.map { [.text($0)] })
        #expect(try database.value("PRAGMA user_version") == .int(Int64(Schema.version)))
        let strict = try database.value(
            "SELECT count(*) FROM pragma_table_list WHERE strict = 1 AND schema = 'main'")
        #expect(strict == .int(11))
    }

    @Test func migrationIsRepeatable() throws {
        try Schema.migrate(database)
        try database.run("INSERT INTO modes (file_id, mode) VALUES (?, 1)", [.text("ab")])
        try Schema.migrate(database)
        #expect(try database.rows("SELECT file_id FROM modes") == [[.text("ab")]])
    }

    @Test func newerDatabaseIsRefused() throws {
        try database.run("PRAGMA user_version = 7")
        #expect(throws: StorageError.newerDatabase(version: 7)) { try Schema.migrate(database) }
        #expect(try database.value("PRAGMA user_version") == .int(7))
        #expect(try tableNames().isEmpty)
    }

    @Test func removingContentRemovesItsChunks() throws {
        try Schema.migrate(database)
        #expect(throws: StorageError.self) {
            try database.run("INSERT INTO chunks (file_id, idx, size) VALUES ('ab', 0, 10)")
        }
        try database.run("INSERT INTO contents (file_id, chunk_count, uploaded, last_use) VALUES ('ab', 1, 0, 1)")
        try database.run("INSERT INTO chunks (file_id, idx, size) VALUES ('ab', 0, 10)")
        try database.run("DELETE FROM contents WHERE file_id = 'ab'")
        #expect(try database.value("SELECT count(*) FROM chunks") == .int(0))
    }

    @Test func replacedOutboxRowGetsNewSequence() throws {
        try Schema.migrate(database)
        let sql = """
            INSERT INTO outbox (kind, key, operation) VALUES ('entry', 'ab', ?)
            ON CONFLICT (kind, key) DO UPDATE SET sequence = excluded.sequence, operation = excluded.operation
            """
        try database.run(sql, [.text("save")])
        let first = try database.value("SELECT sequence FROM outbox")
        try database.run(sql, [.text("delete")])
        #expect(try database.rows("SELECT operation FROM outbox") == [[.text("delete")]])
        #expect(try database.value("SELECT sequence FROM outbox") != first)
    }

    /// Nothing may be lost even then: the change is refused as a whole.
    @Test func equalSequenceIsRefused() throws {
        try Schema.migrate(database)
        let sql = """
            INSERT INTO outbox (sequence, kind, key, operation) VALUES (5, 'entry', ?, 'save')
            ON CONFLICT (kind, key) DO UPDATE SET sequence = excluded.sequence
            """
        try database.run(sql, [.text("a")])
        #expect(throws: StorageError.self) { try database.run(sql, [.text("b")]) }
        #expect(try database.rows("SELECT key FROM outbox") == [[.text("a")]])
    }

    /// Pairs of an entry and a thumbnail written one after another, as an import did before version 4.
    @Test(arguments: [1, 2, 3]) func migrationForgetsOrder(from version: Int) throws {
        for step in Schema.steps.prefix(version) { for statement in step { try database.run(statement) } }
        try database.run("PRAGMA user_version = \(version)")
        let count = 300
        let names = (0..<count).map { _ in VaultStore.newRecordName() }
        for name in names {
            let file = FileID().hex
            try database.run("INSERT INTO entries (record_name, sealed) VALUES (?, x'02')", [.text(name)])
            try database.run("INSERT INTO thumbnails (file_id, sealed) VALUES (?, x'03')", [.text(file)])
            for (kind, key) in [("entry", name), ("thumbnail", file)] {
                try database.run(
                    "INSERT INTO outbox (kind, key, operation) VALUES (?, ?, 'save')", [.text(kind), .text(key)])
            }
        }
        let before = try database.rows("SELECT kind, key, operation FROM outbox ORDER BY 1, 2")
        let entries = try database.rows("SELECT record_name, sealed FROM entries ORDER BY 1")
        try Schema.migrate(database)

        #expect(try database.rows("SELECT kind, key, operation FROM outbox ORDER BY 1, 2") == before)
        #expect(try database.rows("SELECT record_name, sealed FROM entries ORDER BY 1") == entries)
        try expectNoOrder(of: names)
        // The file does not hold the old tables either. A name is at most in both tables and the index of the sent ones.
        let log = directory.url.appending(path: "catalog.sqlite-wal")
        #expect(try Data(contentsOf: log).isEmpty)
        let file = try Data(contentsOf: directory.databaseURL)
        for name in names.prefix(20) {
            var (found, start) = (0, file.startIndex)
            while let range = file.range(of: Data(name.utf8), in: start..<file.endIndex) {
                (found, start) = (found + 1, range.upperBound)
            }
            // In `entries`, in `outbox` and in its index by `sequence`.
            #expect(found <= 3)
        }
    }

    /// The rows are neither stored nor numbered in the order of `names`.
    private func expectNoOrder(of names: [String]) throws {
        let position = Dictionary(uniqueKeysWithValues: names.enumerated().map { ($1, $0) })
        for sql in [
            "SELECT record_name FROM entries", "SELECT key FROM outbox WHERE kind = 'entry'",
            "SELECT key FROM outbox WHERE kind = 'entry' ORDER BY sequence",
        ] {
            let order = try database.rows(sql).compactMap { row -> Int? in
                if case .text(let name) = row[0] { position[name] } else { nil }
            }
            #expect(order.count == names.count)
            // Half of the neighbours on average, with a deviation under 6 for 300 names.
            let ascending = zip(order, order.dropFirst()).count { $0 < $1 }
            #expect((names.count / 4...names.count * 3 / 4).contains(ascending))
        }
        #expect(throws: StorageError.self) { try database.rows("SELECT rowid FROM entries") }
        #expect(throws: StorageError.self) { try database.rows("SELECT rowid FROM outbox") }
        // A thumbnail does not have a number next to the one of its entry.
        let sequences = try database.rows("SELECT sequence FROM outbox ORDER BY 1").compactMap { row -> Int64? in
            if case .int(let sequence) = row[0] { sequence } else { nil }
        }
        #expect(sequences.allSatisfy { $0 > 0 })
        #expect(zip(sequences, sequences.dropFirst()).allSatisfy { $1 - $0 > 1 })
    }

    // MARK: From version 1

    /// A database of version 1 with 3 entries, 2 pins and 5 rows in the outbox, the last ones deletions.
    private func makeVersionOne() throws {
        for statement in Schema.steps[0] { try database.run(statement) }
        try database.run("PRAGMA user_version = 1")
        try database.run("INSERT INTO meta (key, value) VALUES ('header', x'01')")
        for name in ["a", "b", "c"] {
            try database.run("INSERT INTO entries (record_name, sealed) VALUES (?, x'02')", [.text(name)])
        }
        try database.run("INSERT INTO pins (file_id) VALUES ('f1'), ('f2')")
        try database.run("INSERT INTO contents (file_id, chunk_count, uploaded, last_use) VALUES ('f1', 2, 0, 1)")
        try database.run("INSERT INTO chunks (file_id, idx, size) VALUES ('f1', 0, 10), ('f1', 1, 5)")
        for (kind, key, operation) in [
            ("entry", "a", "save"), ("entry", "x", "save"), ("entry", "b", "save"), ("content", "f1", "save"),
            ("entry", "c", "save"), ("entry", "x", "delete"),
        ] {
            try database.run(
                "INSERT OR REPLACE INTO outbox (kind, key, operation) VALUES (?, ?, ?)",
                [.text(kind), .text(key), .text(operation)])
        }
    }

    private func dump(_ tables: [String]) throws -> [[[SQLValue]]] {
        try tables.map { try database.rows("SELECT * FROM \($0) ORDER BY 1") }
    }

    @Test func versionOneIsMigrated() throws {
        try makeVersionOne()
        let before = try dump(["meta", "thumbnails"])
        try Schema.migrate(database)

        #expect(try dump(["meta", "thumbnails"]) == before)
        #expect(try dump(["modes"]) == [[[.text("f1"), .int(1)], [.text("f2"), .int(1)]]])
        // Nothing is in iCloud yet.
        #expect(
            try database.rows("SELECT * FROM entries")
                == ["a", "b", "c"].map { [.text($0), .blob(Data([2])), .null, .null, .null] })
        #expect(
            try database.rows(
                "SELECT file_id, chunk_count, uploaded, last_use, checked, release_when_uploaded FROM contents")
                == [[.text("f1"), .int(2), .int(0), .int(1), .int(0), .int(0)]])
        #expect(
            try database.rows("SELECT idx, size, uploaded, verified FROM chunks")
                == [[.int(0), .int(10), .int(0), .int(1)], [.int(1), .int(5), .int(0), .int(1)]])
        #expect(
            try database.rows("SELECT kind, key, operation FROM outbox ORDER BY key")
                == ["a", "b", "c"].map { [.text("entry"), .text($0), .text("save")] })
        try database.run("DELETE FROM contents")
        #expect(try database.value("SELECT count(*) FROM chunks") == .int(0))
    }

    @Test func interruptedMigrationLeavesVersionOne() throws {
        try makeVersionOne()
        // Makes the last statement of version 2 fail.
        try #require(Schema.steps[1].last?.contains("CREATE TABLE downloads") == true)
        try database.run("CREATE TABLE downloads (x INTEGER)")
        let tables = ["sqlite_schema", "sqlite_sequence", "meta", "entries", "pins", "contents", "chunks", "outbox"]
        let before = try dump(tables)
        #expect(throws: StorageError.self) { try Schema.migrate(database) }
        #expect(try database.value("PRAGMA user_version") == .int(1))
        #expect(try dump(tables) == before)

        try database.run("DROP TABLE downloads")
        try Schema.migrate(database)
        #expect(try database.value("PRAGMA user_version") == .int(Int64(Schema.version)))
    }

    /// A database of version 2 with state of the sync in it.
    @Test func versionTwoIsMigrated() throws {
        try makeVersionOne()
        for statement in Schema.steps[1] { try database.run(statement) }
        try database.run("PRAGMA user_version = 2")
        try database.run("UPDATE entries SET base_sealed = x'02', system_fields = x'03', cloud_content = 1")
        try database.run("UPDATE chunks SET uploaded = 1 WHERE idx = 0")
        try database.run("INSERT INTO inbox VALUES ('a', x'04', x'05', 1)")
        try database.run("INSERT INTO outbox (kind, key, operation) VALUES ('content', 'f2', 'delete')")
        let tables = ["meta", "entries", "inbox", "thumbnails", "contents", "chunks"]
        let before = try dump(tables)

        try Schema.migrate(database)
        #expect(try database.value("PRAGMA user_version") == .int(Int64(Schema.version)))
        #expect(try dump(tables) == before)
        // Only content to upload leaves the outbox, not its deletion.
        #expect(
            try database.rows("SELECT kind, key, operation FROM outbox ORDER BY 1, 2")
                == [[.text("content"), .text("f2"), .text("delete")]]
                + ["a", "b", "c"].map { [.text("entry"), .text($0), .text("save")] })
        try database.run(
            "INSERT INTO downloads (file_id, chunk_count, chunk_size, priority) VALUES ('f3', 1, 9, 0)")
    }

    /// The fixture was written by the app before version 2, with chunks of 1024 bytes and the password of `TestVault`.
    /// If the sealed formats change before they are frozen, it has to be replaced.
    @Test(arguments: [false, true], [1, 2, 3, 4, 5])
    func oldVaultOpensWithNothingLost(syncOpensFirst: Bool, version: Int) async throws {
        let fixture = try #require(Bundle.module.url(forResource: "Fixtures/vault-schema-1", withExtension: nil))
        let root = directory.url.appending(path: "Vault")
        try FileManager.default.copyItem(at: fixture, to: root)
        for step in 1..<version {
            for statement in Schema.steps[step] { _ = try rows(statement, at: root) }
            _ = try rows("PRAGMA user_version = \(step + 1)", at: root)
        }
        let sealedBefore = try rows("SELECT record_name, sealed FROM entries ORDER BY 1", at: root)
        try #require(sealedBefore.count == 5)

        let header = try #require(try VaultStore.storedHeader(at: root))
        let sync = syncOpensFirst ? try SyncStore(root: root) : nil
        let store = try VaultStore.open(
            at: root, vaultKey: header.unlock(password: TestVault.password), configuration: TestVault.configuration)
        #expect(await store.unreadableEntryCount == 0)
        #expect(try await store.children(of: nil).map(\.name) == ["Photos", "renamed.txt", "Smlouvy"])
        let contracts = try #require(try await store.children(of: nil).last)
        let lease = try #require(try await store.children(of: contracts.id).first)
        let note = try await store.children(of: nil)[1]
        let trashed = try await store.trash()
        #expect(trashed.map(\.name) == ["old.txt"])
        let status = try await store.status(of: contracts.id)
        #expect((status.mode, status.source) == (.alwaysOffline, .own))

        // The content the fixture was made of.
        for (entry, length, seed) in [(lease, 5000, 1), (note, 100, 2), (trashed[0], 300, 3)] {
            let expected = Data((0..<length).map { UInt8(truncatingIfNeeded: $0 * 7 + $0 / 256 + seed) })
            #expect(try await store.openContent(entry.id).read(0..<Int64(length)) == expected)
        }

        #expect(try rows("SELECT record_name, sealed FROM entries ORDER BY 1", at: root) == sealedBefore)
        // All 5 entries wait to be sent.
        let waiting = try await (sync ?? SyncStore(root: root)).nextEntries(limit: 200, maxBytes: 1_000_000)
        #expect(waiting.count == 5)
        #expect(Set(waiting.map(\.sealed)).count == 5)
        #expect(try rows("SELECT 1 FROM outbox WHERE operation = 'delete'", at: root).isEmpty)
        _ = try await store.rename(note.id, to: "again.txt")
        #expect(try rows("SELECT count(*) FROM outbox WHERE kind = 'entry'", at: root) == [[.int(5)]])
        await store.close()
    }

    private func rows(_ sql: String, at root: URL) throws -> [[SQLValue]] {
        let database = try Database(url: root.appending(path: "catalog.sqlite"), create: false)
        defer { database.close() }
        return try database.rows(sql)
    }
}
