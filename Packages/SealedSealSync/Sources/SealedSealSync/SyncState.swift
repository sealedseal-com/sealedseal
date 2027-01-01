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
        /// Nothing has moved for a while although there is no error. The transfers are repeated.
        case stalled
        /// iCloud has been asking to wait for more than a minute.
        case busy
        /// Only uploads are paused.
        case storageFull
        /// Not enough free space on this device. Only downloads are paused.
        case deviceFull
        case noAccount
        /// There is an account, but iCloud has not been ready for more than a minute. It goes on by itself.
        case accountUnavailable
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
    /// With `.busy`, when the next attempt comes.
    public internal(set) var retryAt: Date?
    /// The system ended the transfers in the background. Until everything is sent.
    public internal(set) var wasInterrupted = false
    /// What went wrong in the last cycle and waits for the next one.
    public internal(set) var failure: Failure?
    /// When iCloud last had nothing that the open vault does not show, to about 20 seconds. `nil` until that is known after
    /// an unlock.
    public internal(set) var checkedAt: Date?
    /// Items received from iCloud that this version of the app cannot read or store.
    public internal(set) var unreadableItems = 0
    /// Items shown nowhere yet, because their folder has not arrived.
    public internal(set) var itemsWithoutFolder = 0
    /// iCloud does not tell this device about changes, so it only asks for them.
    public internal(set) var lacksNotifications = false
    /// How many items have arrived, until a vault that was joined has its whole catalog.
    public internal(set) var loadedItems: Int?
    /// Changes of the catalog.
    public internal(set) var waitingChanges = 0
    /// Of sealed content.
    public internal(set) var waitingBytes: Int64 = 0
    /// Of `waitingBytes`, already sent but not confirmed yet.
    public internal(set) var sentBytes: Int64 = 0
    /// Files that wait for Wi-Fi, because there is only cellular data now.
    public internal(set) var waitingForWiFi: Set<FileID> = []
    /// Of `waitingBytes`, in the files of `waitingForWiFi`. `sentBytes` has nothing of them.
    public internal(set) var wifiBytes: Int64 = 0
    /// How many times the user did something that may move a lot of content.
    public internal(set) var transferRequests = 0
    /// The system has got everything that waits to be uploaded and goes on with it without the app.
    public internal(set) var isHandedOver = false
    /// All chunks of a file are confirmed, but its entry is not, and this process knows which one it is.
    public internal(set) var hasFilesToFinish = false
    /// How many files this process has uploaded whole.
    public internal(set) var finishedFiles = 0
    /// Files being uploaded, in percent. It never falls and stays under 100 until iCloud confirms the whole file, which
    /// then leaves the list.
    public internal(set) var progress: [FileID: Int] = [:]
    /// Files being downloaded to be kept on this device, in percent up to 99. What readers ask for is not here.
    public internal(set) var downloadProgress: [FileID: Int] = [:]

    /// Files whose transfer, in either direction, has moved in the last half a minute. The others stand.
    public internal(set) var moving: Set<FileID> = []

    /// Files that other devices are uploading: how many sealed bytes iCloud was seen to have. For display only; it confirms
    /// nothing. Only of files the user can see.
    public internal(set) var uploadsElsewhere: [FileID: Int64] = [:]
    /// Those of them that have grown a short while ago. Whether the other device works right now cannot be known.
    public internal(set) var movingElsewhere: Set<FileID> = []

    /// Grows with every chunk stored on this device. The percentages do not tell it: a chunk may be less than one percent,
    /// a small file may come and go between two looks, and what readers ask for is not there.
    public internal(set) var contentVersion = 0
    /// Grows with every page of thumbnails that arrived.
    public internal(set) var thumbnailVersion = 0
    /// Grows when a thumbnail this device already had was replaced by one chosen on another device.
    public internal(set) var replacedThumbnailVersion = 0
    /// About the password and the recovery key.
    public internal(set) var keyNotice: KeyNotice?

    public init() {}
}

enum TransferDirection { case up, down }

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

    private struct Wait {
        var reason: SyncState.Pause
        var until: Date?
    }

    /// Whether the chunks in one direction move.
    private struct Motion {
        /// How many chunks of each file are on their way.
        var running: [FileID: Int] = [:]
        var moves = 0
        var movedAt: [FileID: Date] = [:]
        var stands = false
    }

    private struct Content {
        var state = SyncState()
        /// Of each request that waits before it is repeated.
        var waits: [UUID: Wait] = [:]
        var motions: [TransferDirection: Motion] = [:]
        var returns = 0
        var isAway = false
        var stop: SyncState.Pause?
        var isStorageFull = false
        var isDeviceFull = false
        /// Until when the server asked any request to wait.
        var throttledUntil: Date?
        var uploads: [FileID: Transfer] = [:]
        var downloads: [FileID: Transfer] = [:]
        var watchers: [UUID: AsyncStream<SyncState>.Continuation] = [:]
        var network = NetworkKind.wifi
        /// Bytes that wait in the files that may be sent only over Wi-Fi.
        var filesForWiFi: [FileID: Int64] = [:]

        /// What waits for Wi-Fi may stand.
        var stands: Bool {
            motions.contains { direction, motion in
                motion.stands && (direction == .down || !state.waitingForWiFi.isSuperset(of: motion.running.keys))
            }
        }

        /// A busy server matters only when nothing moves.
        var wait: SyncState.Pause? {
            let reasons = waits.values.map(\.reason)
            if reasons.contains(.offline) { return .offline }
            if reasons.contains(.accountUnavailable) { return .accountUnavailable }
            if reasons.contains(.busy), state.moving.isEmpty { return .busy }
            return reasons.contains(.stalled) || stands ? .stalled : nil
        }
    }

    private static let patience = 60.0
    /// Seconds after which a transfer without progress stands.
    static let motionLimit = 30.0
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
            let files = $0.network == .cellular ? $0.filesForWiFi : [:]
            $0.state.waitingForWiFi = Set(files.keys)
            $0.state.wifiBytes = min(files.values.reduce(0, +), $0.state.waitingBytes)
            $0.state.sentBytes = Int64($0.uploads.reduce(0) { $0 + (files[$1.key] == nil ? $1.value.runningBytes : 0) })
            let full: SyncState.Pause? = $0.isStorageFull ? .storageFull : $0.isDeviceFull ? .deviceFull : nil
            $0.state.moving = $0.motions.values.reduce(into: []) { $0.formUnion($1.movedAt.keys) }
            $0.state.moving.subtract(files.keys)
            $0.state.pause = $0.stop ?? $0.wait ?? full
            $0.state.retryAt = $0.state.pause == .busy ? $0.waits.values.compactMap(\.until).min() : nil
            if $0.state.waitingBytes == 0 { ($0.state.wasInterrupted, $0.state.isHandedOver) = (false, false) }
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

    /// `seconds` is how long this request has been waiting, with this wait that ends at `date`.
    func setWaiting(_ key: UUID, because error: CloudError, for seconds: Double, until date: Date) {
        publish {
            if case .throttled = error { $0.throttledUntil = max(date, $0.throttledUntil ?? date) }
            switch error {
            case .offline: $0.waits[key] = Wait(reason: .offline)
            case .stalled: $0.waits[key] = Wait(reason: .stalled)
            case .throttled where seconds >= Self.patience: $0.waits[key] = Wait(reason: .busy, until: date)
            case .accountUnavailable where seconds >= Self.patience: $0.waits[key] = Wait(reason: .accountUnavailable)
            default: break
            }
        }
    }

    var throttledUntil: Date? { content.withLock { $0.throttledUntil } }

    /// The next attempt begins. The reason stays until it turns out better.
    func waitEnded(_ key: UUID) { publish { $0.waits[key]?.until = nil } }

    func endWaiting(_ key: UUID) { publish { $0.waits[key] = nil } }

    // MARK: Network

    var network: NetworkKind { content.withLock { $0.network } }

    func setNetwork(_ network: NetworkKind) { publish { $0.network = network } }

    func setFilesForWiFi(_ files: [FileID: Int64]) { publish { $0.filesForWiFi = files } }

    /// There is a connection, although not the one an operation needs.
    func isOnline() { publish { $0.waits = $0.waits.filter { $0.value.reason != .offline } } }

    // MARK: Motion

    /// How many times the user has returned to the app.
    var returns: Int { content.withLock { $0.returns } }

    func didReturn() {
        publish {
            // Nobody has checked meanwhile how old the last progress is.
            if $0.isAway { for direction in $0.motions.keys { $0.motions[direction]?.movedAt = [:] } }
            ($0.returns, $0.isAway) = ($0.returns + 1, false)
        }
    }

    /// From the end of the time in the background to the next return.
    var isAway: Bool { content.withLock { $0.isAway } }

    func didLeave() { content.withLock { $0.isAway = true } }

    /// Grows with every progress of any chunk in this direction.
    func moves(_ direction: TransferDirection) -> Int { content.withLock { $0.motions[direction]?.moves ?? 0 } }

    func chunkBegins(_ direction: TransferDirection, _ id: FileID) {
        changeMotion(direction) { $0.running[id, default: 0] += 1 }
    }

    func chunkEnds(_ direction: TransferDirection, _ id: FileID) {
        changeMotion(direction) {
            $0.running[id] = $0.running[id].flatMap { $0 > 1 ? $0 - 1 : nil }
            if $0.running[id] == nil { $0.movedAt[id] = nil }
            if $0.running.isEmpty { $0.stands = false }
        }
    }

    /// Without `isNow` it is only no standstill: the content may have moved while the app did not run.
    func moved(_ direction: TransferDirection, _ id: FileID, at date: Date, isNow: Bool = true) {
        publish {
            var motion = $0.motions[direction, default: Motion()]
            motion.moves += 1
            motion.stands = false
            if isNow, motion.running[id] != nil { motion.movedAt[id] = date }
            $0.motions[direction] = motion
            // Whatever they waited for is over.
            $0.waits = $0.waits.filter { $0.value.reason == .busy }
        }
    }

    /// `quiet` is how many seconds nothing in this direction has moved.
    func checkMotion(_ direction: TransferDirection, quiet: Double, at date: Date) {
        changeMotion(direction) {
            $0.movedAt = $0.movedAt.filter { date.timeIntervalSince($0.value) < Self.motionLimit }
            if quiet >= Self.motionLimit { $0.stands = true }
        }
    }

    private func changeMotion(_ direction: TransferDirection, _ change: (inout Motion) -> Void) {
        publish { change(&$0.motions[direction, default: Motion()]) }
    }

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

    /// Whether iCloud confirmed all chunks of a file being uploaded.
    func isWhole(_ id: FileID) -> Bool {
        content.withLock { $0.uploads[id].map { $0.confirmed.count == $0.sizes.count } ?? false }
    }

    var hasFailure: Bool { content.withLock { $0.state.failure != nil } }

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
                ($0.uploads[id], $0.filesForWiFi[id]) = (nil, nil)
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
            let bytes = body(&$0.uploads[id])
            $0.state.waitingBytes = max(0, $0.state.waitingBytes - bytes)
            // With all chunks confirmed only the entry is left, which goes over any network.
            if let rest = $0.filesForWiFi[id] { $0.filesForWiFi[id] = rest > bytes ? rest - bytes : nil }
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
