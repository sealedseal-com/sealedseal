import CryptoKit
import Foundation
import Testing

@testable import SealedSealCore

func cipher(_ id: UInt8 = 1) throws -> ChunkCipher {
    let vk = try VaultKey(rawBytes: Data(repeating: 7, count: 32))
    let fid = try FileID(bytes: Data(repeating: id, count: 16))
    return ChunkCipher(key: vk.fileKey(for: fid), fileID: fid)
}

@Test func roundTrip() throws {
    let c = try cipher()
    let p = Data("secret".utf8)
    let s = try c.seal(p, index: 3, isFinal: false)
    #expect(s.count == p.count + ChunkCipher.overhead)
    #expect(try c.open(s, index: 3, isFinal: false) == p)
}

@Test func sameInputSealsDifferently() throws {
    let c = try cipher()
    let p = Data(count: 64)
    #expect(try c.seal(p, index: 0, isFinal: true) != c.seal(p, index: 0, isFinal: true))
}

@Test func rejectsWrongIndex() throws {
    let c = try cipher()
    let s = try c.seal(Data(count: 8), index: 0, isFinal: false)
    #expect(throws: CoreError.authenticationFailed) { try c.open(s, index: 1, isFinal: false) }
}

@Test func rejectsWrongFinalFlag() throws {
    let c = try cipher()
    let s = try c.seal(Data(count: 8), index: 0, isFinal: false)
    #expect(throws: CoreError.authenticationFailed) { try c.open(s, index: 0, isFinal: true) }
}

@Test func rejectsChunkOfAnotherFile() throws {
    let s = try cipher(1).seal(Data(count: 8), index: 0, isFinal: true)
    #expect(throws: CoreError.authenticationFailed) { try cipher(2).open(s, index: 0, isFinal: true) }
}

/// The file identity is authenticated on its own, not only through the file key.
@Test func rejectsAnotherFileIDWithTheSameKey() throws {
    let key = SymmetricKey(size: .bits256)
    let s = try ChunkCipher(key: key, fileID: FileID()).seal(Data(count: 8), index: 0, isFinal: true)
    #expect(throws: CoreError.authenticationFailed) {
        try ChunkCipher(key: key, fileID: FileID()).open(s, index: 0, isFinal: true)
    }
}

@Test func rejectsFlippedBit() throws {
    let c = try cipher()
    let s = try c.seal(Data(count: 8), index: 0, isFinal: true)
    // The first byte of the nonce, the first byte of the ciphertext and the last byte of the tag.
    for position in [1, 13, s.count - 1] {
        var changed = s
        changed[position] ^= 1
        #expect(throws: CoreError.authenticationFailed) { try c.open(changed, index: 0, isFinal: true) }
    }
}

@Test func rejectsFutureVersion() throws {
    let c = try cipher()
    var s = try c.seal(Data(count: 8), index: 0, isFinal: true)
    s[0] = 2
    #expect(throws: CoreError.unsupportedVersion(2)) { try c.open(s, index: 0, isFinal: true) }
}

@Test func rejectsTooShortInput() throws {
    #expect(throws: CoreError.malformed) { try cipher().open(Data(count: 28), index: 0, isFinal: true) }
    #expect(throws: CoreError.malformed) { try cipher().open(Data(), index: 0, isFinal: true) }
}

/// CryptoKit would silently use AES-128 or AES-192.
@Test(arguments: [0, 128, 192, 512])
func rejectsKeyOtherThan256Bits(bits: Int) throws {
    let c = ChunkCipher(key: SymmetricKey(data: Data(count: bits / 8)), fileID: FileID())
    #expect(throws: CoreError.invalidKeyLength) { try c.seal(Data(count: 8), index: 0, isFinal: true) }
    #expect(throws: CoreError.invalidKeyLength) { try c.open(Data(count: 64), index: 0, isFinal: true) }
}

@Test func emptyPlaintextRoundTrips() throws {
    let c = try cipher()
    let s = try c.seal(Data(), index: 0, isFinal: true)
    #expect(try c.open(s, index: 0, isFinal: true) == Data())
}

/// A slice of `Data` does not start at index 0.
@Test func acceptsSlices() throws {
    let c = try cipher()
    let p = Data("..secret".utf8).dropFirst(2)
    let s = try c.seal(p, index: 0, isFinal: true)
    #expect(try c.open((Data(count: 5) + s).dropFirst(5), index: 0, isFinal: true) == Data("secret".utf8))
}

/// Pins the byte layout: decrypts a chunk with plain AES-GCM according to the documented format.
@Test func sealedChunkHasTheDocumentedLayout() throws {
    let key = SymmetricKey(size: .bits256)
    let id = Data((0..<16).map { UInt8($0) })
    let p = Data("secret".utf8)
    let s = try ChunkCipher(key: key, fileID: FileID(bytes: id)).seal(p, index: 0x0102_0304_0506_0708, isFinal: true)
    #expect(s[0] == 1)
    let aad = Data("SSF1".utf8) + id + Data([1, 2, 3, 4, 5, 6, 7, 8, 1])
    let box = try AES.GCM.SealedBox(
        nonce: AES.GCM.Nonce(data: s[1..<13]), ciphertext: s[13..<(s.count - 16)], tag: s.suffix(16))
    #expect(try AES.GCM.open(box, using: key, authenticating: aad) == p)
}
