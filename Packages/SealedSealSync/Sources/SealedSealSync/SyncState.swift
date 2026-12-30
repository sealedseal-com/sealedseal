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

    public init() {}
}

/// Keeps the state and hands it to those who watch it. Requests report to it from any thread.
final class StatePublisher: Sendable {
    private struct Upload {
        let sizes: [Int64]
        var confirmed: Set<Int>
        /// Finished parts of the chunks being sent.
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
        var uploads: [FileID: Upload] = [:]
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
            $0.state.pause = $0.stop ?? $0.waitsFor ?? ($0.isStorageFull ? .storageFull : nil)
            guard $0.state != before else { return }
            for watcher in $0.watchers.values { watcher.yield($0.state) }
        }
    }

    // MARK: Pauses

    /// `nil` when the sync may go on.
    func setStop(_ reason: SyncState.Pause?) { publish { $0.stop = reason } }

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

    // MARK: Uploads

    var uploading: Set<FileID> { content.withLock { Set($0.uploads.keys) } }

    func begin(_ item: UploadItem) {
        change(item.id) { upload in
            let confirmed = Set(item.sizes.indices).subtracting(item.chunks)
            upload = Upload(sizes: item.sizes, confirmed: confirmed, shown: upload?.shown ?? 0)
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

    private func change(_ id: FileID, _ body: (inout Upload?) -> Void) {
        changeWaiting(id) { upload in
            body(&upload)
            return 0
        }
    }

    /// `body` returns the bytes that do not wait any more.
    private func changeWaiting(_ id: FileID, _ body: (inout Upload?) -> Int64) {
        publish {
            $0.state.waitingBytes = max(0, $0.state.waitingBytes - body(&$0.uploads[id]))
            guard var upload = $0.uploads[id] else { return }
            upload.shown = max(upload.shown, upload.percent)
            $0.uploads[id] = upload
            $0.state.progress[id] = upload.shown
        }
    }
}
