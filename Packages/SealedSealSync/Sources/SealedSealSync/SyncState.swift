import Foundation
import SealedSealCore
import SealedSealStorage
import Synchronization

/// What the sync is doing, for the status bar and the status of files.
public struct SyncState: Sendable, Equatable {
    public enum Phase: Sendable { case idle, fetching, applying, sending }

    /// Why changes wait. Nothing is lost meanwhile.
    public enum Pause: Sendable {
        case offline
        /// iCloud has been asking to wait for more than a minute.
        case busy
        /// Only uploads are paused.
        case storageFull
        /// Not enough free space on this device. Only downloads are paused.
        case deviceFull
        case noAccount
        /// The vault belongs to another account. Nothing is sent or received.
        case otherAccount
        /// The account already has another vault. Nothing is sent over it.
        case otherVault
        /// A zone is missing or was made again. Only the user decides what happens next.
        case removedFromCloud
    }

    public enum Failure: Sendable, Equatable {
        /// The code is that of `CKError`.
        case cloud(code: Int)
        case storage(StorageError)
        case other
    }

    public internal(set) var phase = Phase.idle
    public internal(set) var pause: Pause?
    /// What went wrong in the last cycle and waits for the next one.
    public internal(set) var failure: Failure?
    /// How many items have arrived, until a vault that was joined has its whole catalog.
    public internal(set) var loadedItems: Int?
    /// Changes of the catalog.
    public internal(set) var waitingChanges = 0
    /// Of sealed content.
    public internal(set) var waitingBytes: Int64 = 0
    /// Of `waitingBytes`, already sent but not confirmed yet.
    public internal(set) var sentBytes: Int64 = 0
    /// How many times the user did something that may move a lot of content.
    public internal(set) var transferRequests = 0
    /// Files being uploaded, in percent. It never falls and stays under 100 until iCloud confirms the whole file, which
    /// then leaves the list.
    public internal(set) var progress: [FileID: Int] = [:]
    /// Files being downloaded to be kept on this device, in percent up to 99. What readers ask for is not here.
    public internal(set) var downloadProgress: [FileID: Int] = [:]

    /// Grows with every chunk stored on this device. The percentages do not tell it: a chunk may be less than one percent,
    /// a small file may come and go between two looks, and what readers ask for is not there.
    public internal(set) var contentVersion = 0
    /// Grows with every page of thumbnails that arrived.
    public internal(set) var thumbnailVersion = 0
    /// About the password and the recovery key.
    public internal(set) var keyNotice: KeyNotice?

    public init() {}
}

/// Keeps the state and hands it to those who watch it. Requests report to it from any thread.
final class StatePublisher: Sendable {
    private struct Transfer {
        let sizes: [Int64]
        var confirmed: Set<Int>
        /// Finished parts of the chunks being transferred.
        var running: [Int: Double] = [:]
        var shown = 0

        var percent: Int {
            let total = sizes.reduce(0, +)
            guard total > 0 else { return 0 }
            let sent = sizes.enumerated().reduce(0.0) { sum, chunk in
                sum + Double(chunk.element) * (confirmed.contains(chunk.offset) ? 1 : running[chunk.offset] ?? 0)
            }
            return min(99, Int(sent * 100 / Double(total)))
        }

        var runningBytes: Double { running.reduce(0) { $0 + Double(sizes[$1.key]) * $1.value } }
    }

    private struct Content {
        var state = SyncState()
        var waitsFor: SyncState.Pause?
        var stop: SyncState.Pause?
        var isStorageFull = false
        var isDeviceFull = false
        var uploads: [FileID: Transfer] = [:]
        var downloads: [FileID: Transfer] = [:]
        var watchers: [UUID: AsyncStream<SyncState>.Continuation] = [:]
    }

    private static let patience = 60.0
    private let content = Mutex(Content())

    deinit {
        for watcher in content.withLock({ Array($0.watchers.values) }) { watcher.finish() }
    }

    /// Starts with the current state and skips those that nobody has taken in time.
    var states: AsyncStream<SyncState> {
        let (stream, continuation) = AsyncStream<SyncState>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        continuation.onTermination = { [weak self] _ in
            self?.content.withLock { _ = $0.watchers.removeValue(forKey: id) }
        }
        content.withLock {
            $0.watchers[id] = continuation
            continuation.yield($0.state)
        }
        return stream
    }

    func update(_ change: (inout SyncState) -> Void) { publish { change(&$0.state) } }

    private func publish(_ change: (inout Content) -> Void) {
        content.withLock {
            let before = $0.state
            change(&$0)
            $0.state.sentBytes = Int64($0.uploads.values.reduce(0) { $0 + $1.runningBytes })
            let full: SyncState.Pause? = $0.isStorageFull ? .storageFull : $0.isDeviceFull ? .deviceFull : nil
            $0.state.pause = $0.stop ?? $0.waitsFor ?? full
            guard $0.state != before else { return }
            for watcher in $0.watchers.values { watcher.yield($0.state) }
        }
    }

    // MARK: Pauses

    /// `nil` when the sync may go on.
    func setStop(_ reason: SyncState.Pause?) { publish { $0.stop = reason } }

    var stop: SyncState.Pause? { content.withLock { $0.stop } }

    func setDeviceFull(_ isFull: Bool) { publish { $0.isDeviceFull = isFull } }

    func setStorageFull(_ isFull: Bool) { publish { $0.isStorageFull = isFull } }

    /// `seconds` is how long this request has been waiting.
    func setWaiting(because error: CloudError, for seconds: Double) {
        publish {
            switch error {
            case .offline: $0.waitsFor = .offline
            case .throttled where seconds >= Self.patience: $0.waitsFor = .busy
            default: break
            }
        }
    }

    func endWaiting() { publish { $0.waitsFor = nil } }

    // MARK: Transfers

    /// The files being transferred, each with the finished parts of its chunks on the way added up. An upload that has
    /// begun stays here until iCloud confirms the file, so that a pause does not take its number away.
    var transfers: [FileID: Double] {
        content.withLock { content in
            let downloads = content.downloads.filter { !$0.value.running.isEmpty }
            return content.uploads.merging(downloads) { upload, _ in upload }
                .mapValues { $0.running.values.reduce(0, +) }
        }
    }

    // MARK: Uploads

    var uploading: Set<FileID> { content.withLock { Set($0.uploads.keys) } }

    func begin(_ item: UploadItem) {
        change(item.id) { upload in
            let confirmed = Set(item.sizes.indices).subtracting(item.chunks)
            upload = Transfer(sizes: item.sizes, confirmed: confirmed, shown: upload?.shown ?? 0)
        }
    }

    /// `part` is the finished part of the chunk, `nil` when it has to be sent again.
    func setProgress(_ part: Double?, of index: Int, in id: FileID) { change(id) { $0?.running[index] = part } }

    func confirm(_ index: Int, of id: FileID) {
        changeWaiting(id) { upload in
            guard let size = upload?.sizes[index] else { return 0 }
            upload?.running[index] = nil
            return upload?.confirmed.insert(index).inserted == true ? size : 0
        }
    }

    /// The whole file is confirmed, or it no longer exists.
    func end(_ ids: [FileID]) {
        publish {
            for id in ids {
                $0.uploads[id] = nil
                $0.state.progress[id] = nil
            }
        }
    }

    private func change(_ id: FileID, _ body: (inout Transfer?) -> Void) {
        changeWaiting(id) { upload in
            body(&upload)
            return 0
        }
    }

    /// `body` returns the bytes that do not wait any more.
    private func changeWaiting(_ id: FileID, _ body: (inout Transfer?) -> Int64) {
        publish {
            $0.state.waitingBytes = max(0, $0.state.waitingBytes - body(&$0.uploads[id]))
            guard var upload = $0.uploads[id] else { return }
            upload.shown = max(upload.shown, upload.percent)
            $0.uploads[id] = upload
            $0.state.progress[id] = upload.shown
        }
    }

    // MARK: Downloads

    func beginDownload(_ item: DownloadItem) {
        publish {
            // The size of the last chunk is not known without the key, so all count the same.
            let sizes = Array(repeating: Int64(1), count: item.chunkCount)
            $0.downloads[item.id] = Transfer(
                sizes: sizes, confirmed: Set(sizes.indices).subtracting(item.chunks),
                shown: $0.downloads[item.id]?.shown ?? 0)
        }
        changeDownload(item.id) { _ in }
    }

    /// `part` is the finished part of the chunk, `nil` when it has to be loaded again.
    func setDownload(_ part: Double?, of index: Int, in id: FileID) { changeDownload(id) { $0.running[index] = part } }

    func finishDownload(of index: Int, in id: FileID) {
        publish { $0.state.contentVersion += 1 }
        changeDownload(id) {
            $0.running[index] = nil
            $0.confirmed.insert(index)
        }
    }

    func endDownload(_ id: FileID) { publish { ($0.downloads[id], $0.state.downloadProgress[id]) = (nil, nil) } }

    func endDownloads() { publish { ($0.downloads, $0.state.downloadProgress) = ([:], [:]) } }

    /// Nothing for a file that is not being downloaded to be kept.
    private func changeDownload(_ id: FileID, _ body: (inout Transfer) -> Void) {
        publish {
            guard var download = $0.downloads[id] else { return }
            body(&download)
            download.shown = max(download.shown, download.percent)
            let isWhole = download.confirmed.count == download.sizes.count
            $0.downloads[id] = isWhole ? nil : download
            $0.state.downloadProgress[id] = isWhole ? nil : download.shown
        }
    }
}
