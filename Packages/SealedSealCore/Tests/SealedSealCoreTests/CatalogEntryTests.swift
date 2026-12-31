import CryptoKit
import Foundation
import Testing

@testable import SealedSealCore

private let record = "3F2C9A6E-0000-4000-8000-000000000001"

private func catalogCipher(_ keyByte: UInt8 = 7) throws -> CatalogCipher {
    CatalogCipher(vaultKey: try VaultKey(rawBytes: Data(repeating: keyByte, count: 32)))
}

private func fileEntry(name: String = "Nájemní smlouva.pdf") throws -> CatalogEntry {
    CatalogEntry(
        id: try FileID(bytes: Data(repeating: 1, count: 16)),
        parentID: try FileID(bytes: Data(repeating: 2, count: 16)),
        name: name,
        kind: .pdf,
        layout: ChunkLayout(plaintextLength: 10_000_000),
        createdAt: Date(timeIntervalSince1970: 1_700_000_000),
        modifiedAt: Date(timeIntervalSince1970: 1_700_000_100.5),
        trashedAt: Date(timeIntervalSince1970: 1_700_000_200))
}

private func datedEntry() throws -> CatalogEntry {
    var entry = try fileEntry()
    entry.originalDate = Date(timeIntervalSince1970: 1_600_000_000.25)
    return entry
}

private func folderEntry(name: String = "Doklady") -> CatalogEntry {
    CatalogEntry(
        id: FileID(), parentID: nil, name: name, kind: .folder, layout: nil,
        createdAt: Date(timeIntervalSince1970: 0), modifiedAt: Date(timeIntervalSince1970: -1), trashedAt: nil)
}

private func authenticatedData(_ recordName: String) -> Data {
    Data("sealedseal/v1/catalog/".utf8) + Data(recordName.utf8)
}

/// Seals any bytes as a valid entry, to test what happens after a successful decryption.
private func sealRaw(_ json: String) throws -> Data {
    let key = try VaultKey(rawBytes: Data(repeating: 7, count: 32)).catalogKey()
    let box = try AES.GCM.seal(Data(json.utf8), using: key, authenticating: authenticatedData(record))
    return Data([1]) + (try #require(box.combined))
}

@Test func entryRoundTrips() throws {
    let c = try catalogCipher()
    let entry = try fileEntry()
    #expect(try c.open(c.seal(entry, recordName: record), recordName: record) == entry)
}

@Test func originalDateRoundTrips() throws {
    let c = try catalogCipher()
    let entry = try datedEntry()
    #expect(try c.open(c.seal(entry, recordName: record), recordName: record) == entry)
}

@Test func folderRoundTrips() throws {
    let c = try catalogCipher()
    let entry = folderEntry()
    let opened = try c.open(c.seal(entry, recordName: record), recordName: record)
    #expect(opened == entry)
    #expect(opened.layout == nil)
}

@Test func tombstoneRoundTrips() throws {
    let c = try catalogCipher()
    let entry = try datedEntry()
    let time = Date(timeIntervalSince1970: 1_700_000_300.5)
    let tombstone = entry.tombstone(at: time)
    // Everything a deleted file leaves behind.
    let expected = CatalogEntry(
        id: entry.id, parentID: entry.parentID, name: "", kind: .pdf, layout: entry.layout,
        createdAt: entry.createdAt, modifiedAt: time, originalDate: nil, trashedAt: nil, deletedAt: time)
    #expect(tombstone == expected)

    let opened = try c.open(c.seal(tombstone, recordName: record), recordName: record)
    #expect(opened == tombstone)
    #expect(opened.layout?.chunkCount == entry.layout?.chunkCount)
}

@Test func folderTombstoneRoundTrips() throws {
    let c = try catalogCipher()
    let tombstone = folderEntry().tombstone(at: Date(timeIntervalSince1970: 1_700_000_300))
    #expect(tombstone.name.isEmpty)
    #expect(tombstone.kind == .folder)
    #expect(try c.open(c.seal(tombstone, recordName: record), recordName: record) == tombstone)
}

@Test(arguments: ["", "a/b \"c\" \\ \n.pdf", String(repeating: "👩‍👩‍👧", count: 1000) + ".pdf"])
func unusualNamesRoundTrip(name: String) throws {
    let c = try catalogCipher()
    let entry = try fileEntry(name: name)
    let opened = try c.open(c.seal(entry, recordName: record), recordName: record)
    // Compared as bytes, because `String` treats different Unicode normalizations as equal.
    #expect(Data(opened.name.utf8) == Data(name.utf8))
}

/// Converting a date to seconds since 1970 may round it below a microsecond, but only the first time.
@Test func currentDateKeepsItsPrecision() throws {
    let c = try catalogCipher()
    var entry = try fileEntry()
    entry.modifiedAt = Date()
    let once = try c.open(c.seal(entry, recordName: record), recordName: record)
    #expect(abs(once.modifiedAt.timeIntervalSince(entry.modifiedAt)) < 0.000_001)
    #expect(try c.open(c.seal(once, recordName: record), recordName: record) == once)
}

@Test func sealedEntryDoesNotContainName() throws {
    // An ASCII name too: JSON could escape the other one.
    for name in ["Nájemní smlouva.pdf", "contract.pdf"] {
        let sealed = try catalogCipher().seal(fileEntry(name: name), recordName: record)
        #expect(sealed.range(of: Data(name.utf8)) == nil)
    }
}

@Test func sameEntrySealsDifferently() throws {
    let c = try catalogCipher()
    let entry = try fileEntry()
    #expect(try c.seal(entry, recordName: record) != c.seal(entry, recordName: record))
}

@Test func entryCannotMoveToAnotherRecord() throws {
    let c = try catalogCipher()
    let sealed = try c.seal(fileEntry(), recordName: record)
    for other in ["another", record + "0", ""] {
        #expect(throws: CoreError.authenticationFailed) { try c.open(sealed, recordName: other) }
    }
}

@Test func entryFromAnotherVaultIsRejected() throws {
    let sealed = try catalogCipher(7).seal(fileEntry(), recordName: record)
    #expect(throws: CoreError.authenticationFailed) { try catalogCipher(8).open(sealed, recordName: record) }
}

@Test func changedEntryIsRejected() throws {
    let c = try catalogCipher()
    let sealed = try c.seal(fileEntry(), recordName: record)
    // The first byte of the nonce, the first byte of the ciphertext and the last byte of the tag.
    for position in [1, 13, sealed.count - 1] {
        var changed = sealed
        changed[position] ^= 1
        #expect(throws: CoreError.authenticationFailed) { try c.open(changed, recordName: record) }
    }
    #expect(throws: CoreError.authenticationFailed) { try c.open(sealed.dropLast(), recordName: record) }
}

@Test func entryOfFutureVersionIsRejected() throws {
    let c = try catalogCipher()
    var sealed = try c.seal(fileEntry(), recordName: record)
    sealed[0] = 2
    #expect(throws: CoreError.unsupportedVersion(2)) { try c.open(sealed, recordName: record) }
}

@Test func tooShortEntryIsRejected() throws {
    let c = try catalogCipher()
    #expect(throws: CoreError.malformed) { try c.open(Data(), recordName: record) }
    #expect(throws: CoreError.malformed) { try c.open(Data([1]) + Data(count: 27), recordName: record) }
    // The length is checked before the version, as in `ChunkCipher`.
    #expect(throws: CoreError.malformed) { try c.open(Data([2]), recordName: record) }
}

/// A slice of `Data` does not start at index 0.
@Test func sealedEntryMayBeASlice() throws {
    let c = try catalogCipher()
    let entry = try fileEntry()
    let slice = (Data(count: 5) + (try c.seal(entry, recordName: record))).dropFirst(5)
    #expect(try c.open(slice, recordName: record) == entry)
}

/// Such an entry could never be opened again, so it must not be sealed.
@Test func invalidEntryIsNotSealed() throws {
    let c = try catalogCipher()
    var folder = folderEntry()
    folder.layout = ChunkLayout(plaintextLength: 1)
    var file = try fileEntry()
    file.layout = ChunkLayout(chunkSize: 0, plaintextLength: 1)
    var undated = try fileEntry()
    undated.createdAt = Date(timeIntervalSince1970: .nan)
    var datedFolder = folderEntry()
    datedFolder.originalDate = Date(timeIntervalSince1970: 0)
    var nonsensicallyDated = try fileEntry()
    nonsensicallyDated.originalDate = Date(timeIntervalSince1970: .infinity)
    for entry in [folder, file, undated, datedFolder, nonsensicallyDated] {
        #expect(throws: CoreError.malformed) { try c.seal(entry, recordName: record) }
    }
}

@Test func deletionDateMustBeFinite() throws {
    let tombstone = try fileEntry().tombstone(at: Date(timeIntervalSince1970: .infinity))
    #expect(throws: CoreError.malformed) { try catalogCipher().seal(tombstone, recordName: record) }
}

/// The errors of `JSONDecoder` can quote the content, so they must not get out.
@Test(arguments: [
    "", "not JSON", "{}",
    #"{"createdAt":0,"id":{"bytes":"AQ=="},"kind":"pdf","modifiedAt":0,"name":"a"}"#,
    #"{"createdAt":0,"id":{"bytes":"AQEBAQEBAQEBAQEBAQEBAQ=="},"kind":"secret","modifiedAt":0,"name":"a"}"#,
    #"{"createdAt":0,"id":{"bytes":"AQEBAQEBAQEBAQEBAQEBAQ=="},"kind":"folder","#
        + #""layout":{"chunkSize":1,"plaintextLength":1},"modifiedAt":0,"name":"a"}"#,
    #"{"createdAt":0,"id":{"bytes":"AQEBAQEBAQEBAQEBAQEBAQ=="},"kind":"folder","modifiedAt":0,"name":"a","#
        + #""originalDate":0}"#,
])
func unreadableContentIsMalformed(json: String) throws {
    let sealed = try sealRaw(json)
    #expect(throws: CoreError.malformed) { try catalogCipher().open(sealed, recordName: record) }
}

/// Decrypts an entry with plain AES-GCM according to the documented format.
private func openRaw(_ sealed: Data) throws -> String? {
    let key = try VaultKey(rawBytes: Data(repeating: 7, count: 32)).catalogKey()
    let box = try AES.GCM.SealedBox(
        nonce: AES.GCM.Nonce(data: sealed[1..<13]), ciphertext: sealed[13..<(sealed.count - 16)],
        tag: sealed.suffix(16))
    return String(bytes: try AES.GCM.open(box, using: key, authenticating: authenticatedData(record)), encoding: .utf8)
}

/// Pins the byte layout and the JSON. An entry without `originalDate` is the same as before the property was added.
@Test func sealedEntryHasTheDocumentedLayout() throws {
    let sealed = try catalogCipher().seal(fileEntry(), recordName: record)
    #expect(sealed[0] == 1)
    let expected =
        #"{"createdAt":1700000000,"id":{"bytes":"AQEBAQEBAQEBAQEBAQEBAQ=="},"kind":"pdf","#
        + #""layout":{"chunkSize":4194304,"plaintextLength":10000000},"modifiedAt":1700000100.5,"#
        + #""name":"Nájemní smlouva.pdf","parentID":{"bytes":"AgICAgICAgICAgICAgICAg=="},"trashedAt":1700000200}"#
    #expect(try openRaw(sealed) == expected)
    // As sealed by a version that does not know `originalDate`.
    #expect(try catalogCipher().open(sealRaw(expected), recordName: record) == fileEntry())
}

@Test func originalDateHasTheDocumentedLayout() throws {
    let expected =
        #"{"createdAt":1700000000,"id":{"bytes":"AQEBAQEBAQEBAQEBAQEBAQ=="},"kind":"pdf","#
        + #""layout":{"chunkSize":4194304,"plaintextLength":10000000},"modifiedAt":1700000100.5,"#
        + #""name":"Nájemní smlouva.pdf","originalDate":1600000000.25,"#
        + #""parentID":{"bytes":"AgICAgICAgICAgICAgICAg=="},"trashedAt":1700000200}"#
    #expect(try openRaw(catalogCipher().seal(datedEntry(), recordName: record)) == expected)
}

/// `sealedEntryHasTheDocumentedLayout` pins the whole JSON of an entry that was not deleted.
@Test func entryWithoutDeletionIsUnchanged() throws {
    let json = try #require(try openRaw(catalogCipher().seal(fileEntry(), recordName: record)))
    #expect(!json.contains("deletedAt"))
    // As sealed by a version that does not know `deletedAt`.
    let opened = try catalogCipher().open(sealRaw(json), recordName: record)
    #expect(opened.deletedAt == nil)
    #expect(try opened == fileEntry())
}

@Test func tombstoneHasTheDocumentedLayout() throws {
    let tombstone = try datedEntry().tombstone(at: Date(timeIntervalSince1970: 1_700_000_300.5))
    let expected =
        #"{"createdAt":1700000000,"deletedAt":1700000300.5,"id":{"bytes":"AQEBAQEBAQEBAQEBAQEBAQ=="},"#
        + #""kind":"pdf","layout":{"chunkSize":4194304,"plaintextLength":10000000},"modifiedAt":1700000300.5,"#
        + #""name":"","parentID":{"bytes":"AgICAgICAgICAgICAgICAg=="}}"#
    #expect(try openRaw(catalogCipher().seal(tombstone, recordName: record)) == expected)
}

@Test(arguments: [
    ("a.JPG", EntryKind.photo), ("a.jpeg", .photo), ("b.heic", .photo), ("c.MOV", .video), ("d.mp4", .video),
    ("e.pdf", .pdf), ("f.txt", .text), ("g.PNG", .photo), ("h.heif", .photo), ("i.HIF", .photo), ("j.webp", .photo),
    ("k.M4V", .video), ("Nájemní smlouva.v2.PDF", .pdf),
])
func supportedExtensions(name: String, kind: EntryKind) {
    #expect(CatalogCipher.kind(forFilename: name) == kind)
}

@Test(arguments: ["a.docx", "b.raw", "c.mkv", "d.gif", "no-extension", "", "pdf", ".pdf", "a.pdf.zip", "a."])
func otherExtensions(name: String) {
    #expect(CatalogCipher.kind(forFilename: name) == .other)
}

/// Pins the stored value, an addition to version 1.
@Test func otherFileHasTheDocumentedKind() throws {
    var entry = try fileEntry()
    entry.kind = .other
    let sealed = try catalogCipher().seal(entry, recordName: record)
    #expect(sealed[0] == 1)
    #expect(try #require(try openRaw(sealed)).contains(#""kind":"other""#))
    #expect(try catalogCipher().open(sealed, recordName: record) == entry)
}

/// So does an older version of the app see a kind added later.
@Test func entryOfUnknownKindDoesNotOpen() throws {
    let known = try #require(try openRaw(catalogCipher().seal(fileEntry(), recordName: record)))
    #expect(try catalogCipher().open(sealRaw(known), recordName: record).kind == .pdf)
    let unknown = known.replacing(#""kind":"pdf""#, with: #""kind":"future""#)
    #expect(throws: CoreError.malformed) { try catalogCipher().open(sealRaw(unknown), recordName: record) }
}
