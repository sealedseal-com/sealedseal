# How the sync works

A vault is synchronized through the private CloudKit database of its owner. This document describes what is stored there, in what order things happen and why nothing gets lost. The reasons and the alternatives are in the [plan](superpowers/plans/2026-12-30-sync.md), the database of the device in [local-storage.md](local-storage.md), the record types in the schema of CloudKit (issue #154).

Two rules stand above everything else:

- **Everything is encrypted before it leaves the device.** iCloud gets only sealed bytes and the bookkeeping listed below.
- **The local copy of a file is removed only when iCloud has confirmed the whole file**, or when the user deletes the file permanently.

## Records

There are three zones. The catalog is separate so that a new device can load it first; chunks are never listed, only fetched by name.

| Zone | Record | Content |
| --- | --- | --- |
| all three | `Zone` | A random identifier, made with the zone |
| `Catalog` | `Vault` | The header: the vault key wrapped with the password and with the recovery key |
| `Catalog` | `Entry`, one for each file and folder | The sealed entry (name, folder, dates, type, sizes) and the number `content` |
| `Thumbnails` | `Thumbnail`, named by the file or the folder | The sealed thumbnail, or the picture the user chose for the folder |
| `Chunks` | `Chunk`, named by the file and the index | A sealed chunk of at most 4 MiB, as an asset |

`content` is 0 while a file is being uploaded, 1 when all of it is in iCloud and 2 when the content of a deleted file was removed. A live folder has 1.

Chunks never change after the import, so sending one again is harmless. An entry, the header, the thumbnail of a video and the picture of a folder change, and are saved only over the version this device knows.

## The cycle

The structure of the vault, so folders, items, names and places, must reach the other devices within seconds, also while gigabytes of content are on their way. So one cycle does only that, and nothing large or slow belongs to it. One cycle runs at a time:

1. **Account and zones.** The account must be the one the vault belongs to and the zones must have the identifiers this device knows. Otherwise the sync stops and nothing is sent, received or released.
2. **Fetch.** Changes of the catalog come by pages. Each page and the position after it are stored together, so an interruption loses nothing. When iCloud no longer knows the position, everything is fetched again.
3. **Apply.** The open vault merges what came. While it is locked, the changes wait on the device, still sealed. A record that cannot be read or stored waits there too and holds back no other one. An item whose folder has not arrived is shown nowhere for a day at most, see below.
4. **Send.** The header and entries, then deletions. When the fetch fails, entries are sent all the same and deletions wait.

What follows runs next to the cycles, and the next cycle does not wait for it: thumbnails, the entries of files whose content is complete, the removal of deleted content and the questions whether content is still in iCloud. Chunks are uploaded and downloaded next to both, six and three at once; what somebody is watching goes first. Only one of the two works with the entries at a time, and what runs next to the cycle never holds them while it waits for an answer about chunks.

**When a cycle starts:**

- After an unlock, when the app becomes active, after a notification, when the network returns and at the latest after 15 minutes.
- One second after a change. Further changes do not move that time, so a long import is sent as it goes; what comes during a cycle goes with the next one. When the user leaves the app on iPhone or iPad, waiting changes are sent at once.
- When iCloud has something new. Nothing promises that a notification comes, or when. So while the vault is open and the app can be seen, the device asks every 10 seconds whether the catalog has changed: one small request, whose answer is never stored. Anything new starts a cycle, which checks the account and the zones first. After an error the wait doubles up to 15 minutes, and when iCloud asks to wait, the questions wait at least as long. A Mac app counts as seen while a part of its window is.

A request of the catalog is small, so it is repeated after 30 seconds without an answer, and each further attempt gets twice as long. A slow line gets through.

After a return to the app the transfers go on at once, without waiting for the cycle, once a cycle has checked the account and the zones since they were last stopped. The answers count only under the conditions below.

One device cannot know about changes another one has not sent yet. Nothing in iCloud says that they exist.

### Thumbnails

The user can choose another frame of a video as its thumbnail. It is sealed in the same format with a new random nonce and replaces the record in iCloud. A waiting thumbnail is one of two kinds:

- **A copy**, from an import or sent again after the zone was lost. It may only fill an empty place.
- **A choice** of the user. It may replace what is in iCloud.

Each is sent as a new record first. When iCloud already has one, it returns it instead of saving ours, and the device decides. The same holds for what a fetch brings while a thumbnail waits:

| iCloud has | A waiting copy | A waiting choice |
| --- | --- | --- |
| the same bytes | confirmed | confirmed |
| one this device knows to be replaced, by its nonce | ours is saved over exactly that version | the same |
| another one | it is taken and ours is dropped | ours is saved over exactly that version, unless an earlier request with ours, also one repeated by itself, may have been stored; then the one in iCloud is taken |

What arrives while nothing waits replaces the local one. So the last save in iCloud wins, all devices end with the same thumbnail, and none sends again what was confirmed. A choice made offline or before the app ended waits in the `outbox` and is sent later, also while the vault is locked.

- **Deleted files.** A device that knows that the thumbnail was changed removes it from iCloud once more when it applies the tombstone: its own save may have come after the deletion.
- **A lost zone.** All devices send copies. A device with the chosen thumbnail saves it over the old one, whichever came first. A device that has never seen the old one cannot tell them apart; when no other device with the chosen one is left, the old one may win.
- **Version 7** takes a changed thumbnail like any other. It saves without looking, but only after an import or the loss of the zone, and it fetches first. Only when another device saves between these two steps does the older one win, on all devices.

**The picture of a folder** is a thumbnail sealed for the identifier of the folder. It is always a choice, and everything above holds for it too.

- **Removing it** replaces it by a sealed empty picture. The record is not deleted, because the other devices ignore deletions in this zone: the absence of a record never means anything. So a removal and another picture chosen at the same time are decided like two pictures, and the last save wins.
- **Permanent deletion of the folder.** Every device that has the picture removes it from iCloud when the tombstone is confirmed or applied, not only the one that chose it.
- **Version 8** stores it like any other thumbnail and never shows it. When it deletes the folder, the picture goes when a newer version applies the tombstone.
- **No copy.** It is cut to the shape of the icon and encoded again. A copy of the thumbnail of a photo would have the same size in iCloud and would tell which folder the photo belongs to.

Only the catalog is asked about every 10 seconds and has notifications. A change of a thumbnail alone comes with the next cycle, so within 15 minutes at the latest while the app runs.

### An item without its folder

An item can arrive before the folder it is in, for example when the folder was renamed while a long import was being sent, or when iCloud refused only the folder. It does not belong to the root, so it is not shown there. The status says how many such items there are, and they appear in their place when the folder arrives. After a day they are shown in the root, so that nothing stays invisible for good. An item whose folder was deleted is shown in the root at once: nobody waits for that folder.

### What the status of the vault says

Only the first of these that applies is shown:

1. What stops the sync, or what has failed.
2. **Loading the catalog**, in a vault that was just joined.
3. **Checking for changes**, when this device has not known for a minute or longer that it has everything: after an unlock, a start, a return to the app or to the network. It stays until the changes of the other devices are applied, whatever else waits.
4. **Changes waiting to be sent.** They are counted right after each change and after each request that sent some. They come before the upload, because without them the other devices show another structure.
5. **Uploading**, or **Waiting for Wi-Fi**.
6. Items that cannot be read, or that wait for their folder.
7. **Synchronized**, only when iCloud had nothing new less than a minute ago and the open vault has applied everything. Otherwise **Last checked** with the day and time.

"Synchronized" is therefore about what iCloud has. It cannot know about changes that are still only on another device.

When the subscription or the registration for notifications fails, the sync still works by asking. The settings say so in a note; the status bar does not.

A locked vault has no key. It can still send and receive sealed data, but it merges nothing until the unlock. A new entry is sent only when the device still remembers from the time before the lock whether it is a file or a folder. Only that is kept, only in memory and only until the entry is sent.

While the first catalog of a joined vault is loading, each page can be browsed as soon as it arrives. Content is downloaded only when it is opened or kept on the device; a Mac keeps everything unless this is turned off.

## When a file is safely in iCloud

On the device that imported the file, in this order:

1. iCloud confirms each chunk.
2. The device asks iCloud whether all the chunks are there. A chunk sent just when the account changed, or to a zone deleted meanwhile, was confirmed too, but is not in this vault. It is sent again.
3. iCloud confirms the entry with `content` = 1.
4. The device stores this in one transaction.

Only then may the local copy be released, by the user or by the limit of the cache. A sent request, a finished progress or a lost answer does not count.

**When.** A file does not wait for the others. About a second after iCloud has confirmed its last chunk, steps 2 and 3 follow, whatever else is being uploaded; files finished within that second go together. Until then it says "Finishing". The steps also work after the vault has locked, as long as the app runs, because the device remembers the record in memory.

**What failed** is tried again after 5 seconds, then after twice as long each time, up to 15 minutes, and a chunk goes before the chunks of later files. The app keeps the order of the import when it gives chunks to the system; in which order the system sends them is up to it.

A device that downloaded the file has each chunk from iCloud, so it needs no confirmation of its own.

Each answer of iCloud counts only when the account is still the one of the vault afterwards; when the device asks which chunks are there, also the zones must be the same. Otherwise nothing is stored and the next cycle finds out what changed. What was sent into another account in that moment is sent again after the return.

An answer may also wait on this device, for example while the vault is busy, and the sync may stop or a zone may be lost meanwhile. So the vault counts how many times the confirmations were suspended or lost. The number is read before iCloud is asked and compared in the same transaction that stores the answer, for sent and downloaded chunks, entries, thumbnails and deletions. When it is another one, nothing is stored and the chunk or the record waits to be transferred again.

When a chunk that is missing in iCloud is not on this device either, the device checks everything once more and marks the file as incomplete. Another device that has the file then completes it.

The confirmation belongs to the account and the zones in which it arose:

| What happened | What it does |
| --- | --- |
| Offline | Nothing, confirmations stay valid |
| Signed out, or another account | Nothing can be released until the files are checked again |
| Another device marked a file with `content` = 0 | That file cannot be released here until it is checked again |
| A zone disappeared | What was confirmed in it is no longer confirmed. Nothing is sent again without the user |
| The zones were made again, because the user chose it on another device | The same, but nobody is asked: the device asks iCloud what it has and sends the rest |
| The user moved the vault to another account | Nothing is confirmed there, everything on the device is sent |

## Conflicts

The server finds a conflict, not a clock: a save over a version the device does not know is refused, and iCloud returns its version. An entry without an unsent change takes it. Otherwise the two are merged against the last common version, field by field (name, folder, trash):

- What changed on one side only is kept, so a rename here and a move there both survive.
- What changed on both sides takes the newer change.
- Two items of the same name in one folder both stay.
- A file added into a folder that another device moved to the trash goes to the top level.
- A permanent deletion wins over any change, except a restore that reached iCloud first.

A lost answer is not a conflict. The device remembers each version it sent and recognizes it when it comes back.

## Deletions

Absence never means deletion. If a record is missing, nothing is deleted anywhere for that reason.

A permanently deleted item leaves a **tombstone**: its entry stays, sealed, without the name and with the time of the deletion. It stays for good, so a device that comes back after months, even with an expired position, learns about the deletion and cannot bring the file back. Only somebody with the key can make a tombstone.

First iCloud confirms the tombstones, then the thumbnails and chunks are deleted there. When the device that deleted the file never finishes this, another one does it after 7 days. Other devices remove their copies when they apply the tombstone, at the latest at the next unlock.

The trash is emptied after 30 days by the first device that is unlocked and online. It uses the clock of that device.

## Errors

| Situation | What happens |
| --- | --- |
| No connection | Requests are repeated after 1 to 15 seconds, without a limit, and at once when the network returns |
| The account is not ready for a moment | Nothing is forgotten and confirmations stay. Only the account is asked about until it is ready. After a minute the app says that iCloud is not available |
| iCloud is busy | The same, at least as long as iCloud asks. After a minute of waiting the app says so and until when |
| A chunk does not move | After 30 seconds the app says that nothing is moving. After 120 seconds the chunk is cancelled and transferred again, see below |
| Another request gets no answer | It is cancelled after 300 seconds, one of the catalog after 30 and then twice as long each time, and repeated |
| The storage of iCloud is full | Uploads stop, everything stays on the device. Downloads and deletions go on, and what was handed over to the system before is settled without sending the rest. It is tried again after an hour, or at once when the user asks |
| The device is full | Downloads stop, uploads go on |
| The app ends at any moment | The next start goes on from what was confirmed; at most the chunks on their way are sent again |
| A damaged header in iCloud | A device with the vault keeps its own and says so; a change of the password repairs iCloud. A new device cannot join until then |
| An entry cannot be read, or the database refuses it | It waits in the `inbox`, the others are applied. The status says how many there are. Each cycle tries it again |
| A chunk is missing or damaged in iCloud | It is tried once more, then the file is shown as damaged |

### Transfers that stand still

Nothing promises that a request that was running while the app was suspended ever gets an answer. So the sync does not rely on it:

- **A limit for standing still, not for the whole transfer.** A chunk is given up when no chunk in the same direction has made any progress for 120 seconds. That is more than the 60 seconds after which CloudKit itself should report a dead connection, so that its reason comes first. One that stands while others move may only be waiting for its turn, so it gets five times longer.
- **A slow line is not cut.** Any progress starts the time again. It is not documented how finely CloudKit reports it, so each further attempt at the same chunk gets twice as long, up to an hour.
- **A suspension does not count.** The time is counted in steps of 5 seconds, and a suspension of the app is one step at most. A chunk that does not move within 30 seconds after a return to the app is transferred again.
- **Cancelled means ended.** When CloudKit does not end a cancelled operation in 10 seconds, the sync stops waiting for it. A late answer is ignored.
- **Requests are not discretionary.** All of them ask for the quality of service `userInitiated`. With `utility` the system treats them as discretionary while the app is not in use and pauses them in Low Power Mode ([Energy Efficiency Guide](https://developer.apple.com/library/archive/documentation/Performance/Conceptual/EnergyGuide-iOS/PrioritizeWorkWithQoS.html)), and it ends a background task that makes no progress.

A confirmed chunk is never sent again for these reasons, and a chunk that was given up is not confirmed. `SyncState.moving` has the files whose transfer has moved in the last 30 seconds.

The icon of a status is animated by that and by nothing else:

- **A file** when it is in `moving` and its status is uploading or downloading. One that waits for its turn, waits for a repeat or stands is still.
- **A folder** when that applies to a file in it and to the direction its own status tells. A folder that waits for an upload is still although a file in it is being downloaded.
- **The status bar** while it speaks of the upload or of unsent changes and a file being uploaded moves. It has no arrow for downloads.
- **After the return to an upload that went on without the app** what arrived meanwhile changes the percentage, but only new progress moves the icon. The reports of the first 5 seconds after attaching to an operation are taken for old ones.
- Without a connection, an account or the vault in iCloud nothing is animated, even when the last progress was a moment ago.
- Rows outside the screen, a covered or locked vault, an app that is not active and Reduce Motion: no animation. VoiceOver does not announce it.

### Uploads of other devices

A file that another device is uploading has no content here, only its entry with `content` = 0. To show how far it is, the device asks iCloud which chunks exist, without loading them. A chunk is there only when all of it was saved.

- **When.** Only while the vault is unlocked, the app is not covered and the file or a folder it is in is on the screen. A question comes 20 seconds after the last one, and nothing waits for it.
- **How much.** Only chunks that were not found yet, at most 200 in one request and in random order. More files take turns. Only when everything asked for was there, up to three requests follow at once, so a file of 2 GB catches up in one round.
- **Errors.** After a failure the wait doubles up to 15 minutes. When iCloud asks to wait, whichever request it was, the questions wait at least as long. They show no error and no pause.
- **For display only.** What was found stays in memory until the lock. It is no confirmation, changes nothing in the database and starts no download.
- **The end.** When all chunks are there, the file stays at 99 % until its entry says `content` = 1. The entry comes like any other change, see "The cycle". A file to be kept here is then downloaded.
- **Standing.** Nobody can know whether the other device is working right now. When no new chunk was found for 180 seconds, the number stays and the icon stands still, also while the next question waits for the server or for a cycle.

### Uploads without the app

On iPhone and iPad the chunks are not sent by the app but handed over to the system as long-lived operations of CloudKit, 16 chunks in each and everything that waits at once. The system goes on with them while the app is suspended or closed and keeps their answers for it. The reasons and what only a device can tell are in the [plan](superpowers/plans/2026-12-31-background-uploads.md).

- **Nothing is sent twice.** Before an operation starts, the device stores its identifier, its chunks and the number of suspensions. After the next start the first cycle checks the account and the zones, and then the app attaches to the operations: finished ones confirm their chunks, running ones go on.
- **Forgotten operations.** The system may forget an operation a day after its end. iCloud is then asked which chunks it has, and only the missing ones are sent.
- **The same rules for a confirmation.** When the confirmations were suspended or lost since the operation was sent, its answer does not count and iCloud is asked again. A stop of the sync cancels the operations.
- **A deletion waits** for the operations that carry chunks of the file. One that carries nothing else is cancelled.
- **Standing still.** An operation may only wait for its turn, so it is replaced when no chunk at all has moved for 120 seconds while the app runs.

When the whole file is there, its entry must still be sent. The device does not store which entry belongs to which file, so if the system has ended the app meanwhile, this waits for the next unlock.

While content or the entry of a complete file waits, the app asks the system for a short refresh and for a processing task with a network. When the system wakes it, the app runs a cycle, attaches to the operations and waits for them until everything is done or the time is over. The system decides whether and when this happens; without the permission for Background App Refresh it may be only at the next opening. The app says that it may be left only after every waiting chunk is in an operation.

## Password and recovery key

A change is first saved in iCloud and only then applied on the device, so it needs a connection. The other devices get it with the next cycle; until then they open with the old password. Only an unlock with the recovery key works offline, and the new password is sent later. The files are never encrypted again.

## What Apple can see

- The number of records, their sizes and the times of their changes.
- Which chunks belong to one file, so its approximate size, and whether its upload is complete.
- Probably also which entry belongs to that file, and so its size: the entry is completed about a second after the last chunk. The owner chose this on 1 January 2027, because a file that is uploaded should be finished.
- Which identifiers belong to folders with a picture, because no chunks have them, how large the picture is and when it changed. A record of 29 bytes is a picture that was removed. Nothing says which entry is that folder or which photo or video the picture was made from; only times may hint at it, as when a folder is deleted together with its picture or a picture is chosen right after an import.
- When a device has the vault open and the app on the screen: it asks for changes every 10 seconds.
- When a device with the open vault shows a file that another one is uploading, or its folder: it asks for the missing chunks. It never asks for an entry together with them.
- The random identifier of the vault, the parameters of the password derivation and the two wrapped keys.

Not the names, types, folders, dates, thumbnails, content or the password. Names in one request are in random order, and files finished at nearly the same time go together, so then it stays open which entry belongs to which chunks.

Somebody who controls the data in iCloud can withhold or damage them, or return an older version. They cannot read them, exchange chunks or forge a deletion.

When the account changes in the middle of an upload, a few sealed chunks and entries, or the header, may stay in the iCloud of the other account. Without the key they are worthless.

## How it is tested

`FakeCloud` stands for iCloud in all tests. It is written from Apple's documentation, so what only the real service can show is in the [manual test](sync-manual-test.md).

- `TwoDevicesTests`: a Mac and a phone through the whole service, with files up to 100 MB.
- `StalledTransferTests`: requests without an answer, a transfer that stops in the middle or is only slow, a suspension, a long throttling and the return after an expired background task, with a clock the test controls.
- `CatalogFirstTests`: changes of the structure during a long import and while a transfer, a thumbnail, a question or the subscription stands; the catalogs of two devices are compared whole.
- `FinishedFilesTests`: a file is finished while others wait, also with the vault locked; the other device gets it at once; a failed chunk goes before later files; an account that is not ready; a chunk or an entry that iCloud has lost.
- `TruthfulStatusTests`: when the vault counts as checked, the number of unsent changes, missing notifications. `WaitingForFolderTests` of `SealedSealStorage`: an item before its folder and a refused record.
- `ChosenThumbnailTests`: a changed thumbnail on two devices: choices at the same time, a lost answer, a restart, an original that was not sent, a deletion, a lost zone and a save by version 7.
- `FolderPictureTests`: the picture of a folder on two devices: replacing, removing, changes at the same time, the trash, a deletion and a lost zone.
- `CatalogWatchTests`: the questions every 10 seconds, when they stop and how they slow down.
- `CatalogSimulation`: how many seconds a change takes to the other device during an import of 130 files with 1.8 GB. It measures and runs only with `SIMULATE=1`.
- `ElsewhereTests`: the progress of another device, how often and about what iCloud is asked, an entry that comes late or never.
- `BackgroundUploadTests`: `FakeDaemon` goes on with uploads after the app was closed; the return to finished, running, failed and forgotten operations, a loss or a deletion meanwhile.
- `LongRunTests`: a device offline for 200 days, and 2,000 random steps with failures and changes of the account. After each step every file that was not deleted is whole on a device or in iCloud.

| Case that must not bring a deleted file back | Test |
| --- | --- |
| Offline for months, with a valid or an expired position; renamed or pinned meanwhile; an import whose answer was lost | `LongRunTests` |
| Deleted while another device downloads it | `TwoDevicesTests` |
| Deleted while it is being uploaded; the deleting device lost in the middle or before deleting the chunks | `DeletionTests` |
