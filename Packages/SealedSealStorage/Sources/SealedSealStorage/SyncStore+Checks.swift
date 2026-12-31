import Foundation
import SealedSealCore

/// A file about which iCloud has to be asked what it has.
public struct CheckItem: Sendable, Equatable {
    public let id: FileID
    /// Only the open vault knows that it belongs to the file. Keep it only in memory.
    public let recordName: String
    public let chunkCount: Int
}

/// What iCloud answered about one file.
public struct CheckResult: Sendable, Equatable {
    public let item: CheckItem
    public let missingChunks: Set<Int>
    public let hasEntry: Bool

    public init(item: CheckItem, missingChunks: Set<Int>, hasEntry: Bool) {
        self.item = item
        self.missingChunks = missingChunks
        self.hasEntry = hasEntry
    }
}

/// Stored after content in iCloud was lost, until everything is checked. The raw value is stored in the database.
enum LossState: UInt8 {
    /// The user has yet to decide.
    case lost
    /// The zones exist again, or belong to another account. Every file that is not confirmed must be checked.
    case unchecked
}

/// Counts the suspensions of the confirmations. In the database, because `VaultStore` stores chunks from iCloud over a
/// connection of its own, and only one transaction makes the comparison and the write inseparable.
///
/// All to be called in a transaction.
enum Suspensions {
    private static let key = "suspensions"

    static func count(in database: Database) throws -> Int {
        let rows = try database.rows("SELECT value FROM meta WHERE key = ?", [.text(key)])
        return SyncStore.data(rows.first?.first).flatMap { String(bytes: $0, encoding: .utf8) }.flatMap { Int($0) } ?? 0
    }

    static func add(in database: Database) throws {
        let count = try count(in: database) + 1
        try database.run(
            "INSERT OR REPLACE INTO meta (key, value) VALUES (?, ?)", [.text(key), .blob(Data(String(count).utf8))])
    }

    /// Throws `CancellationError` when the answer to be stored may come from a zone or an account that no longer counts.
    /// `nil` is for an answer that cannot be late.
    static func check(_ expected: Int?, in database: Database) throws {
        if let expected, try count(in: database) != expected { throw CancellationError() }
    }
}

// `contents` with `uploaded = 0` and `checked = 1` means: iCloud has all chunks except those that are on this device with
// `uploaded = 0`. So a file can be completed also by a device that does not have all of it.

extension SyncStore {
    /// Whether everything has to be checked before content is uploaded again.
    public func isCheckDue() throws -> Bool { try VaultStore.lossState(in: database) == .unchecked }

    /// Stores what iCloud has of the files. `suspensions` must be what it was before iCloud was asked, otherwise nothing is
    /// stored and `CancellationError` is thrown: the answer may come from a zone or an account that no longer counts.
    ///
    /// Returns whether something has to be sent now.
    public func finishCheck(_ results: [CheckResult], ifSuspensionsAre expected: Int) throws -> Bool {
        try database.transaction {
            try Suspensions.check(expected, in: database)
            var needsSending = false
            for result in results where try store(result) { needsSending = true }
            return needsSending
        }
    }

    /// To be called when `finishCheck` has got all of `VaultStore.contentsToCheck`.
    public func finishAllChecks(ifSuspensionsAre expected: Int) throws {
        try database.transaction {
            try Suspensions.check(expected, in: database)
            guard try VaultStore.lossState(in: database) == .unchecked else { return }
            try VaultStore.setLossState(nil, in: database)
            // All files have been checked, so these are folders and what was deleted.
            try database.run(
                "UPDATE entries SET cloud_content = 1 WHERE cloud_content IS NULL AND base_sealed IS NOT NULL")
        }
    }

    /// The new identifiers of zones that were lost, after `zoneLost`. From now on everything is checked and sent.
    public func adoptZones(_ ids: [CloudZone: Data]) throws {
        try database.transaction {
            for (zone, id) in ids { try setValue(id, of: Self.idKey(zone)) }
            if try VaultStore.lossState(in: database) == .lost {
                try VaultStore.setLossState(.unchecked, in: database)
            }
        }
    }

    /// Forgets the zones with all that was confirmed in them, by a decision of the user. With `account` the vault belongs
    /// to that one and its next cycle is a first one; without it the vault is only on this device.
    public func leaveCloud(for account: String?) throws {
        try database.transaction {
            try Suspensions.add(in: database)
            for zone in CloudZone.allCases { try drop(zone) }
            try database.run(
                """
                DELETE FROM meta
                WHERE key LIKE 'zone.%' OR key LIKE 'token.%' OR key LIKE 'handover.%' OR key = 'account'
                """)
            try database.run("DELETE FROM outbox WHERE kind = 'header'")
            try leaveCloudHeader(for: account)
            // The rest of the catalog will not arrive.
            if try VaultStore.joiningState(in: database) != nil {
                try setValue(Data([JoiningState.fetched.rawValue]), of: VaultStore.joiningKey)
            }
            try VaultStore.setLossState(account == nil ? nil : .unchecked, in: database)
            if let account { try setValue(Data(account.utf8), of: "account") }
        }
    }

    /// To be called in a transaction.
    private func store(_ result: CheckResult) throws -> Bool {
        let (file, name) = (SQLValue.text(result.item.id.hex), SQLValue.text(result.item.recordName))
        let row = try database.rows(
            """
            SELECT cloud_content, base_sealed IS NULL FROM entries WHERE record_name = ?1
                AND NOT EXISTS (SELECT 1 FROM outbox WHERE kind = 'entry' AND operation = 'delete' AND key = ?1)
            """, [name]
        ).first
        // Deleted meanwhile.
        guard let row else { return false }
        var (cloudContent, isNew) = (row[0], row[1] == .int(1))
        if !result.hasEntry, !isNew {
            try database.run(
                """
                UPDATE entries SET base_sealed = NULL, system_fields = NULL, cloud_content = NULL WHERE record_name = ?
                """, [name])
            try queueEntry(name)
            (cloudContent, isNew) = (.null, true)
        }

        var missing = result.missingChunks
        for chunk in try database.rows("SELECT idx FROM chunks WHERE file_id = ?", [file]) {
            guard case .int(let index) = chunk[0] else { continue }
            let isInCloud = !result.missingChunks.contains(Int(index))
            try database.run(
                "UPDATE chunks SET uploaded = ? WHERE file_id = ? AND idx = ?",
                [.int(isInCloud ? 1 : 0), file, .int(index)])
            missing.remove(Int(index))
        }
        if !missing.isEmpty {
            // Only another device can complete it. The row, also a new one, tells that the content was lost, not that it
            // has yet to be uploaded.
            try storeContent(of: result.item, isUploaded: false, isChecked: false)
            guard cloudContent != .int(0) else { return false }
            try database.run("UPDATE entries SET cloud_content = 0 WHERE record_name = ?", [name])
            try queueEntry(name)
            return true
        }
        // Without a known value the last one stands: a change of it would have been received.
        let isConfirmed = result.missingChunks.isEmpty && !isNew && cloudContent != .int(0)
        try storeContent(of: result.item, isUploaded: isConfirmed, isChecked: true)
        if !isNew, cloudContent == .null {
            try database.run(
                "UPDATE entries SET cloud_content = ? WHERE record_name = ?", [.int(isConfirmed ? 1 : 0), name])
        }
        return !isConfirmed
    }

    /// A new row has no content here, so its last use does not matter until it is opened.
    private func storeContent(of item: CheckItem, isUploaded: Bool, isChecked: Bool) throws {
        try database.run(
            """
            INSERT INTO contents (file_id, chunk_count, uploaded, checked, last_use)
            VALUES (?, ?, ?, ?, 0)
            ON CONFLICT (file_id) DO UPDATE SET uploaded = excluded.uploaded, checked = excluded.checked
            """,
            [
                .text(item.id.hex), .int(Int64(item.chunkCount)), .int(isUploaded ? 1 : 0), .int(isChecked ? 1 : 0),
            ])
        if isUploaded { try Self.forgetCellular(of: item.id, in: database) }
    }

    private func queueEntry(_ name: SQLValue) throws {
        try database.run(
            """
            INSERT INTO outbox (kind, key, operation) VALUES ('entry', ?, 'save')
            ON CONFLICT (kind, key) DO UPDATE SET sequence = excluded.sequence
            """, [name])
    }

    /// Whether each chunk of a row of `contents` with `uploaded = 0` is on this device or in iCloud.
    static let canBeCompleted = """
        (contents.checked = 1
            OR (SELECT COUNT(*) FROM chunks WHERE chunks.file_id = contents.file_id) = contents.chunk_count)
        """

    /// Whether the content in such a row is in iCloud and only its entry has yet to say so.
    static let isCompleteInCloud = """
        (NOT EXISTS (SELECT 1 FROM chunks WHERE chunks.file_id = contents.file_id AND chunks.uploaded = 0)
            AND \(canBeCompleted))
        """

    /// To be called when a chunk that iCloud may not have is no longer on this device.
    static func forgetCheck(of file: SQLValue, in database: Database) throws {
        try database.run("UPDATE contents SET checked = 0 WHERE file_id = ? AND uploaded = 0", [file])
    }
}

// MARK: - What only the open vault knows

extension VaultStore {
    private static let lossKey = "loss"

    static func lossState(in database: Database) throws -> LossState? {
        let rows = try database.rows("SELECT value FROM meta WHERE key = ?", [.text(lossKey)])
        return SyncStore.data(rows.first?.first)?.first.flatMap(LossState.init)
    }

    static func setLossState(_ state: LossState?, in database: Database) throws {
        guard let state else { return try database.run("DELETE FROM meta WHERE key = ?", [.text(lossKey)]) }
        try database.run(
            "INSERT OR REPLACE INTO meta (key, value) VALUES (?, ?)",
            [.text(lossKey), .blob(Data([state.rawValue]))])
    }

    /// Files whose confirmations have to be checked, those the user wants to release first. To be called after
    /// `applyInbox`:
    ///
    /// - confirmed, but the confirmation was suspended;
    /// - confirmed, but another device found that iCloud does not have all of it;
    /// - not confirmed, but another device says that iCloud has it;
    /// - after a loss all that are not confirmed.
    public func contentsToCheck() throws -> [CheckItem] {
        let catalog = try catalog()
        let database = try openDatabase()
        let isAll = try Self.lossState(in: database) == .unchecked
        // Usually nothing, which can be told without the catalog.
        let isNeeded = try database.rows(
            """
            SELECT 1 WHERE EXISTS (SELECT 1 FROM contents WHERE checked = 0)
                OR (EXISTS (SELECT 1 FROM contents WHERE uploaded = 1)
                    AND EXISTS (SELECT 1 FROM entries WHERE cloud_content = 0))
            """)
        guard isAll || !isNeeded.isEmpty else { return [] }

        struct Marks {
            let isUploaded: Bool
            let isChecked: Bool
            let isWaiting: Bool
        }
        var contents: [String: Marks] = [:]
        for row in try database.rows("SELECT file_id, uploaded, checked, release_when_uploaded FROM contents") {
            guard case .text(let hex) = row[0] else { continue }
            contents[hex] = Marks(
                isUploaded: row[1] == .int(1), isChecked: row[2] == .int(1), isWaiting: row[3] == .int(1))
        }
        var cloudContents: [String: SQLValue] = [:]
        for row in try database.rows("SELECT record_name, cloud_content FROM entries") {
            if case .text(let name) = row[0] { cloudContents[name] = row[1] }
        }
        var first: [CheckItem] = []
        var others: [CheckItem] = []
        for stored in catalog.all {
            guard stored.entry.kind != .folder, let layout = stored.entry.layout else { continue }
            let id = stored.entry.id
            let isComplete = cloudContents[stored.recordName] == .int(1)
            let isUnclear =
                if let content = contents[id.hex] {
                    if content.isUploaded {
                        !content.isChecked || cloudContents[stored.recordName] == .int(0)
                    } else {
                        !content.isChecked && (isAll || isComplete)
                    }
                } else {
                    isAll && !isComplete
                }
            guard isUnclear else { continue }
            let item = CheckItem(id: id, recordName: stored.recordName, chunkCount: layout.chunkCount)
            if contents[id.hex]?.isWaiting == true || refusedReleases.contains(id) {
                first.append(item)
            } else {
                others.append(item)
            }
        }
        return first + others
    }

    /// To be called after `SyncStore.finishCheck`: files can be downloaded and released again.
    public func applyChecks() throws {
        refreshDownloads()
        try enforceCacheLimit()
    }
}
