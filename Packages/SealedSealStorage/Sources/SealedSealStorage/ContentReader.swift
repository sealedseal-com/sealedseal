import Foundation
import SealedSealCore

/// Random access to the content of one file, decrypted only into memory.
///
/// It works outside the actor and can be used from several threads at once. After `VaultStore.close` every read throws
/// `StorageError.closed`.
public final class ContentReader: Sendable {
    /// The entry as it was when the content was opened.
    public let entry: CatalogEntry

    private let layout: ChunkLayout
    private let session: Session
    private let token: UUID
    private let chunks: ChunkStore

    init(entry: CatalogEntry, layout: ChunkLayout, opener: FileOpener, session: Session, chunks: ChunkStore) throws {
        self.entry = entry
        self.layout = layout
        self.session = session
        self.chunks = chunks
        token = try session.register(entry.id, opener)
    }

    deinit {
        session.release(token)
    }

    /// Reads and decrypts only the chunks the range touches. It blocks the calling thread.
    ///
    /// Throws `StorageError.contentNotLocal` with all chunks of the range that are not on this device,
    /// `StorageError.contentDamaged` for a chunk that was changed, `CoreError.unsupportedVersion` for one written by
    /// a newer version of the app, and `CoreError.malformed` for a range outside the file.
    public func read(_ range: Range<Int64>) throws -> Data {
        let opener = try session.opener(token)
        guard range.lowerBound >= 0, range.upperBound <= layout.plaintextLength else { throw CoreError.malformed }
        let missing = try findMissingChunks(in: range)
        guard missing.isEmpty else { throw StorageError.contentNotLocal(chunks: missing) }

        var current = 0
        let data: Data
        do {
            data = try opener.read(range: range) { index in
                current = index
                try session.check()
                return try chunks.read(entry.id, index: index)
            }
        } catch let error as CoreError {
            throw StorageError.damage(error, chunk: current)
        }
        // The vault may have been closed while the last chunk was being decrypted.
        try session.check()
        return data
    }

    /// The chunks of the range that are not on this device. The part of the range outside the file is ignored.
    /// Empty also when the disk cannot be read; `read` then throws the reason.
    public func missingChunks(in range: Range<Int64>) -> [Int] {
        (try? findMissingChunks(in: range)) ?? []
    }

    private func findMissingChunks(in range: Range<Int64>) throws -> [Int] {
        let range = range.clamped(to: 0..<layout.plaintextLength)
        guard !range.isEmpty else { return [] }
        let needed = layout.chunkIndex(forOffset: range.lowerBound)...layout.chunkIndex(forOffset: range.upperBound - 1)
        // Not the whole directory: a large file has many thousands of chunks and is read one by one.
        return try needed.filter { try !chunks.isLocal($0, of: entry.id) }
    }
}

extension StorageError {
    /// The error for a chunk the core refused. A newer version of the format is not a damage and stays as it is.
    static func damage(_ error: CoreError, chunk: Int) -> any Error {
        switch error {
        case .authenticationFailed, .malformed: StorageError.contentDamaged(chunk: chunk)
        default: error
        }
    }
}
