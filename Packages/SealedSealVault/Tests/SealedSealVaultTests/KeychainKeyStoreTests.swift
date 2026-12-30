import Foundation
import LocalAuthentication
import SealedSealCore
import SealedSealKeychain
import Security
import Testing

@testable import SealedSealVault

/// Only the values given to the Keychain and the meaning of its answers. The Keychain itself is never called.
@Suite(.timeLimit(.minutes(5)), .watchdog) struct KeychainKeyStoreTests {
    private let vaultID = UUID()

    private func expectItem(_ query: [CFString: Any]) {
        #expect(query[kSecClass] as? String == kSecClassGenericPassword as String)
        #expect(query[kSecAttrService] as? String == "com.sealedseal.vault-key")
        #expect(query[kSecUseDataProtectionKeychain] as? Bool == true)
        #expect(query[kSecAttrSynchronizable] == nil)
        #expect(query[kSecAttrAccessGroup] == nil)
    }

    @Test func newItemIsBoundToDeviceAndEnrollment() throws {
        let key = VaultKey()
        let item = try KeychainKeyStore.newItem(key, for: vaultID)
        expectItem(item)
        #expect(item[kSecAttrAccount] as? String == vaultID.uuidString)
        #expect(item[kSecValueData] as? Data == key.rawBytes)
        // It would be in conflict with the access control.
        #expect(item[kSecAttrAccessible] == nil)
        func access(_ protection: CFString, _ flags: SecAccessControlCreateFlags) -> SecAccessControl? {
            SecAccessControlCreateWithFlags(nil, protection, flags, nil)
        }
        let actual = item[kSecAttrAccessControl] as CFTypeRef
        #expect(CFEqual(actual, access(kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, .biometryCurrentSet)))
        // The comparison really sees the difference.
        #expect(!CFEqual(actual, access(kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, .biometryAny)))
        #expect(!CFEqual(actual, access(kSecAttrAccessibleWhenUnlockedThisDeviceOnly, .biometryCurrentSet)))
    }

    @Test func queriesAskForOneVault() {
        let context = LAContext()
        let lookup = VaultKeyReader.lookup(vaultID, context: context)
        let reading = VaultKeyReader.reading(vaultID, context: context)
        for query in [VaultKeyReader.item(vaultID), lookup, reading] {
            expectItem(query)
            #expect(query[kSecAttrAccount] as? String == vaultID.uuidString)
        }
        #expect(lookup[kSecReturnData] == nil)
        #expect(reading[kSecReturnData] as? Bool == true)
        #expect(reading[kSecUseAuthenticationContext] as? LAContext === context)
        expectItem(VaultKeyReader.allItems)
        #expect(VaultKeyReader.allItems[kSecAttrAccount] == nil)
    }

    @Test func answersOfKeychainAreUnderstood() throws {
        try VaultKeyReader.check(errSecSuccess)
        let errors: [(OSStatus, KeyStoreError)] = [
            (errSecMissingEntitlement, .unsupported), (errSecItemNotFound, .notFound),
            (errSecUserCanceled, .cancelled), (errSecAuthFailed, .notRecognized),
            (errSecInteractionNotAllowed, .notAllowedNow), (errSecIO, .other(code: errSecIO)),
        ]
        for (status, error) in errors { #expect(throws: error) { try VaultKeyReader.check(status) } }

        #expect(try KeychainKeyStore.isPresent(errSecSuccess))
        #expect(try KeychainKeyStore.isPresent(errSecInteractionNotAllowed))
        #expect(try !KeychainKeyStore.isPresent(errSecItemNotFound))
        #expect(throws: KeyStoreError.unsupported) { try KeychainKeyStore.isPresent(errSecMissingEntitlement) }
    }

    @Test func reasonsOfUnavailabilityAreUnderstood() {
        func readiness(_ code: LAError.Code) -> BiometricDevice.Readiness {
            KeychainKeyStore.readiness(of: NSError(domain: LAErrorDomain, code: code.rawValue))
        }
        #expect(readiness(.passcodeNotSet) == .noPasscode)
        #expect(readiness(.biometryNotEnrolled) == .notEnrolled)
        #expect(readiness(.biometryLockout) == .unavailable)
        #expect(readiness(.biometryNotAvailable) == .unavailable)
        #expect(KeychainKeyStore.readiness(of: nil) == .unavailable)
    }
}
