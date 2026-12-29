import CryptoKit
import Foundation

/// Random 128-bit identity of a file. It is not secret; the file key and every chunk are bound to it.
public struct FileID: Hashable, Sendable, Codable {
    private static let length = 16

    public let bytes: Data

    /// Creates a new random identifier.
    public init() {
        var generator = SystemRandomNumberGenerator()
        bytes = Data((0..<Self.length).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }

    public init(bytes: Data) throws {
        guard bytes.count == Self.length else { throw CoreError.invalidFileID }
        self.bytes = Data(bytes)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(bytes: container.decode(Data.self, forKey: .bytes))
    }
}

/// The 256-bit key of the whole vault. Data is never encrypted with it directly, only with the keys derived from it.
public struct VaultKey: Sendable {
    private static let length = 32

    private let key: SymmetricKey

    /// Creates a new random key.
    public init() {
        key = SymmetricKey(size: .bits256)
    }

    public init(rawBytes: Data) throws {
        guard rawBytes.count == Self.length else { throw CoreError.invalidKeyLength }
        key = SymmetricKey(data: rawBytes)
    }

    /// The readable key, meant only for wrapping. It must never be stored or logged.
    public var rawBytes: Data {
        key.withUnsafeBytes { Data($0) }
    }

    public func catalogKey() -> SymmetricKey {
        subkey(info: Data("sealedseal/v1/catalog".utf8))
    }

    public func thumbnailKey() -> SymmetricKey {
        subkey(info: Data("sealedseal/v1/thumbnail".utf8))
    }

    public func fileKey(for id: FileID) -> SymmetricKey {
        subkey(info: Data("sealedseal/v1/file/".utf8) + id.bytes)
    }

    /// HKDF-SHA256 with an empty salt. The `info` strings are part of the format and must not change.
    private func subkey(info: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: key, info: info, outputByteCount: Self.length)
    }
}
