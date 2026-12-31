import Foundation
import SealedSealCore

/// How the content of a file, or of everything in a folder, is kept on this device. Not synchronized. The raw values are
/// stored in the database.
public enum StorageMode: Int64, Sendable {
    /// What is here stays while there is room, or always with `StorageConfiguration.keepEverythingLocal`.
    case automatic
    /// All of it is downloaded and stays.
    case alwaysOffline
    /// Removed once it is safely in iCloud and nobody reads it.
    case alwaysOnline
}

/// Where the mode of an item comes from.
public enum ModeSource: Sendable, Equatable {
    /// No mode is set on the item or above it, so it is automatic.
    case device
    case own
    /// The nearest folder above the item with a mode.
    case folder(FileID)
}

/// The modes the user has set: the one of the item itself wins, then the one of the nearest folder.
struct StorageModes {
    private let own: [FileID: StorageMode]

    init(in database: Database) throws {
        let rows = try database.rows("SELECT file_id, mode FROM modes")
        own = rows.reduce(into: [:]) { result, row in
            guard case .text(let hex) = row[0], let id = FileID(hex: hex), case .int(let mode) = row[1] else { return }
            result[id] = StorageMode(rawValue: mode)
        }
    }

    var isEmpty: Bool { own.isEmpty }

    /// Whether the mode is set on any item.
    func contains(_ mode: StorageMode) -> Bool { own.values.contains(mode) }

    /// Nothing is kept offline in the trash, but what should not be here is not downloaded because of it either.
    func resolve(_ id: FileID, in catalog: CatalogIndex) -> (mode: StorageMode, source: ModeSource) {
        guard !own.isEmpty, let found = nearest([id] + catalog.ancestors(of: id).map(\.id)) else {
            return (.automatic, .device)
        }
        if found.mode == .alwaysOffline, catalog.isInTrash(id) { return (.automatic, .device) }
        return (found.mode, found.id == id ? .own : .folder(found.id))
    }

    /// What the item would have without a mode of its own, also in the trash.
    func inherited(by id: FileID, in catalog: CatalogIndex) -> StorageMode {
        nearest(catalog.ancestors(of: id).map(\.id))?.mode ?? .automatic
    }

    /// `nil` when it cannot be told, because the entry of the item or of a folder above it could not be opened; such
    /// content is not removed automatically. `isComplete` says that all entries were opened. A missing folder was then
    /// deleted, on this or another device, and its mode does not count.
    func knownMode(of id: FileID, in catalog: CatalogIndex, isComplete: Bool) -> StorageMode? {
        guard let entry = catalog[id]?.entry else { return nil }
        let (mode, source) = resolve(id, in: catalog)
        guard source == .device, !isComplete, !own.isEmpty, !catalog.isInTrash(id),
            let parent = (catalog.ancestors(of: id).last ?? entry).parentID, catalog[parent] == nil
        else { return mode }
        return nil
    }

    /// The items inside the folder, at any depth, with a mode of their own.
    func items(in folder: FileID, of catalog: CatalogIndex) -> [FileID] {
        own.keys.filter { id in catalog.ancestors(of: id).contains { $0.id == folder } }
    }

    private func nearest(_ path: [FileID]) -> (id: FileID, mode: StorageMode)? {
        for id in path { if let mode = own[id] { return (id, mode) } }
        return nil
    }
}

extension VaultStore {
    /// Sets the mode of the item. A folder gives it to everything that is in it, whose own modes are removed, also when the
    /// folder already had the mode, and to what will be in it. An item inside can get another mode afterwards.
    ///
    /// Nothing is refused: content that is not safely in iCloud stays until it is, also when it should be
    /// always online.
    ///
    /// Content that was kept offline and now is automatic stays and counts as opened just now. Its running download
    /// stops and the downloaded part stays.
    public func setMode(_ mode: StorageMode, of id: FileID) throws {
        let isFolder = try storedEntry(id).entry.kind == .folder
        let catalog = try catalog()
        let database = try openDatabase()
        try renewingUse {
            try database.transaction {
                let modes = try StorageModes(in: database)
                if isFolder {
                    for item in modes.items(in: id, of: catalog) {
                        try database.run("DELETE FROM modes WHERE file_id = ?", [.text(item.hex)])
                    }
                }
                // Automatic is the default, so it is stored only against the mode of a folder.
                if mode == .automatic, modes.inherited(by: id, in: catalog) == .automatic {
                    try database.run("DELETE FROM modes WHERE file_id = ?", [.text(id.hex)])
                } else {
                    try database.run(
                        "INSERT OR REPLACE INTO modes (file_id, mode) VALUES (?, ?)",
                        [.text(id.hex), .int(mode.rawValue)])
                }
            }
        }
        applyCacheLimit()
        refreshDownloads()
    }

    /// Runs a change of the modes or of the folder tree. Content it stops keeping offline counts as opened just now, in
    /// the order in which it was used, because until now its last use did not matter. Also after an error, when a part of the
    /// change may be stored.
    func renewingUse<T>(_ change: () throws -> T) throws -> T {
        let before = try offlineContents()
        defer { if !before.isEmpty { try? renewUse(of: before) } }
        return try change()
    }

    /// Those of the files that are not kept offline any more.
    private func renewUse(of files: [FileID]) throws {
        let kept = Set(try offlineContents())
        let left = files.filter { !kept.contains($0) }
        guard !left.isEmpty else { return }
        let database = try openDatabase()
        try database.transaction {
            guard case .int(var last)? = try database.rows("SELECT MAX(last_use) FROM contents").first?.first else {
                return
            }
            for id in left {
                last += 1
                try database.run("UPDATE contents SET last_use = ? WHERE file_id = ?", [.int(last), .text(id.hex)])
            }
        }
    }

    /// From the least recently used one.
    private func offlineContents() throws -> [FileID] {
        let database = try openDatabase()
        let modes = try StorageModes(in: database)
        guard modes.contains(.alwaysOffline) else { return [] }
        let catalog = try catalog()
        return try database.rows("SELECT file_id FROM contents ORDER BY last_use").compactMap { row in
            guard case .text(let hex) = row[0], let id = FileID(hex: hex),
                modes.resolve(id, in: catalog).mode == .alwaysOffline
            else { return nil }
            return id
        }
    }
}
