/// The only way the app opens and locks the vault, so that both never overlap.
///
/// The screens before unlocking get the gate instead of the service. Every opening waits for everything started before
/// it, and a lock always wins over an opening that started earlier.
@MainActor
final class VaultGate {
    /// Whether the vault is open and nothing has locked it since. `false` as soon as a lock starts.
    private(set) var isOpen = false

    private let service: any VaultService
    /// Tells whether a lock came during an opening.
    private var lockCount = 0
    /// Ends when all openings and locks so far are finished.
    private var pending: Task<Void, Never>?

    init(service: any VaultService) {
        self.service = service
    }

    /// The key is returned even when a lock came meanwhile, because it cannot be obtained again; check `isOpen`.
    func createVault(password: String) async throws -> RecoveryKeyCode {
        try await open { try await $0.createVault(password: password) }
    }

    /// Throws `VaultError.locked` when a lock came meanwhile.
    func unlock(password: String) async throws {
        try await open { try await $0.unlock(password: password) }
        guard isOpen else { throw VaultError.locked }
    }

    /// Throws `VaultError.locked` when a lock came meanwhile.
    func unlock(recoveryKey: RecoveryKeyCode, newPassword: String) async throws {
        try await open { try await $0.unlock(recoveryKey: recoveryKey, newPassword: newPassword) }
        guard isOpen else { throw VaultError.locked }
    }

    /// Does not wait for an opening that is still running; that one locks the vault again when it finishes.
    /// The task runs outside the main actor and ends when the keys are wiped.
    func lock() -> Task<Void, Never> {
        lockCount += 1
        isOpen = false
        let locking = Task.detached(priority: .userInitiated) { [service] in await service.lock() }
        pending = Task { [pending] in
            await locking.value
            await pending?.value
        }
        return locking
    }

    private func open<T: Sendable>(_ work: @escaping @Sendable (any VaultService) async throws -> T) async throws -> T {
        let startedAt = lockCount
        let opening = Task { [pending, service] in
            await pending?.value
            // Asked for before the lock, so it must not open the vault after it.
            guard lockCount == startedAt else { throw VaultError.locked }
            let result = try await work(service)
            // The service may have handled the lock before this opening.
            if lockCount == startedAt { isOpen = true } else { await service.lock() }
            return result
        }
        pending = Task { _ = await opening.result }
        return try await opening.value
    }
}
