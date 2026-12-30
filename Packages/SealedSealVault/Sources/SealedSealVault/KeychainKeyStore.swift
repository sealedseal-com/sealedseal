import Foundation
import LocalAuthentication
import SealedSealCore
import SealedSealKeychain
import SealedSealUI
import Security

/// Vault keys in the data protection Keychain of this device, never synced. An item is bound to the fingers or faces
/// enrolled when it was stored and to the passcode of the device; the system makes it unreadable when either changes.
public struct KeychainKeyStore: BiometricKeyStore {
    public init() {}

    public func device() -> BiometricDevice {
        let context = LAContext()
        var error: NSError?
        let isReady = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error)
        let method: BiometricMethod? =
            switch context.biometryType {
            case .touchID: .touchID
            case .faceID: .faceID
            default: nil
            }
        return BiometricDevice(
            method: method, readiness: isReady ? .ready : Self.readiness(of: error),
            enrollment: context.domainState.biometry.stateHash)
    }

    public func holdsKey(for vaultID: UUID) throws -> Bool {
        let context = LAContext()
        context.interactionNotAllowed = true
        return try Self.isPresent(
            SecItemCopyMatching(VaultKeyReader.lookup(vaultID, context: context) as CFDictionary, nil))
    }

    public func save(_ key: VaultKey, for vaultID: UUID) throws {
        try removeKey(for: vaultID)
        try VaultKeyReader.check(SecItemAdd(try Self.newItem(key, for: vaultID) as CFDictionary, nil))
    }

    public func removeKey(for vaultID: UUID) throws { try Self.delete(VaultKeyReader.item(vaultID)) }

    public func removeAllKeys() throws { try Self.delete(VaultKeyReader.allItems) }

    public func request(for vaultID: UUID, reason: String) -> any BiometricKeyRequest {
        VaultKeyReader().request(for: vaultID, reason: reason)
    }

    // MARK: Attributes

    static func newItem(_ key: VaultKey, for vaultID: UUID) throws -> [CFString: Any] {
        guard
            let access = SecAccessControlCreateWithFlags(
                nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, .biometryCurrentSet, nil)
        else { throw KeyStoreError.other(code: errSecParam) }
        return VaultKeyReader.item(vaultID).merging([kSecAttrAccessControl: access, kSecValueData: key.rawBytes]) { $1 }
    }

    // MARK: Results

    static func readiness(of error: NSError?) -> BiometricDevice.Readiness {
        guard let error, error.domain == LAErrorDomain else { return .unavailable }
        return switch LAError.Code(rawValue: error.code) {
        case .passcodeNotSet: .noPasscode
        case .biometryNotEnrolled: .notEnrolled
        default: .unavailable
        }
    }

    /// Anything unclear counts as present, so that a passing failure does not turn the unlocking off.
    static func isPresent(_ status: OSStatus) throws -> Bool {
        switch status {
        case errSecItemNotFound: false
        case errSecMissingEntitlement: throw KeyStoreError.unsupported
        default: true
        }
    }

    private static func delete(_ query: [CFString: Any]) throws {
        do { try VaultKeyReader.check(SecItemDelete(query as CFDictionary)) } catch KeyStoreError.notFound {}
    }
}
