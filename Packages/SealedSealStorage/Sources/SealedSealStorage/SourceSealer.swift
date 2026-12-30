import Foundation
import SealedSealCore

/// The part of an import that reads the source and seals it, shared with the handoff of a share extension.
///
/// Everything runs outside the actor of a vault, so the vault can be browsed and closed meanwhile.
struct SourceSealer: Sendable {
    let fileSystem: any FileSystem
    let chunkSize: Int
    let sourceAccess: any SourceAccess
    let thumbnails: any ThumbnailRendering
    /// Closing it ends the work.
    let session: Session

    /// Waits without a thread. Cancelling the task and closing the session end the waiting.
    @concurrent
    func beginAccess(
        to source: URL, isInCloud: Bool, phase: @escaping @Sendable (ImportPhase) -> Void
    ) async throws -> AccessedSource {
        if isInCloud { phase(.downloading(nil)) }
        let task = Task { [sourceAccess] in
            try await sourceAccess.begin(source) { phase(.downloading($0)) }
        }
        let closeAction = session.onClose { task.cancel() }
        defer { session.removeCloseAction(closeAction) }
        let result = await withTaskCancellationHandler {
            await task.result
        } onCancel: {
            task.cancel()
        }
        do {
            try session.check()
            try Task.checkCancellation()
        } catch {
            (try? result.get())?.end()
            throw error
        }
        do { return try result.get() } catch {
            // The error of the system contains the path.
            if StorageError.isDiskFull(error) { throw StorageError.diskFull }
            throw isInCloud ? StorageError.sourceDownloadFailed : StorageError.sourceUnreadable
        }
    }

    /// A file without a thumbnail is no error; cancelling the task and closing the session are.
    @concurrent
    func makeThumbnail(
        of source: URL, named name: String, kind: EntryKind, for id: FileID, with cipher: ThumbnailCipher
    ) async throws -> Data? {
        let task = Task { [thumbnails] in await thumbnails.render(source, named: name, kind: kind) }
        let closeAction = session.onClose { task.cancel() }
        defer { session.removeCloseAction(closeAction) }
        let image = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        try session.check()
        try Task.checkCancellation()
        return try image.map { try cipher.seal($0, for: id) }
    }

    func checkFreeSpace(for source: SourceState, at root: URL, isDownloaded: Bool) throws {
        let layout = ChunkLayout(chunkSize: chunkSize, plaintextLength: source.size)
        var needed = source.size + Int64(layout.chunkCount) * Int64(ChunkCipher.overhead)
        if !isDownloaded, source.isOnVolume(of: root) { needed += source.size }
        guard try fileSystem.availableCapacity(at: root) >= needed else { throw StorageError.diskFull }
    }

    /// Passes the sealed chunks to `store` in order. Nothing of the result may be used when this throws.
    @concurrent
    func seal(
        _ source: URL, expecting state: SourceState, with cipher: ChunkCipher,
        reporting reports: ImportReports, store: @Sendable (_ sealed: Data, _ index: Int) throws -> Void
    ) async throws -> (layout: ChunkLayout, chunkSizes: [Int]) {
        reports.phase(.sealing(sourceBytes: state.size))
        let expected = ChunkLayout(chunkSize: chunkSize, plaintextLength: state.size)
        var chunkSizes: [Int] = []
        var sealedBytes: Int64 = 0
        var storingError: (any Error)?
        let layout: ChunkLayout
        do {
            layout = try FileSealer(cipher: cipher, chunkSize: chunkSize).seal(contentsOf: source) { index, sealed in
                do {
                    try Task.checkCancellation()
                    try session.check()
                    // A source that keeps growing would otherwise be read until the disk is full.
                    guard index < expected.chunkCount else { throw StorageError.sourceChanged }
                    try store(sealed, index)
                } catch {
                    storingError = error
                    throw error
                }
                chunkSizes.append(sealed.count)
                sealedBytes += Int64(sealed.count)
                reports.progress(sealedBytes)
            }
        } catch {
            if let storingError { throw storingError }
            if let error = error as? CoreError { throw error }
            // An error of Foundation contains the path.
            throw StorageError.sourceUnreadable
        }
        guard layout == expected, try SourceState(of: source) == state else { throw StorageError.sourceChanged }
        return (layout, chunkSizes)
    }
}

struct ImportReports {
    let progress: @Sendable (Int64) -> Void
    let phase: @Sendable (ImportPhase) -> Void
}

/// What tells that the source changed, or was replaced by another file, while it was being read.
struct SourceState: Equatable {
    let size: Int64
    private let device: dev_t
    private let inode: ino_t
    private let modifiedSeconds: Int
    private let modifiedNanoseconds: Int

    var modificationDate: Date {
        Date(timeIntervalSince1970: TimeInterval(modifiedSeconds) + TimeInterval(modifiedNanoseconds) / 1_000_000_000)
    }

    func isOnVolume(of url: URL) -> Bool {
        var info = stat()
        return stat(url.path, &info) == 0 && info.st_dev == device
    }

    init(of url: URL) throws {
        var info = stat()
        guard url.isFileURL, stat(url.path, &info) == 0 else { throw StorageError.sourceUnreadable }
        guard info.st_mode & S_IFMT == S_IFREG else { throw StorageError.notARegularFile }
        size = Int64(info.st_size)
        device = info.st_dev
        inode = info.st_ino
        modifiedSeconds = info.st_mtimespec.tv_sec
        modifiedNanoseconds = info.st_mtimespec.tv_nsec
    }
}
