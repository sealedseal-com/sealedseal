import Foundation
import SealedSealCore

/// A source sealed into its staging directory; nothing refers to it yet.
struct PreparedImport: Sendable {
    let id: FileID
    let name: String
    let kind: EntryKind
    let layout: ChunkLayout
    let originalDate: Date
    /// Sizes of the sealed chunks in order.
    let chunkSizes: [Int]
    /// `nil` when none can be made of the file.
    let sealedThumbnail: Data?
    let staging: StagingArea
}

/// What an import does before and while it seals the source.
public enum ImportPhase: Sendable, Equatable {
    /// The source is only in the cloud and is being downloaded. The finished part is from 0 to 1, `nil` if not known.
    case downloading(Double?)
    /// The source is on the device and has this size. A successful import stored it as it is at this moment.
    case sealing(sourceBytes: Int64)
}

private struct ImportReports {
    let progress: @Sendable (Int64) -> Void
    let phase: @Sendable (ImportPhase) -> Void
}

extension VaultStore {
    /// Encrypts a file into the vault. It returns only once the file is durable, so then the original may be deleted.
    /// On any error, cancellation or `close` nothing is added. The source is only ever read.
    ///
    /// `name` replaces the name of the source; its extension decides the kind. A name already used in the folder gets
    /// a number. `progress` gets the number of sealed bytes stored so far and is called outside the actor,
    /// as `phase` is.
    ///
    /// A source that is only in the cloud is downloaded first by the service it belongs to.
    public func importFile(
        at source: URL, named name: String? = nil, into parent: FileID? = nil,
        progress: @escaping @Sendable (_ sealedBytes: Int64) -> Void = { _ in },
        phase: @escaping @Sendable (ImportPhase) -> Void = { _ in }
    ) async throws -> CatalogEntry {
        let name = try CatalogIndex.validatedName(name ?? source.lastPathComponent)
        guard let kind = CatalogCipher.kind(forFilename: name) else { throw StorageError.unsupportedType }
        try checkParent(parent)
        let isInCloud = sourceAccess.isOnlyInCloud(source)
        let found = try SourceState(of: source)
        if isInCloud { try checkFreeSpace(for: found, isDownloaded: false) }
        let access = try await beginAccess(to: source, isInCloud: isInCloud, phase: phase)
        defer { access.end() }
        // Only now, because a download may change the file or put another one in its place.
        let state = try SourceState(of: access.url)
        // The caller may delete the file at `source` after the import, so a file moved from there is not followed:
        // another one may be there now. From here on only `source` is read and compared.
        guard (try? SourceState(of: source)) == state else { throw StorageError.sourceChanged }
        try checkFreeSpace(for: state, isDownloaded: true)
        // Both before sealing, after which the source is checked for changes.
        let originalDate =
            await OriginalDate.read(from: source, named: name, kind: kind, now: now()) ?? state.modificationDate
        let id = FileID()
        let sealedThumbnail = try await makeThumbnail(
            of: source, named: name, kind: kind, for: id, with: ThumbnailCipher(vaultKey: try vaultKey()))

        let cipher = ChunkCipher(key: try vaultKey().fileKey(for: id), fileID: id)
        let staging = try openDatabase().transaction { try chunks.makeStaging() }
        do {
            let (layout, chunkSizes) = try await seal(
                source, expecting: state, with: cipher, into: staging,
                reporting: ImportReports(progress: progress, phase: phase))
            return try store(
                PreparedImport(
                    id: id, name: name, kind: kind, layout: layout, originalDate: originalDate,
                    chunkSizes: chunkSizes, sealedThumbnail: sealedThumbnail, staging: staging),
                into: parent)
        } catch {
            chunks.discard(staging)
            throw error
        }
    }

    /// Waits outside the actor and without a thread. Cancelling the import and closing the vault end the waiting.
    @concurrent
    private nonisolated func beginAccess(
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

    /// Runs outside the actor. A file without a thumbnail is no error; cancelling the import and closing the vault are.
    @concurrent
    private nonisolated func makeThumbnail(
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

    private func checkFreeSpace(for source: SourceState, isDownloaded: Bool) throws {
        let layout = ChunkLayout(chunkSize: chunkSize, plaintextLength: source.size)
        var needed = source.size + Int64(layout.chunkCount) * Int64(ChunkCipher.overhead)
        if !isDownloaded, source.isOnVolume(of: root) { needed += source.size }
        guard try fileSystem.availableCapacity(at: root) >= needed else { throw StorageError.diskFull }
    }

    /// Runs outside the actor, so the vault can be browsed and closed meanwhile.
    @concurrent
    private nonisolated func seal(
        _ source: URL, expecting state: SourceState, with cipher: ChunkCipher, into staging: StagingArea,
        reporting reports: ImportReports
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
                    try chunks.write(sealed, index: index, to: staging)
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

    /// Makes the sealed file part of the vault in one transaction. The files are in place before the rows that refer
    /// to them are committed.
    private func store(_ prepared: PreparedImport, into parent: FileID?) throws -> CatalogEntry {
        try Task.checkCancellation()
        // The folder may have been moved to the trash while the source was being read.
        try checkParent(parent)
        let time = now()
        let entry = CatalogEntry(
            id: prepared.id, parentID: parent, name: try catalog().availableName(for: prepared.name, in: parent),
            kind: prepared.kind, layout: prepared.layout, createdAt: time, modifiedAt: time,
            originalDate: prepared.originalDate)
        let file = SQLValue.text(prepared.id.hex)
        var isAdopted = false
        do {
            try save([StoredEntry(recordName: Self.newRecordName(), entry: entry)]) { database in
                try chunks.adopt(prepared.staging, as: prepared.id)
                isAdopted = true
                try database.run(
                    """
                    INSERT INTO contents (file_id, chunk_count, uploaded, last_use)
                    VALUES (?, ?, 0, (SELECT COALESCE(MAX(last_use), 0) + 1 FROM contents))
                    """, [file, .int(Int64(prepared.layout.chunkCount))])
                for (index, size) in prepared.chunkSizes.enumerated() {
                    try database.run(
                        "INSERT INTO chunks (file_id, idx, size) VALUES (?, ?, ?)",
                        [file, .int(Int64(index)), .int(Int64(size))])
                }
                try enqueue(.content, key: prepared.id.hex, .save, in: database)
                if let sealedThumbnail = prepared.sealedThumbnail {
                    try database.run(
                        "INSERT INTO thumbnails (file_id, sealed) VALUES (?, ?)", [file, .blob(sealedThumbnail)])
                    try enqueue(.thumbnail, key: prepared.id.hex, .save, in: database)
                }
            }
        } catch {
            // What cannot be removed now is removed when the vault is opened again.
            if isAdopted { try? chunks.remove(prepared.id) }
            throw error
        }
        return entry
    }
}

/// What tells that the source changed, or was replaced by another file, while it was being read.
private struct SourceState: Equatable {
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
