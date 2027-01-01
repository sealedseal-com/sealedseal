import Foundation
import SealedSealCore

extension VaultStore {
    /// Also finds items in the trash.
    public func item(_ id: FileID) throws -> CatalogEntry {
        try storedEntry(id).entry
    }

    /// The thumbnail of a file or the picture of a folder as JPEG, also when the content is not on this device or the item
    /// is in the trash.
    ///
    /// `nil` when there is none, it was removed or it cannot be opened, because the catalog must stay browsable.
    public func thumbnail(of id: FileID) throws -> Data? {
        let cipher = ThumbnailCipher(vaultKey: try vaultKey())
        let rows = try openDatabase().rows("SELECT sealed FROM thumbnails WHERE file_id = ?", [.text(id.hex)])
        guard case .blob(let sealed)? = rows.first?.first else { return nil }
        guard let image = try? cipher.open(sealed, for: id), !image.isEmpty else { return nil }
        return image
    }

    /// Sorted by name, `nil` for the root. Without items in the trash; a folder in the trash is empty.
    public func children(of folder: FileID?) throws -> [CatalogEntry] {
        if let folder { try checkIsFolder(folder) }
        return try catalog().children(of: folder)
    }

    /// The folders above the item, the root first, without the item itself.
    public func path(to id: FileID) throws -> [CatalogEntry] {
        _ = try storedEntry(id)
        return try catalog().ancestors(of: id).reversed()
    }

    /// A name already used in the folder gets a number.
    public func createFolder(named name: String, in parent: FileID?) throws -> CatalogEntry {
        let name = try CatalogIndex.validatedName(name)
        try checkParent(parent)
        let time = now()
        let folder = CatalogEntry(
            id: FileID(), parentID: parent, name: try catalog().availableName(for: name, in: parent),
            kind: .folder, layout: nil, createdAt: time, modifiedAt: time)
        try save([StoredEntry(recordName: Self.newRecordName(), entry: folder)]) { _ in }
        return folder
    }

    /// Does not change the kind and allows a name that a sibling already has.
    public func rename(_ id: FileID, to name: String) throws -> CatalogEntry {
        let stored = try storedEntry(id)
        let name = try CatalogIndex.validatedName(name)
        // Compared as bytes, because `==` ignores the Unicode form.
        guard !name.utf8.elementsEqual(stored.entry.name.utf8) else { return stored.entry }
        return try update(stored) { $0.name = name }
    }

    public func move(_ id: FileID, into parent: FileID?) throws -> CatalogEntry {
        let stored = try storedEntry(id)
        try catalog().checkMove(id, into: parent)
        guard stored.entry.parentID != parent else { return stored.entry }
        let moved = try renewingUse { try update(stored) { $0.parentID = parent } }
        // The item may have left a folder that kept it.
        applyCacheLimit()
        refreshDownloadsOfModes()
        return moved
    }

    /// The name of the record in iCloud that describes the item. The database does not tell it, so keep it only in memory.
    public func recordName(of id: FileID) throws -> String {
        try storedEntry(id).recordName
    }

    // MARK: For the extensions

    func storedEntry(_ id: FileID) throws -> StoredEntry {
        guard let stored = try catalog()[id] else { throw StorageError.itemNotFound }
        return stored
    }

    /// Whether something can be added to the folder; a folder in the trash is `.itemNotFound`.
    func checkParent(_ parent: FileID?) throws {
        guard let parent else { return try session.check() }
        try checkIsFolder(parent)
        guard try !catalog().isInTrash(parent) else { throw StorageError.itemNotFound }
    }

    /// Changes one entry and its `modifiedAt`, by which concurrent changes on two devices are resolved.
    func update(_ stored: StoredEntry, _ change: (inout CatalogEntry) -> Void) throws -> CatalogEntry {
        var stored = stored
        change(&stored.entry)
        stored.entry.markModified(at: now())
        try save([stored]) { _ in }
        return stored.entry
    }

    /// Random, so it tells nothing about the entry; later also the name of the CloudKit record.
    static func newRecordName() -> String { UUID().uuidString.lowercased() }

    private func checkIsFolder(_ id: FileID) throws {
        guard try storedEntry(id).entry.kind == .folder else { throw StorageError.notAFolder }
    }
}
