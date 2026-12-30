import Foundation
import Observation

/// Unlocking with the password or with biometrics.
@MainActor @Observable
public final class UnlockModel {
    enum Form: Equatable {
        /// For the moment before it is known whether biometrics can be used.
        case unknown
        case biometrics(BiometricMethod)
        /// `alternative` is the way back to biometrics, if they can be used.
        case password(alternative: BiometricMethod?)
    }

    public var password = ""
    public private(set) var isWorking = false
    public private(set) var error: VaultError?
    private(set) var biometrics = BiometricStatus.unavailable
    private var isStatusKnown = false
    private var isPasswordChosen = false

    private let gate: VaultGate
    private let onUnlock: () -> Void
    private let onForgottenPassword: () -> Void

    init(gate: VaultGate, onUnlock: @escaping () -> Void, onForgottenPassword: @escaping () -> Void) {
        self.gate = gate
        self.onUnlock = onUnlock
        self.onForgottenPassword = onForgottenPassword
    }

    var form: Form {
        guard isStatusKnown else { return .unknown }
        return Self.form(for: biometrics, isPasswordChosen: isPasswordChosen)
    }

    static func form(for biometrics: BiometricStatus, isPasswordChosen: Bool) -> Form {
        guard biometrics.canUnlock, let method = biometrics.method else { return .password(alternative: nil) }
        return isPasswordChosen ? .password(alternative: method) : .biometrics(method)
    }

    func choosePassword() {
        guard !isWorking else { return }
        error = nil
        isPasswordChosen = true
    }

    /// The link back to biometrics: shows their form and opens the prompt at once.
    func chooseBiometrics() async {
        guard !isWorking else { return }
        error = nil
        password = ""
        isPasswordChosen = false
        await unlockWithBiometrics()
    }

    public var canSubmit: Bool { !isWorking && !password.isEmpty }

    public func submit() async {
        guard canSubmit else { return }
        isWorking = true
        error = nil
        defer { isWorking = false }
        do {
            try await gate.unlock(password: password)
            password = ""
            onUnlock()
        } catch {
            password = ""
            self.error = VaultError(error)
        }
    }

    func refreshBiometrics() async {
        biometrics = await gate.biometricStatus()
        isStatusKnown = true
        // Biometrics may have become usable while the user is typing.
        if !password.isEmpty { isPasswordChosen = true }
    }

    /// Also a typed password waits until the prompt is closed.
    func unlockWithBiometrics() async {
        guard !isWorking, biometrics.canUnlock else { return }
        isWorking = true
        error = nil
        defer { isWorking = false }
        do {
            try await gate.unlockWithBiometrics(reason: String(localized: Self.reason))
            password = ""
            onUnlock()
        } catch {
            // Says also whether the key is lost.
            await refreshBiometrics()
            switch VaultError(error) {
            case .biometricsCancelled, .biometricKeyLost: break
            case let error: self.error = error
            }
        }
    }

    private static var reason: LocalizedStringResource {
        #if os(macOS)
        // The system puts it into the sentence "SealedSeal is trying to …".
        .setup("unlock the vault")
        #else
        .setup("Unlock the vault")
        #endif
    }

    public func forgotPassword() {
        guard !isWorking else { return }
        password = ""
        onForgottenPassword()
    }
}

/// Unlocking with the recovery key and setting a new password, or joining the vault from iCloud in the same way.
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

    private let gate: VaultGate
    private let onUnlock: () -> Void
    private let onCancel: () -> Void
    private let onOutdated: (() async -> Void)?

    /// With `onOutdated` it joins the vault from iCloud; see `JoinModel`.
    init(
        gate: VaultGate, onUnlock: @escaping () -> Void, onCancel: @escaping () -> Void,
        onOutdated: (() async -> Void)? = nil
    ) {
        self.gate = gate
        self.onUnlock = onUnlock
        self.onCancel = onCancel
        self.onOutdated = onOutdated
    }

    public var canSubmit: Bool { !isWorking && !keyText.isEmpty && newPassword.problem == nil }

    public func submit() async {
        guard canSubmit else { return }
        isWorking = true
        failure = nil
        defer { isWorking = false }
        do {
            let key = try RecoveryKeyCode(parsing: keyText)
            if onOutdated == nil {
                try await gate.unlock(recoveryKey: key, newPassword: newPassword.password)
            } else {
                try await gate.joinVault(recoveryKey: key, newPassword: newPassword.password)
            }
            clear()
            onUnlock()
        } catch let error as RecoveryKeyCode.ParsingError {
            failure = .key(error)
        } catch {
            let error = VaultError(error)
            if let onOutdated, error.endsJoining { await onOutdated() } else { failure = .vault(error) }
        }
    }

    public func cancel() {
        guard !isWorking else { return }
        clear()
        onCancel()
    }

    /// Drops what was typed.
    func clear() {
        keyText = ""
        newPassword = NewPassword()
    }
}
