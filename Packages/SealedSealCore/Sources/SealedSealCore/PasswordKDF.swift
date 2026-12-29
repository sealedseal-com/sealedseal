import CryptoKit
import Foundation
import Sodium

/// Argon2id parameters. They are stored with the vault, so they can be raised over time. They are not secret.
public struct KDFParameters: Sendable, Equatable, Codable {
    static let saltLength = 16
    /// The accepted costs. A header comes from CloudKit, so a damaged one must not start an absurdly expensive
    /// derivation. The lower bounds are the minimums of libsodium. Raising the parameters of new vaults above
    /// the upper bounds requires a new header version, so that an older app reports `unsupportedVersion`
    /// instead of a corrupted header.
    private static let opsLimits = 1...20
    private static let memLimitsBytes = 8192...(1024 * 1024 * 1024)

    /// 16 random bytes, new for every wrapping.
    public let salt: Data
    /// The number of passes over the memory.
    public let opsLimit: Int
    public let memLimitBytes: Int

    public init(salt: Data, opsLimit: Int, memLimitBytes: Int) {
        self.salt = salt
        self.opsLimit = opsLimit
        self.memLimitBytes = memLimitBytes
    }

    /// The parameters for new passwords: a fresh random salt, 3 passes and 64 MiB.
    public static func standard() -> KDFParameters {
        var generator = SystemRandomNumberGenerator()
        let salt = Data((0..<saltLength).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
        return KDFParameters(salt: salt, opsLimit: 3, memLimitBytes: 64 * 1024 * 1024)
    }

    /// Whether the values are within the accepted bounds. The device may still not have enough memory for them.
    var isValid: Bool {
        salt.count == Self.saltLength && Self.opsLimits.contains(opsLimit)
            && Self.memLimitsBytes.contains(memLimitBytes)
    }
}

/// Derives the key that wraps the vault key from a password.
public protocol PasswordHashing: Sendable {
    func deriveKey(password: String, parameters: KDFParameters) throws -> SymmetricKey
}

/// Argon2id from libsodium with a 256-bit output.
public struct Argon2idHasher: PasswordHashing {
    private static let keyLength = 32

    public init() {}

    /// The password is normalized to Unicode NFC, because keyboards on Mac and iPhone can produce different forms.
    ///
    /// Throws `CoreError.kdfFailed` when the library refuses the parameters or cannot get enough memory.
    public func deriveKey(password: String, parameters: KDFParameters) throws -> SymmetricKey {
        // Swift-Sodium 0.11.0 crashes on negative limits, so they must not reach it.
        guard parameters.opsLimit >= 0, parameters.memLimitBytes >= 0,
            let key = Sodium().pwHash.hash(
                outputLength: Self.keyLength,
                passwd: Array(password.precomposedStringWithCanonicalMapping.utf8),
                salt: Array(parameters.salt),
                opsLimit: parameters.opsLimit,
                memLimit: parameters.memLimitBytes,
                alg: .Argon2ID13)
        else { throw CoreError.kdfFailed }
        return SymmetricKey(data: key)
    }
}
