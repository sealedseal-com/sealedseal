import Foundation
import Observation

/// The part of the settings about the password and the recovery key. It works only while the vault is unlocked.
@MainActor @Observable
public final class KeySettingsModel {
    enum Screen {
        case overview
        case passwordChange(PasswordChangeModel)
        case recoveryKeyRequest(RecoveryKeyRequestModel)
        case recoveryKey(RecoveryKeyModel)
    }

    private(set) var screen = Screen.overview
    private(set) var isUnlocked = false
    /// Whether to tell that the password was changed.
    private(set) var isPasswordChanged = false

    private var isDamageFound = false
    private let service: any VaultService
    private let clipboard: RecoveryKeyClipboard

    init(service: any VaultService, clipboard: RecoveryKeyClipboard) {
        self.service = service
        self.clipboard = clipboard
    }

    /// Whether no recovery key opens the vault, so that the app offers a new one.
    var isRecoveryKeyDamaged: Bool { isUnlocked && isDamageFound }

    // MARK: Lock

    func vaultDidOpen() {
        isUnlocked = true
        isPasswordChanged = false
        Task { await checkRecoveryKey() }
    }

    /// Drops everything typed. Only a new recovery key stays until the user confirms it, because it cannot be shown
    /// again and the old one no longer works.
    func vaultDidLock() {
        isUnlocked = false
        isDamageFound = false
        isPasswordChanged = false
        if case .recoveryKey = screen { return }
        screen = .overview
    }

    func checkRecoveryKey() async {
        isDamageFound = (try? await service.needsNewRecoveryKey()) ?? false
    }

    // MARK: Screens

    func startPasswordChange() {
        guard isUnlocked, case .overview = screen else { return }
        isPasswordChanged = false
        screen = .passwordChange(
            PasswordChangeModel(service: service) { [weak self] finished in
                self?.isPasswordChanged = true
                // Another screen, also a newer form, may be open when the window was closed or the vault locked meanwhile.
                if case .passwordChange(let shown) = self?.screen, shown === finished { self?.screen = .overview }
            })
    }

    func startRecoveryKeyRequest() {
        guard isUnlocked, case .overview = screen else { return }
        isPasswordChanged = false
        screen = .recoveryKeyRequest(
            RecoveryKeyRequestModel(service: service) { [weak self] in self?.showRecoveryKey($0) })
    }

    /// Leaves a form, also when the window is closed. A running password change goes on without its form, so that the
    /// typed passwords do not stay when it fails. A running request for a recovery key stays; it drops its password
    /// itself. A new recovery key must be confirmed instead.
    public func cancel() {
        switch screen {
        case .passwordChange: screen = .overview
        case .recoveryKeyRequest(let form) where !form.isWorking: screen = .overview
        default: break
        }
    }

    /// Whatever is on the screen, also after a lock: the old key no longer works.
    private func showRecoveryKey(_ key: RecoveryKeyCode) {
        isDamageFound = false
        screen = .recoveryKey(
            RecoveryKeyModel(key: key, clipboard: clipboard) { [weak self] in self?.screen = .overview })
    }
}

/// Changing the password after entering the current one.
@MainActor @Observable
final class PasswordChangeModel {
    var currentPassword = ""
    var newPassword = NewPassword()
    private(set) var isWorking = false
    private(set) var error: VaultError?

    private let service: any VaultService
    private let onChange: (PasswordChangeModel) -> Void

    init(service: any VaultService, onChange: @escaping (PasswordChangeModel) -> Void) {
        self.service = service
        self.onChange = onChange
    }

    var canSubmit: Bool { !isWorking && !currentPassword.isEmpty && newPassword.problem == nil }

    func submit() async {
        guard canSubmit else { return }
        isWorking = true
        error = nil
        defer { isWorking = false }
        do {
            try await service.changePassword(from: currentPassword, to: newPassword.password)
            currentPassword = ""
            newPassword = NewPassword()
            onChange(self)
        } catch {
            currentPassword = ""
            self.error = VaultError(error)
        }
    }
}

/// Asking for the password before a new recovery key is created.
@MainActor @Observable
final class RecoveryKeyRequestModel {
    var password = ""
    private(set) var isWorking = false
    private(set) var error: VaultError?

    private let service: any VaultService
    private let onCreate: (RecoveryKeyCode) -> Void

    init(service: any VaultService, onCreate: @escaping (RecoveryKeyCode) -> Void) {
        self.service = service
        self.onCreate = onCreate
    }

    var canSubmit: Bool { !isWorking && !password.isEmpty }

    func submit() async {
        guard canSubmit else { return }
        isWorking = true
        error = nil
        defer { isWorking = false }
        do {
            let key = try await service.replaceRecoveryKey(password: password)
            password = ""
            onCreate(key)
        } catch {
            password = ""
            self.error = VaultError(error)
        }
    }
}
