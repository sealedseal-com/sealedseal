import Foundation
import Observation

/// A new password typed twice.
public struct NewPassword: Equatable {
    public enum Problem: Equatable { case tooShort, different }

    /// Not decided by the specification; a question for the owner.
    public static let minimumLength = 12

    public var password = ""
    public var confirmation = ""

    public init() {}

    public var problem: Problem? {
        if password.count < Self.minimumLength { return .tooShort }
        return password == confirmation ? nil : .different
    }

    /// What to tell the user while typing; `nil` until there is something to correct.
    public var visibleProblem: Problem? {
        switch problem {
        case .tooShort: password.isEmpty || confirmation.isEmpty ? nil : .tooShort
        case .different: password.hasPrefix(confirmation) ? nil : .different
        case nil: nil
        }
    }
}

/// Creating a vault.
@MainActor @Observable
public final class SetupModel {
    public var newPassword = NewPassword()
    public private(set) var isWorking = false
    public private(set) var error: VaultError?

    private let service: any VaultService
    private let onCreate: (RecoveryKeyCode) -> Void

    init(service: any VaultService, onCreate: @escaping (RecoveryKeyCode) -> Void) {
        self.service = service
        self.onCreate = onCreate
    }

    public var canSubmit: Bool { !isWorking && newPassword.problem == nil }

    public func submit() async {
        guard canSubmit else { return }
        isWorking = true
        error = nil
        defer { isWorking = false }
        do {
            let key = try await service.createVault(password: newPassword.password)
            newPassword = NewPassword()
            onCreate(key)
        } catch {
            self.error = VaultError(error)
        }
    }
}

/// Showing the recovery key, once and only until the user confirms that it is written down.
@MainActor @Observable
public final class RecoveryKeyModel {
    public let key: RecoveryKeyCode
    public var isWrittenDown = false

    private let onConfirm: () -> Void

    init(key: RecoveryKeyCode, onConfirm: @escaping () -> Void) {
        self.key = key
        self.onConfirm = onConfirm
    }

    public func confirm() {
        guard isWrittenDown else { return }
        onConfirm()
    }
}
