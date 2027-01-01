import Foundation
import SealedSealCore
import SealedSealStorage
import SealedSealSync
import SealedSealUI
import Synchronization

/// The state of the sync for the interface. It exists also before there is an engine.
final class SyncStatus: Sendable {
    private struct Content {
        var state = SealedSealUI.SyncState()
        var watchers: [UUID: AsyncStream<SealedSealUI.SyncState>.Continuation] = [:]
        /// Of the engine whose states are taken over.
        var source: UUID?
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

    var transferring: Set<FileID> { content.withLock { $0.state.transferring } }
    var uploadsElsewhere: [FileID: Int64] { content.withLock { $0.state.uploadsElsewhere } }
    var waitingForWiFi: Set<FileID> { content.withLock { $0.state.waitingForWiFi } }

    func update(_ change: (inout SealedSealUI.SyncState) -> Void) { update(from: nil, change) }

    /// Nothing from a `source` that is no longer followed.
    private func update(from source: UUID?, _ change: (inout SealedSealUI.SyncState) -> Void) {
        content.withLock {
            guard source == nil || source == $0.source else { return }
            let before = $0.state
            change(&$0.state)
            guard $0.state != before else { return }
            for watcher in $0.watchers.values { watcher.yield($0.state) }
        }
    }

    /// Takes over the states of an engine until it goes away.
    func follow(_ states: AsyncStream<SealedSealSync.SyncState>) {
        let source = UUID()
        content.withLock { $0.source = source }
        Task { [weak self, transfersContinuation] in
            for await state in states {
                self?.update(from: source) { $0.take(state) }
                transfersContinuation.yield(state)
            }
        }
    }

    /// The vault is no longer synchronized.
    func turnOff() {
        content.withLock { $0.source = nil }
        update {
            var state = SealedSealUI.SyncState()
            // The status of every item may have changed.
            state.catalogVersion = $0.catalogVersion + 1
            state.cacheVersion = $0.cacheVersion
            $0 = state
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
        pause = state.pause.map(Pause.init)
        failure = state.failure.map { failure in
            switch failure {
            case .cloud(let code): .cloud(code: code)
            case .storage(let error): VaultError(mapping: error)
            case .other: .storage(code: -1)
            }
        }
        keyNotice = state.keyNotice.map(KeyNotice.init)
        (loadedItems, thumbnailVersion) = (state.loadedItems, state.thumbnailVersion)
        replacedThumbnailVersion = state.replacedThumbnailVersion
        contentVersion = state.contentVersion
        (checkedAt, hasFilesToFinish) = (state.checkedAt, state.hasFilesToFinish)
        (unreadableItems, itemsWithoutFolder) = (state.unreadableItems, state.itemsWithoutFolder)
        lacksNotifications = state.lacksNotifications
        (waitingChanges, waitingBytes) = (state.waitingChanges, state.waitingBytes)
        (waitingForWiFi, wifiBytes) = (state.waitingForWiFi, state.wifiBytes)
        (transferRequests, isHandedOver) = (state.transferRequests, state.isHandedOver)
        (progress, downloadProgress) = (state.progress, state.downloadProgress)
        (retryAt, wasInterrupted) = (state.retryAt, state.wasInterrupted)
        // What is known about the other device ends a while after the download has begun.
        let elsewhere = state.movingElsewhere.subtracting(state.downloadProgress.keys)
        (uploadsElsewhere, moving) = (state.uploadsElsewhere, state.moving.union(elsewhere))
    }
}

extension SealedSealUI.SyncState.Pause {
    fileprivate init(_ pause: SealedSealSync.SyncState.Pause) {
        self =
            switch pause {
            case .offline: .offline
            case .stalled: .stalled
            case .busy: .busy
            case .storageFull: .storageFull
            case .deviceFull: .deviceFull
            case .noAccount, .accountUnavailable: .noAccount
            case .otherAccount: .otherAccount
            case .otherVault: .otherVault
            case .removedFromCloud: .removedFromCloud
            }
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
