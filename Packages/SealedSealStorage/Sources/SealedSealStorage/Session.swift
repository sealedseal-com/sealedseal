import Foundation
import SealedSealCore
import Synchronization

/// What the work running outside the actor (an import, open readers) shares with the vault: whether it is still open,
/// and the keys of the files being read. `close` drops the keys, so a reader that lives longer cannot decrypt.
final class Session: Sendable {
    private struct State {
        var isClosed = false
        var openers: [UUID: (id: FileID, opener: FileOpener)] = [:]
        var onLastRelease: (@Sendable (FileID) -> Void)?
        var handleLock: HandleLock?
        var closeActions: [UUID: @Sendable () -> Void] = [:]
        var refusedChunks: [FileID: Set<Int>] = [:]
    }

    private let state: Mutex<State>

    /// The session keeps the lock, because a reader may live longer than its store.
    init(handleLock: HandleLock?) {
        state = Mutex(State(handleLock: handleLock))
    }

    /// Nil also after `close`.
    var handleLock: HandleLock? { state.withLock { $0.handleLock } }

    func check() throws {
        try state.withLock { if $0.isClosed { throw StorageError.closed } }
    }

    func close() {
        let actions = state.withLock { state in
            state.isClosed = true
            state.openers.removeAll()
            state.onLastRelease = nil
            state.handleLock = nil
            defer { state.closeActions.removeAll() }
            return Array(state.closeActions.values)
        }
        for action in actions { action() }
    }

    /// Runs `action` when the vault is closed, at once if it already is. Returns a token for `removeCloseAction`.
    func onClose(_ action: @escaping @Sendable () -> Void) -> UUID {
        let token = UUID()
        let isClosed = state.withLock {
            if !$0.isClosed { $0.closeActions[token] = action }
            return $0.isClosed
        }
        if isClosed { action() }
        return token
    }

    func removeCloseAction(_ token: UUID) {
        _ = state.withLock { $0.closeActions.removeValue(forKey: token) }
    }

    /// Returns a token for `opener` and `release`.
    func register(_ id: FileID, _ opener: FileOpener) throws -> UUID {
        try state.withLock {
            if $0.isClosed { throw StorageError.closed }
            let token = UUID()
            $0.openers[token] = (id, opener)
            return token
        }
    }

    /// Do not keep the result, it contains the key of the file.
    func opener(_ token: UUID) throws -> FileOpener {
        try state.withLock {
            guard let opener = $0.openers[token]?.opener else { throw StorageError.closed }
            return opener
        }
    }

    func release(_ token: UUID) {
        let (id, onLastRelease) = state.withLock { state -> (FileID?, (@Sendable (FileID) -> Void)?) in
            guard let id = state.openers.removeValue(forKey: token)?.id,
                !state.openers.values.contains(where: { $0.id == id })
            else { return (nil, nil) }
            return (id, state.onLastRelease)
        }
        // Outside the lock, so that it may use the session.
        if let id { onLastRelease?(id) }
    }

    /// Called on any thread when the last reader of a file is gone, but not by `close`.
    func setOnLastRelease(_ action: @escaping @Sendable (FileID) -> Void) {
        state.withLock { $0.onLastRelease = action }
    }

    /// Whether a downloaded chunk was already found wrong once since the vault was opened.
    func wasRefused(_ index: Int, of id: FileID) -> Bool {
        state.withLock { $0.refusedChunks[id]?.contains(index) ?? false }
    }

    func setRefused(_ index: Int, of id: FileID) {
        state.withLock { _ = $0.refusedChunks[id, default: []].insert(index) }
    }

    /// Whether some reader of the file exists.
    func isOpen(_ id: FileID) -> Bool {
        state.withLock { $0.openers.values.contains { $0.id == id } }
    }
}
