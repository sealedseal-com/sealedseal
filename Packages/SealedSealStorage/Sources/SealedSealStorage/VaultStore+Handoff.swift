import Foundation
import SealedSealCore

/// What `VaultStore.takeOverHandoff` did.
public struct HandoffReport: Sendable, Equatable {
    /// The new files of the vault.
    public internal(set) var added: [CatalogEntry] = []
    /// One for each file that stays where it was, because it could not be taken over.
    public internal(set) var problems: [HandoffProblem] = []
}

public enum HandoffProblem: Error, Equatable {
    /// Written by a newer version of the app.
    case newerVersion
    case damaged
    /// Another attempt may succeed.
    case failed(StorageError)
}

extension VaultStore {
    /// Longer than any time between creating a directory and locking it.
    private static let abandonedStagingAge: TimeInterval = 3600

    /// Takes the files that `HandoffWriter` left for this vault into its root. `container` is the one of the writer.
    ///
    /// A file is removed from the container only after it is durable in the vault, and taken over at most once even when
    /// it could not be removed. A file that cannot be taken over stays there and is reported. After an error, which means
    /// a cancellation, a closed vault or an unreadable container, the files taken over before it stay in the vault.
    /// Two calls at once add no file twice, but one may report a file the other has just removed.
    public func takeOverHandoff(from container: URL) async throws -> HandoffReport {
        guard let header = try Self.header(in: openDatabase()) else { throw StorageError.vaultNotFound }
        let folder = HandoffFolder(container: container, vaultID: header.vaultID)
        // Only a cleanup, which must not prevent the rest.
        try? folder.store(fileSystem).removeStaging(before: now().addingTimeInterval(-Self.abandonedStagingAge))

        var report = HandoffReport()
        let names = try handoffNames(in: folder.ready)
        guard !names.isEmpty else { return report }
        let deleted = try deletedFiles()
        for name in names {
            do {
                let item = folder.ready.appending(path: name, directoryHint: .isDirectory)
                if let entry = try await takeOver(item, deleted: deleted) { report.added.append(entry) }
            } catch let problem as HandoffProblem {
                report.problems.append(problem)
            } catch let error as StorageError where error != .closed {
                report.problems.append(.failed(error))
            }
        }
        return report
    }

    /// Returns `nil` when only the rest of a file taken over earlier was removed.
    private func takeOver(_ item: URL, deleted: Set<FileID>) async throws -> CatalogEntry? {
        try session.check()
        try Task.checkCancellation()
        guard let entry = try handoffEntry(in: item) else {
            // The entry is removed first, so this is what was left of a finished one.
            try? fileSystem.remove(item)
            return nil
        }
        // Before the content is checked, because a part of it may be removed already.
        guard try !isInVault(entry.id), !deleted.contains(entry.id) else {
            removeHandoff(item)
            return nil
        }
        guard let layout = entry.layout else { throw HandoffProblem.damaged }
        let chunkSizes = try handoffChunkSizes(in: item, layout: layout)
        let sealedThumbnail = try handoffThumbnail(in: item, of: entry.id)
        let staging = try openDatabase().transaction { try chunks.makeStaging() }
        do {
            try await copyChunks(from: HandoffFolder.chunks(in: item), sizes: chunkSizes, to: staging)
            // Another call may have been quicker, and the file may be deleted already. No suspension until the commit.
            guard try !isInVault(entry.id), try !deletedFiles().contains(entry.id) else {
                chunks.discard(staging)
                return nil
            }
            let added = try store(
                PreparedImport(
                    id: entry.id, name: entry.name, kind: entry.kind, layout: layout,
                    originalDate: entry.originalDate ?? entry.createdAt, chunkSizes: chunkSizes,
                    sealedThumbnail: sealedThumbnail, staging: staging),
                into: nil)
            removeHandoff(item)
            return added
        } catch {
            chunks.discard(staging)
            throw error
        }
    }

    // MARK: Reading the container

    /// The directories named as `HandoffWriter` names them; no container is the same as an empty one.
    private func handoffNames(in ready: URL) throws -> [String] {
        do {
            return try fileSystem.names(in: ready).filter { UUID(uuidString: $0)?.uuidString.lowercased() == $0 }
                .sorted()
        } catch StorageError.io(errno: ENOENT) {
            return []
        }
    }

    private func handoffEntry(in item: URL) throws -> CatalogEntry? {
        guard let sealed = try read(HandoffFolder.entry(in: item)) else { return nil }
        let entry: CatalogEntry
        do {
            entry = try CatalogCipher(vaultKey: try vaultKey()).open(sealed, recordName: item.lastPathComponent)
        } catch CoreError.unsupportedVersion {
            throw HandoffProblem.newerVersion
        } catch is CoreError {
            throw HandoffProblem.damaged
        }
        guard entry.parentID == nil, entry.trashedAt == nil, entry.deletedAt == nil,
            (try? CatalogIndex.validatedName(entry.name)) == entry.name,
            CatalogCipher.kind(forFilename: entry.name) == entry.kind
        else { throw HandoffProblem.damaged }
        return entry
    }

    /// The sizes of the sealed chunks, if exactly those the layout needs are there.
    private func handoffChunkSizes(in item: URL, layout: ChunkLayout) throws -> [Int] {
        let directory = HandoffFolder.chunks(in: item)
        let names: [String]
        do { names = try fileSystem.names(in: directory) } catch StorageError.io(errno: ENOENT) {
            throw HandoffProblem.damaged
        }
        guard names.count == layout.chunkCount else { throw HandoffProblem.damaged }
        return try (0..<layout.chunkCount).map { index in
            let range = layout.plaintextRange(ofChunk: index)
            let expected = range.upperBound - range.lowerBound + Int64(ChunkCipher.overhead)
            var info = stat()
            guard lstat(directory.appending(path: String(index)).path, &info) == 0,
                info.st_mode & S_IFMT == S_IFREG, Int64(info.st_size) == expected
            else { throw HandoffProblem.damaged }
            return Int(expected)
        }
    }

    /// A damaged thumbnail is left out, as when none can be made.
    private func handoffThumbnail(in item: URL, of id: FileID) throws -> Data? {
        guard let sealed = try read(HandoffFolder.thumbnail(in: item)) else { return nil }
        let cipher = ThumbnailCipher(vaultKey: try vaultKey())
        return (try? cipher.open(sealed, for: id)) == nil ? nil : sealed
    }

    private func read(_ file: URL) throws -> Data? {
        do { return try fileSystem.read(file) } catch StorageError.io(errno: ENOENT) { return nil }
    }

    /// Runs outside the actor, because the content may have to be really copied. It is never moved: until the commit
    /// the container holds the only copy that a cleanup of the vault does not remove.
    @concurrent
    private nonisolated func copyChunks(from source: URL, sizes: [Int], to staging: StagingArea) async throws {
        var isSpaceChecked = false
        for index in sizes.indices {
            try session.check()
            try Task.checkCancellation()
            let (file, target) = (
                source.appending(path: String(index)), staging.directory.appending(path: String(index))
            )
            if try fileSystem.clone(file, to: target) { continue }
            if !isSpaceChecked {
                let needed = sizes[index...].reduce(Int64(0)) { $0 + Int64($1) }
                guard try fileSystem.availableCapacity(at: root) >= needed else { throw StorageError.diskFull }
                isSpaceChecked = true
            }
            try fileSystem.copy(file, to: target)
        }
    }

    // MARK: What is in the vault

    private func isInVault(_ id: FileID) throws -> Bool {
        if try catalog()[id] != nil { return true }
        return try !openDatabase().rows("SELECT 1 FROM contents WHERE file_id = ?", [.text(id.hex)]).isEmpty
    }

    /// Files deleted permanently. Without them a file that could not be removed from the container would come back.
    private func deletedFiles() throws -> Set<FileID> {
        let cipher = CatalogCipher(vaultKey: try vaultKey())
        let live = Set(try catalog().all.map(\.recordName))
        var deleted: Set<FileID> = []
        for row in try openDatabase().rows("SELECT record_name, sealed FROM entries") {
            guard case .text(let name) = row[0], case .blob(let sealed) = row[1], !live.contains(name),
                let entry = try? cipher.open(sealed, recordName: name)
            else { continue }
            deleted.insert(entry.id)
        }
        return deleted
    }

    /// The entry goes first: a directory without it is never taken for a file again. What stays is removed next time.
    private func removeHandoff(_ item: URL) {
        guard (try? fileSystem.remove(HandoffFolder.entry(in: item))) != nil else { return }
        try? fileSystem.remove(item)
    }
}
