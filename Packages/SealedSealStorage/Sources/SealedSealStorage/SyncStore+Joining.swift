import Foundation
import SealedSealCore

/// How far the first fetch of a vault from iCloud is. The raw value is stored in the database.
enum JoiningState: UInt8 {
    case fetching
    /// Everything is on this device; the open vault has yet to apply the last entries.
    case fetched
}

extension SyncStore {
    /// How many items have arrived, `nil` unless the vault was joined and its first fetch is not complete.
    public func joinedItemCount() throws -> Int? {
        guard try VaultStore.joiningState(in: database) == .fetching else { return nil }
        let rows = try database.rows(
            "SELECT COUNT(*) FROM (SELECT record_name FROM entries UNION SELECT record_name FROM inbox)")
        guard case .int(let count)? = rows.first?.first else { return 0 }
        return Int(count)
    }

    /// To be called after the last page. The next `applyInbox` then shows also items whose folder does not exist.
    public func finishFetchingJoinedVault() throws {
        try database.transaction {
            guard try VaultStore.joiningState(in: database) != nil else { return }
            try setValue(Data([JoiningState.fetched.rawValue]), of: VaultStore.joiningKey)
        }
    }

    /// To be called when the account turns out to have another vault. Unless this one was already accepted there, it goes
    /// back to the state before its first cycle and drops what it received of the other one.
    public func rejectFirstSync() throws {
        try database.transaction {
            guard try !database.rows("SELECT 1 FROM outbox WHERE kind = 'header'").isEmpty else { return }
            try database.run("DELETE FROM meta WHERE key LIKE 'zone.%' OR key LIKE 'token.%'")
            try database.run("DELETE FROM inbox")
            try forgetCloudHeader()
        }
    }

    public func vaultID() throws -> UUID? { try VaultStore.header(in: database)?.vaultID }
}

extension VaultStore {
    static let joiningKey = "joining"

    /// Whether the vault belongs to an account in iCloud. Needs no key. Only for a vault that has a header.
    public static func isSynchronized(at root: URL) throws -> Bool {
        let database = try openDatabase(at: root)
        defer { database.close() }
        return try isSynchronized(database)
    }

    static func isSynchronized(_ database: Database) throws -> Bool {
        try !database.rows("SELECT 1 FROM meta WHERE key = 'account'").isEmpty
    }

    /// An account alone is not enough: it may have another vault. From the first cycle on the header may be there.
    static func isHeaderSynchronized(in database: Database) throws -> Bool {
        try !database.rows("SELECT 1 FROM meta WHERE key = ? OR key LIKE 'zone.%'", [.text(joiningKey)]).isEmpty
    }

    static func joiningState(in database: Database) throws -> JoiningState? {
        let rows = try database.rows("SELECT value FROM meta WHERE key = ?", [.text(joiningKey)])
        return SyncStore.data(rows.first?.first)?.first.flatMap(JoiningState.init)
    }

    /// In the transaction that creates the vault, so that it can never stay without its account.
    static func startJoining(_ account: String, in database: Database) throws {
        try database.run(
            "INSERT INTO meta (key, value) VALUES ('account', ?), (?, ?)",
            [.blob(Data(account.utf8)), .text(joiningKey), .blob(Data([JoiningState.fetching.rawValue]))])
    }

    static func finishJoining(in database: Database) throws {
        try database.run("DELETE FROM meta WHERE key = ?", [.text(joiningKey)])
    }
}
