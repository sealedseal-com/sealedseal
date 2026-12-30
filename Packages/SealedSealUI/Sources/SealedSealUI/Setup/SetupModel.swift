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

    private let gate: VaultGate
    private let onCreate: (RecoveryKeyCode) -> Void

    init(gate: VaultGate, onCreate: @escaping (RecoveryKeyCode) -> Void) {
        self.gate = gate
        self.onCreate = onCreate
    }

    public var canSubmit: Bool { !isWorking && newPassword.problem == nil }

    public func submit() async {
        guard canSubmit else { return }
        isWorking = true
        error = nil
        defer { isWorking = false }
        do {
            let key = try await gate.createVault(password: newPassword.password)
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
    /// Whether to tell that the key was copied.
    private(set) var isCopied = false

    static let messageDuration = Duration.seconds(10)

    private var copyCount = 0
    private let clipboard: RecoveryKeyClipboard
    private let onConfirm: () -> Void

    init(key: RecoveryKeyCode, clipboard: RecoveryKeyClipboard, onConfirm: @escaping () -> Void) {
        self.key = key
        self.clipboard = clipboard
        self.onConfirm = onConfirm
    }

    func copy() {
        copyCount += 1
        isCopied = clipboard.copy(key)
        guard isCopied else { return }
        Task { [weak self, copyCount, sleep = clipboard.sleep] in
            await sleep(Self.messageDuration)
            // A newer copy shows the message for its own time.
            if self?.copyCount == copyCount { self?.isCopied = false }
        }
    }

    public func confirm() {
        guard isWrittenDown else { return }
        onConfirm()
    }
}
