import Foundation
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
        let expected = ["chunks", "contents", "entries", "meta", "outbox", "pins", "thumbnails"]
        #expect(try tableNames() == expected.map { [.text($0)] })
        #expect(try database.value("PRAGMA user_version") == .int(1))
        let strict = try database.value(
            "SELECT count(*) FROM pragma_table_list WHERE strict = 1 AND schema = 'main'")
        #expect(strict == .int(7))
    }

    @Test func migrationIsRepeatable() throws {
        try Schema.migrate(database)
        try database.run("INSERT INTO pins (file_id) VALUES (?)", [.text("ab")])
        try Schema.migrate(database)
        #expect(try database.rows("SELECT file_id FROM pins") == [[.text("ab")]])
    }

    @Test func newerDatabaseIsRefused() throws {
        try database.run("PRAGMA user_version = 2")
        #expect(throws: StorageError.newerDatabase(version: 2)) { try Schema.migrate(database) }
        #expect(try database.value("PRAGMA user_version") == .int(2))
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
        let sql = "INSERT OR REPLACE INTO outbox (kind, key, operation) VALUES ('entry', 'ab', ?)"
        try database.run(sql, [.text("save")])
        try database.run(sql, [.text("delete")])
        #expect(try database.rows("SELECT sequence, operation FROM outbox") == [[.int(2), .text("delete")]])
        // Even after the queue is emptied, a sequence is never used again.
        try database.run("DELETE FROM outbox")
        try database.run(sql, [.text("save")])
        #expect(try database.value("SELECT sequence FROM outbox") == .int(3))
    }
}
