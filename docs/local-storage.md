# SealedSeal – Local Storage

How the package `SealedSealStorage` keeps a vault on the device. What the app must do is in [specification.md](specification.md), sections 3 to 5. The formats of the sealed data belong to `SealedSealCore`; the storage never seals anything under a format of its own.

## Principles

- The disk holds only sealed data and bookkeeping under random identifiers. Names, the folder structure, types, dates, content and keys are readable only in memory, between opening and closing the vault.
- One actor, `VaultStore`, makes all changes of the catalog in a process; `SyncStore` writes next to it the state of the sync and downloaded chunks. Encryption during an import and reading of content run outside it, so the vault can be browsed meanwhile.
- Files are created before the database rows that refer to them, and removed after those rows. An interruption can therefore leave a file nobody refers to, but not a row whose file was never stored.
- Content that has not been uploaded is removed only by a permanent deletion, never by a release or the cache limit.

## Directory of the vault

| Path | Content |
| --- | --- |
| `catalog.sqlite`, with `-wal` and `-shm` | The database |
| `chunks/<file id>/<index>` | One sealed chunk of one file. The file identifier is 32 lowercase hex digits, the index is decimal and starts at 0. A chunk holds 4 MiB of the original, the last one the rest. |
| `staging/<uuid>/<index>` | Sealed chunks of a running import or of a chunk being stored. The process that works with the directory holds a lock on it (`flock`), which the system releases when the process ends. |

The directory is excluded from device backups. Files and directories the storage creates for chunks are accessible only to their owner.

## Handoff from the share extension

The share extension never opens the vault. `HandoffWriter` seals a file under the same formats and with the key of the vault, and leaves it in a directory shared by the app and the extension, from which `VaultStore.takeOverHandoff` takes it over. The directory is `Library/Application Support/Handoff` in the App Group that the app and the extension name in their Info.plist (`AppGroup`, from `APP_GROUP` in `Config/App.xcconfig`). An unsigned build and the Mac app have no group, so nothing is written or taken over there.

| Path | Content |
| --- | --- |
| `vault.json` | What the extension must know before it asks for the key: the version of this layout, the identifier of the vault and whether unlocking with biometrics is on |
| `<vault id>/staging/<uuid>/` | A file being written, locked with `flock` like the staging of an import |
| `<vault id>/ready/<uuid>/` | A whole and durable file: `entry`, `thumbnail` if there is one, and `chunks/<index>` |

The name of the directory is the record name of the sealed entry, which has no parent folder. The whole shared directory is excluded from device backups and holds no database, header or key.

`HandoffWriter.write` reads and checks the source in the same way as an import, steps 1 to 7 below, with the same code (`SourceSealer`). Then it flushes the chunks and the entry, moves the directory from `staging` to `ready` in one step and flushes that too. Only then does it report success. After an error, a cancellation or `close` nothing stays; after a killed process there is only a directory in `staging` that nobody locks. If the process is killed right after the move, the file is whole and ready although nobody was told.

An extension may use much less memory than an app. When the free memory is lower than an estimate for the thumbnail and 48 MB for the rest, the file is stored without a thumbnail. The estimate is 64 MB for a video or a PDF. For a photo it depends on the content, not on the name:

| Format | Estimate for each pixel | Measured at the peak |
| --- | --- | --- |
| JPEG | 4 bytes | 0.2 bytes |
| PNG, 8 bits for each channel | 4 bytes | 4.1 bytes interlaced, 0.3 otherwise |
| PNG, 16 bits for each channel | 8 bytes | 8.1 bytes interlaced, 0.8 otherwise |
| HEIC and HEIF coded by parts | 1 byte, and 8 bytes for each pixel of one part | 0.4 bytes |
| HEIC and HEIF in one piece | 9 bytes | 5.6 bytes with 8 bits, 7.2 with 10 bits |
| WebP and anything else | 8 bytes | 8.1 bytes lossless, 5.6 lossy with transparency, 4.1 lossy without it |

Measured with made-up pictures of 50 megapixels (HEIF in one piece 35) on a Mac with macOS 27, one process for each picture. What is over the estimate fits into the 48 MB. The estimate does not count on the lower values of JPEG and PNG, because a file may also be of the kind that is decoded whole.

`VaultStore.takeOverHandoff` looks only into the directory of its own vault and does this for each file in `ready`:

1. The entry is opened. A directory without one is what was left of a file taken over earlier, and is removed. So is a file that the vault already has or has deleted permanently.
2. The entry must be a file in the root with a valid name and a kind that matches it, and exactly the chunks of its layout must be there with exactly their sizes. The content itself is not decrypted; a damaged chunk is found when it is read, as in any other file. A thumbnail that cannot be opened is left out.
3. The chunks are cloned into a locked staging directory of the vault, which takes no space. Where the drive cannot share data, they are copied after a check of the free space. They are never moved: until the commit the handoff may be the only copy.
4. The rest is the end of an import, steps 8 and 9 below, with the same rows: a new record name, a free name in the root and the changes to send. The date of import is the time of taking over.
5. After the commit the entry of the handoff is removed first, then the rest. When this is interrupted, the next call finishes it.

A file that is damaged, comes from a newer version of the app or does not fit stays where it is and is reported; the others are taken over. At the start, directories in `staging` that nobody locks and that were last changed more than an hour ago are removed. The hour protects a directory that the extension has just created and not locked yet.

The app (`StoredVaultService`) writes `vault.json` whenever it creates or opens the vault, turns the unlocking with biometrics on or off, or finds out its state, and removes it when there is no vault. It takes files over after each unlock, without delaying it, and when the interface asks for it: the app became active, or the extension sent `HandoffSignal`, a Darwin notification without content that any process could send, so it is only a hint. Files that were not taken over are found and reported by every call; the interface tells the user once until something changes. Only one take-over runs at a time and a lock ends it.

The extension reads the key only through the target `SealedSealKeychain`, which has nothing that could store or delete one. It sees another state of biometrics than the app, so it never compares it, and no answer of the Keychain makes it change anything.

## Database

SQLite from the system, in the write-ahead log mode. Every commit is flushed to the drive, deleted values are overwritten, and temporary data stay in memory. The version of the schema is in `user_version`, now 6. A vault of an older version is migrated in one transaction when it is opened, with or without the key. A database of a newer version is refused and left unchanged.

| Table | One row is | Columns |
| --- | --- | --- |
| `meta` | A value of the whole vault: the header needed to unlock it with no network, the identifier of the iCloud account, and for each zone in iCloud its identifier and the token of the last fetch; `joining` until a vault joined from iCloud has its whole catalog; `loss` after content in iCloud was lost, until the user decides (1) and then until everything is checked (2); `suspensions`, how many times the confirmations of iCloud were suspended or lost; `handover.…`, an upload handed over to the system: its identifier, chunks and the number of suspensions before it, until its end is known; and the changes of the header described in "Header of a synchronized vault" | `key`, `value` |
| `entries` | One sealed catalog entry, a file or a folder | `record_name` (a random UUID), `sealed`; the version iCloud confirmed last: `base_sealed`, `system_fields`, `cloud_content` (0 uploading, 1 complete, 2 removed), all null for an entry that is not there. After the loss of the chunks only `cloud_content` is null, of folders too, so that it does not tell them from files |
| `thumbnails` | One sealed thumbnail; a file from which none can be made has no row | `file_id`, `sealed` |
| `old_thumbnails` | A thumbnail known to be replaced by another one, so that it does not come back from iCloud. Goes with the file | `file_id`, `nonce` (the one of the sealed thumbnail; empty when the user chose one for a file without any) |
| `contents` | A file whose content this device has or had | `file_id`, `chunk_count` (of the whole file), `uploaded` (safely in iCloud), `last_use` (a growing counter, not a time), `checked` (whether the confirmation in `uploaded` holds now; with `uploaded` = 0 it says that iCloud has all chunks except those here with `uploaded` = 0), `release_when_uploaded` (the user has released it, but it could not be removed yet) |
| `chunks` | A chunk present on this device; goes with its row in `contents` | `file_id`, `idx`, `size` (sealed), `uploaded` (confirmed by iCloud), `verified` (0 for a chunk downloaded without the key, until it is checked) |
| `modes` | A file or folder with a mode of its own, on this device only. Until version 4 these were `pins`, which became always offline | `file_id`, `mode` (0 automatic, 1 always offline, 2 always online) |
| `outbox` | A change to send to iCloud. Content to upload is not here: it is what `contents` has with `uploaded` = 0 | `sequence` (random), `kind` (`header`, `entry`, `thumbnail`, `content`), `key`, `operation` (`save`, `delete`), `chunk_count` (of a file whose content is to be deleted from iCloud; 0 for a waiting tombstone of an item that expired by itself), `choice` (of a thumbnail: 0 a copy, 1 chosen by the user, 2 chosen and maybe already stored in iCloud) |
| `sent` | A version of an entry sent to iCloud since the last confirmed one, with no answer yet | `record_name`, `sealed` |
| `inbox` | A sealed entry received from iCloud, waiting for the open vault | `record_name`, `system_fields` (null when the zone it came from was lost), `sealed`, `content` (as `cloud_content`) |
| `downloads` | A file whose content waits to be downloaded | `sequence`, `file_id`, `chunk_count`, `chunk_size` (before sealing), `priority` (0 kept on this device, 1 opened, 2 playback) |

\* Prepared for the sync, not used yet.

The tables named by entries, `entries`, `outbox` and `sent`, have no `rowid` and are sorted by their random keys, because `contents` and `thumbnails` keep the order of import. Write to `outbox` with `ON CONFLICT (kind, key)`, never with `OR REPLACE`: two equal random numbers, however unlikely, must be an error and not remove another change.

The folder tree is not in the database. It is built in memory from the decrypted entries when the vault is opened. Tombstones of deleted items are left out. An entry that cannot be opened, because it is damaged or written by a newer version of the app, stays in the database, is only counted, and does not prevent opening the rest. If the key opens no entry and some refuse it, the vault is not opened.

## Order of steps

### Import

1. The name, type and target folder are checked. For a source that is only in the cloud, so is the free space, including the space for its download when it is on the volume of the vault.
2. A coordinated read of the source begins (`NSFileCoordinator`) and lasts until the import ends, so programs that coordinate their writes wait. A source that is only in the cloud is downloaded first, see below. Cancelling the import or closing the vault ends the waiting.
3. The state of the source (size, date and identity) is remembered, only now because a download changes it. If the source was moved or replaced while waiting, the import fails. The free space is checked and a locked staging directory is created.
4. The original date is read from the source, see below. Missing or damaged metadata never stop the import.
5. A thumbnail is made of the source and sealed in memory, see below. A file from which none can be made is imported without it.
6. The source is read by chunks. Each one is sealed in memory and written to staging. The source is only ever read.
7. The state of the source is compared with the remembered one. If anything differs, the import fails.
8. In one transaction the staging directory is flushed and moved to `chunks`, the move is flushed, and the rows in `entries`, `thumbnails`, `contents`, `chunks` and `outbox` are written.
9. After the commit the entry is added to the tree in memory and the import reports success. Only now may the original be deleted.

An error, a cancellation or closing the vault before the commit adds nothing.

A file in a folder of a cloud service (OneDrive, iCloud Drive, Dropbox and others) may be only in the cloud. The app itself writes no readable copy of it. The download is made by the service, into its own folder and as if the user opened the file, so the readable file then stays there until the user or the service removes it. On the Mac the import shows how far the download is if the service publishes it to other programs.

A folder is read by one coordinated read for each of its folders, for which the service can first download the list of what is inside. Each file is then imported as above, one after another. Whether a service downloads also the files already for the read of their folder is up to the service and the system. On the Mac the folder is read in the same way again after its import and before it is moved to the Trash, to find out whether it has changed.

The original date (`originalDate` of the entry) is the first available of:

1. The date in the file. Photo: EXIF `DateTimeOriginal` with `OffsetTimeOriginal`. Video: the creation date in its metadata. PDF: its creation date. A photo or PDF without an offset is taken to be in the current time zone of the device.
2. The modification date of the source file, always used for a text and for a file without a viewer.

A date in the file is ignored if it cannot be read, does not exist in the calendar, is before the year 1800 or more than a day in the future, or is within a day of zero in QuickTime (1904) or Unix (1970), which programs write for an unknown date. The system frameworks read the source in place and only the parts they need, and a video is not allowed to refer to other files or servers.

The thumbnail is a JPEG in sRGB, at most 512 pixels wide and high, never enlarged, upright and with no metadata of the original, so also without the location:

- Photo: the whole picture, not the preview some files carry in them. The first one of an animated picture. Transparent parts show a checkerboard of two grays, #606060 and #909090: black and white have a contrast of at least 3 : 1 to both of them, and a gray picture differs from at least one. The viewer uses the same grays.
- Video: the picture at 1 second. In a shorter video, or when there is no picture at that time, the first one.
- PDF: the first page on white.
- A text, a file without a viewer, a PDF protected by a password, a video protected against copying and a damaged file have none.

It is made by ImageIO, AVFoundation and PDFKit from the source in place and exists only in memory until it is sealed. QuickLook is never used, because it keeps previews of its own. With the first video a process renders, macOS 26 may store its own compiled programs for the graphics chip in the cache directory of the user (`com.apple.metal`); they are the same for every video and hold nothing of it. A test checks that nothing else is written. `thumbnail(of:)` returns it also when the content is only in iCloud or the file is in the trash, and nothing when it is missing or cannot be opened. Files imported before thumbnails existed have none.

For a video the user can choose another frame in the viewer. The frame of the time the player shows is read again through the loader of the player, by chunks and in memory, and `setThumbnail(_:of:)` makes the same kind of JPEG from it, seals it and writes `thumbnails`, `old_thumbnails` and `outbox` in one transaction. The entry does not change. How it gets to the other devices is in [sync.md](sync.md), section "Thumbnails".

The interface asks for a thumbnail only when its row or tile is on the screen, at most four at a time, and decodes it outside the main thread. It keeps the pictures used last, at most 64 MB, only in memory, and a lock wipes them. After a thumbnail was replaced, here or on another device, the shown ones are read again. A file without a thumbnail shows the icon of its type. The picture that follows the pointer while items are dragged has neither names nor thumbnails, because it can leave the window.

### Modes, release and the cache limit

Every file and folder can have one of three modes, on this device only. The mode of the item itself wins, then the one of the nearest folder with a mode, otherwise the item is automatic.

A mode chosen for a folder applies to everything in it: in the same transaction the modes of all files and folders below it, at any depth, are removed, also when the folder already has the chosen mode. An item inside can get another mode afterwards; it holds until a mode is chosen for a folder above it. A mode chosen for a file changes only that file.

| Mode | Content |
| --- | --- |
| Automatic | What is here stays while there is room. With "keep everything local" all of it is downloaded and stays |
| Always offline | All of it is downloaded and stays. In the trash it is automatic |
| Always online | Removed as soon as it is safely in iCloud and nobody reads it, also with "keep everything local" and in the trash |

Automatic is stored only for an item inside a folder with another mode, as an exception until a mode is chosen for a folder above it. Content that was always offline and now is automatic, because of a change of a mode, a move here or on another device or the trash, stays and counts as opened just now; its running download stops and the downloaded part stays.

Removing content from this device:

1. In one transaction the rows in `chunks` of the files are removed. The row in `contents` stays, so the content is known to be in iCloud.
2. After the commit the files are removed. Another transaction holds the write lock meanwhile, so that a chunk stored again by another process is not lost.

Content is removed only when it is safely in iCloud: `uploaded` and `checked` are both 1, read in the same transaction as the removal. This holds for all three ways:

- **Always online.** Content that is not safe or is being read stays and is removed after the confirmation, after the last reader is gone, or at the next opening.
- **A release**, once and by the user, which does not change the mode. A single file that is not safe is refused. In a folder such files stay and get `release_when_uploaded`, and so does an open file; they are then removed in the same way. Setting the file or a folder with it to always offline cancels the wait, and so do moving it into such a folder, even for a while and before the confirmation, and "keep everything local". Content that is always offline is not released.
- **The cache limit** counts only safe content of automatic files and releases whole files from the least recently used one; open files are skipped. When less space is free on the device than `minimumFreeBytes` (2 GB), it releases also below the limit, only as much as is missing. With "keep everything local" it releases nothing, whatever space is free.

The cache limit, always online and a release that waited do nothing while another handle of the vault is open, because its readers cannot be seen. Content whose mode cannot be told, because the entry of the file or of a folder above it cannot be opened, stays.

### Status

The status of an item is not stored. It follows from `contents`, `chunks`, `downloads`, `cloud_content` of the entry and from whether the vault belongs to an iCloud account; the table is in the [plan of the sync](superpowers/plans/2026-12-30-sync.md#2-status-and-progress). What is being transferred right now is known only to the sync, which passes it in. For a single file the disk is checked too, so a lost chunk is seen at once; the status of its folder shows it after the file was opened.

A vault that does not synchronize keeps everything on every device. Once it synchronizes, the limit is 5 GB on iPhone and iPad; on the Mac everything stays by default, and without that option the limit is 20 GB. This applies at once when a device joins a vault or turns the sync on.

### Downloads

- Files to be kept on this device wait in the table `downloads` and are downloaded whole, also while the vault is locked.
- What a reader needs is requested from `SyncEngine.requestChunks` and only in memory: just those chunks are downloaded, before everything with a lower priority, and nothing is left in the queue when the reader stops waiting or the app ends. They belong to the cache.
- A seek in a video ends the requests for the old place. Their chunks that have not started are not downloaded; those on their way are finished and stored.
- Downloads leave at least 100 MB free on the device. When there is less, only they are paused.
- A chunk that iCloud does not have is tried twice. It is then a damage, but only if the account and the zones are still those of the vault.
- A reader without a connection gets an error after the second attempt, about a second later. Files to be kept wait for the network.

### Trash and permanent deletion

Moving to the trash only changes the entry; the content stays. After 30 days, or on request, the item is deleted permanently with everything in it:

1. In one transaction the entries are replaced by tombstones, their rows in `contents`, `chunks`, `modes`, `downloads` and `thumbnails` are removed, and the deletions of the entries are written to `outbox`. In a synchronized vault the sealed thumbnail stays until iCloud confirms the deletion, which may still be cancelled.
2. After the commit the entries disappear from memory and the chunk files are removed.

Emptying the trash uses the same deletion for up to 100 items in one transaction. `trashContents` remembers the identifiers and the times of trashing, and `deletePermanently(_:of:)` leaves out what does not match any more. When a batch fails, its items are deleted one by one.

A tombstone is a sealed entry with `deletedAt` and without the name. It stays for good. An item that was changed after its folder was moved to the trash, for example on another device, does not expire with the folder and moves to the root.

In a synchronized vault `expireTrash` replaces `removeExpiredTrash`. It only hides the items; their content is removed after iCloud confirms the deletion. `SyncEngine` calls it after each fetch. An item with an unsent change in it waits.

Until a joined vault has its whole catalog, nothing expires and a folder cannot be deleted permanently (`StorageError.catalogIncomplete`): its content that has not arrived would stay in iCloud without the folder, and the user could not see it. A single file can be deleted.

## Interruptions

| Interrupted | What is left | What happens at the next opening |
| --- | --- | --- |
| Import before the move | A staging directory nobody locks | It is removed |
| Import between the move and the commit | A directory in `chunks` without rows | It is removed |
| Import after the commit | The whole file | Nothing to do |
| Release or deletion before the commit | Everything as before | Nothing to do |
| Release or deletion after the commit | Chunk files without rows | They are removed |

The cleanup runs under the write lock, removes only what no row refers to, and leaves the staging of an import that still runs in another process. It also covers files that could not be removed because of an error.

If chunk files disappear in another way, opening the content removes their rows. Uploaded content is then reported as partial or in iCloud only, and content that was not uploaded as missing, a damage the user must see.

### Suspension on iPhone and iPad

The system ends an app that is suspended with "a file lock or SQLite database lock" ([0xdead10cc](https://developer.apple.com/documentation/xcode/sigkill)). It also ends one whose background time runs out during a coordinated read ([NSFileCoordinator](https://developer.apple.com/documentation/foundation/nsfilecoordinator)). What the app holds:

| Held | How long | What is done |
| --- | --- | --- |
| Coordinated read of a source | One import | Released in time, see below |
| `flock` on the staging directory | One import | Released in time, see below |
| `flock` on the staging of a handoff | One file in the share extension | It lies in the shared container, so the extension must stop the writing before it is suspended; `write` ends only after the lock is released |
| Write lock of SQLite | One transaction | Short. The lock of the vault and the end of an import wait for it before they give their background time back; with a lock delay the app has much more time than a transaction needs. |
| `flock` on the directory of the vault and on `chunks` | While the app runs, or while the vault is open | Kept. They are in the own container of the app. Developers report that the system checks only containers shared by an app group, but the documentation does not say so and it was not tried on a device. |

`BackgroundImport` in `SealedSealUI` asks for background time when the app goes to the background during an import and gives it back only when the import has let go of its files, also after a lock. Five seconds before the estimated end, or when the system says that the time is over, it cancels the import, which then leaves nothing behind as after any cancellation. In the second case the app may be suspended as soon as the handler returns, so the handler waits for the files, at most two seconds, and gives the time back itself. One read of a source from the cloud that the provider blocks cannot be interrupted.

The vault itself does not move to the container shared with the extension, so the two permanent locks never get there.

## What stays readable on the disk

Somebody with access to the disk, but without the key, can see:

- the number of entries, files and thumbnails, the sizes of files, sealed entries and sealed thumbnails, and of which files the thumbnail was changed;
- which random identifiers have which mode, are uploaded or present on the device, and the order of their last use;
- after the sync is set up, the identifier of the iCloud account, the zones, and which entries were sent or received;
- which changes wait to be sent, which entries are waiting tombstones (in random order, so not what was deleted together) and which of them expired by themselves, which files wait to be downloaded and how urgently, the size of their chunks, and the times the system keeps for the files;
- the header of the vault: its random identifier, the parameters and salt of the password derivation, and the vault key wrapped with the password and with the recovery key.

In the directory shared with the extension also how many files wait, their sizes and times, and which entry, thumbnail and chunks belong together.

Names, the folder structure, types, dates in the catalog, content and keys are not among it. No row connects an entry with its file identifier or says that it is a folder, and nothing keeps the order in which entries were added or changed; since version 4 this holds also for older vaults. Three hints remain. Where only one entry and one file are new, they belong together. The log of SQLite (`catalog.sqlite-wal`) holds the last transactions one after another until it is written over, and an import is one transaction. And `system_fields` say when iCloud saved an entry, which the server knows anyway. `AcceptanceTests` search every file of a vault for names, samples of content and the vault key after an import, rename, trash and release.

## Room for phase 3 (sync)

- **Queue.** Each change writes its `outbox` row in the same transaction. A repeated change gets a new `sequence`, so the uploader can tell that a record changed while it was being sent. The number is random, so rows are sent in random order. `SyncStore` reads the queue and confirms what was sent.
- **Echoes.** A received version that iCloud confirmed to this device before, such as the echo of a save, does not go to the `inbox`, so it cannot hold back the next change while the vault is locked.
- **Record names.** `record_name` is meant to be the name of the CloudKit record.
- **Upload.** Chunks are separate files because CloudKit uploads assets from files. `nextUpload` returns the oldest import with unconfirmed chunks, `confirmChunk` stores each confirmation. When all are confirmed, `SyncEngine` asks iCloud once more whether it has them (`chunksNotFound` takes back the confirmation of those it does not have), the entry is sent with `content = 1`, and only its confirmation by `confirmContent` allows releasing the local content. Both the preparation of that entry and the confirmation are refused while a chunk is missing. Which entry belongs to the file is known only to the open vault, so after a restart with a locked vault the chunks go on and the entry waits; `contentsToComplete` lists such files.
- **Checked confirmations.** `suspendConfirmations` keeps `uploaded` and clears `checked`. `VaultStore.contentsToCheck` then lists the files to ask iCloud about, those the user wants to release first, and `SyncStore.finishCheck` stores the answers, unless the confirmations were suspended again meanwhile. A chunk missing in iCloud is uploaded from here, also when this device does not have the other ones. A chunk that is nowhere here makes the content missing: both marks are 0, what is here stays, and the entry goes with `content = 0`, so that another device can complete it.
- **Lost zones.** `zoneLost` drops what was confirmed in the zone and notes the loss, `adoptZones` stores the new identifiers and `leaveCloud` forgets the zones and the account. After a loss every file that is not confirmed is checked before its content is uploaded, because another device may have sent it already; `finishAllChecks` ends that.
- **Download queue.** `VaultStore` keeps `downloads` in line with what should be on the device, is complete in iCloud and is not complete here: after a change of a mode, folder, trash or configuration, after `applyInbox` and when the vault is opened. `requestDownload` adds a file that is being opened or played, which goes first. A file deleted on any device leaves the queue whatever its priority.
- **Downloaded chunks.** `storeDownloaded` works without the key. It checks the index and size, moves the file through staging as an import does, and marks the chunk as confirmed but not verified. `verifyDownloaded`, or the first read, decrypts it. A wrong chunk is dropped and downloaded once more; if it is wrong again before the vault is closed, it stays and the file is reported as damaged. A file can be read as soon as the needed chunks are there, and a reader can tell which are missing.
- **Changes from other devices.** `applyInbox` of the open vault merges the inbox in batches of 500, each in one transaction (one with a record the database refuses is halved until only that record is left out), and returns what was changed, added and deleted. An entry without an unsent change takes the received version. Otherwise the two are merged by fields against `base_sealed`, as described in "Conflicts" of the [plan](superpowers/plans/2026-12-30-sync.md), and a result that differs from the received version stays in the `outbox`. The versions in `sent`, stored by `willSend` before each request, count as known too: when the server stored a change, the answer was lost and the user has returned the entry to its former state since, the return is a change and is sent. What was added, moved or restored here into a folder that another device moved to the trash goes to the root, unless the other device had the item in that folder too.
- **Unreadable records.** A received entry that is damaged, written by a newer version of the app or of a kind this version does not know stays in the `inbox` and is counted as unreadable, and so does one that the database refuses. The entry on this device stays as it is, with its unsent change, and is not sent until the record can be opened or a newer one replaces it.
- **Deleted items.** An unsent tombstone is a row `delete` of the kind `entry` in the `outbox`. `nextDeletion` prepares the requests and finds what was deleted together from the sealed tombstones: deletions that fit go whole, of a larger one first its folders are moved to the trash in iCloud and then the items go from the deepest ones up. `confirmDeletion` removes what is left on this device and queues the content; `SyncStore.contentToRemove` lists the files whose thumbnail and chunks are to be deleted from iCloud, and `confirmContentRemoval` queues the entry with `content = 2`. A device that receives a tombstone removes its copy in `applyInbox`, and if it was still uploading the file, it queues the content too. Content that nobody removed 7 days after the deletion is queued by `expireTrash` of any device.
- **Cancelled deletions.** A newer restore on another device cancels a deletion that was not confirmed: the items return to the version iCloud has. A file whose content is neither complete in iCloud nor on this device stays deleted. An expiration is cancelled by any change of the item.
- **Time of a change.** `modifiedAt` is the current time, but always at least 1 ms after the previous one, so a device whose clock is behind can still change what it has seen.
- **A joined vault.** `VaultStore.create(joining:)` stores the header from iCloud together with the account and the mark `joining`. While the mark is there, an entry whose folder is not usable is hidden instead of shown in the root. `finishFetchingJoinedVault` notes the last page and the next `applyInbox` removes the mark, so it works also when the vault is locked in between.
- **Items before their folder.** In a synchronized vault `applyInbox` notes in `meta`, under `waiting_for_folder`, since when each item waits for a folder that has never been here, by their random identifiers. Such items are hidden for `folderPatience` (a day) and then shown in the root. A folder known to be deleted is not waited for. Only `meta` has a new key, so the version of the database does not change; an older version of the app ignores it.
- **Header of a synchronized vault.** `header` is the last one known to open the vault here and works with no network. A change made here waits as `pending_header`, with the versions it may replace in iCloud in `pending_base`, until iCloud has it. A header changed elsewhere waits as `received_header` until it has opened the vault here; it is stored as it came, so it may be damaged. `header_waits` tells that a page contained a header that has not been looked at, `key_change_refused` that iCloud had another change first, and `recovery_key_unseen` that the user has not confirmed having saved the last recovery key. `StoredHeaders` reads them and `SyncStore.takeCloudHeader` decides between them in one transaction.
- **State of the sync.** `SyncStore` has its own connection to the database and no key, so it works also while the vault is locked. A page of received changes and its token are stored in one transaction. `SyncEngine` of the package `SealedSealSync` runs the cycles and transfers content, made by `StoredVaultService` for a vault with an account, whose readers download through it what is missing. A chunk missing in iCloud means damage only when the entry there does not say that the file was deleted, and a chunk that arrives after the confirmations were suspended is not stored.
