import Foundation
import SealedSealStorage
import SealedSealSync
import SealedSealUI
import Synchronization

/// The state of the sync for the interface. It exists also before there is an engine.
final class SyncStatus: Sendable {
    private struct Content {
        var state = SealedSealUI.SyncState()
        var watchers: [UUID: AsyncStream<SealedSealUI.SyncState>.Continuation] = [:]
    }

    private let content = Mutex(Content())
    /// The states of the engine as they are, for one reader.
    let transfers: AsyncStream<SealedSealSync.SyncState>
    private let transfersContinuation: AsyncStream<SealedSealSync.SyncState>.Continuation

    init() {
        (transfers, transfersContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    deinit {
        for watcher in content.withLock({ Array($0.watchers.values) }) { watcher.finish() }
        transfersContinuation.finish()
    }

    var states: AsyncStream<SealedSealUI.SyncState> {
        let (stream, continuation) = AsyncStream<SealedSealUI.SyncState>.makeStream(
            bufferingPolicy: .bufferingNewest(1))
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

    func update(_ change: (inout SealedSealUI.SyncState) -> Void) {
        content.withLock {
            let before = $0.state
            change(&$0.state)
            guard $0.state != before else { return }
            for watcher in $0.watchers.values { watcher.yield($0.state) }
        }
    }

    /// Takes over the states of an engine until it goes away.
    func follow(_ states: AsyncStream<SealedSealSync.SyncState>) {
        Task { [weak self, transfersContinuation] in
            for await state in states {
                self?.update { $0.take(state) }
                transfersContinuation.yield(state)
            }
        }
    }
}

extension SealedSealUI.SyncState {
    fileprivate mutating func take(_ state: SealedSealSync.SyncState) {
        phase =
            switch state.phase {
            case .idle: .idle
            case .fetching: .fetching
            case .applying: .applying
            case .sending: .sending
            }
        pause = state.pause.map { pause in
            switch pause {
            case .offline: .offline
            case .busy: .busy
            case .storageFull: .storageFull
            case .deviceFull: .deviceFull
            case .noAccount: .noAccount
            case .otherAccount: .otherAccount
            case .otherVault: .otherVault
            case .removedFromCloud: .removedFromCloud
            }
        }
        failure = state.failure.map { failure in
            switch failure {
            case .cloud(let code): .cloud(code: code)
            case .storage(let error): VaultError(mapping: error)
            case .other: .storage(code: -1)
            }
        }
        keyNotice = state.keyNotice.map(KeyNotice.init)
        (loadedItems, thumbnailVersion) = (state.loadedItems, state.thumbnailVersion)
        (waitingChanges, waitingBytes) = (state.waitingChanges, state.waitingBytes)
        (progress, downloadProgress) = (state.progress, state.downloadProgress)
    }
}

extension SealedSealUI.SyncState.KeyNotice {
    fileprivate init(_ notice: SealedSealStorage.KeyNotice) {
        self =
            switch notice {
            case .unconfirmed: .unconfirmed
            case .refused: .refused
            case .changedElsewhere: .changedElsewhere
            case .damagedInCloud: .damagedInCloud
            case .newerVersion: .newerVersion
            }
    }
}
