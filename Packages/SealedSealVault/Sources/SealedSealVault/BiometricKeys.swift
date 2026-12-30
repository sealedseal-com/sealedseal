import Foundation
import SealedSealCore
import SealedSealKeychain
import SealedSealUI

/// Knows for which vaults the unlocking with biometrics is on, and finds out when a key was lost and why.
public struct BiometricKeys: Sendable {
    /// Vault identifiers, each with `BiometricDevice.enrollment` from the time when the key was stored. The system
    /// deletes a key silently, so this is the only trace that there was one. Nothing in it is secret.
    static let defaultsKey = "biometricUnlock"

    private let store: any BiometricKeyStore
    /// Safe to use from any thread, as documented.
    private nonisolated(unsafe) let defaults: UserDefaults

    public init(store: any BiometricKeyStore, defaults: UserDefaults = .standard) {
        self.store = store
        self.defaults = defaults
    }

    func status(of vaultID: UUID) -> BiometricStatus {
        let device = store.device()
        let isHeld: Bool
        do { isHeld = try store.holdsKey(for: vaultID) } catch KeyStoreError.unsupported { return .unavailable } catch {
            isHeld = true
        }
        let key: BiometricStatus.Key =
            if let enrollment = enrollments[vaultID.uuidString] {
                // The system makes the key unreadable in the first two cases, even if it still lists it.
                switch device.readiness {
                case .noPasscode: .lost(.passcodeRemoved)
                case .notEnrolled: .lost(.enrollmentChanged)
                case .ready, .unavailable:
                    isHeld ? .on : .lost(device.hasChanged(since: enrollment) ? .enrollmentChanged : .keyMissing)
                }
            } else {
                .off
            }
        return BiometricStatus(method: device.method, isReady: device.readiness == .ready, key: key)
    }

    /// The key must come from unlocking the header with this identifier.
    func turnOn(_ key: VaultKey, for vaultID: UUID) throws {
        let device = store.device()
        guard device.method != nil, device.readiness == .ready else { throw VaultError.biometricsUnavailable }
        try mappingKeyErrors { try store.save(key, for: vaultID) }
        enrollments[vaultID.uuidString] = device.enrollment ?? Data()
    }

    /// The key goes first: if it cannot be removed, the unlocking stays visibly on.
    func turnOff(for vaultID: UUID) throws {
        try mappingKeyErrors { try store.removeKey(for: vaultID) }
        enrollments[vaultID.uuidString] = nil
    }

    /// The user got in without the lost key and was told about it.
    func forgetLostKey(of vaultID: UUID) {
        if case .lost = status(of: vaultID).key { try? turnOff(for: vaultID) }
    }

    /// For a new vault: no key of an earlier one may stay on the device.
    func forgetEverything() {
        try? store.removeAllKeys()
        enrollments = [:]
    }

    // MARK: Unlocking

    /// Checks that there is something to ask for, without showing anything yet.
    func request(for vaultID: UUID, reason: String) throws -> any BiometricKeyRequest {
        let status = status(of: vaultID)
        if case .lost(let loss) = status.key { throw VaultError.biometricKeyLost(loss) }
        guard status.canUnlock else { throw VaultError.biometricsUnavailable }
        return store.request(for: vaultID, reason: reason)
    }

    /// Turns the answer into the key, or finds out that the key is lost.
    func key(from answer: Result<VaultKey, any Error>, for vaultID: UUID) throws -> VaultKey {
        let device = store.device()
        let hasChanged = enrollments[vaultID.uuidString].map { device.hasChanged(since: $0) } ?? false
        do {
            let key = try mappingKeyErrors { try answer.get() }
            // The key is valid, so only an update of the system changed the value.
            if hasChanged, let enrollment = device.enrollment { enrollments[vaultID.uuidString] = enrollment }
            return key
        } catch VaultError.biometricsNotRecognized where hasChanged {
            try? store.removeKey(for: vaultID)
            throw VaultError.biometricKeyLost(.enrollmentChanged)
        } catch VaultError.biometricKeyLost {
            // An unreadable item must not look like a working one.
            try? store.removeKey(for: vaultID)
            guard case .lost(let loss) = status(of: vaultID).key else { throw VaultError.biometricKeyLost(.keyMissing) }
            throw VaultError.biometricKeyLost(loss)
        }
    }

    private var enrollments: [String: Data] {
        get { defaults.dictionary(forKey: Self.defaultsKey) as? [String: Data] ?? [:] }
        nonmutating set { defaults.set(newValue, forKey: Self.defaultsKey) }
    }

    /// Keeps nothing of an unexpected error except its code.
    private func mappingKeyErrors<T>(_ body: () throws -> T) throws -> T {
        do { return try body() } catch let error as KeyStoreError {
            throw switch error {
            case .unsupported, .notAllowedNow: VaultError.biometricsUnavailable
            case .notFound: VaultError.biometricKeyLost(.keyMissing)
            case .cancelled: VaultError.biometricsCancelled
            case .notRecognized: VaultError.biometricsNotRecognized
            case .other(let code): VaultError.storage(code: code)
            }
        } catch { throw VaultError.storage(code: -1) }
    }
}

extension BiometricDevice {
    /// Unknown values say nothing.
    fileprivate func hasChanged(since stored: Data) -> Bool {
        guard let enrollment, !stored.isEmpty else { return false }
        return enrollment != stored
    }
}
