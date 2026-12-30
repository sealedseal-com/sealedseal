# Share extension ("Save to vault") on iPhone and iPad: plan for #137

I read `origin/main` at `4b33cb4`, `feat/133-joining` (PR #139), and issues #137, #61, #130, #132, #133, #135 and #136. Nothing was built or run for the plan itself. The results of the [spike](../../spikes/share-extension.md) (Task 0) were added on 30 December 2026.

## Recommendation

**Way B, using only the existing format v1.**

- **How it works:** The vault stays in the app's private container. The extension reads the vault key from the Keychain with Face ID and seals each file exactly as an import does today. It puts the finished sealed file into an App Group container. The app takes it into the vault at the next unlock, or at once if it is unlocked and active.
- **No new cryptography:** It uses `VaultKey.fileKey`, `ChunkCipher`, `CatalogCipher` and `ThumbnailCipher` with the same keys, byte layouts and authenticated data. Only the arrangement of sealed files in a directory is new.
- **No migration:** The existing vault never moves, so the update cannot lose it.
- **No second handle:** The permanent `flock`s (`FolderLock`, `HandleLock`) and SQLite never enter a shared container. This is stricter than the "only adds" rule in the sync plan, and it answers the first point of #61.

**The price:** a shared file appears in the vault, and starts to sync, only after the app is next opened and unlocked. In way A it would appear sooner, but the app alone would still upload it.

**Gate passed:** on a real iPhone Face ID read the key in the share extension in all seven runs, from Files and Photos, and every file came in place. What was not measured is listed in the [spike](../../spikes/share-extension.md#not-measured).

### Rejected ways

| Way | Main reason |
| --- | --- |
| A. Vault in the App Group | It needs a risky move of the only copy of the data, and it puts locks held for the whole process life where iOS ends a suspended app. The app's in-memory catalog would also go stale. |
| B with a public key (no Face ID) | It would use HPKE with an X25519 key pair whose private key is wrapped by the vault key. That is a new scheme, and the specification says the design has no key exchange. It was a fallback in case Task 0 failed, and is not needed. |
| C. Open the app from the extension | `NSExtensionContext.open` is [supported only for Today and iMessage](https://developer.apple.com/documentation/foundation/nsextensioncontext/open(_:completionhandler:)). |
| C. "Open in" through document types | When the file is not opened in place, the app would get its own readable copy on disk. How Photos behaves here is not verified. |

## What Apple's documentation says

| Topic | Finding | Status |
| --- | --- | --- |
| Memory | Limits are ["significantly lower"](https://developer.apple.com/library/archive/documentation/General/Conceptual/ExtensibilityPG/ExtensionCreation.html) than for an app, with no number given. 120 MB comes from [React Native's docs](https://reactnative.dev/docs/app-extensions) and developers' reports. [`os_proc_available_memory`](https://developer.apple.com/documentation/os/os_proc_available_memory) gives the real value at run time. | **Measured:** about 210 MB available at the start, a peak of 44 MB while encrypting 2 GB |
| `0xdead10cc` | It hits a process that ["held on to a file lock or SQLite database lock during suspension"](https://developer.apple.com/documentation/xcode/sigkill). [Apple DTS](https://developer.apple.com/forums/thread/655225) says to release locks before suspension and that this covers extensions too. | Verified. That only shared containers are checked is **not documented**. |
| SQLite WAL | Closing the last connection and recovery take [exclusive locks](https://sqlite.org/wal.html), and there is one writer at a time. WAL alone does not remove the risk. | Verified; how iOS treats an idle WAL connection is **not verified** |
| Keychain group | An app's own identifier is an access group, and another app of the team [can be added to it](https://developer.apple.com/documentation/security/sharing-access-to-keychain-items-among-a-collection-of-apps) through `keychain-access-groups`. | Verified, **measured** also with `.biometryCurrentSet` in an extension |
| Face ID in an extension | The [`LAContext` documentation](https://developer.apple.com/documentation/localauthentication/lacontext) does not mention extensions. A [forum thread](https://developer.apple.com/forums/thread/129480) reports `LAErrorNotInteractive` in other extension types. [Bitwarden](https://bitwarden.com/help/kdf-algorithms/) recommends biometrics around its extension memory limit. | **Measured:** works in the share sheet over Files and Photos; other apps not measured |
| Biometric state hash | A [forum report](https://developer.apple.com/forums/thread/70570) says it differs by bundle ID. | **Measured:** the extension sees another state than the app although it can read the key. It must not compare it |
| Delivery of files | `loadFileRepresentation` [writes a temporary copy](https://developer.apple.com/documentation/foundation/nsitemprovider/loadfilerepresentation(fortypeidentifier:completionhandler:)). `loadInPlaceFileRepresentation` opens in place ["if possible"](https://developer.apple.com/documentation/foundation/nsitemprovider/loadinplacefilerepresentation(fortypeidentifier:completionhandler:)), otherwise it makes a local copy that is deleted when the coordinated read ends. | **Measured:** Files and Photos delivered everything in place, videos too. A copy and a video only in iCloud were not seen, both must still be handled |
| Time after closing | The system ends the extension [shortly after it finishes](https://developer.apple.com/library/archive/documentation/General/Conceptual/ExtensibilityPG/ExtensionOverview.html). [`performExpiringActivity`](https://developer.apple.com/documentation/foundation/processinfo/performexpiringactivity(withreason:using:)) asks for time and warns before suspension. | **Measured** without a request for time: from 4 s to more than 180 s. `performExpiringActivity` was not measured |
| Screen capture | [`sceneCaptureState`](https://developer.apple.com/documentation/uikit/uitraitcollection/scenecapturestate) exists since iOS 17. | `inactive` when nothing is captured. Its value during a recording or AirPlay was **not measured** |

I read forum threads other than 655225 only as search excerpts, because the site refused further requests.

**What this means for our rule:** calling the in-place method may itself make the system write a readable copy, and we learn that only afterwards. The specification does not cover this case, so the owner decided it, see decision 1 below.

## Design

### Shared container `group.com.sealedseal.app`

```
Library/Application Support/Handoff/
  vault.json                      vault ID, whether biometrics are on, layout version
  <vault id>/staging/<uuid>/      being written, flock held only while writing
  <vault id>/ready/<uuid>/        entry, thumbnail (optional), chunks/<index>
```

- `entry` is a normal sealed `CatalogEntry`. Its `recordName` is the directory's UUID, and it has no parent folder.
- The directory is excluded from backups. It holds no header, password data or key.
- Someone with access to the disk can also see how many files wait, their sizes and times, and which entry belongs to which chunks. Add this to `docs/local-storage.md`.

### What the extension does

1. It reads `vault.json` and checks for sharing, supported types and free space.
2. It shows one Face ID prompt per use. The key stays in memory only and is dropped at the end, on cancel, or when sharing starts.
3. For each file in turn, it holds a coordinated read, seals 4 MiB chunks, makes the thumbnail and compares the source state again.
   While a file is not delivered yet, for example a video only in iCloud, the sheet shows the progress and can be cancelled. A file delivered as a copy is read inside the callback of the system, never moved or kept.
4. It flushes everything (`F_FULLFSYNC`) and renames `staging` to `ready` in one step. Only then does the file count as saved.
5. It shows the result for each file. It never offers to delete the original.

**The sheet stays open until the last file is finished or cancelled.** Nothing relies on the time after closing, which varied from 4 s to more than 180 s: a file that is not finished is never in `ready`.

The work also runs inside `performExpiringActivity`, only to stop cleanly. If the system warns, the current file is cancelled and removed and the lock is released. Finished files stay. If the process is killed, only an unlocked `staging` directory remains.

### What the app does

Take-over runs after each unlock and when the app becomes active while unlocked. A Darwin notification without content covers iPad Split View. For each file:

1. Open the entry, then check the kind, layout, chunk count and exact chunk sizes.
2. **Copy, never move**, the chunks into the vault's own staging with `copyfile` and `COPYFILE_CLONE`. A move followed by a crash before the commit would let `removeLeftovers` delete the only copy.
3. In one transaction, adopt the chunks and write the same rows as an import, including `outbox`. The entry gets a new record name and a free name in the folder.
4. After the commit, delete the handed-over `entry` first, then the rest.

- **Repeated take-over:** if `contents` already has the file ID, only the leftover is deleted.
- **Unreadable or newer file:** it is kept and reported, never silently deleted.
- **Sync:** the engine learns of the change through `StoredVaultService.change`, which calls `vaultChanged()` (PR #139). The interface reloads through `catalogVersion`.
- **Cleanup:** the app removes a staging directory only when it is unlocked and more than an hour old. This closes the gap between creating and locking it.

### Keychain

The extension gets `keychain-access-groups` with `$(AppIdentifierPrefix)com.sealedseal.app`, which is the app's own default group. Existing keys keep working, nothing is migrated and no Team ID enters the code. The extension only reads. The state of biometrics it sees differs from the one of the app (measured), so it never compares it, and it never changes or deletes the key or its stored state, whatever the state or the result of the reading is.

### Decisions

| Situation | Behavior |
| --- | --- |
| Password in the extension | **No.** Argon2id takes 64 MiB of about 210 MB, and accepted headers allow up to 1 GiB. The app also blocks other keyboards through its app delegate, which an extension does not have. |
| No vault, or app not opened since the update | "Open SealedSeal first." Nothing is read. |
| Biometrics off, lost or unavailable | The extension explains how to turn them on in the app. Nothing is saved. |
| Vault already unlocked in the app | Face ID is still asked. The key is never passed between processes. |
| Screen or audio shared | Refused whenever capture is reported; if it starts later, the current file is cancelled. Whether the system reports a recording or AirPlay to an extension was not measured. |
| Thumbnails | The photos measured, up to 49 megapixels, needed at most 27 MB. Other formats can need more, so the extension skips the thumbnail when `os_proc_available_memory` is too low (see Task 6). |
| Dates | For a system copy of a file without its own date, such as TXT, the original date may be wrong. The files delivered in place had their dates; a copy was not measured. |
| Mac app | Not affected: no new target, entitlement or change to `package-macos.sh`. The handoff parameter is `nil` there. |

**If the owner chooses way A after all**, the migration would have to:

- clone the vault to a new directory in the group;
- flush it and open it with the key to check it;
- switch with one atomic marker;
- keep the old vault until a later successful unlock.

An interruption at any point then leaves the old vault valid. One [developer report](https://developer.apple.com/forums/thread/821222) describes an App Group container emptied by an update. I found no confirmation from Apple.

### Developer portal

| Item | Automatic signing | Manual signing |
| --- | --- | --- |
| App Group `group.com.sealedseal.app` | Xcode's [capability dialog](https://developer.apple.com/documentation/xcode/configuring-app-groups) creates it. Our project is generated, so it is **not verified** that the entitlement alone is enough. In the spike it was not: `xcodebuild` created the App IDs with App Groups turned on, but with no group assigned, and the signing failed. **Done:** the owner registered it and assigned it to both App IDs. | Register it and assign it to both App IDs |
| App ID `com.sealedseal.app.share` | **Done**, with the App Group | Create it with App Groups |
| Profiles | Regenerated by Xcode | New for the app and for the extension |
| Keychain sharing | Entitlement only | Included in the profile |

## Tasks

Every implementation task starts with the failing tests listed and updates the affected documents in the same PR. Line counts are estimates of added lines.

### Task 0: Spike on a device (done)
- **Files:** `Spikes/ShareExtension/`, `docs/spikes/share-extension.md`.
- **To measure** (for what was, see the spike):
  - Face ID and the shared Keychain item;
  - the memory limit, and the peak with 12, 24 and 48-megapixel photos, a PDF and 4K video;
  - `isInPlace` and leftovers for Photos and Files, including a 2 GB video and one only in iCloud;
  - time after closing, and capture and AirPlay detection.
- **Left out:** cloning between the two containers. It needs the App Group, so it is measured later with the real App IDs; the plan handles both outcomes.
- **Depends on:** the owner's device and consent. Use made-up data only.

### Task 1: Storage, writing a handoff (about 650)
- **Files:** new `SourceSealer.swift` (taken out of `VaultStore+Import.swift`) and `HandoffWriter.swift`; `HandoffWriterTests.swift`.
- **Tests:** `handoffOpensWithFormatV1`, `interruptedWriteIsNeverReady`, `cancelLeavesNothing`, `changedSourceIsRefused`, `noReadableBytesInContainer`, `lowMemorySkipsThumbnail`. Existing import tests stay unchanged.
- **Depends on:** no sync issue.

### Task 2: Storage, taking over (about 600)
- **Files:** new `HandoffInbox.swift` and `VaultStore+Handoff.swift`; tests.
- **Tests:** `crashBeforeCommitKeepsHandoff`, `crashAfterCommitDoesNotDuplicate`, `takenNameGetsNumber`, `wrongSizeIsKeptAndReported`, `otherVaultIsUntouched`, `runningStagingIsNotRemoved`, `takenOverFileIsQueuedForUpload`.
- **Depends on:** Task 1. Best after PR #126 (tombstones), before #130.

### Task 3: Keychain and vault service (about 550)
- **Files:** new target `SealedSealKeychain` in `Packages/SealedSealVault`, depending only on the core; `KeychainKeyStore.swift`, `StoredVaultService.swift`, `VaultService.swift`, `InMemoryVaultService.swift`, `ErrorMapping.swift`.
- **Tests:** `readerNeverDeletesKey`, `descriptorFollowsBiometrics`, `unlockTakesOverHandoff`, `lockStopsTakeOver`, `withoutContainerNothingChanges`.
- **Depends on:** Task 2 and #133 (PR #139), which rewrites `StoredVaultService`.

### Task 4: Extension logic (about 650)
- **Files:** new package `Packages/SealedSealShare` (`ShareModel`, `ItemLoader`, `ShareView`, English and Czech texts); `Makefile`, where the new package must be tested.
- **Tests:** `sharingRefusesBeforePrompt`, `sharingDuringImportStops`, `noVaultExplains`, `cancelledPromptSavesNothing`, `oneBadFileDoesNotStopOthers`, `expirationReleasesFiles`, `keyIsDroppedAtEnd`, `sheetStaysOpenUntilFilesAreReady`, `slowDeliveryShowsProgressAndCancels`, `copyIsReadInsideCallbackOnly`, `stateOfBiometricsIsNeverCompared`.
- **Depends on:** Tasks 0, 1 and 3. It does not link `SealedSealUI` or the sync.

### Task 5: Extension target and app integration (about 600)
- **Files:** `project.yml`, `Config/App.xcconfig`, `Config/Local.xcconfig.example`, `Apps/SealedSeal-iOS-Share/`, both iOS entitlement variants, `SealedSealApp.swift`, `VaultBrowser.swift`, `docs/specification.md`, `AGENTS.md`.
- **Details:**
  - an activation rule for images, movies, PDF and text;
  - `NSFaceIDUsageDescription` in the extension too;
  - `APPLICATION_EXTENSION_API_ONLY`;
  - a message about files that could not be taken over.
- **Measure with the real App IDs:** cloning from the App Group, and what the spike left out, above all capture of the screen, a video only in iCloud and a delivery as a copy.
- **Tests:** `returnToOpenVaultTakesOver`, `failedTakeOverIsReported`, string catalogs, `make build-ios`. Then a manual scenario on a device, including an update over an existing vault.
- **Depends on:** Tasks 3 and 4 and #136, which changes the same app start and reloads the catalog.

### Task 6: Missing thumbnails (about 350, not planned now)
- Task 0 has not shown the need: every measured photo and video got its thumbnail. PDFs and other formats were not measured.
- The app makes them during take-over, from content decrypted in memory, for photos and PDFs of limited size.
- **Depends on:** Task 2.

**Sync issues:** #132 is independent. #135 needs no change here, because a taken-over file looks like an imported one. #130 is not required.

## Risks

- **Capture of the screen may not be visible to the extension.** Measure it before the release.
- **Loss of waiting files.** Until take-over, the group container may hold the only copy. The extension therefore advises keeping the original until the file appears in the vault.
- **Large videos,** above all those only in iCloud, may be slow to prepare or fail in Photos (not measured), and the user must keep the sheet open.
- **Disk space:** if cloning between containers fails, take-over needs room for a second sealed copy. Check the space first and keep the file waiting.

## Decisions of the owner

Decided on 30 December 2026 (comment in #137). The chosen way is the sealed handoff in the App Group with the existing format v1 (way B).

| # | Decision |
| --- | --- |
| 1 | The **system** may make a short-lived readable copy while it hands a file to the extension. This is a narrow written exception: the app never makes, moves or keeps such a copy. |
| 2 | It is enough that shared files appear in the vault at the next unlock. |
| 3 | The extension requires biometrics, without a password, and asks at every use. |
| 4 | The spike (Task 0) may be installed on the iPhone of the owner, who starts it. |

Still open, with the recommendation:

| Question | Recommendation |
| --- | --- |
| If the system gives no answer about screen capture in the extension, may it continue? | Yes, as the app does today for an unclear state, but capture was not measured in Task 0, so decide only after it is. A reported capture is always refused. |
| Where do shared files go? | The top level of the vault. Choosing a folder would expose names to the extension. |
