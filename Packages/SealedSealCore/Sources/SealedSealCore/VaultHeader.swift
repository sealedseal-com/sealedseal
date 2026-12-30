import CryptoKit
import Foundation

/// 256 random bits that open the vault when the password is forgotten.
public struct RecoveryKey: Sendable, Equatable {
    private static let length = 32

    fileprivate let key: SymmetricKey

    /// Creates a new random key.
    public init() {
        key = SymmetricKey(size: .bits256)
    }

    public init(rawBytes: Data) throws {
        guard rawBytes.count == Self.length else { throw CoreError.invalidKeyLength }
        key = SymmetricKey(data: rawBytes)
    }

    /// The readable key, meant only for showing it to the user once. It must never be stored or logged.
    public var rawBytes: Data {
        key.withUnsafeBytes { Data($0) }
    }
}

/// The vault key wrapped with the password and with the recovery key. It contains nothing readable.
///
/// Wrapped key: `nonce (12) ‖ ciphertext (32) ‖ tag (16)`, AES-256-GCM.
/// Authenticated data: ASCII `sealedseal/v1/wrap/password` or `sealedseal/v1/wrap/recovery` ‖ `vaultID` (16).
public struct VaultHeader: Sendable, Equatable, Codable {
    private static let currentVersion: UInt8 = 1
    private static let wrappedLength = 60

    /// The strings are part of the format and must not change.
    private enum Purpose: String {
        case password = "sealedseal/v1/wrap/password"
        case recovery = "sealedseal/v1/wrap/recovery"
    }

    public let version: UInt8
    public let vaultID: UUID
    public let kdf: KDFParameters
    public let wrappedByPassword: Data
    public let wrappedByRecovery: Data

    /// Whether the recovery part has a wrong length, so that the vault needs a new recovery key
    /// (`replacingRecoveryKey`). `false` does not mean that the part is intact: damage that keeps the length
    /// cannot be detected without the recovery key.
    public var isRecoveryPartDamaged: Bool {
        wrappedByRecovery.count != Self.wrappedLength
    }

    /// Whether some part is damaged in a way that can be seen without the password. `false` does not mean that the
    /// header is intact.
    public var isVisiblyDamaged: Bool {
        !kdf.isValid || wrappedByPassword.count != Self.wrappedLength || isRecoveryPartDamaged
    }

    init(version: UInt8, vaultID: UUID, kdf: KDFParameters, wrappedByPassword: Data, wrappedByRecovery: Data) {
        self.version = version
        self.vaultID = vaultID
        self.kdf = kdf
        self.wrappedByPassword = wrappedByPassword
        self.wrappedByRecovery = wrappedByRecovery
    }

    /// Throws `CoreError.unsupportedVersion` for a newer header, whose other fields may be different.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(UInt8.self, forKey: .version)
        try Self.checkVersion(version)
        vaultID = try container.decode(UUID.self, forKey: .vaultID)
        kdf = try container.decode(KDFParameters.self, forKey: .kdf)
        wrappedByPassword = try container.decode(Data.self, forKey: .wrappedByPassword)
        wrappedByRecovery = try container.decode(Data.self, forKey: .wrappedByRecovery)
    }

    /// Creates a new vault: a random vault key and recovery key, and the header that wraps the vault key with both.
    public static func create(
        password: String, hasher: any PasswordHashing = Argon2idHasher(), kdf: KDFParameters = .standard()
            // swiftlint:disable:next large_tuple
    ) throws -> (header: VaultHeader, vaultKey: VaultKey, recoveryKey: RecoveryKey) {
        let vaultID = UUID()
        let vaultKey = VaultKey()
        let recoveryKey = RecoveryKey()
        let header = VaultHeader(
            version: currentVersion, vaultID: vaultID, kdf: kdf,
            wrappedByPassword: try wrap(vaultKey, password: password, hasher: hasher, kdf: kdf, vaultID: vaultID),
            wrappedByRecovery: try wrap(vaultKey, with: recoveryKey.key, purpose: .recovery, vaultID: vaultID))
        return (header, vaultKey, recoveryKey)
    }

    /// Throws `CoreError.wrongPassword` when the password does not fit and `CoreError.corruptedHeader` when
    /// its password part is visibly damaged. Damage that keeps the lengths cannot be told from a wrong password.
    /// A damaged recovery part does not matter here; check `isRecoveryPartDamaged`.
    public func unlock(password: String, hasher: any PasswordHashing = Argon2idHasher()) throws -> VaultKey {
        try Self.checkVersion(version)
        guard kdf.isValid, wrappedByPassword.count == Self.wrappedLength else { throw CoreError.corruptedHeader }
        let key = try hasher.deriveKey(password: password, parameters: kdf)
        guard let vaultKey = unwrap(wrappedByPassword, with: key, purpose: .password) else {
            throw CoreError.wrongPassword
        }
        return vaultKey
    }

    /// Works even when the password part of the header is damaged.
    /// Throws `CoreError.authenticationFailed` when the recovery key does not fit and
    /// `CoreError.corruptedHeader` when the recovery part has a wrong length.
    public func unlock(recoveryKey: RecoveryKey) throws -> VaultKey {
        try Self.checkVersion(version)
        guard !isRecoveryPartDamaged else { throw CoreError.corruptedHeader }
        guard let vaultKey = unwrap(wrappedByRecovery, with: recoveryKey.key, purpose: .recovery) else {
            throw CoreError.authenticationFailed
        }
        return vaultKey
    }

    /// Wraps the vault key with a new password; the recovery key stays valid.
    ///
    /// `vaultKey` must come from unlocking this header. A key of another vault cannot be detected here.
    public func changingPassword(
        to newPassword: String, vaultKey: VaultKey, hasher: any PasswordHashing = Argon2idHasher(),
        kdf: KDFParameters = .standard()
    ) throws -> VaultHeader {
        try Self.checkVersion(version)
        return VaultHeader(
            version: version, vaultID: vaultID, kdf: kdf,
            wrappedByPassword: try Self.wrap(
                vaultKey, password: newPassword, hasher: hasher, kdf: kdf, vaultID: vaultID),
            wrappedByRecovery: wrappedByRecovery)
    }

    /// Wraps the vault key with a new random recovery key; the password stays valid.
    ///
    /// The old recovery key does not open the new header, but it still opens any older copy of the header.
    /// `vaultKey` must come from unlocking this header. A key of another vault cannot be detected here.
    public func replacingRecoveryKey(vaultKey: VaultKey) throws -> (header: VaultHeader, recoveryKey: RecoveryKey) {
        try Self.checkVersion(version)
        let recoveryKey = RecoveryKey()
        let header = VaultHeader(
            version: version, vaultID: vaultID, kdf: kdf, wrappedByPassword: wrappedByPassword,
            wrappedByRecovery: try Self.wrap(vaultKey, with: recoveryKey.key, purpose: .recovery, vaultID: vaultID))
        return (header, recoveryKey)
    }

    private static func checkVersion(_ version: UInt8) throws {
        guard version == currentVersion else { throw CoreError.unsupportedVersion(version) }
    }

    private static func wrap(
        _ vaultKey: VaultKey, password: String, hasher: any PasswordHashing, kdf: KDFParameters, vaultID: UUID
    ) throws -> Data {
        guard kdf.isValid else { throw CoreError.malformed }
        let key = try hasher.deriveKey(password: password, parameters: kdf)
        return try wrap(vaultKey, with: key, purpose: .password, vaultID: vaultID)
    }

    private static func wrap(
        _ vaultKey: VaultKey, with key: SymmetricKey, purpose: Purpose, vaultID: UUID
    ) throws -> Data {
        // Without an explicit nonce CryptoKit generates a random one.
        let box = try AES.GCM.seal(
            vaultKey.rawBytes, using: key, authenticating: authenticatedData(purpose, vaultID: vaultID))
        return Data(box.nonce) + box.ciphertext + box.tag
    }

    /// Returns `nil` when the key does not fit or the data was changed.
    private func unwrap(_ wrapped: Data, with key: SymmetricKey, purpose: Purpose) -> VaultKey? {
        guard let box = try? AES.GCM.SealedBox(combined: wrapped),
            let rawBytes = try? AES.GCM.open(
                box, using: key, authenticating: Self.authenticatedData(purpose, vaultID: vaultID))
        else { return nil }
        return try? VaultKey(rawBytes: rawBytes)
    }

    private static func authenticatedData(_ purpose: Purpose, vaultID: UUID) -> Data {
        Data(purpose.rawValue.utf8) + withUnsafeBytes(of: vaultID.uuid) { Data($0) }
    }
}
