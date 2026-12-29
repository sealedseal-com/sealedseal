import CryptoKit
import Foundation

/// Encrypts and authenticates single chunks of one file with AES-256-GCM.
///
/// Sealed chunk: `version (1) ‖ nonce (12) ‖ ciphertext ‖ tag (16)`.
/// Authenticated data: ASCII `SSF1` ‖ `FileID` (16) ‖ index (UInt64, big-endian) ‖ isFinal (1).
public struct ChunkCipher: Sendable {
    public static let formatVersion: UInt8 = 1
    /// The number of bytes a sealed chunk is longer than its plaintext.
    public static let overhead = 29

    private let key: SymmetricKey
    private let fileID: FileID

    public init(key: SymmetricKey, fileID: FileID) {
        self.key = key
        self.fileID = fileID
    }

    public func seal(_ plaintext: Data, index: UInt64, isFinal: Bool) throws -> Data {
        // Without an explicit nonce CryptoKit generates a random one.
        let box = try AES.GCM.seal(
            plaintext, using: key, authenticating: authenticatedData(index: index, isFinal: isFinal))
        var sealed = Data(capacity: plaintext.count + Self.overhead)
        sealed.append(Self.formatVersion)
        sealed.append(contentsOf: box.nonce)
        sealed.append(box.ciphertext)
        sealed.append(box.tag)
        return sealed
    }

    public func open(_ sealed: Data, index: UInt64, isFinal: Bool) throws -> Data {
        guard sealed.count >= Self.overhead, let version = sealed.first else { throw CoreError.malformed }
        guard version == Self.formatVersion else { throw CoreError.unsupportedVersion(version) }
        do {
            let box = try AES.GCM.SealedBox(combined: sealed.dropFirst())
            return try AES.GCM.open(
                box, using: key, authenticating: authenticatedData(index: index, isFinal: isFinal))
        } catch {
            throw CoreError.authenticationFailed
        }
    }

    private func authenticatedData(index: UInt64, isFinal: Bool) -> Data {
        var data = Data("SSF1".utf8)
        data.append(fileID.bytes)
        withUnsafeBytes(of: index.bigEndian) { data.append(contentsOf: $0) }
        data.append(isFinal ? 1 : 0)
        return data
    }
}
