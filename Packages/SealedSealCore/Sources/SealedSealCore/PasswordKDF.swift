import CryptoKit
import Foundation
import Sodium

/// Argon2id parameters. They are stored with the vault, so they can be raised over time. They are not secret.
public struct KDFParameters: Sendable, Equatable, Codable {
    static let saltLength = 16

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

    /// Whether the values make sense at all. Whether the device can afford them is up to the library.
    var isValid: Bool {
        salt.count == Self.saltLength && opsLimit > 0 && memLimitBytes > 0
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
        guard parameters.isValid,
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
