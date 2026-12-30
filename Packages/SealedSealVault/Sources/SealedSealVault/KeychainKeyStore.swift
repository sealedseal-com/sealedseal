import Foundation
import LocalAuthentication
import SealedSealCore
import SealedSealUI
import Security

/// Vault keys in the data protection Keychain of this device, never synced. An item is bound to the fingers or faces
/// enrolled when it was stored and to the passcode of the device; the system makes it unreadable when either changes.
public struct KeychainKeyStore: BiometricKeyStore {
    private static let service = "com.sealedseal.vault-key"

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
        return try Self.isPresent(SecItemCopyMatching(Self.lookup(vaultID, context: context) as CFDictionary, nil))
    }

    public func save(_ key: VaultKey, for vaultID: UUID) throws {
        try removeKey(for: vaultID)
        try Self.check(SecItemAdd(try Self.newItem(key, for: vaultID) as CFDictionary, nil))
    }

    public func removeKey(for vaultID: UUID) throws { try Self.delete(Self.item(vaultID)) }

    public func removeAllKeys() throws { try Self.delete(Self.allItems) }

    public func request(for vaultID: UUID, reason: String) -> any BiometricKeyRequest {
        Request(vaultID: vaultID, reason: reason)
    }

    // MARK: Attributes

    /// Without an access group the system uses the first one of the app.
    static var allItems: [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecUseDataProtectionKeychain: true,
        ]
    }

    static func item(_ vaultID: UUID) -> [CFString: Any] {
        allItems.merging([kSecAttrAccount: vaultID.uuidString]) { $1 }
    }

    static func newItem(_ key: VaultKey, for vaultID: UUID) throws -> [CFString: Any] {
        guard
            let access = SecAccessControlCreateWithFlags(
                nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, .biometryCurrentSet, nil)
        else { throw KeyStoreError.other(code: errSecParam) }
        return item(vaultID).merging([kSecAttrAccessControl: access, kSecValueData: key.rawBytes]) { $1 }
    }

    static func lookup(_ vaultID: UUID, context: LAContext) -> [CFString: Any] {
        item(vaultID).merging([kSecMatchLimit: kSecMatchLimitOne, kSecUseAuthenticationContext: context]) { $1 }
    }

    static func reading(_ vaultID: UUID, context: LAContext) -> [CFString: Any] {
        lookup(vaultID, context: context).merging([kSecReturnData: true]) { $1 }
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

    static func check(_ status: OSStatus) throws {
        switch status {
        case errSecSuccess: return
        case errSecMissingEntitlement: throw KeyStoreError.unsupported
        case errSecItemNotFound: throw KeyStoreError.notFound
        case errSecUserCanceled: throw KeyStoreError.cancelled
        case errSecAuthFailed: throw KeyStoreError.notRecognized
        case errSecInteractionNotAllowed: throw KeyStoreError.notAllowedNow
        default: throw KeyStoreError.other(code: status)
        }
    }

    private static func delete(_ query: [CFString: Any]) throws {
        do { try check(SecItemDelete(query as CFDictionary)) } catch KeyStoreError.notFound {}
    }

    // MARK: Prompt

    /// `LAContext` may be used from any thread, but is not marked so.
    private final class Request: BiometricKeyRequest, @unchecked Sendable {
        private let vaultID: UUID
        private let context = LAContext()

        init(vaultID: UUID, reason: String) {
            self.vaultID = vaultID
            context.localizedReason = reason
            // The app has its own field for the password.
            context.localizedFallbackTitle = ""
        }

        /// The Keychain blocks the thread for as long as the prompt is shown, so it must not be one of Swift.
        func key() async throws -> VaultKey {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result { try self.read() })
                }
            }
        }

        func cancel() { context.invalidate() }

        private func read() throws -> VaultKey {
            var result: CFTypeRef?
            try check(SecItemCopyMatching(reading(vaultID, context: context) as CFDictionary, &result))
            guard let data = result as? Data, let key = try? VaultKey(rawBytes: data) else {
                throw KeyStoreError.notFound
            }
            return key
        }
    }
}
