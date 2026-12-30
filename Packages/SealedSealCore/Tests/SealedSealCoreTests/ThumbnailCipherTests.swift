import CryptoKit
import Foundation
import Testing

@testable import SealedSealCore

private func thumbnailCipher(_ keyByte: UInt8 = 7) throws -> ThumbnailCipher {
    ThumbnailCipher(vaultKey: try VaultKey(rawBytes: Data(repeating: keyByte, count: 32)))
}

private func fileID(_ byte: UInt8 = 1) throws -> FileID {
    try FileID(bytes: Data(repeating: byte, count: 16))
}

private let image = Data((0..<50_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })

@Test func thumbnailRoundTrips() throws {
    let c = try thumbnailCipher()
    let sealed = try c.seal(image, for: fileID())
    #expect(sealed.count == image.count + 29)
    #expect(try c.open(sealed, for: fileID()) == image)
}

@Test func emptyThumbnailRoundTrips() throws {
    let c = try thumbnailCipher()
    let sealed = try c.seal(Data(), for: fileID())
    #expect(sealed.count == 29)
    #expect(try c.open(sealed, for: fileID()).isEmpty)
}

@Test func thumbnailOfAnotherFileIsRejected() throws {
    let c = try thumbnailCipher()
    let sealed = try c.seal(image, for: fileID(1))
    #expect(throws: CoreError.authenticationFailed) { try c.open(sealed, for: fileID(2)) }
}

@Test func thumbnailFromAnotherVaultIsRejected() throws {
    let sealed = try thumbnailCipher(7).seal(image, for: fileID())
    #expect(throws: CoreError.authenticationFailed) { try thumbnailCipher(8).open(sealed, for: fileID()) }
}

@Test func changedThumbnailIsRejected() throws {
    let c = try thumbnailCipher()
    let sealed = try c.seal(image, for: fileID())
    // The first byte of the nonce, the first byte of the ciphertext and the last byte of the tag.
    for position in [1, 13, sealed.count - 1] {
        var changed = sealed
        changed[position] ^= 1
        #expect(throws: CoreError.authenticationFailed) { try c.open(changed, for: fileID()) }
    }
    #expect(throws: CoreError.authenticationFailed) { try c.open(sealed.dropLast(), for: fileID()) }
}

@Test func thumbnailOfFutureVersionIsRejected() throws {
    let c = try thumbnailCipher()
    var sealed = try c.seal(image, for: fileID())
    sealed[0] = 2
    #expect(throws: CoreError.unsupportedVersion(2)) { try c.open(sealed, for: fileID()) }
}

@Test func tooShortThumbnailIsRejected() throws {
    let c = try thumbnailCipher()
    #expect(throws: CoreError.malformed) { try c.open(Data(), for: fileID()) }
    #expect(throws: CoreError.malformed) { try c.open(Data([1]) + Data(count: 27), for: fileID()) }
    // The length is checked before the version, as in `ChunkCipher`.
    #expect(throws: CoreError.malformed) { try c.open(Data([2]), for: fileID()) }
}

@Test func sameThumbnailSealsDifferently() throws {
    let c = try thumbnailCipher()
    #expect(try c.seal(image, for: fileID()) != c.seal(image, for: fileID()))
}

/// A slice of `Data` does not start at index 0.
@Test func sealedThumbnailMayBeASlice() throws {
    let c = try thumbnailCipher()
    let slice = (Data(count: 5) + (try c.seal(image, for: fileID()))).dropFirst(5)
    #expect(try c.open(slice, for: fileID()) == image)
}

/// Pins the byte layout: decrypts a thumbnail with plain AES-GCM according to the documented format.
@Test func sealedThumbnailHasTheDocumentedLayout() throws {
    let id = Data((0..<16).map { UInt8($0) })
    let sealed = try thumbnailCipher().seal(image, for: FileID(bytes: id))
    #expect(sealed[0] == 1)
    let key = HKDF<SHA256>.deriveKey(
        inputKeyMaterial: SymmetricKey(data: Data(repeating: 7, count: 32)), salt: Data(),
        info: Data("sealedseal/v1/thumbnail".utf8), outputByteCount: 32)
    let box = try AES.GCM.SealedBox(
        nonce: AES.GCM.Nonce(data: sealed[1..<13]), ciphertext: sealed[13..<(sealed.count - 16)],
        tag: sealed.suffix(16))
    #expect(try AES.GCM.open(box, using: key, authenticating: Data("sealedseal/v1/thumbnail/".utf8) + id) == image)
}
