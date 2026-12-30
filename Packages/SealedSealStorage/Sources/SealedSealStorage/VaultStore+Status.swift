import Foundation
import SealedSealCore

extension VaultStore {
    /// How many chunks of a file are on this device and how many it has. A folder is `StorageError.itemNotFound`.
    /// Unlike `openContent` it does not count as a use of the content. Unlike `status(of:)` it looks at the disk, so it
    /// also sees chunks that were lost and not yet missed.
    public func chunkCounts(of id: FileID) throws -> (local: Int, total: Int) {
        guard let layout = try storedEntry(id).entry.layout else { throw StorageError.itemNotFound }
        return (try chunks.localIndexes(of: id).filter { $0 < layout.chunkCount }.count, layout.chunkCount)
    }
}
