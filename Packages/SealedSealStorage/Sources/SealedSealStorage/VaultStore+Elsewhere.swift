import SealedSealCore

/// A file that another device has yet to upload whole.
public struct UploadElsewhere: Sendable {
    public let id: FileID
    /// The user can see the file or a folder it is in.
    public let isShown: Bool
    let layout: ChunkLayout

    public var chunkCount: Int { layout.chunkCount }

    /// The sealed size of some of its chunks.
    public func bytes(of chunks: Set<Int>) -> Int64 { chunks.reduce(0) { $0 + layout.sealedSize(ofChunk: $1) } }
}

extension VaultStore {
    /// The files with the state `notUploadedYet` or `uploadingElsewhere`, without those in the trash. `shown` are the files
    /// and folders the user can see. Changes nothing.
    public func uploadsElsewhere(shown: Set<FileID>) throws -> [UploadElsewhere] {
        let database = try openDatabase()
        let rows = try database.rows("SELECT record_name FROM entries WHERE cloud_content = 0")
        // Usually none, which can be told without the catalog.
        guard !rows.isEmpty else { return [] }
        let names = Set(rows.compactMap { row in if case .text(let name) = row[0] { name } else { nil } })
        let catalog = try catalog()
        let files = catalog.all.filter {
            $0.entry.kind != .folder && names.contains($0.recordName) && !catalog.isInTrash($0.entry.id)
        }
        // Of what is here, or was, this device knows more than how much another one has sent.
        let contents = try Self.localContents(in: database, of: files.map(\.entry.id))
        let known = Set(contents.filter { !$0.isUploaded || $0.chunkCount > 0 }.map(\.id))
        return files.compactMap { file in
            let id = file.entry.id
            guard let layout = file.entry.layout, !known.contains(id) else { return nil }
            let isShown = shown.contains(id) || catalog.ancestors(of: id).contains { shown.contains($0.id) }
            return UploadElsewhere(id: id, isShown: isShown, layout: layout)
        }
    }
}
