# SealedSealCore (Crypto Core) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A Swift package, `SealedSealCore`, that creates a vault key, wraps it with a password and a recovery key, encrypts files in chunks and encrypts catalog entries, all covered by tests and frozen test vectors.

**Architecture:** A pure library with no UI, network or Keychain. Inputs and outputs are `Data`, `URL` and value types; CloudKit, the local database and the Keychain are attached in later phases. All keys are derived from one 256-bit vault key with HKDF, and data is encrypted with AES-256-GCM.

**Tech Stack:** Swift 6, Swift Package Manager, CryptoKit (AES-GCM, HKDF-SHA256), Swift-Sodium 0.11.0 (Argon2id), Swift Testing.

**Spec:** `docs/specification.md`, sections 2, 3 and 4.

## Global Constraints

- Package platforms: iOS 26, macOS 26 (iPadOS is covered by iOS).
- Cipher: AES-256-GCM. Keys: 256 bits. No asymmetric cryptography, no ML-KEM.
- Password to key: Argon2id; the parameters are stored with the vault so they can be raised over time.
- Recovery key: 256 random bits.
- Readable data and keys are never written to disk, to logs or into error messages.
- A file is encrypted in chunks; each chunk is encrypted and authenticated separately, and the authentication covers the file's identity and the chunk's position.
- The catalog is encrypted too: names, folders, types, sizes, dates.
- Changing the password rewraps only the vault key; data is not re-encrypted.
- The only dependency outside the system is Swift-Sodium.
- Format strings (`info`, AAD, magic) are ASCII and do not change once the first version ships; a format change means a new version number.

## Review Focus

1. A password with diacritics typed on a Mac and on an iPhone can differ in Unicode normalization (NFC versus NFD); the user expects the same password to unlock on both. Test in Task 4.
2. An empty file, and a file whose length is an exact multiple of the chunk size; the user expects it to be stored and read back unchanged. Tests in Task 3.
3. A wrong password versus a corrupted vault header; the user expects "wrong password", not a generic error, and the reverse. Test in Task 4.
4. A vault header or chunk from a newer format version; an older app should refuse it with a clear error instead of reading garbage. Tests in Tasks 2 and 4.
5. Argon2id failing on a device short of memory; the user expects a clear error, not a crash. Test in Task 4.

---

## File structure

```
Packages/SealedSealCore/
  Package.swift
  Sources/SealedSealCore/
    VaultKey.swift          vault key and subkey derivation
    ChunkCipher.swift       encryption of a single chunk
    FileSealer.swift        chunked encryption and reading of a whole file
    PasswordKDF.swift       Argon2id
    VaultHeader.swift       wrapped keys and parameters, stored in the vault record
    CatalogEntry.swift      catalog entry and its encryption
    CoreError.swift         core errors
  Tests/SealedSealCoreTests/
    VaultKeyTests.swift
    ChunkCipherTests.swift
    FileSealerTests.swift
    VaultHeaderTests.swift
    CatalogEntryTests.swift
    FormatVectorsTests.swift
    Vectors/format-v1.json
docs/format-v1.md           description of the binary format
```

All `swift test` commands run in `Packages/SealedSealCore`.

---

### Task 1: Package, vault key and subkeys

**Files:**
- Create: `Packages/SealedSealCore/Package.swift`
- Create: `Packages/SealedSealCore/Sources/SealedSealCore/VaultKey.swift`
- Create: `Packages/SealedSealCore/Sources/SealedSealCore/CoreError.swift`
- Test: `Packages/SealedSealCore/Tests/SealedSealCoreTests/VaultKeyTests.swift`

**Interfaces:**
- Produces:
  - `public struct FileID: Hashable, Sendable, Codable { public let bytes: Data /* 16 bytes */; public init(); public init(bytes: Data) throws }`
  - `public struct VaultKey: Sendable { public init(); public init(rawBytes: Data) throws; public var rawBytes: Data { get } }`
  - `public func catalogKey() -> SymmetricKey`, `public func thumbnailKey() -> SymmetricKey`, `public func fileKey(for: FileID) -> SymmetricKey` on `VaultKey`
  - `public enum CoreError: Error, Equatable { case invalidKeyLength, invalidFileID, authenticationFailed, unsupportedVersion(UInt8), wrongPassword, corruptedHeader, kdfFailed, malformed }`

- [ ] **Step 1: Create the package**

`Package.swift`: name `SealedSealCore`, `swift-tools-version: 6.0`, `platforms: [.iOS("26.0"), .macOS("26.0")]`, library `SealedSealCore`, dependency `https://github.com/jedisct1/swift-sodium.git` `from: "0.11.0"` (product `Sodium`), test target `SealedSealCoreTests` with `resources: [.copy("Vectors")]`.

- [ ] **Step 2: Write the failing tests**

```swift
import Testing, Foundation, CryptoKit
@testable import SealedSealCore

@Test func vaultKeyIs32Bytes() {
    #expect(VaultKey().rawBytes.count == 32)
}
@Test func vaultKeyRejectsWrongLength() {
    #expect(throws: CoreError.invalidKeyLength) { try VaultKey(rawBytes: Data(count: 31)) }
}
@Test func subkeysAreDeterministicAndDistinct() throws {
    let vk = try VaultKey(rawBytes: Data(repeating: 7, count: 32))
    let f1 = try FileID(bytes: Data(repeating: 1, count: 16))
    let f2 = try FileID(bytes: Data(repeating: 2, count: 16))
    func raw(_ k: SymmetricKey) -> Data { k.withUnsafeBytes { Data($0) } }
    #expect(raw(vk.fileKey(for: f1)) == raw(vk.fileKey(for: f1)))
    let all = [raw(vk.catalogKey()), raw(vk.thumbnailKey()), raw(vk.fileKey(for: f1)), raw(vk.fileKey(for: f2)), vk.rawBytes]
    #expect(Set(all).count == 5)
    #expect(all.allSatisfy { $0.count == 32 })
}
@Test func fileIDRejectsWrongLength() {
    #expect(throws: CoreError.invalidFileID) { try FileID(bytes: Data(count: 15)) }
}
```

- [ ] **Step 3: Verify the tests fail**

Run: `swift test --filter VaultKeyTests`
Expected: compile error, the types do not exist.

- [ ] **Step 4: Implement `CoreError`, `FileID`, `VaultKey`**

Subkeys: HKDF-SHA256, `inputKeyMaterial` = the vault key, empty salt, 32 bytes of output, `info` as ASCII:
- catalog: `sealedseal/v1/catalog`
- thumbnails: `sealedseal/v1/thumbnail`
- file: `sealedseal/v1/file/` followed by the 16 bytes of the `FileID`

`VaultKey()` and `FileID()` take their bytes from the system random number generator.

- [ ] **Step 5: Verify the tests pass**

Run: `swift test --filter VaultKeyTests`
Expected: PASS, 4 tests.

- [ ] **Step 6: Commit**

```bash
git add Packages/SealedSealCore
git commit -m "core: vault key and HKDF subkeys"
```

---

### Task 2: Encrypting a single chunk

**Files:**
- Create: `Packages/SealedSealCore/Sources/SealedSealCore/ChunkCipher.swift`
- Test: `Packages/SealedSealCore/Tests/SealedSealCoreTests/ChunkCipherTests.swift`

**Interfaces:**
- Consumes: `VaultKey.fileKey(for:)`, `FileID`, `CoreError`
- Produces:
  - `public struct ChunkCipher: Sendable { public static let formatVersion: UInt8 = 1; public static let overhead = 29; public init(key: SymmetricKey, fileID: FileID) }`
  - `public func seal(_ plaintext: Data, index: UInt64, isFinal: Bool) throws -> Data`
  - `public func open(_ sealed: Data, index: UInt64, isFinal: Bool) throws -> Data`

Sealed chunk format: `version (1 byte = 1) ‖ nonce (12 random bytes) ‖ ciphertext ‖ tag (16 bytes)`.
AAD: ASCII `SSF1` ‖ `FileID` (16 bytes) ‖ `index` (UInt64, big-endian) ‖ `isFinal` (1 byte, 0 or 1).

- [ ] **Step 1: Write the failing tests**

```swift
func cipher(_ id: UInt8 = 1) throws -> ChunkCipher {
    let vk = try VaultKey(rawBytes: Data(repeating: 7, count: 32))
    let fid = try FileID(bytes: Data(repeating: id, count: 16))
    return ChunkCipher(key: vk.fileKey(for: fid), fileID: fid)
}
@Test func roundTrip() throws {
    let c = try cipher(); let p = Data("secret".utf8)
    let s = try c.seal(p, index: 3, isFinal: false)
    #expect(s.count == p.count + ChunkCipher.overhead)
    #expect(try c.open(s, index: 3, isFinal: false) == p)
}
@Test func sameInputSealsDifferently() throws {
    let c = try cipher(); let p = Data(count: 64)
    #expect(try c.seal(p, index: 0, isFinal: true) != c.seal(p, index: 0, isFinal: true))
}
@Test func rejectsWrongIndex() throws {
    let c = try cipher(); let s = try c.seal(Data(count: 8), index: 0, isFinal: false)
    #expect(throws: CoreError.authenticationFailed) { try c.open(s, index: 1, isFinal: false) }
}
@Test func rejectsWrongFinalFlag() throws {
    let c = try cipher(); let s = try c.seal(Data(count: 8), index: 0, isFinal: false)
    #expect(throws: CoreError.authenticationFailed) { try c.open(s, index: 0, isFinal: true) }
}
@Test func rejectsChunkOfAnotherFile() throws {
    let s = try cipher(1).seal(Data(count: 8), index: 0, isFinal: true)
    #expect(throws: CoreError.authenticationFailed) { try cipher(2).open(s, index: 0, isFinal: true) }
}
@Test func rejectsFlippedBit() throws {
    let c = try cipher(); var s = try c.seal(Data(count: 8), index: 0, isFinal: true)
    s[s.count - 1] ^= 1
    #expect(throws: CoreError.authenticationFailed) { try c.open(s, index: 0, isFinal: true) }
}
@Test func rejectsFutureVersion() throws {
    let c = try cipher(); var s = try c.seal(Data(count: 8), index: 0, isFinal: true)
    s[0] = 2
    #expect(throws: CoreError.unsupportedVersion(2)) { try c.open(s, index: 0, isFinal: true) }
}
@Test func rejectsTooShortInput() throws {
    #expect(throws: CoreError.malformed) { try cipher().open(Data(count: 28), index: 0, isFinal: true) }
}
@Test func emptyPlaintextRoundTrips() throws {
    let c = try cipher(); let s = try c.seal(Data(), index: 0, isFinal: true)
    #expect(try c.open(s, index: 0, isFinal: true) == Data())
}
```

- [ ] **Step 2: Verify the tests fail**

Run: `swift test --filter ChunkCipherTests`
Expected: compile error.

- [ ] **Step 3: Implement `ChunkCipher`**

`AES.GCM.seal` and `AES.GCM.open` with the AAD from the format above. Map every CryptoKit error on opening to `CoreError.authenticationFailed`.

- [ ] **Step 4: Verify the tests pass**

Run: `swift test --filter ChunkCipherTests`
Expected: PASS, 9 tests.

- [ ] **Step 5: Commit**

```bash
git add Packages/SealedSealCore
git commit -m "core: per-chunk AES-256-GCM bound to file id, index and final flag"
```

---

### Task 3: Encrypting and reading a whole file

**Files:**
- Create: `Packages/SealedSealCore/Sources/SealedSealCore/FileSealer.swift`
- Test: `Packages/SealedSealCore/Tests/SealedSealCoreTests/FileSealerTests.swift`

**Interfaces:**
- Consumes: `ChunkCipher`
- Produces:
  - `public struct ChunkLayout: Sendable, Equatable, Codable { public static let defaultChunkSize = 4 * 1024 * 1024; public let chunkSize: Int; public let plaintextLength: Int64; public init(chunkSize: Int = defaultChunkSize, plaintextLength: Int64) }`
  - on `ChunkLayout`: `public var chunkCount: Int { get }` (an empty file has 1 chunk), `public func chunkIndex(forOffset: Int64) -> Int`, `public func plaintextRange(ofChunk: Int) -> Range<Int64>`, `public func isFinal(_ index: Int) -> Bool`
  - `public struct FileSealer: Sendable { public init(cipher: ChunkCipher, chunkSize: Int = ChunkLayout.defaultChunkSize) }`
  - `public func seal(contentsOf url: URL, emit: (_ index: Int, _ sealedChunk: Data) throws -> Void) throws -> ChunkLayout`
  - `public struct FileOpener: Sendable { public init(cipher: ChunkCipher, layout: ChunkLayout) }`
  - `public func open(chunk: Data, index: Int) throws -> Data`
  - `public func read(range: Range<Int64>, fetch: (_ index: Int) throws -> Data) throws -> Data`

`seal` reads the source chunk by chunk through `FileHandle` and never loads the whole file into memory. `read` serves the video player: it fetches and decrypts only the chunks the range touches.

- [ ] **Step 1: Write the failing tests**

A helper `roundTrip(length:chunkSize:)` writes `length` bytes with the pattern `UInt8(i % 251)` to a temporary file, seals it with the given `chunkSize` into a `[Int: Data]` dictionary, reads it back through `FileOpener.read(range: 0..<Int64(length))` and returns `(layout, data)`.

```swift
@Test(arguments: [0, 1, 1023, 1024, 1025, 4096, 5000])
func roundTripsEveryLength(length: Int) throws {
    let (layout, data) = try roundTrip(length: length, chunkSize: 1024)
    #expect(data.count == length)
    #expect(data == Data((0..<length).map { UInt8($0 % 251) }))
    #expect(layout.chunkCount == max(1, (length + 1023) / 1024))
}
@Test func layoutMath() {
    let l = ChunkLayout(chunkSize: 1024, plaintextLength: 2500)
    #expect(l.chunkCount == 3)
    #expect(l.chunkIndex(forOffset: 1024) == 1)
    #expect(l.plaintextRange(ofChunk: 2) == 2048..<2500)
    #expect(l.isFinal(2) && !l.isFinal(1))
}
@Test func exactMultipleEndsWithFullFinalChunk() {
    let l = ChunkLayout(chunkSize: 1024, plaintextLength: 2048)
    #expect(l.chunkCount == 2)
    #expect(l.plaintextRange(ofChunk: 1) == 1024..<2048)
}
@Test func partialRangeFetchesOnlyNeededChunks() throws {
    // 5000-byte file, 1024-byte chunks; the range 1500..<2600 may request only chunks 1 and 2
    // assert the set of indices passed to fetch and the content of the returned data
}
@Test func missingLastChunkIsTruncation() throws {
    // seal 3000 bytes (3 chunks), pass a layout with plaintextLength 2048 (2 chunks)
    // reading the last chunk must end in CoreError.authenticationFailed, because isFinal does not match
}
@Test func swappedChunksAreRejected() throws {
    // swap chunks 0 and 1 in the dictionary; reading ends in CoreError.authenticationFailed
}
```

Write out the three commented tests from their descriptions; the assertions named in the comments are binding.

- [ ] **Step 2: Verify the tests fail**

Run: `swift test --filter FileSealerTests`
Expected: compile error.

- [ ] **Step 3: Implement `ChunkLayout`, `FileSealer`, `FileOpener`**

A decrypted chunk whose length does not match `plaintextRange(ofChunk:)` is `CoreError.malformed`.

- [ ] **Step 4: Verify the tests pass**

Run: `swift test --filter FileSealerTests`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add Packages/SealedSealCore
git commit -m "core: chunked file sealing with random-access reads"
```

---

### Task 4: Password, recovery key and vault header

**Files:**
- Create: `Packages/SealedSealCore/Sources/SealedSealCore/PasswordKDF.swift`
- Create: `Packages/SealedSealCore/Sources/SealedSealCore/VaultHeader.swift`
- Test: `Packages/SealedSealCore/Tests/SealedSealCoreTests/VaultHeaderTests.swift`

**Interfaces:**
- Consumes: `VaultKey`, `CoreError`
- Produces:
  - `public struct KDFParameters: Sendable, Equatable, Codable { public let salt: Data /* 16 bytes */; public let opsLimit: Int; public let memLimitBytes: Int; public static func standard() -> KDFParameters /* fresh random salt, opsLimit 3, memLimitBytes 64 MiB */ }`
  - `public protocol PasswordHashing: Sendable { func deriveKey(password: String, parameters: KDFParameters) throws -> SymmetricKey }`
  - `public struct Argon2idHasher: PasswordHashing { public init() }`
  - `public struct RecoveryKey: Sendable, Equatable { public init(); public init(rawBytes: Data) throws; public var rawBytes: Data { get } }`
  - `public struct VaultHeader: Sendable, Equatable, Codable { public let version: UInt8; public let vaultID: UUID; public let kdf: KDFParameters; public let wrappedByPassword: Data; public let wrappedByRecovery: Data }`
  - `public static func create(password: String, hasher: PasswordHashing = Argon2idHasher(), kdf: KDFParameters = .standard()) throws -> (header: VaultHeader, vaultKey: VaultKey, recoveryKey: RecoveryKey)`
  - `public func unlock(password: String, hasher: PasswordHashing = Argon2idHasher()) throws -> VaultKey`
  - `public func unlock(recoveryKey: RecoveryKey) throws -> VaultKey`
  - `public func changingPassword(to newPassword: String, vaultKey: VaultKey, hasher: PasswordHashing = Argon2idHasher(), kdf: KDFParameters = .standard()) throws -> VaultHeader`
  - `public var isRecoveryPartDamaged: Bool { get } /* wrappedByRecovery has a wrong length */`
  - `public func replacingRecoveryKey(vaultKey: VaultKey) throws -> (header: VaultHeader, recoveryKey: RecoveryKey)`

Rules:
- Before derivation the password is converted to Unicode NFC (`precomposedStringWithCanonicalMapping`) and to UTF-8.
- Wrapping: AES-256-GCM over the 32 bytes of the vault key, output `nonce ‖ ciphertext ‖ tag`. AAD = ASCII `sealedseal/v1/wrap/password` or `sealedseal/v1/wrap/recovery`, followed by the 16 bytes of `vaultID`.
- Every operation checks the version first: `version != 1` → `CoreError.unsupportedVersion`.
- `unlock(password:)`: an invalid tag → `CoreError.wrongPassword`. A salt or `wrappedByPassword` of the wrong length, or derivation parameters outside the bounds → `CoreError.corruptedHeader`, before the derivation starts. A damaged `wrappedByRecovery` does not stop it.
- Bounds of the parameters read from a header: 1 to 20 passes and 8 KiB to 1 GiB of memory. Raising the parameters above them requires a new header version. Wrapping with parameters outside the bounds → `CoreError.malformed`.
- `unlock(recoveryKey:)`: an invalid tag → `CoreError.authenticationFailed`; `wrappedByRecovery` of the wrong length → `CoreError.corruptedHeader`.
- `isRecoveryPartDamaged` tells the app to offer a new recovery key. Damage that keeps the length cannot be detected without the recovery key.
- `replacingRecoveryKey` wraps the vault key with a new random recovery key. The password part, the `vaultID` and the vault key stay the same; the old recovery key does not open the new header.
- `Argon2idHasher`: Swift-Sodium `PWHash`, algorithm Argon2id, 32 bytes of output; when the library returns `nil`, throw `CoreError.kdfFailed`. Check the exact call signature in the Swift-Sodium 0.11.0 documentation before writing.

- [ ] **Step 1: Write the failing tests**

The tests use fast parameters, `KDFParameters(salt: …, opsLimit: 1, memLimitBytes: 8 * 1024 * 1024)`, so they run quickly.

```swift
@Test func createThenUnlockWithPassword() throws {
    let (h, vk, _) = try VaultHeader.create(password: "correct password", kdf: fast())
    #expect(try h.unlock(password: "correct password").rawBytes == vk.rawBytes)
}
@Test func wrongPasswordIsReported() throws {
    let (h, _, _) = try VaultHeader.create(password: "a", kdf: fast())
    #expect(throws: CoreError.wrongPassword) { try h.unlock(password: "b") }
}
@Test func unlockWithRecoveryKey() throws {
    let (h, vk, rk) = try VaultHeader.create(password: "a", kdf: fast())
    #expect(try h.unlock(recoveryKey: rk).rawBytes == vk.rawBytes)
    #expect(throws: CoreError.authenticationFailed) { try h.unlock(recoveryKey: RecoveryKey()) }
}
@Test func nfcAndNfdPasswordsUnlockTheSameVault() throws {
    let nfc = "p\u{159}\u{ED}li\u{161}"; let nfd = nfc.decomposedStringWithCanonicalMapping
    #expect(Array(nfc.utf8) != Array(nfd.utf8))
    let (h, vk, _) = try VaultHeader.create(password: nfc, kdf: fast())
    #expect(try h.unlock(password: nfd).rawBytes == vk.rawBytes)
}
@Test func changingPasswordKeepsVaultKeyAndRecovery() throws {
    let (h, vk, rk) = try VaultHeader.create(password: "old", kdf: fast())
    let h2 = try h.changingPassword(to: "new", vaultKey: vk, kdf: fast())
    #expect(try h2.unlock(password: "new").rawBytes == vk.rawBytes)
    #expect(throws: CoreError.wrongPassword) { try h2.unlock(password: "old") }
    #expect(try h2.unlock(recoveryKey: rk).rawBytes == vk.rawBytes)
    #expect(h2.vaultID == h.vaultID)
}
@Test func headerSurvivesJSONRoundTrip() throws {
    let (h, _, _) = try VaultHeader.create(password: "a", kdf: fast())
    #expect(try JSONDecoder().decode(VaultHeader.self, from: JSONEncoder().encode(h)) == h)
}
@Test func corruptedHeaderIsNotWrongPassword() throws {
    // a header with wrappedByPassword shortened by 1 byte → CoreError.corruptedHeader
}
@Test func futureHeaderVersionIsRejected() throws {
    // a header with version 2 → CoreError.unsupportedVersion(2)
}
@Test func kdfFailureSurfacesAsError() throws {
    // a PasswordHashing that always throws CoreError.kdfFailed → create and unlock both throw CoreError.kdfFailed
}
@Test func twoVaultsWithSamePasswordDiffer() throws {
    // two create calls with the same password give different vaultKey, salt and wrappedByPassword
}
@Test func kdfLimitsOutsideTheBoundsAreRefused() throws {
    // just above and below the bounds → CoreError.corruptedHeader without running the derivation; at the bounds accepted
}
@Test func passwordOpensAHeaderWithADamagedRecoveryPart() throws {
    // wrappedByRecovery of a wrong length: the password works, isRecoveryPartDamaged is true, the recovery key → CoreError.corruptedHeader
}
@Test func replacingRecoveryKeyKeepsEverythingElse() throws {
    // the new key and the password open the new header, the old key → CoreError.authenticationFailed
}
```

- [ ] **Step 2: Verify the tests fail**

Run: `swift test --filter VaultHeaderTests`
Expected: compile error.

- [ ] **Step 3: Implement `PasswordKDF.swift` and `VaultHeader.swift`**

- [ ] **Step 4: Verify the tests pass**

Run: `swift test --filter VaultHeaderTests`
Expected: PASS, at least the 13 tests above.

- [ ] **Step 5: Commit**

```bash
git add Packages/SealedSealCore
git commit -m "core: Argon2id password wrap, recovery key and vault header"
```

---

### Task 5: Encrypted catalog entry

**Files:**
- Create: `Packages/SealedSealCore/Sources/SealedSealCore/CatalogEntry.swift`
- Test: `Packages/SealedSealCore/Tests/SealedSealCoreTests/CatalogEntryTests.swift`

**Interfaces:**
- Consumes: `VaultKey.catalogKey()`, `FileID`, `ChunkLayout`
- Produces:
  - `public enum EntryKind: String, Codable, Sendable { case folder, photo, video, pdf, text }`
  - `public struct CatalogEntry: Codable, Equatable, Sendable { public var id: FileID; public var parentID: FileID?; public var name: String; public var kind: EntryKind; public var layout: ChunkLayout?; public var createdAt: Date; public var modifiedAt: Date; public var originalDate: Date?; public var trashedAt: Date?; public var deletedAt: Date? }`
  - `public func tombstone(at time: Date) -> CatalogEntry` in `CatalogEntry`: what stays of a permanently deleted item (issue #103, see [the plan of the synchronization](2026-12-30-sync.md))
  - `public struct CatalogCipher: Sendable { public init(vaultKey: VaultKey) }`
  - `public func seal(_ entry: CatalogEntry, recordName: String) throws -> Data`
  - `public func open(_ sealed: Data, recordName: String) throws -> CatalogEntry`
  - `public static func kind(forFilename: String) -> EntryKind?`

Rules:
- `recordName` is the random identifier of the CloudKit record; it goes into the AAD (`sealedseal/v1/catalog/` + UTF-8 `recordName`), so a sealed entry cannot be moved under another record.
- Serialization: JSON with `sortedKeys`, dates as seconds since the epoch. Output `version (1) ‖ nonce ‖ ciphertext ‖ tag`.
- `kind(forFilename:)` by extension, case-insensitive: `jpg`, `jpeg`, `heic` → `.photo`; `mp4`, `mov` → `.video`; `pdf` → `.pdf`; `txt` → `.text`; anything else → `nil`.
- A folder has `layout == nil` and `originalDate == nil`. An entry without `originalDate` or `deletedAt` opens with `nil`.

- [ ] **Step 1: Write the failing tests**

```swift
@Test func entryRoundTrips() throws { /* seal → open returns the same entry, including the Czech name "Nájemní smlouva.pdf" */ }
@Test func sealedEntryDoesNotContainName() throws { /* the UTF-8 bytes of the name do not occur in the sealed bytes */ }
@Test func entryCannotMoveToAnotherRecord() throws { /* open with a different recordName → CoreError.authenticationFailed */ }
@Test func entryFromAnotherVaultIsRejected() throws { /* a different VaultKey → CoreError.authenticationFailed */ }
@Test(arguments: [("a.JPG", EntryKind.photo), ("b.heic", .photo), ("c.MOV", .video), ("d.mp4", .video), ("e.pdf", .pdf), ("f.txt", .text)])
func supportedExtensions(name: String, kind: EntryKind) { #expect(CatalogCipher.kind(forFilename: name) == kind) }
@Test(arguments: ["a.docx", "b.raw", "c.mkv", "no-extension", ""])
func unsupportedExtensions(name: String) { #expect(CatalogCipher.kind(forFilename: name) == nil) }
```

Write out the four commented tests from their descriptions.

- [ ] **Step 2: Verify the tests fail**

Run: `swift test --filter CatalogEntryTests`
Expected: compile error.

- [ ] **Step 3: Implement `CatalogEntry.swift`**

- [ ] **Step 4: Verify the tests pass**

Run: `swift test --filter CatalogEntryTests`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add Packages/SealedSealCore
git commit -m "core: encrypted catalog entries bound to their record"
```

---

### Task 6: Frozen test vectors and format description

**Files:**
- Create: `Packages/SealedSealCore/Tests/SealedSealCoreTests/Vectors/format-v1.json`
- Create: `Packages/SealedSealCore/Tests/SealedSealCoreTests/FormatVectorsTests.swift`
- Create: `docs/format-v1.md`

**Interfaces:**
- Consumes: everything from Tasks 1 to 5

Purpose: once real vaults exist, no later code change may alter how they are read. The vectors guard that.

- [ ] **Step 1: Generate the vectors**

With a one-off test (delete it after generating), create `format-v1.json` with hex values for fixed inputs: vault key `07` × 32, `FileID` `01` × 16, `vaultID` `00000000-0000-0000-0000-000000000001`, password `příliš`, salt `02` × 16, `opsLimit` 1, `memLimitBytes` 8 MiB. The file contains:
- `catalogKey`, `thumbnailKey`, `fileKey` (HKDF outputs),
- `passwordKey` (Argon2id output),
- `sealedChunk` for the plaintext `sealedseal`, index 0, `isFinal` true,
- `sealedThumbnail` for the content `sealedseal`,
- `sealedEntry` for a fixed catalog entry and `recordName` `rec-1`, sealed before `originalDate` and `deletedAt` existed,
- `sealedEntryWithAllFields` and `sealedTombstone` for the same entry with both dates and after a deletion,
- `header` as JSON.

- [ ] **Step 2: Write the tests over the vectors**

```swift
@Test func hkdfOutputsMatchVectors() throws { /* the three subkeys equal the values in the file */ }
@Test func argon2OutputMatchesVector() throws { /* passwordKey equals the value in the file */ }
@Test func storedChunkStillOpens() throws { /* sealedChunk opens to "sealedseal" */ }
@Test func storedEntryStillOpens() throws { /* sealedEntry opens to the fixed entry */ }
@Test func storedHeaderStillUnlocks() throws { /* header unlocks with the password "příliš" to the key 07 × 32 */ }
```

- [ ] **Step 3: Verify the tests pass and the generator is gone**

Run: `swift test`
Expected: PASS, every test in the package; `grep -r "generateVectors" Tests` prints nothing.

- [ ] **Step 4: Write `docs/format-v1.md`**

Contents: the key chain, every `info` and AAD string, the byte layout of a sealed chunk, of a catalog entry and of the wrapped keys, the default 4 MiB chunk size, the default Argon2id parameters, the NFC rule for the password, and what the version number means. No code samples.

- [ ] **Step 5: Commit**

```bash
git add Packages/SealedSealCore docs/format-v1.md
git commit -m "core: frozen format vectors and format description"
```

---

## What this plan does not cover

The Keychain and biometrics, CloudKit, the local database, thumbnails, the user-facing form of the recovery key, and the interface. These belong to phases 2 to 7 in `docs/build-plan.md`.
