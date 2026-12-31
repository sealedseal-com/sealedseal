import Foundation
import SealedSealCore
import SealedSealStorage
import SealedSealSync
import SealedSealUI
import Synchronization

/// The last decrypted chunks of one unlocked session, only in memory. Viewers read in small pieces, and without it
/// every piece would decrypt a whole chunk again.
final class ChunkCache: Sendable {
    private struct Entry {
        let reader: UUID
        let index: Int
        let data: Data
    }

    private struct State {
        var isClosed = false
        var entries: [Entry] = []
    }

    private static let capacity = 2
    private let state = Mutex(State())

    /// Drops everything for good, so that nothing decrypted outlives the lock.
    func close() {
        state.withLock {
            $0.isClosed = true
            $0.entries = []
        }
    }

    func removeAll(of reader: UUID) {
        state.withLock { $0.entries.removeAll { $0.reader == reader } }
    }

    func chunk(_ index: Int, of reader: UUID, decrypt: () throws -> Data) throws -> Data {
        let cached = try state.withLock { state in
            guard !state.isClosed else { throw VaultError.locked }
            guard let position = state.entries.firstIndex(where: { $0.reader == reader && $0.index == index })
            else { return Data?.none }
            // The chunk used last is at the end.
            let entry = state.entries.remove(at: position)
            state.entries.append(entry)
            return entry.data
        }
        if let cached { return cached }
        // Outside the lock, so that a long decryption does not delay locking the vault.
        let data = try decrypt()
        try state.withLock { state in
            guard !state.isClosed else { throw VaultError.locked }
            // Another thread may have read the same chunk meanwhile.
            state.entries.removeAll { $0.reader == reader && $0.index == index }
            state.entries.append(Entry(reader: reader, index: index, data: data))
            if state.entries.count > Self.capacity { state.entries.removeFirst() }
        }
        return data
    }

    func checkOpen() throws {
        try state.withLock { if $0.isClosed { throw VaultError.locked } }
    }

    var count: Int { state.withLock { $0.entries.count } }
    var isEmpty: Bool { state.withLock { $0.entries.isEmpty } }
}

/// Random access for the viewers and for the export. With `engine`, content that is only in iCloud is downloaded first.
final class StoredContentReader: SealedSealUI.ContentReader {
    var entry: CatalogEntry { reader.entry }

    private let reader: SealedSealStorage.ContentReader
    private let cache: ChunkCache
    private let engine: SyncEngine?
    private let id = UUID()

    init(_ reader: SealedSealStorage.ContentReader, cache: ChunkCache, engine: SyncEngine? = nil) {
        self.reader = reader
        self.cache = cache
        self.engine = engine
    }

    deinit {
        cache.removeAll(of: id)
    }

    /// Runs outside the actor of the caller, because decrypting blocks the thread.
    @concurrent
    func read(_ range: Range<Int64>) async throws -> Data {
        try cache.checkOpen()
        guard let layout = entry.layout else { throw VaultError.itemNotFound }
        guard range.lowerBound >= 0, range.upperBound <= layout.plaintextLength else { throw VaultError.invalidRange }
        guard !range.isEmpty else { return Data() }
        try await download(range)
        var result = Data(capacity: range.count)
        let indexes =
            layout.chunkIndex(forOffset: range.lowerBound)...layout.chunkIndex(forOffset: range.upperBound - 1)
        for index in indexes {
            let chunkRange = layout.plaintextRange(ofChunk: index)
            let chunk = try await readChunk(index, chunkRange)
            let part = range.clamped(to: chunkRange)
            let start = chunk.startIndex + Int(part.lowerBound - chunkRange.lowerBound)
            result.append(chunk[start..<start + part.count])
        }
        return result
    }

    /// Downloads the whole content, several chunks at once. Reports each of them, because the progress holds off the lock
    /// for inactivity, and with a slow connection all together take longer than its limit.
    fileprivate func downloadAll(progress: (ExportStep) -> Void) async throws {
        guard engine != nil, let layout = entry.layout else { return }
        guard !reader.missingChunks(in: 0..<layout.plaintextLength).isEmpty else { return }
        progress(.downloading(0))
        var finished = 0
        for start in stride(from: 0, to: layout.chunkCount, by: 8) {
            try await withThrowingTaskGroup { group in
                for index in start..<min(start + 8, layout.chunkCount) {
                    let range = layout.plaintextRange(ofChunk: index)
                    group.addTask {
                        try await self.download(range)
                        return range.count
                    }
                }
                for try await count in group {
                    finished += count
                    progress(.downloading(Double(finished) / Double(max(layout.plaintextLength, 1))))
                }
            }
        }
    }

    private func readChunk(_ index: Int, _ range: Range<Int64>) async throws -> Data {
        func read() throws -> Data {
            try cache.chunk(index, of: id) { try mappingErrors { try reader.read(range) } }
        }
        do { return try read() } catch VaultError.contentNotLocal where engine != nil {
            // The downloaded chunk was wrong and was dropped. The storage does so only once.
            try await download(range)
            return try read()
        }
    }

    /// Returns when all chunks of the range are on this device. Does nothing without `engine`.
    @concurrent
    func download(_ range: Range<Int64>) async throws {
        guard let engine else { return }
        let missing = reader.missingChunks(in: range)
        guard !missing.isEmpty else { return }
        let entry = entry
        try await mappingErrors {
            do {
                try await engine.requestChunks(
                    missing, of: entry.id, priority: entry.kind == .video ? .playback : .opened)
            } catch let error as CloudError {
                // The state of the sync says what is wrong.
                throw error == .offline ? VaultError.notAvailableOffline : .contentNotLocal
            }
        }
    }
}

/// Writes the readable content of one file outside the vault.
///
/// Directly to the target: a temporary copy would be another readable file on the disk, and the sandbox allows
/// nothing next to the chosen file. When the export fails or is cancelled, the unfinished file is removed.
@concurrent
func export(
    _ reader: StoredContentReader, to target: URL, progress: @Sendable (ExportStep) -> Void = { _ in }
) async throws {
    guard let layout = reader.entry.layout else { throw VaultError.itemNotFound }
    // Whole, so that the network cannot end the export in the middle.
    try await reader.downloadAll(progress: progress)
    // Before the target is touched, so that a locked vault or a damaged beginning does not destroy an existing file.
    let first = try await reader.read(layout.plaintextRange(ofChunk: 0))
    let file = open(target.path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
    guard file >= 0 else { throw VaultError(exportErrno: errno) }
    defer { close(file) }
    // Before the first byte, so that the file is never there without it.
    quarantine(target)
    do {
        try Task.checkCancellation()
        try write(first, to: file)
        progress(.writing(1 / Double(max(layout.chunkCount, 1))))
        for index in 1..<max(layout.chunkCount, 1) {
            try Task.checkCancellation()
            try write(try await reader.read(layout.plaintextRange(ofChunk: index)), to: file)
            progress(.writing(Double(index + 1) / Double(layout.chunkCount)))
        }
        guard fsync(file) == 0 else { throw VaultError(exportErrno: errno) }
    } catch {
        unlink(target.path)
        throw error
    }
}

/// Marks the file as downloaded, so that the Mac checks a program or a document before it is opened, as it would have
/// before the import. The system marks new files of an app in a sandbox itself, but maybe not one that is replaced.
///
/// Some volumes cannot keep the mark of any file, so a failure does not stop the export.
private func quarantine(_ target: URL) {
    #if os(macOS)
    guard getxattr(target.path, "com.apple.quarantine", nil, 0, 0, 0) < 0 else { return }
    var values = URLResourceValues()
    values.quarantineProperties = [kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String]
    var target = target
    try? target.setResourceValues(values)
    #endif
}

private func write(_ data: Data, to file: Int32) throws {
    try data.withUnsafeBytes { bytes in
        var written = 0
        while written < bytes.count {
            let count = Darwin.write(file, bytes.baseAddress?.advanced(by: written), bytes.count - written)
            guard count >= 0 else {
                if errno == EINTR { continue }
                throw VaultError(exportErrno: errno)
            }
            written += count
        }
    }
}

extension VaultError {
    fileprivate init(exportErrno code: Int32) {
        self = code == ENOSPC || code == EDQUOT ? .diskFull : .exportFailed
    }
}
