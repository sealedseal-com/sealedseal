import Foundation
import Observation

/// Unlocking with the password.
@MainActor @Observable
public final class UnlockModel {
    public var password = ""
    public private(set) var isWorking = false
    public private(set) var error: VaultError?

    private let service: any VaultService
    private let onUnlock: () -> Void
    private let onForgottenPassword: () -> Void

    init(service: any VaultService, onUnlock: @escaping () -> Void, onForgottenPassword: @escaping () -> Void) {
        self.service = service
        self.onUnlock = onUnlock
        self.onForgottenPassword = onForgottenPassword
    }

    public var canSubmit: Bool { !isWorking && !password.isEmpty }

    public func submit() async {
        guard canSubmit else { return }
        isWorking = true
        error = nil
        defer { isWorking = false }
        do {
            try await service.unlock(password: password)
            password = ""
            onUnlock()
        } catch {
            password = ""
            self.error = VaultError(error)
        }
    }

    public func forgotPassword() {
        guard !isWorking else { return }
        password = ""
        onForgottenPassword()
    }
}

/// Unlocking with the recovery key and setting a new password.
@MainActor @Observable
public final class RecoveryModel {
    public enum Failure: Equatable {
        case key(RecoveryKeyCode.ParsingError)
        case vault(VaultError)
    }

    public var keyText = ""
    public var newPassword = NewPassword()
    public private(set) var isWorking = false
    public private(set) var failure: Failure?

    private let service: any VaultService
    private let onUnlock: () -> Void
    private let onCancel: () -> Void

    init(service: any VaultService, onUnlock: @escaping () -> Void, onCancel: @escaping () -> Void) {
        self.service = service
        self.onUnlock = onUnlock
        self.onCancel = onCancel
    }

    public var canSubmit: Bool { !isWorking && !keyText.isEmpty && newPassword.problem == nil }

    public func submit() async {
        guard canSubmit else { return }
        isWorking = true
        failure = nil
        defer { isWorking = false }
        do {
            let key = try RecoveryKeyCode(parsing: keyText)
            try await service.unlock(recoveryKey: key, newPassword: newPassword.password)
            keyText = ""
            newPassword = NewPassword()
            onUnlock()
        } catch let error as RecoveryKeyCode.ParsingError {
            failure = .key(error)
        } catch {
            failure = .vault(VaultError(error))
        }
    }

    public func cancel() {
        guard !isWorking else { return }
        keyText = ""
        newPassword = NewPassword()
        onCancel()
    }
}
