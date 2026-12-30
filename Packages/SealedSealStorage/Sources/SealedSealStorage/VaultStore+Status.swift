import Foundation
import SealedSealCore

/// Where the content of an item is. For a folder the first of the states up to `downloading` that applies to any file in
/// it, otherwise one by the sum of its files; without files in the trash.
public enum ItemState: Sendable, Equatable {
    /// Neither in iCloud nor complete on this device: a damage the user must see.
    case missing
    /// Never 100: only the confirmation of iCloud ends the upload.
    case uploading(percent: Int)
    case waitingForUpload
    /// As `waitingForUpload` in a vault that does not synchronize.
    case onlyOnThisDevice
    /// Another device has yet to upload it.
    case notUploadedYet
    case downloading(percent: Int)
    /// These three are also in iCloud.
    case onDevice
    /// The share by size, from 1 to 99.
    case partial(percent: Int)
    case inCloudOnly
}

/// Why an item is kept on this device. Pins do not count in the trash.
public enum PinState: Sendable, Equatable {
    case none
    case own
    /// By the nearest pinned folder it is in, also when it has its own pin.
    case byFolder(FileID)
    /// By `StorageConfiguration.keepEverythingLocal`.
    case everything
}

public struct ItemStatus: Sendable, Equatable {
    public let state: ItemState
    public let pin: PinState

    public var isPinned: Bool { pin != .none }

    public var isWaitingForUpload: Bool {
        switch state {
        case .uploading, .waitingForUpload, .onlyOnThisDevice: true
        default: false
        }
    }
}

/// How much of some files was transferred or is on this device, in sealed bytes.
private struct TransferSum {
    private var done = 0.0
    private var total = 0.0

    /// `running` is the finished part of the chunks being transferred, in chunks.
    mutating func add(_ bytes: Int64, running: Double?, of layout: ChunkLayout) {
        done += Double(bytes) + (running ?? 0) * Double(layout.chunkSize + ChunkCipher.overhead)
        total += Double(layout.plaintextLength) + Double(layout.chunkCount * ChunkCipher.overhead)
    }

    var percent: Int { total > 0 ? min(max(Int(done * 100 / total), 0), 99) : 0 }
}

extension ChunkLayout {
    fileprivate func sealedSize(ofChunk index: Int) -> Int64 {
        Int64(plaintextRange(ofChunk: index).count + ChunkCipher.overhead)
    }
}

/// What applies to any of the files, and their sums.
private struct StatusSummary {
    private var (isMissing, isUploading, isWaiting, isNotUploaded, isDownloading) = (false, false, false, false, false)
    private var (uploads, downloads) = (TransferSum(), TransferSum())
    private var (localChunks, totalChunks) = (0, 0)
    private var local = TransferSum()

    /// `here` is what is on this device, which may be less than `content` knows.
    /// `cloudContent` is `cloud_content` of a file that is not complete in iCloud, needed only when it is not complete here.
    mutating func add(
        _ content: LocalContent?, here: (chunkCount: Int, bytes: Int64), layout: ChunkLayout, cloudContent: SQLValue?,
        transfer: (running: Double?, isQueued: Bool)
    ) {
        localChunks += here.chunkCount
        totalChunks += layout.chunkCount
        local.add(here.bytes, running: nil, of: layout)
        let isComplete = here.chunkCount >= layout.chunkCount
        if let content, !content.isUploaded {
            // Nothing can complete it, so not even a part is only `.partial`. Unless iCloud has the rest.
            guard isComplete || content.isChecked else { return isMissing = true }
            uploads.add(content.confirmedBytes, running: transfer.running, of: layout)
            if transfer.running == nil { isWaiting = true } else { isUploading = true }
        } else if !isComplete {
            if let cloudContent {
                if cloudContent == .int(0), here.chunkCount == 0 { isNotUploaded = true } else { isMissing = true }
            } else if transfer.running != nil || transfer.isQueued {
                isDownloading = true
                downloads.add(content?.bytes ?? 0, running: transfer.running, of: layout)
            }
        }
    }

    func state(isSynchronized: Bool) -> ItemState {
        if isMissing { return .missing }
        if isUploading { return .uploading(percent: uploads.percent) }
        if isWaiting { return isSynchronized ? .waitingForUpload : .onlyOnThisDevice }
        if isNotUploaded { return .notUploadedYet }
        if isDownloading { return .downloading(percent: downloads.percent) }
        if localChunks == totalChunks { return .onDevice }
        return localChunks == 0 ? .inCloudOnly : .partial(percent: max(local.percent, 1))
    }
}

extension VaultStore {
    /// `transfers` has the files whose chunks are being uploaded or downloaded right now, each with the finished part of
    /// these chunks added up: 1.5 for three chunks in the middle. The storage does not know about them.
    ///
    /// For a file it looks also at the disk, so it sees chunks that were lost and not yet missed. For a folder it does not.
    public func status(of id: FileID, transfers: [FileID: Double] = [:]) throws -> ItemStatus {
        let stored = try storedEntry(id)
        let catalog = try catalog()
        let database = try openDatabase()
        let isFolder = stored.entry.kind == .folder
        guard isFolder || stored.entry.layout != nil else { throw StorageError.itemNotFound }

        let pin = Self.pinState(of: id, configuration, pins: try Self.pins(in: database), in: catalog)
        let items = isFolder ? catalog.descendants(of: id, includingTrash: false) : [stored]
        let files = items.filter { $0.entry.kind != .folder }
        let contents = try Self.localContents(in: database, of: files.lazy.map(\.entry.id))
        let contentByID = Dictionary(uniqueKeysWithValues: contents.map { ($0.id, $0) })
        let downloading = Self.filter("file_id", files.lazy.map(\.entry.id.hex))
        let queued = Set(
            try database.rows("SELECT file_id FROM downloads WHERE \(downloading.sql)", downloading.values).map(\.first)
        )
        // Read only when needed: usually everything is on this device or complete in iCloud.
        var unfinished: [String: SQLValue]?

        var summary = StatusSummary()
        for file in files {
            guard let layout = file.entry.layout else { continue }
            let id = file.entry.id
            let content = contentByID[id]
            var (chunkCount, bytes) = (content?.chunkCount ?? 0, content?.bytes ?? 0)
            if !isFolder, chunkCount > 0 {
                let indexes = try chunks.localIndexes(of: id).filter { $0 < layout.chunkCount }
                chunkCount = min(chunkCount, indexes.count)
                bytes = min(bytes, indexes.reduce(0) { $0 + layout.sealedSize(ofChunk: $1) })
            }
            if chunkCount < layout.chunkCount, content?.isUploaded ?? true, unfinished == nil {
                unfinished = try Self.unfinishedInCloud(files, in: database)
            }
            summary.add(
                content, here: (chunkCount, bytes), layout: layout,
                cloudContent: unfinished?[file.recordName],
                transfer: (transfers[id], queued.contains(.text(id.hex))))
        }
        // What was removed from iCloud waits for the user, not for an upload.
        let isSynchronized = try Self.isSynchronized(database) && Self.lossState(in: database) != .lost
        return ItemStatus(state: summary.state(isSynchronized: isSynchronized), pin: pin)
    }

    /// The files whose status is `missing`, by name. Without those in the trash.
    public func itemsWithMissingContent() throws -> [CatalogEntry] {
        try incompleteFiles().filter(\.isMissing).map(\.entry).sorted { $0.name < $1.name }
    }

    /// The number of files that are not complete on this device, although iCloud or another device has or may yet
    /// upload the rest. Without `itemsWithMissingContent` and those in the trash.
    public func incompleteFileCount() throws -> Int {
        try incompleteFiles().count { !$0.isMissing }
    }

    /// Only by the database, not by the disk.
    private func incompleteFiles() throws -> [(entry: CatalogEntry, isMissing: Bool)] {
        let catalog = try catalog()
        let database = try openDatabase()
        let files = catalog.all.filter { $0.entry.kind != .folder && !catalog.isInTrash($0.entry.id) }
        let contents = try Self.localContents(in: database)
        let contentByID = Dictionary(uniqueKeysWithValues: contents.map { ($0.id, $0) })
        let unfinished = try Self.unfinishedInCloud(files, in: database)
        return files.compactMap { file in
            let content = contentByID[file.entry.id]
            let chunkCount = content?.chunkCount ?? 0
            guard let layout = file.entry.layout, chunkCount < layout.chunkCount else { return nil }
            var summary = StatusSummary()
            summary.add(
                content, here: (chunkCount, content?.bytes ?? 0), layout: layout,
                cloudContent: unfinished[file.recordName],
                transfer: (nil, false))
            return (file.entry, summary.state(isSynchronized: true) == .missing)
        }
    }

    /// How many chunks of a file are on this device and how many it has. A folder is `StorageError.itemNotFound`.
    /// Unlike `openContent` it does not count as a use of the content. It looks at the disk, so it also sees chunks that
    /// were lost and not yet missed.
    public func chunkCounts(of id: FileID) throws -> (local: Int, total: Int) {
        guard let layout = try storedEntry(id).entry.layout else { throw StorageError.itemNotFound }
        return (try chunks.localIndexes(of: id).filter { $0 < layout.chunkCount }.count, layout.chunkCount)
    }

    private static func pinState(
        of id: FileID, _ configuration: StorageConfiguration, pins: Set<FileID>, in catalog: CatalogIndex
    ) -> PinState {
        if configuration.keepEverythingLocal { return .everything }
        if let folder = pinnedFolder(above: id, pins: pins, in: catalog) { return .byFolder(folder.id) }
        return pins.contains(id) && !catalog.isInTrash(id) ? .own : .none
    }

    /// `cloud_content` of the records whose content is not complete in iCloud, by their names. Maybe also of other files.
    private static func unfinishedInCloud(
        _ files: [StoredEntry], in database: Database
    ) throws -> [String: SQLValue] {
        let filter = filter("record_name", files.lazy.map(\.recordName))
        var result: [String: SQLValue] = [:]
        let sql = "SELECT record_name, cloud_content FROM entries WHERE cloud_content IS NOT 1 AND \(filter.sql)"
        for row in try database.rows(sql, filter.values) {
            if case .text(let name) = row[0] { result[name] = row[1] }
        }
        return result
    }

    /// Whether the vault belongs to an iCloud account.
    public func isSynchronized() throws -> Bool { try Self.isSynchronized(try openDatabase()) }
}
