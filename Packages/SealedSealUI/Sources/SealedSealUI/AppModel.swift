import Foundation
import Observation

/// Which screen the app shows. It owns the models of the screens before unlocking.
@MainActor @Observable
public final class AppModel {
    public enum Phase {
        case loading
        /// It is not known whether a vault exists. Setup must not be offered then.
        case failed(VaultError)
        case setup(SetupModel)
        case recoveryKey(RecoveryKeyModel)
        case locked(UnlockModel)
        case recovery(RecoveryModel)
        case unlocked
    }

    public private(set) var phase = Phase.loading
    public let service: any VaultService

    public init(service: any VaultService) {
        self.service = service
    }

    /// Finds out whether there is a vault. Called when the app starts and after a failure.
    public func start() async {
        switch phase {
        case .loading, .failed: break
        default: return
        }
        phase = .loading
        do {
            if try await service.vaultExists() { showLocked() } else { showSetup() }
        } catch {
            phase = .failed(VaultError(error))
        }
    }

    public func lock() async {
        guard case .unlocked = phase else { return }
        // The content disappears first; wiping the keys may take a moment.
        showLocked()
        await service.lock()
    }

    private func showSetup() {
        phase = .setup(
            SetupModel(service: service) { [weak self] key in
                self?.phase = .recoveryKey(RecoveryKeyModel(key: key) { [weak self] in self?.phase = .unlocked })
            })
    }

    private func showLocked() {
        phase = .locked(
            UnlockModel(
                service: service, onUnlock: { [weak self] in self?.phase = .unlocked },
                onForgottenPassword: { [weak self] in self?.showRecovery() }))
    }

    private func showRecovery() {
        phase = .recovery(
            RecoveryModel(
                service: service, onUnlock: { [weak self] in self?.phase = .unlocked },
                onCancel: { [weak self] in self?.showLocked() }))
    }
}

extension VaultError {
    /// Any error of a `VaultService`; one it should not throw becomes `.storage` without its description,
    /// which could contain a name or a path.
    init(_ error: any Error) {
        self = error as? VaultError ?? .storage(code: -1)
    }
}
