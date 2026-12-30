import Foundation
import LocalAuthentication
import SealedSealCore
import Security

/// One prompt.
public protocol BiometricKeyRequest: AnyObject, Sendable {
    func key() async throws -> VaultKey
    /// Closes the prompt. When called before `key()`, the prompt does not appear at all.
    func cancel()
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

/// Reads the vault keys that `KeychainKeyStore` of the app has stored in the data protection Keychain of this device.
///
/// It can neither store nor delete one, whatever the answer is. A share extension sees another state of biometrics than
/// the app although it can read the key, so nothing it learns says that the key of the app is lost.
public struct VaultKeyReader: Sendable {
    private static let service = "com.sealedseal.vault-key"

    public init() {}

    /// Prepares the prompt, which appears only with `BiometricKeyRequest.key()`.
    public func request(for vaultID: UUID, reason: String) -> any BiometricKeyRequest {
        Request(vaultID: vaultID, reason: reason)
    }

    // MARK: Attributes

    /// Without an access group the system uses the first one of the app.
    package static var allItems: [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecUseDataProtectionKeychain: true,
        ]
    }

    package static func item(_ vaultID: UUID) -> [CFString: Any] {
        allItems.merging([kSecAttrAccount: vaultID.uuidString]) { $1 }
    }

    package static func lookup(_ vaultID: UUID, context: LAContext) -> [CFString: Any] {
        item(vaultID).merging([kSecMatchLimit: kSecMatchLimitOne, kSecUseAuthenticationContext: context]) { $1 }
    }

    package static func reading(_ vaultID: UUID, context: LAContext) -> [CFString: Any] {
        lookup(vaultID, context: context).merging([kSecReturnData: true]) { $1 }
    }

    // MARK: Results

    package static func check(_ status: OSStatus) throws {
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

    // MARK: Prompt

    /// `LAContext` may be used from any thread, but is not marked so.
    private final class Request: BiometricKeyRequest, @unchecked Sendable {
        private let vaultID: UUID
        private let context = LAContext()

        init(vaultID: UUID, reason: String) {
            self.vaultID = vaultID
            context.localizedReason = reason
            // The app has its own field for the password, the extension takes none.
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
