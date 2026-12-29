import Foundation
import Observation
import SealedSealCore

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
        case unlocked(VaultBrowser)
    }

    public private(set) var phase = Phase.loading
    /// The open file; it covers the main window of the unlocked vault.
    public private(set) var viewer: ViewerModel?
    /// Whether the content of the window is hidden because the app is not active.
    public internal(set) var isCovered = false
    public let service: any VaultService

    /// Tells an unlocking that was running during a lock from a later one.
    private var lockCount = 0
    /// Ends when all locks so far are finished.
    private var pendingLock: Task<Void, Never>?
    /// The vault was locked while it was being created or while its recovery key was shown.
    private var isLockedDuringSetup = false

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
        await beginLocking().value
    }

    /// Hides everything at once and wipes the keys outside the main actor; the task ends when they are wiped.
    ///
    /// Typed passwords and recovery keys are dropped too. Only a new recovery key stays on the screen until the user
    /// confirms it, because it cannot be shown again.
    @discardableResult
    public func beginLocking() -> Task<Void, Never> {
        lockCount += 1
        switch phase {
        case .unlocked(let browser):
            // The content disappears first; wiping the keys may take a moment.
            browser.close()
            showLocked()
        case .locked, .recovery: showLocked()
        case .recoveryKey: isLockedDuringSetup = true
        case .setup(let setup):
            // A running creation already has its own copy of the password.
            setup.newPassword = NewPassword()
            if setup.isWorking { isLockedDuringSetup = true }
        case .loading, .failed: break
        }
        let locking = Task.detached(priority: .userInitiated) { [service, pendingLock] in
            await service.lock()
            await pendingLock?.value
        }
        pendingLock = locking
        return locking
    }

    private func showSetup() {
        phase = .setup(
            SetupModel(service: service) { [weak self] key in
                self?.showRecoveryKey(key)
            })
    }

    private func showRecoveryKey(_ key: RecoveryKeyCode) {
        phase = .recoveryKey(
            RecoveryKeyModel(key: key) { [weak self] in
                guard let self else { return }
                if isLockedDuringSetup { showLocked() } else { showUnlocked() }
            })
        // The lock may have come before the vault was created and unlocked.
        if isLockedDuringSetup { beginLocking() }
    }

    /// A lock during the unlocking wins, even if the service has finished the unlocking after it.
    private func didUnlock(startedAt count: Int) {
        if count == lockCount { showUnlocked() } else { beginLocking() }
    }

    private func showUnlocked() {
        phase = .unlocked(
            VaultBrowser(
                service: service, onOpenFile: { [weak self] in self?.openViewer(for: $0) },
                onLocked: { [weak self] in self?.beginLocking() }))
    }

    private func openViewer(for entry: CatalogEntry) {
        guard case .unlocked(let browser) = phase else { return }
        viewer?.close()
        viewer = ViewerModel(
            service: service, entry: entry, folderItems: browser.items,
            folderName: browser.currentFolder?.entry.name, onClose: { [weak self] in self?.viewer = nil },
            onLocked: { [weak self] in self?.beginLocking() })
    }

    private func showLocked() {
        viewer?.close()
        viewer = nil
        let count = lockCount
        phase = .locked(
            UnlockModel(
                service: service, waitForLock: { [weak self] in await self?.pendingLock?.value },
                onUnlock: { [weak self] in self?.didUnlock(startedAt: count) },
                onForgottenPassword: { [weak self] in self?.showRecovery() }))
    }

    private func showRecovery() {
        let count = lockCount
        phase = .recovery(
            RecoveryModel(
                service: service, waitForLock: { [weak self] in await self?.pendingLock?.value },
                onUnlock: { [weak self] in self?.didUnlock(startedAt: count) },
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
