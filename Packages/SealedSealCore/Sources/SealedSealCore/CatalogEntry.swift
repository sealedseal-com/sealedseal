import CryptoKit
import Foundation

/// The raw values are part of the format and must not change.
public enum EntryKind: String, Codable, Sendable {
    case folder, photo, video, pdf, text
}

/// One file or folder in the catalog. The property names are part of the format and must not change.
public struct CatalogEntry: Codable, Equatable, Sendable {
    public var id: FileID
    /// The folder the entry is in; `nil` at the top level.
    public var parentID: FileID?
    public var name: String
    public var kind: EntryKind
    /// How the content is split into chunks; always `nil` for a folder.
    public var layout: ChunkLayout?
    public var createdAt: Date
    public var modifiedAt: Date
    /// When the photo was taken or the document made, before it was added to the vault. Always `nil` for a folder and
    /// for an entry stored before this property existed.
    public var originalDate: Date?
    /// When the entry was moved to the trash; `nil` when it is not there.
    public var trashedAt: Date?
    /// When the item was permanently deleted; `nil` for an existing item and for an entry stored before this property
    /// existed. A deleted item keeps only what `tombstone(at:)` leaves.
    public var deletedAt: Date?

    public init(
        id: FileID, parentID: FileID?, name: String, kind: EntryKind, layout: ChunkLayout?,
        createdAt: Date, modifiedAt: Date, originalDate: Date? = nil, trashedAt: Date? = nil,
        deletedAt: Date? = nil
    ) {
        self.id = id
        self.parentID = parentID
        self.name = name
        self.kind = kind
        self.layout = layout
        self.createdAt = createdAt
        self.modifiedAt = modifiedAt
        self.originalDate = originalDate
        self.trashedAt = trashedAt
        self.deletedAt = deletedAt
    }

    /// What stays of the entry after a permanent deletion, so that the item does not come back from another device.
    ///
    /// Without the name, the original date and the time of trashing. The layout stays because it says how many chunks
    /// there are to delete, the parent because it says which items were deleted together.
    public func tombstone(at time: Date) -> CatalogEntry {
        CatalogEntry(
            id: id, parentID: parentID, name: "", kind: kind, layout: layout,
            createdAt: createdAt, modifiedAt: time, deletedAt: time)
    }

    fileprivate var isValid: Bool {
        if kind == .folder { return layout == nil && originalDate == nil }
        return layout?.isValid ?? true
    }
}

/// Encrypts and authenticates catalog entries with AES-256-GCM and the catalog key.
///
/// Sealed entry: `version (1) ‖ nonce (12) ‖ ciphertext ‖ tag (16)`. The plaintext is JSON with sorted keys
/// and dates as seconds since 1970. Authenticated data: ASCII `sealedseal/v1/catalog/` ‖ UTF-8 `recordName`.
public struct CatalogCipher: Sendable {
    private static let formatVersion: UInt8 = 1
    /// The number of bytes a sealed entry is longer than its plaintext.
    private static let overhead = 29

    private let key: SymmetricKey

    public init(vaultKey: VaultKey) {
        key = vaultKey.catalogKey()
    }

    /// `recordName` is the random identifier of the record the entry is stored in; it opens only with the same one.
    /// A date may be rounded by less than a microsecond.
    public func seal(_ entry: CatalogEntry, recordName: String) throws -> Data {
        guard entry.isValid else { throw CoreError.malformed }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        encoder.dateEncodingStrategy = .secondsSince1970
        // The original error can quote the content of the entry.
        guard let plaintext = try? encoder.encode(entry) else { throw CoreError.malformed }

        // Without an explicit nonce CryptoKit generates a random one.
        let box = try AES.GCM.seal(plaintext, using: key, authenticating: authenticatedData(recordName: recordName))
        var sealed = Data(capacity: plaintext.count + Self.overhead)
        sealed.append(Self.formatVersion)
        sealed.append(contentsOf: box.nonce)
        sealed.append(box.ciphertext)
        sealed.append(box.tag)
        return sealed
    }

    public func open(_ sealed: Data, recordName: String) throws -> CatalogEntry {
        guard sealed.count >= Self.overhead, let version = sealed.first else { throw CoreError.malformed }
        guard version == Self.formatVersion else { throw CoreError.unsupportedVersion(version) }
        let plaintext: Data
        do {
            let box = try AES.GCM.SealedBox(combined: sealed.dropFirst())
            plaintext = try AES.GCM.open(box, using: key, authenticating: authenticatedData(recordName: recordName))
        } catch {
            throw CoreError.authenticationFailed
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        // The original error can quote the content of the entry.
        guard let entry = try? decoder.decode(CatalogEntry.self, from: plaintext), entry.isValid else {
            throw CoreError.malformed
        }
        return entry
    }

    /// The kind of a supported file by its extension, `nil` for any other file.
    public static func kind(forFilename name: String) -> EntryKind? {
        switch (name as NSString).pathExtension.lowercased() {
        case "jpg", "jpeg", "heic": .photo
        case "mp4", "mov": .video
        case "pdf": .pdf
        case "txt": .text
        default: nil
        }
    }

    private func authenticatedData(recordName: String) -> Data {
        Data("sealedseal/v1/catalog/".utf8) + Data(recordName.utf8)
    }
}
