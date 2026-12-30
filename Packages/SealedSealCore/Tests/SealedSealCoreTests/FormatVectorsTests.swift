import CryptoKit
import Foundation
import Testing

@testable import SealedSealCore

// The vectors in `Vectors/format-v1.json` are frozen: existing vaults are stored this way. When one of these tests
// fails, fix the code, never the file. The inputs are listed in `docs/format-v1.md`; all of them are made up.

private let password = "p\u{159}\u{ED}li\u{161}"

/// The outputs of format version 1; byte strings are in hex.
private struct Vectors: Decodable {
    let catalogKey: String
    let thumbnailKey: String
    let fileKey: String
    let passwordKey: String
    let sealedChunk: String
    let sealedThumbnail: String
    let sealedEntry: String
    let sealedEntryWithAllFields: String
    let sealedTombstone: String
    let recoveryKey: String
    let header: VaultHeader

    static func load() throws -> Vectors {
        let url = try #require(
            Bundle.module.url(forResource: "format-v1", withExtension: "json", subdirectory: "Vectors"))
        return try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: url))
    }
}

private func vaultKey() throws -> VaultKey {
    try VaultKey(rawBytes: Data(repeating: 7, count: 32))
}

private func fileID() throws -> FileID {
    try FileID(bytes: Data(repeating: 1, count: 16))
}

/// The entry in `sealedEntry`, which was sealed before `originalDate` and `deletedAt` existed.
private func olderEntry() throws -> CatalogEntry {
    CatalogEntry(
        id: try fileID(), parentID: try FileID(bytes: Data(repeating: 2, count: 16)),
        name: "N\u{E1}jemn\u{ED} smlouva.pdf", kind: .pdf,
        layout: ChunkLayout(chunkSize: 4_194_304, plaintextLength: 10_000_000),
        createdAt: Date(timeIntervalSince1970: 1_700_000_000),
        modifiedAt: Date(timeIntervalSince1970: 1_700_000_100.5),
        trashedAt: Date(timeIntervalSince1970: 1_700_000_200))
}

/// No real entry has both new dates, because a deletion drops the original one; the format allows it.
private func entryWithAllFields() throws -> CatalogEntry {
    var entry = try olderEntry()
    entry.originalDate = Date(timeIntervalSince1970: 1_600_000_000.25)
    entry.deletedAt = Date(timeIntervalSince1970: 1_700_000_300.5)
    return entry
}

private func hex(_ key: SymmetricKey) -> String {
    key.withUnsafeBytes { $0.map { String(format: "%02x", $0) }.joined() }
}

private func bytes(_ hex: String) throws -> Data {
    let digits = Array(hex)
    try #require(digits.count.isMultiple(of: 2))
    return try Data(
        stride(from: 0, to: digits.count, by: 2).map { start in
            try #require(UInt8(String(digits[start...(start + 1)]), radix: 16))
        })
}

@Test func hkdfOutputsMatchVectors() throws {
    let vectors = try Vectors.load()
    let vaultKey = try vaultKey()
    #expect(hex(vaultKey.catalogKey()) == vectors.catalogKey)
    #expect(hex(vaultKey.thumbnailKey()) == vectors.thumbnailKey)
    #expect(hex(vaultKey.fileKey(for: try fileID())) == vectors.fileKey)
}

@Test func argon2OutputMatchesVector() throws {
    let parameters = KDFParameters(salt: Data(repeating: 2, count: 16), opsLimit: 1, memLimitBytes: 8 * 1024 * 1024)
    let key = try Argon2idHasher().deriveKey(password: password, parameters: parameters)
    #expect(try hex(key) == Vectors.load().passwordKey)
}

@Test func storedChunkStillOpens() throws {
    let cipher = ChunkCipher(key: try vaultKey().fileKey(for: fileID()), fileID: try fileID())
    let plaintext = try cipher.open(bytes(Vectors.load().sealedChunk), index: 0, isFinal: true)
    #expect(plaintext == Data("sealedseal".utf8))
}

@Test func storedThumbnailStillOpens() throws {
    let sealed = try bytes(Vectors.load().sealedThumbnail)
    #expect(try ThumbnailCipher(vaultKey: vaultKey()).open(sealed, for: fileID()) == Data("sealedseal".utf8))
}

@Test func storedEntriesStillOpen() throws {
    let vectors = try Vectors.load()
    let cipher = CatalogCipher(vaultKey: try vaultKey())
    let full = try cipher.open(bytes(vectors.sealedEntryWithAllFields), recordName: "rec-1")
    #expect(try full == entryWithAllFields())
    let tombstone = try cipher.open(bytes(vectors.sealedTombstone), recordName: "rec-1")
    #expect(try tombstone == entryWithAllFields().tombstone(at: Date(timeIntervalSince1970: 1_700_000_300.5)))
}

/// The header, the entry and the chunk were made before `originalDate` and `deletedAt` existed.
@Test func vaultStoredBeforeTheNewDatesStillOpens() throws {
    let vectors = try Vectors.load()
    let vaultKey = try vectors.header.unlock(password: password)
    let entry = try CatalogCipher(vaultKey: vaultKey).open(bytes(vectors.sealedEntry), recordName: "rec-1")
    #expect(entry.originalDate == nil)
    #expect(entry.deletedAt == nil)
    #expect(try entry == olderEntry())
    let cipher = ChunkCipher(key: vaultKey.fileKey(for: entry.id), fileID: entry.id)
    #expect(try cipher.open(bytes(vectors.sealedChunk), index: 0, isFinal: true) == Data("sealedseal".utf8))
}

/// The chunk size of new files is a part of the frozen format.
@Test func newFilesHaveChunksOfFourMebibytes() {
    #expect(ChunkLayout.defaultChunkSize == 4_194_304)
}

/// An entry written by a later app with one more optional field still opens; the field is ignored.
@Test func entryWithAnUnknownFieldStillOpens() throws {
    let json =
        #"{"addedLater":{"a":[1]},"createdAt":0,"id":{"bytes":"AQEBAQEBAQEBAQEBAQEBAQ=="},"kind":"folder","#
        + #""modifiedAt":0,"name":"a"}"#
    let box = try AES.GCM.seal(
        Data(json.utf8), using: vaultKey().catalogKey(), authenticating: Data("sealedseal/v1/catalog/rec-1".utf8))
    let sealed = Data([1]) + (try #require(box.combined))
    let start = Date(timeIntervalSince1970: 0)
    let expected = CatalogEntry(
        id: try fileID(), parentID: nil, name: "a", kind: .folder, layout: nil, createdAt: start, modifiedAt: start)
    #expect(try CatalogCipher(vaultKey: vaultKey()).open(sealed, recordName: "rec-1") == expected)
}

@Test func storedHeaderStillUnlocks() throws {
    let vectors = try Vectors.load()
    #expect(vectors.header.version == 1)
    #expect(vectors.header.vaultID == UUID(uuidString: "00000000-0000-0000-0000-000000000001"))
    #expect(try vectors.header.unlock(password: password).rawBytes == vaultKey().rawBytes)
    let recoveryKey = try RecoveryKey(rawBytes: bytes(vectors.recoveryKey))
    #expect(try vectors.header.unlock(recoveryKey: recoveryKey).rawBytes == vaultKey().rawBytes)
}
