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
    /// Changes of the catalog.
    public internal(set) var waitingChanges = 0
    /// Of sealed content.
    public internal(set) var waitingBytes: Int64 = 0

    public init() {}
}

/// Keeps the state and hands it to those who watch it. Requests report to it from any thread.
final class StatePublisher: Sendable {
    private struct Content {
        var state = SyncState()
        var waitsFor: SyncState.Pause?
        var stop: SyncState.Pause?
        var isStorageFull = false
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
}
