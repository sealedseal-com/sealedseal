import CryptoKit
import Foundation

/// Encrypts and authenticates thumbnails with AES-256-GCM and the thumbnail key.
///
/// Sealed thumbnail: `version (1) ‖ nonce (12) ‖ ciphertext ‖ tag (16)`.
/// Authenticated data: ASCII `sealedseal/v1/thumbnail/` ‖ `FileID` (16).
public struct ThumbnailCipher: Sendable {
    private static let formatVersion: UInt8 = 1
    /// The number of bytes a sealed thumbnail is longer than its plaintext.
    private static let overhead = 29

    private let key: SymmetricKey

    public init(vaultKey: VaultKey) {
        key = vaultKey.thumbnailKey()
    }

    /// `id` is the file the thumbnail belongs to; it opens only with the same one.
    public func seal(_ image: Data, for id: FileID) throws -> Data {
        // Without an explicit nonce CryptoKit generates a random one.
        let box = try AES.GCM.seal(image, using: key, authenticating: authenticatedData(for: id))
        var sealed = Data(capacity: image.count + Self.overhead)
        sealed.append(Self.formatVersion)
        sealed.append(contentsOf: box.nonce)
        sealed.append(box.ciphertext)
        sealed.append(box.tag)
        return sealed
    }

    public func open(_ sealed: Data, for id: FileID) throws -> Data {
        guard sealed.count >= Self.overhead, let version = sealed.first else { throw CoreError.malformed }
        guard version == Self.formatVersion else { throw CoreError.unsupportedVersion(version) }
        do {
            let box = try AES.GCM.SealedBox(combined: sealed.dropFirst())
            return try AES.GCM.open(box, using: key, authenticating: authenticatedData(for: id))
        } catch {
            throw CoreError.authenticationFailed
        }
    }

    private func authenticatedData(for id: FileID) -> Data {
        Data("sealedseal/v1/thumbnail/".utf8) + id.bytes
    }
}
