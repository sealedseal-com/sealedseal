import Foundation
import SealedSealCore

/// Where the content of an item is. For a folder the first of the states up to `downloading` that applies to any file in
/// it, otherwise one by the sum of its files; without files in the trash. Its percentages are always over all these files.
public enum ItemState: Sendable, Equatable {
    /// Neither in iCloud nor complete on this device: a damage the user must see.
    case missing
    /// Never 100: only the confirmation of iCloud ends the upload.
    case uploading(percent: Int)
    case waitingForUpload
    /// As `waitingForUpload`, but there is only cellular data now, over which it may not be sent.
    case waitingForWiFi
    /// iCloud has all chunks and the last confirmation is still missing.
    case finishing
    /// As `waitingForUpload` in a vault that does not synchronize.
    case onlyOnThisDevice
    /// Another device has yet to upload it.
    case notUploadedYet
    /// The same, but iCloud already has a part, from 1 to 99 percent. For display only: nothing is confirmed by it.
    case uploadingElsewhere(percent: Int)
    case downloading(percent: Int)
    /// These three are also in iCloud.
    case onDevice
    /// The share by size, from 1 to 99.
    case partial(percent: Int)
    case inCloudOnly
}

public struct ItemStatus: Sendable, Equatable {
    public let state: ItemState
    public var mode = StorageMode.automatic
    public var source = ModeSource.device
    /// The content is downloaded and stays: always offline, or automatic with `StorageConfiguration.keepEverythingLocal`.
    public var isKept = false
    /// Content of the item is moving right now, in the direction `state` tells.
    public var isMoving = false

    public var isWaitingForUpload: Bool {
        switch state {
        case .uploading, .waitingForUpload, .waitingForWiFi, .finishing, .onlyOnThisDevice: true
        default: false
        }
    }
}

/// How much of some files was transferred or is on this device, in sealed bytes.
private struct TransferSum {
    private var done = 0.0
    private var total = 0.0

    /// `running` is the finished part of the chunks being transferred, in chunks. One of them may already be in `bytes`,
    /// so a file never counts for more than its size.
    mutating func add(_ bytes: Int64, running: Double?, of layout: ChunkLayout) {
        let size = Double(layout.sealedSize)
        done += min(Double(bytes) + (running ?? 0) * Double(layout.chunkSize + ChunkCipher.overhead), size)
        total += size
    }

    var percent: Int { total > 0 ? min(max(Int(done * 100 / total), 0), 99) : 0 }
}

extension ChunkLayout {
    fileprivate var sealedSize: Int64 { plaintextLength + Int64(chunkCount * ChunkCipher.overhead) }

    func sealedSize(ofChunk index: Int) -> Int64 {
        Int64(plaintextRange(ofChunk: index).count + ChunkCipher.overhead)
    }
}

/// What the sync and the queue of downloads know about a file.
private struct RunningTransfer {
    /// The finished part of the chunks being transferred, in chunks; `nil` when there are none.
    var running: Double?
    var isQueued = false
    var isMoving = false
    /// Sealed bytes that iCloud has of a file another device is uploading; `nil` when none were found.
    var elsewhere: Int64?
    var isForWiFi = false
}

/// What applies to any of the files, and the sums of all of them, so that a finished file does not take a percentage back.
private struct StatusSummary {
    let isFolder: Bool
    private var (isMissing, isUploading, isWaiting, isNotUploaded, isDownloading) = (false, false, false, false, false)
    private var (isWaitingForWiFi, isFinishing) = (false, false)
    /// One of the finishing files is still among the transfers.
    private var isFinishingNow = false
    private var (uploads, downloads) = (TransferSum(), TransferSum())
    private var (uploadsMove, downloadsMove) = (false, false)
    private var (isElsewhere, elsewhereMoves) = (false, false)
    /// What iCloud has of all files, used only when nothing of them waits on this device.
    private var elsewhere = TransferSum()
    private var (localChunks, totalChunks) = (0, 0)
    private var local = TransferSum()

    init(isFolder: Bool) { self.isFolder = isFolder }

    /// `here` is what is on this device, which may be less than `content` knows.
    /// `cloudContent` is `cloud_content` of a file that is not complete in iCloud, needed only when it is not complete here.
    mutating func add(
        _ content: LocalContent?, here: (chunkCount: Int, bytes: Int64), layout: ChunkLayout, cloudContent: SQLValue?,
        transfer: RunningTransfer = RunningTransfer()
    ) {
        localChunks += here.chunkCount
        totalChunks += layout.chunkCount
        local.add(here.bytes, running: nil, of: layout)
        let isComplete = here.chunkCount >= layout.chunkCount
        let isNotInCloud = !isComplete && here.chunkCount == 0 && cloudContent == .int(0)
        elsewhere.add(isNotInCloud ? transfer.elsewhere ?? 0 : layout.sealedSize, running: nil, of: layout)
        if let content, !content.isUploaded {
            // Nothing can complete it, so not even a part is only `.partial`. Unless iCloud has the rest.
            guard isComplete || content.isChecked else { return isMissing = true }
            // What is not here is in iCloud. The percentage of a single file is only of what this device has.
            let onlyInCloud = isFolder ? layout.sealedSize - content.bytes : 0
            uploads.add(onlyInCloud + content.confirmedBytes, running: transfer.running, of: layout)
            if content.bytes > 0, content.confirmedBytes == content.bytes {
                isFinishing = true
                if transfer.running != nil { isFinishingNow = true }
            } else if transfer.isForWiFi {
                isWaitingForWiFi = true
            } else if transfer.running == nil {
                isWaiting = true
            } else {
                isUploading = true
                if transfer.isMoving { uploadsMove = true }
            }
        } else {
            let isInCloud = isComplete || cloudContent == nil
            uploads.add(isInCloud ? layout.sealedSize : 0, running: nil, of: layout)
            downloads.add(content?.bytes ?? 0, running: isComplete ? nil : transfer.running, of: layout)
            if isComplete { return }
            if cloudContent != nil {
                guard isNotInCloud else { return isMissing = true }
                isNotUploaded = true
                if transfer.elsewhere != nil { isElsewhere = true }
                if transfer.isMoving { elsewhereMoves = true }
            } else if transfer.running != nil || transfer.isQueued {
                isDownloading = true
                if transfer.running != nil, transfer.isMoving { downloadsMove = true }
            }
        }
    }

    /// Only what the state speaks of: a download says nothing about a folder that waits for an upload.
    func isMoving(in state: ItemState) -> Bool {
        switch state {
        case .uploading: uploadsMove
        case .uploadingElsewhere: elsewhereMoves
        case .downloading: downloadsMove
        default: false
        }
    }

    func state(isSynchronized: Bool) -> ItemState {
        if isMissing { return .missing }
        // The next file of a folder begins in a moment.
        if isUploading || (isFinishingNow && isWaiting) { return .uploading(percent: uploads.percent) }
        if isWaiting { return isSynchronized ? .waitingForUpload : .onlyOnThisDevice }
        if isWaitingForWiFi { return .waitingForWiFi }
        if isFinishing { return isSynchronized || isFinishingNow ? .finishing : .onlyOnThisDevice }
        if isNotUploaded {
            return isElsewhere ? .uploadingElsewhere(percent: max(elsewhere.percent, 1)) : .notUploadedYet
        }
        if isDownloading { return .downloading(percent: downloads.percent) }
        if localChunks == totalChunks { return .onDevice }
        return localChunks == 0 ? .inCloudOnly : .partial(percent: max(local.percent, 1))
    }
}

extension VaultStore {
    /// `transfers` has the files whose chunks are being uploaded or downloaded right now, each with the finished part of
    /// these chunks added up: 1.5 for three chunks in the middle. The storage does not know about them.
    ///
    /// `waitingForWiFi` has files that cannot be sent now, `elsewhere` the sealed bytes that iCloud has of files
    /// other devices are uploading, from `UploadElsewhere`.
    ///
    /// `moving` has the files whose transfer, here or on another device, has made progress a short while ago.
    ///
    /// For a file it looks also at the disk, so it sees chunks that were lost and not yet missed. For a folder it does not.
    public func status(
        of id: FileID, transfers: [FileID: Double] = [:], moving: Set<FileID> = [], waitingForWiFi: Set<FileID> = [],
        elsewhere: [FileID: Int64] = [:]
    ) throws -> ItemStatus {
        let stored = try storedEntry(id)
        let catalog = try catalog()
        let database = try openDatabase()
        let isFolder = stored.entry.kind == .folder
        guard isFolder || stored.entry.layout != nil else { throw StorageError.itemNotFound }

        let (mode, source) = try StorageModes(in: database).resolve(id, in: catalog)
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

        var summary = StatusSummary(isFolder: isFolder)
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
                transfer: RunningTransfer(
                    running: transfers[id], isQueued: queued.contains(.text(id.hex)), isMoving: moving.contains(id),
                    elsewhere: elsewhere[id], isForWiFi: waitingForWiFi.contains(id)))
        }
        // What was removed from iCloud waits for the user, not for an upload.
        let isSynchronized = try Self.isSynchronized(database) && Self.lossState(in: database) != .lost
        let state = summary.state(isSynchronized: isSynchronized)
        return ItemStatus(
            state: state, mode: mode, source: source, isKept: Self.isKept(mode, configuration),
            isMoving: summary.isMoving(in: state))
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
            var summary = StatusSummary(isFolder: false)
            summary.add(
                content, here: (chunkCount, content?.bytes ?? 0), layout: layout,
                cloudContent: unfinished[file.recordName])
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
