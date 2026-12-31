import Foundation
import SealedSealCore

/// Large files wait for Wi-Fi, except those the user allowed. The exception is stored by the identifier of the content and
/// says nothing about the entry it belongs to.
extension SyncStore {
    private static let cellularPrefix = "cellular."

    /// Until the upload of each file is finished. Files that do not wait for an upload are skipped.
    public func allowCellular(for ids: [FileID]) throws {
        try database.transaction {
            for id in ids {
                let isWaiting = try !database.rows(
                    "SELECT 1 FROM contents WHERE file_id = ? AND uploaded = 0", [.text(id.hex)]
                ).isEmpty
                if isWaiting { try setValue(Data(), of: Self.cellularPrefix + id.hex) }
            }
        }
    }

    /// To be called in the transaction that ends the upload or removes the content.
    static func forgetCellular(of id: FileID, in database: Database) throws {
        try database.run("DELETE FROM meta WHERE key = ?", [.text(cellularPrefix + id.hex)])
    }

    /// Files with content of more than `limit` bytes that wait to be uploaded, without those allowed over cellular data.
    /// Each with the sealed bytes that wait. `ids` limits the question to some files.
    public func filesForWiFi(over limit: Int64, among ids: Set<FileID>? = nil) throws -> [FileID: Int64] {
        let list = (ids ?? []).map { "\"\($0.hex)\"" }.joined(separator: ",")
        // Only the last chunk may be shorter, so one that is only in iCloud counts as any other here. When only the last one
        // is here, nothing says how long the others are, and they count as those of every import.
        let longest = "MAX(CASE WHEN idx < chunk_count - 1 THEN size END)"
        let usual = ChunkLayout.defaultChunkSize + ChunkCipher.overhead
        let rows = try database.rows(
            """
            SELECT file_id, SUM(CASE WHEN chunks.uploaded = 0 THEN size ELSE 0 END) AS rest
            FROM contents JOIN chunks USING (file_id)
            WHERE contents.uploaded = 0 AND \(Self.canBeCompleted)
                AND \(ids == nil ? "? IS NOT NULL" : "file_id IN (SELECT value FROM json_each(?))")
                AND NOT EXISTS (SELECT 1 FROM meta WHERE key = '\(Self.cellularPrefix)' || file_id)
            GROUP BY file_id
            HAVING rest > 0
                AND SUM(size) + (chunk_count - COUNT(*)) * COALESCE(\(longest), \(usual))
                    - chunk_count * \(ChunkCipher.overhead) > ?
            """, [.text("[\(list)]"), .int(limit)])
        return rows.reduce(into: [:]) { files, row in
            if case .text(let hex) = row[0], let id = FileID(hex: hex), case .int(let rest) = row[1] {
                files[id] = rest
            }
        }
    }
}
