import Foundation
import SQLite3
import Testing

@testable import SealedSealStorage

@Suite struct DatabaseTests {
    private let directory: TemporaryDirectory
    private let database: Database

    init() throws {
        directory = try TemporaryDirectory()
        database = try Database(url: directory.databaseURL, create: true)
        try database.run("CREATE TABLE items (id INTEGER PRIMARY KEY, value ANY) STRICT")
    }

    @Test func valuesRoundTrip() throws {
        let values: [SQLValue] = [
            .int(.min), .int(.max), .text("Příliš žluťoučký kůň 🦭"), .text(""), .text("a\0b"),
            .blob(Data()), .blob(Data([0, 1, 255])), .null,
        ]
        for value in values {
            try database.run("INSERT INTO items (value) VALUES (?)", [value])
        }
        #expect(try database.rows("SELECT value FROM items ORDER BY id") == values.map { [$0] })
    }

    @Test func pragmasAreActive() throws {
        let expected: [(String, SQLValue)] = [
            ("journal_mode", .text("wal")), ("synchronous", .int(2)), ("fullfsync", .int(1)),
            ("checkpoint_fullfsync", .int(1)), ("secure_delete", .int(1)), ("temp_store", .int(2)),
            ("foreign_keys", .int(1)), ("busy_timeout", .int(5000)),
        ]
        for (name, value) in expected {
            #expect(try database.value("PRAGMA \(name)") == value, "\(name)")
        }
    }

    @Test func failedTransactionLeavesNothing() throws {
        #expect(throws: TestError.self) {
            try database.transaction {
                try database.run("INSERT INTO items (value) VALUES (1)")
                throw TestError()
            }
        }
        #expect(try database.value("SELECT count(*) FROM items") == .int(0))
    }

    @Test func fullDatabaseReportsDiskFull() throws {
        try database.run("PRAGMA max_page_count=20")
        let blob = SQLValue.blob(Data(repeating: 7, count: 4000))
        #expect(throws: StorageError.diskFull) {
            try database.transaction {
                for _ in 0..<100 {
                    try database.run("INSERT INTO items (value) VALUES (?)", [blob])
                }
            }
        }
        #expect(try database.value("SELECT count(*) FROM items") == .int(0))

        try database.transaction { try database.run("INSERT INTO items (value) VALUES (1)") }
        #expect(try database.value("SELECT count(*) FROM items") == .int(1))
    }

    @Test func errorsDoNotContainValues() throws {
        try database.run("CREATE TABLE names (name TEXT PRIMARY KEY) STRICT")
        try database.run("INSERT INTO names VALUES (?)", [.text("secret-name")])
        let error = #expect(throws: StorageError.self) {
            try database.run("INSERT INTO names VALUES (?)", [.text("secret-name")])
        }
        #expect(error == .database(code: SQLITE_CONSTRAINT | (6 << 8)))  // SQLITE_CONSTRAINT_PRIMARYKEY
        #expect(!"\(String(reflecting: error))".contains("secret-name"))
    }

    @Test func nestedTransactionKeepsTheOuterOne() throws {
        try database.transaction {
            try database.run("INSERT INTO items (value) VALUES (1)")
            #expect(throws: StorageError.self) { try database.transaction {} }
        }
        #expect(try database.value("SELECT count(*) FROM items") == .int(1))
    }

    @Test func missingValueIsRefused() throws {
        #expect(throws: StorageError.database(code: SQLITE_RANGE)) {
            try database.run("INSERT INTO items (value) VALUES (?)")
        }
    }

    @Test func missingDatabaseIsNotCreated() throws {
        let url = directory.url.appending(path: "missing.sqlite")
        #expect(throws: StorageError.self) { try Database(url: url, create: false) }
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func dataSurvivesReopeningAndClosedConnectionRefusesWork() throws {
        try database.run("INSERT INTO items (value) VALUES (1)")
        database.close()
        database.close()
        #expect(throws: StorageError.closed) { try database.rows("SELECT * FROM items") }

        let reopened = try Database(url: directory.databaseURL, create: false)
        #expect(try reopened.value("SELECT value FROM items") == .int(1))
    }
}
