import Synchronization

/// Tells the work running outside the actor (an import, open readers) that the vault was closed.
final class Session: Sendable {
    private let isClosed = Atomic(false)

    func check() throws {
        if isClosed.load(ordering: .acquiring) { throw StorageError.closed }
    }

    func close() {
        isClosed.store(true, ordering: .releasing)
    }
}
