import CoreGraphics
import Foundation
import SealedSealCore

// A waiting thumbnail is either a copy, which may only fill an empty place in iCloud, or a choice of the user, which may
// replace another one. `old_thumbnails` keeps the nonces of those known to be replaced, so that none of them comes back.
// See "Thumbnails" in `docs/sync.md`.

/// The values of `choice` in `outbox`.
enum ThumbnailChoice: Int64 {
    case copy, waiting
    /// A request with it may have been stored in iCloud, although no answer came.
    case maybeStored
}

extension VaultStore {
    /// Makes the thumbnail of a video from `frame`, which must be upright. Replaces the one it has, also on the other
    /// devices. Throws `StorageError.itemNotFound` for what is not a video or is in the trash.
    public func setThumbnail(_ frame: CGImage, of id: FileID) async throws {
        try checkIsLive(id, .video)
        guard let image = await SystemThumbnailRenderer.thumbnail(of: frame) else {
            throw StorageError.sourceUnreadable
        }
        // It may have been deleted or locked meanwhile.
        try checkIsLive(id, .video)
        try choose(image, of: id)
    }

    /// Makes the picture of a folder from `image`, which must be upright, or removes it, also on the other devices. It is
    /// stored as the thumbnail of the folder, and nothing says what it was made from. Throws `StorageError.itemNotFound`
    /// for what is not a folder or is in the trash.
    public func setPicture(_ image: CGImage?, ofFolder id: FileID) async throws {
        try checkIsLive(id, .folder)
        guard let image else {
            // A deleted record would not reach the other devices, so an empty picture takes its place.
            if try thumbnail(of: id) != nil { try choose(Data(), of: id) }
            return
        }
        guard let picture = await SystemThumbnailRenderer.folderPicture(of: image) else {
            throw StorageError.sourceUnreadable
        }
        // It may have been deleted or locked meanwhile.
        try checkIsLive(id, .folder)
        try choose(picture, of: id)
    }

    /// Those of the folders that have a picture. Nothing is decrypted: a removed one is known by its length.
    public func foldersWithPicture(among ids: [FileID]) throws -> Set<FileID> {
        let database = try openDatabase()
        return try ids.reduce(into: []) { found, id in
            let rows = try database.rows(
                "SELECT 1 FROM thumbnails WHERE file_id = ? AND length(sealed) > ?",
                [.text(id.hex), .int(Int64(ThumbnailCipher.overhead))])
            if !rows.isEmpty { found.insert(id) }
        }
    }

    private func choose(_ image: Data, of id: FileID) throws {
        let sealed = try ThumbnailCipher(vaultKey: try vaultKey()).seal(image, for: id)
        let database = try openDatabase()
        try database.transaction {
            try OldThumbnails.addCurrent(of: id, orNone: true, in: database)
            try OldThumbnails.replace(with: sealed, of: id, in: database)
            try enqueue(.thumbnail, key: id.hex, .save, in: database)
            try database.run(
                "UPDATE outbox SET choice = ? WHERE kind = 'thumbnail' AND key = ?",
                [.int(ThumbnailChoice.waiting.rawValue), .text(id.hex)])
        }
    }

    private func checkIsLive(_ id: FileID, _ kind: EntryKind) throws {
        guard try storedEntry(id).entry.kind == kind, try !catalog().isInTrash(id) else {
            throw StorageError.itemNotFound
        }
    }
}

/// To be called in a transaction.
enum OldThumbnails {
    /// Its random nonce tells a sealed thumbnail from all others. It follows the version of the format.
    private static func nonce(of sealed: Data) -> SQLValue { .blob(Data(sealed.dropFirst().prefix(12))) }

    static func add(_ sealed: Data, of id: FileID, in database: Database) throws {
        try database.run(
            "INSERT INTO old_thumbnails (file_id, nonce) VALUES (?, ?) ON CONFLICT (file_id, nonce) DO NOTHING",
            [.text(id.hex), nonce(of: sealed)])
    }

    /// With `orNone` an empty nonce stands for no thumbnail, so that `forget` knows about the change.
    static func addCurrent(of id: FileID, orNone: Bool = false, in database: Database) throws {
        let rows = try database.rows("SELECT sealed FROM thumbnails WHERE file_id = ?", [.text(id.hex)])
        if let current = SyncStore.data(rows.first?.first) ?? (orNone ? Data() : nil) {
            try add(current, of: id, in: database)
        }
    }

    static func contain(_ sealed: Data, of id: FileID, in database: Database) throws -> Bool {
        try !database.rows(
            "SELECT 1 FROM old_thumbnails WHERE file_id = ? AND nonce = ?", [.text(id.hex), nonce(of: sealed)]
        ).isEmpty
    }

    static func replace(with sealed: Data, of id: FileID, in database: Database) throws {
        try database.run(
            "INSERT OR REPLACE INTO thumbnails (file_id, sealed) VALUES (?, ?)", [.text(id.hex), .blob(sealed)])
        try database.run(
            "DELETE FROM old_thumbnails WHERE file_id = ? AND nonce = ?", [.text(id.hex), nonce(of: sealed)])
    }

    /// Of a file that is gone. When its thumbnail was ever changed, a save of this device may have reached iCloud after
    /// another device had removed the thumbnail there, so with `removesFromCloud` it is removed once more.
    static func forget(_ id: FileID, removesFromCloud: Bool, in database: Database) throws {
        let changed = try database.rows("DELETE FROM old_thumbnails WHERE file_id = ? RETURNING 1", [.text(id.hex)])
        guard removesFromCloud, !changed.isEmpty else { return }
        try database.run(
            """
            INSERT INTO outbox (kind, key, operation) VALUES ('thumbnail', ?, 'delete')
            ON CONFLICT (kind, key) DO UPDATE SET operation = excluded.operation
            """, [.text(id.hex)])
    }
}

extension SyncStore {
    /// To be called before the thumbnails are sent. Returns the names of the choices sent for the first time.
    public func willSendThumbnails(_ records: [OutgoingRecord]) throws -> Set<String> {
        try database.transaction {
            try records.reduce(into: []) { first, record in
                // A newer choice made meanwhile has another `sequence`.
                let rows = try database.rows(
                    "UPDATE outbox SET choice = ? WHERE sequence = ? AND choice = ? RETURNING 1",
                    [
                        .int(ThumbnailChoice.maybeStored.rawValue), .int(record.sequence),
                        .int(ThumbnailChoice.waiting.rawValue),
                    ])
                if !rows.isEmpty { first.insert(record.name) }
            }
        }
    }

    /// To be called when iCloud certainly stored none of them. `first` is what `willSendThumbnails` returned.
    public func thumbnailsWereNotStored(_ records: [OutgoingRecord], first: Set<String>) throws {
        try database.transaction {
            for record in records where first.contains(record.name) {
                try database.run(
                    "UPDATE outbox SET choice = ? WHERE sequence = ?",
                    [.int(ThumbnailChoice.waiting.rawValue), .int(record.sequence)])
            }
        }
    }

    /// Decides about thumbnails that iCloud has instead of those that were sent. Throws as `confirm`.
    ///
    /// Returns the files whose own thumbnail is still to be saved, over the version in iCloud, and whether another one was
    /// taken from there.
    public func resolveThumbnails(
        _ received: [FileID: Data], ifSuspensionsAre expected: Int? = nil
    ) throws -> (kept: Set<FileID>, hasReplaced: Bool) {
        try database.transaction {
            try Suspensions.check(expected, in: database)
            var result: (kept: Set<FileID>, hasReplaced: Bool) = ([], false)
            for (id, sealed) in received {
                switch try takeThumbnail(sealed, of: id) {
                case .kept: result.kept.insert(id)
                case .replaced: result.hasReplaced = true
                case .same, .added: break
                }
            }
            return result
        }
    }

    enum TakenThumbnail { case same, added, replaced, kept }

    /// Stores a thumbnail from iCloud, unless the own one is to replace it there. To be called in a transaction.
    func takeThumbnail(_ sealed: Data, of id: FileID) throws -> TakenThumbnail {
        let key = SQLValue.text(id.hex)
        let current = Self.data(
            try database.rows("SELECT sealed FROM thumbnails WHERE file_id = ?", [key]).first?.first)
        let waiting = try database.rows(
            "SELECT operation, choice FROM outbox WHERE kind = 'thumbnail' AND key = ?", [key]
        ).first
        // The file is gone.
        if waiting?.first == .text(OutboxOperation.delete.rawValue) { return .same }
        if let waiting, let current, current != sealed {
            let isChoice = waiting[1] == .int(ThumbnailChoice.waiting.rawValue)
            if try isChoice || OldThumbnails.contain(sealed, of: id, in: database) {
                try OldThumbnails.add(sealed, of: id, in: database)
                return .kept
            }
        }
        try database.run("DELETE FROM outbox WHERE kind = 'thumbnail' AND key = ?", [key])
        if current == sealed { return .same }
        try OldThumbnails.addCurrent(of: id, in: database)
        try OldThumbnails.replace(with: sealed, of: id, in: database)
        return current == nil ? .added : .replaced
    }
}
