import Foundation
import SealedSealCore

extension VaultStore {
    /// How many chunks of a file are on this device and how many it has. A folder is `StorageError.itemNotFound`.
    /// Unlike `openContent` it does not count as a use of the content.
    public func chunkCounts(of id: FileID) throws -> (local: Int, total: Int) {
        guard let layout = try storedEntry(id).entry.layout else { throw StorageError.itemNotFound }
        return (try chunks.localIndexes(of: id).filter { $0 < layout.chunkCount }.count, layout.chunkCount)
    }

    /// The readable size of all files in the vault including the trash, and how much of it is on this device.
    public func usage() throws -> (vaultBytes: Int64, localBytes: Int64) {
        let vaultBytes = try catalog().all.reduce(Int64(0)) { $0 + ($1.entry.layout?.plaintextLength ?? 0) }
        let row = try openDatabase().rows("SELECT COALESCE(SUM(size), 0), COUNT(*) FROM chunks").first
        guard case .int(let sealedBytes)? = row?[0], case .int(let count)? = row?[1] else { return (vaultBytes, 0) }
        return (vaultBytes, sealedBytes - count * Int64(ChunkCipher.overhead))
    }
}
