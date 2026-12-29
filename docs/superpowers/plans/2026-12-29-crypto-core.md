# SealedSealCore (šifrovací jádro) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Swift balíček `SealedSealCore`, který umí vytvořit klíč trezoru, zabalit ho heslem a obnovovacím klíčem, šifrovat soubory po kouscích a šifrovat položky katalogu, vše pokryté testy a pevnými testovacími vektory.

**Architecture:** Čistá knihovna bez UI, sítě a Klíčenky. Vstupem a výstupem jsou `Data`, `URL` a hodnotové typy; CloudKit, lokální databázi a Klíčenku připojí až další fáze. Všechny klíče se odvozují z jednoho 256bitového klíče trezoru pomocí HKDF, data šifruje AES-256-GCM.

**Tech Stack:** Swift 6, Swift Package Manager, CryptoKit (AES-GCM, HKDF-SHA256), Swift-Sodium 0.11.0 (Argon2id), Swift Testing.

**Spec:** `docs/zadani.md`, oddíly 2, 3 a 4.

## Global Constraints

- Platformy balíčku: iOS 26, macOS 26 (iPadOS jde přes iOS).
- Šifra: AES-256-GCM. Klíče: 256 bitů. Žádná asymetrická kryptografie, žádný ML-KEM.
- Heslo → klíč: Argon2id; parametry jsou uložené u trezoru, aby šly časem zvýšit.
- Obnovovací klíč: 256 náhodných bitů.
- Čitelná data ani klíče se nezapisují na disk, do protokolů ani do chybových hlášek.
- Soubor se šifruje po kouscích; každý kousek se šifruje a ověřuje zvlášť a do ověření vstupuje identita souboru a pořadí kousku.
- Šifruje se i katalog: názvy, složky, typy, velikosti, data.
- Změna hesla přebalí jen klíč trezoru, data se nepřešifrovávají.
- Jediná závislost mimo systém je Swift-Sodium.
- Řetězce formátu (`info`, AAD, magic) jsou ASCII a po vydání první verze se nemění; změna formátu znamená nové číslo verze.

## Review Focus

1. Heslo s diakritikou zadané na Macu a na iPhonu se může lišit normalizací Unicode (NFC proti NFD); uživatel čeká, že stejné heslo odemkne na obou. Test v úkolu 4.
2. Prázdný soubor a soubor dlouhý přesně násobek velikosti kousku; uživatel čeká, že se uloží a přečte beze změny. Testy v úkolu 3.
3. Chybné heslo proti poškozené hlavičce trezoru; uživatel čeká „špatné heslo“, ne obecnou chybu, a naopak. Test v úkolu 4.
4. Hlavička trezoru nebo kousek z novější verze formátu; starší aplikace má odmítnout s jasnou chybou, ne číst nesmysly. Testy v úkolech 2 a 4.
5. Argon2id selže na zařízení s málo paměti; uživatel čeká srozumitelnou chybu, ne pád. Test v úkolu 4.

---

## Struktura souborů

```
Packages/SealedSealCore/
  Package.swift
  Sources/SealedSealCore/
    VaultKey.swift          klíč trezoru a odvozování podklíčů
    ChunkCipher.swift       šifrování jednoho kousku
    FileSealer.swift        šifrování a čtení celého souboru po kouscích
    PasswordKDF.swift       Argon2id
    VaultHeader.swift       zabalené klíče a parametry, ukládá se do záznamu trezoru
    CatalogEntry.swift      položka katalogu a její šifrování
    CoreError.swift         chyby jádra
  Tests/SealedSealCoreTests/
    VaultKeyTests.swift
    ChunkCipherTests.swift
    FileSealerTests.swift
    VaultHeaderTests.swift
    CatalogEntryTests.swift
    FormatVectorsTests.swift
    Vectors/format-v1.json
docs/format-v1.md           popis binárního formátu
```

Všechny příkazy `swift test` se spouštějí ve složce `Packages/SealedSealCore`.

---

### Task 1: Balíček, klíč trezoru a podklíče

**Files:**
- Create: `Packages/SealedSealCore/Package.swift`
- Create: `Packages/SealedSealCore/Sources/SealedSealCore/VaultKey.swift`
- Create: `Packages/SealedSealCore/Sources/SealedSealCore/CoreError.swift`
- Test: `Packages/SealedSealCore/Tests/SealedSealCoreTests/VaultKeyTests.swift`

**Interfaces:**
- Produces:
  - `public struct FileID: Hashable, Sendable, Codable { public let bytes: Data /* 16 bajtů */; public init(); public init(bytes: Data) throws }`
  - `public struct VaultKey: Sendable { public init(); public init(rawBytes: Data) throws; public var rawBytes: Data { get } }`
  - `public func catalogKey() -> SymmetricKey`, `public func thumbnailKey() -> SymmetricKey`, `public func fileKey(for: FileID) -> SymmetricKey` na `VaultKey`
  - `public enum CoreError: Error, Equatable { case invalidKeyLength, invalidFileID, authenticationFailed, unsupportedVersion(UInt8), wrongPassword, corruptedHeader, kdfFailed, malformed }`

- [ ] **Step 1: Založ balíček**

`Package.swift`: jméno `SealedSealCore`, `swift-tools-version: 6.0`, `platforms: [.iOS("26.0"), .macOS("26.0")]`, knihovna `SealedSealCore`, závislost `https://github.com/jedisct1/swift-sodium.git` `from: "0.11.0"` (produkt `Sodium`), testovací cíl `SealedSealCoreTests` s `resources: [.copy("Vectors")]`.

- [ ] **Step 2: Napiš padající testy**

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

- [ ] **Step 3: Ověř, že testy padají**

Run: `swift test --filter VaultKeyTests`
Expected: chyba překladu, typy neexistují.

- [ ] **Step 4: Implementuj `CoreError`, `FileID`, `VaultKey`**

Podklíče: HKDF-SHA256, `inputKeyMaterial` = klíč trezoru, prázdná sůl, výstup 32 bajtů, `info` jako ASCII:
- katalog: `sealedseal/v1/catalog`
- náhledy: `sealedseal/v1/thumbnail`
- soubor: `sealedseal/v1/file/` následované 16 bajty `FileID`

`VaultKey()` a `FileID()` berou bajty ze systémového generátoru náhodných čísel.

- [ ] **Step 5: Ověř, že testy procházejí**

Run: `swift test --filter VaultKeyTests`
Expected: PASS, 4 testy.

- [ ] **Step 6: Commit**

```bash
git add Packages/SealedSealCore
git commit -m "core: vault key and HKDF subkeys"
```

---

### Task 2: Šifrování jednoho kousku

**Files:**
- Create: `Packages/SealedSealCore/Sources/SealedSealCore/ChunkCipher.swift`
- Test: `Packages/SealedSealCore/Tests/SealedSealCoreTests/ChunkCipherTests.swift`

**Interfaces:**
- Consumes: `VaultKey.fileKey(for:)`, `FileID`, `CoreError`
- Produces:
  - `public struct ChunkCipher: Sendable { public static let formatVersion: UInt8 = 1; public static let overhead = 29; public init(key: SymmetricKey, fileID: FileID) }`
  - `public func seal(_ plaintext: Data, index: UInt64, isFinal: Bool) throws -> Data`
  - `public func open(_ sealed: Data, index: UInt64, isFinal: Bool) throws -> Data`

Formát zašifrovaného kousku: `verze (1 bajt = 1) ‖ nonce (12 náhodných bajtů) ‖ šifrový text ‖ tag (16 bajtů)`.
AAD: ASCII `SSF1` ‖ `FileID` (16 bajtů) ‖ `index` (UInt64, big-endian) ‖ `isFinal` (1 bajt, 0 nebo 1).

- [ ] **Step 1: Napiš padající testy**

```swift
func cipher(_ id: UInt8 = 1) throws -> ChunkCipher {
    let vk = try VaultKey(rawBytes: Data(repeating: 7, count: 32))
    let fid = try FileID(bytes: Data(repeating: id, count: 16))
    return ChunkCipher(key: vk.fileKey(for: fid), fileID: fid)
}
@Test func roundTrip() throws {
    let c = try cipher(); let p = Data("tajné".utf8)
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

- [ ] **Step 2: Ověř, že testy padají**

Run: `swift test --filter ChunkCipherTests`
Expected: chyba překladu.

- [ ] **Step 3: Implementuj `ChunkCipher`**

`AES.GCM.seal` a `AES.GCM.open` s AAD podle formátu výše. Každou chybu CryptoKitu při otevírání převeď na `CoreError.authenticationFailed`.

- [ ] **Step 4: Ověř, že testy procházejí**

Run: `swift test --filter ChunkCipherTests`
Expected: PASS, 9 testů.

- [ ] **Step 5: Commit**

```bash
git add Packages/SealedSealCore
git commit -m "core: per-chunk AES-256-GCM bound to file id, index and final flag"
```

---

### Task 3: Šifrování a čtení celého souboru

**Files:**
- Create: `Packages/SealedSealCore/Sources/SealedSealCore/FileSealer.swift`
- Test: `Packages/SealedSealCore/Tests/SealedSealCoreTests/FileSealerTests.swift`

**Interfaces:**
- Consumes: `ChunkCipher`
- Produces:
  - `public struct ChunkLayout: Sendable, Equatable, Codable { public static let defaultChunkSize = 4 * 1024 * 1024; public let chunkSize: Int; public let plaintextLength: Int64; public init(chunkSize: Int = defaultChunkSize, plaintextLength: Int64) }`
  - na `ChunkLayout`: `public var chunkCount: Int { get }` (prázdný soubor má 1 kousek), `public func chunkIndex(forOffset: Int64) -> Int`, `public func plaintextRange(ofChunk: Int) -> Range<Int64>`, `public func isFinal(_ index: Int) -> Bool`
  - `public struct FileSealer: Sendable { public init(cipher: ChunkCipher, chunkSize: Int = ChunkLayout.defaultChunkSize) }`
  - `public func seal(contentsOf url: URL, emit: (_ index: Int, _ sealedChunk: Data) throws -> Void) throws -> ChunkLayout`
  - `public struct FileOpener: Sendable { public init(cipher: ChunkCipher, layout: ChunkLayout) }`
  - `public func open(chunk: Data, index: Int) throws -> Data`
  - `public func read(range: Range<Int64>, fetch: (_ index: Int) throws -> Data) throws -> Data`

`seal` čte zdroj po kouscích přes `FileHandle`, nikdy nenačte celý soubor do paměti. `read` slouží přehrávači videa: stáhne a dešifruje jen kousky, které rozsah zasahuje.

- [ ] **Step 1: Napiš padající testy**

Pomocná funkce `roundTrip(length:chunkSize:)` zapíše do dočasného souboru `length` bajtů se vzorem `UInt8(i % 251)`, zašifruje ho s daným `chunkSize` do slovníku `[Int: Data]`, přečte zpět přes `FileOpener.read(range: 0..<Int64(length))` a vrátí `(layout, data)`.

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
    // soubor 5000 bajtů, kousky po 1024; rozsah 1500..<2600 smí vyžádat jen kousky 1 a 2
    // ověř množinu indexů předaných do fetch a obsah vrácených dat
}
@Test func missingLastChunkIsTruncation() throws {
    // zašifruj 3000 bajtů (3 kousky), jako layout předej plaintextLength 2048 (2 kousky)
    // čtení posledního kousku musí skončit CoreError.authenticationFailed, protože isFinal nesedí
}
@Test func swappedChunksAreRejected() throws {
    // prohoď kousky 0 a 1 ve slovníku; čtení skončí CoreError.authenticationFailed
}
```

Tři testy s komentářem dopiš podle popisu; tvrzení v komentáři jsou závazná.

- [ ] **Step 2: Ověř, že testy padají**

Run: `swift test --filter FileSealerTests`
Expected: chyba překladu.

- [ ] **Step 3: Implementuj `ChunkLayout`, `FileSealer`, `FileOpener`**

Dešifrovaný kousek, jehož délka neodpovídá `plaintextRange(ofChunk:)`, je `CoreError.malformed`.

- [ ] **Step 4: Ověř, že testy procházejí**

Run: `swift test --filter FileSealerTests`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add Packages/SealedSealCore
git commit -m "core: chunked file sealing with random-access reads"
```

---

### Task 4: Heslo, obnovovací klíč a hlavička trezoru

**Files:**
- Create: `Packages/SealedSealCore/Sources/SealedSealCore/PasswordKDF.swift`
- Create: `Packages/SealedSealCore/Sources/SealedSealCore/VaultHeader.swift`
- Test: `Packages/SealedSealCore/Tests/SealedSealCoreTests/VaultHeaderTests.swift`

**Interfaces:**
- Consumes: `VaultKey`, `CoreError`
- Produces:
  - `public struct KDFParameters: Sendable, Equatable, Codable { public let salt: Data /* 16 bajtů */; public let opsLimit: Int; public let memLimitBytes: Int; public static func standard() -> KDFParameters /* nová náhodná sůl, opsLimit 3, memLimitBytes 64 MiB */ }`
  - `public protocol PasswordHashing: Sendable { func deriveKey(password: String, parameters: KDFParameters) throws -> SymmetricKey }`
  - `public struct Argon2idHasher: PasswordHashing { public init() }`
  - `public struct RecoveryKey: Sendable, Equatable { public init(); public init(rawBytes: Data) throws; public var rawBytes: Data { get } }`
  - `public struct VaultHeader: Sendable, Equatable, Codable { public let version: UInt8; public let vaultID: UUID; public let kdf: KDFParameters; public let wrappedByPassword: Data; public let wrappedByRecovery: Data }`
  - `public static func create(password: String, hasher: PasswordHashing = Argon2idHasher(), kdf: KDFParameters = .standard()) throws -> (header: VaultHeader, vaultKey: VaultKey, recoveryKey: RecoveryKey)`
  - `public func unlock(password: String, hasher: PasswordHashing = Argon2idHasher()) throws -> VaultKey`
  - `public func unlock(recoveryKey: RecoveryKey) throws -> VaultKey`
  - `public func changingPassword(to newPassword: String, vaultKey: VaultKey, hasher: PasswordHashing = Argon2idHasher(), kdf: KDFParameters = .standard()) throws -> VaultHeader`

Pravidla:
- Heslo se před odvozením převede na Unicode NFC (`precomposedStringWithCanonicalMapping`) a na UTF-8.
- Zabalení: AES-256-GCM nad 32 bajty klíče trezoru, výstup `nonce ‖ šifrový text ‖ tag`. AAD = ASCII `sealedseal/v1/wrap/password` nebo `sealedseal/v1/wrap/recovery`, následované 16 bajty `vaultID`.
- `unlock(password:)`: neplatný tag → `CoreError.wrongPassword`. Hlavička s jinou délkou polí nebo soli → `CoreError.corruptedHeader`. `version != 1` → `CoreError.unsupportedVersion`.
- `Argon2idHasher`: Swift-Sodium `PWHash`, algoritmus Argon2id, výstup 32 bajtů; když knihovna vrátí `nil`, vyhoď `CoreError.kdfFailed`. Přesný podpis volání ověř v dokumentaci Swift-Sodium 0.11.0 před psaním.

- [ ] **Step 1: Napiš padající testy**

Testy používají rychlé parametry `KDFParameters(salt: …, opsLimit: 1, memLimitBytes: 8 * 1024 * 1024)`, aby běžely krátce.

```swift
@Test func createThenUnlockWithPassword() throws {
    let (h, vk, _) = try VaultHeader.create(password: "správné heslo", kdf: fast())
    #expect(try h.unlock(password: "správné heslo").rawBytes == vk.rawBytes)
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
    // hlavička s wrappedByPassword zkráceným o 1 bajt → CoreError.corruptedHeader
}
@Test func futureHeaderVersionIsRejected() throws {
    // hlavička s version 2 → CoreError.unsupportedVersion(2)
}
@Test func kdfFailureSurfacesAsError() throws {
    // PasswordHashing, který vždy vyhodí CoreError.kdfFailed → create i unlock vyhodí CoreError.kdfFailed
}
@Test func twoVaultsWithSamePasswordDiffer() throws {
    // dvě create se stejným heslem dají různé vaultKey, různou sůl a různé wrappedByPassword
}
```

- [ ] **Step 2: Ověř, že testy padají**

Run: `swift test --filter VaultHeaderTests`
Expected: chyba překladu.

- [ ] **Step 3: Implementuj `PasswordKDF.swift` a `VaultHeader.swift`**

- [ ] **Step 4: Ověř, že testy procházejí**

Run: `swift test --filter VaultHeaderTests`
Expected: PASS, 10 testů.

- [ ] **Step 5: Commit**

```bash
git add Packages/SealedSealCore
git commit -m "core: Argon2id password wrap, recovery key and vault header"
```

---

### Task 5: Šifrovaná položka katalogu

**Files:**
- Create: `Packages/SealedSealCore/Sources/SealedSealCore/CatalogEntry.swift`
- Test: `Packages/SealedSealCore/Tests/SealedSealCoreTests/CatalogEntryTests.swift`

**Interfaces:**
- Consumes: `VaultKey.catalogKey()`, `FileID`, `ChunkLayout`
- Produces:
  - `public enum EntryKind: String, Codable, Sendable { case folder, photo, video, pdf, text }`
  - `public struct CatalogEntry: Codable, Equatable, Sendable { public var id: FileID; public var parentID: FileID?; public var name: String; public var kind: EntryKind; public var layout: ChunkLayout?; public var createdAt: Date; public var modifiedAt: Date; public var trashedAt: Date? }`
  - `public struct CatalogCipher: Sendable { public init(vaultKey: VaultKey) }`
  - `public func seal(_ entry: CatalogEntry, recordName: String) throws -> Data`
  - `public func open(_ sealed: Data, recordName: String) throws -> CatalogEntry`
  - `public static func kind(forFilename: String) -> EntryKind?`

Pravidla:
- `recordName` je náhodný identifikátor záznamu v CloudKitu; vstupuje do AAD (`sealedseal/v1/catalog/` + UTF-8 `recordName`), takže zašifrovanou položku nejde přenést pod jiný záznam.
- Serializace: JSON s `sortedKeys`, data jako sekundy od epochy. Výstup `verze (1) ‖ nonce ‖ šifrový text ‖ tag`.
- `kind(forFilename:)` podle přípony bez ohledu na velikost písmen: `jpg`, `jpeg`, `heic` → `.photo`; `mp4`, `mov` → `.video`; `pdf` → `.pdf`; `txt` → `.text`; cokoli jiného → `nil`.
- Složka má `layout == nil`.

- [ ] **Step 1: Napiš padající testy**

```swift
@Test func entryRoundTrips() throws { /* seal → open vrátí stejnou položku včetně českého názvu "Nájemní smlouva.pdf" */ }
@Test func sealedEntryDoesNotContainName() throws { /* UTF-8 názvu se v zašifrovaných bajtech nevyskytuje */ }
@Test func entryCannotMoveToAnotherRecord() throws { /* open s jiným recordName → CoreError.authenticationFailed */ }
@Test func entryFromAnotherVaultIsRejected() throws { /* jiný VaultKey → CoreError.authenticationFailed */ }
@Test(arguments: [("a.JPG", EntryKind.photo), ("b.heic", .photo), ("c.MOV", .video), ("d.mp4", .video), ("e.pdf", .pdf), ("f.txt", .text)])
func supportedExtensions(name: String, kind: EntryKind) { #expect(CatalogCipher.kind(forFilename: name) == kind) }
@Test(arguments: ["a.docx", "b.raw", "c.mkv", "bez-pripony", ""])
func unsupportedExtensions(name: String) { #expect(CatalogCipher.kind(forFilename: name) == nil) }
```

Čtyři testy s komentářem dopiš podle popisu.

- [ ] **Step 2: Ověř, že testy padají**

Run: `swift test --filter CatalogEntryTests`
Expected: chyba překladu.

- [ ] **Step 3: Implementuj `CatalogEntry.swift`**

- [ ] **Step 4: Ověř, že testy procházejí**

Run: `swift test --filter CatalogEntryTests`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add Packages/SealedSealCore
git commit -m "core: encrypted catalog entries bound to their record"
```

---

### Task 6: Pevné testovací vektory a popis formátu

**Files:**
- Create: `Packages/SealedSealCore/Tests/SealedSealCoreTests/Vectors/format-v1.json`
- Create: `Packages/SealedSealCore/Tests/SealedSealCoreTests/FormatVectorsTests.swift`
- Create: `docs/format-v1.md`

**Interfaces:**
- Consumes: vše z úkolů 1 až 5

Smysl: jakmile existují skutečné trezory, žádná pozdější změna kódu nesmí změnit, jak se čtou. Vektory to hlídají.

- [ ] **Step 1: Vygeneruj vektory**

Jednorázovým testem (po vygenerování ho smaž) vytvoř `format-v1.json` s hex hodnotami pro pevné vstupy: klíč trezoru `07` × 32, `FileID` `01` × 16, `vaultID` `00000000-0000-0000-0000-000000000001`, heslo `příliš`, sůl `02` × 16, `opsLimit` 1, `memLimitBytes` 8 MiB. Soubor obsahuje:
- `catalogKey`, `thumbnailKey`, `fileKey` (výstupy HKDF),
- `passwordKey` (výstup Argon2id),
- `sealedChunk` pro otevřený text `sealedseal`, index 0, `isFinal` true,
- `sealedEntry` pro pevnou položku katalogu a `recordName` `rec-1`,
- `header` jako JSON.

- [ ] **Step 2: Napiš testy nad vektory**

```swift
@Test func hkdfOutputsMatchVectors() throws { /* tři podklíče se rovnají hodnotám v souboru */ }
@Test func argon2OutputMatchesVector() throws { /* passwordKey se rovná hodnotě v souboru */ }
@Test func storedChunkStillOpens() throws { /* sealedChunk se otevře na "sealedseal" */ }
@Test func storedEntryStillOpens() throws { /* sealedEntry se otevře na pevnou položku */ }
@Test func storedHeaderStillUnlocks() throws { /* header se odemkne heslem "příliš" na klíč 07 × 32 */ }
```

- [ ] **Step 3: Ověř, že testy procházejí a generátor je smazaný**

Run: `swift test`
Expected: PASS, všechny testy balíčku; `grep -r "generateVectors" Tests` nic nevypíše.

- [ ] **Step 4: Napiš `docs/format-v1.md`**

Obsah: řetěz klíčů, všechny řetězce `info` a AAD, bajtové rozložení zašifrovaného kousku, položky katalogu a zabalených klíčů, výchozí velikost kousku 4 MiB, výchozí parametry Argon2id, pravidlo NFC pro heslo, co znamená číslo verze. Bez ukázek kódu.

- [ ] **Step 5: Commit**

```bash
git add Packages/SealedSealCore docs/format-v1.md
git commit -m "core: frozen format vectors and format description"
```

---

## Co tento plán neřeší

Klíčenku a biometrii, CloudKit, lokální databázi, náhledy, podobu obnovovacího klíče pro zobrazení uživateli a rozhraní. Patří do fází 2 až 7 podle `docs/plan-stavby.md`.
