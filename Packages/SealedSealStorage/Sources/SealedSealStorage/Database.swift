import Foundation
import SQLite3

enum SQLValue: Equatable, Sendable {
    case int(Int64)
    case text(String)
    case blob(Data)
    case null
}

/// One SQLite connection. Not Sendable: it is owned by one actor.
///
/// Values are always bound, never put into the SQL text, and the messages of SQLite are never passed on.
final class Database {
    private var handle: OpaquePointer?

    init(url: URL, create: Bool) throws {
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX | SQLITE_OPEN_EXRESCODE
        let code = sqlite3_open_v2(url.path, &handle, create ? flags | SQLITE_OPEN_CREATE : flags, nil)
        do {
            guard code == SQLITE_OK else { throw Self.error(code) }
            try configure()
        } catch {
            close()
            throw error
        }
    }

    deinit {
        close()
    }

    func close() {
        sqlite3_close_v2(handle)
        handle = nil
    }

    /// Runs one statement and ignores the rows it returns.
    func run(_ sql: String, _ values: [SQLValue] = []) throws {
        _ = try rows(sql, values)
    }

    /// Runs one statement and returns all its rows.
    func rows(_ sql: String, _ values: [SQLValue] = []) throws -> [[SQLValue]] {
        guard let handle else { throw StorageError.closed }
        var statement: OpaquePointer?
        try Self.check(sqlite3_prepare_v2(handle, sql, -1, &statement, nil))
        defer { sqlite3_finalize(statement) }

        // SQLite would silently use NULL for a value that is not bound.
        guard sqlite3_bind_parameter_count(statement) == values.count else { throw Self.error(SQLITE_RANGE) }
        for (offset, value) in values.enumerated() {
            try Self.check(Self.bind(value, at: Int32(offset + 1), to: statement))
        }

        var result: [[SQLValue]] = []
        while true {
            let code = sqlite3_step(statement)
            switch code {
            case SQLITE_ROW:
                result.append(try (0..<sqlite3_column_count(statement)).map { try Self.column($0, of: statement) })
            case SQLITE_DONE:
                return result
            default:
                throw Self.error(code)
            }
        }
    }

    /// Runs `body` with the write lock of the database; either all its changes are stored, or none.
    /// Transactions cannot be nested.
    func transaction<T>(_ body: () throws -> T) throws -> T {
        try run("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try run("COMMIT")
            return result
        } catch {
            // After some errors, such as a full disk, SQLite has already rolled back by itself.
            if let handle, sqlite3_get_autocommit(handle) == 0 {
                try? run("ROLLBACK")
            }
            throw error
        }
    }

    private func configure() throws {
        try Self.check(sqlite3_busy_timeout(handle, 5000))
        // SQLite reports a refused change of the journal mode only by returning the old one.
        guard try rows("PRAGMA journal_mode=WAL") == [[.text("wal")]] else { throw Self.error(SQLITE_CANTOPEN) }
        for pragma in [
            "synchronous=FULL", "fullfsync=1", "checkpoint_fullfsync=1", "secure_delete=ON", "temp_store=MEMORY",
            "foreign_keys=ON",
        ] {
            try run("PRAGMA \(pragma)")
        }
    }

    private static func bind(_ value: SQLValue, at index: Int32, to statement: OpaquePointer?) -> Int32 {
        // Makes SQLite copy the bytes before the call returns.
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        switch value {
        case .int(let number):
            return sqlite3_bind_int64(statement, index, number)
        case .text(let text):
            return sqlite3_bind_text64(
                statement, index, text, UInt64(text.utf8.count), transient, UInt8(SQLITE_UTF8))
        case .blob(let data) where data.isEmpty:
            // An empty buffer may have no address, which SQLite would store as NULL.
            return sqlite3_bind_zeroblob(statement, index, 0)
        case .blob(let data):
            return data.withUnsafeBytes {
                sqlite3_bind_blob64(statement, index, $0.baseAddress, UInt64($0.count), transient)
            }
        case .null:
            return sqlite3_bind_null(statement, index)
        }
    }

    private static func column(_ index: Int32, of statement: OpaquePointer?) throws -> SQLValue {
        switch sqlite3_column_type(statement, index) {
        case SQLITE_INTEGER:
            return .int(sqlite3_column_int64(statement, index))
        case SQLITE_NULL:
            return .null
        case SQLITE_BLOB:
            guard let bytes = sqlite3_column_blob(statement, index) else { return .blob(Data()) }
            return .blob(Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, index))))
        default:
            // The schema has no floating-point columns; SQLite would convert such a value to text.
            guard let bytes = sqlite3_column_text(statement, index) else { return .null }
            let count = Int(sqlite3_column_bytes(statement, index))
            guard let text = String(bytes: UnsafeBufferPointer(start: bytes, count: count), encoding: .utf8) else {
                throw error(SQLITE_CORRUPT)
            }
            return .text(text)
        }
    }

    private static func check(_ code: Int32) throws {
        guard code == SQLITE_OK else { throw error(code) }
    }

    private static func error(_ code: Int32) -> StorageError {
        // The low byte of an extended code is the primary one.
        code & 0xff == SQLITE_FULL ? .diskFull : .database(code: code)
    }
}
