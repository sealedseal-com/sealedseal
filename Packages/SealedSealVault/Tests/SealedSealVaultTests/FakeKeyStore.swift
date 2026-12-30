import Foundation
import SealedSealCore
import SealedSealKeychain
import SealedSealVault
import Synchronization

/// Stands for the Keychain and its prompt. Tests never touch the real one.
final class FakeKeyStore: BiometricKeyStore {
    struct State {
        var device = BiometricDevice(method: .touchID, readiness: .ready, enrollment: Data([1]))
        var keys: [UUID: VaultKey] = [:]
        /// Every operation with the keys fails.
        var failure: KeyStoreError?
        /// The answer of the prompt instead of the key.
        var refusal: KeyStoreError?
        /// The prompt stays open until it is cancelled; then it answers with the key or the refusal as usual.
        var holdsPrompts = false
        var reasons: [String] = []
        var cancelCount = 0
    }

    let state = Mutex(State())

    func set<T: Sendable>(_ path: WritableKeyPath<State, T> & Sendable, _ value: T) {
        state.withLock { $0[keyPath: path] = value }
    }

    var keys: [UUID: VaultKey] { state.withLock { $0.keys } }
    var promptCount: Int { state.withLock { $0.reasons.count } }
    var cancelCount: Int { state.withLock { $0.cancelCount } }

    func device() -> BiometricDevice { state.withLock { $0.device } }

    func holdsKey(for vaultID: UUID) throws -> Bool { try change { $0[vaultID] != nil } }
    func save(_ key: VaultKey, for vaultID: UUID) throws { try change { $0[vaultID] = key } }
    func removeKey(for vaultID: UUID) throws { try change { $0[vaultID] = nil } }
    func removeAllKeys() throws { try change { $0 = [:] } }

    private func change<T: Sendable>(_ body: @Sendable (inout [UUID: VaultKey]) -> T) throws -> T {
        try state.withLock {
            if let failure = $0.failure { throw failure }
            return body(&$0.keys)
        }
    }

    func request(for vaultID: UUID, reason: String) -> any BiometricKeyRequest {
        Request(store: self, vaultID: vaultID, reason: reason)
    }

    private final class Request: BiometricKeyRequest {
        private let store: FakeKeyStore
        private let vaultID: UUID
        private let reason: String
        private let cancellation = AsyncStream.makeStream(of: Void.self)

        init(store: FakeKeyStore, vaultID: UUID, reason: String) {
            self.store = store
            self.vaultID = vaultID
            self.reason = reason
        }

        func key() async throws -> VaultKey {
            let isHeld = store.state.withLock {
                $0.reasons.append(reason)
                return $0.holdsPrompts
            }
            if isHeld { for await _ in cancellation.stream { break } }
            return try store.state.withLock {
                if let refusal = $0.refusal { throw refusal }
                guard let key = $0.keys[vaultID] else { throw KeyStoreError.notFound }
                return key
            }
        }

        func cancel() {
            store.state.withLock { $0.cancelCount += 1 }
            cancellation.continuation.yield()
        }
    }
}
