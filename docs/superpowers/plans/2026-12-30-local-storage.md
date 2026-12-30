# SealedSealStorage (Local Storage) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A Swift package, `SealedSealStorage`, that keeps the encrypted catalog, thumbnails and file chunks on the device, imports a file and reads it back with no network, and manages pinning, the cache limit and the trash.

**Architecture:** A library on top of `SealedSealCore`, with no UI, network or Keychain. SQLite holds sealed catalog entries, sealed thumbnails and bookkeeping; every sealed chunk is one file. The folder tree exists only in memory, built from decrypted entries when the vault is opened. One actor, `VaultStore`, is the only writer; long encryption and reading run outside it.

**Tech Stack:** Swift 6, the system SQLite library (`import SQLite3`), CryptoKit through `SealedSealCore`, ImageIO, PDFKit and AVFoundation for thumbnails, Swift Testing.

**Spec:** `docs/specification.md`, sections 3 to 5. Phase boundaries: `docs/build-plan.md`. Interfaces consumed: `docs/superpowers/plans/2026-12-29-crypto-core.md`.

## Global Constraints

- Package platforms: iOS 26, macOS 26. No dependency except the local package `SealedSealCore`.
- "Local copies are stored in the same encrypted form as in CloudKit and are decrypted only into memory." The stored bytes are exactly the output of the core; they are never sealed again under another format.
- Readable names, folder structure, types, dates, content and keys never reach the disk, logs or error messages. `StorageError` carries only codes, sizes, indexes and random identifiers.
- Never use QuickLook thumbnails or any other system service that keeps its own cache of previews.
- Content that has not been uploaded is never removed by the cache, by a release or by a repair. Only permanent deletion removes it.
- An import reports success only when the file is durable, because the app then offers to delete the original.
- "Deleted items are removed permanently after 30 days": 30 × 86,400 seconds after `trashedAt`.
- Files are created before the database rows that refer to them, and removed after those rows.
- Tests use made-up data in a temporary directory and never open a window or play sound.

## Review Focus

1. The app is killed or the disk fills up in the middle of an import; the user expects either the whole file or nothing, no lost space, and the original untouched. Tests in Tasks 2 and 5.
2. One damaged catalog entry, or one written by a newer version of the app; the user expects the rest of the vault to open and the entry not to be deleted. Test in Task 4.
3. A cache limit smaller than what is still waiting for upload; the user expects nothing to disappear. Test in Task 7.
4. A folder whose parent is missing, or two folders that contain each other (possible after concurrent moves in phase 3); the user expects to still see them. Test in Task 3.
5. A device clock set back after an item was deleted; the user expects the item to stay in the trash, not to be removed at once. Test in Task 8.

---

## Choice of the database

| Option | For | Against |
| --- | --- | --- |
| **SQLite through the system library (chosen)** | Part of the system; exact control over transactions, durability and what is written; the schema is a few small tables | A C interface that needs a small wrapper (Task 1) |
| SwiftData | Least code, integrates with SwiftUI | Its main benefits (queries, relations, UI binding) need readable attributes, and ours are sealed; no direct control over when data is durable; its own CloudKit sync does not fit this design |
| Core Data | Mature, custom SQLite pragmas are possible | Same mismatch as SwiftData, with more code |
| One file per entry | No database | No transaction across an entry, its thumbnail and its content; that is exactly what a safe import needs |

A third-party wrapper (GRDB) would replace about 200 lines of Task 1. It is not clearly better for seven small tables with opaque values, so the plan does without it and no question for the owner arises.

Chunks are files, not database values: CloudKit assets are uploaded from files (phase 3), releasing a file returns the space at once, and the database stays small. Thumbnails are database values: they are small and must be stored in the same transaction as the entry.

Checked on macOS 27.2 with Swift 6.4.4 and SQLite 3.54.0 in a throwaway package, on one Mac:

- The pragmas of Task 1 take effect. After `SQLITE_FULL`, SQLite had already rolled the transaction back, so a following `ROLLBACK` failed; the wrapper must check `sqlite3_get_autocommit` first.
- `F_FULLFSYNC` works on a directory. Writing 128 chunks of 4 MiB took 0.6 s with `fsync` and 1.4 s with `F_FULLFSYNC` on each.
- `flock` on a directory excludes a second opener and is released when the process is killed.
- Opening and decoding 10,000 sealed JSON entries took 0.2 s, so the whole tree can be built in memory at unlock.
- A Swift Testing exit test can kill its child with `SIGKILL`; captured values need the form `[path = path as String]`, and the body must wait after `kill`.

## Data on disk

```
<root>/
  catalog.sqlite            plus -wal and -shm
  chunks/<file id>/<index>  one sealed chunk; file id as 32 lowercase hex digits, index in decimal
  staging/<uuid>/           a running import; locked with flock by the process that runs it
```

Schema version 1 (`PRAGMA user_version = 1`, all tables `STRICT`, file identifiers as hex text):

| Table | Columns | Meaning |
| --- | --- | --- |
| `meta` | `key` text PK, `value` blob | `header`: the `VaultHeader` as JSON, needed to unlock with no network |
| `entries` | `record_name` text PK, `sealed` blob | One sealed `CatalogEntry`; `record_name` is a random lowercase UUID, later the CloudKit record name |
| `thumbnails` | `file_id` text PK, `sealed` blob | One sealed thumbnail |
| `contents` | `file_id` text PK, `chunk_count` int, `uploaded` int 0/1, `last_use` int | A file whose content is known to this device; `last_use` is a growing counter, not a time |
| `chunks` | `file_id` text, `idx` int, `size` int, PK (`file_id`, `idx`), foreign key to `contents` with cascade | Chunks present on this device |
| `pins` | `file_id` text PK | Pinned files and folders, on this device only |
| `outbox` | `sequence` int PK autoincrement, `kind` text (`entry`, `thumbnail`, `content`), `key` text, `operation` text (`save`, `delete`), unique (`kind`, `key`) | What phase 3 still has to send |

**Room for phase 3.** Every change writes its `outbox` row in the same transaction. A repeated change replaces the row and gets a new `sequence`, so an uploader can tell that a record changed while it was being sent. An entry with no rows in `chunks` is an item in iCloud only; some rows mean a partly downloaded one. How the queue is processed, retried and merged with remote changes is left to phase 3, which may add tables by a migration.

**What stays readable to someone with the disk:** the number of entries, files and thumbnails, their sizes, which random identifiers are pinned or uploaded, and the order of last use. No names, structure, types or dates.

## File structure

```
Packages/SealedSealCore/
  Sources/SealedSealCore/ThumbnailCipher.swift     sealed thumbnails (Task 9)
Packages/SealedSealStorage/
  Package.swift
  Sources/SealedSealStorage/
    StorageError.swift          errors
    Database.swift              SQLite connection, statements, transactions
    Schema.swift                tables and migrations
    FileSystem.swift            the few file operations storage needs, replaceable in tests
    ChunkStore.swift            chunk files, staging, cleanup of leftovers
    CatalogIndex.swift          folder tree in memory
    VaultStore.swift            the actor: create, open, close, transactions
    VaultStore+Catalog.swift    browsing, folders, rename, move
    VaultStore+Import.swift     import
    VaultStore+Content.swift    reading
    VaultStore+Cache.swift      pins, release, limit, status, usage
    VaultStore+Trash.swift      trash and permanent deletion
    Session.swift               open readers and the closed state
    ContentReader.swift         random access to one file
    ThumbnailRenderer.swift     thumbnails from the source file
  Tests/SealedSealStorageTests/ one test file per source above, plus
    TestSupport.swift           temporary vaults, made-up files
    FaultyFileSystem.swift      full disk and crash at a chosen operation
    AcceptanceTests.swift
docs/local-storage.md           description of the local data
```

## Tasks and dependencies

Each task is one PR. Sizes are estimates of added lines including tests.

| Task | Content | Needs | Can run in parallel with | Lines |
| --- | --- | --- | --- | --- |
| 1 | Package, database, schema | phase 1 merged | 9 | 500 |
| 2 | Chunk files, staging, cleanup | 1 | 3, 9 | 550 |
| 3 | Folder tree in memory | 1 | 2, 9 | 450 |
| 4 | `VaultStore`: create, open, folders | 2, 3 | 9 | 650 |
| 5 | Import | 4 | 9 | 700 |
| 6 | Reading back | 5 | 8, 9 | 450 |
| 7 | Pins, release, cache limit, status | 6 | 8, 10 | 700 |
| 8 | Trash and permanent deletion | 5 | 6, 7, 10 | 500 |
| 9 | Thumbnail cipher in the core | phase 1 merged | 1 to 8 | 200 |
| 10 | Thumbnails at import | 5, 9 | 6, 7, 8 | 450 |
| 11 | Acceptance tests and description | 6, 7, 8, 10 | none | 400 |

Commands, with `DEVELOPER_DIR` set as in `AGENTS.md`:

- One suite: `scripts/safetest.sh swift test --package-path Packages/SealedSealStorage -j 3 --filter <Suite>`
- Before a PR: `make test TEST_PACKAGES=Packages/SealedSealStorage` and `make lint`

Below, "Run: `<Suite>`" means the first command.

---

### Task 1: Package, database and schema

**Files:**
- Create: `Packages/SealedSealStorage/Package.swift`
- Create: `Packages/SealedSealStorage/Sources/SealedSealStorage/{StorageError,Database,Schema}.swift`
- Test: `Packages/SealedSealStorage/Tests/SealedSealStorageTests/{DatabaseTests,SchemaTests,TestSupport}.swift`

**Interfaces:**
- Consumes: package `../SealedSealCore`
- Produces:

```swift
public enum StorageError: Error, Equatable {
    case vaultNotFound, vaultAlreadyExists, wrongVaultKey, closed
    case newerDatabase(version: Int), database(code: Int32), io(errno: Int32), diskFull
    case unsupportedType, notARegularFile, sourceUnreadable, sourceDownloadFailed, sourceChanged
    case itemNotFound, notAFolder, invalidName, wouldCreateCycle
    case contentNotLocal(chunks: [Int]), contentDamaged(chunk: Int)
    case pinnedByFolder(FileID)
}
enum SQLValue: Equatable, Sendable { case int(Int64), text(String), blob(Data), null }
final class Database {   // not Sendable: owned by one actor
    init(url: URL, create: Bool) throws
    func run(_ sql: String, _ values: [SQLValue] = []) throws
    func rows(_ sql: String, _ values: [SQLValue] = []) throws -> [[SQLValue]]
    func transaction<T>(_ body: () throws -> T) throws -> T
    func close()
}
enum Schema { static let version = 1; static func migrate(_ database: Database) throws }
```

Rules:
- Pragmas on every connection: `journal_mode=WAL`, `synchronous=FULL`, `fullfsync=1`, `checkpoint_fullfsync=1`, `secure_delete=ON`, `temp_store=MEMORY`, `foreign_keys=ON`; busy timeout 5 seconds.
- `transaction` uses `BEGIN IMMEDIATE`; the write lock also protects the file operations of Tasks 2 and 5 against another process. On an error it rolls back only if `sqlite3_get_autocommit` returns 0, then rethrows the original error.
- `SQLITE_FULL` becomes `.diskFull`, every other failure `.database(code:)` with the extended code. The message of SQLite is never passed on. Values are always bound, never put into the SQL text.
- `migrate` runs in one transaction. A `user_version` above `Schema.version` throws `.newerDatabase` and changes nothing.

- [ ] **Step 1: Create the package**

`swift-tools-version: 6.0`, platforms as in the core, library and test target `SealedSealStorage`, dependency `.package(path: "../SealedSealCore")`.

- [ ] **Step 2: Write the failing tests**

```swift
@Test func valuesRoundTrip() throws { /* int, text with diacritics, empty and non-empty blob, null */ }
@Test func pragmasAreActive() throws { /* reading them back: wal, 2, 1, 1, 1, 2, 1 in the order above */ }
@Test func failedTransactionLeavesNothing() throws { /* insert, then throw TestError → TestError is rethrown, 0 rows */ }
@Test func fullDatabaseReportsDiskFull() throws {
    // PRAGMA max_page_count=20, insert 4,000-byte blobs in one transaction until it fails
    // → StorageError.diskFull, 0 rows, and the connection accepts a small transaction afterwards
}
@Test func migrationCreatesAllTables() throws { /* the 7 tables of "Data on disk"; user_version == 1 */ }
@Test func migrationIsRepeatable() throws { /* insert a pin, migrate again → the pin is still there */ }
@Test func newerDatabaseIsRefused() throws { /* user_version = 2 → .newerDatabase(version: 2), still 2 afterwards */ }
@Test func errorsDoNotContainValues() throws { /* insert "secret-name" twice into a PK → "\(error)" does not contain it */ }
```

- [ ] **Step 3: Verify the tests fail** – Run: `DatabaseTests|SchemaTests`. Expected: compile error, the types do not exist.
- [ ] **Step 4: Implement `StorageError`, `Database`, `Schema`**
- [ ] **Step 5: Verify the tests pass** – Run: `DatabaseTests|SchemaTests`. Expected: PASS, 8 tests.
- [ ] **Step 6: Verify the package builds for iOS** – Run in the package directory: `../../scripts/safetest.sh xcodebuild build -scheme SealedSealStorage -destination 'generic/platform=iOS' -jobs 3`. Expected: `BUILD SUCCEEDED`; no simulator starts.
- [ ] **Step 7: Commit** – `Add storage package with SQLite wrapper and schema`

---

### Task 2: Chunk files, staging and cleanup

**Files:**
- Create: `Packages/SealedSealStorage/Sources/SealedSealStorage/{FileSystem,ChunkStore}.swift`
- Test: `Packages/SealedSealStorage/Tests/SealedSealStorageTests/{ChunkStoreTests,FaultyFileSystem}.swift`

**Interfaces:**
- Consumes: `StorageError`, `FileID`
- Produces:

```swift
protocol FileSystem: Sendable {
    func createDirectory(_ url: URL) throws
    func write(_ data: Data, to url: URL) throws   // new file, mode 0600, all bytes, then fsync
    func flush(_ directory: URL) throws            // F_FULLFSYNC on the directory
    func move(_ source: URL, to target: URL) throws
    func remove(_ url: URL) throws                 // recursive; a missing item is not an error
    func read(_ url: URL) throws -> Data
    func names(in directory: URL) throws -> [String]
    func availableCapacity(at url: URL) throws -> Int64
}
struct PosixFileSystem: FileSystem {}
extension FileID { var hex: String { get }; init?(hex: String) }

final class StagingArea: Sendable { let directory: URL; func unlock() }  // holds the flock until unlock or deinit
struct ChunkStore: Sendable {
    init(root: URL, fileSystem: any FileSystem)
    func makeStaging() throws -> StagingArea
    func write(_ sealed: Data, index: Int, to staging: StagingArea) throws
    func adopt(_ staging: StagingArea, as id: FileID) throws       // staging becomes chunks/<id>
    func adoptChunk(_ index: Int, from staging: StagingArea, into id: FileID) throws
    func read(_ id: FileID, index: Int) throws -> Data             // missing file → .contentNotLocal
    func localIndexes(of id: FileID) throws -> Set<Int>
    func remove(_ id: FileID) throws
    func discard(_ staging: StagingArea)
    func removeLeftovers(known: [FileID: Set<Int>]) throws
}
```

Rules:
- `makeStaging`, `adopt`, `adoptChunk` and `removeLeftovers` are called only inside `Database.transaction`. The write lock closes the gap between creating a staging directory and locking it, and between the move and the commit, even against a share extension running as a separate process.
- `adopt`: flush the staging directory, move it to `chunks/<id>`, flush `chunks`. An existing target is an error, never overwritten.
- `removeLeftovers` removes: every `chunks/<id>` not in `known`, every chunk file not in `known[id]`, and every staging directory whose lock it obtains. A staging directory locked by a running import stays.
- `ENOSPC` and `EDQUOT` become `.diskFull`, other failures `.io(errno:)`. `write` handles short writes.
- `FaultyFileSystem` wraps `PosixFileSystem`, counts all operations and takes `enum Fault { case diskFull(atWrite: Int), crash(atOperation: Int) }`. On `crash` a write first stores half of its bytes; that operation and all later ones then throw `SimulatedCrash` with no effect, so no cleanup can run, exactly as after a kill.

- [ ] **Step 1: Write the failing tests**

```swift
@Test func fileIDHexRoundTrips() throws { /* 16 × 0xAB → "abab…", back equal; 31 digits and "zz…" → nil */ }
@Test func adoptedChunksAreReadable() throws { /* chunks 0, 1, 2 → equal bytes, localIndexes == [0, 1, 2], staging is empty */ }
@Test func adoptRefusesExistingContent() throws { /* second adopt with the same id throws; the first content is unchanged */ }
@Test func missingChunkIsNotLocal() throws { /* read(index: 5) → .contentNotLocal(chunks: [5]) */ }
@Test func fullDiskIsReported() throws { /* Fault.diskFull(atWrite: 2) → .diskFull */ }
@Test func leftoversAreRemoved() throws {
    // an unknown content, an extra chunk 9 in a known content, an unlocked staging directory
    // → all three are gone, the known chunks are unchanged
}
@Test func runningImportSurvivesCleanup() throws { /* staging held by a StagingArea → still there after removeLeftovers */ }
@Test func removingTwiceIsHarmless() throws { /* remove(id) twice → no error, localIndexes is empty */ }
```

- [ ] **Step 2: Verify the tests fail** – Run: `ChunkStoreTests`. Expected: compile error.
- [ ] **Step 3: Implement `FileSystem`, `ChunkStore` and the test double**
- [ ] **Step 4: Verify the tests pass** – Run: `ChunkStoreTests`. Expected: PASS, 8 tests.
- [ ] **Step 5: Commit** – `Add chunk files with durable staging and cleanup`

---

### Task 3: Folder tree in memory

**Files:**
- Create: `Packages/SealedSealStorage/Sources/SealedSealStorage/CatalogIndex.swift`
- Test: `Packages/SealedSealStorage/Tests/SealedSealStorageTests/CatalogIndexTests.swift`

**Interfaces:**
- Consumes: `CatalogEntry`, `EntryKind`, `FileID`, `StorageError`
- Produces:

```swift
struct StoredEntry: Sendable, Equatable { let recordName: String; var entry: CatalogEntry }
struct CatalogIndex: Sendable {
    init(_ entries: [StoredEntry] = [])
    mutating func upsert(_ stored: StoredEntry)
    mutating func remove(_ id: FileID)
    subscript(id: FileID) -> StoredEntry? { get }
    var all: [StoredEntry] { get }
    func children(of parent: FileID?) -> [CatalogEntry]      // nil = root; without items in the trash
    func ancestors(of id: FileID) -> [CatalogEntry]          // nearest first
    func descendants(of id: FileID) -> [StoredEntry]         // without the item itself, including trashed ones
    func isInTrash(_ id: FileID) -> Bool                     // the item or any ancestor has trashedAt
    func trashed() -> [CatalogEntry]                         // items with their own trashedAt, newest first
    func checkMove(_ id: FileID, into parent: FileID?) throws
    func availableName(for name: String, in parent: FileID?) -> String
    static func validatedName(_ name: String) throws -> String
}
```

Rules:
- An item whose parent does not exist or is not a folder appears in the root. In a cycle, the member with the smallest identifier (byte order) appears in the root, so every device shows the same. The stored `parentID` is not changed. No walk through the tree uses recursion.
- `children` is sorted by name with `localizedStandardCompare`, then by identifier. Other orders belong to phase 5.
- `checkMove`: unknown item or a parent in the trash → `.itemNotFound`; parent is a file → `.notAFolder`; parent is the item or its descendant → `.wouldCreateCycle`.
- `validatedName` trims whitespace and newlines at both ends; an empty result, `.`, `..`, a name with `/` or a NUL character, or one over 255 UTF-8 bytes → `.invalidName`. Otherwise the name keeps its Unicode form.
- `availableName` adds ` 2`, ` 3`… before the extension until no live sibling has the same name. Names are compared case-insensitively after NFC normalization. The base name is shortened by whole characters if the result would exceed 255 bytes. (Question 6.)

- [ ] **Step 1: Write the failing tests**

```swift
@Test func childrenAreSortedAndWithoutTrash() { /* "10.pdf", "9.pdf", trashed "1.pdf" → ["9.pdf", "10.pdf"] */ }
@Test func trashedFolderHidesItsContent() { /* folder trashed, file inside → isInTrash(file), trashed() == [folder] */ }
@Test func orphanAppearsInRoot() { /* parentID of an unknown folder → in children(of: nil), parentID unchanged */ }
@Test func cycleAppearsInRoot() { /* A in B, B in A, file in B → exactly one of A and B in root, all three reachable, ancestors ends */ }
@Test func deepTreeDoesNotOverflow() { /* 20,000 nested folders → descendants(of: first).count == 19,999 */ }
@Test func moveIntoOwnDescendantIsRefused() { /* also into itself → .wouldCreateCycle */ }
@Test func moveIntoFileOrTrashIsRefused() { /* .notAFolder; .itemNotFound */ }
@Test(arguments: ["", "  \n", ".", "..", "a/b", "a\0b", String(repeating: "ř", count: 128)])
func invalidNames(name: String) { #expect(throws: StorageError.invalidName) { try CatalogIndex.validatedName(name) } }
@Test func duplicateNamesGetNumber() { /* "a.jpg" present → "a 2.jpg"; "a 2.jpg" present too → "a 3.jpg"; "A.JPG" clashes; folder "2025" → "2025 2" */ }
@Test func decomposedNameClashes() { /* "smlouvě.pdf" in NFC present, the NFD form is wanted → gets " 2" */ }
@Test func longNameStaysWithinLimit() { /* 255-byte name present → a new name of at most 255 bytes with the same extension */ }
```

- [ ] **Step 2: Verify the tests fail** – Run: `CatalogIndexTests`. Expected: compile error.
- [ ] **Step 3: Implement `CatalogIndex`** – a dictionary by identifier and a dictionary of children by parent; `upsert` and `remove` keep both current.
- [ ] **Step 4: Verify the tests pass** – Run: `CatalogIndexTests`. Expected: PASS.
- [ ] **Step 5: Commit** – `Add in-memory folder tree`

---

### Task 4: `VaultStore`: create, open, close and folders

**Files:**
- Create: `Packages/SealedSealStorage/Sources/SealedSealStorage/{VaultStore,VaultStore+Catalog,Session}.swift`
- Test: `Packages/SealedSealStorage/Tests/SealedSealStorageTests/VaultStoreTests.swift`

**Interfaces:**
- Consumes: Tasks 1 to 3; `VaultKey`, `VaultHeader`, `CatalogCipher`
- Produces:

```swift
public struct StorageConfiguration: Sendable, Equatable {
    public var cacheLimitBytes: Int64          // no default in the package (question 1)
    public var keepEverythingLocal: Bool       // the Mac option; the iOS app always passes false
}
public actor VaultStore {
    public static func create(at root: URL, header: VaultHeader, vaultKey: VaultKey, configuration: StorageConfiguration) throws -> VaultStore
    public static func open(at root: URL, vaultKey: VaultKey, configuration: StorageConfiguration) throws -> VaultStore
    public static func storedHeader(at root: URL) throws -> VaultHeader?   // nil when there is no vault
    public func replaceHeader(_ header: VaultHeader) throws                // after a password change
    public func close()
    public var unreadableEntryCount: Int { get }

    public func item(_ id: FileID) throws -> CatalogEntry
    public func children(of folder: FileID?) throws -> [CatalogEntry]
    public func path(to id: FileID) throws -> [CatalogEntry]               // root first, without the item
    public func createFolder(named name: String, in parent: FileID?) throws -> CatalogEntry
    public func rename(_ id: FileID, to name: String) throws -> CatalogEntry
    public func move(_ id: FileID, into parent: FileID?) throws -> CatalogEntry

    // for the extensions in later tasks
    func save(_ entries: [StoredEntry], also body: (Database) throws -> Void) throws
    func enqueue(_ kind: OutboxKind, key: String, _ operation: OutboxOperation, in database: Database) throws
}
enum OutboxKind: String { case entry, thumbnail, content }
enum OutboxOperation: String { case save, delete }
final class Session: Sendable { func check() throws /* .closed */; func close() }
```

Internal variants of `create` and `open` also take `fileSystem: any FileSystem`, `now: @Sendable () -> Date` and `chunkSize: Int`, so tests control faults, time and chunk size.

Rules:
- `save` seals the entries, writes them and their outbox rows and runs `body` in one transaction; the index changes only after the commit.
- `open`: migrate, call `removeLeftovers` with the content of `chunks` inside one transaction, then decrypt all entries into the index.
- An entry that cannot be opened is skipped, counted in `unreadableEntryCount` and left in the database unchanged. If there are entries and every one ends in `CoreError.authenticationFailed`, `open` throws `.wrongVaultKey`.
- `modifiedAt` is set to `now()` on every change of an entry, because phase 3 decides by it. `createdAt` is the time of adding to the vault; the player design shows it as "Added".
- Renaming does not change `kind` and allows a name a sibling already has; the user chose it.
- `close` ends the session, clears the index and drops the key and the database connection. Every later call throws `.closed`.
- `root` is created with `isExcludedFromBackup = true`. (Question 8.)

- [ ] **Step 1: Write the failing tests**

```swift
@Test func foldersSurviveReopening() async throws { /* create, folder "Smlouvy" with "2025" inside, close, open → same tree, names, dates */ }
@Test func headerIsAvailableBeforeUnlock() async throws { /* storedHeader == header; an empty directory → nil */ }
@Test func createRefusesExistingVault() async throws { /* .vaultAlreadyExists, the first vault still opens */ }
@Test func openRequiresVault() { /* empty directory → .vaultNotFound, and nothing was created in it */ }
@Test func wrongKeyIsReported() async throws { /* vault with one folder, another VaultKey → .wrongVaultKey */ }
@Test func damagedEntryDoesNotBlockVault() async throws {
    // 3 folders; flip a bit in one sealed entry, set the version byte of another to 2
    // → open succeeds, 1 folder visible, unreadableEntryCount == 2, both rows byte for byte unchanged
}
@Test func nothingReadableOnDisk() async throws {
    // folder "Nájemní smlouva" and close: no file under root contains the name in UTF-8 or UTF-16, or the raw vault key
}
@Test func everyChangeIsQueuedOnce() async throws { /* create + rename + move of one folder → one outbox row (entry, save), sequence grew each time */ }
@Test func failedSaveKeepsMemoryAndDiskInSync() async throws { /* body throws → children and the reopened vault both show the old state */ }
@Test func closedStoreRefusesWork() async throws { /* children, createFolder → .closed */ }
@Test func changeMovesModifiedAt() async throws { /* rename at now + 60 → modifiedAt moved, createdAt did not */ }
```

- [ ] **Step 2: Verify the tests fail** – Run: `VaultStoreTests`. Expected: compile error.
- [ ] **Step 3: Implement the three files**
- [ ] **Step 4: Verify the tests pass** – Run: `VaultStoreTests`. Expected: PASS, 11 tests.
- [ ] **Step 5: Commit** – `Add vault store with persistent encrypted catalog`

---

### Task 5: Import

**Files:**
- Create: `Packages/SealedSealStorage/Sources/SealedSealStorage/VaultStore+Import.swift`
- Test: `Packages/SealedSealStorage/Tests/SealedSealStorageTests/{ImportTests,ImportInterruptionTests}.swift`

**Interfaces:**
- Consumes: `FileSealer.seal(contentsOf:emit:)`, `ChunkCipher`, `CatalogCipher.kind(forFilename:)`, `ChunkStore`, `VaultStore.save`
- Produces:
  - `public func importFile(at source: URL, named name: String? = nil, into parent: FileID? = nil, progress: @escaping @Sendable (_ sealedBytes: Int64) -> Void = { _ in }, phase: @escaping @Sendable (ImportPhase) -> Void = { _ in }) async throws -> CatalogEntry` (`phase` for a source that is only in the cloud, issue #79; `name` for pictures from Photos, otherwise the file name)
  - `struct PreparedImport: Sendable { let id: FileID; let name: String; let kind: EntryKind; let layout: ChunkLayout; let chunkSizes: [Int]; let staging: StagingArea }`

Order of steps; it is what makes an interruption safe:

1. Check the name, the type (`.unsupportedType`), the parent, that the source is a regular file (`.notARegularFile`; also refuses a directory called `x.pdf`) and the free space: source size plus 29 bytes per chunk, otherwise `.diskFull`. Nothing has been written yet. A source that is only in the cloud is downloaded first, and its state is taken only after that (issue #79, see [local-storage.md](../../local-storage.md)).
2. Create the staging directory in a transaction.
3. Outside the actor, read the original date (issue #70, see [local-storage.md](../../local-storage.md)) and seal the source into staging. Before each chunk check `Task.checkCancellation()` and `session.check()`. Afterwards compare the size and modification time of the source with those before reading; a difference is `.sourceChanged`.
4. Back in the actor, in one `save` transaction: check the parent again, `adopt` the staging directory, insert `contents` (`uploaded` 0), all `chunks`, the entry with `availableName`, and outbox rows for the entry and the content.
5. Return after the commit. Only now may the app offer to delete the original.

On any error or cancellation: discard the staging directory and, if step 4 failed after `adopt`, remove `chunks/<id>`. The source is only ever read. After a crash, `open` does the same through `removeLeftovers`. Errors of reading the source become `.sourceUnreadable`.

- [ ] **Step 1: Write the failing tests for the normal course**

The tests use `chunkSize` 1,024. `storedPlaintext(_ id:)` in `TestSupport.swift` reads chunks through `ChunkStore` and `FileOpener`; Task 6 replaces it with the public reader.

```swift
@Test(arguments: [0, 1, 1024, 1025, 5000])
func importedFileIsStored(length: Int) async throws { /* reopened vault: same bytes, layout, kind and name; outbox has entry and content */ }
@Test func storedChunksAreCoreFormat() async throws { /* sizes == plaintext + 29, the first byte of each is 1 */ }
@Test(arguments: ["a.docx", "b", "c.mkv"])
func unsupportedTypeIsRefused(name: String) async throws { /* .unsupportedType; staging, chunks and entries are empty */ }
@Test func directoryIsRefused() async throws { /* a directory "x.pdf" → .notARegularFile */ }
@Test func sameNameTwiceKeepsBoth() async throws { /* "a.jpg", "a 2.jpg", each with its own content */ }
@Test func parallelImportsBothSucceed() async throws { /* two files of 200 chunks at once → both readable, browsing works meanwhile */ }
@Test func progressGrowsToFileSize() async throws { /* values never fall, the last == length + 29 × chunkCount */ }
@Test func sourceStaysUntouched() async throws { /* bytes and modification date equal after success and after a failure */ }
```

- [ ] **Step 2: Write the failing tests for interruptions**

"Clean" means: no new entry, content, chunk or outbox row, empty `staging`, no unknown directory in `chunks`, and a file imported earlier still reads.

```swift
@Test func crashAtEveryOperationIsAllOrNothing() async throws {
    // for n in 1... : new vault with one earlier file, import a 3-chunk file with Fault.crash(atOperation: n),
    // drop the store, reopen with PosixFileSystem → clean, or the new file complete and readable.
    // Stop at the first n where the import succeeds; expect n > 8, so that the loop really covered the import.
}
@Test func fullDiskAtEveryWriteIsClean() async throws { /* the same loop with Fault.diskFull(atWrite: n) → .diskFull and clean without reopening; then the import succeeds on a healthy disk */ }
@Test func fullDatabaseAtCommitIsClean() async throws { /* lower max_page_count to the current page_count, import 500 chunks → .diskFull, clean */ }
@Test func lowSpaceIsRefusedUpFront() async throws { /* availableCapacity below the need → .diskFull, 0 writes */ }
@Test func cancellationIsClean() async throws { /* cancel from progress after chunk 2 → CancellationError, clean */ }
@Test func closingStopsImport() async throws { /* close() from progress → .closed; reopened vault is clean */ }
@Test func changedSourceIsRefused() async throws { /* append to the source during progress → .sourceChanged, clean */ }
@Test func parentTrashedDuringImport() async throws { /* set trashedAt of the parent through save during progress → .itemNotFound, clean */ }
#if os(macOS)
@Test func killedProcessLeavesConsistentVault() async throws {
    // exit test: the child opens the vault, imports 300 chunks and sends itself SIGKILL from progress at chunk 150;
    // the parent expects .signal(SIGKILL), opens the vault → clean, and imports the same file successfully
}
#endif
```

The exit test needs a compiler that supports captured values. If the CI image does not, pass the path through an environment variable instead of dropping the test.

- [ ] **Step 3: Verify the tests fail** – Run: `ImportTests|ImportInterruptionTests`. Expected: compile error.
- [ ] **Step 4: Implement `VaultStore+Import.swift`**
- [ ] **Step 5: Verify the tests pass** – Run: `ImportTests|ImportInterruptionTests`. Expected: PASS.
- [ ] **Step 6: Commit** – `Add crash-safe import of files`

---

### Task 6: Reading back

**Files:**
- Create: `Packages/SealedSealStorage/Sources/SealedSealStorage/{ContentReader,VaultStore+Content}.swift`
- Modify: `Packages/SealedSealStorage/Sources/SealedSealStorage/Session.swift`
- Test: `Packages/SealedSealStorage/Tests/SealedSealStorageTests/ContentReaderTests.swift`

**Interfaces:**
- Consumes: `FileOpener`, `ChunkStore`, `Session`
- Produces:
  - `public func openContent(_ id: FileID) throws -> ContentReader` on `VaultStore`; a folder → `.itemNotFound`
  - `public func storeChunk(_ sealed: Data, index: Int, of id: FileID) throws` on `VaultStore`, for content downloaded in phase 3
  - `public final class ContentReader: Sendable { public let entry: CatalogEntry; public func read(_ range: Range<Int64>) throws -> Data; public func missingChunks(in range: Range<Int64>) -> [Int] }`
  - on `Session`: `func register(_ id: FileID, _ opener: FileOpener) throws -> UUID`, `func opener(_ token: UUID) throws -> FileOpener`, `func release(_ token: UUID)`, `func isOpen(_ id: FileID) -> Bool`

Rules:
- The reader does not hold the key; `Session` does and clears it on `close`, so a player still holding a reader gets `.closed`. `deinit` of the reader releases its token.
- `read` is synchronous, works outside the actor and decrypts only the chunks it needs. If any are missing it throws `.contentNotLocal(chunks:)` listing all missing ones in the range; phase 3 downloads them and repeats the read.
- `openContent` sets `last_use` to the highest value plus one, and deletes rows in `chunks` whose file no longer exists.
- A chunk that fails authentication → `.contentDamaged(chunk:)`. Nothing is deleted; replacing it from iCloud belongs to phase 3.
- `storeChunk` first opens the chunk with the file key, so a wrong one is refused before it is written, then uses staging and `adoptChunk`. It creates the `contents` row with `uploaded` 1 if there is none. A chunk already present is left alone.

- [ ] **Step 1: Write the failing tests**

```swift
@Test func readsAnyRange() async throws { /* 5,000 bytes: 0..<5000, 1500..<2600, 4999..<5000 and an empty range equal the source */ }
@Test func readsEmptyFile() async throws { /* 0..<0 → empty Data */ }
@Test func readsAfterReopening() async throws { /* import, close, open, read → same bytes */ }
@Test func reportsAllMissingChunks() async throws { /* chunks 1 and 3 of 5 deleted → .contentNotLocal(chunks: [1, 3]); a range within chunk 0 still reads */ }
@Test func closedVaultStopsReader() async throws { /* read after close() → .closed */ }
@Test func damagedChunkIsReportedAndKept() async throws { /* flipped bit in chunk 1 → .contentDamaged(chunk: 1), the file still exists */ }
@Test func downloadedChunkCompletesContent() async throws { /* remove chunk 1, storeChunk it → the whole file reads */ }
@Test func foreignChunkIsRefused() async throws { /* chunk of another file, and chunk 2 offered as 1 → .contentDamaged, nothing stored */ }
@Test func openedContentIsMostRecent() async throws { /* import a, b; open a → last_use(a) > last_use(b) */ }
```

- [ ] **Step 2: Verify the tests fail** – Run: `ContentReaderTests`. Expected: compile error.
- [ ] **Step 3: Implement the reader and `VaultStore+Content.swift`; use the reader in the tests of Task 5 instead of `storedPlaintext`**
- [ ] **Step 4: Verify the tests pass** – Run: `ContentReaderTests|ImportTests`. Expected: PASS.
- [ ] **Step 5: Commit** – `Add random-access reading of stored files`

---

### Task 7: Pins, release, cache limit and status

**Files:**
- Create: `Packages/SealedSealStorage/Sources/SealedSealStorage/VaultStore+Cache.swift`
- Modify: `Packages/SealedSealStorage/Sources/SealedSealStorage/{VaultStore,VaultStore+Catalog,VaultStore+Content,Session}.swift` (apply the limit at the moments listed below)
- Test: `Packages/SealedSealStorage/Tests/SealedSealStorageTests/CacheTests.swift`

**Interfaces:**
- Consumes: `Session.isOpen`, `ChunkStore.remove`, `CatalogIndex`
- Produces, on `VaultStore`:

```swift
public enum LocalState: Sendable, Equatable { case onDevice, partial(localChunks: Int, totalChunks: Int), inCloudOnly, missing }
public struct ItemStatus: Sendable, Equatable { public let state: LocalState; public let isPinned: Bool; public let isWaitingForUpload: Bool }
public struct StorageUsage: Sendable, Equatable { public let vaultBytes, readableLocalBytes, localBytes, pinnedBytes, cacheBytes, waitingForUploadBytes: Int64 }

public func pin(_ id: FileID) throws
public func release(_ id: FileID) throws
public func status(of id: FileID) throws -> ItemStatus
public func usage() throws -> StorageUsage
public func setConfiguration(_ configuration: StorageConfiguration) throws
public func markUploaded(_ id: FileID) throws        // called by phase 3 when all chunks are in iCloud
public func contentToDownload() throws -> [FileID]   // pinned but incomplete; everything incomplete with keepEverythingLocal
func enforceCacheLimit() throws
```

Rules:
- An item is pinned when it or any folder above it has a pin, so a file added to a pinned folder is pinned too. In the trash, pins do not count but are kept for a restore.
- The cache is content that is uploaded and not pinned. Only this counts towards the limit. When it exceeds the limit, whole files are released from the lowest `last_use` until it fits. Files with an open reader are skipped.
- The limit is applied after everything that can add to the cache or make a cached file releasable: opening the vault, opening content, storing a chunk, `markUploaded`, `release`, `setConfiguration`, `move` (the item may leave a pinned folder), moving to the trash (Task 8), and when the last reader of a file is gone. For the last one `Session` gets `onLastRelease: @Sendable (FileID) -> Void`, from which the store starts a task. With `keepEverythingLocal` nothing is released automatically.
- Readers of another open handle of the same vault, also in another process, cannot be seen. Every handle therefore holds a shared `flock` on `chunks` from opening to `close`, and the limit is applied only by a handle that gets the exclusive lock without waiting. Otherwise it releases nothing and tries again at the next opportunity. The locks change only inside a write transaction of the database. `release` and permanent deletion by the user do not wait for other handles (#61).
- `release` removes the pin and at once the local content of the item, or of all files in a folder, unless a file is pinned on its own, open, or not uploaded yet; such content stays and joins the cache when it may. If the item is pinned only through a folder: `.pinnedByFolder(id of that folder)`. With `keepEverythingLocal` it only removes the pin. (Questions 2 and 3.)
- Removing content: delete the `chunks` rows in a transaction, then the files; `contents` stays. A failure to delete files is not an error for the user: the next `open` finishes it.
- Status of a file: all chunks → `.onDevice`; some → `.partial`; none and uploaded, or no `contents` row → `.inCloudOnly`; none and not uploaded → `.missing`, a damage the user must see. Status of a folder: the sum over live files in it; no file → `.onDevice`; `.missing` if any file is missing. The percentage of a running transfer is added by phase 3.
- `vaultBytes` is the sum of plaintext lengths of all entries including the trash and `readableLocalBytes` the part of it on this device; the app shows these two. The others are sizes on disk.

- [ ] **Step 1: Write the failing tests**

```swift
@Test func oldestContentIsReleasedFirst() async throws { /* a, b, c of 10 chunks, uploaded; open a; limit for two → b in cloud only, a and c on device */ }
@Test func notUploadedContentIsNeverReleased() async throws { /* limit 0, 3 files not uploaded, release() on each → all still read */ }
@Test func pinnedContentIsNeverReleased() async throws { /* limit 0, uploaded and pinned → on device; cacheBytes == 0 */ }
@Test func openContentIsNotReleased() async throws { /* limit 0, reader open → reads; reader gone → in cloud only with no other call (wait at most 5 s) */ }
@Test func movingOutOfPinnedFolderAppliesLimit() async throws { /* limit 0, uploaded files in a subfolder of a pinned folder; move the subfolder to root → all in cloud only */ }
@Test func folderPinCoversNewAndNestedFiles() async throws { /* pin a folder, import into its subfolder → isPinned; move out → not pinned */ }
@Test func releaseInsidePinnedFolderNamesFolder() async throws { /* .pinnedByFolder(folder) */ }
@Test func releaseFreesSpaceAtOnce() async throws { /* uploaded, high limit → directory gone, status in cloud only, entry and name still there */ }
@Test func releasingFolderKeepsOwnPins() async throws { /* the file pinned on its own stays, the other goes */ }
@Test func keepEverythingLocalReleasesNothing() async throws { /* limit 0 → all on device; contentToDownload lists the incomplete file */ }
@Test func partialContentHasPartialStatus() async throws { /* 2 of 5 chunks → .partial(localChunks: 2, totalChunks: 5) */ }
@Test func lostUnsentContentIsMissing() async throws { /* delete files of a not uploaded content, openContent → status .missing */ }
@Test func interruptedReleaseIsFinishedOnOpen() async throws { /* crash when removing files → after reopening: in cloud only, directory gone */ }
@Test func usageAddsUp() async throws { /* one pinned, one cached, one waiting → exact byte counts; localBytes == their sum */ }
@Test func pinsSurviveReopening() async throws { /* pin, close, open → isPinned; outbox has no row for the pin */ }
```

- [ ] **Step 2: Verify the tests fail** – Run: `CacheTests`. Expected: compile error.
- [ ] **Step 3: Implement `VaultStore+Cache.swift`**
- [ ] **Step 4: Verify the tests pass** – Run: `CacheTests`. Expected: PASS, 15 tests.
- [ ] **Step 5: Commit** – `Add pinning, release and cache limit`

---

### Task 8: Trash and permanent deletion

**Files:**
- Create: `Packages/SealedSealStorage/Sources/SealedSealStorage/VaultStore+Trash.swift`
- Test: `Packages/SealedSealStorage/Tests/SealedSealStorageTests/TrashTests.swift`

**Interfaces:**
- Consumes: `CatalogIndex.trashed`, `descendants`, `VaultStore.save`, `ChunkStore.remove`
- Produces, on `VaultStore`:
  - `public static let trashRetention: TimeInterval = 30 * 86_400`
  - `public func moveToTrash(_ id: FileID) throws`
  - `public func trash() throws -> [CatalogEntry]`
  - `public func restore(_ id: FileID) throws -> CatalogEntry`
  - `public func deletePermanently(_ id: FileID) throws` (only an item in the trash, otherwise `.itemNotFound`)
  - `public func removeExpiredTrash() throws -> Int` (number of removed entries)

Rules:
- Trashing a folder sets `trashedAt` only on the folder; its content is hidden with it. An item already in the trash keeps its date.
- `restore` clears `trashedAt`. If the original folder is in the trash or no longer exists, the item goes to the root. (Question 4.)
- `removeExpiredTrash` removes items with `now - trashedAt >= trashRetention`. A date in the future is not expired. The app calls it after unlocking and once a day while unlocked (phases 4 and 5).
- Permanent deletion takes the item and all descendants. One transaction removes `entries`, `thumbnails`, `contents`, `chunks` and `pins` and writes outbox rows `delete` for the entry, thumbnail and content. Files are deleted after the commit; `open` finishes an interrupted deletion.
- Task 7 may be merged earlier or later. Whichever is second adds the call of `enforceCacheLimit` to `moveToTrash` and the test `trashedPinDoesNotCount`.

- [ ] **Step 1: Write the failing tests**

```swift
@Test func trashedItemIsHiddenAndReadable() async throws { /* not in children, in trash(), content still reads, survives reopening */ }
@Test func expiryIsExact() async throws { /* 30 days − 1 s → 0 removed; exactly 30 days → 1 removed, file and rows gone */ }
@Test func futureDateDoesNotExpire() async throws { /* trashed, clock set back 1 year → 0 removed */ }
@Test func folderGoesWithDescendants() async throws { /* folder / folder / 2 files → 4 removed, 4 entry deletes and 2 content deletes in outbox */ }
@Test func restoreReturnsToOriginalFolder() async throws { /* same parentID, trashedAt nil */ }
@Test func restoreFromTrashedOrRemovedFolderGoesToRoot() async throws { /* both cases → parentID nil */ }
@Test func trashingTwiceKeepsDate() async throws { /* second call 10 days later → original date */ }
@Test func liveItemCannotBeDeletedPermanently() async throws { /* .itemNotFound, item unchanged */ }
@Test func crashDuringDeletionIsFinishedOnOpen() async throws { /* Fault.crash at each operation → after reopening either all is there, or no row and no file */ }
@Test func trashedPinDoesNotCount() async throws { /* limit 0, uploaded, pinned, trashed → released; restore → isPinned again */ }
```

- [ ] **Step 2: Verify the tests fail** – Run: `TrashTests`. Expected: compile error.
- [ ] **Step 3: Implement `VaultStore+Trash.swift`**
- [ ] **Step 4: Verify the tests pass** – Run: `TrashTests`. Expected: PASS.
- [ ] **Step 5: Commit** – `Add trash with removal after 30 days`

---

### Task 9: Thumbnail cipher in the core

**Files:**
- Create: `Packages/SealedSealCore/Sources/SealedSealCore/ThumbnailCipher.swift`
- Create: `Packages/SealedSealCore/Tests/SealedSealCoreTests/ThumbnailCipherTests.swift`
- Create: `Packages/SealedSealCore/Tests/SealedSealCoreTests/Vectors/thumbnail-v1.json`
- Modify: `docs/format-v1.md`

**Interfaces:**
- Consumes: `VaultKey.thumbnailKey()`, `FileID`, `CoreError`
- Produces: `public struct ThumbnailCipher: Sendable { public init(vaultKey: VaultKey); public func seal(_ image: Data, for id: FileID) throws -> Data; public func open(_ sealed: Data, for id: FileID) throws -> Data }`

Phase 1 defines the thumbnail key but no format. The format, approved by the owner on 30 December 2026, follows the catalog entry: `version (1 byte = 1) ‖ nonce (12 random bytes) ‖ ciphertext ‖ tag (16 bytes)`, AES-256-GCM, AAD = ASCII `sealedseal/v1/thumbnail/` followed by the 16 bytes of the `FileID`. The frozen vector is `sealedThumbnail` in `format-v1.json` (#27) instead of a separate file `thumbnail-v1.json`.

- [ ] **Step 1: Write the failing tests**

```swift
@Test func thumbnailRoundTrips() throws { /* 50,000 bytes → equal; sealed size + 29 */ }
@Test func thumbnailOfAnotherFileIsRejected() throws { /* another FileID → .authenticationFailed */ }
@Test func thumbnailFromAnotherVaultIsRejected() throws { /* .authenticationFailed */ }
@Test func changedThumbnailIsRejected() throws { /* flipped bit → .authenticationFailed; 28 bytes → .malformed; version 2 → .unsupportedVersion(2) */ }
@Test func storedThumbnailStillOpens() throws { /* thumbnail-v1.json: key 07 × 32, FileID 01 × 16 → "sealedseal" */ }
```

- [ ] **Step 2: Verify the tests fail** – Run: `scripts/safetest.sh swift test --package-path Packages/SealedSealCore -j 3 --filter ThumbnailCipherTests`. Expected: compile error.
- [ ] **Step 3: Implement the cipher, freeze the vector with a one-off generator (delete it afterwards), describe the format in `docs/format-v1.md`**
- [ ] **Step 4: Verify all core tests pass** – Run: `make test TEST_PACKAGES=Packages/SealedSealCore`. Expected: PASS.
- [ ] **Step 5: Commit** – `Add sealed thumbnail format`

---

### Task 10: Thumbnails at import

**Files:**
- Create: `Packages/SealedSealStorage/Sources/SealedSealStorage/ThumbnailRenderer.swift`
- Modify: `Packages/SealedSealStorage/Sources/SealedSealStorage/{VaultStore,VaultStore+Import}.swift`
- Test: `Packages/SealedSealStorage/Tests/SealedSealStorageTests/ThumbnailTests.swift`

**Interfaces:**
- Consumes: `ThumbnailCipher`, `PreparedImport`
- Produces:
  - `protocol ThumbnailRendering: Sendable { func render(_ source: URL, named name: String, kind: EntryKind) async -> Data? }`, `struct SystemThumbnailRenderer: ThumbnailRendering`
  - `public func thumbnail(of id: FileID) throws -> Data?` on `VaultStore`
  - `PreparedImport` gains `sealedThumbnail: Data?`

Rules:
- JPEG, longest side at most 512 pixels, quality 0.8, never enlarged, orientation applied, no metadata of the original (location in particular). Created only in memory.
- Photo: `CGImageSourceCreateThumbnailAtIndex` with caching off. PDF: the first page on white through PDFKit. Video: `AVAssetImageGenerator` at 1 second, or at 0 in a shorter video or when there is no picture at 1 second. Text, a protected PDF and anything that cannot be rendered: `nil`.
- It is rendered during import, when the readable source is at hand anyway. No thumbnail never fails the import. The thumbnail and its outbox row go into the transaction of step 4.
- A stored thumbnail that cannot be opened → `nil`; the catalog must stay browsable.

- [ ] **Step 1: Write the failing tests** – images, a PDF and a one-second video are generated in the test (`CGContext`, `AVAssetWriter`), with no fixtures from real life.

```swift
@Test func photoThumbnailIsSmallAndUpright() async throws { /* 2000×1000 JPEG, orientation 6, GPS data → 256×512, no GPS and no EXIF orientation */ }
@Test func smallPhotoIsNotEnlarged() async throws { /* 100×80 → 100×80 */ }
@Test func pdfAndVideoHaveThumbnails() async throws { /* both decode as JPEG, longest side <= 512 */ }
@Test func brokenPhotoStillImports() async throws { /* random bytes "x.jpg" → imported, thumbnail nil */ }
@Test func thumbnailIsStoredSealed() async throws { /* the row does not begin with FF D8 and opens to the same JPEG after reopening */ }
@Test func thumbnailStaysAfterRelease() async throws { /* remove the content of the file → thumbnail(of:) still returns the image */ }
@Test func permanentDeletionRemovesThumbnail() async throws { /* no row left; if Task 8 is not merged yet, it adds this test */ }
@Test func renderingWritesNoFiles() async throws { /* in a process of its own: the system counts no bytes written by it, except for its own graphics programs with the first video, an unrelated one */ }
```

- [ ] **Step 2: Verify the tests fail** – Run: `ThumbnailTests`. Expected: compile error.
- [ ] **Step 3: Implement the renderer and connect it to the import**
- [ ] **Step 4: Verify the tests pass, interruptions included** – Run: `ThumbnailTests|ImportTests|ImportInterruptionTests`. Expected: PASS.
- [ ] **Step 5: Commit** – `Store encrypted thumbnails at import`

---

### Task 11: Acceptance tests and description

**Files:**
- Create: `Packages/SealedSealStorage/Tests/SealedSealStorageTests/AcceptanceTests.swift`
- Create: `docs/local-storage.md`

**Interfaces:**
- Consumes: only the public interface of the package

- [ ] **Step 1: Write the tests** with the default 4 MiB chunk and realistic sizes; each deletes its data

```swift
@Test func phaseTwoIsDone() async throws {
    // "A file can be imported, the app closed, and the file read again with no network":
    // VaultHeader.create with a password → create, import a photo, a PDF, a TXT and an MP4 into nested folders, close;
    // storedHeader → unlock(password:) → open → same tree, thumbnails and SHA-256 of every file
}
@Test func largeFileUsesLittleMemory() async throws { /* 1 GB file: import and read by 4 MiB → same SHA-256, peak phys_footprint grows by less than 100 MB */ }
@Test func largeCatalogOpensQuickly() async throws { /* 10,000 entries in 500 folders with 30 KB thumbnails → open and children of the root under 2 s */ }
@Test func nothingReadableAfterFullScenario() async throws {
    // after the first scenario plus rename, trash and release: search every file under root for each name
    // (UTF-8 and UTF-16), a 32-byte sample of each source, "%PDF", FF D8 FF at the start of a value, and the vault key
}
```

The limits of 100 MB and 2 s are working values. If one fails, report the measured number in the PR; do not raise the limit silently.

- [ ] **Step 2: Run them** – Run: `AcceptanceTests`. Expected: PASS. If a test finds a defect, the fix with its own small test belongs to this PR only when it is a few lines; otherwise it is a new issue.
- [ ] **Step 3: Write `docs/local-storage.md`** – the layout of the directory, the tables, the order of steps of import, release and deletion, what an interruption leaves and what cleans it, what stays readable on the disk, and the extension points for phase 3. No code samples.
- [ ] **Step 4: Verify the whole package and iOS** – Run: `make test TEST_PACKAGES=Packages/SealedSealStorage`, `make lint` and the iOS build from Task 1. Expected: PASS, no findings, `BUILD SUCCEEDED`.
- [ ] **Step 5: Commit** – `Add acceptance tests and description of local storage`

---

## Coverage of the specification

| Requirement | Where |
| --- | --- |
| §3 Catalog encrypted with its own key | Task 4 |
| §3 Thumbnails encrypted with their own key | Tasks 9 and 10 |
| §3 Chunks cannot be swapped, reordered or cut off undetected | Phase 1; surfaced by Task 6 |
| §3 Both wrapped keys in CloudKit | Phase 3; the local copy of the header is in Task 4 |
| §3 Vault key in the Keychain, biometrics | Phase 4 |
| §3 Nothing readable outside memory | Tasks 4, 10 and 11; clipboard, previews and logs of the app: phases 4 to 6 |
| §4 Catalog and thumbnails always complete on the device | Tasks 4 and 10; downloading them: phase 3 |
| §4 Pinned files and folders permanently | Task 7 |
| §4 Cache up to a configured limit, oldest first | Task 7; the setting: phase 7 |
| §4 "Keep everything local" on Mac | Task 7 (nothing released, list of what to download); download: phase 3 |
| §4 Local copies in the same encrypted form | Tasks 4 to 6, 10 |
| §4 Resumed transfers, file complete elsewhere only when all chunks are up, iCloud full | Phase 3; partial content and `markUploaded` are ready in Tasks 6 and 7 |
| §4 Interrupted sync never loses data | Phase 3; locally: content not uploaded is never released (Task 7) |
| §4 Offline browsing and opening | Tasks 4, 6, 10 and 11 |
| §4 Imported files are queued | Queue written in Task 5; processed in phase 3 |
| §4 Newer rename or move wins, deletion moves to the trash everywhere | Phase 3; `modifiedAt`, `trashedAt` and the queue in Tasks 4 and 8 |
| §5 Folders nested to any depth; rename, move | Tasks 3 and 4 |
| §5 Pin, release, status | Task 7; transfer percentage: phase 3; display: phase 5 |
| §5 Trash, removal after 30 days | Task 8; the regular call: phases 4 and 5 |
| §5 Import, unsupported type refused | Task 5; pickers, share sheet, messages, deleting the original: phase 5 |
| §5 Export, list and grid | Phase 5; reading in Task 6 |
| §5 Viewers, video chunk by chunk | Phase 6 on top of `ContentReader` |
| §6 Keys and content wiped on locking | `close()` in Tasks 4 and 6; when to lock: phase 4 |

To settle in later phases: on iOS a process suspended while it holds a file lock in a shared container may be terminated by the system (from experience, not verified here), so phase 5 must check this for the share extension and run imports under a background task. The app must also reload the tree after the extension has imported something (phase 5).

## Questions for the owner

The specification does not determine these points. The tasks are written according to the recommendations so that work can be planned; only questions 1, 9 and 11 are decided. The last column says what a different answer changes.

| # | Question | Recommendation | Affects |
| --- | --- | --- | --- |
| 1 | What is the default cache limit? | **Decided by the owner on 30 December 2026: 5 GB on iPhone and iPad. On the Mac everything stays on the device by default; with that switched off the limit is 20 GB.** The package takes the value from the app and has no default. A vault that does not synchronize keeps everything on every device (issue #132). | Phase 7 |
| 2 | What does "release" do: free the space at once, or only remove the pin and leave the file to the cache? | Free the space at once. The specification uses the same word for removing old cache items. A file not uploaded yet stays until it is uploaded. | Task 7 |
| 3 | Can one file be released inside a pinned folder? | No; the app says which folder it is pinned by. Exceptions would be hard to understand later. | Task 7 |
| 4 | Where does a restored item go when its folder is in the trash or gone? | To the root of the vault. | Task 8 |
| 5 | Can the user delete items from the trash before 30 days, and do pins keep trashed files on the device? | Yes to deleting, after a confirmation. Pins do not count in the trash and return with a restore. | Tasks 7 and 8, phase 5 |
| 6 | What happens when a file with the same name is imported into the same folder? | Keep both and number the new one ("a 2.jpg"). Renaming to an existing name is allowed. | Tasks 3 and 5 |
| 7 | What happens to a running import when the vault locks? On iPhone it locks by default as soon as the app goes to the background. | Cancel it, leave nothing behind and say so; the original is untouched. Continuing would keep the key in memory after locking. | Task 5, phase 4 |
| 8 | Should the local vault be part of iCloud device backups and Time Machine? | No: iCloud already holds it, and a backup would count against the quota twice. A file not uploaded yet is then only on that device. | Task 4 (one setting) |
| 9 | Is the thumbnail format in Task 9 approved? It adds a new format string. | **Decided by the owner on 30 December 2026: yes.** It copies the scheme of catalog entries (issue #82). | Task 9 |
| 10 | Is it acceptable that bookkeeping on the disk is not encrypted (sizes, counts, pins, order of last use, all under random identifiers)? | Yes; it is close to what Apple can see. Hiding it would need an encrypted database, a new dependency. | Task 1 |
| 11 | Should the vault remember the original date of a photo or document? The entry of phase 1 has only the time of adding and of the last change. | **Decided by the owner on 30 December 2026: yes.** The entry has the optional `originalDate`, filled by the import (issue #70). | Issue #70, Task 5 |

## What this plan does not cover

CloudKit and processing of the queue, the Keychain and biometrics, automatic locking, pickers and other parts of the interface, export, viewers and settings. These belong to phases 3 to 7 in `docs/build-plan.md`.
