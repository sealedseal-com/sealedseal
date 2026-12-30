import Foundation
import SealedSealCore

/// Checks chunks that were stored without the key. Used by the open vault and by readers, which work outside its actor.
struct DownloadCheck {
    enum Result {
        /// It is this chunk of this file.
        case valid
        /// It is not on the device any more and waits to be downloaded again.
        case dropped
        /// It was checked before, or was refused for the second time. It stays, and reading it tells what is wrong.
        case kept
    }

    let id: FileID
    let layout: ChunkLayout
    let opener: FileOpener
    let chunks: ChunkStore
    let session: Session

    /// The chunk is read again under the write lock, because it may have been replaced since the caller read it.
    func run(_ index: Int, in database: Database) throws -> Result {
        let key: [SQLValue] = [.text(id.hex), .int(Int64(index))]
        var isRefused = false
        let result = try database.transaction { () -> Result in
            let row = try database.rows("SELECT verified FROM chunks WHERE file_id = ? AND idx = ?", key).first
            guard let row else { return .dropped }
            guard row == [.int(0)] else { return .kept }

            var result = Result.valid
            do {
                _ = try opener.open(chunk: chunks.read(id, index: index), index: index)
            } catch StorageError.contentNotLocal {
                result = .dropped
            } catch let error as CoreError {
                isRefused = StorageError.damage(error, chunk: index) is StorageError
                // A chunk of a newer version of the app would be the same again.
                result = isRefused && !session.wasRefused(index, of: id) ? .dropped : .kept
            }
            guard result == .dropped else {
                try database.run("UPDATE chunks SET verified = 1 WHERE file_id = ? AND idx = ?", key)
                return result
            }
            try database.run("DELETE FROM chunks WHERE file_id = ? AND idx = ?", key)
            // Not `.pinned`, because then a file that is not pinned would leave the queue at the next change of a pin.
            try SyncStore.queueDownload(of: id, layout: layout, priority: .opened, in: database)
            return result
        }
        if isRefused { session.setRefused(index, of: id) }
        // What cannot be removed now is replaced by the download.
        if result == .dropped { try? SyncStore.removeUnrecordedChunk(index, of: id, in: database, chunks: chunks) }
        return result
    }
}
