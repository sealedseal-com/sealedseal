import Foundation
import SealedSealCore
import SealedSealUI

/// A place for vault keys that gives one back only after the user is recognized. One key for each vault.
public protocol BiometricKeyStore: Sendable {
    /// Neither this nor `holdsKey` ever shows a prompt.
    func device() -> BiometricDevice
    /// Throws `KeyStoreError.unsupported` when this build of the app may not use the store.
    func holdsKey(for vaultID: UUID) throws -> Bool
    /// Replaces the key stored for the vault, if there is one.
    func save(_ key: VaultKey, for vaultID: UUID) throws
    func removeKey(for vaultID: UUID) throws
    func removeAllKeys() throws
    /// Prepares the prompt, which appears only with `BiometricKeyRequest.key()`.
    func request(for vaultID: UUID, reason: String) -> any BiometricKeyRequest
}

/// One prompt.
public protocol BiometricKeyRequest: AnyObject, Sendable {
    func key() async throws -> VaultKey
    /// Closes the prompt. When called before `key()`, the prompt does not appear at all.
    func cancel()
}

public struct BiometricDevice: Sendable, Equatable {
    public enum Readiness: Sendable, Equatable {
        case ready, noPasscode, notEnrolled
        /// Too many attempts, not allowed for this app, a disconnected keyboard with Touch ID…
        case unavailable
    }

    /// `nil` without a sensor.
    public let method: BiometricMethod?
    public let readiness: Readiness
    /// Different after a finger or a face is added or removed, and rarely also after an update of the system.
    /// It says nothing about the fingers and faces themselves.
    public let enrollment: Data?

    public init(method: BiometricMethod?, readiness: Readiness, enrollment: Data?) {
        self.method = method
        self.readiness = readiness
        self.enrollment = enrollment
    }
}

public enum KeyStoreError: Error, Equatable, Sendable {
    case unsupported
    case notFound
    case cancelled
    /// The user was not recognized, or the enrollment changed.
    case notRecognized
    /// The system does not show the prompt now.
    case notAllowedNow
    case other(code: Int32)
}
