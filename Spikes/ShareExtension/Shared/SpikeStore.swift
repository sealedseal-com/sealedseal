import CryptoKit
import Foundation
import LocalAuthentication
import SealedSealCore
import Security
import ShareSpikeKit

/// Texts of the results and the state of biometrics, passed from the extension to the app and back through the Keychain
/// group of the app. Nothing private is in them. An App Group would have to be registered in the developer account.
enum SharedItems {
    static let results = "com.sealedseal.share-spike.results"
    static let enrollment = "com.sealedseal.share-spike.enrollment"

    /// Without an access group a new item goes to the first group of the process, which is that of the app in both.
    static func save(_ data: Data, as account: String, in service: String) -> Bool {
        let item = query(service).merging([kSecAttrAccount: account]) { $1 }
        let status = SecItemUpdate(item as CFDictionary, [kSecValueData: data] as CFDictionary)
        guard status == errSecItemNotFound else { return status == errSecSuccess }
        // The measurement goes on also when the device locks.
        let new = item.merging([
            kSecValueData: data, kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]) { $1 }
        return SecItemAdd(new as CFDictionary, nil) == errSecSuccess
    }

    static func all(in service: String) -> [Data] {
        let search = query(service).merging([kSecReturnData: true, kSecMatchLimit: kSecMatchLimitAll]) { $1 }
        var result: CFTypeRef?
        SecItemCopyMatching(search as CFDictionary, &result)
        return result as? [Data] ?? []
    }

    static func deleteAll() {
        for service in [results, enrollment] { SecItemDelete(query(service) as CFDictionary) }
    }

    static func journal(_ title: String) -> RunJournal {
        let account = UUID().uuidString
        return RunJournal(title: title) { save($0, as: account, in: results) }
    }

    private static func query(_ service: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecUseDataProtectionKeychain: true]
    }
}

/// A made-up key, stored with the same attributes as the vault key of the real app.
enum SpikeKey {
    /// Without an access group: a search goes through all groups of the process, a new item goes to the first one.
    private static var item: [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword, kSecAttrService: "com.sealedseal.share-spike.key",
            kSecAttrAccount: "made-up", kSecUseDataProtectionKeychain: true,
        ]
    }

    static func create() -> OSStatus {
        delete()
        guard
            let access = SecAccessControlCreateWithFlags(
                nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, .biometryCurrentSet, nil)
        else { return errSecParam }
        let new = item.merging([kSecAttrAccessControl: access, kSecValueData: VaultKey().rawBytes]) { $1 }
        return SecItemAdd(new as CFDictionary, nil)
    }

    static func delete() { SecItemDelete(item as CFDictionary) }

    /// Shows the prompt and blocks the thread until it is answered.
    static func read(with context: LAContext) -> (status: OSStatus, key: VaultKey?) {
        let query = item.merging([kSecReturnData: true, kSecUseAuthenticationContext: context]) { $1 }
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return (status, (result as? Data).flatMap { try? VaultKey(rawBytes: $0) })
    }

    /// `nil` when biometrics are not available.
    static func enrollmentHash() -> Data? {
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) else { return nil }
        return context.domainState.biometry.stateHash.map { Data(SHA256.hash(data: $0)) }
    }
}

func megabytes(_ bytes: Int) -> String { "\((bytes + 524_288) >> 20) MB" }

func secondsText(_ seconds: Double) -> String { String(format: "%.2f s", seconds) }

func seconds(since start: ContinuousClock.Instant) -> Double { (ContinuousClock.now - start) / .seconds(1) }

/// Only the domain and the code. A description may contain the name of a file.
func errorCode(_ error: (any Error)?) -> String {
    guard let error = error as NSError? else { return "–" }
    let code = "\(error.domain) \(error.code)"
    guard let cause = error.underlyingErrors.first as NSError? else { return code }
    return "\(code) (\(cause.domain) \(cause.code))"
}
