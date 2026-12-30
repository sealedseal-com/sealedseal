import Observation

/// Joining the vault found in iCloud with its password.
@MainActor @Observable
public final class JoinModel {
    public var password = ""
    public private(set) var isWorking = false
    public private(set) var error: VaultError?

    private let gate: VaultGate
    private let onJoin: () -> Void
    private let onForgottenPassword: () -> Void
    private let onOutdated: () async -> Void

    /// `onOutdated` is called when there is no longer a vault to join, or it is already on this device.
    init(
        gate: VaultGate, onJoin: @escaping () -> Void, onForgottenPassword: @escaping () -> Void,
        onOutdated: @escaping () async -> Void
    ) {
        self.gate = gate
        self.onJoin = onJoin
        self.onForgottenPassword = onForgottenPassword
        self.onOutdated = onOutdated
    }

    public var canSubmit: Bool { !isWorking && !password.isEmpty }

    public func submit() async {
        guard canSubmit else { return }
        isWorking = true
        error = nil
        defer { isWorking = false }
        do {
            try await gate.joinVault(password: password)
            password = ""
            onJoin()
        } catch {
            password = ""
            let error = VaultError(error)
            if error.endsJoining { await onOutdated() } else { self.error = error }
        }
    }

    public func forgotPassword() {
        guard !isWorking else { return }
        password = ""
        onForgottenPassword()
    }
}

extension VaultError {
    /// Whether to find out again what to offer. A lock may have come after the vault was stored on this device.
    var endsJoining: Bool {
        switch self {
        case .locked, .vaultAlreadyExists, .cloudVaultNotFound: true
        default: false
        }
    }
}
