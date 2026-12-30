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
        let sealer = SourceSealer(
            fileSystem: fileSystem, chunkSize: chunkSize, sourceAccess: sourceAccess, thumbnails: thumbnails,
            session: session)
        let isInCloud = sourceAccess.isOnlyInCloud(source)
        let found = try SourceState(of: source)
        if isInCloud { try sealer.checkFreeSpace(for: found, at: root, isDownloaded: false) }
        let access = try await sealer.beginAccess(to: source, isInCloud: isInCloud, phase: phase)
        defer { access.end() }
        // Only now, because a download may change the file or put another one in its place.
        let state = try SourceState(of: access.url)
        // The caller may delete the file at `source` after the import, so a file moved from there is not followed:
        // another one may be there now. From here on only `source` is read and compared.
        guard (try? SourceState(of: source)) == state else { throw StorageError.sourceChanged }
        try sealer.checkFreeSpace(for: state, at: root, isDownloaded: true)
        // Both before sealing, after which the source is checked for changes.
        let originalDate =
            await OriginalDate.read(from: source, named: name, kind: kind, now: now()) ?? state.modificationDate
        let id = FileID()
        let sealedThumbnail = try await sealer.makeThumbnail(
            of: source, named: name, kind: kind, for: id, with: ThumbnailCipher(vaultKey: try vaultKey()))

        let cipher = ChunkCipher(key: try vaultKey().fileKey(for: id), fileID: id)
        let staging = try openDatabase().transaction { try chunks.makeStaging() }
        do {
            let (layout, chunkSizes) = try await sealer.seal(
                source, expecting: state, with: cipher,
                reporting: ImportReports(progress: progress, phase: phase)
            ) { [chunks] sealed, index in try chunks.write(sealed, index: index, to: staging) }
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
